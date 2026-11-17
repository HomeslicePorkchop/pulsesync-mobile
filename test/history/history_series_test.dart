// Ported from pulsesync-dashboard's src/history/series.test.ts.
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_mobile/api/models.dart';
import 'package:pulsesync_mobile/history/history_series.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

final from = DateTime.utc(2026, 11, 13, 12).millisecondsSinceEpoch;
String iso(int ms) =>
    DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();

/// Every bucket, for tests not about the window.
const all = (start: -(1 << 62), end: 1 << 62);

Map<String, Object?> agg(double avg, [double? min, double? max]) => {
  'avg': avg,
  'min': min ?? avg,
  'max': max ?? avg,
};

Map<String, Object?> point(
  int offsetS,
  double? hr, {
  int count = 1,
  Map<String, Object?>? heartRate,
}) => {
  't': iso(from + offsetS * 1000),
  'count': count,
  'heart_rate': heartRate ?? (hr == null ? null : agg(hr)),
  'spo2': null,
  'temperature': null,
};

HistorySeries series(
  List<Map<String, Object?>> points, {
  int bucketSeconds = 5,
  int toS = 60,
}) => HistorySeries(
  HistoryReply.fromJson({
    'from': iso(from),
    'to': iso(from + toS * 1000),
    'bucket_seconds': bucketSeconds,
    'points': points,
  }),
);

TelemetryFrame frame(
  int offsetMs, {
  double? hr,
  double? spo2,
  int? ingestedOffsetMs,
}) {
  final f = TelemetryFrame(patientId: 'p1')
    ..sentAt = Timestamp.fromDateTime(
      DateTime.fromMillisecondsSinceEpoch(from + offsetMs, isUtc: true),
    );
  if (ingestedOffsetMs != null) {
    f.ingestedAt = Timestamp.fromDateTime(
      DateTime.fromMillisecondsSinceEpoch(from + ingestedOffsetMs, isUtc: true),
    );
  }
  if (hr != null) f.heartRateBpm = hr;
  if (spo2 != null) f.spo2Percent = spo2;
  return f;
}

/// The averages of a vital's line, with null for a break.
List<double?> avgs(
  HistorySeries s,
  VitalKey k, [
  ({int start, int end}) w = all,
]) => [for (final p in s.points(k, w.start, w.end)) p.avg];

