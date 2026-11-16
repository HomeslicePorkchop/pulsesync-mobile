import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/config.dart';

void main() {
  test('accepts an https URL and drops trailing slashes', () {
    final result = AppConfig.parse(' https://api.example.com/base// ');
    expect(result, isA<AppConfigOk>());
    expect(
      (result as AppConfigOk).config.apiBaseUrl.toString(),
      'https://api.example.com/base',
    );
  });

  for (final (raw, problem) in [
    ('', 'missing'),
    ('   ', 'missing'),
    ('not a url', "isn't a URL"),
    ('http://api.example.com', 'https'),
    ('https://user:pw@api.example.com', 'credentials'),
    ('https://api.example.com?x=1', 'query'),
  ]) {
    test('rejects "$raw"', () {
      final result = AppConfig.parse(raw);
      expect(result, isA<AppConfigError>());
      expect((result as AppConfigError).problem, contains(problem));
    });
  }
}
