import 'dart:convert';

import 'package:http/http.dart' as http;

import '../alerts/alert_store.dart';

/// Returns a current Firebase ID token for the signed-in user, or null when
/// no one is signed in.
typedef IdTokenSource = Future<String?> Function();

/// A failed API request. [code] is the API's error code (such as
/// "forbidden"), or null when the response didn't have one.
class ApiException implements Exception {
  const ApiException(this.status, this.code, this.message);

  final int status;
  final String? code;
  final String message;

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

  Future<void> _send(String method, String path, Object body) async {
    final idToken = await _idToken();
    if (idToken == null) {
      throw const ApiException(401, 'unauthenticated', 'no one is signed in');
    }
    final request =
        http.Request(method, _baseUrl.replace(path: '${_baseUrl.path}$path'))
          ..headers['Authorization'] = 'Bearer $idToken'
          ..headers['Content-Type'] = 'application/json'
          ..body = jsonEncode(body);
    final response = await http.Response.fromStream(
      await _client.send(request).timeout(timeout),
    ).timeout(timeout);
    if (response.statusCode >= 200 && response.statusCode < 300) return;
    throw _errorFrom(response);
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
        );
      }
    } on FormatException {
      // Not JSON, such as an error page from Kong; fall through.
    }
    return ApiException(
      response.statusCode,
      null,
      'the API replied ${response.statusCode}',
    );
  }
}
