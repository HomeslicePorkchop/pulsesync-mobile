import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../api/api_client.dart';
import '../api/id_token.dart';
import '../config.dart';
import 'alert_notifications.dart';
import 'alert_receiver.dart';
import 'alert_store.dart';
import 'receipt_reporter.dart';

/// Handles a push while the app is in the background or not running. FCM
/// runs it in a fresh isolate, so it sets everything up itself.
@pragma('vm:entry-point')
Future<void> onBackgroundAlert(RemoteMessage message) async {
  // The first thing this code does. It still includes FCM starting the
  // isolate, and the process if it wasn't running: Delivery.background.
  final arrived = DateTime.now();
  try {
    await Firebase.initializeApp();
    await handleBackgroundAlert(
      message,
      arrived: arrived,
      auth: FirebaseAuth.instance,
      // Never closed: the app's isolate shares the native connection.
      store: await AlertStore.open(),
      display: await LocalNotificationsDisplay.init(),
      config: AppConfig.fromEnvironment(),
    );
  } catch (e) {
    // Caught here so FlutterFire doesn't print the error itself, which can
    // include alert details. Only the type is logged.
    debugPrint('background alert failed: ${e.runtimeType}');
  }
}

/// [onBackgroundAlert]'s work once Firebase is up, with its dependencies
/// passed in so it can be tested.
@visibleForTesting
Future<void> handleBackgroundAlert(
  RemoteMessage message, {
  required DateTime arrived,
  required FirebaseAuth auth,
  required AlertStore store,
  required AlertDisplay display,
  required AppConfigResult config,
  http.Client Function() newClient = http.Client.new,
}) async {
  // Read once: the receiver and the reporter act for the same user.
  final user = auth.currentUser;
  final alert = await AlertReceiver(
    store: store,
    display: display,
    // This isolate's currentUser hears of a sign-out in the app only later,
    // so the receiver's sign-out check is best-effort here.
    userId: () => auth.currentUser?.uid == user?.uid ? user?.uid : null,
  ).handle(message.data, receivedAt: arrived, delivery: Delivery.background);
  if (alert == null || user == null) return;

  // Report it now if the network allows; otherwise the app does next time.
  if (config case AppConfigOk(:final config)) {
    final client = newClient();
    try {
      await ReceiptReporter(
        queue: store,
        api: PulseSyncApi(
          client: client,
          baseUrl: config.apiBaseUrl,
          idToken: boundIdToken(auth, user),
        ),
        userId: user.uid,
      ).report();
    } finally {
      client.close();
    }
  }
}
