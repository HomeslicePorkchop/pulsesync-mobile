import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:protobuf/well_known_types/google/protobuf/timestamp.pb.dart';
import 'package:pulsesync_mobile/alerts/alert_text.dart';
import 'package:pulsesync_mobile/screens/alert_detail_screen.dart';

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
