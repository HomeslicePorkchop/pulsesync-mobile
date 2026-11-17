import 'dart:math';

import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import '../api/models.dart';
import 'live_feed.dart';

/// Ported from pulsesync-dashboard's src/live/wardState.ts; keep the two in
/// step, so a card here shows what the dashboard's tile does.

/// How long after an alert's vital was last out of range the alert stays
/// active. Mirrors the stream workers' WORKERS_ALERT_CLEAR_AFTER (default
/// 60 s); the feed has no "cleared" event (pulsesync-backend#36), so the app
/// works it out itself.
const alertClearAfterMs = 60000;

/// A patient with no frame for this long counts as disconnected, until the
/// heartbeat detector (pulsesync-backend#13) sends device status itself.
const staleAfterMs = 10000;

/// Frames kept per patient: at least the longest default rule window (30 s)
/// with room to spare, and more while an alert with a longer window is
/// active.
const _minKeepMs = 60000;

/// Readings per second kept at most, per vital, as the workers size their
/// windows; a frame carries up to all three vitals.
const _maxRate = 20;
const _vitalsPerFrame = 3;

/// The workers average a window only once its samples span at least this
/// fraction of it (minCoverage in internal/workers/rules.go).
const _minCoverage = 0.8;

/// The longest alert window this app keeps frames for.
// The workers keep at most 10 minutes of each patient's readings
// (WORKERS_WINDOW, internal/workers/config.go), so no rule looks back
// further.
const _maxWindowMs = 10 * 60 * 1000;

enum TileState {
  critical,
  warning,
  stale,
  disconnected,
  normal,
  waiting,
  noDevice,
}

typedef Vitals = Map<VitalKey, double>;

class ActiveAlert {
  ActiveAlert({
    required this.id,
    required this.patientId,
    required this.metric,
    required this.severity,
    required this.value,
    required this.threshold,
    required this.above,
    required this.windowMs,
    required this.receivedAt,
    required this.lastBreachAt,
  });

  final String id;
  final String patientId;
  final VitalKey metric;

  /// 'warning' or 'critical'.
  final String severity;
  final double value;
  final double threshold;

  /// True if the rule alerts above the threshold, false below.
  final bool above;

  /// 0 for an instant rule; otherwise the window the rule averages over.
  final int windowMs;

  /// When this app received it.
  final int receivedAt;

  /// When this app last saw the vital out of range (or received the alert).
  int lastBreachAt;

  /// The rule's bounds, once fetched: a rule can have both, and either keeps
  /// its condition open. Until then, only the side the alert crossed is
  /// known.
  ({double? min, double? max})? bounds;
}

class _Frame {
  _Frame(this.vitals, this.ingestedAt);
  final Vitals vitals;

  /// Ingest's clock, which the workers order windows by.
  final int ingestedAt;
}

class _PatientLive {
  final frames = <_Frame>[];
  Vitals? latest;

  /// When this app last received a frame, by its own clock.
  int? lastFrameAt;
  final alerts = <String, ActiveAlert>{};
}

const _metricKeys = {
  Metric.METRIC_HEART_RATE: VitalKey.heartRate,
  Metric.METRIC_SPO2: VitalKey.spo2,
  Metric.METRIC_TEMPERATURE: VitalKey.temperature,
};

const _severities = {
  Severity.SEVERITY_WARNING: 'warning',
  Severity.SEVERITY_CRITICAL: 'critical',
};

int _ms(Timestamp t) => t.toDateTime().millisecondsSinceEpoch;

/// The live state of the followed patients, built from live-feed events:
/// each patient's latest vitals, active alerts and connection. Time is
/// passed in (ms since the epoch), so it's deterministic to test.
class WardState {
  final _patients = <String, _PatientLive>{};
  final _deviceStates = <String, DeviceState>{};

  /// Since when frames have arrived without a gap (the feed's last
  /// reconnect), by this app's clock.
  int _collectingSince = 0;

  void apply(LiveData data, int now) {
    switch (data) {
      case TelemetryEvent(:final frame):
        _applyFrame(frame, now);
      case AlertEvent(:final alert):
        _applyAlert(alert, now);
      case DeviceStatusEvent(:final status):
        _deviceStates[status.deviceId] = status.state;
    }
  }

  _PatientLive _patient(String id) =>
      _patients.putIfAbsent(id, _PatientLive.new);

