import 'dart:math';

import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import '../api/models.dart';
import '../live/ward_state.dart' show staleAfterMs;

/// Ported from pulsesync-dashboard's src/history/series.ts.

/// A line breaks where buckets are missing for longer than this (and at
/// least three buckets): as long as a card takes to call a patient
/// disconnected, so a gap on the chart means one there too.
const _gapMs = staleAfterMs;

class _Agg {
  _Agg(this.avg, this.min, this.max, this.n);
  double avg;
  double min;
  double max;

  /// How many readings the average is over, to fold more in.
  int n;
}

class _Bucket {
  _Bucket(this.t);

  /// Start, in ms since the epoch.
  final int t;
  final vitals = <VitalKey, _Agg>{};
}

/// One point of a vital's line: a bucket's start and its average, minimum
/// and maximum, or a break (all null values) where the line stops.
typedef SeriesPoint = ({int t, double? avg, double? min, double? max});

/// A patient's vitals over a time range, in the API's buckets
/// (GET /v1/patients/{id}/telemetry), with live frames folded in as they
/// arrive. Buckets are by the device's clock (sent_at), as the API's are.
class HistorySeries {
  HistorySeries(HistoryReply reply)
    : from = reply.from.millisecondsSinceEpoch,
      toMicros = isoMicros(reply.to),
      bucketMs = reply.bucketSeconds * 1000 {
    for (final p in reply.points) {
      final t = p.t.millisecondsSinceEpoch;
      final bucket = _Bucket(t);
      for (final MapEntry(key: k, value: a) in p.vitals.entries) {
        // The API counts frames per bucket, not readings per vital; frames
        // usually carry every vital, so weight by that.
        bucket.vitals[k] = _Agg(a.avg, a.min, a.max, max(p.count, 1));
      }
      _buckets[_index(t)] = bucket;
    }
  }

  final int from;

  /// The end of what the API returned, by the server's clock, in whole
  /// microseconds as the server compares times. For a history up to now (no
  /// `to` asked for, as the chart asks), it counted the frames the server
  /// had received before then.
  final int toMicros;
  final int bucketMs;
  final _buckets = <int, _Bucket>{};

  /// Folds a live frame into its bucket, unless the API's reply counted it:
  /// one received before the reply's `to` is skipped, even if sent after it
  /// by a clock that runs fast, and one received from `to` on is added.
  /// Without a receipt time, frames sent before `to` count as counted.
  void addFrame(TelemetryFrame frame) {
    if (!frame.hasSentAt()) return;
    final sent = frame.sentAt.toDateTime().millisecondsSinceEpoch;
    final receipt = frame.hasIngestedAt() ? frame.ingestedAt : frame.sentAt;
    if (timestampMicros(receipt) < toMicros) return;
    final readings = {
      if (frame.hasHeartRateBpm()) VitalKey.heartRate: frame.heartRateBpm,
      if (frame.hasSpo2Percent()) VitalKey.spo2: frame.spo2Percent,
      if (frame.hasTemperatureCelsius())
        VitalKey.temperature: frame.temperatureCelsius,
    };
    final i = _index(sent);
    for (final MapEntry(key: k, value: v) in readings.entries) {
      if (!v.isFinite) continue;
      final bucket = _buckets.putIfAbsent(
        i,
        () => _Bucket(from + i * bucketMs),
      );
      final a = bucket.vitals[k];
      if (a == null) {
        bucket.vitals[k] = _Agg(v, v, v, 1);
      } else {
        a
          ..avg = (a.avg * a.n + v) / (a.n + 1)
          ..min = min(a.min, v)
          ..max = max(a.max, v)
          ..n += 1;
      }
    }
  }

  /// Drops buckets that ended before start, as the window moves on.
  void dropBefore(int start) =>
      _buckets.removeWhere((_, b) => b.t + bucketMs <= start);

  /// One vital's buckets in the window [start, end], oldest first, with a
  /// break where the line should stop.
  List<SeriesPoint> points(VitalKey key, int start, int end) {
    final out = <SeriesPoint>[];
    final breakAfter = max(_gapMs, 3 * bucketMs);
    int? last;
    for (final (b, a) in _inWindow(key, start, end)) {
      if (last != null && b.t - last > breakAfter) {
        out.add((t: last + bucketMs, avg: null, min: null, max: null));
      }
      out.add((t: b.t, avg: a.avg, min: a.min, max: a.max));
      last = b.t;
    }
    return out;
  }

  /// Summary figures over what the chart shows, or null with no readings.
  /// The average is over readings, not buckets.
  ({double avg, double min, double max})? summary(
    VitalKey key,
    int start,
    int end,
  ) {
    var sum = 0.0;
    var n = 0;
    var lo = double.infinity;
    var hi = double.negativeInfinity;
    for (final (_, a) in _inWindow(key, start, end)) {
      sum += a.avg * a.n;
      n += a.n;
      lo = min(lo, a.min);
      hi = max(hi, a.max);
    }
    return n == 0 ? null : (avg: sum / n, min: lo, max: hi);
  }

  List<(_Bucket, _Agg)> _inWindow(VitalKey key, int start, int end) => [
    for (final i in _buckets.keys.toList()..sort())
      if (_buckets[i]! case final b
          when b.t + bucketMs > start && b.t <= end && b.vitals[key] != null)
        (b, b.vitals[key]!),
  ];

  int _index(int t) => ((t - from) / bucketMs).floor();
}

/// A timestamp in whole microseconds since the epoch, truncated as the
/// backend stores and compares times.
int timestampMicros(Timestamp ts) =>
    ts.seconds.toInt() * 1000000 + ts.nanos ~/ 1000;

/// An RFC 3339 time in whole microseconds since the epoch. DateTime keeps
/// microseconds already; this only makes the truncation explicit.
int isoMicros(String iso) => DateTime.parse(iso).microsecondsSinceEpoch;
