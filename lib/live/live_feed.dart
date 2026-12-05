import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import '../config.dart';

/// Ported from pulsesync-dashboard's src/live/LiveFeed.ts; keep the two in
/// step, so the app and the dashboard behave the same. Deliberate
/// differences for a phone: the socket pings the server (see
/// [ioLiveSocket]), [start] after [stop] begins the backoff afresh, and
/// [refused] tells the app not to retry after a pause.

/// Where the feed's connection stands.
enum LiveStatus {
  /// Connecting or authenticating for the first time.
  connecting,

  /// Authenticated and subscribed; events are arriving.
  live,

  /// The connection dropped; trying again with backoff.
  reconnecting,

  /// The user isn't on the staff list (close code 4403); not retried.
  forbidden,

  /// The server rejected a request (4400) or a message as too big (1009);
  /// not retried.
  rejected,

  /// Stopped, or signed out.
  stopped,
}

/// A telemetry, alert, alert-cleared or device-status event (not the feed's
/// own acknowledgements).
sealed class LiveData {
  const LiveData();
}

class TelemetryEvent extends LiveData {
  const TelemetryEvent(this.frame);
  final TelemetryFrame frame;
}

class AlertEvent extends LiveData {
  const AlertEvent(this.alert);
  final Alert alert;
}

class DeviceStatusEvent extends LiveData {
  const DeviceStatusEvent(this.status);
  final DeviceStatus status;
}

class AlertClearedEvent extends LiveData {
  const AlertClearedEvent(this.cleared);
  final AlertCleared cleared;
}

/// What the feed receives events for: every patient in these wards, plus
/// these patients.
class Subscription {
  const Subscription({this.wards = const [], this.patientIds = const []});

  final List<String> wards;
  final List<String> patientIds;

  @override
  bool operator ==(Object other) =>
      other is Subscription &&
      listEquals(other.wards, wards) &&
      listEquals(other.patientIds, patientIds);

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(wards), Object.hashAll(patientIds));
}

/// An open WebSocket, as the feed uses it, so tests can pass a fake.
abstract class LiveSocket {
  void send(String data);
  void close(int code, String reason);
}

/// Opens a socket to url, calling onMessage for each text message and
/// onClose once when it closes (with the close code, if any). Throws if it
/// can't connect.
typedef LiveSocketConnector = Future<LiveSocket> Function(
  Uri url, {
  required void Function(String message) onMessage,
  required void Function(int? code, String? reason) onClose,
});

/// The signed-in user's ID token, refreshed first if forceRefresh; null when
/// signed out.
typedef LiveTokenSource = Future<String?> Function(bool forceRefresh);

/// Reconnect delays double from this, up to maxDelay, with jitter.
const _baseDelay = Duration(seconds: 1);
const _maxDelay = Duration(seconds: 30);

/// A connection counts as healthy, resetting the backoff, after this long.
const _healthyAfter = Duration(seconds: 30);

/// Send a fresh token this long before the current one expires (it lasts an
/// hour).
const _refreshBeforeExpiry = Duration(minutes: 5);

/// Never refresh more often than this, whatever the token says.
const _minRefresh = Duration(minutes: 1);

/// After a scheduled refresh fails, try again this soon, keeping the
/// connection meanwhile.
const _refreshRetry = Duration(seconds: 30);

/// After a healthy connection drops (e.g. the API restarting), the first
/// retry is spread randomly over this long, so a site's phones don't all
/// reconnect in the same second against Kong's per-IP upgrade limit.
const _firstRetrySpread = Duration(seconds: 5);

/// When a token's lifetime can't be read, refresh this often.
const _fallbackRefresh = Duration(minutes: 50);

// Close codes from the API (api/openapi.yaml, "Live feed").
const _closeBadRequest = 4400;
const _closeUnauthenticated = 4401;
const _closeForbidden = 4403;
const _closeTooBig = 1009;

// The API's limits on a subscription (internal/api/live.go in
// pulsesync-backend).
const _maxMessageBytes = 8 << 10;
const _maxSubscribedWards = 20;
const _maxSubscribedPatients = 500;
const _maxIdLength = 128;

