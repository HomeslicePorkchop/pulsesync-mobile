import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/api/models.dart';
import 'package:pulsesync_mobile/live/live_feed.dart';
import 'package:pulsesync_mobile/live/live_ward.dart';
import 'package:pulsesync_mobile/live/ward_state.dart';

class Sock implements LiveSocket {
  Sock(this.onMessage, this.onClose);
  final void Function(String) onMessage;
  final void Function(int?, String?) onClose;
  int? closedWith;
  void receive(Map<String, Object?> e) => onMessage(jsonEncode(e));
  @override
  void send(String data) {}
  @override
  void close(int code, String reason) => closedWith = code;
}

class Setup {
  Setup(this.async, {this.rules}) {
    ward = LiveWard(
      createFeed:
          ({required onData, required onStatus, required onSubscribed}) =>
              LiveFeed(
                url: Uri.parse('wss://x/v1/live'),
                getToken: (_) async => 'tok',
                onData: onData,
                onStatus: onStatus,
                onSubscribed: onSubscribed,
                connect: (url, {required onMessage, required onClose}) async {
                  final s = Sock(onMessage, onClose);
                  sockets.add(s);
                  return s;
                },
                random: () => 0.5,
                now: clock.now,
              ),
      fetchRules: (id) {
        rulesAsked.add(id);
        return rules == null
            ? Completer<List<Threshold>>().future
            : Future.value(rules);
      },
      now: () => clock.now().millisecondsSinceEpoch,
    )..addListener(() => notified++);
  }

  final FakeAsync async;

  /// What a rules fetch returns; by default it never does.
  final List<Threshold>? rules;
  late final clock = async.getClock(DateTime.utc(2026, 11, 17, 9));
  late final LiveWard ward;
  final sockets = <Sock>[];
  final rulesAsked = <String>[];
  var notified = 0;

  int get now => clock.now().millisecondsSinceEpoch;

  void goLive() {
    async.flushMicrotasks();
    sockets.last.receive({'subscribed': {}});
  }
}

const sub = Subscription(patientIds: ['p1']);

