import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pulsesync_mobile/api/api_client.dart';

void main() {
  late List<http.Request> requests;

  PulseSyncApi api(
    MockClientHandler handler, {
    String? idToken = 'id-token',
    Duration timeout = const Duration(seconds: 15),
  }) {
    requests = [];
    return PulseSyncApi(
      client: MockClient((r) {
        requests.add(r);
        return handler(r);
      }),
      baseUrl: Uri.parse('https://api.example.com/gw'),
      idToken: () async => idToken,
      timeout: timeout,
    );
  }

  test('registers a token as android with the ID token', () async {
    await api((_) async => http.Response('', 204)).registerFcmToken('fcm-1');

    final r = requests.single;
    expect(r.method, 'POST');
    expect(r.url.toString(), 'https://api.example.com/gw/v1/me/fcm-tokens');
    expect(r.headers['Authorization'], 'Bearer id-token');
    expect(r.headers['Content-Type'], startsWith('application/json'));
    expect(jsonDecode(r.body), {'token': 'fcm-1', 'platform': 'android'});
  });

  test('unregisters a token without a platform', () async {
    await api((_) async => http.Response('', 204)).unregisterFcmToken('fcm-1');

    final r = requests.single;
    expect(r.method, 'DELETE');
    expect(r.url.path, '/gw/v1/me/fcm-tokens');
    expect(jsonDecode(r.body), {'token': 'fcm-1'});
  });

  test("doesn't call the API when no one is signed in", () async {
    final client = api((_) async => http.Response('', 204), idToken: null);

    await expectLater(
      client.registerFcmToken('fcm-1'),
      throwsA(isA<ApiException>().having((e) => e.status, 'status', 401)),
    );
    expect(requests, isEmpty);
  });

  test("throws the API's error code and message", () async {
    final client = api(
      (_) async => http.Response(
        jsonEncode({
          'error': 'forbidden',
          'message': "this user isn't allowed",
        }),
        403,
      ),
    );

    await expectLater(
      client.registerFcmToken('fcm-1'),
      throwsA(
        isA<ApiException>()
            .having((e) => e.status, 'status', 403)
            .having((e) => e.code, 'code', 'forbidden')
            .having((e) => e.message, 'message', "this user isn't allowed"),
      ),
    );
  });

  test('copes with an error body that isn\'t JSON', () async {
    final client = api(
      (_) async => http.Response('<html>Bad Gateway</html>', 502),
    );

    await expectLater(
      client.registerFcmToken('fcm-1'),
      throwsA(
        isA<ApiException>()
            .having((e) => e.status, 'status', 502)
            .having((e) => e.code, 'code', isNull),
      ),
    );
  });

  test('times out a request that never answers', () async {
    final client = api(
      (_) => Completer<http.Response>().future,
      timeout: const Duration(milliseconds: 10),
    );

    await expectLater(
      client.registerFcmToken('fcm-1'),
      throwsA(isA<TimeoutException>()),
    );
  });
}
