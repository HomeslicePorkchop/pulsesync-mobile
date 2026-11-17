/// The API's JSON shapes (api/openapi.yaml in pulsesync-backend) that the app
/// reads. Parsing throws [FormatException] on a shape it can't use; the
/// message names the field, never its value, which could be patient data.
library;

/// A vital, as the API and the live feed name it.
enum VitalKey {
  heartRate('heart_rate'),
  spo2('spo2'),
  temperature('temperature');

  const VitalKey(this.apiName);

  final String apiName;

  static VitalKey? fromApi(Object? name) {
    for (final k in values) {
      if (k.apiName == name) return k;
    }
    return null;
  }
}

/// The patients and wards a user follows.
class Follows {
  const Follows({required this.patientIds, required this.wards});

  final List<String> patientIds;
  final List<String> wards;

  factory Follows.fromJson(Object? json) {
    final m = _map(json, 'follows');
    return Follows(
      patientIds: _strings(m['patient_ids'], 'patient_ids'),
      wards: _strings(m['wards'], 'wards'),
    );
  }

  Map<String, Object> toJson() => {'patient_ids': patientIds, 'wards': wards};

  bool get isEmpty => patientIds.isEmpty && wards.isEmpty;
}

class Ward {
  const Ward({required this.name, required this.patients});

  final String name;
  final int patients;

  factory Ward.fromJson(Map<String, dynamic> m) => Ward(
    name: _string(m['name'], 'name'),
    patients: _int(m['patients'], 'patients'),
  );
}

class Patient {
  const Patient({
    required this.id,
    required this.displayName,
    required this.ward,
    required this.deviceIds,
  });

  final String id;
  final String displayName;
  final String? ward;
  final List<String> deviceIds;

  /// What to call the patient: their display name, or their ID without one.
  String get name => displayName.isEmpty ? id : displayName;

  factory Patient.fromJson(Map<String, dynamic> m) => Patient(
    id: _string(m['id'], 'id'),
    displayName: _string(m['display_name'], 'display_name'),
    ward: m['ward'] == null ? null : _string(m['ward'], 'ward'),
    deviceIds: _strings(m['device_ids'], 'device_ids'),
  );
}

/// An alert rule in force for a patient.
class Threshold {
  const Threshold({
    required this.metric,
    required this.severity,
    required this.minValue,
    required this.maxValue,
    required this.windowSeconds,
  });

  final VitalKey metric;
  final String severity;

  /// Alert below this (exclusive), if set.
  final double? minValue;

  /// Alert above this (exclusive), if set.
  final double? maxValue;
  final int windowSeconds;

  factory Threshold.fromJson(Map<String, dynamic> m) => Threshold(
    metric:
        VitalKey.fromApi(m['metric']) ??
        (throw const FormatException('metric')),
    severity: _string(m['severity'], 'severity'),
    minValue: _optionalDouble(m['min_value'], 'min_value'),
    maxValue: _optionalDouble(m['max_value'], 'max_value'),
    windowSeconds: _int(m['window_seconds'], 'window_seconds'),
  );
}

/// Average, minimum and maximum of a vital over a bucket.
class Aggregate {
  const Aggregate(this.avg, this.min, this.max);

  final double avg;
  final double min;
  final double max;

  static Aggregate? fromJson(Object? json, String field) {
    if (json == null) return null;
    final m = _map(json, field);
    return Aggregate(
      _double(m['avg'], field),
      _double(m['min'], field),
      _double(m['max'], field),
    );
  }
}

class HistoryPoint {
  const HistoryPoint({
    required this.t,
    required this.count,
    required this.vitals,
  });

  /// The bucket's start.
  final DateTime t;

  /// Frames in the bucket.
  final int count;
  final Map<VitalKey, Aggregate> vitals;

  factory HistoryPoint.fromJson(Map<String, dynamic> m) => HistoryPoint(
    t: _time(m['t'], 't'),
    count: _int(m['count'], 'count'),
    vitals: {
      for (final k in VitalKey.values)
        k: ?Aggregate.fromJson(m[k.apiName], k.apiName),
    },
  );
}

/// GET /v1/patients/{id}/telemetry's reply.
class HistoryReply {
  const HistoryReply({
    required this.from,
    required this.to,
    required this.bucketSeconds,
    required this.points,
  });

  final DateTime from;

  /// The end of what the API returned, by the server's clock, as sent: its
  /// microseconds matter (see HistorySeries.addFrame).
  final String to;
  final int bucketSeconds;
  final List<HistoryPoint> points;

  factory HistoryReply.fromJson(Object? json) {
    final m = _map(json, 'history');
    final bucket = _int(m['bucket_seconds'], 'bucket_seconds');
    if (bucket < 1) throw const FormatException('bucket_seconds');
    final points = m['points'];
    if (points is! List) throw const FormatException('points');
    return HistoryReply(
      from: _time(m['from'], 'from'),
      to: _string(m['to'], 'to'),
      bucketSeconds: bucket,
      // A point that doesn't parse (say, an unreadable time) is left out,
      // as the dashboard does, rather than losing the whole chart.
      points: [
        for (final p in points.whereType<Map<String, dynamic>>()) ?_tryPoint(p),
      ],
    );
  }
}

Map<String, dynamic> _map(Object? v, String field) =>
    v is Map<String, dynamic> ? v : throw FormatException(field);

String _string(Object? v, String field) =>
    v is String ? v : throw FormatException(field);

int _int(Object? v, String field) =>
    v is int ? v : throw FormatException(field);

/// A finite number: JSON like 1e400 decodes to infinity, which no chart or
/// card can use.
double _double(Object? v, String field) =>
    v is num && v.isFinite ? v.toDouble() : throw FormatException(field);

double? _optionalDouble(Object? v, String field) =>
    v == null ? null : _double(v, field);

List<String> _strings(Object? v, String field) => v is List
    ? [for (final s in v) _string(s, field)]
    : throw FormatException(field);

DateTime _time(Object? v, String field) {
  final t = DateTime.tryParse(_string(v, field));
  return t ?? (throw FormatException(field));
}

HistoryPoint? _tryPoint(Map<String, dynamic> m) {
  try {
    return HistoryPoint.fromJson(m);
  } on FormatException {
    return null;
  }
}
