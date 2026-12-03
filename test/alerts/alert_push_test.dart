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
    final alert = decodeAlertPush(pushFor(pushedAlert()));

    expect(alert, pushedAlert());
    expect(alert!.hops.hasDispatchedAt(), isTrue);
  });

  test('drops a patient and reading a push should never carry', () {
    final alert = decodeAlertPush(pushFor(sampleAlert()))!;

    expect(alert, pushedAlert());
    expect(hasReading(alert), isFalse);
    for (final text in [alertTitle(alert), alertBody(alert)]) {
      expect(text, isNot(contains('sim-pat-00001')));
      expect(text, isNot(contains('88')));
    }
  });

  test('drops fields it doesn\'t know, even inside the hops', () {
    // Field 111, varint 42: nothing in today's schema.
    final hops = [...pushedAlert().hops.writeToBuffer(), 0xf8, 0x06, 0x2a];
    final id = utf8.encode(alert1);
    final alert = decodeAlertPush({
      'type': 'alert',
      'alert': base64.encode([
        0x0a, id.length, ...id, // alert_id
        0x42, hops.length, ...hops, // hops
      ]),
    })!;

    expect(alert.hops.unknownFields.isEmpty, isTrue);
    expect(alert.hops.writeToBuffer(), pushedAlert().hops.writeToBuffer());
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
    // The ID is saved and shown, so only the backend's form gets through.
    for (final (what, id) in [
      ('free text', 'Patient sim-pat-00001, SpO2 88%'),
      ('upper-case hex', alert1.toUpperCase()),
      ('too short hex', alert1.substring(1)),
    ])
      (
        'an alert whose ID is $what',
        {
          'type': 'alert',
          'alert': base64.encode(pushedAlert(id: id).writeToBuffer()),
        },
      ),
  ]) {
    test('ignores $name', () => expect(decodeAlertPush(data), isNull));
  }
}
