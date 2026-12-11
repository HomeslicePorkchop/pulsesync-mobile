import 'dart:convert';

import 'package:http/http.dart' as http;

import '../alerts/alert_store.dart';
import 'models.dart';

/// Returns a current Firebase ID token for the signed-in user, or null when
/// no one is signed in.
typedef IdTokenSource = Future<String?> Function();

/// A failed API request. [code] is the API's error code (such as
/// "forbidden"), or null when the response didn't have one.
class ApiException implements Exception {
  const ApiException(this.status, this.code, this.message, {this.retryAfter});

  final int status;
  final String? code;
  final String message;

  /// How long a 429 (or 503) asked the client to wait, if it said.
  final Duration? retryAfter;

  @override
  String toString() => 'ApiException($status, $code): $message';
}

/// Calls the PulseSync REST API as the signed-in user.
class PulseSyncApi {
  PulseSyncApi({
    required this._client,
    required this._baseUrl,
    required this._idToken,
    this.timeout = const Duration(seconds: 15),
  });

  final http.Client _client;
  final Uri _baseUrl;
  final IdTokenSource _idToken;
  final Duration timeout;

  /// Registers this device's FCM token so the user's alerts reach it.
  Future<void> registerFcmToken(String token) => _send(
    'POST',
    '/v1/me/fcm-tokens',
    {'token': token, 'platform': 'android'},
  );

  /// Unregisters an FCM token, so alerts stop reaching it.
  Future<void> unregisterFcmToken(String token) =>
      _send('DELETE', '/v1/me/fcm-tokens', {'token': token});

  /// Reports when this phone received alerts, for the per-hop latency of
  /// Experiment 1. received_at is the phone's clock, in RFC 3339 UTC;
  /// delivery says whether it includes starting the app (see [Delivery]).
  Future<void> reportAlertReceipts(List<PendingReceipt> receipts) =>
      _send('POST', '/v1/me/alert-receipts', {
        'receipts': [
          for (final r in receipts)
            {
              'alert_id': r.alertId,
              'received_at': r.receivedAt.toUtc().toIso8601String(),
              'delivery': r.delivery.name,
            },
        ],
      });

  /// The patients and wards the user follows.
  Future<Follows> follows() async =>
      Follows.fromJson(await _json('GET', ['v1', 'me', 'follows']));

  /// Replaces what the user follows; returns what's now stored.
  Future<Follows> setFollows(Follows follows) async => Follows.fromJson(
    await _json('PUT', ['v1', 'me', 'follows'], body: follows.toJson()),
  );

  Future<List<Ward>> wards() async => [
    for (final w in _list(await _json('GET', ['v1', 'wards']), 'wards'))
      Ward.fromJson(w),
  ];

  /// Every patient, or only those in [ward], following the API's pages (at
  /// most 1,000 each, #36).
  Future<List<Patient>> patients({String? ward}) async {
    final patients = <Patient>[];
    String? after;
    for (var page = 0; page < _maxPatientPages; page++) {
      // Each page repeats the first page's filter, as the API requires.
      final query = {'ward': ?ward, 'after': ?after};
      final json = await _json('GET', [
        'v1',
        'patients',
      ], query: query.isEmpty ? null : query);
      for (final p in _list(json, 'patients')) {
        patients.add(Patient.fromJson(p));
      }
      // _list has checked it's a map. `next` is required: a reply without it
      // must not pass for the last page, or the list is cut short (#36).
      final reply = json as Map<String, dynamic>;
      if (!reply.containsKey('next')) throw _badReply();
      final next = reply['next'];
      if (next == null) return patients;
      // A cursor that doesn't move would page forever. Longer loops end at
      // the page cap below.
      if (next is! String || next.isEmpty || next == after) throw _badReply();
      after = next;
    }
    throw ApiException(
      200,
      null,
      'the API sent more than $_maxPatientPages pages of patients',
    );
  }