/// A connection to the API's live feed (GET /v1/live): authenticates with
/// the user's ID token, keeps it fresh, subscribes, and reconnects with
/// backoff when the connection drops. Messages are protojson
/// LiveRequest/LiveEvent (schemas/pulsesync/v1/live.proto).
///
/// After [stop] no callback runs again, so a signed-out screen never handles
/// another event.
class LiveFeed {
  LiveFeed({
    required this.url,
    required this.getToken,
    required this.onData,
    required this.onStatus,
    this.onSubscribed,
    LiveSocketConnector? connect,
    double Function()? random,
    DateTime Function()? now,
  }) : _connect = connect ?? ioLiveSocket,
       _random = random ?? Random().nextDouble,
       _now = now ?? DateTime.now;

  final Uri url;
  final LiveTokenSource getToken;
  final void Function(LiveData data) onData;
  final void Function(LiveStatus status) onStatus;

  /// The patients the server says the subscription covers, and the latest
  /// alert of each of their open conditions as of then.
  final void Function(List<String> patientIds, List<Alert> openAlerts)?
  onSubscribed;
  final LiveSocketConnector _connect;
  final double Function() _random;
  final DateTime Function() _now;

  LiveSocket? _socket;

  /// Identifies the current connection attempt; callbacks from older ones
  /// are ignored.
  Object? _current;
  Subscription _subscription = const Subscription();
  bool _stopped = true;

  /// Whether the current socket's first auth was acknowledged.
  bool _authenticated = false;

  /// When the current socket was acknowledged, for the backoff reset.
  DateTime _liveAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _attempt = 0;

  /// Whether the next reconnect follows a healthy connection.
  bool _afterHealthy = false;
  bool _forceRefresh = false;
  Timer? _reconnectTimer;
  Timer? _refreshTimer;

  /// Whether the server refused this user or request for good (4403, 4400,
  /// 1009): starting again would get the same answer. It lasts as long as
  /// the feed, which is the signed-in session: a user added to the staff
  /// list afterwards signs in again, as on the dashboard, rather than every
  /// resume retrying against the site's shared rate limit.
  bool get refused => _refused;
  bool _refused = false;

  void start() {
    if (!_stopped || _refused) return;
    _stopped = false;
    // A start after a pause is a fresh connection, not a retry.
    _attempt = 0;
    _afterHealthy = false;
    _open(LiveStatus.connecting);
  }

  void stop() {
    if (_stopped) return;
    _stopped = true;
    _reconnectTimer?.cancel();
    _refreshTimer?.cancel();
    final socket = _socket;
    _socket = null;
    _current = null;
    socket?.close(1000, 'stopped');
    onStatus(LiveStatus.stopped);
  }

  /// Replaces what the feed receives events for; sent now if
  /// authenticated, and on every reconnect.
  ///
  /// An unchanged subscription isn't sent again unless resend: the server's
  /// reply lists the patients it covers as of then (a ward's patients
  /// change), so an explicit refresh resends to update that list.
  void subscribe(Subscription subscription, {bool resend = false}) {
    if (subscription == _subscription && !resend) return;
    _subscription = subscription;
    if (_socket case final socket? when _authenticated) _sendSubscribe(socket);
  }

  Future<void> _open(LiveStatus status) async {
    if (_stopped) return;
    onStatus(status);
    final attempt = Object();
    _current = attempt;
    _authenticated = false;
    _socket = null;
    LiveSocket socket;
    try {
      socket = await _connect(
        url,
        onMessage: (m) {
          if (_current == attempt) _onMessage(attempt, m);
        },
        onClose: (code, reason) {
          if (_current == attempt) _onClose(code);
        },
      );
    } catch (_) {
      if (_current != attempt) return;
      _current = null;
      _scheduleReconnect();
      return;
    }
    if (_current != attempt) {
      // Stopped, or superseded, while connecting.
      socket.close(1000, 'stopped');
      return;
    }
    _socket = socket;
    unawaited(_authenticate(attempt, socket));
  }

