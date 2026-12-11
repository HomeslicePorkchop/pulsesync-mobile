import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/alerts/alert_notifications.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import 'fixtures.dart';

typedef Shown = ({
  int id,
  String? title,
  String? body,
  String? payload,
  AndroidNotificationDetails android,
});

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
      title: title,
      body: body,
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

  group('disconnects share one notification (#38)', () {
    Alert disconnect(String id) => disconnectAlert(id: id);

    List<Shown> alerts() =>
        plugin.shown.where((s) => s.id != groupSummaryId).toList();

    test('each disconnect replaces the last, opening the latest', () async {
      for (final id in ['d1', 'd2', 'd3']) {
        await display.show(disconnect(id));
      }

      expect(alerts().map((s) => s.id).toSet(), {disconnectNotificationId});
      expect(alerts().last.payload, 'd3');
      expect(alerts().last.title, 'Warning: Device disconnected');
      expect(alerts().last.body, disconnectNotificationBody);
    });

    test('is quiet when updated within a burst, and only then', () async {
      await display.show(disconnect('d1'));
      await display.show(disconnect('d2'), inBurst: true);
      await display.show(disconnect('d3'));

      // A disconnect after a quiet spell sounds even if the notification was
      // never dismissed.
      expect(alerts().map((s) => s.android.onlyAlertOnce), [
        false,
        true,
        false,
      ]);
    });

    test('vitals alerts keep a notification each, and always sound', () async {
      await display.show(disconnect('d1'));
      await display.show(pushedAlert(id: 'a1'), inBurst: true);
      await display.show(disconnect('d2'));
      await display.show(pushedAlert(id: 'a2'));

      expect(alerts().map((s) => s.id).toSet(), {
        disconnectNotificationId,
        notificationId('a1'),
        notificationId('a2'),
      });
      final vitals = alerts().where((s) => s.id != disconnectNotificationId);
      expect(vitals.map((s) => s.android.onlyAlertOnce), everyElement(false));
      expect(
        vitals.map((s) => s.body),
        everyElement(isNot(disconnectNotificationBody)),
      );
    });

    test('a disconnect still posts the group summary after it', () async {
      await display.show(disconnect('d1'));

      expect(plugin.shown.map((s) => s.id), [
        disconnectNotificationId,
        groupSummaryId,
      ]);
    });

    // Once the app can fetch an alert's details (#39), a disconnect may carry
    // its patient; the shared notification must still name none.
    test('names no patient, even for a disconnect that carries one', () async {
      await display.show(
        sampleAlert(id: 'd1')
          ..metric = Metric.METRIC_DEVICE_CONNECTION
          ..severity = Severity.SEVERITY_WARNING,
      );

      expect(alerts().single.body, disconnectNotificationBody);
      expect(alerts().single.body, isNot(contains('sim-pat-00001')));
    });

    test('no vitals alert can take the shared ID', () {
      // notificationId clears the top bit, so even IDs whose hash sets it
      // come out non-negative, and can't reach -1 or -2.
      for (final id in [for (var i = 0; i < 2000; i++) 'alert-$i']) {
        expect(notificationId(id), isNonNegative);
      }
      expect(disconnectNotificationId, isNegative);
      expect(disconnectNotificationId, isNot(groupSummaryId));
    });
  });
}
