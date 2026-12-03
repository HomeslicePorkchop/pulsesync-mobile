import 'dart:convert';

import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

/// The data an alert push carries. The alert service (pulsesync-backend#10)
/// sends a data-only, high-priority FCM message with:
///
/// - `type`: `alert`
/// - `user_id`: the Firebase UID of the staff member it's for
/// - `alert`: the [Alert] in Protobuf binary, base64-encoded, with
///   `hops` filled in up to `dispatched_at`.
///
/// The app fills in `hops.received_at` itself.
const alertPushType = 'alert';

/// Who an alert push is for, or null if it doesn't say.
String? alertRecipient(Map<String, dynamic> data) => switch (data['user_id']) {
  final String uid when uid.isNotEmpty => uid,
  _ => null,
};

/// The backend's alert IDs: 128 bits of an HMAC, in lower-case hex
/// (pulsesync-backend `internal/workers/rules.go`).
final _alertIdFormat = RegExp(r'^[0-9a-f]{32}$');

/// Decodes an alert push, or returns null for any other message or one that
/// doesn't decode, such as from a newer schema without an alert ID. So is
/// one whose ID isn't the backend's form: it's the one free-text field kept,
/// and saved and shown in the app, so it mustn't carry anything else (#10).
Alert? decodeAlertPush(Map<String, dynamic> data) {
  if (data['type'] != alertPushType) return null;
  final encoded = data['alert'];
  if (encoded is! String) return null;
  try {
    final alert = Alert.fromBuffer(base64.decode(encoded));
    return _alertIdFormat.hasMatch(alert.alertId) ? pushFields(alert) : null;
  } catch (_) {
    // Bad base64, bytes that aren't an Alert, or anything else a malformed
    // push throws: a push must never take the handler down.
    return null;
  }
}

/// Only the fields an alert push is meant to carry: its ID, severity, metric
/// and hops (pulsesync-backend#42). The patient, reading and anything else
/// are dropped, so a misconfigured or forged push can't put patient data in
/// a notification or on the phone (#10). The hops are rebuilt too, since a
/// decoded message keeps fields it doesn't know and would save them.
Alert pushFields(Alert a) => Alert(
  alertId: a.alertId,
  severity: a.severity,
  metric: a.metric,
  hops: a.hasHops() ? _hopFields(a.hops) : null,
);

HopTimestamps _hopFields(HopTimestamps h) {
  Timestamp? at(bool set, Timestamp t) =>
      set ? Timestamp(seconds: t.seconds, nanos: t.nanos) : null;
  return HopTimestamps(
    sentAt: at(h.hasSentAt(), h.sentAt),
    ingestedAt: at(h.hasIngestedAt(), h.ingestedAt),
    consumedAt: at(h.hasConsumedAt(), h.consumedAt),
    detectedAt: at(h.hasDetectedAt(), h.detectedAt),
    dispatchedAt: at(h.hasDispatchedAt(), h.dispatchedAt),
    receivedAt: at(h.hasReceivedAt(), h.receivedAt),
  );
}