  void _onMessage(Object attempt, String message) {
    final event = decodeLiveEvent(message);
    if (event == null) {
      // Not the message itself: it could quote a vital.
      debugPrint('live feed: unreadable message');
      return;
    }
    switch (event) {
      case SubscribedMessage(:final patientIds, :final openAlerts):
        if (!_authenticated) {
          // The reply to the first auth: now say what to receive.
          _authenticated = true;
          _liveAt = _now();
          _forceRefresh = false;
          if (_socket case final socket?) _sendSubscribe(socket);
          onStatus(LiveStatus.live);
        } else {
          onSubscribed?.call(patientIds, openAlerts);
        }
      case DataMessage(:final data):
        onData(data);
      case IgnoredMessage():
        break;
    }
  }

  void _onClose(int? code) {
    _socket = null;
    _current = null;
    _refreshTimer?.cancel();
    if (code == _closeForbidden ||
        code == _closeBadRequest ||
        code == _closeTooBig) {
      // Retrying would get the same answer, and a fast loop would spend the
      // whole site's share of Kong's per-IP upgrade limit.
      _stopped = true;
      _refused = true;
      if (code != _closeForbidden) {
        debugPrint('live feed: server rejected a request ($code)');
      }
      onStatus(
        code == _closeForbidden ? LiveStatus.forbidden : LiveStatus.rejected,
      );
      return;
    }
    if (code == _closeUnauthenticated) _forceRefresh = true;
    // Only a connection that stayed up resets the backoff, so a failure
    // right after auth can't reconnect every second.
    if (_authenticated && _now().difference(_liveAt) >= _healthyAfter) {
      _attempt = 0;
      _afterHealthy = true;
    }
    _scheduleReconnect();
  }

  Future<void> _authenticate(Object attempt, LiveSocket socket) async {
    String? token;
    try {
      token = await getToken(_forceRefresh);
    } catch (e) {
      debugPrint('live feed: no ID token (${e.runtimeType})');
      if (_current != attempt) return;
      if (_authenticated) {
        // A scheduled refresh failed but the current token still works: keep
        // the connection and try again. If the token runs out first, the
        // server closes with 4401 and the reconnect forces a refresh.
        _refreshTimer?.cancel();
        _refreshTimer = Timer(
          _refreshRetry,
          () => _authenticate(attempt, socket),
        );
        return;
      }
      socket.close(1000, 'no token');
      _onClose(1000);
      return;
    }
    if (_current != attempt) return;
    if (token == null) {
      // Signed out.
      stop();
      return;
    }
    socket.send(
      jsonEncode({
        'auth': {'token': token},
      }),
    );
    // A scheduled refresh went through.
    if (_authenticated) _forceRefresh = false;
    // Re-authenticate before the token expires, or the server closes the
    // connection. The token may be up to 55 minutes old, so the earlier of
    // its remaining time by this clock and its whole lifetime from now
    // counts: a wrong clock can only make a refresh earlier, and never more
    // often than once a minute.
    _refreshTimer?.cancel();
    final times = tokenTimes(token);
    final Duration delay;
    if (times == null) {
      delay = _fallbackRefresh;
    } else {
      final left = times.expiresAt.difference(_now());
      final soonest = times.lifetime < left ? times.lifetime : left;
      final d = soonest - _refreshBeforeExpiry;
      delay = d < _minRefresh ? _minRefresh : d;
    }
    _refreshTimer = Timer(delay, () {
      _forceRefresh = true;
      _authenticate(attempt, socket);
    });
  }

  void _sendSubscribe(LiveSocket socket) =>
      socket.send(subscribeMessage(_subscription));

  void _scheduleReconnect() {
    if (_stopped) return;
    // Exponential backoff with jitter (half fixed, half random), so a
    // ward's phones behind one address don't reconnect in step and hit
    // Kong's per-IP limit on upgrades.
    final r = _random();
    final ceilingMs = min(
      _maxDelay.inMilliseconds,
      _baseDelay.inMilliseconds * pow(2, min(_attempt, 20)).toInt(),
    );
    final delayMs = _afterHealthy
        ? r * _firstRetrySpread.inMilliseconds
        : ceilingMs / 2 + r * (ceilingMs / 2);
    _afterHealthy = false;
    _attempt++;
    onStatus(LiveStatus.reconnecting);
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(
      Duration(milliseconds: delayMs.round()),
      () => _open(LiveStatus.reconnecting),
    );
  }
}