void main() {
  test("turns the API's buckets into points, with their times", () {
    final s = series([point(0, 70), point(5, 72)]);
    expect(s.points(VitalKey.heartRate, all.start, all.end), [
      (t: from, avg: 70.0, min: 70.0, max: 70.0),
      (t: from + 5000, avg: 72.0, min: 72.0, max: 72.0),
    ]);
    expect(s.points(VitalKey.spo2, all.start, all.end), isEmpty);
  });

  test('breaks the line over a gap longer than 10 s', () {
    final s = series([point(0, 70), point(5, 71), point(30, 72)]);
    final pts = s.points(VitalKey.heartRate, all.start, all.end);
    expect(pts.map((p) => p.avg), [70, 71, null, 72]);
    expect(pts[2].t, from + 10000);
  });

  test('breaks only after three missing buckets, for wide buckets', () {
    final s = series(
      [point(0, 70), point(180, 71), point(420, 72)],
      bucketSeconds: 60,
      toS: 600,
    );
    expect(avgs(s, VitalKey.heartRate), [70, 71, null, 72]);
  });

  test(
    'folds live frames into the bucket they were sent in, weighted by readings',
    () {
      final s = series([point(60, 70, count: 3)], toS: 61);
      s.addFrame(frame(61000, hr: 90));
      expect(s.points(VitalKey.heartRate, all.start, all.end), [
        (t: from + 60000, avg: 75.0, min: 70.0, max: 90.0),
      ]);
    },
  );

  test(
    "starts new buckets for later frames, on the API's bucket boundaries",
    () {
      final s = series([], toS: 60);
      s.addFrame(frame(62500, hr: 80, spo2: 97));
      s.addFrame(frame(64999, hr: 82));
      s.addFrame(frame(65000, hr: 84));
      expect(s.points(VitalKey.heartRate, all.start, all.end), [
        (t: from + 60000, avg: 81.0, min: 80.0, max: 82.0),
        (t: from + 65000, avg: 84.0, min: 84.0, max: 84.0),
      ]);
      expect(avgs(s, VitalKey.spo2), [97]);
    },
  );

  test("counts frames sent before the history's end as counted, without a receipt time", () {
    final s = series([point(55, 70)], toS: 60);
    s.addFrame(frame(59999, hr: 200));
    expect(avgs(s, VitalKey.heartRate), [70]);
  });

  test("skips frames the server had by the history's end, by its clock", () {
    final s = series([point(55, 70)], toS: 60);
    s.addFrame(frame(58000, hr: 200, ingestedOffsetMs: 59000));
    expect(avgs(s, VitalKey.heartRate), [70]);
  });

  test("skips frames from a fast device clock that the server had by the history's end", () {
    final s = series([point(70, 90)], toS: 60);
    s.addFrame(frame(71000, hr: 200, ingestedOffsetMs: 55000));
    expect(avgs(s, VitalKey.heartRate), [90]);
  });

  test(
    "adds frames the server received from the history's end on, whenever sent",
    () {
      final s = series([point(70, 90)], toS: 60);
      s.addFrame(frame(71000, hr: 100, ingestedOffsetMs: 60000));
      expect(avgs(s, VitalKey.heartRate), [95]);
    },
  );

  test("compares receipt times with the history's end in whole microseconds, as the server does", () {
    final toS = from ~/ 1000 + 60;
    final s = HistorySeries(
      HistoryReply.fromJson({
        'from': iso(from),
        // The reply ends 300.5 µs into its last second (Go writes nanoseconds).
        'to': iso(from + 60000).replaceAll('.000Z', '.000300500Z'),
        'bucket_seconds': 5,
        'points': [point(70, 90)],
      }),
    );
    TelemetryFrame received(int nanos, double hr) =>
        TelemetryFrame(patientId: 'p1')
          ..sentAt = Timestamp.fromDateTime(
            DateTime.fromMillisecondsSinceEpoch(from + 71000, isUtc: true),
          )
          ..ingestedAt = Timestamp(seconds: Int64(toS), nanos: nanos)
          ..heartRateBpm = hr;
    s.addFrame(
      received(299999, 200),
    ); // 299 µs: before the end, so in the reply
    s.addFrame(received(100000, 200));
    expect(avgs(s, VitalKey.heartRate), [90]);
    s.addFrame(
      received(300999, 100),
    ); // 300 µs: the end itself, so not in the reply
    expect(avgs(s, VitalKey.heartRate), [95]);
  });

  test("reads the history's end with or without a fraction or an offset", () {
    final end = (from + 60000) * 1000;
    expect(isoMicros('2026-11-13T12:01:00Z'), end);
    expect(isoMicros('2026-11-13T12:01:00.5Z'), end + 500000);
    expect(isoMicros('2026-11-13T12:01:00.123456789Z'), end + 123456);
    expect(isoMicros('2026-11-13T13:01:00.000001+01:00'), end + 1);
    // The dashboard reads only milliseconds here (a JavaScript limit); Dart
    // reads the microseconds too.
    expect(isoMicros('2026-11-13T12:01:00.123456+0000'), end + 123456);
  });

  test('adds frames from a lagging device clock that reached the server after the history', () {
    final s = series([point(30, 70)], toS: 60);
    s.addFrame(frame(30000, hr: 90, ingestedOffsetMs: 120000));
    expect(avgs(s, VitalKey.heartRate), [80]);
  });

  test("keeps frames sent ahead of the window's end off the chart until their time", () {
    final s = series([], toS: 60);
    s.addFrame(frame(300000, hr: 80)); // a device clock 4 minutes fast
    expect(
      avgs(s, VitalKey.heartRate, (start: from, end: from + 60000)),
      isEmpty,
    );
    expect(
      avgs(s, VitalKey.heartRate, (start: from + 240000, end: from + 300000)),
      [80],
    );
  });

  test("rejects a reply it can't place buckets in, naming the fields, not their values", () {
    final reply = {
      'from': iso(from),
      'to': iso(from + 60000),
      'bucket_seconds': 5,
      'points': [],
    };
    Matcher names(String field) => throwsA(
      isA<FormatException>().having((e) => e.message, 'message', field),
    );
    expect(
      () => HistoryReply.fromJson({...reply, 'bucket_seconds': 0}),
      names('bucket_seconds'),
    );
    expect(
      () => HistoryReply.fromJson({...reply, 'bucket_seconds': 0.5}),
      names('bucket_seconds'),
    );
    expect(
      () => HistoryReply.fromJson({...reply, 'from': 'yesterday'}),
      names('from'),
    );
    expect(() => HistoryReply.fromJson({...reply, 'to': 7}), names('to'));
    expect(
      () => HistoryReply.fromJson({...reply, 'points': null}),
      names('points'),
    );
  });

  test('leaves out points with an unreadable time', () {
    final s = series([
      point(0, 70),
      {...point(5, 71), 't': 'soon'},
    ]);
    expect(avgs(s, VitalKey.heartRate), [70]);
  });

  test('ignores frames without a send time or readings', () {
    final s = series([], toS: 0);
    s.addFrame(TelemetryFrame(heartRateBpm: 80));
    s.addFrame(frame(1000));
    expect(s.points(VitalKey.heartRate, all.start, all.end), isEmpty);
  });

  test('drops buckets that ended before the window', () {
    final s = series([point(0, 70), point(5, 71), point(10, 72)]);
    s.dropBefore(from + 10000);
    expect(avgs(s, VitalKey.heartRate), [72]);
  });

  test('gives only the buckets that overlap the window', () {
    final s = series([
      point(0, 70),
      point(5, 71),
      point(10, 72),
      point(15, 73),
    ]);
    expect(
      avgs(s, VitalKey.heartRate, (start: from + 7000, end: from + 10000)),
      [71, 72],
    );
  });

  group('summary', () {
    test('averages over readings, so a part-filled bucket counts for less, with the overall range', () {
      final s = series([
        point(0, null, count: 3, heartRate: agg(70, 60, 75)),
        point(5, null, heartRate: agg(90, 85, 110)),
      ]);
      expect(s.summary(VitalKey.heartRate, all.start, all.end), (
        avg: 75.0,
        min: 60.0,
        max: 110.0,
      ));
    });

    test('covers only the window, as the chart does', () {
      final s = series([point(0, 70), point(5, 90)]);
      expect(s.summary(VitalKey.heartRate, from + 5000, from + 9000), (
        avg: 90.0,
        min: 90.0,
        max: 90.0,
      ));
    });

    test('is null with no readings', () {
      expect(
        series([]).summary(VitalKey.heartRate, all.start, all.end),
        isNull,
      );
    });
  });
}
