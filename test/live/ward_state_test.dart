// Ported from pulsesync-dashboard's src/live/wardState.test.ts, so the app's
// cards are held to the same behaviour as the dashboard's tiles.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/api/models.dart';
import 'package:pulsesync_mobile/live/live_feed.dart';
import 'package:pulsesync_mobile/live/ward_state.dart';

final t0 = DateTime.utc(2026, 11, 10, 12).millisecondsSinceEpoch;
const second = 1000;

/// A live event as the feed delivers it, from protojson.
LiveData event(Map<String, Object?> json) =>
    (decodeLiveEvent(jsonEncode(json))! as DataMessage).data;

LiveData frame(
  int at, {
  double? hr,
  double? spo2,
  double? temp,
  String patientId = 'p1',
}) => event({
  'telemetry': {
    'deviceId': 'd1',
    'patientId': patientId,
    'heartRateBpm': ?hr,
    'spo2Percent': ?spo2,
    'temperatureCelsius': ?temp,
    'ingestedAt': DateTime.fromMillisecondsSinceEpoch(
      at,
      isUtc: true,
    ).toIso8601String(),
  },
});

LiveData alert(
  String id, {
  String metric = 'METRIC_SPO2',
  String severity = 'SEVERITY_CRITICAL',
  required double value,
  required double threshold,
  String? window,
}) => event({
  'alert': {
    'alertId': id,
    'patientId': 'p1',
    'metric': metric,
    'severity': severity,
    'value': value,
    'threshold': threshold,
    'window': ?window,
  },
});

const devices = ['d1'];

Threshold hrCritical(double min, double max) => Threshold(
  metric: VitalKey.heartRate,
  severity: 'critical',
  minValue: min,
  maxValue: max,
  windowSeconds: 0,
);

