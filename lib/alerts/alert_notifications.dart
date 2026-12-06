import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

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
        final id = _alertIdOf(response);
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
    return _alertIdOf(details?.notificationResponse);
  }

  /// The tapped alert's ID; null for the group summary, which has none.
  static String? _alertIdOf(NotificationResponse? response) {
    final id = response?.payload;
    return id == null || id.isEmpty ? null : id;
  }

  @override
  Future<void> cancelAll() => _plugin.cancelAll();

  @override
  Future<void> show(Alert alert) async {
    await _plugin.show(
      id: notificationId(alert.alertId),
      title: alertTitle(alert),
      body: alertBody(alert),
      payload: alert.alertId,
      notificationDetails: NotificationDetails(
        android: _androidDetails(
          category: AndroidNotificationCategory.alarm,
          when: alert.hops.receivedAt.toDateTime().millisecondsSinceEpoch,
        ),
      ),
    );
    // Reposting the summary each time is harmless: it's silent. It only
    // groups the alerts, so a failure to post it mustn't fail an alert
    // that's already showing.
    try {
      await _plugin.show(
        id: groupSummaryId,
        title: criticalAlertsChannel.name,
        notificationDetails: NotificationDetails(
          android: _androidDetails(setAsGroupSummary: true),
        ),
      );
    } catch (e) {
      debugPrint('alert group summary failed: ${e.runtimeType}');
    }
  }

  /// Every alert goes in one explicit group, with a summary, set to alert on
  /// its children. Left ungrouped, Android 16 groups them itself under a
  /// summary of its own and mutes each one after the first (#32).
  static AndroidNotificationDetails _androidDetails({
    bool setAsGroupSummary = false,
    AndroidNotificationCategory? category,
    int? when,
  }) => AndroidNotificationDetails(
    criticalAlertsChannel.id,
    criticalAlertsChannel.name,
    channelDescription: criticalAlertsChannel.description,
    importance: Importance.max,
    priority: Priority.max,
    category: category,
    // A summary that cancelled itself on a tap would take every alert in
    // the group with it.
    autoCancel: !setAsGroupSummary,
    // Silent as well, so the summary never sounds even where the group
    // alert behaviour isn't honoured.
    silent: setAsGroupSummary,
    groupKey: alertsGroupKey,
    setAsGroupSummary: setAsGroupSummary,
    groupAlertBehavior: GroupAlertBehavior.children,
    // Private: a secure lock screen shows only that there's an alert.
    // Pushes carry no patient or reading today (pulsesync-backend#42),
    // but the text will once the app fetches the details (#39). The plugin
    // can't set a generic public version, so this relies on Android's own
    // redaction: revisit it in #39 before patient details go in the text.
    visibility: NotificationVisibility.private,
    when: when,
  );
}

/// The group every alert notification belongs to.
const alertsGroupKey = 'com.pulsesync.pulsesync_mobile.ALERTS';

/// The group summary's notification ID. [notificationId] is never negative,
/// so no alert can take it.
const groupSummaryId = -1;

/// A stable notification ID for an alert ID (FNV-1a, 31 bits), so a repeat
/// delivery replaces the notification rather than adding one.
int notificationId(String alertId) {
  var h = 0x811c9dc5;
  for (final unit in alertId.codeUnits) {
    h = ((h ^ unit) * 0x01000193) & 0xffffffff;
  }
  return h & 0x7fffffff;
}
