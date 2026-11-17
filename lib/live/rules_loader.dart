import 'dart:async';
import 'dart:math';

import '../api/api_client.dart';
import '../api/models.dart';

/// Ported from pulsesync-dashboard's src/live/rulesLoader.ts.

/// At most this many threshold requests at once.
const _maxInFlight = 2;

/// After a 429 (Kong's per-IP limit, shared by the whole site), wait as
/// long as its Retry-After says, or this long without one.
const _pauseAfter429 = Duration(seconds: 60);

/// Pause at least this long after a 429, even if Retry-After says 0.
const _minPause = Duration(seconds: 1);

/// Plus up to this much more, at random, so a ward's phones that hit the
/// shared limit together don't all come back at the same moment.
const _pauseJitterMs = 5000;

/// Fetches patients' alert rules (GET /v1/patients/{id}/thresholds) when
/// alerts arrive, gently: a few at a time, pausing when the site is over
/// Kong's rate limit, and never asking again for a patient the API said
/// doesn't exist or isn't visible (404, 403).
class RulesLoader {
  RulesLoader(
    this._fetchRules,
    this._onRules, {
    int Function()? now,
    double Function()? random,
  }) : _now = now ?? (() => DateTime.now().millisecondsSinceEpoch),
       _random = random ?? Random().nextDouble;

  final Future<List<Threshold>> Function(String patientId) _fetchRules;
  final void Function(String patientId, List<Threshold> rules, int requestedAt)
  _onRules;
  final int Function() _now;
  final double Function() _random;
  final _queue = <String>[];
  final _inFlight = <String>{};
  final _gaveUp = <String>{};

  /// Patients asked for again while their request was in flight: fetched
  /// again after it.
  final _again = <String>{};
  int _pausedUntil = 0;
  Timer? _timer;
  bool _stopped = false;

  /// Asks for the patient's rules, unless they're already on the way or not
  /// to be had.
  void request(String patientId) {
    if (_stopped || _gaveUp.contains(patientId)) return;
    if (_queue.contains(patientId)) return;
    if (_inFlight.contains(patientId)) {
      // The request on the way may predate whatever made this one (an alert
      // from a rule edited since), so ask again once it's back.
      _again.add(patientId);
      return;
    }
    _queue.add(patientId);
    _pump();
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
  }

  void _pump() {
    if (_stopped) return;
    final wait = _pausedUntil - _now();
    if (wait > 0) {
      _timer?.cancel();
      _timer = Timer(Duration(milliseconds: wait), _pump);
      return;
    }
    while (_inFlight.length < _maxInFlight && _queue.isNotEmpty) {
      final id = _queue.removeAt(0);
      _inFlight.add(id);
      final requestedAt = _now();
      unawaited(_fetch(id, requestedAt));
    }
  }

  Future<void> _fetch(String id, int requestedAt) async {
    try {
      final rules = await _fetchRules(id);
      if (!_stopped) _onRules(id, rules, requestedAt);
    } on ApiException catch (e) {
      if (e.status == 429) {
        final asked = e.retryAfter ?? _pauseAfter429;
        final pause = asked < _minPause ? _minPause : asked;
        _pausedUntil =
            _now() +
            pause.inMilliseconds +
            (_random() * _pauseJitterMs).round();
        _queue.insert(0, id);
      } else if (e.status == 403 || e.status == 404) {
        _gaveUp.add(id);
      }
      // Otherwise the patient's next alert asks again.
    } catch (_) {
      // Offline or a bad reply: the patient's next alert asks again.
    } finally {
      _inFlight.remove(id);
      if (_again.remove(id) && !_gaveUp.contains(id) && !_queue.contains(id)) {
        _queue.add(id);
      }
      _pump();
    }
  }
}
