import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import 'api/api_client.dart';
import 'config.dart';
import 'push/token_registrar.dart';
import 'screens/home_screen.dart';
import 'screens/sign_in_screen.dart';

class PulseSyncApp extends StatelessWidget {
  const PulseSyncApp({super.key, required this.config});

  final AppConfigResult config;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'PulseSync',
      theme: ThemeData(colorSchemeSeed: Colors.teal),
      darkTheme: ThemeData(
        colorSchemeSeed: Colors.teal,
        brightness: Brightness.dark,
      ),
      home: switch (config) {
        AppConfigOk(:final config) => _AuthGate(config: config),
        AppConfigError(:final problem) => _ConfigErrorScreen(problem: problem),
      },
    );
  }
}

/// Shows the sign-in screen or, for the signed-in user, the home screen with
/// a token registrar of their own.
class _AuthGate extends StatefulWidget {
  const _AuthGate({required this.config});

  final AppConfig config;

  @override
  State<_AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<_AuthGate> {
  final _auth = FirebaseAuth.instance;
  final _client = http.Client();
  late final StreamSubscription<User?> _users;
  User? _user;
  TokenRegistrar? _registrar;

  /// The last signed-out user's stop, which the next registrar waits for.
  Future<void>? _lastStop;

  @override
  void initState() {
    super.initState();
    _user = _auth.currentUser;
    _registrar = _user == null ? null : _registrarFor(_user!);
    _users = _auth.authStateChanges().listen((user) {
      if (user?.uid == _user?.uid) return;
      // Signed out elsewhere (such as a revoked session): stop sending this
      // device's alerts to the old user.
      if (_registrar case final old?) {
        old.stop();
        _lastStop = old.stopped;
      }
      setState(() {
        _user = user;
        _registrar = user == null ? null : _registrarFor(user);
      });
    });
  }

  @override
  void dispose() {
    _users.cancel();
    _client.close();
    super.dispose();
  }

  TokenRegistrar _registrarFor(User user) => TokenRegistrar(
    api: PulseSyncApi(
      client: _client,
      baseUrl: widget.config.apiBaseUrl,
      idToken: () => user.getIdToken(),
    ),
    tokens: FirebasePushTokens(FirebaseMessaging.instance),
    after: _lastStop,
  );

  @override
  Widget build(BuildContext context) {
    final user = _user;
    if (user == null) {
      return SignInScreen(
        signIn: (email, password) =>
            _auth.signInWithEmailAndPassword(email: email, password: password),
      );
    }
    return HomeScreen(
      key: ValueKey(user.uid),
      email: user.email,
      registrar: _registrar!,
      signOut: _auth.signOut,
    );
  }
}

class _ConfigErrorScreen extends StatelessWidget {
  const _ConfigErrorScreen({required this.problem});

  final String problem;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Center(child: Text("This build isn't configured: $problem")),
        ),
      ),
    );
  }
}