  /// A safety bound only (a million patients at 1,000 a page), so a server
  /// that keeps inventing cursors can't keep the app paging forever.
  static const _maxPatientPages = 1000;

  /// One patient.
  Future<Patient> patient(String id) async {
    final json = await _json('GET', ['v1', 'patients', id]);
    if (json is! Map<String, dynamic>) throw _badReply();
    return Patient.fromJson(json);
  }

  static ApiException _badReply() =>
      ApiException(200, null, 'the API sent a bad reply');

  /// The alert rules in force for a patient.
  Future<List<Threshold>> thresholds(String patientId) async => [
    for (final r in _list(
      await _json('GET', ['v1', 'patients', patientId, 'thresholds']),
      'thresholds',
    ))
      Threshold.fromJson(r),
  ];

  /// A patient's vitals from `from` up to now, in buckets the API picks.
  Future<HistoryReply> history(String patientId, DateTime from) async =>
      HistoryReply.fromJson(
        await _json(
          'GET',
          ['v1', 'patients', patientId, 'telemetry'],
          query: {'from': from.toUtc().toIso8601String()},
        ),
      );

  Future<void> _send(String method, String path, Object body) => _json(
    method,
    path.split('/').where((s) => s.isNotEmpty).toList(),
    body: body,
  );

  /// Sends a request to the path's segments (each URL-encoded) and returns
  /// the decoded JSON body, or null for an empty one.
  Future<Object?> _json(
    String method,
    List<String> segments, {
    Object? body,
    Map<String, String>? query,
  }) async {
    // Segments are percent-encoded, but "." and ".." aren't: as an ID they
    // would move the request to another path.
    if (segments.any((s) => s == '.' || s == '..' || s.isEmpty)) {
      throw ArgumentError.value(
        segments.join('/'),
        'segments',
        'bad path segment',
      );
    }
    final idToken = await _idToken();
    if (idToken == null) {
      throw const ApiException(401, 'unauthenticated', 'no one is signed in');
    }
    final url = _baseUrl.replace(
      pathSegments: [
        ..._baseUrl.pathSegments.where((s) => s.isNotEmpty),
        ...segments,
      ],
      queryParameters: query,
    );
    final request = http.Request(method, url)
      ..headers['Authorization'] = 'Bearer $idToken';
    if (body != null) {
      request
        ..headers['Content-Type'] = 'application/json'
        ..body = jsonEncode(body);
    }
    final response = await http.Response.fromStream(
      await _client.send(request).timeout(timeout),
    ).timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _errorFrom(response);
    }
    if (response.body.isEmpty) return null;
    try {
      return jsonDecode(response.body);
    } on FormatException {
      throw ApiException(response.statusCode, null, 'the API sent a bad reply');
    }
  }

  static List<Map<String, dynamic>> _list(Object? json, String key) {
    final items = json is Map<String, dynamic> ? json[key] : null;
    if (items is! List) {
      throw ApiException(200, null, 'the API sent a bad reply');
    }
    return items.whereType<Map<String, dynamic>>().toList();
  }

  static ApiException _errorFrom(http.Response response) {
    try {
      final body = jsonDecode(response.body);
      if (body is Map<String, dynamic> &&
          body['error'] is String &&
          body['message'] is String) {
        return ApiException(
          response.statusCode,
          body['error'] as String,
          body['message'] as String,
          retryAfter: _retryAfter(response),
        );
      }
    } on FormatException {
      // Not JSON, such as an error page from Kong; fall through.
    }
    return ApiException(
      response.statusCode,
      null,
      'the API replied ${response.statusCode}',
      retryAfter: _retryAfter(response),
    );
  }

  /// Retry-After in seconds (Kong's form); null if absent or another form.
  static Duration? _retryAfter(http.Response response) {
    final s = int.tryParse(response.headers['retry-after']?.trim() ?? '');
    return s == null || s < 0 ? null : Duration(seconds: s);
  }
}
