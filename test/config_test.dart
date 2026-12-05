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
      final result = AppConfig.parse(raw, debugBuild: false);
      expect(result, isA<AppConfigError>());
      expect((result as AppConfigError).problem, contains(problem));
    });
  }

  group('http to the emulator host', () {
    test('is accepted in a debug build', () {
      final result = AppConfig.parse('http://10.0.2.2:8000/', debugBuild: true);
      expect(result, isA<AppConfigOk>());
      expect(
        (result as AppConfigOk).config.apiBaseUrl.toString(),
        'http://10.0.2.2:8000',
      );
    });

    for (final raw in [
      'http://example.com',
      'http://localhost:8000',
      'http://127.0.0.1:8000',
      'http://10.0.2.20:8000',
      'http://10.0.2.2.example.com',
    ]) {
      test('rejects other http host "$raw" in a debug build', () {
        final result = AppConfig.parse(raw, debugBuild: true);
        expect(result, isA<AppConfigError>());
        expect(
          (result as AppConfigError).problem,
          'API_BASE_URL must use https://',
        );
      });
    }

    test('accepts an uppercase HTTP scheme in a debug build', () {
      final result = AppConfig.parse('HTTP://10.0.2.2:8000', debugBuild: true);
      expect(result, isA<AppConfigOk>());
      expect(
        (result as AppConfigOk).config.apiBaseUrl.toString(),
        'http://10.0.2.2:8000',
      );
    });

    test('rejects "http://10.0.2.2:8000" in a release or profile build', () {
      final result = AppConfig.parse('http://10.0.2.2:8000', debugBuild: false);
      expect(result, isA<AppConfigError>());
      final problem = (result as AppConfigError).problem;
      expect(problem, startsWith('API_BASE_URL must use https://'));
      expect(problem, contains('only in debug builds'));
    });

    test('rejects "http://example.com" in a release or profile build', () {
      final result = AppConfig.parse('http://example.com', debugBuild: false);
      expect(result, isA<AppConfigError>());
      expect(
        (result as AppConfigError).problem,
        'API_BASE_URL must use https://',
      );
    });

    test('still rejects a query in a debug build', () {
      final result = AppConfig.parse(
        'http://10.0.2.2:8000?x=1',
        debugBuild: true,
      );
      expect(result, isA<AppConfigError>());
      expect((result as AppConfigError).problem, contains('query'));
    });

    test('still rejects credentials in a debug build', () {
      final result = AppConfig.parse(
        'http://u:p@10.0.2.2:8000',
        debugBuild: true,
      );
      expect(result, isA<AppConfigError>());
      expect((result as AppConfigError).problem, contains('credentials'));
    });
  });
}
