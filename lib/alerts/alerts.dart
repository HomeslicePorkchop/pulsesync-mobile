import 'alert_notifications.dart';
import 'alert_store.dart';

/// A push that arrived while the app was running, and when.
typedef ForegroundPush = ({Map<String, dynamic> data, DateTime receivedAt});

/// What the app needs to receive and show alerts, set up in main.
class Alerts {
  const Alerts({
    required this.store,
    required this.display,
    required this.pushes,
    required this.taps,
    this.launchAlertId,
  });

  final AlertStore store;
  final AlertDisplay display;

  /// Pushes that arrived while the app was running, buffered from the start
  /// so none is lost before the app is ready for them. Listen once.
  final Stream<ForegroundPush> pushes;

  /// The IDs of alerts whose notifications are tapped while the app runs.
  final Stream<String> taps;

  /// The ID of the alert whose notification launched the app, if any.
  final String? launchAlertId;
}
