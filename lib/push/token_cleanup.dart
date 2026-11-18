import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'token_registrar.dart';

/// Remembers, across launches, that a sign-out couldn't delete this
/// device's FCM token, so the backend may still send the signed-out user's
/// alerts to it.
abstract class PendingDelete {
  Future<bool> isPending();

  Future<void> mark();

  Future<void> clear();
}

/// Keeps the marker in shared preferences: it says only that a delete is
/// owed, not the token or whose it was.
class PrefsPendingDelete implements PendingDelete {
  PrefsPendingDelete([SharedPreferencesAsync? prefs])
    : _prefs = prefs ?? SharedPreferencesAsync();

  static const _key = 'fcm_token_delete_pending';

  final SharedPreferencesAsync _prefs;

  @override
  Future<bool> isPending() async => await _prefs.getBool(_key) ?? false;

  @override
  Future<void> mark() => _prefs.setBool(_key, true);

  @override
  Future<void> clear() => _prefs.remove(_key);
}

/// Retries deleting the token a sign-out couldn't, while no one is signed
/// in: at once on [resume] or [retryNow], then on a timer that backs off
/// from [firstDelay] to [maxDelay], until a delete succeeds.
///
/// A signed-in user's [TokenRegistrar] takes over: it does the owed delete
/// itself before fetching a token, and once it registers one, a delete from
/// here would only cut that user off. [pause] stops the retries for it.
class TokenCleanup {
  TokenCleanup({
    required this._tokens,
    required this._pending,
    this.attemptTimeout = const Duration(seconds: 15),
    this.firstDelay = const Duration(seconds: 30),
    this.maxDelay = const Duration(minutes: 5),
  });

  final PushTokens _tokens;
  final PendingDelete _pending;
  final Duration attemptTimeout;
  final Duration firstDelay;
  final Duration maxDelay;

  bool _paused = true;
  Future<void>? _attempt;
  Timer? _timer;
  late Duration _delay = firstDelay;

  /// No one is signed in: retry once after has finished (the last user's
  /// stop, which may be what records the delete as owed).
  void resume({Future<void>? after}) {
    _paused = false;
    unawaited(
      (after ?? Future.value())
          .catchError((Object _) {})
          .then((_) => retryNow()),
    );
  }

  /// Someone signed in. Completes when any delete in flight has finished,
  /// so their registrar can wait for it before fetching the token.
  Future<void> pause() {
    _paused = true;
    _timer?.cancel();
    _timer = null;
    _delay = firstDelay;
    return _attempt ?? Future.value();
  }

  /// Retries now if a delete is owed, as when the app returns to the front.
  /// Joins an attempt already in flight.
  Future<void> retryNow() {
    if (_paused) return Future.value();
    _timer?.cancel();
    _timer = null;
    return _attempt ??= _try().whenComplete(() => _attempt = null);
  }

  void dispose() {
    _paused = true;
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _try() async {
    try {
      if (!await _pending.isPending()) return;
      if (_paused) return;
      await _tokens.deleteToken().timeout(attemptTimeout);
      await _pending.clear();
      _delay = firstDelay;
      return;
    } catch (e) {
      // Most likely still offline. Only the type: nothing else is useful.
      debugPrint('token delete retry failed: ${e.runtimeType}');
    }
    if (_paused) return;
    _timer = Timer(_delay, retryNow);
    final next = _delay * 2;
    _delay = next > maxDelay ? maxDelay : next;
  }
}
