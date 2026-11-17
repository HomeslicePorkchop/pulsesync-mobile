import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pulsesync_mobile/api/api_client.dart';
import 'package:pulsesync_mobile/api/models.dart';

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

  group('reads', () {
    test('follows and setFollows', () async {
      final client = api(
        (r) async => http.Response(
          jsonEncode({
            'patient_ids': ['p1'],
            'wards': ['ICU'],
          }),
          200,
        ),
      );
      final f = await client.follows();
      expect(f.patientIds, ['p1']);
      expect(f.wards, ['ICU']);
      await client.setFollows(f);
      expect(requests.last.method, 'PUT');
      expect(requests.last.url.path, '/gw/v1/me/follows');
      expect(jsonDecode(requests.last.body), {
        'patient_ids': ['p1'],
        'wards': ['ICU'],
      });
    });

    test('encodes IDs in the path and sends no body on a GET', () async {
      final client = api(
        (r) async => http.Response(jsonEncode({'thresholds': []}), 200),
      );
      await client.thresholds('pat/1 ?x');
      final r = requests.single;
      expect(r.method, 'GET');
      expect(
        r.url.toString(),
        'https://api.example.com/gw/v1/patients/pat%2F1%20%3Fx/thresholds',
      );
      expect(r.headers.containsKey('Content-Type'), isFalse);
      expect(r.headers['Authorization'], 'Bearer id-token');
    });

    test('patients and wards', () async {
      final client = api(
        (r) async => http.Response(
          jsonEncode(
            r.url.path.endsWith('wards')
                ? {
                    'wards': [
                      {'name': 'ICU', 'patients': 2},
                    ],
                  }
                : {
                    'patients': [
                      {
                        'id': 'p1',
                        'display_name': '',
                        'ward': null,
                        'device_ids': ['d1'],
                      },
                    ],
                  },
          ),
          200,
        ),
      );
      expect((await client.wards()).single.name, 'ICU');
      final p = (await client.patients()).single;
      expect(p.name, 'p1'); // no display name: the ID
      expect(p.ward, isNull);
      expect(p.deviceIds, ['d1']);
    });

    test('history asks from a time, in UTC', () async {
      final client = api(
        (r) async => http.Response(
          jsonEncode({
            'from': '2026-11-16T09:00:00Z',
            'to': '2026-11-16T09:15:00.000300500Z',
            'bucket_seconds': 1,
            'points': [
              {
                't': '2026-11-16T09:00:00Z',
                'count': 2,
                'heart_rate': {'avg': 70, 'min': 68, 'max': 72},
                'spo2': null,
                'temperature': null,
              },
            ],
          }),
          200,
        ),
      );
      final h = await client.history('p1', DateTime.utc(2026, 11, 16, 9));
      expect(
        requests.single.url.queryParameters['from'],
        '2026-11-16T09:00:00.000Z',
      );
      expect(h.points.single.vitals.keys, [VitalKey.heartRate]);
      expect(h.to, '2026-11-16T09:15:00.000300500Z');
    });

    test('a 429 carries its Retry-After', () async {
      final client = api(
        (_) async => http.Response(
          jsonEncode({'message': 'API rate limit exceeded'}),
          429,
          headers: {'retry-after': '7'},
        ),
      );
      await expectLater(
        client.wards(),
        throwsA(
          isA<ApiException>().having(
            (e) => e.retryAfter,
            'retryAfter',
            const Duration(seconds: 7),
          ),
        ),
      );
    });

    test('a reply of the wrong shape is a clean error', () async {
      final client = api((_) async => http.Response('{"nope": 1}', 200));
      await expectLater(client.wards(), throwsA(isA<ApiException>()));
    });
  });

  test('refuses an ID that would move the request to another path', () async {
    final client = api((_) async => http.Response('{"thresholds": []}', 200));
    for (final id in ['..', '.']) {
      await expectLater(client.thresholds(id), throwsArgumentError);
    }
    expect(requests, isEmpty);
  });

  test(
    'drops a history point holding a number JSON can only call infinite',
    () async {
      final client = api(
        (_) async => http.Response(
          '{"from": "2026-11-16T09:00:00Z", "to": "2026-11-16T09:15:00Z", '
          '"bucket_seconds": 1, "points": ['
          '{"t": "2026-11-16T09:00:00Z", "count": 1, "heart_rate": {"avg": 1e400, "min": 1, "max": 2}, "spo2": null, "temperature": null},'
          '{"t": "2026-11-16T09:00:01Z", "count": 1, "heart_rate": {"avg": 70, "min": 70, "max": 70}, "spo2": null, "temperature": null}'
          ']}',
          200,
        ),
      );
      final h = await client.history('p1', DateTime.utc(2026, 11, 16, 9));
      expect(h.points, hasLength(1));
      expect(h.points.single.vitals[VitalKey.heartRate]!.avg, 70);
    },
  );
}
