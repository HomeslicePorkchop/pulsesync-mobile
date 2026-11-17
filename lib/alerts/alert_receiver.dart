import 'package:flutter/foundation.dart';
import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import 'alert_notifications.dart';
import 'alert_push.dart';
import 'alert_store.dart';

/// Handles an incoming push, in whatever isolate it arrives: records when it
/// arrived, saves it for the signed-in user and shows it.
class AlertReceiver {
  AlertReceiver({
    required this._store,
    required this._display,
    required this._userId,
  });

  final AlertStore _store;
  final AlertDisplay _display;

  /// The signed-in user's ID. A push addressed to anyone else (say, the
  /// previous user, whose token this phone still has after an offline
  /// sign-out, #4) is dropped unseen, as is any push while signed out.
  final String? Function() _userId;

  /// Handles the push data that arrived at receivedAt, which the caller
  /// takes as soon as its code runs. Returns the alert if it was new and
  /// shown, else null.
  Future<Alert?> handle(
    Map<String, dynamic> data, {
    required DateTime receivedAt,
    required Delivery delivery,
  }) async {
    final userId = _userId();
    final alert = decodeAlertPush(data);
    if (alert == null || userId == null) return null;
    if (alertRecipient(data) != userId) {
      // No IDs: the push may be someone else's. Most likely the backend
      // isn't sending user_id yet (see the README).
      debugPrint('alert push dropped: no or other recipient');
      return null;
    }
    // ensureHops: a push without hops would otherwise throw on this write.
    alert.ensureHops().receivedAt = Timestamp.fromDateTime(receivedAt.toUtc());
    if (!await _store.add(userId, alert, delivery)) return null;
    // The user may have signed out while it was saved; it stays theirs, but
    // mustn't appear after sign-out cleared the notifications. Best-effort
    // in the background isolate, which hears of a sign-out late.
    if (_userId() != userId) return null;
    try {
      await _display.show(alert);
    } catch (_) {
      // Unsaved, FCM's redelivery is new again and gets another chance to
      // show.
      await _store.remove(userId, alert.alertId);
      rethrow;
    }
    return alert;
  }
}
