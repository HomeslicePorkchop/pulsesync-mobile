import 'dart:math';

import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import '../api/models.dart';
import 'live_feed.dart';

/// Ported from pulsesync-dashboard's src/live/wardState.ts; keep the two in
/// step, so a card here shows what the dashboard's tile does.

/// How long after an alert's vital was last out of range the alert stays
/// active. Mirrors the stream workers' WORKERS_ALERT_CLEAR_AFTER (default
/// 60 s), so it usually ends an alert before the workers' AlertCleared
/// arrives; the clear ends it sooner when the app still sees the vital out
/// of range (bounds not loaded yet, or a window it judges differently).
const alertClearAfterMs = 60000;

/// A patient with no frame for this long counts as disconnected, even
/// without a status from the heartbeat detector (pulsesync-backend#13).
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
    required this.detectedAt,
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

  /// When this app received it; for one in a subscribe ack, when it was
  /// raised (never later than the ack).
  final int receivedAt;

  /// When the rules engine raised it (hops.detected_at, the workers' clock),
  /// or null if the alert doesn't say.
  final int? detectedAt;

  /// When this app last saw the vital out of range (or received the alert).
  int lastBreachAt;

  /// The rule's bounds, once fetched: a rule can have both, and either keeps
  /// its condition open. Until then, only the side the alert crossed is
  /// known.
  ({double? min, double? max})? bounds;
}

/// A patient's device has stopped sending: the heartbeat detector's alert
/// (METRIC_DEVICE_CONNECTION), kept apart from the vital-sign conditions so
/// their clear clocks don't apply to it. It ends with its AlertCleared.
class DisconnectAlert {
  DisconnectAlert({
    required this.id,
    required this.severity,
    required this.silentSeconds,
    required this.silentSince,
    required this.timeoutMs,
    required this.detectedAt,
    required this.receivedAt,
  });

  final String id;

  /// 'warning' or 'critical' (the detector sends 'warning').
  final String severity;

  /// How long the device had been silent when the alert was raised.
  final double silentSeconds;

  /// When the silent device's last frame was ingested (ingest's clock), or
  /// null if the alert doesn't say.
  final int? silentSince;

  /// The heartbeat timeout the detector flagged the device after.
  final int timeoutMs;

  /// When the detector raised it (hops.detected_at, the workers' clock), or
  /// null if the alert doesn't say.
  final int? detectedAt;

  /// When this app received it; for one in a subscribe ack, when it was
  /// raised (never later than the ack).
  final int receivedAt;

  /// Null until its AlertCleared; then the devices that were DISCONNECTED
  /// at the clear, by the last_seen_at of that status. The detector keys
  /// its alert per patient, so another of the patient's devices going
  /// silent replaces it, and one device's return clears it while another
  /// is still silent; it stays on the card while one of these is. A status
  /// doesn't say whose device it is, so this holds every DISCONNECTED device
  /// the feed has reported; [WardState.disconnectAlert] picks out the
  /// patient's.
  Map<String, int>? get silentAtClear => _silentAtClear;
  Map<String, int>? _silentAtClear;

  /// Whether it has cleared, though another device may still be silent: its
  /// seconds silent are then the cleared device's, not that one's.
  bool get cleared => _silentAtClear != null;

  /// Seconds the device has been silent by now, counting on from the alert,
  /// rounded as the notification rounds them.
  int silentFor(int now) =>
      (silentSeconds + max(0, now - receivedAt) / 1000).round();
}

class _Device {
  _Device(this.state, this.lastSeenAt);

  /// The state of the status kept, made ONLINE by a newer frame.
  DeviceState state;

  /// The kept status's last_seen_at (ingest's clock).
  int lastSeenAt;

  /// Whether a frame has made the device ONLINE since the kept status, so a
  /// repeat of that status doesn't win the tie and flag it again. If that
  /// frame was the device's late last one (ingest's clock ahead, see
  /// [WardState._applyFrame]), a repeat can't correct it either; the card
  /// still falls back to staleAfterMs.
  bool backByFrame = false;

  /// When the device's newest frame was ingested (ingest's clock).
  int? lastFrameAt;

  /// When this app received the device's newest frame, by its own clock.
  int? frameReceivedAt;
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

