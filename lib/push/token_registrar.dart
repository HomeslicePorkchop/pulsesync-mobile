import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../api/api_client.dart';

/// This device's FCM token and notification permission.
abstract class PushTokens {
  /// Asks to show notifications (Android 13+) and reports whether it may.
  Future<bool> requestPermission();

  Future<String?> getToken();

  Stream<String> get onTokenRefresh;

  /// Invalidates the token, so nothing sent to it arrives.
  Future<void> deleteToken();
}

class FirebasePushTokens implements PushTokens {
  FirebasePushTokens(this._messaging);

  final FirebaseMessaging _messaging;

  @override
  Future<bool> requestPermission() async {
    final settings = await _messaging.requestPermission();
    return settings.authorizationStatus == AuthorizationStatus.authorized ||
        settings.authorizationStatus == AuthorizationStatus.provisional;
  }

  // The replacements (register() and onRegistered) give a Firebase
  // Installation ID for direct send, but the backend's registry and sender
  // work with FCM registration tokens, so this keeps the token API until
  // both move together.

  @override
  // ignore: deprecated_member_use
  Future<String?> getToken() => _messaging.getToken();

  @override
  // ignore: deprecated_member_use
  Stream<String> get onTokenRefresh => _messaging.onTokenRefresh;

  @override
  // ignore: deprecated_member_use
  Future<void> deleteToken() => _messaging.deleteToken();
}

/// Where registering this device's token has got to.
sealed class RegistrationStatus {
  const RegistrationStatus();
}

class Registering extends RegistrationStatus {
  const Registering();
}

/// The token is in the backend's registry. Without [notificationsAllowed]
/// pushes arrive but Android won't show them.
class Registered extends RegistrationStatus {
  const Registered({required this.notificationsAllowed});
  final bool notificationsAllowed;
}

class RegistrationFailed extends RegistrationStatus {
  const RegistrationFailed(this.message);
  final String message;
}

/// Keeps this device's FCM token registered with the backend while a user
/// is signed in: registers it on [start], re-registers it when FCM rotates
/// it, and unregisters it on [stop].
///
/// Starts, rotations and the stop run one at a time, so a stop waits for a
/// registration in flight and can undo it.
class TokenRegistrar {
  /// Pass the previous user's registrar's [stopped] as after: the device
  /// has one token, so that registrar's late unregister and delete must
  /// land before this one registers it.
  TokenRegistrar({
    required this._api,
    required this._tokens,
    Future<void>? after,
    this.stopTimeout = const Duration(seconds: 20),
  }) : _queue = (after ?? Future.value()).catchError((Object _) {});

  final PulseSyncApi _api;
  final PushTokens _tokens;

  /// How long [stop] waits before letting sign-out go ahead regardless.
  final Duration stopTimeout;

  final _status = ValueNotifier<RegistrationStatus>(const Registering());
  StreamSubscription<String>? _refreshes;
  Future<void> _queue;
  Future<void>? _stopping;
  Future<void>? _stopReturns;
  String? _registered;
  bool _notificationsAllowed = false;
  bool _stopped = false;

  ValueListenable<RegistrationStatus> get status => _status;

  /// Whether [stop] has been called.
  bool get isStopped => _stopped;

  /// Completes when [stop] has finished its work, however long that takes
  /// after [stop] returned.
  Future<void> get stopped => _stopping ?? Future.value();

  /// Registers the token. Call it again to retry after a failure.
  Future<void> start() {
    if (_stopped) return Future.value();
    _status.value = const Registering();
    return _serially(_start);
  }

  /// Unregisters the token and invalidates it. Call it before signing out,
  /// while the ID token is still valid. Calling it again returns what the
  /// first call did, so a retried sign-out doesn't wait again.
  Future<void> stop() {
    _stopped = true;
    _stopping ??= () async {
      await _refreshes?.cancel();
      _refreshes = null;
      await _serially(_stop);
    }();
    // Sign-out mustn't hang on a dead network; the stop carries on behind it.
    return _stopReturns ??= _stopping!.timeout(stopTimeout, onTimeout: () {});
  }

  /// Runs op after everything queued before it, whether or not that failed.
  Future<void> _serially(Future<void> Function() op) =>
      _queue = _queue.then((_) => op()).catchError((Object _) {});

  Future<void> _start() async {
    if (_stopped) return;
    try {
      // Bounded so a lost dialog result can't hold up the queue, and the next
      // user's registrar behind it; the token registers either way.
      _notificationsAllowed = await _tokens.requestPermission().timeout(
        const Duration(minutes: 2),
        onTimeout: () => false,
      );
      if (_stopped) return;
      _refreshes ??= _tokens.onTokenRefresh.listen(_onRefresh);
      final token = await _tokens.getToken().timeout(_api.timeout);
      if (_stopped) return;
      if (token == null) {
        throw const ApiException(
          0,
          null,
          "FCM didn't give this device a token",
        );
      }
      await _register(token);
    } catch (e) {
      _fail(e);
    }
  }

  void _onRefresh(String token) => _serially(() async {
    // FCM also reports the first token it issues, which start registers.
    if (_stopped || token == _registered) return;
    try {
      await _register(token);
    } catch (e) {
      _fail(e);
    }
  });

  Future<void> _stop() async {
    final token = _registered;
    _registered = null;
    if (token != null) {
      try {
        await _api.unregisterFcmToken(token);
      } catch (_) {
        // Deleting the token below stops pushes to it all the same, and the
        // backend drops tokens FCM reports as unregistered.
      }
    }
    try {
      await _tokens.deleteToken().timeout(_api.timeout);
    } catch (_) {
      // Offline: the token outlives sign-out until FCM rotates it.
    }
  }

  /// Registers token in place of the one registered before, if any. The
  /// token is recorded even after a stop began, so the stop unregisters it.
  Future<void> _register(String token) async {
    final old = _registered;
    await _api.registerFcmToken(token);
    _registered = token;
    if (old != null && old != token) {
      try {
        await _api.unregisterFcmToken(old);
      } catch (_) {
        // FCM has already invalidated it; this is housekeeping.
      }
    }
    if (_stopped) return;
    _status.value = Registered(notificationsAllowed: _notificationsAllowed);
  }

  void _fail(Object e) {
    if (_stopped) return;
    _status.value = RegistrationFailed(switch (e) {
      ApiException(code: 'forbidden') =>
        "This account isn't on the staff list, so it can't receive alerts.",
      ApiException(:final message) => "Couldn't register for alerts: $message",
      TimeoutException() ||
      http.ClientException() ||
      FirebaseAuthException(
        code: 'network-request-failed',
      ) => "Couldn't reach PulseSync; check the connection.",
      _ => "Couldn't register for alerts.",
    });
  }
}
