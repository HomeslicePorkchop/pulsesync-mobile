import 'dart:convert';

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

/// Decodes an alert push, or returns null for any other message or one that
/// doesn't decode, such as from a newer schema without an alert ID.
Alert? decodeAlertPush(Map<String, dynamic> data) {
  if (data['type'] != alertPushType) return null;
  final encoded = data['alert'];
  if (encoded is! String) return null;
  try {
    final alert = Alert.fromBuffer(base64.decode(encoded));
    return alert.alertId.isEmpty ? null : alert;
  } catch (_) {
    // Bad base64, bytes that aren't an Alert, or anything else a malformed
    // push throws: a push must never take the handler down.
    return null;
  }
}
