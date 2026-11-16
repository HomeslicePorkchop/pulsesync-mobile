/// The app's settings, passed at build time with --dart-define.
class AppConfig {
  const AppConfig({required this.apiBaseUrl});

  /// The API's base URL through Kong, without a trailing slash.
  final Uri apiBaseUrl;

  /// Reads the settings from --dart-define values. The ID token travels with
  /// every request, so the API must be reached over https.
  static AppConfigResult fromEnvironment() =>
      parse(const String.fromEnvironment('API_BASE_URL'));

  /// Checks rawApiBaseUrl as [fromEnvironment] does.
  static AppConfigResult parse(String rawApiBaseUrl) {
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
    if (uri.scheme != 'https') {
      return const AppConfigError('API_BASE_URL must use https://');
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
