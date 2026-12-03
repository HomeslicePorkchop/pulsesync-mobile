import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import 'alerts/alert_receiver.dart';
import 'alerts/alert_store.dart';
import 'alerts/alerts.dart';
import 'alerts/receipt_reporter.dart';
import 'api/api_client.dart';
import 'api/id_token.dart';
import 'live/live_feed.dart';
import 'live/live_ward.dart';
import 'config.dart';
import 'device_lock.dart';
import 'push/token_cleanup.dart';
import 'push/token_registrar.dart';
import 'screens/alert_detail_screen.dart';
import 'screens/home_screen.dart';
import 'screens/screen_lock_screen.dart';
import 'screens/sign_in_screen.dart';

class PulseSyncApp extends StatelessWidget {
  const PulseSyncApp({
    super.key,
    required this.config,
    required this.alerts,
    this.auth,
    this.pushTokens,
    this.pendingDelete,
    this.client,
    this.deviceLock,
  });

  final AppConfigResult config;
  final Alerts alerts;

  /// Firebase's, shared preferences and a new client unless given, as
  /// tests do. The app closes the client when it's done with it.
  final FirebaseAuth? auth;
  final PushTokens? pushTokens;
  final PendingDelete? pendingDelete;
  final http.Client? client;
  final DeviceLock? deviceLock;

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
        AppConfigOk(:final config) => _AuthGate(
          config: config,
          alerts: alerts,
          auth: auth,
          pushTokens: pushTokens,
          pendingDelete: pendingDelete,
          client: client,
          deviceLock: deviceLock,
        ),
        AppConfigError(:final problem) => _ConfigErrorScreen(problem: problem),
      },
    );
  }
}

/// Shows the sign-in screen or, for the signed-in user, the home screen with
/// a token registrar and receipt reporter of their own. It also handles
/// alerts that arrive while the app is open, and notification taps. On a
/// phone without a secure screen lock it shows only the screen asking for
/// one (#10).
class _AuthGate extends StatefulWidget {
  const _AuthGate({
    required this.config,
    required this.alerts,
    this.auth,
    this.pushTokens,
    this.pendingDelete,
    this.client,
    this.deviceLock,
  });

  final AppConfig config;
  final Alerts alerts;
  final FirebaseAuth? auth;
  final PushTokens? pushTokens;
  final PendingDelete? pendingDelete;
  final http.Client? client;
  final DeviceLock? deviceLock;

