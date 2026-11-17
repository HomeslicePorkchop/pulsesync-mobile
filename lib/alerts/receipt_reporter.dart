import 'dart:async';

import '../api/api_client.dart';
import 'alert_store.dart';

/// The receipts waiting to be reported, as [AlertStore] keeps them.
abstract class ReceiptQueue {
  Future<List<PendingReceipt>> pendingReceipts(String userId, {int limit});
  Future<void> markReported(String userId, Iterable<String> alertIds);
  Future<void> markRejected(String userId, Iterable<String> alertIds);
}

/// Sends a user's unreported receipts to the backend in batches. A batch
/// the backend accepts is marked reported; one it says is malformed (400 or
/// 422) is marked rejected, so it can't hold up the ones after it.
/// Anything else (offline, 5xx, 404 before the endpoint is deployed, an
/// expired sign-in) stays pending for the next call.
class ReceiptReporter {
  ReceiptReporter({
    required this._queue,
    required this._api,
    required this._userId,
  });

  final ReceiptQueue _queue;
  final PulseSyncApi _api;
  final String _userId;
  Future<void>? _running;
  bool _again = false;

  /// Reports what's pending. A call during a run makes it go round once
  /// more, so a receipt saved just as the run ends isn't left behind.
  /// It never throws.
  Future<void> report() {
    if (_running case final running?) {
      _again = true;
      return running;
    }
    return _running = () async {
      do {
        _again = false;
        if (!await _reportAll()) break;
      } while (_again);
    }().whenComplete(() => _running = null);
  }

  /// Returns whether everything pending was dealt with.
  Future<bool> _reportAll() async {
    try {
      while (true) {
        final batch = await _queue.pendingReceipts(_userId);
        if (batch.isEmpty) return true;
        final ids = batch.map((r) => r.alertId);
        try {
          await _api.reportAlertReceipts(batch);
        } on ApiException catch (e) {
          if (e.status != 400 && e.status != 422) rethrow;
          await _queue.markRejected(_userId, ids);
          continue;
        }
        await _queue.markReported(_userId, ids);
      }
    } catch (_) {
      return false;
    }
  }
}
