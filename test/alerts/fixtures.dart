import 'dart:convert';

import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

final t0 = DateTime.utc(2026, 11, 16, 9, 30);

/// An alert with its patient and reading, as the app will have it once it
/// can fetch an alert's details (pulsesync-backend#39); hops up to
/// dispatched_at.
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

/// An alert as the alert service sends it: built only from the fields it
/// pushes (pulsesync-backend `internal/alerts/fcm.go`, `newMessage`), so a
/// field added to [sampleAlert] can't creep in. No patient, value or
/// threshold: those don't go through Google.
Alert pushedAlert({String id = 'alert-1'}) => Alert(
  alertId: id,
  severity: Severity.SEVERITY_CRITICAL,
  metric: Metric.METRIC_SPO2,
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

/// A device-disconnect alert as the alert service pushes it: the backend
/// raises them as warnings (pulsesync-backend `internal/workers/heartbeat.go`).
Alert disconnectAlert({String id = 'disconnect-1'}) => pushedAlert(id: id)
  ..metric = Metric.METRIC_DEVICE_CONNECTION
  ..severity = Severity.SEVERITY_WARNING;
