import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

void main() {
  test('the generated Protobuf package round-trips an alert', () {
    final alert = Alert(
      alertId: 'a-1',
      patientId: 'p-1',
      metric: Metric.METRIC_SPO2,
      value: 88,
      threshold: 90,
      severity: Severity.SEVERITY_CRITICAL,
    );

    final decoded = Alert.fromBuffer(alert.writeToBuffer());

    expect(decoded, alert);
    expect(decoded.metric, Metric.METRIC_SPO2);
  });
}
