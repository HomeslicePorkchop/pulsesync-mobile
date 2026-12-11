import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_mobile/alerts/alert_store.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fixtures.dart';

void main() {
  late AlertStore store;

  setUpAll(sqfliteFfiInit);
  setUp(() async {
    store = await AlertStore.open(
      factory: databaseFactoryFfi,
      path: inMemoryDatabasePath,
    );
  });
  tearDown(() => store.close());

  Future<bool> add(
    String id,
    int secondsAfter, {
    String user = 'nurse-a',
    Delivery delivery = Delivery.foreground,
  }) {
    final a = sampleAlert(id: id)
      ..hops.receivedAt = Timestamp.fromDateTime(
        t0.add(Duration(seconds: secondsAfter)),
      );
    return store.add(user, a, delivery);
  }

  test('keeps the first arrival of an alert', () async {
    expect(await add('a', 1), isTrue);
    expect(await add('a', 5), isFalse);

    final all = await store.recent('nurse-a');
    expect(all, hasLength(1));
    expect(
      all.single.hops.receivedAt.toDateTime(),
      t0.add(const Duration(seconds: 1)),
    );
  });

  test('lists alerts newest first and finds one by ID', () async {
    await add('a', 1);
    await add('b', 3);
    await add('c', 2);

    expect((await store.recent('nurse-a')).map((a) => a.alertId), [
      'b',
      'c',
      'a',
    ]);
    expect((await store.byId('nurse-a', 'c'))!.patientId, 'sim-pat-00001');
    expect(await store.byId('nurse-a', 'nope'), isNull);
  });

  test("keeps each user's alerts and receipts to themselves", () async {
    await add('a', 1, user: 'nurse-a');
    // The same alert sent to another user on this phone is new for them.
    expect(await add('a', 2, user: 'nurse-b'), isTrue);
    await add('b', 3, user: 'nurse-b');

    expect((await store.recent('nurse-a')).map((a) => a.alertId), ['a']);
    expect(await store.byId('nurse-a', 'b'), isNull);
    expect((await store.pendingReceipts('nurse-b')).map((r) => r.alertId), [
      'a',
      'b',
    ]);
    await store.markReported('nurse-b', ['a']);
    expect(await store.pendingReceipts('nurse-a'), hasLength(1));
  });

  test('tracks receipts reported, rejected and pending', () async {
    await add('a', 1, delivery: Delivery.background);
    await add('b', 2);
    await add('c', 3);
    expect(await store.pendingReceipts('nurse-a'), [
      (
        alertId: 'a',
        receivedAt: t0.add(const Duration(seconds: 1)),
        delivery: Delivery.background,
      ),
      (
        alertId: 'b',
        receivedAt: t0.add(const Duration(seconds: 2)),
        delivery: Delivery.foreground,
      ),
      (
        alertId: 'c',
        receivedAt: t0.add(const Duration(seconds: 3)),
        delivery: Delivery.foreground,
      ),
    ]);

    await store.markReported('nurse-a', ['a']);
    await store.markRejected('nurse-a', ['b']);
    expect((await store.pendingReceipts('nurse-a')).map((r) => r.alertId), [
      'c',
    ]);
  });

  test('a removed alert counts as new when it comes again', () async {
    await add('a', 1);
    await store.remove('nurse-a', 'a');

    expect(await add('a', 2), isTrue);
  });

  test('prune drops alerts past retention, whatever their state', () async {
    await add('old-reported', 0);
    await add('old-pending', 0);
    await store.markReported('nurse-a', ['old-reported']);
    await add('recent', 2 * 24 * 3600);

    await store.prune(
      now: () => t0.add(alertRetention + const Duration(days: 1)),
    );
    expect((await store.recent('nurse-a')).map((a) => a.alertId), ['recent']);
  });

  test(
    'pruned patient data is gone from the file, not just the table',
    () async {
      final path = '${await databaseFactoryFfi.getDatabasesPath()}/wipe.db';
      await databaseFactoryFfi.deleteDatabase(path);
      final s = await AlertStore.open(factory: databaseFactoryFfi, path: path);
      final a = sampleAlert(patient: 'PATIENT-MARKER-1234')
        ..hops.receivedAt = Timestamp.fromDateTime(t0);
      await s.add('nurse-a', a, Delivery.foreground);
      await s.prune(now: () => t0.add(alertRetention * 2));
      await s.close();

      final bytes = await File(path).readAsBytes();
      expect(latin1.decode(bytes).contains('PATIENT-MARKER-1234'), isFalse);
      await databaseFactoryFfi.deleteDatabase(path);
    },
  );

  group('disconnectShortlyBefore (#38)', () {
    Alert at(Alert a, int secondsAfter) => a
      ..hops.receivedAt = Timestamp.fromDateTime(
        t0.add(Duration(seconds: secondsAfter)),
      );

    Future<void> save(Alert a, int secondsAfter, {String user = 'nurse-a'}) =>
        store.add(user, at(a, secondsAfter), Delivery.foreground);

    test('is true for a disconnect within the window before', () async {
      await save(disconnectAlert(id: 'd1'), 0);
      final next = at(disconnectAlert(id: 'd2'), 59);
      await store.add('nurse-a', next, Delivery.foreground);

      expect(await store.disconnectShortlyBefore('nurse-a', next), isTrue);
    });

    test(
      'counts a disconnect exactly the window before, or at the same time',
      () async {
        await save(disconnectAlert(id: 'edge'), 0);
        final atEdge = at(disconnectAlert(id: 'd2'), 60);
        expect(await store.disconnectShortlyBefore('nurse-a', atEdge), isTrue);

        await save(disconnectAlert(id: 'same'), 100);
        final sameTime = at(disconnectAlert(id: 'd3'), 100);
        expect(
          await store.disconnectShortlyBefore('nurse-a', sameTime),
          isTrue,
        );
      },
    );

    test('is false after a quiet spell longer than the window', () async {
      await save(disconnectAlert(id: 'd1'), 0);
      final next = at(disconnectAlert(id: 'd2'), 61);

      expect(await store.disconnectShortlyBefore('nurse-a', next), isFalse);
    });

    test('ignores the alert itself, vitals alerts and other users', () async {
      final self = at(disconnectAlert(id: 'd1'), 10);
      await store.add('nurse-a', self, Delivery.foreground);
      await save(sampleAlert(id: 'vitals'), 5);
      await save(disconnectAlert(id: 'theirs'), 5, user: 'nurse-b');

      expect(await store.disconnectShortlyBefore('nurse-a', self), isFalse);
    });

    test('ignores alerts that arrived after it', () async {
      await save(disconnectAlert(id: 'later'), 20);
      final self = at(disconnectAlert(id: 'd1'), 10);

      expect(await store.disconnectShortlyBefore('nurse-a', self), isFalse);
    });

    test('answers false past its read limit, so the alert sounds', () async {
      await save(disconnectAlert(id: 'old'), 0);
      for (var i = 0; i < 3; i++) {
        await save(sampleAlert(id: 'v$i'), 1 + i);
      }
      final next = at(disconnectAlert(id: 'd2'), 10);

      expect(
        await store.disconnectShortlyBefore('nurse-a', next, limit: 3),
        isFalse,
      );
      expect(
        await store.disconnectShortlyBefore('nurse-a', next, limit: 4),
        isTrue,
      );
    });
  });

  group('disconnect sounds (#38)', () {
    test('records when a disconnect last sounded, keeping the later', () async {
      expect(await store.lastDisconnectSound('nurse-a'), isNull);

      await store.recordDisconnectSound(
        'nurse-a',
        t0.add(const Duration(seconds: 10)),
      );
      await store.recordDisconnectSound('nurse-a', t0); // out of order
      await store.recordDisconnectSound(
        'nurse-b',
        t0.add(const Duration(hours: 1)),
      );

      expect(
        await store.lastDisconnectSound('nurse-a'),
        t0.add(const Duration(seconds: 10)),
      );
    });

    test('replaces a time recorded while the clock was ahead', () async {
      await store.recordDisconnectSound(
        'nurse-a',
        t0.add(const Duration(hours: 1)),
      );
      await store.recordDisconnectSound('nurse-a', t0);

      expect(await store.lastDisconnectSound('nurse-a'), t0);
    });

    test('prune drops sound records past retention', () async {
      await store.recordDisconnectSound('nurse-a', t0);
      await store.recordDisconnectSound(
        'nurse-b',
        t0.add(alertRetention + const Duration(days: 1)),
      );
      await store.prune(
        now: () => t0.add(alertRetention + const Duration(hours: 1)),
      );

      expect(await store.lastDisconnectSound('nurse-a'), isNull);
      expect(await store.lastDisconnectSound('nurse-b'), isNotNull);
    });

    test('a store from before version 2 gains the table on upgrade', () async {
      final dir = await Directory.systemTemp.createTemp('alerts');
      addTearDown(() => dir.delete(recursive: true));
      final path = '${dir.path}/alerts.db';
      // The version 1 schema, as the app shipped it.
      final v1 = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, _) => db.execute(
            'CREATE TABLE alerts (user_id TEXT NOT NULL, alert_id TEXT NOT NULL, '
            'alert BLOB NOT NULL, received_at INTEGER NOT NULL, '
            'delivery TEXT NOT NULL, reported INTEGER NOT NULL DEFAULT 0, '
            'PRIMARY KEY (user_id, alert_id))',
          ),
        ),
      );
      await v1.close();

      final upgraded = await AlertStore.open(
        factory: databaseFactoryFfi,
        path: path,
      );
      addTearDown(upgraded.close);
      await upgraded.recordDisconnectSound('nurse-a', t0);
      expect(await upgraded.lastDisconnectSound('nurse-a'), t0);
    });
  });
}