void main() {
  test(
    'cards go out of date while paused, and the feed reconnects on resume',
    () {
      fakeAsync((async) {
        final t = Setup(async)..ward.start(sub);
        t.goLive();
        t.sockets.last.receive({
          'telemetry': {
            'deviceId': 'd1',
            'patientId': 'p1',
            'heartRateBpm': 72,
          },
        });
        expect(
          t.ward.state.tileState(
            'p1',
            ['d1'],
            t.now,
            t.ward.liveSince,
            wasLive: t.ward.wasLive,
          ),
          TileState.normal,
        );

        t.ward.pause();
        expect(t.ward.status, LiveStatus.stopped);
        expect(t.sockets.single.closedWith, 1000);
        expect(
          t.ward.state.tileState(
            'p1',
            ['d1'],
            t.now,
            t.ward.liveSince,
            wasLive: t.ward.wasLive,
          ),
          TileState.stale,
        );

        t.ward.resume();
        t.goLive();
        expect(t.sockets, hasLength(2));
        expect(t.ward.status, LiveStatus.live);
        t.ward.dispose();
      });
    },
  );

  test("an alert's clear clock restarts when the feed comes back", () {
    fakeAsync((async) {
      final t = Setup(async)..ward.start(sub);
      t.goLive();
      t.sockets.last.receive({
        'alert': {
          'alertId': 'a',
          'patientId': 'p1',
          'metric': 'METRIC_SPO2',
          'severity': 'SEVERITY_CRITICAL',
          'value': 85,
          'threshold': 90,
        },
      });
      t.ward.pause();
      // Away for longer than an alert takes to clear: nothing could show
      // the vital back in range meanwhile.
      async.elapse(const Duration(minutes: 5));
      t.ward.resume();
      t.goLive();
      async.elapse(const Duration(seconds: 59));
      expect(t.ward.state.alerts('p1'), hasLength(1));
      async.elapse(const Duration(seconds: 1));
      expect(t.ward.state.alerts('p1'), isEmpty);
      t.ward.dispose();
    });
  });

  test("brings the cards' alerts up to date with each ack's open ones", () {
    fakeAsync((async) {
      final t = Setup(async)..ward.start(sub);
      t.goLive();
      t.sockets.last.receive({
        'subscribed': {
          'patientIds': ['p1'],
          'openAlerts': [
            {
              'alertId': 'a',
              'patientId': 'p1',
              'metric': 'METRIC_SPO2',
              'severity': 'SEVERITY_CRITICAL',
              'value': 85,
              'threshold': 90,
            },
            {
              'alertId': 'd',
              'patientId': 'p1',
              'metric': 'METRIC_DEVICE_CONNECTION',
              'severity': 'SEVERITY_WARNING',
              'value': 6,
              'threshold': 5,
            },
          ],
        },
      });
      expect(t.ward.state.alerts('p1').single.id, 'a');
      expect(t.ward.state.disconnectAlert('p1', ['d1'], t.now)?.id, 'd');
      expect(t.rulesAsked, ['p1']);

      // Both close while the feed is down; the ack after the reconnect no
      // longer lists them.
      t.sockets.last.onClose(1006, '');
      async.elapse(const Duration(seconds: 1));
      expect(t.sockets, hasLength(2));
      t.goLive();
      t.sockets.last.receive({
        'subscribed': {
          'patient_ids': ['p1'],
          'open_alerts': <Object>[],
        },
      });
      expect(t.ward.state.alerts('p1'), isEmpty);
      expect(t.ward.state.disconnectAlert('p1', ['d1'], t.now), isNull);
      expect(t.ward.covered, {'p1'});
      t.ward.dispose();
    });
  });

  test("doesn't ask again for rules on an ack listing an alert it holds", () {
    fakeAsync((async) {
      // Rules that don't match the alert, so it keeps no bounds.
      final t = Setup(async, rules: const [])..ward.start(sub);
      t.goLive();
      final spo2 = {
        'alertId': 'a',
        'patientId': 'p1',
        'metric': 'METRIC_SPO2',
        'severity': 'SEVERITY_CRITICAL',
        'value': 85,
        'threshold': 90,
      };
      t.sockets.last.receive({'alert': spo2});
      async.flushMicrotasks();
      expect(t.rulesAsked, ['p1']);
      expect(t.ward.state.needsRules('p1'), isTrue);
      t.sockets.last.receive({
        'subscribed': {
          'patientIds': ['p1'],
          'openAlerts': [spo2],
        },
      });
      async.flushMicrotasks();
      expect(t.rulesAsked, ['p1']);
      t.ward.dispose();
    });
  });

  test("asks for a patient's rules when an alert arrives without them", () {
    fakeAsync((async) {
      final t = Setup(async)..ward.start(sub);
      t.goLive();
      t.sockets.last.receive({
        'alert': {
          'alertId': 'a',
          'patientId': 'p1',
          'metric': 'METRIC_SPO2',
          'severity': 'SEVERITY_CRITICAL',
          'value': 85,
          'threshold': 90,
        },
      });
      expect(t.rulesAsked, ['p1']);
      t.ward.dispose();
    });
  });

  test('forgets what the feed covered once it drops', () {
    fakeAsync((async) {
      final t = Setup(async)..ward.start(sub);
      t.goLive();
      t.sockets.last.receive({
        'subscribed': {
          'patientIds': ['p1'],
        },
      });
      expect(t.ward.covered, {'p1'});
      t.sockets.last.onClose(1006, '');
      expect(t.ward.covered, isNull);
      t.ward.dispose();
    });
  });

  test("resume doesn't retry a feed the server refused for good", () {
    fakeAsync((async) {
      final t = Setup(async)..ward.start(sub);
      t.goLive();
      t.sockets.last.onClose(4403, '');
      expect(t.ward.status, LiveStatus.forbidden);
      t.ward
        ..pause()
        ..resume();
      async.elapse(const Duration(minutes: 1));
      expect(t.sockets, hasLength(1));
      expect(t.ward.status, LiveStatus.forbidden);
      t.ward.dispose();
    });
  });

  test('nothing reaches listeners after dispose', () {
    fakeAsync((async) {
      final t = Setup(async)..ward.start(sub);
      t.goLive();
      final socket = t.sockets.last;
      t.ward.dispose();
      final before = t.notified;
      socket.receive({
        'telemetry': {'deviceId': 'd1', 'patientId': 'p1', 'heartRateBpm': 72},
      });
      async.elapse(const Duration(seconds: 5));
      expect(t.notified, before);
      expect(socket.closedWith, 1000);
    });
  });
}
