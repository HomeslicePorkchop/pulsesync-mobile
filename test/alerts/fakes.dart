import 'package:pulsesync_mobile/alerts/alert_notifications.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

class FakeDisplay implements AlertDisplay {
  final shown = <Alert>[];
  bool fail = false;
  int cancels = 0;

  @override
  Future<void> show(Alert alert) async {
    if (fail) throw StateError('notifications unavailable');
    shown.add(alert);
  }

  @override
  Future<void> cancelAll() async => cancels++;
}
