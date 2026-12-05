// Ported from pulsesync-dashboard's src/live/LiveFeed.test.ts, so the app
// connects, refreshes and backs off as the dashboard does.
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/live/live_feed.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

const minute = Duration(minutes: 1);

/// A JWT with this payload; only the payload matters to the client.
String jwt(Map<String, Object> payload) =>
    'e30.${base64Url.encode(utf8.encode(jsonEncode(payload))).replaceAll('=', '')}.sig';

/// A socket the test opens, feeds and closes.
class FakeSocket implements LiveSocket {
  FakeSocket(this.onMessage, this.onClose);

  final void Function(String) onMessage;
  final void Function(int?, String?) onClose;
  final _opened = Completer<LiveSocket>();
  final sent = <Object?>[];
  int? closedWith;

  /// The handshake completes.
  void open() => _opened.complete(this);

  /// The handshake fails.
  void fail() => _opened.completeError(Exception('refused'));

  void receive(Map<String, Object?> event) => onMessage(jsonEncode(event));

  void serverClose(int code) => onClose(code, '');

  @override
  void send(String data) => sent.add(jsonDecode(data));

  @override
  void close(int code, String reason) => closedWith = code;

  Iterable<Object?> get auths =>
      sent.where((m) => (m as Map).containsKey('auth'));
}

class Setup {
  Setup(this.async, {Object? token = 'tok', double random = 0.5}) {
    feed = LiveFeed(
      url: Uri.parse('wss://api.test/v1/live'),
      getToken: (force) async {
        tokenCalls.add(force);
        return switch (token) {
          final Future<String?> Function() f => f(),
          final String? s => s,
          _ => throw StateError('bad token'),
        };
      },
      onData: data.add,
      onStatus: statuses.add,
      onSubscribed: (ids, open) {
        subscribed.add(ids);
        openAlerts.add(open);
      },
      connect: (url, {required onMessage, required onClose}) {
        final s = FakeSocket(onMessage, onClose);
        sockets.add(s);
        return s._opened.future;
      },
      random: () => random,
      now: async.getClock(DateTime.utc(2026, 11, 16, 9)).now,
    );
  }

  final FakeAsync async;
  late final LiveFeed feed;
  final sockets = <FakeSocket>[];
  final statuses = <LiveStatus>[];
  final data = <LiveData>[];
  final subscribed = <List<String>>[];
  final openAlerts = <List<Alert>>[];
  final tokenCalls = <bool>[];

  FakeSocket get last => sockets.last;

  DateTime get now => async.getClock(DateTime.utc(2026, 11, 16, 9)).now();

  /// Opens the latest socket and completes the auth handshake.
  void connect() {
    last.open();
    async.flushMicrotasks();
    last.receive({'subscribed': {}});
  }
}

/// Seconds since the epoch, by the fake clock.
double epoch(Setup t) => t.now.millisecondsSinceEpoch / 1000;

