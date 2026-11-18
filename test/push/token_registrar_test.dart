import 'dart:async';
import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pulsesync_mobile/api/api_client.dart';
import 'package:pulsesync_mobile/push/token_cleanup.dart';
import 'package:pulsesync_mobile/push/token_registrar.dart';

import 'fakes.dart';

void main() {
  late FakePushTokens tokens;
  late FakePendingDelete pending;
  late List<String> calls;
  late int status;
  late Object? networkError;

  /// When set, requests wait for it before the server answers.
  Completer<void>? server;

  TokenRegistrar registrar({
    Future<void>? after,
    Duration stopTimeout = const Duration(seconds: 20),
  }) => TokenRegistrar(
    api: PulseSyncApi(
      client: MockClient((r) async {
        await server?.future;
        if (networkError case final e?) throw e;
        calls.add('${r.method} ${jsonDecode(r.body)['token']}');
        return status < 300
            ? http.Response('', status)
            : http.Response(
                jsonEncode({'error': 'forbidden', 'message': 'no'}),
                status,
              );
      }),
      baseUrl: Uri.parse('https://api.example.com'),
      idToken: () async => 'id-token',
    ),
    tokens: tokens,
    pending: pending,
    after: after,
    stopTimeout: stopTimeout,
  );

  /// FCM rotating the token: getToken now gives it, and it's reported.
  void rotate(String token) {
    tokens.token = token;
    tokens.refreshes.add(token);
  }

  setUp(() {
    tokens = FakePushTokens();
    pending = FakePendingDelete();
    calls = [];
    status = 204;
    networkError = null;
    server = null;
  });

  test('registers the token on start', () async {
    final r = registrar();
    await r.start();

    expect(calls, ['POST fcm-1']);
    expect(
      r.status.value,
      isA<Registered>().having((s) => s.notificationsAllowed, 'allowed', true),
    );
  });

  test('registers even when notifications are denied, and says so', () async {
    tokens.allowed = false;
    final r = registrar();
    await r.start();

    expect(calls, ['POST fcm-1']);
    expect(
      r.status.value,
      isA<Registered>().having((s) => s.notificationsAllowed, 'allowed', false),
    );
  });

  test('explains a 403 and can retry', () async {
    status = 403;
    final r = registrar();
    await r.start();
    expect(
      r.status.value,
      isA<RegistrationFailed>().having(
        (s) => s.message,
        'message',
        contains('staff'),
      ),
    );

    status = 204;
    await r.start();
    expect(r.status.value, isA<Registered>());
    expect(calls, ['POST fcm-1', 'POST fcm-1']);
  });

  test('says to check the connection when offline', () async {
    networkError = http.ClientException('Connection refused');
    final r = registrar();
    await r.start();

    expect(
      r.status.value,
      isA<RegistrationFailed>().having(
        (s) => s.message,
        'message',
        contains('connection'),
      ),
    );
  });

  test('fails when FCM has no token', () async {
    tokens.token = null;
    final r = registrar();
    await r.start();

    expect(calls, isEmpty);
    expect(r.status.value, isA<RegistrationFailed>());
  });

  test('registers a rotated token and unregisters the old one', () async {
    final r = registrar();
    await r.start();
    rotate('fcm-2');
    await pumpEventQueue();

    expect(calls, ['POST fcm-1', 'POST fcm-2', 'DELETE fcm-1']);
  });

  test("FCM's report of the token registered doesn't fetch it", () async {
    final r = registrar();
    await r.start();
    tokens.refreshes.add('fcm-1');
    await pumpEventQueue();

    expect(tokens.gets, 1);
    expect(r.status.value, isA<Registered>());
  });

  test('a rotation FCM then has no token for is a failure', () async {
    final r = registrar();
    await r.start();
    tokens.token = null;
    tokens.refreshes.add('fcm-2');
    await pumpEventQueue();

    expect(calls, ['POST fcm-1']);
    expect(r.status.value, isA<RegistrationFailed>());
  });

  test("doesn't register FCM's first token twice", () async {
    server = Completer();
    final r = registrar();
    final starting = r.start();
    await pumpEventQueue();
    // getToken on a fresh install also fires onTokenRefresh.
    tokens.refreshes.add('fcm-1');
    server!.complete();
    await starting;
    await pumpEventQueue();

    expect(calls, ['POST fcm-1']);
  });

  test('a retry after a failed rotation unregisters the old token', () async {
    final r = registrar();
    await r.start();
    status = 503;
    rotate('fcm-2');
    await pumpEventQueue();
    expect(r.status.value, isA<RegistrationFailed>());

    status = 204;
    tokens.token = 'fcm-2';
    await r.start();

    // The failed rotation, then the retry.
    expect(calls, ['POST fcm-1', 'POST fcm-2', 'POST fcm-2', 'DELETE fcm-1']);
    expect(r.status.value, isA<Registered>());
  });

  test(
    'stop unregisters and deletes the token, and ignores later rotations',
    () async {
      final r = registrar();
      await r.start();
      await r.stop();
      rotate('fcm-2');
      await pumpEventQueue();

      expect(calls, ['POST fcm-1', 'DELETE fcm-1']);
      expect(tokens.deletes, 1);
    },
  );

  test('stop still deletes the token when unregistering fails', () async {
    final r = registrar();
    await r.start();
    status = 503;
    await r.stop();

    expect(tokens.deletes, 1);
  });

  test(
    'stop during a registration waits for it and unregisters the token',
    () async {
      server = Completer();
      final r = registrar();
      final starting = r.start();
      await pumpEventQueue();
      final stopping = r.stop();
      server!.complete();
      await Future.wait([starting, stopping]);

      expect(calls, ['POST fcm-1', 'DELETE fcm-1']);
      expect(tokens.deletes, 1);
    },
  );

  test("stop during the permission dialog doesn't register at all", () async {
    tokens.permissionDialog = Completer();
    final r = registrar();
    final starting = r.start();
    await pumpEventQueue();
    final stopping = r.stop();
    tokens.permissionDialog!.complete();
    await Future.wait([starting, stopping]);
    rotate('fcm-2');
    await pumpEventQueue();

    expect(calls, isEmpty);
    expect(tokens.deletes, 1);
  });

  test('stopping twice stops once', () async {
    final r = registrar();
    await r.start();
    await Future.wait([r.stop(), r.stop()]);
    await r.stop();

    expect(calls, ['POST fcm-1', 'DELETE fcm-1']);
    expect(tokens.deletes, 1);
  });

  test("stop gives up waiting so sign-out isn't stuck", () async {
    tokens.deleting = Completer();
    final r = registrar(stopTimeout: const Duration(milliseconds: 10));
    await r.start();

    await r.stop().timeout(const Duration(seconds: 1));
    expect(r.isStopped, isTrue);
    // A retry returns at once instead of waiting again.
    await r.stop().timeout(const Duration(milliseconds: 5));

    tokens.deleting!.complete();
    await r.stopped;
    expect(calls, ['POST fcm-1', 'DELETE fcm-1']);
    expect(tokens.deletes, 1);
  });

  test(
    "the next user's registrar waits for the last user's late stop",
    () async {
      tokens.deleting = Completer();
      tokens.log = calls;
      final first = registrar(stopTimeout: const Duration(milliseconds: 10));
      await first.start();
      await first.stop();

      final next = registrar(after: first.stopped);
      final starting = next.start();
      await pumpEventQueue();
      expect(calls, ['POST fcm-1', 'DELETE fcm-1']);
      expect(next.status.value, isA<Registering>());

      // The delete lands first; FCM then gives the device a new token.
      tokens.token = 'fcm-2';
      tokens.deleting!.complete();
      await starting;
      expect(calls, [
        'POST fcm-1',
        'DELETE fcm-1',
        'deleteToken done',
        'POST fcm-2',
      ]);
      expect(next.status.value, isA<Registered>());
    },
  );

  test("a failed stop before doesn't block the next registrar", () async {
    final r = registrar(after: Future.error(StateError('stop failed')));
    await r.start();

    expect(calls, ['POST fcm-1']);
    expect(r.status.value, isA<Registered>());
  });

  test('stop during a rotation unregisters both tokens', () async {
    final r = registrar();
    await r.start();
    server = Completer();
    rotate('fcm-2');
    await pumpEventQueue();
    final stopping = r.stop();
    server!.complete();
    await stopping;

    expect(calls, ['POST fcm-1', 'POST fcm-2', 'DELETE fcm-1', 'DELETE fcm-2']);
    expect(tokens.deletes, 1);
  });

  test(
    'says to check the connection when the ID token needs a network',
    () async {
      final r = TokenRegistrar(
        api: PulseSyncApi(
          client: MockClient((_) async => http.Response('', 204)),
          baseUrl: Uri.parse('https://api.example.com'),
          idToken: () async =>
              throw FirebaseAuthException(code: 'network-request-failed'),
        ),
        tokens: tokens,
        pending: pending,
      );
      await r.start();

      expect(
        r.status.value,
        isA<RegistrationFailed>().having(
          (s) => s.message,
          'message',
          contains('connection'),
        ),
      );
    },
  );

  test("start after stop doesn't register", () async {
    final r = registrar();
    await r.stop();
    await r.start();

    expect(calls, isEmpty);
  });

  group('a delete owed after sign-out (#4)', () {
    test('a stop that fails to delete the token records it', () async {
      tokens.deleteError = http.ClientException('offline');
      final r = registrar();
      await r.start();
      await r.stop();

      expect(pending.pending, isTrue);
    });

    test('a stop whose delete times out records it', () async {
      tokens.deleting = Completer();
      final r = TokenRegistrar(
        api: PulseSyncApi(
          client: MockClient((_) async => http.Response('', 204)),
          baseUrl: Uri.parse('https://api.example.com'),
          idToken: () async => 'id-token',
          // Bounds the delete too.
          timeout: const Duration(milliseconds: 10),
        ),
        tokens: tokens,
        pending: pending,
      );
      await r.start();
      await r.stop();
      await r.stopped;

      expect(pending.pending, isTrue);
    });

    test('a stop that deletes the token clears an earlier record', () async {
      pending.pending = true;
      final r = registrar();
      await r.stop();

      expect(pending.pending, isFalse);
    });

    test('registering the token clears an earlier record', () async {
      pending.pending = true;
      final r = registrar();
      await r.start();

      expect(pending.pending, isFalse);
    });

    test('the next start does an owed delete before fetching a token, '
        'even if registering then fails', () async {
      pending.pending = true;
      status = 503;
      tokens.log = calls;
      final r = registrar();
      await r.start();

      expect(calls, ['deleteToken done', 'POST fcm-1']);
      expect(pending.pending, isFalse);
      expect(r.status.value, isA<RegistrationFailed>());
    });

    test("a start whose owed delete fails still registers", () async {
      pending.pending = true;
      tokens.deleteError = http.ClientException('offline');
      final r = registrar();
      await r.start();

      expect(calls, ['POST fcm-1']);
      // Registered: the backend now maps the token to this user alone.
      expect(r.status.value, isA<Registered>());
      expect(pending.pending, isFalse);
    });

    test('nothing owed, nothing deleted on start', () async {
      final r = registrar();
      await r.start();

      expect(tokens.deletes, 0);
    });

    test('a stop records the delete before it can hang', () async {
      tokens.deleting = Completer();
      final r = registrar(stopTimeout: const Duration(milliseconds: 10));
      await r.start();
      await r.stop();
      // Sign-out has gone ahead with the delete still running; the app may
      // be killed now.
      expect(pending.pending, isTrue);

      tokens.deleting!.complete();
      await r.stopped;
      expect(pending.pending, isFalse);
    });

    test('a stop records the delete at once, even behind a start', () async {
      server = Completer();
      final r = registrar(stopTimeout: const Duration(milliseconds: 10));
      final starting = r.start();
      await pumpEventQueue();
      // The start is stuck registering; sign-out goes ahead.
      await r.stop();
      expect(pending.pending, isTrue);

      // The registration lands late, but mustn't clear the stop's marker.
      tokens.deleteError = http.ClientException('offline');
      server!.complete();
      await starting;
      await r.stopped;
      expect(calls, ['POST fcm-1', 'DELETE fcm-1']);
      // Never cleared in between, in case the app is killed there.
      expect(pending.writes, ['mark', 'mark']);
    });

    test("an owed delete settled after a stop began doesn't clear its "
        'marker', () async {
      pending.pending = true;
      tokens.deleting = Completer();
      // The start's delete succeeds; the stop's then fails.
      tokens.deleteOutcomes.addAll([null, http.ClientException('offline')]);
      final r = registrar(stopTimeout: const Duration(milliseconds: 10));
      final starting = r.start();
      await pumpEventQueue();
      await r.stop();
      tokens.deleting!.complete();
      await starting;
      await r.stopped;

      expect(pending.writes, ['mark', 'mark']);
    });

    test(
      "a rotation reported during a delete isn't registered before it lands",
      () async {
        final ordered = OrderedPushTokens(tokens);
        final r = TokenRegistrar(
          api: PulseSyncApi(
            client: MockClient((req) async {
              calls.add('${req.method} ${jsonDecode(req.body)['token']}');
              return http.Response('', 204);
            }),
            baseUrl: Uri.parse('https://api.example.com'),
            idToken: () async => 'id-token',
          ),
          tokens: ordered,
          pending: pending,
        );
        await r.start();
        // A delete still running natively (Dart gave up on it).
        final deleting = tokens.deleting = Completer();
        unawaited(ordered.deleteToken());
        await pumpEventQueue();
        // FCM reports a token that delete is about to kill.
        tokens.refreshes.add('fcm-doomed');
        await pumpEventQueue();
        expect(calls, ['POST fcm-1']);

        // Once it has landed, FCM's current token is a fresh one.
        tokens.token = 'fcm-2';
        deleting.complete();
        await pumpEventQueue();
        expect(calls, ['POST fcm-1', 'POST fcm-2', 'DELETE fcm-1']);
      },
    );

    test("a marker that can't be written doesn't fail a start", () async {
      final r = TokenRegistrar(
        api: PulseSyncApi(
          client: MockClient((_) async => http.Response('', 204)),
          baseUrl: Uri.parse('https://api.example.com'),
          idToken: () async => 'id-token',
        ),
        tokens: tokens,
        pending: _BrokenPendingDelete(),
      );
      await r.start();

      expect(r.status.value, isA<Registered>());
    });

    test("a marker that can't be written doesn't stop the delete", () async {
      final r = TokenRegistrar(
        api: PulseSyncApi(
          client: MockClient((_) async => http.Response('', 204)),
          baseUrl: Uri.parse('https://api.example.com'),
          idToken: () async => 'id-token',
        ),
        tokens: tokens,
        pending: _BrokenPendingDelete(),
      );
      await r.start();
      await r.stop();
      await r.stopped;

      expect(tokens.deletes, 1);
    });
  });
}

class _BrokenPendingDelete implements PendingDelete {
  @override
  Future<bool> isPending() async => throw StateError('disk');

  @override
  Future<void> mark() async => throw StateError('disk');

  @override
  Future<void> clear() async => throw StateError('disk');
}
