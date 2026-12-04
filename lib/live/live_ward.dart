import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import '../api/models.dart';
import 'live_feed.dart';
import 'rules_loader.dart';
import 'ward_state.dart';

/// Ported from pulsesync-dashboard's src/live/useLiveWard.ts.

/// How often listeners hear about changes: batches a busy ward's frames,
/// and moves time-based states (staleness, alert clearing) on.
const _renderEvery = Duration(seconds: 1);

/// Makes a feed delivering to these callbacks; the app's opens a socket.
typedef LiveFeedFactory = LiveFeed Function({
  required void Function(LiveData data) onData,
  required void Function(LiveStatus status) onStatus,
  required void Function(List<String> patientIds, List<Alert> openAlerts)
  onSubscribed,
});

/// Streams live events for a subscription into a [WardState], notifying
/// about once a second. Alerts only clear while the feed is up, and their
/// clear clocks restart when it reconnects (see [WardState.resume]). Each
/// subscribe ack brings the covered patients' alerts up to date with the
/// server's open ones (see [WardState.replaceAlerts]). When an alert
/// arrives for a patient whose rules aren't loaded or don't match it, their
/// thresholds are fetched (see [RulesLoader]).
///
/// The phone's app may be paused at any time: [pause] closes the feed (an
/// Android app in the background can't count on its socket anyway) and
/// [resume] opens it again at once.
class LiveWard extends ChangeNotifier {
  LiveWard({
    required LiveFeedFactory createFeed,
    required Future<List<Threshold>> Function(String patientId) fetchRules,
    int Function()? now,
  }) : _now = now ?? (() => DateTime.now().millisecondsSinceEpoch) {
    _rules = RulesLoader(
      fetchRules,
      (id, rules, requestedAt) => state.setRules(id, rules, requestedAt),
      now: _now,
    );
    _feed = createFeed(
      onData: _onData,
      onStatus: _onStatus,
      onSubscribed: _onSubscribed,
    );
  }

  final int Function() _now;
  late final RulesLoader _rules;
  late final LiveFeed _feed;
  final state = WardState();
  final _dataListeners = <void Function(LiveData, int now)>[];
  Timer? _tick;
  bool _disposed = false;

  LiveStatus status = LiveStatus.connecting;

  /// When the feed last (re)connected, or null while it's down.
  int? liveSince;

  /// Whether the feed has been live at least once, so a gap makes cards out
  /// of date.
  bool wasLive = false;

  /// The patients the server says the subscription covers, once it has said.
  Set<String>? covered;
  late int now = _now();

  /// Starts receiving events for subscription.
  void start(Subscription subscription) {
    _feed.subscribe(subscription);
    _feed.start();
    _tick ??= Timer.periodic(_renderEvery, (_) => _onTick());
  }

  /// Changes what's received, without reconnecting.
  void subscribe(Subscription subscription, {bool resend = false}) =>
      _feed.subscribe(subscription, resend: resend);

  /// The app went to the background: close the feed.
  void pause() {
    _tick?.cancel();
    _tick = null;
    _feed.stop();
  }

  /// The app is back: reconnect now, not after a backoff.
  void resume() {
    if (_disposed) return;
    _feed.start();
    _tick ??= Timer.periodic(_renderEvery, (_) => _onTick());
  }

  /// Hears every event as it arrives, as a patient's chart needs.
  void addDataListener(void Function(LiveData data, int now) listener) =>
      _dataListeners.add(listener);

  void removeDataListener(void Function(LiveData data, int now) listener) =>
      _dataListeners.remove(listener);

  void _onData(LiveData data) {
    final t = _now();
    state.apply(data, t);
    // Without the rule's bounds, an alert is judged on the side it crossed.
    if (data case AlertEvent(:final alert)
        when state.needsRules(alert.patientId)) {
      _rules.request(alert.patientId);
    }
    for (final l in [..._dataListeners]) {
      l(data, t);
    }
  }

  void _onSubscribed(List<String> patientIds, List<Alert> openAlerts) {
    if (_disposed) return;
    // Only for alerts the ack added: one held already asked when it came.
    for (final id in state.replaceAlerts(patientIds, openAlerts, _now())) {
      if (state.needsRules(id)) _rules.request(id);
    }
    covered = patientIds.toSet();
    notifyListeners();
  }

  void _onStatus(LiveStatus next) {
    if (_disposed) return;
    final t = _now();
    if (next == LiveStatus.live) {
      state.resume(t);
      wasLive = true;
    }
    status = next;
    liveSince = next == LiveStatus.live ? t : null;
    if (next != LiveStatus.live) covered = null;
    now = t;
    notifyListeners();
  }

  void _onTick() {
    final t = _now();
    // While the feed is down nothing can show a vital back in range.
    if (status == LiveStatus.live) state.expire(t);
    now = t;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _tick?.cancel();
    _feed.stop();
    _rules.stop();
    super.dispose();
  }
}