  @override
  State<_AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<_AuthGate> {
  late final _auth = widget.auth ?? FirebaseAuth.instance;
  late final _client = widget.client ?? http.Client();
  late final StreamSubscription<User?> _users;
  late final StreamSubscription<ForegroundPush> _pushes;
  late final StreamSubscription<String> _taps;
  late final AppLifecycleListener _lifecycle;
  final _alertsChanged = ValueNotifier(0);
  late final _pushTokens = OrderedPushTokens(
    widget.pushTokens ?? FirebasePushTokens(FirebaseMessaging.instance),
  );
  late final _pendingDelete = widget.pendingDelete ?? PrefsPendingDelete();
  late final _deviceLock = widget.deviceLock ?? const PlatformDeviceLock();

  /// Whether the phone has a secure screen lock; null until checked.
  bool? _secure;

  /// The last alert a notification asked to open while the app couldn't
  /// show it: before the lock was checked, as at launch, or without one.
  String? _alertToOpen;

  /// Retries a token delete an earlier sign-out couldn't do, while no one
  /// is signed in.
  late final _cleanup = TokenCleanup(
    tokens: _pushTokens,
    pending: _pendingDelete,
  );
  User? _user;
  TokenRegistrar? _registrar;
  ReceiptReporter? _reporter;

  /// The signed-in user's API client and live-feed maker.
  PulseSyncApi? _api;
  LiveFeedFactory? _createFeed;

  /// The last signed-out user's stop, which the next registrar waits for.
  Future<void>? _lastStop;

  @override
  void initState() {
    super.initState();
    _user = _auth.currentUser;
    if (_user case final user?) {
      _startSession(user);
    } else {
      _cleanup.resume();
    }
    _pushes = widget.alerts.pushes.listen(_onForegroundPush);
    _taps = widget.alerts.taps.listen(_openAlertId);
    // Receipts saved by the background handler while offline.
    // Also a chance the network is back for an owed token delete.
    _lifecycle = AppLifecycleListener(
      onResume: () {
        _reporter?.report();
        _cleanup.retryNow();
        // The lock may have been set, or removed, while the app was away.
        _checkLock();
      },
    );
    _checkLock();
    if (widget.alerts.launchAlertId case final id?) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _openAlertId(id));
    }
    _users = _auth.authStateChanges().listen((user) {
      if (user?.uid == _user?.uid) return;
      // Signed out elsewhere (such as a revoked session): stop sending this
      // device's alerts to the old user.
      if (_registrar case final old?) {
        old.stop();
        _lastStop = old.stopped;
        // The old user's alerts leave the screen and the notification shade.
        if (mounted) Navigator.of(context).popUntil((route) => route.isFirst);
        unawaited(_quietly(widget.alerts.display.cancelAll()));
      }
      setState(() {
        _user = user;
        _registrar = null;
        _reporter = null;
        _api = null;
        _createFeed = null;
        if (user != null) _startSession(user);
      });
      if (user == null) _cleanup.resume(after: _lastStop);
    });
  }

  @override
  void dispose() {
    _users.cancel();
    _pushes.cancel();
    _taps.cancel();
    _lifecycle.dispose();
    _alertsChanged.dispose();
    _cleanup.dispose();
    _client.close();
    super.dispose();
  }

  void _startSession(User user) {
    final idToken = boundIdToken(_auth, user);
    final api = _api = PulseSyncApi(
      client: _client,
      baseUrl: widget.config.apiBaseUrl,
      idToken: idToken,
    );
    final url = liveUrl(widget.config.apiBaseUrl);
    _createFeed =
        ({required onData, required onStatus, required onSubscribed}) =>
            LiveFeed(
              url: url,
              getToken: (forceRefresh) => idToken(forceRefresh: forceRefresh),
              onData: onData,
              onStatus: onStatus,
              onSubscribed: onSubscribed,
            );
    _registrar = TokenRegistrar(
      api: api,
      tokens: _pushTokens,
      pending: _pendingDelete,
      // A retried delete must land before this user's token is fetched.
      after: Future.wait([?_lastStop, _cleanup.pause()]),
    );
    _reporter = ReceiptReporter(
      queue: widget.alerts.store,
      api: api,
      userId: user.uid,
    );
    unawaited(_reporter!.report());
  }

  Future<void> _onForegroundPush(ForegroundPush push) => _quietly(() async {
    // A push while signed out is most likely the last user's, through a
    // token whose delete is owed; and it shows the network is up.
    if (_user == null) unawaited(_cleanup.retryNow());
    final alert =
        await AlertReceiver(
          store: widget.alerts.store,
          display: widget.alerts.display,
          userId: () => _user?.uid,
        ).handle(
          push.data,
          receivedAt: push.receivedAt,
          delivery: Delivery.foreground,
        );
    if (alert == null) return;
    _alertsChanged.value++;
    await _reporter?.report();
  }());

  Future<void> _checkLock() => _quietly(() async {
    bool secure;
    try {
      secure = await _deviceLock.isSecure();
    } catch (_) {
      // Can't tell: treat it as unlocked rather than show patient data.
      secure = false;
    }
    if (!mounted) return;
    // An open alert would stay on screen above the lock screen.
    if (!secure) Navigator.of(context).popUntil((route) => route.isFirst);
    setState(() => _secure = secure);
    final id = _alertToOpen;
    if (secure && id != null) {
      _alertToOpen = null;
      WidgetsBinding.instance.addPostFrameCallback((_) => _openAlertId(id));
    }
  }());

  Future<void> _openAlertId(String alertId) => _quietly(() async {
    if (_secure != true) {
      _alertToOpen = alertId;
      return;
    }
    final uid = _user?.uid;
    if (uid == null) return;
    final alert = await widget.alerts.store.byId(uid, alertId);
    // Not if the user changed while it was looked up.
    if (alert == null || !mounted || _user?.uid != uid) return;
    // Nor if the lock went meanwhile: a check on the same resume may have
    // just put the lock screen up. A tap held since then is the newer one.
    if (_secure != true) {
      _alertToOpen ??= alertId;
      return;
    }
    _openAlert(alert);
  }());

  /// Runs work whose failure the user can't act on. Only the error's type
  /// is logged: alerts carry patient data.
  static Future<void> _quietly(Future<void> work) => work.catchError(
    (Object e) => debugPrint('alert handling failed: ${e.runtimeType}'),
  );

  void _openAlert(Alert alert) => Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => AlertDetailScreen(alert: alert)),
  );

  @override
  Widget build(BuildContext context) {
    if (_secure != true) {
      // Nothing until the lock is checked.
      if (_secure == null) return const Scaffold();
      return ScreenLockScreen(
        openSettings: () => _quietly(_deviceLock.openSettings()),
        checkAgain: _checkLock,
      );
    }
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
      alerts: widget.alerts.store,
      userId: user.uid,
      alertsChanged: _alertsChanged,
      openAlert: _openAlert,
      api: _api!,
      createFeed: _createFeed!,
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
