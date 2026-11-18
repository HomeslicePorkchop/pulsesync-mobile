import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../api/api_client.dart';
import 'token_cleanup.dart';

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

/// Keeps fetches and deletes of the token apart: [getToken] waits for every
/// delete still running, and [deleteToken] for every fetch. A caller's
/// timeout only stops Dart waiting; the native call runs on, and a token
/// fetched while a delete runs can be the one about to be deleted, which
/// would then be registered dead.
class OrderedPushTokens implements PushTokens {
  OrderedPushTokens(this._inner);

  final PushTokens _inner;
  Future<void>? _deleting;
  Future<void>? _fetching;

  @override
  Future<bool> requestPermission() => _inner.requestPermission();

  /// Not time-limited here, which would let a slow delete land on the token
  /// returned; callers bound the whole call instead.
  @override
  Future<String?> getToken() async {
    // Including deletes begun while it waited.
    for (var d = _deleting; d != null; d = _deleting) {
      await d;
    }
    // Synchronously from here on, so no delete can start in between.
    final fetch = _inner.getToken();
    _track(fetch, () => _fetching, (f) => _fetching = f);
    return fetch;
  }

  @override
  Stream<String> get onTokenRefresh => _inner.onTokenRefresh;

  @override
  Future<void> deleteToken() {
    // A fetch begun before it, which may still be minting a token; no new
    // one starts while this is pending.
    final fetching = _fetching;
    final delete = fetching == null
        ? _inner.deleteToken()
        : fetching.then((_) => _inner.deleteToken());
    _track(delete, () => _deleting, (d) => _deleting = d);
    return delete;
  }

  /// Adds op to the calls of its kind still running, which settle (never
  /// fail) once it and every one before it has finished: one Dart gave up
  /// on may still be running after a later one has finished.
  static void _track(
    Future<void> op,
    Future<void>? Function() running,
    void Function(Future<void>?) setRunning,
  ) {
    final settled = Future.wait<void>([
      ?running(),
      op.catchError((Object _) {}),
    ]);
    setRunning(settled);
    settled.whenComplete(() {
      if (identical(running(), settled)) setRunning(null);
    });
  }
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
/// it, and unregisters it on [stop]. A stop records the token's delete as
/// owed in [PendingDelete] until it succeeds; [TokenCleanup] retries it
/// while no one is signed in, and the next [start] before fetching a token.
///
/// Starts, rotations and the stop run one at a time, so a stop waits for a
/// registration in flight and can undo it.
class TokenRegistrar {
  /// tokens should be an [OrderedPushTokens], so a delete that timed out
  /// can't land on the token fetched after it.
  ///
  /// Pass the previous user's registrar's [stopped] as after: the device
  /// has one token, so that registrar's late unregister and delete must
  /// land before this one registers it.
  TokenRegistrar({
    required this._api,
    required this._tokens,
    required this._pending,
    Future<void>? after,
    this.stopTimeout = const Duration(seconds: 20),
  }) : _queue = (after ?? Future.value()).catchError((Object _) {});

  final PulseSyncApi _api;
  final PushTokens _tokens;
  final PendingDelete _pending;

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
    // At once, not queued: a start on a dead network can hold the queue for
    // longer than sign-out waits, and the app may be killed meanwhile (#4).
    if (!_stopped) unawaited(_quietly(_pending.mark()));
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
      await _settleOwedDelete();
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

  /// Deletes the token an earlier sign-out couldn't, so this user gets a
  /// new one, which the backend can't map to anyone else. Done here, in
  /// this registrar's queue, it can't race this user's registration, and
  /// it settles the delete even if the registration then fails (#4).
  Future<void> _settleOwedDelete() async {
    try {
      if (!await _pending.isPending()) return;
      await _tokens.deleteToken().timeout(_api.timeout);
    } catch (_) {
      // getToken waits for a delete still running; registering the token
      // clears the marker in any case.
      return;
    }
    // A stop that began meanwhile owes a delete of its own.
    if (!_stopped) await _quietly(_pending.clear());
  }

  void _onRefresh(String reported) => _serially(() async {
    // FCM also reports the first token it issues, which start registers.
    if (_stopped || reported == _registered) return;
    try {
      // Fetched rather than taken as reported, so it waits for any delete
      // still running, which would kill the token reported (#4).
      final token = await _tokens.getToken().timeout(_api.timeout);
      if (_stopped || token == _registered) return;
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
  });

  Future<void> _stop() async {
    // Again, after whatever was queued ahead of the stop: it can't clear the
    // marker once stopped, but a clear it began before may land after the
    // first mark.
    await _quietly(_pending.mark());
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
      // Offline, most likely: the backend may still send this user's alerts
      // to the token, so the marker stays and the delete is retried.
      return;
    }
    await _quietly(_pending.clear());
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
    // The backend now sends the token only this user's alerts, so a delete
    // owed by an earlier sign-out is no longer needed; unless this user's
    // own stop has begun.
    if (!_stopped) await _quietly(_pending.clear());
    if (_stopped) return;
    _status.value = Registered(notificationsAllowed: _notificationsAllowed);
  }

  /// The marker is a safeguard; failing to write it mustn't fail the work.
  static Future<void> _quietly(Future<void> write) => write.catchError(
    (Object e) => debugPrint('token delete marker failed: ${e.runtimeType}'),
  );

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
