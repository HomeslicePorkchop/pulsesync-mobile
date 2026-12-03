import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import 'alert_push.dart';
import 'alert_text.dart';

/// Shows an alert as a notification. Tapping one opens the alert, whose ID
/// is the notification's payload.
abstract class AlertDisplay {
  Future<void> show(Alert alert);

  /// Removes every alert notification, as when the user signs out.
  Future<void> cancelAll();
}

/// The high-priority channel critical alerts arrive on. Its settings are
/// fixed once Android creates it; change the ID to change them.
const criticalAlertsChannel = AndroidNotificationChannel(
  'critical_alerts',
  'Critical alerts',
  description: 'Patient vitals that crossed a threshold',
  importance: Importance.max,
);

class LocalNotificationsDisplay implements AlertDisplay {
  LocalNotificationsDisplay(this._plugin);

  final FlutterLocalNotificationsPlugin _plugin;

  /// Sets up the plugin and channel. onTap gets the tapped alert's ID.
  static Future<LocalNotificationsDisplay> init({
    void Function(String alertId)? onTap,
  }) async {
    final plugin = FlutterLocalNotificationsPlugin();
    await plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
      onDidReceiveNotificationResponse: (response) {
        final id = response.payload;
        if (id != null && onTap != null) onTap(id);
      },
    );
    await plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(criticalAlertsChannel);
    return LocalNotificationsDisplay(plugin);
  }

  /// The alert ID that launched the app from a notification, if any.
  Future<String?> launchingAlertId() async {
    final details = await _plugin.getNotificationAppLaunchDetails();
    if (details?.didNotificationLaunchApp != true) return null;
    return details?.notificationResponse?.payload;
  }

  @override
  Future<void> cancelAll() => _plugin.cancelAll();

  @override
  Future<void> show(Alert alert) {
    final text = notificationText(alert);
    return _plugin.show(
      id: notificationId(alert.alertId),
      title: text.title,
      body: text.body,
      payload: alert.alertId,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          criticalAlertsChannel.id,
          criticalAlertsChannel.name,
          channelDescription: criticalAlertsChannel.description,
          importance: Importance.max,
          priority: Priority.max,
          category: AndroidNotificationCategory.alarm,
          // Private: a secure lock screen shows only that there's an alert.
          visibility: NotificationVisibility.private,
          when: alert.hops.receivedAt.toDateTime().millisecondsSinceEpoch,
        ),
      ),
    );
  }
}

/// An alert's notification text. Never the patient or reading, even once
/// the app can fetch them (pulsesync-backend#39): notifications reach
/// banners, notification listeners and history, beyond the lock screen.
/// Details show only in the app (#10).
({String title, String body}) notificationText(Alert alert) {
  final a = pushFields(alert);
  return (title: alertTitle(a), body: alertBody(a));
}

/// A stable notification ID for an alert ID (FNV-1a, 31 bits), so a repeat
/// delivery replaces the notification rather than adding one.
int notificationId(String alertId) {
  var h = 0x811c9dc5;
  for (final unit in alertId.codeUnits) {
    h = ((h ^ unit) * 0x01000193) & 0xffffffff;
  }
  return h & 0x7fffffff;
}