  void _applyFrame(TelemetryFrame frame, int now) {
    final p = _patient(frame.patientId);
    final vitals = <VitalKey, double>{
      if (frame.hasHeartRateBpm()) VitalKey.heartRate: frame.heartRateBpm,
      if (frame.hasSpo2Percent()) VitalKey.spo2: frame.spo2Percent,
      if (frame.hasTemperatureCelsius())
        VitalKey.temperature: frame.temperatureCelsius,
    };
    final ingestedAt = frame.hasIngestedAt() ? _ms(frame.ingestedAt) : now;
    p.latest = vitals;
    p.lastFrameAt = now;
    // A frame from a device means it's connected, whatever an earlier
    // status said (one saying it's back may have been missed in a gap).
    if (_deviceStates[frame.deviceId] ==
        DeviceState.DEVICE_STATE_DISCONNECTED) {
      _deviceStates.remove(frame.deviceId);
    }
    p.frames.add(_Frame(vitals, ingestedAt));
    final keep = p.alerts.values.fold(_minKeepMs, (k, a) => max(k, a.windowMs));
    final first = p.frames.indexWhere((f) => f.ingestedAt >= ingestedAt - keep);
    if (first > 0) p.frames.removeRange(0, first);
    final maxFrames = (keep / 1000 * _maxRate * _vitalsPerFrame).ceil();
    if (p.frames.length > maxFrames) {
      p.frames.removeRange(0, p.frames.length - maxFrames);
    }

    // Like the workers, a frame keeps an alert's condition open if its vital
    // (averaged over the rule's window, for a windowed rule) is still out of
    // range. A frame without that vital neither breaches nor clears.
    for (final alert in p.alerts.values) {
      final observed = _observe(
        p.frames,
        alert.metric,
        alert.windowMs,
        ingestedAt,
      );
      if (observed == null) {
        // Too little of the window to judge. If that's because this app
        // hasn't been receiving for long enough (it just connected, or
        // reconnected after a gap), the workers may well still see a breach:
        // keep the alert rather than let it clear on missing data.
        if (alert.windowMs > 0 &&
            now - _collectingSince < _minCoverage * alert.windowMs) {
          alert.lastBreachAt = now;
        }
        continue;
      }
      if (_breaches(alert, observed)) alert.lastBreachAt = now;
    }
  }

  void _applyAlert(Alert alert, int now) {
    final metric = _metricKeys[alert.metric];
    final severity = _severities[alert.severity];
    if (metric == null || severity == null) return;
    // Capped, so a nonsensical window can't make the frame buffer grow
    // without bound; the workers' rules are far shorter.
    final windowMs = alert.hasWindow()
        ? (alert.window.seconds.toInt() * 1000 + alert.window.nanos ~/ 1000000)
              .clamp(0, _maxWindowMs)
        : 0;
    final p = _patient(alert.patientId);
    // One condition per metric, severity and window, as in the workers; a
    // renotification replaces the earlier alert.
    p.alerts['${metric.name}:$severity:$windowMs'] = ActiveAlert(
      id: alert.alertId,
      patientId: alert.patientId,
      metric: metric,
      severity: severity,
      value: alert.value,
      threshold: alert.threshold,
      above: alert.value > alert.threshold,
      windowMs: windowMs,
      receivedAt: now,
      lastBreachAt: now,
    );
  }

  /// The patient's effective rules, as requested at requestedAt, for
  /// alerts' bounds. They're applied only to alerts that had arrived by
  /// then: a rule edited later could have opened an alert these rules
  /// wouldn't show.
  void setRules(String patientId, List<Threshold> rules, int requestedAt) {
    final p = _patients[patientId];
    if (p == null) return;
    for (final a in p.alerts.values) {
      if (a.receivedAt <= requestedAt) a.bounds = _boundsFor(rules, a);
    }
  }

  /// Whether the patient's rules should be fetched: an active alert has no
  /// bounds yet.
  bool needsRules(String patientId) =>
      _patients[patientId]?.alerts.values.any((a) => a.bounds == null) ?? false;

  /// The feed is back after a gap. Alerts' clear clocks restart from now:
  /// while it was down nothing could show a vital back in range. Call
  /// [expire] only while the feed is up.
  void resume(int now) {
    _collectingSince = now;
    for (final p in _patients.values) {
      // Frames from before the gap would average over it as if it weren't
      // there; start windows again from fresh data.
      p.frames.clear();
      for (final a in p.alerts.values) {
        a.lastBreachAt = max(a.lastBreachAt, now);
      }
    }
  }