/// A subscribe request, as protojson, which leaves out empty lists (the
/// server reads them as empty).
String subscribeMessage(Subscription s) => jsonEncode({
  'subscribe': {
    if (s.patientIds.isNotEmpty) 'patientIds': s.patientIds,
    if (s.wards.isNotEmpty) 'wards': s.wards,
  },
});

/// A message from the feed, as the app reads it.
sealed class LiveMessage {
  const LiveMessage();
}

/// Acknowledges an auth or subscribe, with the patients now covered and
/// their open alerts: the latest alert of each open condition at the moment
/// of the ack. Every event after it is newer.
class SubscribedMessage extends LiveMessage {
  const SubscribedMessage(this.patientIds, [this.openAlerts = const []]);
  final List<String> patientIds;
  final List<Alert> openAlerts;
}

class DataMessage extends LiveMessage {
  const DataMessage(this.data);
  final LiveData data;
}

/// Decodes a LiveEvent's protojson. Unknown events and fields are ignored,
/// so a newer server can't break the app; returns null for anything
/// unreadable.
LiveMessage? decodeLiveEvent(String message) {
  try {
    final json = jsonDecode(message);
    if (json is! Map<String, dynamic>) return null;
    // The schemas package doesn't export LiveEvent, so the oneof is read
    // here and each payload with its own exported type.
    if (json['subscribed'] case final Map<String, dynamic> s) {
      final ids = s['patientIds'] ?? s['patient_ids'] ?? const [];
      final open = switch (s['openAlerts'] ?? s['open_alerts']) {
        final List l => l,
        _ => const [],
      };
      final alerts = <Alert>[];
      for (final a in open) {
        // One unreadable alert mustn't cost the ack the rest: it would leave
        // the cards' alerts out of date, and the covered patients unknown.
        try {
          alerts.add(
            Alert()..mergeFromProto3Json(a, ignoreUnknownFields: true),
          );
        } catch (_) {
          debugPrint('live feed: unreadable open alert');
        }
      }
      return SubscribedMessage([
        for (final id in ids as List) id as String,
      ], alerts);
    }
    if (json['telemetry'] case final Object v) {
      return DataMessage(
        TelemetryEvent(
          TelemetryFrame()..mergeFromProto3Json(v, ignoreUnknownFields: true),
        ),
      );
    }
    if (json['alert'] case final Object v) {
      return DataMessage(
        AlertEvent(Alert()..mergeFromProto3Json(v, ignoreUnknownFields: true)),
      );
    }
    if (json['alertCleared'] ?? json['alert_cleared'] case final Object v) {
      return DataMessage(
        AlertClearedEvent(
          AlertCleared()..mergeFromProto3Json(v, ignoreUnknownFields: true),
        ),
      );
    }
    if (json['deviceStatus'] ?? json['device_status'] case final Object v) {
      return DataMessage(
        DeviceStatusEvent(
          DeviceStatus()..mergeFromProto3Json(v, ignoreUnknownFields: true),
        ),
      );
    }
    return const IgnoredMessage();
  } catch (_) {
    return null;
  }
}

/// An event this app doesn't know; not an error.
class IgnoredMessage extends LiveMessage {
  const IgnoredMessage();
}

/// A JWT's lifetime (exp - iat) and expiry, read without checking it (the
/// server does that); null if unreadable. Firebase ID tokens last an hour.
({Duration lifetime, DateTime expiresAt})? tokenTimes(String token) {
  try {
    final parts = token.split('.');
    if (parts.length < 2) return null;
    final payload = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
    );
    if (payload is! Map<String, dynamic>) return null;
    final exp = payload['exp'], iat = payload['iat'];
    if (exp is! num || iat is! num || exp <= iat) return null;
    return (
      lifetime: Duration(milliseconds: ((exp - iat) * 1000).round()),
      expiresAt: DateTime.fromMillisecondsSinceEpoch((exp * 1000).round()),
    );
  } catch (_) {
    return null;
  }
}

