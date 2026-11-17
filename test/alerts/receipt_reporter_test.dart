import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_mobile/alerts/alert_store.dart';
import 'package:pulsesync_mobile/alerts/receipt_reporter.dart';
import 'package:pulsesync_mobile/api/api_client.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fixtures.dart';

void main() {
  late AlertStore store;
  late List<List<String>> batches;
  late int Function(List<String> ids) status;
  Completer<void>? server;
  Object? networkError;

  ReceiptReporter reporter() => ReceiptReporter(
    queue: store,
    api: PulseSyncApi(
      client: MockClient((r) async {
        await server?.future;
        if (networkError case final e?) throw e;
        final ids = [
          for (final x in jsonDecode(r.body)['receipts'] as List)
            x['alert_id'] as String,
        ];
        batches.add(ids);
        return http.Response('', status(ids));
      }),
      baseUrl: Uri.parse('https://api.example.com'),
      idToken: () async => 'id-token',
    ),
    userId: 'nurse-a',
  );

  Future<void> receive(int n, {int from = 0, String user = 'nurse-a'}) async {
    for (var i = from; i < from + n; i++) {
      await store.add(
        user,
        sampleAlert(id: 'a$i')
          ..hops.receivedAt = Timestamp.fromDateTime(
            t0.add(Duration(milliseconds: i)),
          ),
        Delivery.foreground,
      );
    }
  }

  setUpAll(sqfliteFfiInit);
  setUp(() async {
    store = await AlertStore.open(
      factory: databaseFactoryFfi,
      path: inMemoryDatabasePath,
    );
    batches = [];
    status = (_) => 204;
    server = null;
    networkError = null;
  });
  tearDown(() => store.close());

  test('reports receipts in batches and marks them reported', () async {
    await receive(150);
    await reporter().report();

    expect(batches.map((b) => b.length), [100, 50]);
    expect(await store.pendingReceipts('nurse-a'), isEmpty);
  });

  test('sends each receipt with its time and delivery', () async {
    final bodies = <Object?>[];
    await receive(1);
    await ReceiptReporter(
      queue: store,
      api: PulseSyncApi(
        client: MockClient((r) async {
          bodies.add(jsonDecode(r.body));
          return http.Response('', 204);
        }),
        baseUrl: Uri.parse('https://api.example.com'),
        idToken: () async => 'id-token',
      ),
      userId: 'nurse-a',
    ).report();

    expect(bodies.single, {
      'receipts': [
        {
          'alert_id': 'a0',
          'received_at': '2026-11-16T09:30:00.000Z',
          'delivery': 'foreground',
        },
      ],
    });
  });

  test("reports only the reporter's own user's receipts", () async {
    await receive(1, user: 'nurse-b');
    await reporter().report();

    expect(batches, isEmpty);
  });

  for (final code in [401, 403, 404, 408, 413, 429, 500, 503]) {
    test('keeps receipts after a $code, for the next try', () async {
      await receive(2);
      status = (_) => code;
      await reporter().report();
      expect(await store.pendingReceipts('nurse-a'), hasLength(2));

      status = (_) => 204;
      await reporter().report();
      expect(await store.pendingReceipts('nurse-a'), isEmpty);
    });
  }

  test('keeps receipts while offline', () async {
    await receive(1);
    networkError = http.ClientException('offline');
    await reporter().report();

    expect(await store.pendingReceipts('nurse-a'), hasLength(1));
  });

  for (final code in [400, 422]) {
    test(
      "a batch refused as malformed ($code) doesn't hold up later ones",
      () async {
        await receive(100); // a0..a99, refused
        await receive(5, from: 100); // a100..a104
        status = (ids) => ids.contains('a0') ? code : 204;
        await reporter().report();

        expect(batches.map((b) => b.length), [100, 5]);
        expect(await store.pendingReceipts('nurse-a'), isEmpty);
      },
    );
  }

  test(
    'a receipt saved just after a run found none left is reported',
    () async {
      final queue = _RacingQueue();
      late ReceiptReporter r;
      r = ReceiptReporter(
        queue: queue,
        api: PulseSyncApi(
          client: MockClient((req) async {
            batches.add([
              for (final x in jsonDecode(req.body)['receipts'] as List)
                x['alert_id'] as String,
            ]);
            return http.Response('', 204);
          }),
          baseUrl: Uri.parse('https://api.example.com'),
          idToken: () async => 'id-token',
        ),
        userId: 'nurse-a',
      );
      // The moment the run first finds nothing pending, an alert arrives and
      // asks for a report, as the app does.
      queue.onFirstEmpty = () {
        queue.pending.add('late');
        r.report();
      };
      queue.pending.add('early');
      await r.report();

      expect(batches, [
        ['early'],
        ['late'],
      ]);
    },
  );

  test('concurrent calls send each receipt once', () async {
    await receive(1);
    server = Completer();
    final r = reporter();
    final runs = [r.report(), r.report()];
    server!.complete();
    await Future.wait(runs);

    expect(batches, [
      ['a0'],
    ]);
    expect(await store.pendingReceipts('nurse-a'), isEmpty);
  });
}

/// A queue in memory that can act the moment a run first finds it empty.
class _RacingQueue implements ReceiptQueue {
  final pending = <String>[];
  void Function()? onFirstEmpty;

  @override
  Future<List<PendingReceipt>> pendingReceipts(
    String userId, {
    int limit = 100,
  }) async {
    if (pending.isEmpty) {
      final hook = onFirstEmpty;
      onFirstEmpty = null;
      hook?.call();
      return [];
    }
    return [
      for (final id in pending)
        (alertId: id, receivedAt: t0, delivery: Delivery.foreground),
    ];
  }

  @override
  Future<void> markReported(String userId, Iterable<String> ids) async =>
      pending.removeWhere(ids.toSet().contains);

  @override
  Future<void> markRejected(String userId, Iterable<String> ids) =>
      markReported(userId, ids);
}
