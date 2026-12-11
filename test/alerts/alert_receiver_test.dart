import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_mobile/alerts/alert_notifications.dart';
import 'package:pulsesync_mobile/alerts/alert_receiver.dart';
import 'package:pulsesync_mobile/alerts/alert_store.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fakes.dart';
import 'fixtures.dart';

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

  group('disconnect bursts (#38)', () {
    Future<void> arriveAt(Alert alert, int secondsAfter) =>
        AlertReceiver(
          store: store,
          display: display,
          userId: () => user,
        ).handle(
          pushFor(alert),
          receivedAt: t0.add(Duration(seconds: secondsAfter)),
          delivery: Delivery.foreground,
        );

    test(
      'the first disconnect sounds; one soon after updates quietly',
      () async {
        await arriveAt(disconnectAlert(id: 'd1'), 0);
        await arriveAt(disconnectAlert(id: 'd2'), 1);

        expect(display.inBurst, [false, true]);
        expect(await store.lastDisconnectSound('nurse-a'), t0);
      },
    );

    test('a disconnect after a quiet spell sounds again', () async {
      await arriveAt(disconnectAlert(id: 'd1'), 0);
      await arriveAt(disconnectAlert(id: 'd2'), 120);

      expect(display.inBurst, [false, false]);
    });

    test('a steady trickle sounds again every few minutes', () async {
      // One every 50 s: each within the burst window of the last, but the
      // one at 300 s comes a full disconnectResoundAfter after the last sound.
      for (var i = 0; i <= 6; i++) {
        await arriveAt(disconnectAlert(id: 'd$i'), i * 50);
      }

      expect(display.inBurst, [false, true, true, true, true, true, false]);
      expect(
        await store.lastDisconnectSound('nurse-a'),
        t0.add(const Duration(seconds: 300)),
      );
    });

    test('a vitals alert is never part of a burst', () async {
      await arriveAt(disconnectAlert(id: 'd1'), 0);
      await arriveAt(pushedAlert(id: 'a1'), 1);

      expect(display.inBurst, [false, false]);
    });

    test('a failed lookup still shows the alert, sounding', () async {
      await arriveAt(disconnectAlert(id: 'd1'), 0);
      // The same store, whose burst lookup now fails: working, it would
      // have answered that d2 is in a burst.
      store = _BurstLookupFails(store);
      await arriveAt(disconnectAlert(id: 'd2'), 1);

      expect(display.shown.map((a) => a.alertId), ['d1', 'd2']);
      expect(display.inBurst, [false, false]);
    });

    test('a failure to record the sound still shows the alert', () async {
      store = _BurstLookupFails(store, lookup: false, record: true);
      await arriveAt(disconnectAlert(id: 'd1'), 0);
      // Nothing recorded, so the next one sounds too: the safe side.
      await arriveAt(disconnectAlert(id: 'd2'), 1);

      expect(display.shown.map((a) => a.alertId), ['d1', 'd2']);
      expect(display.inBurst, [false, false]);
    });

    test(
      'a repeated delivery or a sign-out mid-save lets no error out',
      () async {
        await arriveAt(disconnectAlert(id: 'd1'), 0);
        await arriveAt(disconnectAlert(id: 'd1'), 1);

        var calls = 0;
        final signedOutMidSave =
            await AlertReceiver(
              store: store,
              display: display,
              userId: () => calls++ == 0 ? 'nurse-a' : null,
            ).handle(
              pushFor(disconnectAlert(id: 'd2')),
              receivedAt: t0.add(const Duration(seconds: 2)),
              delivery: Delivery.foreground,
            );
        // Let the dropped lookup finish inside the test.
        await pumpEventQueue();

        expect(signedOutMidSave, isNull);
        expect(display.shown.map((a) => a.alertId), ['d1']);
      },
    );

    test("one user's disconnects don't quiet another's", () async {
      await arriveAt(disconnectAlert(id: 'd1'), 0);
      user = 'nurse-b';
      await AlertReceiver(
        store: store,
        display: display,
        userId: () => user,
      ).handle(
        pushFor(disconnectAlert(id: 'd2'), to: 'nurse-b'),
        receivedAt: t0.add(const Duration(seconds: 1)),
        delivery: Delivery.foreground,
      );

      expect(display.inBurst, [false, false]);
    });

    test('a sound recorded while the clock was ahead is stale', () async {
      // d1 is on record, as if from another isolate, without a sound at its
      // time; the only sound on record is an hour ahead of d2.
      await store.add(
        'nurse-a',
        disconnectAlert(id: 'd1')..hops.receivedAt = Timestamp.fromDateTime(t0),
        Delivery.background,
      );
      await store.recordDisconnectSound(
        'nurse-a',
        t0.add(const Duration(hours: 1)),
      );
      await arriveAt(disconnectAlert(id: 'd2'), 1);

      // d2 is in a burst, but the future sound doesn't count: it sounds.
      expect(display.inBurst, [false]);
      expect(
        await store.lastDisconnectSound('nurse-a'),
        t0.add(const Duration(seconds: 1)),
      );
    });
  });
}

/// The real store, except that its burst lookup fails, to check that an
/// alert still shows. Forwards what the receiver and the test's tearDown use.
class _BurstLookupFails implements AlertStore {
  _BurstLookupFails(this._store, {this.lookup = true, this.record = false});

  final AlertStore _store;

  /// Which of the burst lookup and recording a sound fail.
  final bool lookup, record;

  @override
  Future<bool> disconnectShortlyBefore(
    String userId,
    Alert alert, {
    Duration window = disconnectBurstWindow,
    int limit = 50,
  }) => lookup
      ? Future.error(StateError('database unavailable'))
      : _store.disconnectShortlyBefore(
          userId,
          alert,
          window: window,
          limit: limit,
        );

  @override
  Future<DateTime?> lastDisconnectSound(String userId) =>
      _store.lastDisconnectSound(userId);

  @override
  Future<void> recordDisconnectSound(String userId, DateTime at) => record
      ? Future.error(StateError('database unavailable'))
      : _store.recordDisconnectSound(userId, at);

  @override
  Future<bool> add(String userId, Alert alert, Delivery delivery) =>
      _store.add(userId, alert, delivery);

  @override
  Future<void> remove(String userId, String alertId) =>
      _store.remove(userId, alertId);

  @override
  Future<void> close() => _store.close();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} in this test');
}
