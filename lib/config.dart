import 'package:flutter/foundation.dart';

/// The app's settings, passed at build time with --dart-define.
class AppConfig {
  const AppConfig({required this.apiBaseUrl});

  /// The API's base URL through Kong, without a trailing slash.
  final Uri apiBaseUrl;

  /// The host machine as the Android emulator sees it. Debug builds may reach
  /// it over plain http, so the emulator can use the local compose stack's
  /// Kong. On a physical device it's just a private address, so this is for
  /// the emulator only.
  static const emulatorHost = '10.0.2.2';

  /// Whether [uri] may use plain http: only to [emulatorHost], and only in a
  /// debug build. This, here and in liveUrl, is what keeps the ID token off
  /// cleartext. The app's HTTP and WebSocket traffic goes through dart:io,
  /// which ignores Android's network security config, so that config (in
  /// android/app/src/debug) is no second gate for it.
  static bool allowsHttp(Uri uri, {bool debugBuild = kDebugMode}) =>
      debugBuild && uri.scheme == 'http' && uri.host == emulatorHost;

  /// Reads the settings from --dart-define values. The ID token travels with
  /// every request, so the API must be reached over https, except for
  /// [emulatorHost] in a debug build.
  static AppConfigResult fromEnvironment() =>
      parse(const String.fromEnvironment('API_BASE_URL'));

  /// Checks rawApiBaseUrl as [fromEnvironment] does. [debugBuild] is whether
  /// http to [emulatorHost] is allowed; it's only a parameter for tests.
  static AppConfigResult parse(
    String rawApiBaseUrl, {
    bool debugBuild = kDebugMode,
  }) {
    final raw = rawApiBaseUrl.trim().replaceFirst(RegExp(r'/+$'), '');
    if (raw.isEmpty) {
      return const AppConfigError(
        'API_BASE_URL is missing; build with --dart-define=API_BASE_URL=https://...',
      );
    }
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) {
      return const AppConfigError("API_BASE_URL isn't a URL");
    }
    if (uri.scheme != 'https' && !allowsHttp(uri, debugBuild: debugBuild)) {
      return AppConfigError(
        uri.scheme == 'http' && uri.host == emulatorHost
            ? 'API_BASE_URL must use https:// '
                  '(http://$emulatorHost is allowed only in debug builds)'
            : 'API_BASE_URL must use https://',
      );
    }
    if (uri.hasQuery || uri.hasFragment || uri.userInfo.isNotEmpty) {
      return const AppConfigError(
        "API_BASE_URL can't have credentials, a query or a fragment",
      );
    }
    return AppConfigOk(AppConfig(apiBaseUrl: uri));
  }
}

sealed class AppConfigResult {
  const AppConfigResult();
}

class AppConfigOk extends AppConfigResult {
  const AppConfigOk(this.config);
  final AppConfig config;
}

class AppConfigError extends AppConfigResult {
  const AppConfigError(this.problem);
  final String problem;
}