void main() {
  test('authenticates first, then subscribes once the server acknowledges', () {
    fakeAsync((async) {
      final t = Setup(async);
      t.feed.subscribe(const Subscription(wards: ['ICU'], patientIds: ['p9']));
      t.feed.start();
      async.flushMicrotasks();
      expect(t.statuses, [LiveStatus.connecting]);
      t.last.open();
      async.flushMicrotasks();
      expect(t.last.sent, [
        {
          'auth': {'token': 'tok'},
        },
      ]);
      t.last.receive({'subscribed': {}});
      expect(t.last.sent[1], {
        'subscribe': {
          'patientIds': ['p9'],
          'wards': ['ICU'],
        },
      });
      expect(t.statuses, [LiveStatus.connecting, LiveStatus.live]);
      t.last.receive({
        'subscribed': {
          'patientIds': ['p1', 'p9'],
        },
      });
      expect(t.subscribed.single, ['p1', 'p9']);
      expect(t.openAlerts.single, isEmpty);
    });
  });

  test("passes on a subscribe ack's open alerts", () {
    fakeAsync((async) {
      final t = Setup(async)..feed.start();
      async.flushMicrotasks();
      t.connect();
      t.last.receive({
        'subscribed': {
          'patientIds': ['p1'],
          'openAlerts': [
            {'alertId': 'a1', 'patientId': 'p1', 'metric': 'METRIC_SPO2'},
          ],
        },
      });
      expect(t.subscribed.single, ['p1']);
      expect(t.openAlerts.single.single.alertId, 'a1');
    });
  });

  test("passes on telemetry, alerts and device status, and ignores what it can't read", () {
    fakeAsync((async) {
      final t = Setup(async)..feed.start();
      async.flushMicrotasks();
      t.connect();
      t.last.receive({
        'telemetry': {'patientId': 'p1', 'heartRateBpm': 72},
      });
      t.last.receive({
        'alert': {'alertId': 'a1', 'patientId': 'p1'},
      });
      t.last.receive({
        'deviceStatus': {
          'deviceId': 'd1',
          'state': 'DEVICE_STATE_DISCONNECTED',
        },
      });
      t.last.receive({'somethingNew': {}});
      t.last.receive({
        'telemetry': {'heartRateBpm': 'fast'},
      });
      expect(t.data.map((d) => d.runtimeType), [
        TelemetryEvent,
        AlertEvent,
        DeviceStatusEvent,
      ]);
    });
  });

  test(
    "still delivers an event that has fields this client doesn't know yet",
    () {
      fakeAsync((async) {
        final t = Setup(async)..feed.start();
        async.flushMicrotasks();
        t.connect();
        t.last.receive({
          'telemetry': {
            'patientId': 'p1',
            'heartRateBpm': 72,
            'respiratoryRate': 16,
          },
        });
        expect((t.data.single as TelemetryEvent).frame.heartRateBpm, 72);
      });
    },
  );

  test('sends a new subscription straight away when connected', () {
    fakeAsync((async) {
      final t = Setup(async)..feed.start();
      async.flushMicrotasks();
      t.connect();
      t.feed.subscribe(const Subscription(wards: ['Ward B']));
      // Protojson leaves out empty lists; the server reads them as empty.
      expect(t.last.sent.last, {
        'subscribe': {
          'wards': ['Ward B'],
        },
      });
    });
  });

  test('reconnects with growing, capped delays, and resubscribes', () {
    fakeAsync((async) {
      final t = Setup(async);
      t.feed.subscribe(const Subscription(wards: ['ICU']));
      t.feed.start();
      async.flushMicrotasks();
      // random() is 0.5, so each delay is three quarters of 1 s, 2 s, 4 s,
      // ... up to 30 s.
      const expected = [750, 1500, 3000, 6000, 12000, 22500, 22500];
      for (final delay in expected) {
        t.last.serverClose(1006);
        expect(t.statuses.last, LiveStatus.reconnecting);
        final count = t.sockets.length;
        async.elapse(Duration(milliseconds: delay - 1));
        expect(t.sockets.length, count);
        async.elapse(const Duration(milliseconds: 1));
        expect(t.sockets.length, count + 1);
      }
      t.connect();
      expect(t.last.sent.last, {
        'subscribe': {
          'wards': ['ICU'],
        },
      });
      // A connection that stays up 30 s resets the backoff, and the first
      // retry after it is spread over 0-5 s (random() is 0.5: 2.5 s).
      async.elapse(const Duration(seconds: 30));
      t.last.serverClose(1001);
      async.elapse(const Duration(milliseconds: 2499));
      expect(t.sockets.length, expected.length + 1);
      async.elapse(const Duration(milliseconds: 1));
      expect(t.sockets.length, expected.length + 2);
      // If that one fails at once, backoff carries on from the start.
      t.last.serverClose(1006);
      async.elapse(const Duration(milliseconds: 1500));
      expect(t.sockets.length, expected.length + 3);
    });
  });

  for (final (random, delay) in [(0.0, 0), (0.9, 4500)]) {
    test(
      'spreads the first retry after a healthy connection over 0-5 s (random $random)',
      () {
        fakeAsync((async) {
          final t = Setup(async, random: random)..feed.start();
          async.flushMicrotasks();
          t.connect();
          async.elapse(const Duration(seconds: 30));
          t.last.serverClose(1001); // e.g. the API restarting
          async.elapse(Duration(milliseconds: delay));
          expect(t.sockets, hasLength(2));
          t.feed.stop();
        });
      },
    );
  }

  test('keeps backing off when connections fail soon after auth', () {
    fakeAsync((async) {
      final t = Setup(async)..feed.start();
      async.flushMicrotasks();
      for (final delay in [750, 1500, 3000, 6000]) {
        t.connect();
        t.last.serverClose(
          1013,
        ); // e.g. "fell too far behind", right after auth
        final count = t.sockets.length;
        async.elapse(Duration(milliseconds: delay - 1));
        expect(t.sockets.length, count);
        async.elapse(const Duration(milliseconds: 1));
      }
    });
  });

  for (final code in [4400, 1009]) {
    test('stops for good after $code, saying so', () {
      fakeAsync((async) {
        final t = Setup(async)..feed.start();
        async.flushMicrotasks();
        t.connect();
        t.last.serverClose(code);
        expect(t.statuses.last, LiveStatus.rejected);
        async.elapse(minute * 5);
        expect(t.sockets, hasLength(1));
      });
    });
  }

  test("reconnects with backoff when the token can't be fetched", () {
    fakeAsync((async) {
      var fail = true;
      final t = Setup(
        async,
        token: () async =>
            fail ? throw Exception('network-request-failed') : 'tok',
      )..feed.start();
      async.flushMicrotasks();
      t.last.open();
      async.flushMicrotasks();
      expect(t.last.closedWith, 1000);
      expect(t.statuses.last, LiveStatus.reconnecting);
      fail = false;
      async.elapse(const Duration(milliseconds: 750));
      t.connect();
      expect(t.statuses.last, LiveStatus.live);
    });
  });

  test('reconnects with backoff when the socket fails to open', () {
    fakeAsync((async) {
      final t = Setup(async)..feed.start();
      async.flushMicrotasks();
      t.last.fail();
      async.flushMicrotasks();
      expect(t.statuses.last, LiveStatus.reconnecting);
      async.elapse(const Duration(milliseconds: 750));
      expect(t.sockets, hasLength(2));
    });
  });

  test("doesn't send a subscription before auth has been acknowledged", () {
    fakeAsync((async) {
      final t = Setup(async)..feed.start();
      async.flushMicrotasks();
      t.last.open();
      t.feed.subscribe(const Subscription(wards: ['ICU']));
      async.flushMicrotasks();
      expect(t.last.sent, [
        {
          'auth': {'token': 'tok'},
        },
      ]);
      t.last.receive({'subscribed': {}});
      expect(t.last.sent[1], {
        'subscribe': {
          'wards': ['ICU'],
        },
      });
    });
  });

  test('refreshes the token before reconnecting after 4401', () {
    fakeAsync((async) {
      final t = Setup(async)..feed.start();
      async.flushMicrotasks();
      t.connect();
      expect(t.tokenCalls.last, isFalse);
      t.last.serverClose(4401);
      async.elapse(const Duration(milliseconds: 750));
      t.last.open();
      async.flushMicrotasks();
      expect(t.tokenCalls.last, isTrue);
    });
  });

  test("stops for good when the user isn't on staff (4403)", () {
    fakeAsync((async) {
      final t = Setup(async)..feed.start();
      async.flushMicrotasks();
      t.connect();
      t.last.serverClose(4403);
      expect(t.statuses.last, LiveStatus.forbidden);
      async.elapse(minute * 5);
      expect(t.sockets, hasLength(1));
    });
  });

  test('sends a fresh token five minutes before the current one expires', () {
    fakeAsync((async) {
      late Setup t;
      t = Setup(
        async,
        token: () async {
          final iat = epoch(t);
          return jwt({'iat': iat, 'exp': iat + 3600});
        },
      )..feed.start();
      async.flushMicrotasks();
      t.connect();
      async.elapse(minute * 55 - const Duration(milliseconds: 1));
      expect(t.last.auths, hasLength(1));
      async.elapse(const Duration(milliseconds: 1));
      expect(t.tokenCalls.last, isTrue);
      expect(t.last.auths, hasLength(2));
    });
  });

  test("passes on a re-auth ack's open alerts", () {
    fakeAsync((async) {
      final t = Setup(async)..feed.start();
      async.flushMicrotasks();
      t.connect();
      // The server acks a token refresh with the current subscription's
      // patients and open alerts.
      t.last.receive({
        'subscribed': {
          'patientIds': ['p1'],
          'openAlerts': [
            {'alertId': 'a1', 'patientId': 'p1'},
          ],
        },
      });
      t.last.receive({
        'subscribed': {
          'patientIds': ['p1'],
        },
      });
      expect(t.openAlerts.map((o) => [for (final a in o) a.alertId]), [
        ['a1'],
        <String>[],
      ]);
    });
  });

  test('refreshes an old cached token before it runs out', () {
    fakeAsync((async) {
      late Setup t;
      // Issued 50 minutes ago, 10 left.
      t = Setup(
        async,
        token: () async {
          final now = epoch(t);
          return jwt({'iat': now - 50 * 60, 'exp': now + 10 * 60});
        },
      )..feed.start();
      async.flushMicrotasks();
      t.connect();
      async.elapse(minute * 5 - const Duration(milliseconds: 1));
      expect(t.tokenCalls, hasLength(1));
      async.elapse(const Duration(milliseconds: 1));
      expect(t.tokenCalls.last, isTrue);
    });
  });

  test("can't be made to refresh in a loop by a wrong clock: once a minute at most", () {
    fakeAsync((async) {
      late Setup t;
      // The phone's clock is an hour ahead of the issuer's: every token
      // looks expired already.
      t = Setup(
        async,
        token: () async {
          final iat = epoch(t) - 3600;
          return jwt({'iat': iat, 'exp': iat + 3600});
        },
      )..feed.start();
      async.flushMicrotasks();
      t.connect();
      async.elapse(minute - const Duration(milliseconds: 1));
      expect(t.tokenCalls, hasLength(1));
      async.elapse(minute * 10 + const Duration(milliseconds: 1));
      expect(t.tokenCalls, hasLength(12));
    });
  });

  test('keeps the connection when a scheduled refresh fails, and tries again in 30 s', () {
    fakeAsync((async) {
      var fail = false;
      late Setup t;
      final iat = DateTime.utc(2026, 11, 16, 9).millisecondsSinceEpoch / 1000;
      t = Setup(
        async,
        token: () async {
          if (fail) throw Exception('network-request-failed');
          return jwt({'iat': iat, 'exp': iat + 3600});
        },
      )..feed.start();
      async.flushMicrotasks();
      t.connect();
      fail = true;
      async.elapse(minute * 55);
      expect(t.tokenCalls, hasLength(2));
      expect(t.last.closedWith, isNull);
      expect(t.statuses.last, LiveStatus.live);
      fail = false;
      async.elapse(const Duration(seconds: 30));
      expect(t.tokenCalls, hasLength(3));
      expect(t.last.auths, hasLength(2));
      expect(t.sockets, hasLength(1));
    });
  });

  test('refreshes at most once a minute, whatever the token says', () {
    fakeAsync((async) {
      late Setup t;
      t = Setup(
        async,
        token: () async {
          final iat = epoch(t);
          return jwt({'iat': iat, 'exp': iat + 60});
        },
      )..feed.start();
      async.flushMicrotasks();
      t.connect();
      async.elapse(minute - const Duration(milliseconds: 1));
      expect(t.tokenCalls, hasLength(1));
      async.elapse(const Duration(milliseconds: 1));
      expect(t.tokenCalls, hasLength(2));
    });
  });

  test('stops forcing a refresh once the refreshed token is sent', () {
    fakeAsync((async) {
      late Setup t;
      t = Setup(
        async,
        token: () async {
          final iat = epoch(t);
          return jwt({'iat': iat, 'exp': iat + 3600});
        },
      )..feed.start();
      async.flushMicrotasks();
      t.connect();
      async.elapse(minute * 55);
      expect(t.tokenCalls.last, isTrue);
      t.last.receive({'subscribed': {}});
      t.last.serverClose(1006);
      // Up 55 minutes, so healthy: the retry is spread over 0-5 s (2.5 s).
      // (The dashboard's test reopens the old socket, whose stale auth
      // still fetches a token; here a new socket is opened.)
      async.elapse(const Duration(milliseconds: 2500));
      expect(t.sockets, hasLength(2));
      t.last.open();
      async.flushMicrotasks();
      expect(t.tokenCalls.last, isFalse);
    });
  });

  test('handles nothing after stop, and closes the socket', () {
    fakeAsync((async) {
      final t = Setup(async)..feed.start();
      async.flushMicrotasks();
      t.connect();
      final socket = t.last;
      t.feed.stop();
      expect(socket.closedWith, 1000);
      expect(t.statuses.last, LiveStatus.stopped);
      socket.receive({
        'telemetry': {'patientId': 'p1'},
      });
      socket.serverClose(1006);
      async.elapse(minute * 5);
      expect(t.data, isEmpty);
      expect(t.sockets, hasLength(1));
    });
  });

  test('stops when signed out (no token)', () {
    fakeAsync((async) {
      final t = Setup(async, token: null)..feed.start();
      async.flushMicrotasks();
      t.last.open();
      async.flushMicrotasks();
      expect(t.last.sent, isEmpty);
      expect(t.statuses.last, LiveStatus.stopped);
      async.elapse(minute * 5);
      expect(t.sockets, hasLength(1));
    });
  });

  test('can start again after stop, as when the app comes back', () {
    fakeAsync((async) {
      final t = Setup(async)..feed.start();
      async.flushMicrotasks();
      t.connect();
      t.feed.stop();
      t.feed.start();
      async.flushMicrotasks();
      expect(t.sockets, hasLength(2));
      t.connect();
      expect(t.statuses.last, LiveStatus.live);
    });
  });

  test('liveUrl turns the API base URL into the feed URL', () {
    expect(
      liveUrl(Uri.parse('https://api.example.org')).toString(),
      'wss://api.example.org/v1/live',
    );
    expect(
      liveUrl(Uri.parse('https://api.example.org/gw')).toString(),
      'wss://api.example.org/gw/v1/live',
    );
  });

  group("decodeLiveEvent reads a subscribed ack's open alerts", () {
    SubscribedMessage decode(Map<String, Object?> json) =>
        decodeLiveEvent(jsonEncode(json))! as SubscribedMessage;

    test('in camelCase', () {
      final m = decode({
        'subscribed': {
          'patientIds': ['p1'],
          'openAlerts': [
            {
              'alertId': 'a1',
              'patientId': 'p1',
              'metric': 'METRIC_DEVICE_CONNECTION',
              'severity': 'SEVERITY_WARNING',
              'value': 6,
            },
          ],
        },
      });
      expect(m.patientIds, ['p1']);
      final a = m.openAlerts.single;
      expect(a.alertId, 'a1');
      expect(a.metric, Metric.METRIC_DEVICE_CONNECTION);
      expect(a.value, 6);
    });

    test('in snake_case', () {
      final m = decode({
        'subscribed': {
          'patient_ids': ['p1'],
          'open_alerts': [
            {
              'alert_id': 'a1',
              'patient_id': 'p1',
              'metric': 'METRIC_SPO2',
              'hops': {'detected_at': '2026-11-10T12:00:00Z'},
            },
          ],
        },
      });
      expect(m.patientIds, ['p1']);
      final a = m.openAlerts.single;
      expect(a.alertId, 'a1');
      expect(a.patientId, 'p1');
      expect(a.hops.hasDetectedAt(), isTrue);
    });

    test('skipping one it can\'t read, and keeping the rest', () {
      final m = decode({
        'subscribed': {
          'patientIds': ['p1'],
          'openAlerts': [
            {'alertId': 123},
            'x',
            {'alertId': 'a2', 'patientId': 'p1'},
          ],
        },
      });
      expect(m.patientIds, ['p1']);
      expect(m.openAlerts.map((a) => a.alertId), ['a2']);
    });

    test('as none when they aren\'t a list, keeping the patients', () {
      final m = decode({
        'subscribed': {
          'patientIds': ['p1'],
          'openAlerts': {'alertId': 'a1'},
        },
      });
      expect(m.patientIds, ['p1']);
      expect(m.openAlerts, isEmpty);
    });

    test('as none when the ack has none', () {
      expect(decode({'subscribed': {}}).openAlerts, isEmpty);
    });
  });

  test('tokenTimes reads the lifetime and expiry, or null', () {
    final times = tokenTimes(jwt({'iat': 1800000000, 'exp': 1800003600}))!;
    expect(times.lifetime, const Duration(hours: 1));
    expect(times.expiresAt.millisecondsSinceEpoch, 1800003600000);
    expect(tokenTimes('not-a-jwt'), isNull);
    expect(tokenTimes(jwt({'exp': 1800000000})), isNull);
    expect(tokenTimes(jwt({'iat': 5, 'exp': 5})), isNull);
  });

  group('fitSubscription', () {
    test("counts an ID's length in UTF-8 bytes, as the server does", () {
      final ward = '病棟' * 25; // 50 characters, 150 bytes
      expect(fitSubscription([ward, 'ICU'], []).subscription.wards, ['ICU']);
      final fits = 'é' * 64; // 64 characters, 128 bytes
      expect(fitSubscription([fits], []).subscription.wards, [fits]);
    });

    test('leaves out IDs the API rejects', () {
      final long = 'x' * 129;
      final r = fitSubscription(['ICU', '', long], ['p1', '', long]);
      expect(
        r.subscription,
        const Subscription(wards: ['ICU'], patientIds: ['p1']),
      );
      expect(r.dropped, 4);
    });

    test('keeps within the count limits', () {
      final r = fitSubscription(
        [for (var i = 0; i < 25; i++) 'W$i'],
        [for (var i = 0; i < 600; i++) 'p$i'],
      );
      expect(r.subscription.wards, hasLength(20));
      expect(r.subscription.patientIds, hasLength(500));
      expect(r.dropped, 105);
    });

    test('keeps the message within 8 KiB, dropping patients before wards', () {
      final rnd = Random(1);
      String uuid() =>
          [for (var i = 0; i < 36; i++) rnd.nextInt(16).toRadixString(16)]
              .join();
      final ids = [for (var i = 0; i < 500; i++) uuid()];
      final r = fitSubscription(['ICU'], ids);
      expect(
        utf8.encode(subscribeMessage(r.subscription)).length,
        lessThanOrEqualTo(8192),
      );
      expect(r.subscription.wards, ['ICU']);
      expect(r.dropped, greaterThan(0));
      expect(r.subscription.patientIds.length, 500 - r.dropped);
    });
  });

  group('connecting, as a phone does', () {
    test(
      'a stop while the handshake is pending closes the socket when it opens',
      () {
        fakeAsync((async) {
          final t = Setup(async)..feed.start();
          async.flushMicrotasks();
          final pending = t.last;
          t.feed.stop();
          pending.open();
          async.flushMicrotasks();
          expect(pending.closedWith, 1000);
          expect(pending.sent, isEmpty);
        });
      },
    );

    test('stop then start while the first handshake is pending uses the second socket', () {
      fakeAsync((async) {
        final t = Setup(async)..feed.start();
        async.flushMicrotasks();
        final first = t.last;
        t.feed
          ..stop()
          ..start();
        async.flushMicrotasks();
        expect(t.sockets, hasLength(2));
        first.open();
        async.flushMicrotasks();
        expect(first.closedWith, 1000);
        expect(first.sent, isEmpty);
        t.connect();
        expect(t.statuses.last, LiveStatus.live);
        expect(t.last.auths, hasLength(1));
      });
    });

    test('a close before the connect finishes reconnects once', () {
      fakeAsync((async) {
        final t = Setup(async)..feed.start();
        async.flushMicrotasks();
        final s = t.last..serverClose(1006);
        s.open();
        async.flushMicrotasks();
        expect(t.statuses.last, LiveStatus.reconnecting);
        async.elapse(const Duration(milliseconds: 750));
        expect(t.sockets, hasLength(2));
      });
    });

    test('a start after stop begins the backoff afresh', () {
      fakeAsync((async) {
        final t = Setup(async)..feed.start();
        async.flushMicrotasks();
        for (var i = 0; i < 5; i++) {
          t.last.serverClose(1006);
          async.elapse(const Duration(seconds: 30));
        }
        t.feed
          ..stop()
          ..start();
        async.flushMicrotasks();
        final count = t.sockets.length;
        t.last.serverClose(1006);
        async.elapse(const Duration(milliseconds: 750));
        expect(t.sockets.length, count + 1);
      });
    });

    test("can't be started again after the server refused for good", () {
      fakeAsync((async) {
        final t = Setup(async)..feed.start();
        async.flushMicrotasks();
        t.connect();
        t.last.serverClose(4403);
        expect(t.feed.refused, isTrue);
        t.feed.start();
        async.elapse(minute);
        expect(t.sockets, hasLength(1));
      });
    });

    test('resends an unchanged subscription when asked, as a refresh does', () {
      fakeAsync((async) {
        final t = Setup(async);
        t.feed.subscribe(const Subscription(wards: ['ICU']));
        t.feed.start();
        async.flushMicrotasks();
        t.connect();
        final sent = t.last.sent.length;
        t.feed.subscribe(const Subscription(wards: ['ICU']), resend: true);
        expect(t.last.sent.length, sent + 1);
      });
    });

    test("doesn't resend an unchanged subscription", () {
      fakeAsync((async) {
        final t = Setup(async);
        t.feed.subscribe(const Subscription(wards: ['ICU']));
        t.feed.start();
        async.flushMicrotasks();
        t.connect();
        final sent = t.last.sent.length;
        t.feed.subscribe(const Subscription(wards: ['ICU']));
        expect(t.last.sent.length, sent);
      });
    });
  });

  test(
    'liveUrl refuses anything but https, since the feed sends ID tokens',
    () {
      expect(
        () => liveUrl(Uri.parse('http://api.example.org')),
        throwsArgumentError,
      );
      expect(
        () => liveUrl(Uri.parse('http://api.example.org'), debugBuild: true),
        throwsArgumentError,
      );
    },
  );

  test('liveUrl maps https to wss', () {
    expect(
      liveUrl(Uri.parse('https://api.example.org/base')).toString(),
      'wss://api.example.org/base/v1/live',
    );
  });

  test(
    'liveUrl gives ws:// for http to the emulator host in a debug build',
    () {
      expect(
        liveUrl(Uri.parse('http://10.0.2.2:8000'), debugBuild: true).toString(),
        'ws://10.0.2.2:8000/v1/live',
      );
    },
  );

  test('liveUrl refuses http to the emulator host outside debug builds', () {
    expect(
      () => liveUrl(Uri.parse('http://10.0.2.2:8000'), debugBuild: false),
      throwsArgumentError,
    );
  });
}
