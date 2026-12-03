import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/alerts/alert_notifications.dart';

import 'fixtures.dart';

void main() {
  test('a notification never shows the patient or reading', () {
    // Even for an alert that has them, as once the app fetches details
    // (pulsesync-backend#39).
    final (:title, :body) = notificationText(sampleAlert());

    for (final text in [title, body]) {
      expect(text, isNot(contains('sim-pat-00001')));
      expect(text, isNot(contains('88')));
    }
    expect(title, 'Critical: SpO₂ alert');
    expect(body, 'Check the dashboard for the patient and reading');
  });
}
