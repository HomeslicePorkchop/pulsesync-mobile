import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/alerts/alert_push.dart';
import 'package:pulsesync_mobile/alerts/alert_text.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import 'fixtures.dart';

/// A disconnect alert as the heartbeat detector raises it
/// (pulsesync-backend#13): seconds silent, past a 5 s timeout.
Alert disconnectAlert() => Alert(
  alertId: 'disc-1',
  patientId: 'sim-pat-00001',
  metric: Metric.METRIC_DEVICE_CONNECTION,
  value: 6.4,
  threshold: 5,
  severity: Severity.SEVERITY_WARNING,
);

void main() {
  group('a device disconnect alert', () {
    test('with its reading names the device and how long it was silent', () {
      final a = disconnectAlert();
      expect(alertTitle(a), 'Warning: Device disconnected');
      expect(
        alertBody(a),
        "Patient sim-pat-00001's device has been silent for 6 s",
      );
    });

    test('pushed without its reading still says a device stopped sending', () {
      final pushed = Alert(
        alertId: 'disc-1',
        severity: Severity.SEVERITY_WARNING,
        metric: Metric.METRIC_DEVICE_CONNECTION,
      );
      final a = decodeAlertPush(pushFor(pushed))!;
      expect(hasReading(a), isFalse);
      expect(alertTitle(a), 'Warning: Device disconnected');
      expect(
        alertBody(a),
        "A patient's device stopped sending; check the dashboard",
      );
      for (final text in [alertTitle(a), alertBody(a)]) {
        expect(text, isNot(contains('Vital sign')));
        expect(text, isNot(contains('reading')));
      }
    });
  });

  test('a vital-sign alert still reads as one', () {
    expect(alertTitle(sampleAlert()), 'Critical: SpO₂ 88%');
    expect(alertBody(sampleAlert()), 'Patient sim-pat-00001, below 90%');
  });
}
