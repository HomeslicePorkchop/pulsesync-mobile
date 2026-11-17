import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/alerts/alert_push.dart';
import 'package:pulsesync_mobile/alerts/alert_text.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import 'fixtures.dart';

void main() {
  test('an alert pushed without its reading decodes as one', () {
    final alert = decodeAlertPush(pushFor(pushedAlert()))!;
    expect(hasReading(alert), isFalse);
    expect(alertTitle(alert), 'Critical: SpO₂ alert');
  });

  test('decodes an alert push', () {
    final alert = decodeAlertPush(pushFor(sampleAlert()));

    expect(alert, sampleAlert());
    expect(alert!.hops.hasDispatchedAt(), isTrue);
  });

  for (final (name, data) in [
    ('another type of message', {'type': 'other', 'alert': 'AAAA'}),
    ('no type', <String, dynamic>{'alert': 'AAAA'}),
    ('no alert', {'type': 'alert'}),
    ('bad base64', {'type': 'alert', 'alert': '***'}),
    (
      'bytes that are not an alert',
      {
        'type': 'alert',
        'alert': base64.encode([0xff, 0xff, 0xff]),
      },
    ),
    (
      'an alert without an ID',
      {
        'type': 'alert',
        'alert': base64.encode(Alert(patientId: 'p').writeToBuffer()),
      },
    ),
  ]) {
    test('ignores $name', () => expect(decodeAlertPush(data), isNull));
  }
}