  /// How many frames are kept for the patient (for tests of the bound).
  int bufferedFrames(String patientId) =>
      _patients[patientId]?.frames.length ?? 0;

  /// Whether any event has arrived for the patient, so the feed covers them.
  bool seen(String patientId) {
    final p = _patients[patientId];
    return p != null && (p.lastFrameAt != null || p.alerts.isNotEmpty);
  }

  /// Drops alerts whose vital has been back in range for
  /// [alertClearAfterMs].
  void expire(int now) {
    for (final p in _patients.values) {
      p.alerts.removeWhere((_, a) => now - a.lastBreachAt >= alertClearAfterMs);
    }
  }

  Vitals? latest(String patientId) => _patients[patientId]?.latest;

  List<ActiveAlert> allAlerts() => [
    for (final p in _patients.values) ...p.alerts.values,
  ];

  List<ActiveAlert> alerts(String patientId) => [
    ...?_patients[patientId]?.alerts.values,
  ];

  /// A patient's card state. liveSince is when the feed (re)connected, or
  /// null while it's down: frames stop then because of our connection, not
  /// the patient's devices, so nobody is marked disconnected for it, and
  /// once the feed has been up (wasLive) the card is out of date rather than
  /// normal. Alerts always show.
  TileState tileState(
    String patientId,
    List<String> deviceIds,
    int now,
    int? liveSince, {
    bool wasLive = false,
  }) {
    final alerts = this.alerts(patientId);
    if (alerts.any((a) => a.severity == 'critical')) return TileState.critical;
    if (alerts.any((a) => a.severity == 'warning')) return TileState.warning;
    if (liveSince == null && wasLive) return TileState.stale;
    if (deviceIds.isEmpty) return TileState.noDevice;
    if (deviceIds.any(
      (id) => _deviceStates[id] == DeviceState.DEVICE_STATE_DISCONNECTED,
    )) {
      return TileState.disconnected;
    }
    final lastFrameAt = _patients[patientId]?.lastFrameAt;
    if (liveSince != null &&
        now - max(lastFrameAt ?? 0, liveSince) >= staleAfterMs) {
      return TileState.disconnected;
    }
    return lastFrameAt == null ? TileState.waiting : TileState.normal;
  }
}

/// Whether an observed value breaches the alert's rule, as the workers'
/// Rule.breach decides (exclusive bounds).
bool _breaches(ActiveAlert alert, double v) {
  if (alert.bounds case (:final min, :final max)) {
    return (min != null && v < min) || (max != null && v > max);
  }
  return alert.above ? v > alert.threshold : v < alert.threshold;
}

/// The bounds of the rule an alert came from, matched as the workers key
/// conditions (metric, severity, window), if they agree with the threshold
/// the alert says it crossed; null otherwise, so the alert's own side counts
/// until they're fetched again.
({double? min, double? max})? _boundsFor(
  List<Threshold> rules,
  ActiveAlert alert,
) {
  final rule = rules
      .where(
        (r) =>
            r.metric == alert.metric &&
            r.severity == alert.severity &&
            r.windowSeconds * 1000 == alert.windowMs,
      )
      .firstOrNull;
  if (rule == null) return null;
  final crossed = alert.above ? rule.maxValue : rule.minValue;
  if (crossed != alert.threshold) return null;
  return (min: rule.minValue, max: rule.maxValue);
}

/// The vital as a rule sees it at `at`: the frame's own reading, or the
/// average over the window [at - window, at], as the workers compute it;
/// null if there's no reading or too little of the window.
double? _observe(List<_Frame> frames, VitalKey metric, int windowMs, int at) {
  if (windowMs == 0) return frames.lastOrNull?.vitals[metric];
  var sum = 0.0;
  var n = 0;
  var oldest = 1 << 62;
  for (final f in frames) {
    final v = f.vitals[metric];
    if (v == null || f.ingestedAt < at - windowMs || f.ingestedAt > at) {
      continue;
    }
    oldest = min(oldest, f.ingestedAt);
    sum += v;
    n++;
  }
  if (n == 0 || at - oldest < _minCoverage * windowMs) return null;
  return sum / n;
}
