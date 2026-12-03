import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_mobile/alerts/alert_store.dart';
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
    expect((await store.byId('nurse-a', 'c'))!.alertId, 'c');
    expect(await store.byId('nurse-a', 'nope'), isNull);
  });

  test(
    'an alert an older build saved whole comes back cut to a push',
    () async {
      // add saves sampleAlert, patient and reading included, as builds before
      // #10 could.
      await add('a', 1);

      for (final a in [
        (await store.recent('nurse-a')).single,
        (await store.byId('nurse-a', 'a'))!,
      ]) {
        expect(a.patientId, isEmpty);
        expect(a.hasValue(), isFalse);
        expect(a.hasThreshold(), isFalse);
        expect(
          a.hops.receivedAt.toDateTime(),
          t0.add(const Duration(seconds: 1)),
        );
      }
    },
  );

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
}
