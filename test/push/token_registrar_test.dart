import 'dart:async';
import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pulsesync_mobile/api/api_client.dart';
import 'package:pulsesync_mobile/push/token_registrar.dart';

class FakePushTokens implements PushTokens {
  bool allowed = true;
  String? token = 'fcm-1';
  int deletes = 0;
  final refreshes = StreamController<String>.broadcast();

  /// When set, requestPermission waits for it, like an open dialog.
  Completer<void>? permissionDialog;

  /// When set, deleteToken waits for it, like a dead network.
  Completer<void>? deleting;

  /// When set, deleteToken notes here when it has finished.
  List<String>? log;

  @override
  Future<bool> requestPermission() async {
    await permissionDialog?.future;
    return allowed;
  }

  @override
  Future<String?> getToken() async => token;

  @override
  Stream<String> get onTokenRefresh => refreshes.stream;

  @override
  Future<void> deleteToken() async {
    deletes++;
    await deleting?.future;
    log?.add('deleteToken done');
  }
}

void main() {
  late FakePushTokens tokens;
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
    after: after,
    stopTimeout: stopTimeout,
  );

  setUp(() {
    tokens = FakePushTokens();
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
    tokens.refreshes.add('fcm-2');
    await pumpEventQueue();

    expect(calls, ['POST fcm-1', 'POST fcm-2', 'DELETE fcm-1']);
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
    tokens.refreshes.add('fcm-2');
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
      tokens.refreshes.add('fcm-2');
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
    tokens.refreshes.add('fcm-2');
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
    tokens.refreshes.add('fcm-2');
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
}
