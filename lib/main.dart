import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:material_ui/material_ui.dart';

import 'alerts/alert_notifications.dart';
import 'alerts/alert_store.dart';
import 'alerts/alerts.dart';
import 'alerts/background.dart';
import 'app.dart';
import 'config.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Reads android/app/google-services.json, applied by the Google services
  // Gradle plugin.
  await Firebase.initializeApp();
  FirebaseMessaging.onBackgroundMessage(onBackgroundAlert);
  // onMessage drops what arrives with no listener, so listen before the
  // rest of startup and buffer until the app is ready.
  final pushes = StreamController<ForegroundPush>();
  FirebaseMessaging.onMessage.listen(
    (m) => pushes.add((data: m.data, receivedAt: DateTime.now())),
  );

  final config = AppConfig.fromEnvironment();
  // A misconfigured build never reads them; don't let them pile up.
  if (config is! AppConfigOk) pushes.stream.listen((_) {});

  final taps = StreamController<String>.broadcast();
  final display = await LocalNotificationsDisplay.init(onTap: taps.add);
  final store = await AlertStore.open();
  try {
    await store.prune();
  } catch (e) {
    // Housekeeping; the app works without it.
    debugPrint('pruning alerts failed: ${e.runtimeType}');
  }
  runApp(
    PulseSyncApp(
      config: config,
      alerts: Alerts(
        store: store,
        display: display,
        pushes: pushes.stream,
        taps: taps.stream,
        launchAlertId: await display.launchingAlertId(),
      ),
    ),
  );
}
