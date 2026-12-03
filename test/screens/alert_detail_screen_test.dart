import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_mobile/alerts/alert_text.dart';
import 'package:pulsesync_mobile/screens/alert_detail_screen.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import '../alerts/fixtures.dart';

void main() {
  testWidgets('shows the patient, reading, threshold and times', (
    tester,
  ) async {
    final alert = sampleAlert()
      ..hops.receivedAt = Timestamp.fromDateTime(
        t0.add(const Duration(milliseconds: 250)),
      );
    await tester.pumpWidget(MaterialApp(home: AlertDetailScreen(alert: alert)));

    expect(find.text('Critical'), findsWidgets);
    expect(find.text('SpO₂ 88%'), findsOneWidget);
    expect(find.text('below the threshold of 90%'), findsOneWidget);
    expect(find.text('sim-pat-00001'), findsOneWidget);
    expect(find.text(formatTime(t0)), findsOneWidget);
    expect(
      find.text(formatTime(t0.add(const Duration(milliseconds: 250)))),
      findsOneWidget,
    ); // Hops the alert has; the fixture skips ingested and consumed.
    expect(find.text('Dispatched'), findsOneWidget);
    expect(find.text('Ingested'), findsNothing);
    expect(find.text('Consumed'), findsNothing);
  });

  testWidgets('names a disconnect alert and its last frame\'s times', (
    tester,
  ) async {
    final alert = Alert(
      alertId: 'disc-1',
      patientId: 'sim-pat-00001',
      metric: Metric.METRIC_DEVICE_CONNECTION,
      value: 6,
      threshold: 5,
      severity: Severity.SEVERITY_WARNING,
      hops: HopTimestamps(
        sentAt: Timestamp.fromDateTime(t0),
        ingestedAt: Timestamp.fromDateTime(t0),
      ),
    );
    await tester.pumpWidget(MaterialApp(home: AlertDetailScreen(alert: alert)));

    expect(find.text('Device disconnected'), findsOneWidget);
    expect(
      find.text('Silent for 6 s, past the timeout of 5 s'),
      findsOneWidget,
    );
    expect(find.text('Last sent'), findsOneWidget);
    expect(find.text('Last received'), findsOneWidget);
    expect(find.text('Measured'), findsNothing);
    expect(find.textContaining('Vital sign'), findsNothing);
  });

  testWidgets('a pushed disconnect alert says a device stopped sending', (
    tester,
  ) async {
    final alert = Alert(
      alertId: 'disc-1',
      metric: Metric.METRIC_DEVICE_CONNECTION,
      severity: Severity.SEVERITY_WARNING,
      hops: HopTimestamps(ingestedAt: Timestamp.fromDateTime(t0)),
    );
    await tester.pumpWidget(MaterialApp(home: AlertDetailScreen(alert: alert)));

    expect(find.text('Device disconnected'), findsOneWidget);
    expect(
      find.text(
        "A patient's device stopped sending. The patient's ID isn't sent "
        'to phones; check the dashboard for them.',
      ),
      findsOneWidget,
    );
    expect(find.text('Patient'), findsNothing);
    expect(find.text('Last received'), findsOneWidget);
  });

  test('alert text reads naturally for each metric', () {
    expect(alertTitle(sampleAlert()), 'Critical: SpO₂ 88%');
    expect(alertBody(sampleAlert()), 'Patient sim-pat-00001, below 90%');
  });

  // What the alert service sends (pulsesync-backend#10): no patient or
  // reading, so no "0%" or empty patient anywhere.
  test('an alert without its reading reads as a generic alert', () {
    expect(alertTitle(pushedAlert()), 'Critical: SpO₂ alert');
    expect(
      alertBody(pushedAlert()),
      'Check the dashboard for the patient and reading',
    );
  });

  testWidgets('the detail screen shows no made-up reading', (tester) async {
    await tester.pumpWidget(
      MaterialApp(home: AlertDetailScreen(alert: pushedAlert())),
    );
    expect(find.text('SpO₂ alert'), findsOneWidget);
    expect(find.textContaining('0%'), findsNothing);
    expect(find.text('Patient'), findsNothing);
    expect(find.text('Dispatched'), findsOneWidget);
  });
}
