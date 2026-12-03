import 'dart:async';
import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pulsesync_mobile/alerts/alert_store.dart';
import 'package:pulsesync_mobile/alerts/alert_text.dart';
import 'package:pulsesync_mobile/alerts/alerts.dart';
import 'package:pulsesync_mobile/app.dart';
import 'package:pulsesync_mobile/config.dart';
import 'package:pulsesync_mobile/screens/alert_detail_screen.dart';
import 'package:pulsesync_mobile/screens/sign_in_screen.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'alerts/fakes.dart';
import 'alerts/fixtures.dart';
import 'fake_auth.dart';
import 'push/fakes.dart';

void main() {
  final nurseA = FakeUser('nurse-a');
  final nurseB = FakeUser('nurse-b');

  late FakeAuth auth;
  late FakePushTokens tokens;
  late FakePendingDelete pending;
  late FakeDisplay display;
  late AlertStore store;
  late StreamController<ForegroundPush> pushes;
  late StreamController<String> taps;

  /// The registrar's token calls, the backend's requests and sign-outs, in
  /// order. Requests note the user whose ID token they carry.
  late List<String> log;

  /// How many registrations the backend refuses before accepting them.
  late int refusals;

  /// When set, unregistering waits for it, like a slow network.
  Completer<void>? unregistering;

  /// The backend's registrations, token to user. As in pulsesync-backend,
  /// a token has one owner and an unregister removes only the caller's.
  late Map<String, String?> owners;

  setUpAll(sqfliteFfiInit);
  setUp(() async {
    log = [];
    auth = FakeAuth(nurseA)..log = log;
    tokens = FakePushTokens()..log = log;
    pending = FakePendingDelete();
    display = FakeDisplay();
    // In this isolate, so its calls finish within the test's fake time.
    store = await AlertStore.open(
      factory: databaseFactoryFfiNoIsolate,
      path: inMemoryDatabasePath,
    );
    pushes = StreamController();
    taps = StreamController.broadcast();
    refusals = 0;
    unregistering = null;
    owners = {};
  });
  tearDown(() async {
    await pushes.close();
    await taps.close();
    await store.close();
  });

  http.Client backend() => MockClient((r) async {
    final as = r.headers['Authorization']?.replaceFirst('Bearer token-', '');
    switch (r.url.path) {
      case '/v1/me/fcm-tokens':
        if (r.method == 'DELETE') await unregistering?.future;
        final token = jsonDecode(r.body)['token'] as String;
        log.add('${r.method} $token as $as');
        if (r.method == 'POST' && refusals > 0) {
          refusals--;
          return http.Response(
            jsonEncode({'error': 'forbidden', 'message': 'not staff'}),
            403,
          );
        }
        if (r.method == 'POST') owners[token] = as;
        if (r.method == 'DELETE' && owners[token] == as) owners.remove(token);
        return http.Response('', 204);
      case '/v1/me/alert-receipts':
        final receipts = jsonDecode(r.body)['receipts'] as List;
        log.add('receipts ${[for (final x in receipts) x['alert_id']]} as $as');
        return http.Response('', 204);
      default:
        // The patients tab: failing its load keeps it off the live feed.
        return http.Response('', 503);
    }
  });

  Future<void> pumpApp(WidgetTester tester, {String? launchAlertId}) async {
    await tester.pumpWidget(
      PulseSyncApp(
        config: AppConfigOk(
          AppConfig(apiBaseUrl: Uri.parse('https://api.example.com')),
        ),
        alerts: Alerts(
          store: store,
          display: display,
          pushes: pushes.stream,
          taps: taps.stream,
          launchAlertId: launchAlertId,
        ),
        auth: auth,
        pushTokens: tokens,
        pendingDelete: pending,
        client: backend(),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openAlertsTab(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.notifications_outlined));
    await tester.pumpAndSettle();
  }

  /// The sign-out button on the tab showing.
  final signOut = find.text('Sign out').hitTestable();

  group('sign-out', () {
    testWidgets('stops the registrar before signing out of Firebase', (
      tester,
    ) async {
      await pumpApp(tester);
      await tester.tap(signOut);
      await tester.pumpAndSettle();

      expect(log, [
        'POST fcm-1 as nurse-a',
        'DELETE fcm-1 as nurse-a',
        'deleteToken done',
        'signOut',
      ]);
      expect(find.byType(SignInScreen), findsOneWidget);
    });

    testWidgets("one made elsewhere stops the old user's registrar", (
      tester,
    ) async {
      await pumpApp(tester);
      auth.change(null);
      await tester.pumpAndSettle();

      // The unregister can't go out with no one signed in; deleting the
      // token stops the pushes all the same.
      expect(log, ['POST fcm-1 as nurse-a', 'deleteToken done']);
      expect(pending.pending, isFalse);
      expect(display.cancels, 1);
      expect(find.byType(SignInScreen), findsOneWidget);
    });

    testWidgets('a failed one says so, and that alerts are off', (
      tester,
    ) async {
      auth.signOutError = FirebaseAuthException(code: 'network-request-failed');
      await pumpApp(tester);
      await openAlertsTab(tester);
      await tester.tap(signOut);
      await tester.pumpAndSettle();

      expect(find.text("Couldn't sign out; try again."), findsOneWidget);
      expect(
        find.text(
          'Alerts are off on this device. Sign out and back in to get them.',
        ),
        findsOneWidget,
      );
      expect(log, isNot(contains('signOut')));
      expect(find.byType(SignInScreen), findsNothing);
    });
  });

  testWidgets('launching signed in starts one session, and keeps it', (
    tester,
  ) async {
    await pumpApp(tester);

    // authStateChanges first reports the user already signed in.
    expect(log, ['POST fcm-1 as nurse-a']);
    expect(pending.writes, ['clear']);
    expect(display.cancels, 0);
    expect(find.byType(SignInScreen), findsNothing);
  });

  testWidgets('another user signing in gets a registrar of their own', (
    tester,
  ) async {
    await pumpApp(tester);
    auth.change(nurseB);
    await tester.pumpAndSettle();

    expect(log, [
      'POST fcm-1 as nurse-a',
      'deleteToken done',
      'POST fcm-1 as nurse-b',
    ]);
    await openAlertsTab(tester);
    expect(find.text('Signed in as nurse-b@example.com'), findsOneWidget);
  });

  testWidgets("the next user waits for the last user's sign-out cleanup, so "
      "the token isn't deleted twice", (tester) async {
    await pumpApp(tester);
    unregistering = Completer();
    tokens.deleting = Completer();
    await tester.tap(signOut);
    // Timed against the defaults: sign-out stops waiting at
    // TokenRegistrar.stopTimeout (20s), while the token's delete, begun at
    // 10s, runs on within PulseSyncApi.timeout (15s).
    await tester.pump(const Duration(seconds: 10));
    unregistering!.complete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(log, [
      'POST fcm-1 as nurse-a',
      'DELETE fcm-1 as nurse-a',
      'signOut',
    ]);

    auth.change(nurseB);
    await tester.pump();
    tokens.deleting!.complete();
    await tester.pumpAndSettle();
    // Not deleted twice: the last user's stop settled the delete it owed.
    expect(log, [
      'POST fcm-1 as nurse-a',
      'DELETE fcm-1 as nurse-a',
      'signOut',
      'deleteToken done',
      'POST fcm-1 as nurse-b',
    ]);
  });

  testWidgets("a timed-out unregister landing after the next user registers "
      "the same token leaves theirs", (tester) async {
    await pumpApp(tester);
    unregistering = Completer();
    // Every delete fails, so the next user registers the same token.
    tokens.deleteError = Exception('offline');
    await tester.tap(signOut);
    // The unregister times out in Dart (PulseSyncApi.timeout, 15s) but is
    // still on its way; the failed delete ends the stop, so sign-out goes
    // ahead.
    await tester.pump(const Duration(seconds: 21));
    auth.change(nurseB);
    await tester.pumpAndSettle();
    unregistering!.complete();
    await tester.pumpAndSettle();

    expect(log, [
      'POST fcm-1 as nurse-a',
      'signOut',
      'POST fcm-1 as nurse-b',
      'DELETE fcm-1 as nurse-a',
    ]);
    // It went as nurse-a, whose registration it no longer is.
    expect(owners, {'fcm-1': 'nurse-b'});
  });

  testWidgets('Retry after a failed registration registers again', (
    tester,
  ) async {
    refusals = 1;
    await pumpApp(tester);
    await openAlertsTab(tester);
    expect(
      find.text(
        "This account isn't on the staff list, so it can't receive alerts.",
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(log, ['POST fcm-1 as nurse-a', 'POST fcm-1 as nurse-a']);
    expect(find.text('Registered for alerts'), findsOneWidget);
  });

  group('alerts', () {
    testWidgets('a push while open is listed and its receipt reported', (
      tester,
    ) async {
      await pumpApp(tester);
      pushes.add((data: pushFor(pushedAlert()), receivedAt: t0));
      await tester.pumpAndSettle();
      await openAlertsTab(tester);

      expect(display.shown.single.alertId, 'alert-1');
      expect(find.text(alertTitle(pushedAlert())), findsOneWidget);
      expect(log.last, 'receipts [alert-1] as nurse-a');
    });

    testWidgets('tapping a notification opens its alert', (tester) async {
      await store.add('nurse-a', pushedAlert(), Delivery.background);
      await pumpApp(tester);
      taps.add('alert-1');
      await tester.pumpAndSettle();

      expect(find.byType(AlertDetailScreen), findsOneWidget);
    });

    testWidgets('a notification that launched the app opens its alert', (
      tester,
    ) async {
      await store.add('nurse-a', pushedAlert(), Delivery.background);
      await pumpApp(tester, launchAlertId: 'alert-1');

      expect(find.byType(AlertDetailScreen), findsOneWidget);
    });

    testWidgets('notifications open nothing while signed out', (tester) async {
      auth.currentUser = null;
      await store.add('nurse-a', pushedAlert(), Delivery.background);
      await pumpApp(tester, launchAlertId: 'alert-1');
      taps.add('alert-1');
      await tester.pumpAndSettle();

      expect(find.byType(AlertDetailScreen), findsNothing);
      expect(find.byType(SignInScreen), findsOneWidget);
    });

    testWidgets('switching users closes the last one\'s alert and '
        "notifications, and reports as the new user", (tester) async {
      await store.add('nurse-a', pushedAlert(), Delivery.background);
      await pumpApp(tester);
      taps.add('alert-1');
      await tester.pumpAndSettle();
      expect(find.byType(AlertDetailScreen), findsOneWidget);

      auth.change(nurseB);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDetailScreen), findsNothing);
      expect(display.cancels, 1);

      pushes.add((
        data: pushFor(pushedAlert(id: 'alert-2'), to: 'nurse-b'),
        receivedAt: t0,
      ));
      await tester.pumpAndSettle();
      expect(log.where((l) => l.startsWith('receipts')), [
        'receipts [alert-1] as nurse-a',
        'receipts [alert-2] as nurse-b',
      ]);
    });
  });
}