/// A subscription the API accepts: without IDs or ward names it rejects
/// (empty, or over 128 bytes of UTF-8), within its count limits, and small
/// enough to fit in one message (8 KiB), keeping wards first. `dropped`
/// counts what was left out.
({Subscription subscription, int dropped}) fitSubscription(
  List<String> wards,
  List<String> patientIds,
) {
  bool valid(String id) =>
      id.isNotEmpty && utf8.encode(id).length <= _maxIdLength;
  final w = wards.where(valid).take(_maxSubscribedWards).toList();
  final p = patientIds.where(valid).take(_maxSubscribedPatients).toList();
  while (utf8
          .encode(subscribeMessage(Subscription(wards: w, patientIds: p)))
          .length >
      _maxMessageBytes) {
    if (p.isNotEmpty) {
      p.removeLast();
    } else {
      w.removeLast();
    }
  }
  return (
    subscription: Subscription(wards: w, patientIds: p),
    dropped: wards.length + patientIds.length - w.length - p.length,
  );
}

/// The live feed's URL for an API base URL: same host, wss://. The feed
/// sends ID tokens, so it refuses anything but https here too, not only in
/// the app's config. The one exception is [AppConfig.allowsHttp]'s: http to
/// the emulator host in a debug build, which gets ws://. [debugBuild] is
/// only a parameter for tests.
Uri liveUrl(Uri apiBaseUrl, {bool debugBuild = kDebugMode}) {
  final http = AppConfig.allowsHttp(apiBaseUrl, debugBuild: debugBuild);
  if (apiBaseUrl.scheme != 'https' && !http) {
    throw ArgumentError.value(apiBaseUrl.scheme, 'apiBaseUrl', 'must be https');
  }
  return apiBaseUrl.replace(
    scheme: http ? 'ws' : 'wss',
    pathSegments: [
      ...apiBaseUrl.pathSegments.where((s) => s.isNotEmpty),
      'v1',
      'live',
    ],
  );
}

/// How long to wait for the WebSocket handshake before giving up.
const _connectTimeout = Duration(seconds: 15);

/// How often the socket pings the server. A phone's connection can die
/// without the socket hearing (a Wi-Fi to mobile handoff, a NAT timeout):
/// without a ping the feed would sit "live" while every card went to "No
/// signal". A ping unanswered within this long closes the socket (1001), and
/// the feed reconnects.
const _pingInterval = Duration(seconds: 30);

/// Messages bigger than this are dropped rather than decoded. The API's
/// 8 KiB limit is on what clients send; its own replies aren't limited, and
/// a subscribed reply lists every covered patient (up to 20 whole wards and
/// 500 more), so this is generous. dart:io has buffered the message by now,
/// so it saves decoding, not memory.
const _maxIncomingChars = 1 << 20;

/// A [LiveSocketConnector] using dart:io's WebSocket. It sends no Origin
/// header, which the API's origin check only applies to when present.
Future<LiveSocket> ioLiveSocket(
  Uri url, {
  required void Function(String message) onMessage,
  required void Function(int? code, String? reason) onClose,
}) async {
  final pending = WebSocket.connect(url.toString());
  final ws = await pending.timeout(
    _connectTimeout,
    onTimeout: () {
      // The handshake carries on regardless; close it if it ever finishes,
      // rather than leave an upgraded socket open.
      pending.then((late) => late.close(1000, 'timed out'), onError: (_) {});
      throw TimeoutException('live feed connect', _connectTimeout);
    },
  );
  ws.pingInterval = _pingInterval;
  var closed = false;
  void done() {
    if (closed) return;
    closed = true;
    onClose(ws.closeCode, ws.closeReason);
  }

  ws.listen(
    (m) {
      if (m is! String) return;
      if (m.length > _maxIncomingChars) {
        debugPrint('live feed: oversized message dropped');
        return;
      }
      onMessage(m);
    },
    onDone: done,
    onError: (_) => done(),
    cancelOnError: true,
  );
  return _IoLiveSocket(ws);
}

class _IoLiveSocket implements LiveSocket {
  _IoLiveSocket(this._ws);

  final WebSocket _ws;

  @override
  void send(String data) {
    if (_ws.readyState == WebSocket.open) _ws.add(data);
  }

  @override
  void close(int code, String reason) => unawaited(_ws.close(code, reason));
}
