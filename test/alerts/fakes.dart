import 'package:pulsesync_mobile/alerts/alert_notifications.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

class FakeDisplay implements AlertDisplay {
  final shown = <Alert>[];

  /// Each shown alert's inBurst, in the same order as [shown].
  final inBurst = <bool>[];
  bool fail = false;
  int cancels = 0;

  @override
  Future<void> show(Alert alert, {bool inBurst = false}) async {
    if (fail) throw StateError('notifications unavailable');
    shown.add(alert);
    this.inBurst.add(inBurst);
  }

  @override
  Future<void> cancelAll() async => cancels++;
}
