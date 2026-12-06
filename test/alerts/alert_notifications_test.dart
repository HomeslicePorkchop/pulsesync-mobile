import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/alerts/alert_notifications.dart';

import 'fixtures.dart';

typedef Shown = ({int id, String? payload, AndroidNotificationDetails android});

/// Records what's posted instead of reaching the platform.
class FakePlugin implements FlutterLocalNotificationsPlugin {
  final shown = <Shown>[];
  bool failSummary = false;
  NotificationAppLaunchDetails? launchDetails;

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    if (failSummary && id == groupSummaryId) throw Exception('summary');
    shown.add((
      id: id,
      payload: payload,
      android: notificationDetails!.android!,
    ));
  }

  @override
  Future<NotificationAppLaunchDetails?>
  getNotificationAppLaunchDetails() async => launchDetails;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Launched from a tap on a notification with this payload.
NotificationAppLaunchDetails launchedFrom(String payload) =>
    NotificationAppLaunchDetails(
      true,
      notificationResponse: NotificationResponse(
        notificationResponseType: NotificationResponseType.selectedNotification,
        payload: payload,
      ),
    );

void main() {
  late FakePlugin plugin;
  late LocalNotificationsDisplay display;

  setUp(() {
    plugin = FakePlugin();
    display = LocalNotificationsDisplay(plugin);
  });

  test('posts each alert, then the group summary', () async {
    await display.show(sampleAlert(id: 'alert-1'));
    await display.show(sampleAlert(id: 'alert-2'));

    expect(plugin.shown.map((s) => s.id), [
      notificationId('alert-1'),
      groupSummaryId,
      notificationId('alert-2'),
      groupSummaryId,
    ]);
  });

  // Android 16 groups an app's ungrouped notifications itself and mutes all
  // but the first; an explicit group that alerts on its children doesn't
  // (#32).
  test('each alert is a child of the alerts group that alerts', () async {
    await display.show(sampleAlert(id: 'alert-1'));
    await display.show(sampleAlert(id: 'alert-2'));

    final children = plugin.shown.where((s) => s.id != groupSummaryId);
    expect(children.map((s) => s.payload), ['alert-1', 'alert-2']);
    for (final s in children) {
      expect(s.android.channelId, criticalAlertsChannel.id);
      expect(s.android.groupKey, alertsGroupKey);
      expect(s.android.setAsGroupSummary, isFalse);
      expect(s.android.groupAlertBehavior, GroupAlertBehavior.children);
      expect(s.android.silent, isFalse);
      expect(s.android.importance, Importance.max);
      expect(s.android.category, AndroidNotificationCategory.alarm);
      expect(s.android.visibility, NotificationVisibility.private);
      expect(s.android.autoCancel, isTrue);
    }
  });

  test('posts a silent, private summary for the group', () async {
    await display.show(sampleAlert());

    final summary = plugin.shown.singleWhere((s) => s.id == groupSummaryId);
    expect(summary.payload, isNull);
    expect(summary.android.channelId, criticalAlertsChannel.id);
    expect(summary.android.groupKey, alertsGroupKey);
    expect(summary.android.setAsGroupSummary, isTrue);
    // Children alert, so the summary itself never does; silent as well, in
    // case the group alert behaviour isn't honoured.
    expect(summary.android.groupAlertBehavior, GroupAlertBehavior.children);
    expect(summary.android.silent, isTrue);
    expect(summary.android.visibility, NotificationVisibility.private);
    // Tapping it mustn't clear every alert in the group.
    expect(summary.android.autoCancel, isFalse);
  });

  test('an alert that posted still counts as shown if its summary '
      'fails', () async {
    plugin.failSummary = true;

    await display.show(sampleAlert(id: 'alert-1'));

    expect(plugin.shown.map((s) => s.payload), ['alert-1']);
  });

  group('launchingAlertId', () {
    test('is the tapped alert\'s ID', () async {
      plugin.launchDetails = launchedFrom('alert-1');
      expect(await display.launchingAlertId(), 'alert-1');
    });

    // The plugin sends the summary's missing payload as ''.
    test('is null for a tap on the group summary', () async {
      plugin.launchDetails = launchedFrom('');
      expect(await display.launchingAlertId(), isNull);
    });

    test('is null when no notification launched the app', () async {
      plugin.launchDetails = const NotificationAppLaunchDetails(false);
      expect(await display.launchingAlertId(), isNull);
    });
  });

  // The IDs must stay the same across app versions, or a repeat delivery
  // after an upgrade adds a notification instead of replacing it. Never
  // negative, so no alert can take the summary's ID.
  test('alert notification IDs are stable and never the summary\'s', () {
    expect(notificationId(''), 18652613);
    expect(notificationId('alert-1'), 1914449143);
    expect(notificationId('alert-2'), 1931226762);
    expect(groupSummaryId, isNegative);
  });
}