void main() {
  test('keeps the latest vitals and shows a patient with data as normal', () {
    final s = WardState();
    expect(s.tileState('p1', devices, t0, t0), TileState.waiting);
    s.apply(frame(t0, hr: 72, spo2: 98), t0);
    s.apply(frame(t0 + second, hr: 75), t0 + second);
    expect(s.latest('p1'), {VitalKey.heartRate: 75.0});
    expect(s.tileState('p1', devices, t0 + second, t0), TileState.normal);
  });

  test("shows an alert's severity, critical over warning", () {
    final s = WardState();
    s.apply(
      alert('w', severity: 'SEVERITY_WARNING', value: 93, threshold: 94),
      t0,
    );
    expect(s.tileState('p1', devices, t0, t0), TileState.warning);
    s.apply(alert('c', value: 85, threshold: 90), t0);
    expect(s.tileState('p1', devices, t0, t0), TileState.critical);
    expect(s.allAlerts().map((a) => a.id), ['w', 'c']);
  });

  test(
    'clears an instant alert 60 s after its vital was last out of range',
    () {
      final s = WardState();
      s.apply(alert('a', value: 85, threshold: 90), t0); // below 90
      s.apply(
        frame(t0 + 10 * second, spo2: 86),
        t0 + 10 * second,
      ); // still below
      s.apply(
        frame(t0 + 20 * second, spo2: 95),
        t0 + 20 * second,
      ); // back in range
      s.apply(
        frame(t0 + 30 * second, hr: 80),
        t0 + 30 * second,
      ); // no SpO2: neither
      s.expire(t0 + 10 * second + alertClearAfterMs - 1);
      expect(s.alerts('p1'), hasLength(1));
      s.expire(t0 + 10 * second + alertClearAfterMs);
      expect(s.alerts('p1'), isEmpty);
      expect(
        s.tileState('p1', devices, t0 + 71 * second, t0 + 70 * second),
        TileState.normal,
      );
    },
  );

  test(
    'treats a value equal to the threshold as in range, as the workers do',
    () {
      final s = WardState();
      s.apply(
        alert('a', metric: 'METRIC_HEART_RATE', value: 140, threshold: 130),
        t0,
      );
      s.apply(frame(t0 + 30 * second, hr: 130), t0 + 30 * second);
      s.expire(t0 + alertClearAfterMs);
      expect(s.alerts('p1'), isEmpty);
    },
  );

  test('judges a windowed alert by the average over its window', () {
    final s = WardState();
    for (var i = 0; i <= 30; i++) {
      s.apply(frame(t0 + i * second, hr: 130), t0 + i * second);
    }
    s.apply(
      alert(
        'a',
        metric: 'METRIC_HEART_RATE',
        value: 130,
        threshold: 120,
        window: '30s',
      ),
      t0 + 30 * second,
    );
    // One normal reading doesn't bring the 30 s average back under 120...
    final t1 = t0 + 31 * second;
    s.apply(frame(t1, hr: 90), t1);
    s.expire(t0 + 30 * second + alertClearAfterMs);
    expect(s.alerts('p1'), hasLength(1));
    // ...but 30 s of them does, and the alert clears 60 s after the last
    // breaching average.
    var lastBreach = t1;
    for (var i = 32; i <= 70; i++) {
      final at = t0 + i * second;
      s.apply(frame(at, hr: 90), at);
      if (s.alerts('p1')[0].lastBreachAt == at) lastBreach = at;
    }
    expect(lastBreach, lessThan(t0 + 50 * second));
    s.expire(lastBreach + alertClearAfterMs);
    expect(s.alerts('p1'), isEmpty);
  });

  test("doesn't judge a window it has too few readings for", () {
    final s = WardState();
    s.apply(
      alert(
        'a',
        metric: 'METRIC_HEART_RATE',
        value: 130,
        threshold: 120,
        window: '30s',
      ),
      t0,
    );
    for (var i = 1; i <= 10; i++) {
      s.apply(frame(t0 + i * second, hr: 130), t0 + i * second);
    }
    expect(s.alerts('p1')[0].lastBreachAt, t0);
  });

  test('replaces an alert when the condition renotifies', () {
    final s = WardState();
    s.apply(alert('first', value: 85, threshold: 90), t0);
    s.apply(alert('second', value: 84, threshold: 90), t0 + 5 * 60 * second);
    expect(s.allAlerts().map((a) => a.id), ['second']);
  });

  test('marks a patient disconnected after 10 s without a frame, but only while the feed is up', () {
    final s = WardState();
    s.apply(frame(t0, hr: 72), t0);
    expect(
      s.tileState('p1', devices, t0 + staleAfterMs - 1, t0),
      TileState.normal,
    );
    expect(
      s.tileState('p1', devices, t0 + staleAfterMs, t0),
      TileState.disconnected,
    );
    // Feed down: our connection, not the device, so not disconnected.
    expect(
      s.tileState('p1', devices, t0 + 60 * second, null),
      TileState.normal,
    );
    // Feed back: counts from when it reconnected.
    final back = t0 + 60 * second;
    expect(
      s.tileState('p1', devices, back + staleAfterMs - 1, back),
      TileState.normal,
    );
    // A patient who never sent anything goes from waiting to disconnected.
    expect(s.tileState('p2', ['d2'], t0 + 1, t0), TileState.waiting);
    expect(
      s.tileState('p2', ['d2'], t0 + staleAfterMs, t0),
      TileState.disconnected,
    );
  });

  test('uses device status from the heartbeat detector', () {
    final s = WardState();
    s.apply(frame(t0, hr: 72), t0);
    s.apply(
      event({
        'deviceStatus': {
          'deviceId': 'd1',
          'state': 'DEVICE_STATE_DISCONNECTED',
        },
      }),
      t0,
    );
    expect(s.tileState('p1', devices, t0, t0), TileState.disconnected);
    s.apply(
      event({
        'deviceStatus': {'deviceId': 'd1', 'state': 'DEVICE_STATE_ONLINE'},
      }),
      t0,
    );
    expect(s.tileState('p1', devices, t0, t0), TileState.normal);
  });

  test('still shows an alert for a disconnected patient, and patients without devices', () {
    final s = WardState();
    s.apply(alert('a', value: 85, threshold: 90), t0);
    expect(
      s.tileState('p1', devices, t0 + 30 * second, t0),
      TileState.critical,
    );
    expect(s.tileState('p3', [], t0, t0), TileState.noDevice);
  });

  test('keeps alerts through a feed outage and restarts their clear clock on reconnect', () {
    final s = WardState();
    s.resume(t0);
    s.apply(alert('a', value: 82, threshold: 90), t0);
    final back = t0 + 185 * second;
    s.resume(back);
    s.expire(back + alertClearAfterMs - 1);
    expect(s.alerts('p1'), hasLength(1));
    s.expire(back + alertClearAfterMs);
    expect(s.alerts('p1'), isEmpty);
  });

  test('shows cards as out of date while the feed is down after being up', () {
    final s = WardState();
    s.apply(frame(t0, hr: 72), t0);
    expect(
      s.tileState('p1', devices, t0, null, wasLive: true),
      TileState.stale,
    );
    expect(s.tileState('p1', devices, t0, null), TileState.normal);
    s.apply(alert('a', value: 82, threshold: 90), t0);
    expect(
      s.tileState('p1', devices, t0, null, wasLive: true),
      TileState.critical,
    );
  });

  test(
    'judges both bounds of a two-sided rule once its thresholds are loaded',
    () {
      final s = WardState();
      s.apply(
        alert('a', metric: 'METRIC_HEART_RATE', value: 160, threshold: 150),
        t0,
      );
      s.setRules('p1', [hrCritical(40, 150)], t0);
      for (var i = 1; i <= 61; i++) {
        s.apply(frame(t0 + i * second, hr: 35), t0 + i * second);
      }
      s.expire(t0 + 61 * second);
      expect(s.alerts('p1'), hasLength(1));
    },
  );

  test(
    'applies thresholds only to alerts that arrived before they were requested',
    () {
      final s = WardState();
      s.apply(
        alert('a', metric: 'METRIC_HEART_RATE', value: 30, threshold: 40),
        t0,
      );
      expect(s.needsRules('p1'), isTrue);
      s.setRules('p1', [hrCritical(40, 150)], t0 - 1);
      expect(s.alerts('p1')[0].bounds, isNull);
      s.setRules('p1', [hrCritical(40, 150)], t0);
      expect(s.alerts('p1')[0].bounds, (min: 40.0, max: 150.0));
      expect(s.needsRules('p1'), isFalse);
      s.apply(
        alert(
          'b',
          metric: 'METRIC_HEART_RATE',
          value: 30,
          threshold: 40,
          severity: 'SEVERITY_WARNING',
        ),
        t0 + second,
      );
      expect(s.needsRules('p1'), isTrue);
      expect(s.needsRules('p2'), isFalse);
    },
  );

  test(
    "trusts a rule's other bound only from thresholds fetched after the alert",
    () {
      final s = WardState();
      s.apply(
        alert('old', metric: 'METRIC_HEART_RATE', value: 30, threshold: 40),
        t0 - 60 * second,
      );
      s.setRules('p1', [hrCritical(40, 150)], t0 - 60 * second);
      s.apply(
        alert('a', metric: 'METRIC_HEART_RATE', value: 160, threshold: 150),
        t0,
      );
      expect(s.alerts('p1').firstWhere((x) => x.id == 'a').bounds, isNull);
      s.setRules('p1', [hrCritical(50, 150)], t0 + 100);
      for (var i = 1; i <= 61; i++) {
        s.apply(frame(t0 + i * second, hr: 45), t0 + i * second);
      }
      s.expire(t0 + 61 * second);
      expect(s.alerts('p1').map((x) => x.id), contains('a'));
    },
  );

  test("doesn't trust thresholds that disagree with an alert, and asks for them again", () {
    final s = WardState();
    s.apply(
      alert('a', metric: 'METRIC_HEART_RATE', value: 130, threshold: 120),
      t0,
    );
    s.setRules('p1', [hrCritical(40, 150)], t0 + 100);
    expect(s.alerts('p1')[0].bounds, isNull);
    expect(s.needsRules('p1'), isTrue);
    for (var i = 1; i <= 61; i++) {
      s.apply(frame(t0 + i * second, hr: 130), t0 + i * second);
    }
    s.expire(t0 + 61 * second);
    expect(s.alerts('p1'), hasLength(1));
  });

  test(
    'keeps a windowed alert while it has too little data of its own to judge',
    () {
      final s = WardState();
      s.resume(t0);
      s.apply(
        alert(
          'a',
          metric: 'METRIC_HEART_RATE',
          value: 130,
          threshold: 120,
          window: '300s',
        ),
        t0,
      );
      for (var i = 1; i <= 90; i++) {
        s.apply(frame(t0 + i * second, hr: 90), t0 + i * second);
      }
      s.expire(t0 + 90 * second);
      expect(s.alerts('p1'), hasLength(1));
    },
  );

  test(
    'treats a frame after a disconnected status as the device being back',
    () {
      final s = WardState();
      s.apply(
        event({
          'deviceStatus': {
            'deviceId': 'd1',
            'state': 'DEVICE_STATE_DISCONNECTED',
          },
        }),
        t0,
      );
      expect(s.tileState('p1', devices, t0, t0), TileState.disconnected);
      s.apply(frame(t0 + second, hr: 72), t0 + second);
      expect(s.tileState('p1', devices, t0 + second, t0), TileState.normal);
    },
  );

  test('bounds the frames it keeps', () {
    final s = WardState();
    s.apply(
      alert(
        'a',
        metric: 'METRIC_HEART_RATE',
        value: 130,
        threshold: 120,
        window: '30s',
      ),
      t0,
    );
    for (var i = 0; i < 6000; i++) {
      final at = t0 + i * 50;
      s.apply(frame(at, hr: 130), at);
    }
    expect(s.alerts('p1')[0].lastBreachAt, t0 + 5999 * 50);
  });

  test('keeps at most 20 readings a second per vital over its window, as the workers do', () {
    final s = WardState();
    for (var i = 0; i < 12000; i++) {
      final at = t0 + i * 10;
      s.apply(frame(at, hr: 72), at);
    }
    expect(s.bufferedFrames('p1'), 20 * 3 * 60);
  });

  test('knows which patients the feed has sent anything for', () {
    final s = WardState();
    expect(s.seen('p1'), isFalse);
    s.apply(frame(t0, hr: 72), t0);
    expect(s.seen('p1'), isTrue);
  });
}
