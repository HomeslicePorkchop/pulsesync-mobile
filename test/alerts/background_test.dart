import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pulsesync_mobile/alerts/alert_store.dart';
import 'package:pulsesync_mobile/alerts/background.dart';
import 'package:pulsesync_mobile/config.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../fake_auth.dart';
import 'fakes.dart';
import 'fixtures.dart';

void main() {
  late AlertStore store;
  late FakeDisplay display;
  late List<String> reported;
  final arrived = t0.add(const Duration(milliseconds: 250));

  Future<void> handle(FakeAuth auth) => handleBackgroundAlert(
    RemoteMessage(data: pushFor(pushedAlert())),
    arrived: arrived,
    auth: auth,
    store: store,
    display: display,
    config: AppConfigOk(
      AppConfig(apiBaseUrl: Uri.parse('https://api.example.com')),
    ),
    newClient: () => MockClient((r) async {
      final receipts = jsonDecode(r.body)['receipts'] as List;
      reported.addAll([
        for (final x in receipts)
          '${x['alert_id']} ${r.headers['Authorization']}',
      ]);
      return http.Response('', 204);
    }),
  );

  setUpAll(sqfliteFfiInit);
  setUp(() async {
    store = await AlertStore.open(
      factory: databaseFactoryFfi,
      path: inMemoryDatabasePath,
    );
    display = FakeDisplay();
    reported = [];
  });
  tearDown(() => store.close());

  test('saves, shows and reports a push for the signed-in user', () async {
    await handle(FakeAuth(FakeUser('nurse-a')));

    expect((await store.recent('nurse-a')).single.alertId, 'alert-1');
    expect(display.shown.single.alertId, 'alert-1');
    expect(reported, ['alert-1 Bearer token-nurse-a']);
    expect(await store.pendingReceipts('nurse-a'), isEmpty);
  });

  test('drops a push while no one is signed in', () async {
    await handle(FakeAuth());

    expect(await store.recent('nurse-a'), isEmpty);
    expect(display.shown, isEmpty);
    expect(reported, isEmpty);
  });
}
