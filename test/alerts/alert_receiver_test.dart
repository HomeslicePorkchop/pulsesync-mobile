import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/alerts/alert_notifications.dart';
import 'package:pulsesync_mobile/alerts/alert_receiver.dart';
import 'package:pulsesync_mobile/alerts/alert_store.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fixtures.dart';

class FakeDisplay implements AlertDisplay {
  final shown = <Alert>[];
  bool fail = false;
  int cancels = 0;

  @override
  Future<void> show(Alert alert) async {
    if (fail) throw StateError('notifications unavailable');
    shown.add(alert);
  }

  @override
  Future<void> cancelAll() async => cancels++;
}

void main() {
  late AlertStore store;
  late FakeDisplay display;
  late String? user;
  final arrived = t0.add(const Duration(milliseconds: 250));

  Future<Alert?> handle(
    Map<String, dynamic> data, {
    Delivery delivery = Delivery.foreground,
  }) => AlertReceiver(
    store: store,
    display: display,
    userId: () => user,
  ).handle(data, receivedAt: arrived, delivery: delivery);

  setUpAll(sqfliteFfiInit);
  setUp(() async {
    store = await AlertStore.open(
      factory: databaseFactoryFfi,
      path: inMemoryDatabasePath,
    );
    display = FakeDisplay();
    user = 'nurse-a';
  });
  tearDown(() => store.close());

  test('records the arrival time, saves and shows a new alert', () async {
    final alert = await handle(
      pushFor(sampleAlert()),
      delivery: Delivery.background,
    );

    expect(alert!.hops.receivedAt.toDateTime(), arrived);
    // The backend's hops survive alongside the phone's.
    expect(alert.hops.dispatchedAt, sampleAlert().hops.dispatchedAt);
    expect(display.shown, [alert]);
    expect(await store.byId('nurse-a', 'alert-1'), alert);
    expect(
      (await store.pendingReceipts('nurse-a')).single.delivery,
      Delivery.background,
    );
  });

  test('handles an alert sent without hops', () async {
    final bare = sampleAlert()..clearHops();
    final alert = await handle({
      'type': 'alert',
      'user_id': 'nurse-a',
      'alert': base64.encode(bare.writeToBuffer()),
    });

    expect(alert!.hops.receivedAt.toDateTime(), arrived);
    expect(display.shown, hasLength(1));
  });

  test('shows a repeated delivery only once', () async {
    await handle(pushFor(sampleAlert()));
    expect(await handle(pushFor(sampleAlert())), isNull);

    expect(display.shown, hasLength(1));
  });

  test('drops alerts while no one is signed in', () async {
    user = null;
    expect(await handle(pushFor(sampleAlert())), isNull);

    expect(display.shown, isEmpty);
    expect(await store.recent('nurse-a'), isEmpty);
  });

  test(
    "drops a push meant for someone else, as after an offline sign-out",
    () async {
      user = 'nurse-b';
      expect(await handle(pushFor(sampleAlert(), to: 'nurse-a')), isNull);

      expect(display.shown, isEmpty);
      expect(await store.recent('nurse-a'), isEmpty);
      expect(await store.recent('nurse-b'), isEmpty);
    },
  );

  test("drops a push that doesn't say who it's for", () async {
    final data = pushFor(sampleAlert())..remove('user_id');
    expect(await handle(data), isNull);
    expect(display.shown, isEmpty);
  });

  test(
    "doesn't show an alert if its user signs out while it's saved",
    () async {
      var calls = 0;
      final receiver = AlertReceiver(
        store: store,
        display: display,
        // Signed in when it arrives, signed out by the time it's saved.
        userId: () => calls++ == 0 ? 'nurse-a' : null,
      );
      final alert = await receiver.handle(
        pushFor(sampleAlert()),
        receivedAt: arrived,
        delivery: Delivery.foreground,
      );

      expect(alert, isNull);
      expect(display.shown, isEmpty);
      // Still theirs, with its receipt.
      expect(await store.pendingReceipts('nurse-a'), hasLength(1));
    },
  );

  test('a redelivery gets another chance if showing failed', () async {
    display.fail = true;
    await expectLater(handle(pushFor(sampleAlert())), throwsStateError);
    expect(await store.recent('nurse-a'), isEmpty);

    display.fail = false;
    expect(await handle(pushFor(sampleAlert())), isNotNull);
    expect(display.shown, hasLength(1));
  });

  test('ignores pushes that are not alerts', () async {
    expect(await handle({'type': 'other'}), isNull);
    expect(display.shown, isEmpty);
  });

  test('notification IDs are stable and non-negative', () {
    expect(notificationId('alert-1'), notificationId('alert-1'));
    expect(notificationId('alert-1'), isNot(notificationId('alert-2')));
    expect(notificationId('x' * 500), greaterThanOrEqualTo(0));
  });
}
