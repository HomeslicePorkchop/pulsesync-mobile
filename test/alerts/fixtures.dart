import 'dart:convert';

import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

final t0 = DateTime.utc(2026, 11, 16, 9, 30);

/// An alert as the alert service sends it: hops up to dispatched_at.
Alert sampleAlert({String id = 'alert-1', String patient = 'sim-pat-00001'}) =>
    Alert(
      alertId: id,
      patientId: patient,
      metric: Metric.METRIC_SPO2,
      value: 88,
      threshold: 90,
      severity: Severity.SEVERITY_CRITICAL,
      hops: HopTimestamps(
        sentAt: Timestamp.fromDateTime(t0),
        detectedAt: Timestamp.fromDateTime(
          t0.add(const Duration(milliseconds: 40)),
        ),
        dispatchedAt: Timestamp.fromDateTime(
          t0.add(const Duration(milliseconds: 60)),
        ),
      ),
    );

Map<String, dynamic> pushFor(Alert alert, {String to = 'nurse-a'}) => {
  'type': 'alert',
  'user_id': to,
  'alert': base64.encode(alert.writeToBuffer()),
};
