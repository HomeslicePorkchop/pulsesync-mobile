import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pulsesync_mobile/api/api_client.dart';
import 'package:pulsesync_mobile/push/token_cleanup.dart';
import 'package:pulsesync_mobile/push/token_registrar.dart';
import 'package:http/testing.dart';

import 'fakes.dart';

void main() {
  late FakePushTokens tokens;
  late FakePendingDelete pending;
  late TokenCleanup cleanup;

  setUp(() {
    tokens = FakePushTokens();
    pending = FakePendingDelete();
    cleanup = TokenCleanup(tokens: tokens, pending: pending);
  });

  tearDown(() => cleanup.dispose());

  test('a delete owed at launch is retried, and the record cleared', () {
    fakeAsync((async) {
      pending.pending = true;
      cleanup.resume();
      async.flushMicrotasks();

      expect(tokens.deletes, 1);
      expect(pending.pending, isFalse);
    });
  });

  test('does nothing when no delete is owed', () {
    fakeAsync((async) {
      cleanup.resume();
      async.elapse(const Duration(hours: 1));

      expect(tokens.deletes, 0);
    });
  });

  test('keeps retrying while offline, backing off, until it works', () {
    fakeAsync((async) {
      pending.pending = true;
      tokens.deleteError = http.ClientException('offline');
      cleanup.resume();
      async.flushMicrotasks();
      expect(tokens.deletes, 1);

      // 30 s, then 60 s.
      async.elapse(const Duration(seconds: 30));
      expect(tokens.deletes, 2);
      async.elapse(const Duration(seconds: 59));
      expect(tokens.deletes, 2);
      async.elapse(const Duration(seconds: 1));
      expect(tokens.deletes, 3);
      expect(pending.pending, isTrue);

      // The network is back.
      tokens.deleteError = null;
      async.elapse(const Duration(seconds: 120));
      expect(tokens.deletes, 4);
      expect(pending.pending, isFalse);

      async.elapse(const Duration(hours: 1));
      expect(tokens.deletes, 4);
    });
  });

  test('the backoff stops growing at five minutes', () {
    fakeAsync((async) {
      pending.pending = true;
      tokens.deleteError = http.ClientException('offline');
      cleanup.resume();
      // 30 + 60 + 120 + 240 s, then every 300 s.
      async.elapse(const Duration(seconds: 450));
      expect(tokens.deletes, 5);
      async.elapse(const Duration(seconds: 300));
      expect(tokens.deletes, 6);
      async.elapse(const Duration(seconds: 300));
      expect(tokens.deletes, 7);
    });
  });

  test('a delete that hangs counts as failed and is retried', () {
    fakeAsync((async) {
      pending.pending = true;
      tokens.deleting = Completer();
      cleanup.resume();
      async.elapse(const Duration(seconds: 15));
      expect(pending.pending, isTrue);

      tokens.deleting = null;
      async.elapse(const Duration(seconds: 30));
      expect(tokens.deletes, 2);
      expect(pending.pending, isFalse);
    });
  });

  test('retryNow (the app coming to the front) retries at once', () {
    fakeAsync((async) {
      pending.pending = true;
      tokens.deleteError = http.ClientException('offline');
      cleanup.resume();
      async.flushMicrotasks();
      expect(tokens.deletes, 1);

      tokens.deleteError = null;
      cleanup.retryNow();
      async.flushMicrotasks();
      expect(tokens.deletes, 2);
      expect(pending.pending, isFalse);
    });
  });

  test('retryNow joins an attempt already in flight', () {
    fakeAsync((async) {
      pending.pending = true;
      tokens.deleting = Completer();
      cleanup.resume();
      async.flushMicrotasks();
      cleanup.retryNow();
      cleanup.retryNow();
      tokens.deleting!.complete();
      async.flushMicrotasks();

      expect(tokens.deletes, 1);
      expect(pending.pending, isFalse);
    });
  });

  test("a sign-in pauses the retries; the new user's token is safe", () {
    fakeAsync((async) {
      pending.pending = true;
      tokens.deleteError = http.ClientException('offline');
      cleanup.resume();
      async.flushMicrotasks();
      cleanup.pause();
      cleanup.retryNow();
      async.elapse(const Duration(hours: 1));

      expect(tokens.deletes, 1);
    });
  });

  test('pause waits for a delete in flight', () {
    fakeAsync((async) {
      pending.pending = true;
      tokens.deleting = Completer();
      cleanup.resume();
      async.flushMicrotasks();
      var waited = false;
      cleanup.pause().then((_) => waited = true);
      async.flushMicrotasks();
      expect(waited, isFalse);

      tokens.deleting!.complete();
      async.flushMicrotasks();
      expect(waited, isTrue);
      expect(pending.pending, isFalse);
    });
  });

  test("before resume (someone's signed in) it doesn't retry", () {
    fakeAsync((async) {
      pending.pending = true;
      cleanup.retryNow();
      async.elapse(const Duration(hours: 1));

      expect(tokens.deletes, 0);
    });
  });

  test("waits for the last user's stop, which records the delete", () {
    fakeAsync((async) {
      final stopped = Completer<void>();
      cleanup.resume(after: stopped.future);
      async.flushMicrotasks();
      expect(tokens.deletes, 0);

      // The stop's own delete failed, so it recorded one as owed.
      pending.pending = true;
      stopped.complete();
      async.flushMicrotasks();
      expect(tokens.deletes, 1);
      expect(pending.pending, isFalse);
    });
  });

  test('a sign-in before the last stop finishes cancels the retry', () {
    fakeAsync((async) {
      pending.pending = true;
      final stopped = Completer<void>();
      cleanup.resume(after: stopped.future);
      cleanup.pause();
      stopped.complete();
      async.elapse(const Duration(hours: 1));

      expect(tokens.deletes, 0);
    });
  });

  test("a record that can't be read is retried later", () {
    fakeAsync((async) {
      final broken = _FlakyPendingDelete();
      final c = TokenCleanup(tokens: tokens, pending: broken);
      c.resume();
      async.flushMicrotasks();
      expect(tokens.deletes, 0);

      broken.readable = true;
      async.elapse(const Duration(seconds: 30));
      expect(tokens.deletes, 1);
      expect(broken.pending, isFalse);
      c.dispose();
    });
  });

  group('handing over to the next user', () {
    late List<String> log;

    TokenRegistrar nextUser(PushTokens tokens) => TokenRegistrar(
      api: PulseSyncApi(
        client: MockClient((r) async {
          log.add('${r.method} registered');
          return http.Response('', 204);
        }),
        baseUrl: Uri.parse('https://api.example.com'),
        idToken: () async => 'id-token',
      ),
      tokens: tokens,
      pending: pending,
      after: cleanup.pause(),
    );

    setUp(() {
      log = [];
      tokens.log = log;
    });

    test('waits for a retry in flight, then registers a new token', () async {
      pending.pending = true;
      tokens.deleting = Completer();
      cleanup.resume();
      await pumpEventQueue();

      final r = nextUser(tokens);
      final starting = r.start();
      await pumpEventQueue();
      expect(log, isEmpty);

      tokens.token = 'fcm-2';
      tokens.deleting!.complete();
      await starting;
      expect(log, ['deleteToken done', 'POST registered']);
      expect(pending.pending, isFalse);
    });

    test(
      "a delete that timed out in Dart can't kill the next user's token",
      () async {
        pending.pending = true;
        final first = tokens.deleting = Completer();
        final ordered = OrderedPushTokens(tokens);
        final c = TokenCleanup(
          tokens: ordered,
          pending: pending,
          attemptTimeout: const Duration(milliseconds: 10),
        );
        c.resume();
        await pumpEventQueue();
        // Dart has given up on it; natively it's still running.
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(log, isEmpty);

        // The next user's own delete goes through at once and clears the
        // marker, so only the ordering can hold up their getToken.
        tokens.deleting = null;
        final r = TokenRegistrar(
          api: PulseSyncApi(
            client: MockClient((_) async {
              log.add('POST registered');
              return http.Response('', 204);
            }),
            baseUrl: Uri.parse('https://api.example.com'),
            idToken: () async => 'id-token',
          ),
          tokens: ordered,
          pending: pending,
          after: c.pause(),
        );
        final starting = r.start();
        await pumpEventQueue();
        expect(log, ['deleteToken done']);
        expect(pending.pending, isFalse);

        // The late delete lands; only then is a (new) token fetched.
        tokens.token = 'fcm-2';
        first.complete();
        await starting;
        expect(log, [
          'deleteToken done',
          'deleteToken done',
          'POST registered',
        ]);
        expect(r.status.value, isA<Registered>());
        c.dispose();
      },
    );
  });
}

class _FlakyPendingDelete extends FakePendingDelete {
  _FlakyPendingDelete() {
    pending = true;
  }

  bool readable = false;

  @override
  Future<bool> isPending() async =>
      readable ? pending : throw StateError('disk');
}
