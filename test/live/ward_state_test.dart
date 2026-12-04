// Ported from pulsesync-dashboard's src/live/wardState.test.ts, so the app's
// cards are held to the same behaviour as the dashboard's tiles.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/api/models.dart';
import 'package:pulsesync_mobile/live/live_feed.dart';
import 'package:pulsesync_mobile/live/ward_state.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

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
  String deviceId = 'd1',
}) => event({
  'telemetry': {
    'deviceId': deviceId,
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

String iso(int at) =>
    DateTime.fromMillisecondsSinceEpoch(at, isUtc: true).toIso8601String();

/// A device status from the heartbeat detector; lastSeenAt is when the
/// device's last frame was ingested.
LiveData status(String state, int lastSeenAt, {String deviceId = 'd1'}) =>
    event({
      'deviceStatus': {
        'deviceId': deviceId,
        'state': 'DEVICE_STATE_$state',
        'lastSeenAt': iso(lastSeenAt),
      },
    });

/// The detector's disconnect alert for a device whose last frame was
/// ingested at silentSince.
LiveData disconnect(
  String id,
  int silentSince, {
  double value = 6,
  int? detectedAt,
}) => event({
  'alert': {
    'alertId': id,
    'patientId': 'p1',
    'metric': 'METRIC_DEVICE_CONNECTION',
    'severity': 'SEVERITY_WARNING',
    'value': value,
    'threshold': 5,
    'hops': {
      'ingestedAt': iso(silentSince),
      'detectedAt': ?(detectedAt == null ? null : iso(detectedAt)),
    },
  },
});

LiveData cleared(String id) => event({
  'alertCleared': {
    'alertId': id,
    'patientId': 'p1',
    'metric': 'METRIC_DEVICE_CONNECTION',
    'severity': 'SEVERITY_WARNING',
  },
});

/// An alert as it comes in a subscribe ack's openAlerts.
Alert openAlert(Map<String, Object?> json) =>
    Alert()..mergeFromProto3Json(json, ignoreUnknownFields: true);

Alert openSpo2(String id, {String patientId = 'p1'}) => openAlert({
  'alertId': id,
  'patientId': patientId,
  'metric': 'METRIC_SPO2',
  'severity': 'SEVERITY_CRITICAL',
  'value': 85,
  'threshold': 90,
});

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

  group("a vital-sign alert's AlertCleared", () {
    LiveData vitalCleared(String id) => event({
      'alertCleared': {
        'alertId': id,
        'patientId': 'p1',
        'metric': 'METRIC_SPO2',
        'severity': 'SEVERITY_CRITICAL',
      },
    });

    test('drops it, though the app still sees the vital out of range', () {
      final s = WardState();
      s.apply(frame(t0, spo2: 85), t0);
      s.apply(alert('a', value: 85, threshold: 90), t0);
      s.apply(frame(t0 + second, spo2: 85), t0 + second);
      expect(s.tileState('p1', devices, t0 + second, t0), TileState.critical);
      s.apply(vitalCleared('a'), t0 + second);
      expect(s.alerts('p1'), isEmpty);
      expect(s.tileState('p1', devices, t0 + second, t0), TileState.normal);
    });

    LiveData detected(String id, int at) => event({
      'alert': {
        'alertId': id,
        'patientId': 'p1',
        'metric': 'METRIC_SPO2',
        'severity': 'SEVERITY_CRITICAL',
        'value': 85,
        'threshold': 90,
        'hops': {'detectedAt': iso(at)},
      },
    });

    test(
      "for a late alert the API sends again doesn't close the newer one",
      () {
        final s = WardState();
        // A was produced late: the condition closed, reopened as B, and only
        // then did A reach the API, which sends A and its clear again.
        s.apply(vitalCleared('A'), t0 + 60 * second);
        s.apply(detected('B', t0 + 70 * second), t0 + 70 * second);
        s.apply(detected('A', t0), t0 + 71 * second);
        s.apply(vitalCleared('A'), t0 + 71 * second);
        expect(s.allAlerts().map((a) => a.id), ['B']);
      },
    );

    test('a newer alert, or one detected at the same time, replaces it', () {
      for (final at in [t0 + 5 * 60 * second, t0]) {
        final s = WardState();
        s.apply(detected('A', t0), t0);
        s.apply(detected('B', at), t0 + second);
        expect(s.allAlerts().map((a) => a.id), ['B']);
      }
    });

    test('without a detection time on either side, a later alert replaces', () {
      final noIncoming = WardState()
        ..apply(detected('A', t0), t0)
        ..apply(alert('B', value: 85, threshold: 90), t0 + second);
      expect(noIncoming.allAlerts().map((a) => a.id), ['B']);
      final noCurrent = WardState()
        ..apply(alert('A', value: 85, threshold: 90), t0)
        ..apply(detected('B', t0 - second), t0 + second);
      expect(noCurrent.allAlerts().map((a) => a.id), ['B']);
    });

    test('a late older alert with no clear after it keeps the newer one', () {
      final s = WardState();
      s.apply(detected('B', t0 + 70 * second), t0 + 70 * second);
      s.apply(detected('A', t0), t0 + 71 * second);
      expect(s.allAlerts().map((a) => a.id), ['B']);
      s.apply(vitalCleared('B'), t0 + 72 * second);
      expect(s.allAlerts(), isEmpty);
    });

    test('that arrives before its alert, then again after it, drops it', () {
      final s = WardState();
      s.apply(vitalCleared('A'), t0);
      s.apply(detected('A', t0 - second), t0 + second);
      s.apply(vitalCleared('A'), t0 + second);
      expect(s.allAlerts(), isEmpty);
    });

    test("for another alert or patient changes nothing", () {
      final s = WardState();
      s.apply(alert('a', value: 85, threshold: 90), t0);
      s.apply(vitalCleared('unknown'), t0);
      s.apply(
        event({
          'alertCleared': {'alertId': 'a', 'patientId': 'p2'},
        }),
        t0,
      );
      expect(s.allAlerts().map((a) => a.id), ['a']);
    });

    test('for an alert a renotify replaced leaves the current one', () {
      final s = WardState();
      s.apply(alert('first', value: 85, threshold: 90), t0);
      s.apply(alert('second', value: 84, threshold: 90), t0 + 5 * 60 * second);
      s.apply(vitalCleared('first'), t0 + 5 * 60 * second);
      expect(s.allAlerts().map((a) => a.id), ['second']);
    });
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
    s.apply(status('DISCONNECTED', t0), t0);
    expect(s.tileState('p1', devices, t0, t0), TileState.disconnected);
    s.apply(status('ONLINE', t0 + second), t0);
    expect(s.tileState('p1', devices, t0, t0), TileState.normal);
  });

  group('keeps the device status with the latest last_seen_at', () {
    test('so a late ONLINE from before a disconnect changes nothing', () {
      final s = WardState();
      s.apply(status('DISCONNECTED', t0), t0);
      s.apply(status('ONLINE', t0 - second), t0);
      expect(s.tileState('p1', devices, t0, t0), TileState.disconnected);
    });

    test('and on a tie the DISCONNECTED one, whichever came first', () {
      for (final order in [
        ['ONLINE', 'DISCONNECTED'],
        ['DISCONNECTED', 'ONLINE'],
      ]) {
        final s = WardState();
        for (final state in order) {
          s.apply(status(state, t0), t0);
        }
        expect(
          s.tileState('p1', devices, t0, t0),
          TileState.disconnected,
          reason: '$order',
        );
      }
    });

    test('and a duplicate changes nothing', () {
      final s = WardState();
      s.apply(status('DISCONNECTED', t0), t0);
      s.apply(status('ONLINE', t0 + second), t0);
      s.apply(status('DISCONNECTED', t0), t0);
      expect(s.tileState('p1', devices, t0, t0), TileState.waiting);
      s.apply(status('ONLINE', t0 + second), t0);
      expect(s.tileState('p1', devices, t0, t0), TileState.waiting);
    });

    test('nor does one after a frame brought the device back', () {
      final s = WardState();
      s.apply(status('DISCONNECTED', t0), t0);
      s.apply(frame(t0 + 3 * second, hr: 72), t0 + 3 * second);
      s.apply(status('DISCONNECTED', t0), t0 + 3 * second);
      expect(s.tileState('p1', devices, t0 + 3 * second, t0), TileState.normal);
      // A new silence still counts.
      s.apply(status('DISCONNECTED', t0 + 3 * second), t0 + 9 * second);
      expect(
        s.tileState('p1', devices, t0 + 9 * second, t0),
        TileState.disconnected,
      );
    });

    test('while a newer frame still marks the device connected', () {
      final s = WardState();
      s.apply(status('DISCONNECTED', t0), t0);
      // The last frame before the silence, reaching the feed late.
      s.apply(frame(t0, hr: 72), t0);
      expect(s.tileState('p1', devices, t0, t0), TileState.disconnected);
      s.apply(frame(t0 + second, hr: 72), t0 + second);
      expect(s.tileState('p1', devices, t0 + second, t0), TileState.normal);
    });
  });

  group('a disconnect alert', () {
    test(
      'shows on the card with the seconds silent, apart from the vitals',
      () {
        final s = WardState();
        s.apply(frame(t0, hr: 72), t0);
        s.apply(disconnect('d-a', t0, value: 6), t0 + 6 * second);
        expect(s.alerts('p1'), isEmpty);
        expect(
          s.tileState('p1', devices, t0 + 6 * second, t0),
          TileState.warning,
        );
        expect(
          s
              .disconnectAlert('p1', devices, t0 + 9 * second)!
              .silentFor(t0 + 9 * second),
          9,
        );
        // The vital-sign clear clock doesn't touch it.
        s.expire(t0 + 10 * 60 * second);
        expect(
          s.disconnectAlert('p1', devices, t0 + 10 * 60 * second)?.id,
          'd-a',
        );
        // A critical vital still outranks it.
        s.apply(alert('v', value: 85, threshold: 90), t0 + 7 * second);
        expect(
          s.tileState('p1', devices, t0 + 7 * second, t0),
          TileState.critical,
        );
      },
    );

    test('is replaced when it renotifies', () {
      final s = WardState();
      s.apply(disconnect('d-a', t0, value: 6), t0 + 6 * second);
      s.apply(disconnect('d-b', t0, value: 306), t0 + 306 * second);
      final d = s.disconnectAlert('p1', devices, t0 + 306 * second)!;
      expect(d.id, 'd-b');
      expect(d.silentFor(t0 + 306 * second), 306);
    });

    test('a late older one, re-sent with its clear, leaves the newer one', () {
      final s = WardState();
      s.apply(status('DISCONNECTED', t0), t0 + 6 * second);
      s.apply(
        disconnect('d-b', t0, value: 306, detectedAt: t0 + 306 * second),
        t0 + 306 * second,
      );
      // d-a, raised 5 min earlier, lands late; the API sends its clear
      // again after it.
      s.apply(
        disconnect('d-a', t0, detectedAt: t0 + 6 * second),
        t0 + 307 * second,
      );
      s.apply(cleared('d-a'), t0 + 307 * second);
      final d = s.disconnectAlert('p1', devices, t0 + 307 * second)!;
      expect(d.id, 'd-b');
      expect(d.cleared, isFalse);
      expect(d.silentFor(t0 + 307 * second), 307);
    });

    test('a newer one, one detected at the same time, or one without a '
        'detection time on either side replaces it', () {
      final s = WardState();
      s.apply(disconnect('d-a', t0, detectedAt: t0 + 6 * second), t0);
      s.apply(disconnect('d-b', t0, detectedAt: t0 + 6 * second), t0);
      expect(
        s.disconnectAlert('p1', devices, t0)?.id,
        'd-b',
        reason: 'detected at the same time',
      );
      s.apply(disconnect('d-c', t0, detectedAt: t0 + 306 * second), t0);
      expect(
        s.disconnectAlert('p1', devices, t0)?.id,
        'd-c',
        reason: 'detected later',
      );
      s.apply(disconnect('d-d', t0), t0);
      expect(
        s.disconnectAlert('p1', devices, t0)?.id,
        'd-d',
        reason: 'no detection time on the new one',
      );
      s.apply(disconnect('d-e', t0, detectedAt: t0), t0);
      expect(
        s.disconnectAlert('p1', devices, t0)?.id,
        'd-e',
        reason: 'no detection time on the one held',
      );
    });

    test('an older one still open replaces a newer one that has cleared', () {
      final s = WardState();
      const both = ['d1', 'd2'];
      // d2's alert, detected after d1's (whose produce is held up).
      s.apply(status('DISCONNECTED', t0, deviceId: 'd2'), t0 + 16 * second);
      s.apply(
        disconnect('d-b', t0, detectedAt: t0 + 16 * second),
        t0 + 16 * second,
      );
      // d2 comes back before d1's alert or status arrives.
      s.apply(
        status('ONLINE', t0 + 19 * second, deviceId: 'd2'),
        t0 + 20 * second,
      );
      s.apply(cleared('d-b'), t0 + 20 * second);
      s.apply(
        disconnect('d-a', t0, detectedAt: t0 + 6 * second),
        t0 + 21 * second,
      );
      s.apply(status('DISCONNECTED', t0), t0 + 21 * second);
      final d = s.disconnectAlert('p1', both, t0 + 21 * second)!;
      expect(d.id, 'd-a');
      expect(d.cleared, isFalse);
    });

    test('a late older one and its clear, after the newer one cleared, show '
        'only while a device is still silent', () {
      final s = WardState();
      const both = ['d1', 'd2'];
      s.apply(status('DISCONNECTED', t0), t0 + 6 * second);
      s.apply(
        disconnect('d-b', t0, value: 306, detectedAt: t0 + 306 * second),
        t0 + 306 * second,
      );
      s.apply(
        status('DISCONNECTED', t0 + 290 * second, deviceId: 'd2'),
        t0 + 300 * second,
      );
      // d1 comes back while d2 is silent.
      s.apply(status('ONLINE', t0 + 309 * second), t0 + 310 * second);
      s.apply(cleared('d-b'), t0 + 310 * second);
      // d1's earlier alert lands late, and the API sends its clear after it.
      s.apply(
        disconnect('d-a', t0, detectedAt: t0 + 6 * second),
        t0 + 311 * second,
      );
      s.apply(cleared('d-a'), t0 + 311 * second);
      expect(s.disconnectAlert('p1', both, t0 + 311 * second)!.cleared, isTrue);
      s.apply(
        status('ONLINE', t0 + 320 * second, deviceId: 'd2'),
        t0 + 321 * second,
      );
      expect(s.disconnectAlert('p1', both, t0 + 321 * second), isNull);
    });

    test('goes away on its AlertCleared, not on an earlier one', () {
      final s = WardState();
      s.apply(disconnect('d-a', t0), t0);
      s.apply(disconnect('d-b', t0), t0);
      s.apply(cleared('d-a'), t0);
      expect(s.disconnectAlert('p1', devices, t0)?.id, 'd-b');
      s.apply(cleared('d-b'), t0);
      expect(s.disconnectAlert('p1', devices, t0), isNull);
      expect(s.tileState('p1', devices, t0, t0), TileState.waiting);
    });

    test("goes away once the patient's devices are sending again", () {
      final s = WardState();
      // The spare never sends. It mustn't hold the alert up.
      const listed = ['d1', 'spare'];
      s.apply(disconnect('d-a', t0), t0 + 6 * second);
      // The silent device's last frame, arriving late, isn't a return.
      s.apply(frame(t0, hr: 72), t0 + 6 * second);
      expect(s.disconnectAlert('p1', listed, t0 + 6 * second), isNotNull);
      s.apply(status('DISCONNECTED', t0), t0 + 6 * second);
      expect(s.disconnectAlert('p1', listed, t0 + 6 * second), isNotNull);
      s.apply(frame(t0 + 7 * second, hr: 72), t0 + 7 * second);
      expect(s.disconnectAlert('p1', listed, t0 + 7 * second), isNull);
      expect(s.tileState('p1', listed, t0 + 7 * second, t0), TileState.normal);
    });

    test('goes away when its device sends again without a status', () {
      final s = WardState();
      s.apply(disconnect('d-a', t0), t0 + 6 * second);
      s.apply(frame(t0, hr: 72), t0 + 6 * second);
      expect(s.disconnectAlert('p1', devices, t0 + 6 * second), isNotNull);
      s.apply(frame(t0 + 7 * second, hr: 72), t0 + 7 * second);
      expect(s.disconnectAlert('p1', devices, t0 + 7 * second), isNull);
    });

    test('stays while another of the patient\'s devices is disconnected', () {
      final s = WardState();
      const both = ['d1', 'd2'];
      s.apply(disconnect('d-a', t0), t0 + 6 * second);
      s.apply(status('DISCONNECTED', t0, deviceId: 'd2'), t0 + 6 * second);
      // d1 keeps sending; d2 is the silent one.
      s.apply(frame(t0 + 7 * second, hr: 72), t0 + 7 * second);
      expect(s.disconnectAlert('p1', both, t0 + 7 * second), isNotNull);
    });

    test(
      "stays after its AlertCleared while another device is still silent",
      () {
        final s = WardState();
        const both = ['d1', 'd2'];
        // d2 goes silent, then d1: d1's alert replaces d2's, as the detector
        // keys them per patient.
        s.apply(status('DISCONNECTED', t0, deviceId: 'd2'), t0 + 6 * second);
        s.apply(disconnect('d-b', t0), t0 + 6 * second);
        s.apply(status('DISCONNECTED', t0 + 2 * second), t0 + 8 * second);
        s.apply(disconnect('d-a', t0 + 2 * second), t0 + 8 * second);
        // d1 comes back; its clear may arrive before its status.
        s.apply(cleared('d-a'), t0 + 20 * second);
        expect(s.disconnectAlert('p1', both, t0 + 20 * second)?.id, 'd-a');
        s.apply(status('ONLINE', t0 + 20 * second), t0 + 20 * second);
        s.apply(frame(t0 + 20 * second, hr: 72), t0 + 20 * second);
        expect(s.disconnectAlert('p1', both, t0 + 21 * second)?.id, 'd-a');
        expect(
          s.tileState('p1', both, t0 + 21 * second, t0),
          TileState.warning,
        );
        // Then d2 comes back too.
        s.apply(
          status('ONLINE', t0 + 30 * second, deviceId: 'd2'),
          t0 + 30 * second,
        );
        expect(s.disconnectAlert('p1', both, t0 + 30 * second), isNull);
        // A new silence of d2's isn't the one the alert was kept for: its own
        // alert follows.
        s.apply(
          status('DISCONNECTED', t0 + 40 * second, deviceId: 'd2'),
          t0 + 46 * second,
        );
        expect(s.disconnectAlert('p1', both, t0 + 46 * second), isNull);
      },
    );

    test('with one device, stays after a clear that beats its ONLINE status, '
        'without its seconds', () {
      final s = WardState();
      s.apply(status('DISCONNECTED', t0), t0 + 6 * second);
      s.apply(disconnect('d-a', t0), t0 + 6 * second);
      s.apply(cleared('d-a'), t0 + 20 * second);
      final d = s.disconnectAlert('p1', devices, t0 + 20 * second)!;
      expect(d.cleared, isTrue);
      s.apply(status('ONLINE', t0 + 20 * second), t0 + 20 * second);
      expect(s.disconnectAlert('p1', devices, t0 + 20 * second), isNull);
    });

    test('with one device, goes once a frame shows it back', () {
      final s = WardState();
      s.apply(status('DISCONNECTED', t0), t0 + 6 * second);
      s.apply(disconnect('d-a', t0), t0 + 6 * second);
      s.apply(cleared('d-a'), t0 + 20 * second);
      s.apply(frame(t0 + 20 * second, hr: 72), t0 + 20 * second);
      expect(s.disconnectAlert('p1', devices, t0 + 20 * second), isNull);
    });

    test("isn't hidden by another device's frames without a status", () {
      final s = WardState();
      const both = ['d1', 'd2'];
      s.apply(frame(t0, hr: 72), t0);
      // A renotify after the feed missed d1's DISCONNECTED status.
      s.apply(disconnect('d-b', t0, value: 300), t0 + 300 * second);
      s.apply(
        frame(t0 + 301 * second, hr: 72, deviceId: 'd2'),
        t0 + 301 * second,
      );
      expect(s.disconnectAlert('p1', both, t0 + 301 * second)?.id, 'd-b');
      // Once d1 sends again too, both are back.
      s.apply(frame(t0 + 302 * second, hr: 72), t0 + 302 * second);
      expect(s.disconnectAlert('p1', both, t0 + 302 * second), isNull);
    });

    test('stays when the device stopped again, though the alert says it '
        'went silent earlier', () {
      final s = WardState();
      // Ingest's clock ahead: the workers capped both frames' arrival, so
      // the alert dates the silence from the first of them.
      s.apply(frame(t0, hr: 72), t0);
      s.apply(frame(t0 + second, hr: 72), t0 + second);
      s.apply(disconnect('d-a', t0), t0 + 7 * second);
      expect(s.disconnectAlert('p1', devices, t0 + 7 * second)?.id, 'd-a');
      // Sending again hides it.
      s.apply(frame(t0 + 8 * second, hr: 72), t0 + 8 * second);
      expect(s.disconnectAlert('p1', devices, t0 + 8 * second), isNull);
    });

    test("stays while a device that went silent later hasn't sent", () {
      final s = WardState();
      const both = ['d1', 'd2'];
      s.apply(frame(t0, hr: 72), t0);
      s.apply(
        frame(t0 + 60 * second, hr: 72, deviceId: 'd2'),
        t0 + 60 * second,
      );
      // d1's renotify, after d2's own alert and status were missed; d1 is
      // back without its clear.
      s.apply(disconnect('d-a2', t0, value: 300), t0 + 300 * second);
      s.apply(frame(t0 + 301 * second, hr: 72), t0 + 301 * second);
      expect(s.disconnectAlert('p1', both, t0 + 301 * second)?.id, 'd-a2');
    });

    test('counts the seconds silent as the notification rounds them', () {
      final s = WardState();
      s.apply(disconnect('d-a', t0, value: 6.5), t0);
      final d = s.disconnectAlert('p1', devices, t0)!;
      expect(d.silentFor(t0), 7);
      expect(d.silentFor(t0 + 499), 7);
      expect(d.silentFor(t0 + 500), 7);
      expect(d.silentFor(t0 + 1000), 8);
    });

    test('without the time the silence began, stays until it clears', () {
      final s = WardState();
      s.apply(
        event({
          'alert': {
            'alertId': 'd-a',
            'patientId': 'p1',
            'metric': 'METRIC_DEVICE_CONNECTION',
            'severity': 'SEVERITY_WARNING',
            'value': 6,
            'threshold': 5,
          },
        }),
        t0,
      );
      s.apply(frame(t0 + 7 * second, hr: 72), t0 + 7 * second);
      expect(s.disconnectAlert('p1', devices, t0 + 7 * second)?.id, 'd-a');
      s.apply(
        event({
          'alert_cleared': {'alertId': 'd-a', 'patientId': 'p1'},
        }),
        t0 + 7 * second,
      );
      expect(s.disconnectAlert('p1', devices, t0 + 7 * second), isNull);
    });

    test("can't break the card with a value that isn't a number", () {
      final s = WardState();
      for (final value in ['NaN', 'Infinity', '-5']) {
        s.apply(
          event({
            'alert': {
              'alertId': 'd-$value',
              'patientId': 'p1',
              'metric': 'METRIC_DEVICE_CONNECTION',
              'severity': 'SEVERITY_WARNING',
              'value': value,
            },
          }),
          t0,
        );
        expect(s.disconnectAlert('p1', devices, t0)!.silentFor(t0), 0);
      }
    });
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

  group("a subscribe ack's open alerts", () {
    test('show on the card right away, a disconnect counted from when it was '
        'raised', () {
      final s = WardState();
      s.replaceAlerts(
        ['p1'],
        [
          openSpo2('a1'),
          openAlert({
            'alertId': 'd-a',
            'patientId': 'p1',
            'metric': 'METRIC_DEVICE_CONNECTION',
            'severity': 'SEVERITY_WARNING',
            'value': 6,
            'threshold': 5,
            'hops': {'detectedAt': iso(t0)},
          }),
        ],
        t0 + 60 * second,
      );
      expect(s.alerts('p1').single.id, 'a1');
      final d = s.disconnectAlert('p1', devices, t0 + 60 * second)!;
      expect(d.id, 'd-a');
      expect(d.silentFor(t0 + 60 * second), 66);
      expect(
        s.tileState('p1', devices, t0 + 60 * second, t0 + 60 * second),
        TileState.critical,
      );
      expect(s.needsRules('p1'), isTrue);
    });

    test('drop the alerts held that are no longer open, and keep the rest '
        'as they are', () {
      final s = WardState();
      s.apply(alert('a1', value: 85, threshold: 90), t0);
      s.apply(
        alert('w1', severity: 'SEVERITY_WARNING', value: 93, threshold: 94),
        t0,
      );
      s.apply(disconnect('d-a', t0), t0);
      final kept = s.alerts('p1').firstWhere((a) => a.id == 'a1');
      s.replaceAlerts(['p1'], [openSpo2('a1')], t0 + second);
      expect(s.alerts('p1').single, same(kept));
      expect(s.disconnectAlert('p1', devices, t0 + second), isNull);
      expect(s.replaceAlerts(['p1'], [openSpo2('a1')], t0 + second), isEmpty);
      s.replaceAlerts(['p1'], [], t0 + 2 * second);
      expect(s.alerts('p1'), isEmpty);
      expect(
        s.tileState('p1', devices, t0 + 2 * second, t0),
        TileState.waiting,
      );
    });

    test("replace a held alert with its condition's newer one, which needs "
        'its rules', () {
      final s = WardState();
      s.apply(alert('a1', value: 85, threshold: 90), t0);
      s.setRules('p1', [
        const Threshold(
          metric: VitalKey.spo2,
          severity: 'critical',
          minValue: 90,
          maxValue: null,
          windowSeconds: 0,
        ),
      ], t0);
      expect(s.needsRules('p1'), isFalse);
      // A renotify missed while the feed was down.
      final added = s.replaceAlerts(['p1'], [openSpo2('a2')], t0 + second);
      expect(added, {'p1'});
      expect(s.alerts('p1').single.id, 'a2');
      expect(s.alerts('p1').single.bounds, isNull);
      expect(s.needsRules('p1'), isTrue);
    });

    test("leave patients the ack doesn't cover alone", () {
      final s = WardState();
      s.apply(alert('a1', value: 85, threshold: 90), t0);
      s.replaceAlerts(
        ['p2'],
        [openSpo2('b1', patientId: 'p2'), openSpo2('a2')],
        t0 + second,
      );
      expect(s.alerts('p1').single.id, 'a1');
      expect(s.alerts('p2').single.id, 'b1');
    });

    test('keep a cleared disconnect while another device is still silent', () {
      final s = WardState();
      const both = ['d1', 'd2'];
      s.apply(status('DISCONNECTED', t0, deviceId: 'd2'), t0 + 6 * second);
      s.apply(disconnect('d-a', t0), t0 + 6 * second);
      s.apply(cleared('d-a'), t0 + 20 * second);
      // The server closed the patient's condition with d1's clear.
      s.replaceAlerts(['p1'], [], t0 + 30 * second);
      expect(s.disconnectAlert('p1', both, t0 + 30 * second)?.id, 'd-a');
    });

    test('keep a disconnect whose clear was missed while another device is '
        'still silent', () {
      final s = WardState();
      const both = ['d1', 'd2'];
      s.apply(status('DISCONNECTED', t0, deviceId: 'd2'), t0 + 6 * second);
      s.apply(status('DISCONNECTED', t0), t0 + 6 * second);
      s.apply(disconnect('d-a', t0), t0 + 6 * second);
      // The feed was down while d1 came back; the ack lists nothing.
      s.replaceAlerts(['p1'], [], t0 + 30 * second);
      final d = s.disconnectAlert('p1', both, t0 + 30 * second)!;
      expect(d.cleared, isTrue);
      s.apply(
        status('ONLINE', t0 + 30 * second, deviceId: 'd2'),
        t0 + 31 * second,
      );
      s.apply(status('ONLINE', t0 + 30 * second), t0 + 31 * second);
      expect(s.disconnectAlert('p1', both, t0 + 31 * second), isNull);
    });

    test('reopen a cleared disconnect the ack lists as open', () {
      final s = WardState();
      const both = ['d1', 'd2'];
      s.apply(status('DISCONNECTED', t0, deviceId: 'd2'), t0 + 6 * second);
      s.apply(disconnect('d-a', t0), t0 + 6 * second);
      s.apply(cleared('d-a'), t0 + 20 * second);
      s.replaceAlerts(
        ['p1'],
        [
          openAlert({
            'alertId': 'd-a',
            'patientId': 'p1',
            'metric': 'METRIC_DEVICE_CONNECTION',
            'severity': 'SEVERITY_WARNING',
            'value': 6,
            'threshold': 5,
          }),
        ],
        t0 + 30 * second,
      );
      expect(s.disconnectAlert('p1', both, t0 + 30 * second)!.cleared, isFalse);
      // The server still has it open, so d2's return doesn't end it.
      s.apply(
        status('ONLINE', t0 + 30 * second, deviceId: 'd2'),
        t0 + 31 * second,
      );
      expect(s.disconnectAlert('p1', both, t0 + 31 * second)?.id, 'd-a');
    });

    test('replace a cleared disconnect with an older open one', () {
      final s = WardState();
      const both = ['d1', 'd2'];
      s.apply(status('DISCONNECTED', t0, deviceId: 'd2'), t0 + 20 * second);
      s.apply(
        disconnect('d-b', t0, detectedAt: t0 + 20 * second),
        t0 + 20 * second,
      );
      // d2 comes back.
      s.apply(
        status('ONLINE', t0 + 29 * second, deviceId: 'd2'),
        t0 + 30 * second,
      );
      s.apply(cleared('d-b'), t0 + 30 * second);
      // d1's alert, detected before d2's, missed while the feed was down.
      s.replaceAlerts(
        ['p1'],
        [
          openAlert({
            'alertId': 'd-a',
            'patientId': 'p1',
            'metric': 'METRIC_DEVICE_CONNECTION',
            'severity': 'SEVERITY_WARNING',
            'value': 6,
            'threshold': 5,
            'hops': {'detectedAt': iso(t0 + 6 * second)},
          }),
        ],
        t0 + 60 * second,
      );
      final d = s.disconnectAlert('p1', both, t0 + 60 * second)!;
      expect(d.id, 'd-a');
      expect(d.cleared, isFalse);
    });

    test("replace a cleared disconnect with the ack's open one", () {
      final s = WardState();
      const both = ['d1', 'd2'];
      s.apply(status('DISCONNECTED', t0, deviceId: 'd2'), t0 + 6 * second);
      s.apply(disconnect('d-a', t0), t0 + 6 * second);
      s.apply(cleared('d-a'), t0 + 20 * second);
      s.replaceAlerts(
        ['p1'],
        [
          openAlert({
            'alertId': 'd-b',
            'patientId': 'p1',
            'metric': 'METRIC_DEVICE_CONNECTION',
            'severity': 'SEVERITY_WARNING',
            'value': 300,
            'threshold': 5,
          }),
        ],
        t0 + 300 * second,
      );
      final d = s.disconnectAlert('p1', both, t0 + 300 * second)!;
      expect(d.id, 'd-b');
      expect(d.cleared, isFalse);
      expect(d.silentFor(t0 + 300 * second), 300);
    });
  });

  test('knows which patients the feed has sent anything for', () {
    final s = WardState();
    expect(s.seen('p1'), isFalse);
    s.apply(frame(t0, hr: 72), t0);
    expect(s.seen('p1'), isTrue);
  });
}