  /// One per patient, as the detector keys it: a renotification, or another
  /// of the patient's devices going silent, replaces it. Kept after its
  /// AlertCleared while another device may still be silent (see
  /// [DisconnectAlert.silentAtClear]).
  DisconnectAlert? disconnect;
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
  final _devices = <String, _Device>{};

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
        _applyStatus(status);
      case AlertClearedEvent(:final cleared):
        // The workers have closed the condition, whatever this app makes of
        // the vital. The clear names the condition's latest alert, so one
        // for an alert a renotify has replaced leaves the condition open.
        final p = _patients[cleared.patientId];
        if (p == null) break;
        p.alerts.removeWhere((_, a) => a.id == cleared.alertId);
        if (p.disconnect case final d? when d.id == cleared.alertId) {
          _clearDisconnect(d);
        }
    }
  }

  /// Ends a disconnect alert, but for the devices silent now (see
  /// [DisconnectAlert.silentAtClear]).
  void _clearDisconnect(DisconnectAlert d) {
    d._silentAtClear ??= {
      for (final MapEntry(:key, :value) in _devices.entries)
        if (value.state == DeviceState.DEVICE_STATE_DISCONNECTED)
          key: value.lastSeenAt,
    };
  }

  /// A subscribe ack's open alerts: the latest alert of each open condition
  /// of the patients it covers. They replace those patients' alerts, since
  /// one missed while the feed was down may have closed since, and others
  /// opened; alerts still open are kept as they are. A disconnect alert the
  /// ack doesn't list is cleared as its AlertCleared would (see
  /// [DisconnectAlert.silentAtClear]): the server keys it per patient, so
  /// one device's return closes it while another may still be silent.
  /// Patients the ack doesn't cover are left alone. Returns the patients it
  /// added alerts for.
  Set<String> replaceAlerts(
    List<String> patientIds,
    List<Alert> openAlerts,
    int now,
  ) {
    final covered = patientIds.toSet();
    final open = [
      for (final a in openAlerts)
        if (covered.contains(a.patientId)) a,
    ];
    final ids = {for (final a in open) a.alertId};
    for (final id in covered) {
      final p = _patients[id];
      if (p == null) continue;
      p.alerts.removeWhere((_, a) => !ids.contains(a.id));
      if (p.disconnect case final d? when !ids.contains(d.id)) {
        _clearDisconnect(d);
      }
    }
    final added = <String>{};
    for (final a in open) {
      final p = _patients[a.patientId];
      final held =
          (p?.disconnect?.id == a.alertId && !p!.disconnect!.cleared) ||
          (p?.alerts.values.any((h) => h.id == a.alertId) ?? false);
      if (held) continue;
      // It may have been open a while: count a disconnect's silence from
      // when it was raised, not from the ack. detected_at is the workers'
      // clock, as on the dashboard; one ahead of this phone's counts from
      // the ack.
      final detectedAt = a.hops.hasDetectedAt() ? _ms(a.hops.detectedAt) : now;
      _applyAlert(a, now, receivedAt: min(now, detectedAt));
      added.add(a.patientId);
    }
    return added;
  }

  /// Keeps the device's status with the latest last_seen_at, and on a tie
  /// the DISCONNECTED one: statuses can arrive out of order or more than
  /// once (device_status.proto).
  void _applyStatus(DeviceStatus status) {
    final lastSeenAt = status.hasLastSeenAt() ? _ms(status.lastSeenAt) : 0;
    final known = _devices[status.deviceId];
    if (known == null) {
      _devices[status.deviceId] = _Device(status.state, lastSeenAt);
      return;
    }
    if (lastSeenAt > known.lastSeenAt ||
        (lastSeenAt == known.lastSeenAt &&
            status.state == DeviceState.DEVICE_STATE_DISCONNECTED &&
            !known.backByFrame)) {
      known
        ..state = status.state
        ..lastSeenAt = lastSeenAt
        ..backByFrame = false;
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
    // status said (one saying it's back may have been missed in a gap),
    // unless it's from before that status's last_seen_at: the device's last
    // frame can reach the feed after the status flagging its silence. That
    // last_seen_at is capped at the worker's clock, so if ingest's clock runs
    // ahead, a late last frame can still pass; the card then falls back to
    // marking the patient disconnected after staleAfterMs without frames.
    final device = _devices[frame.deviceId];
    if (device != null &&
        device.state == DeviceState.DEVICE_STATE_DISCONNECTED &&
        (!frame.hasIngestedAt() || ingestedAt > device.lastSeenAt)) {
      device
        ..state = DeviceState.DEVICE_STATE_ONLINE
        ..backByFrame = true;
    }
    if (frame.hasIngestedAt()) {
      final d = _devices.putIfAbsent(
        frame.deviceId,
        () => _Device(DeviceState.DEVICE_STATE_ONLINE, 0),
      );
      if (ingestedAt >= (d.lastFrameAt ?? ingestedAt)) {
        d
          ..lastFrameAt = ingestedAt
          ..frameReceivedAt = now;
      }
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

  void _applyAlert(Alert alert, int now, {int? receivedAt}) {
    final severity = _severities[alert.severity];
    if (severity == null) return;
    final detectedAt = alert.hops.hasDetectedAt()
        ? _ms(alert.hops.detectedAt)
        : null;
    if (alert.metric == Metric.METRIC_DEVICE_CONNECTION) {
      final p = _patient(alert.patientId);
      // A renotification, or another device's silence, replaces it; a late
      // older alert doesn't, as for the vital-sign conditions below, unless
      // the one held has cleared: an older alert still open may be about
      // another device, still silent. detected_at is the clock of whichever
      // worker swept the device, so two devices' alerts raised closer
      // together than the workers' clocks drift can be ordered wrongly; the
      // newer one is then skipped until it renotifies.
      final held = p.disconnect;
      final current = held == null || held.cleared ? null : held.detectedAt;
      if (detectedAt != null && current != null && detectedAt < current) {
        return;
      }
      p.disconnect = DisconnectAlert(
        id: alert.alertId,
        severity: severity,
        // A value from a bad event mustn't break the card's arithmetic.
        silentSeconds: alert.value.isFinite
            ? alert.value.clamp(0, 1e9).toDouble()
            : 0,
        silentSince: alert.hops.hasIngestedAt()
            ? _ms(alert.hops.ingestedAt)
            : null,
        timeoutMs: alert.threshold.isFinite && alert.threshold > 0
            ? (min(alert.threshold, staleAfterMs / 1000) * 1000).round()
            : staleAfterMs,
        detectedAt: detectedAt,
        receivedAt: receivedAt ?? now,
      );
      return;
    }
    final metric = _metricKeys[alert.metric];
    if (metric == null) return;
    // Capped, so a nonsensical window can't make the frame buffer grow
    // without bound; the workers' rules are far shorter.
    final windowMs = alert.hasWindow()
        ? (alert.window.seconds.toInt() * 1000 + alert.window.nanos ~/ 1000000)
              .clamp(0, _maxWindowMs)
        : 0;
    final p = _patient(alert.patientId);
    // One condition per metric, severity and window, as in the workers; a
    // renotification replaces the earlier alert. An older alert arriving
    // late doesn't: the API sends it with its clear again after it
    // (internal/api/live.go, hub.alerted), which mustn't close the newer one.
    // detected_at is the evaluating worker's clock, taken before it claims
    // the condition, so this relies (as the API does) on renotifies being
    // far further apart than the workers' clocks drift; at the default
    // 5 min they are. If not, a newer alert can be skipped, and it ends on
    // alertClearAfterMs rather than its clear.
    final key = '${metric.name}:$severity:$windowMs';
    final current = p.alerts[key]?.detectedAt;
    if (detectedAt != null && current != null && detectedAt < current) return;
    p.alerts[key] = ActiveAlert(
      id: alert.alertId,
      patientId: alert.patientId,
      metric: metric,
      severity: severity,
      value: alert.value,
      threshold: alert.threshold,
      above: alert.value > alert.threshold,
      windowMs: windowMs,
      detectedAt: detectedAt,
      receivedAt: receivedAt ?? now,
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
    return p != null &&
        (p.lastFrameAt != null || p.alerts.isNotEmpty || p.disconnect != null);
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

  /// The patient's disconnect alert, unless none of their devices is
  /// disconnected and each that has sent a frame has sent one since the
  /// silence it's about began, received within the heartbeat timeout:
  /// they're back, though its AlertCleared hasn't arrived (it may have been
  /// missed in a gap). The timeout check catches a device that has stopped
  /// again, and a silence that began later than the alert says: ingest's
  /// clock running ahead of the workers', or the newest alert being about
  /// another of the patient's devices.
  ///
  /// A device this app has never seen send doesn't hold it up, so if that's
  /// the silent one (the alert doesn't say which device it is), a sibling's
  /// frames can hide it. That's likely after a cold start or a long
  /// reconnect, when this app missed the device's last frames.
  ///
  /// After its AlertCleared, it shows only while one of the patient's
  /// devices is still in the silence it was DISCONNECTED in at the clear.
  DisconnectAlert? disconnectAlert(
    String patientId,
    List<String> deviceIds,
    int now,
  ) {
    final d = _patients[patientId]?.disconnect;
    if (d?.silentAtClear case final silent?) {
      final stillSilent = deviceIds.any((id) {
        final x = _devices[id];
        return x != null &&
            x.state == DeviceState.DEVICE_STATE_DISCONNECTED &&
            silent[id] == x.lastSeenAt;
      });
      return stillSilent ? d : null;
    }
    final since = d?.silentSince;
    if (d == null || since == null) return d;
    final devices = [for (final id in deviceIds) ?_devices[id]];
    final sent = [
      for (final x in devices)
        if (x.lastFrameAt != null) x,
    ];
    final back =
        devices.every(
          (x) => x.state != DeviceState.DEVICE_STATE_DISCONNECTED,
        ) &&
        sent.isNotEmpty &&
        sent.every(
          (x) =>
              x.lastFrameAt! > since && now - x.frameReceivedAt! < d.timeoutMs,
        );
    return back ? null : d;
  }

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
    final severities = {
      for (final a in alerts(patientId)) a.severity,
      ?disconnectAlert(patientId, deviceIds, now)?.severity,
    };
    if (severities.contains('critical')) return TileState.critical;
    if (severities.contains('warning')) return TileState.warning;
    if (liveSince == null && wasLive) return TileState.stale;
    if (deviceIds.isEmpty) return TileState.noDevice;
    if (deviceIds.any(
      (id) => _devices[id]?.state == DeviceState.DEVICE_STATE_DISCONNECTED,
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
