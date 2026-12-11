import 'package:path/path.dart' as p;
import 'package:pulsesync_schemas/pulsesync_schemas.dart';
import 'package:sqflite/sqflite.dart';

import 'alert_text.dart';
import 'receipt_reporter.dart';

/// Disconnects arriving within this of the previous one count as one burst,
/// and update the shared disconnect notification without sounding again
/// (#38). A disconnect after a quiet spell sounds, even if the notification
/// was never dismissed.
const disconnectBurstWindow = Duration(seconds: 60);

/// However long a burst (or a steady trickle) of disconnects goes on, one
/// sounds again once none has sounded for this long (#38).
const disconnectResoundAfter = Duration(minutes: 5);

/// How a push reached the app: straight into the running app, or through
/// FCM's background handler, whose time includes starting the Dart isolate
/// (and the app's process, if it wasn't running).
enum Delivery { foreground, background }

/// A receipt not yet reported to the backend.
typedef PendingReceipt = ({
  String alertId,
  DateTime receivedAt,
  Delivery delivery,
});

/// How long alerts are kept on the phone, reported or not: an older receipt
/// is no use for latency, and patient data shouldn't linger. A notification
/// left in the shade longer than this opens nothing when tapped.
const alertRetention = Duration(days: 30);

/// The alerts this phone has received, each kept for the user it arrived
/// for, with when it arrived and whether that has been reported. The FCM
/// background handler writes to it from its own isolate, so everything goes
/// through the database, never memory.
class AlertStore implements ReceiptQueue {
  AlertStore._(this._db);

  final Database _db;

  // reported: 0 pending, 1 reported, 2 rejected by the backend.
  static const _pending = 0, _reported = 1, _rejected = 2;

  /// Opens the store at path, or the app's default location.
  static Future<AlertStore> open({
    DatabaseFactory? factory,
    String? path,
  }) async {
    final f = factory ?? databaseFactory;
    final at = path ?? p.join(await f.getDatabasesPath(), 'alerts.db');
    final db = await f.openDatabase(
      at,
      options: OpenDatabaseOptions(
        version: 2,
        // The app and the background handler share one native connection.
        // Debug builds would otherwise roll back the other isolate's insert
        // in progress when this one opens.
        rollbackActiveTransactionOnOpen: false,
        // Overwrites deleted rows, so pruned patient data doesn't linger in
        // the file's free pages.
        // rawQuery, not execute: the pragma returns a row, which Android's
        // execSQL refuses.
        onConfigure: (db) => db.rawQuery('PRAGMA secure_delete = ON'),
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE alerts (
              user_id TEXT NOT NULL,
              alert_id TEXT NOT NULL,
              alert BLOB NOT NULL,
              received_at INTEGER NOT NULL,
              delivery TEXT NOT NULL,
              reported INTEGER NOT NULL DEFAULT 0,
              PRIMARY KEY (user_id, alert_id)
            )''');
          await db.execute(
            'CREATE INDEX alerts_by_state '
            'ON alerts (user_id, reported, received_at)',
          );
          await db.execute(
            'CREATE INDEX alerts_by_age ON alerts (received_at)',
          );
          await _createDisconnectSounds(db);
        },
        // Version 2 (#38): when each user's last disconnect alert sounded.
        onUpgrade: (db, from, _) async {
          if (from < 2) await _createDisconnectSounds(db);
        },
      ),
    );
    return AlertStore._(db);
  }

  static Future<void> _createDisconnectSounds(Database db) => db.execute('''
    CREATE TABLE disconnect_sounds (
      user_id TEXT PRIMARY KEY,
      sounded_at INTEGER NOT NULL
    )''');

  /// Drops alerts received more than [alertRetention] ago, by the phone's
  /// clock. The app calls it at start; the background handler doesn't, to
  /// keep work off the path to showing an alert.
  Future<void> prune({DateTime Function() now = DateTime.now}) async {
    final cutoff = now().subtract(alertRetention).microsecondsSinceEpoch;
    await _db.delete('alerts', where: 'received_at < ?', whereArgs: [cutoff]);
    await _db.delete(
      'disconnect_sounds',
      where: 'sounded_at < ?',
      whereArgs: [cutoff],
    );
  }

  /// Saves alert for userId, whose hops.received_at must be set, and reports
  /// whether it was new. FCM can deliver a message twice; the first arrival
  /// counts.
  Future<bool> add(String userId, Alert alert, Delivery delivery) =>
      _db.transaction((txn) async {
        final seen = await txn.query(
          'alerts',
          columns: ['alert_id'],
          where: 'user_id = ? AND alert_id = ?',
          whereArgs: [userId, alert.alertId],
        );
        if (seen.isNotEmpty) return false;
        await txn.insert('alerts', {
          'user_id': userId,
          'alert_id': alert.alertId,
          'alert': alert.writeToBuffer(),
          'received_at': alert.hops.receivedAt
              .toDateTime()
              .microsecondsSinceEpoch,
          'delivery': delivery.name,
        });
        return true;
      });

  /// Forgets an alert, so a redelivery of it counts as new.
  Future<void> remove(String userId, String alertId) => _db.delete(
    'alerts',
    where: 'user_id = ? AND alert_id = ?',
    whereArgs: [userId, alertId],
  );

  /// Whether userId received a disconnect alert, other than [alert] itself,
  /// in the [window] before [alert] arrived: that is, whether [alert] is
  /// part of a burst (#38). Reads at most [limit] of the newest alerts in the
  /// window (alerts are stored whole, so their metric isn't a column); in a
  /// burst of disconnects the newest is one. Past the limit it answers false,
  /// so the alert sounds rather than risk silencing it.
  Future<bool> disconnectShortlyBefore(
    String userId,
    Alert alert, {
    Duration window = disconnectBurstWindow,
    int limit = 50,
  }) async {
    final at = alert.hops.receivedAt.toDateTime().microsecondsSinceEpoch;
    final rows = await _db.query(
      'alerts',
      columns: ['alert'],
      // +user_id: the unary + keeps SQLite from matching user_id on the
      // alerts_by_state index, which would read every alert the user has
      // kept and sort them. Without it, the received_at range is scanned on
      // alerts_by_age instead: only the window's alerts.
      where:
          '+user_id = ? AND alert_id != ? AND received_at <= ? '
          'AND received_at >= ?',
      whereArgs: [userId, alert.alertId, at, at - window.inMicroseconds],
      orderBy: 'received_at DESC',
      limit: limit,
    );
    return rows.any(
      (r) => isDisconnect(Alert.fromBuffer(r['alert']! as List<int>)),
    );
  }

  /// When userId's last disconnect alert sounded, if one has (#38).
  Future<DateTime?> lastDisconnectSound(String userId) async {
    final rows = await _db.query(
      'disconnect_sounds',
      columns: ['sounded_at'],
      where: 'user_id = ?',
      whereArgs: [userId],
    );
    return rows.isEmpty
        ? null
        : DateTime.fromMicrosecondsSinceEpoch(
            rows.single['sounded_at']! as int,
            isUtc: true,
          );
  }

  /// Records that a disconnect alert for userId sounded at [at]. Keeps the
  /// later time, so one recorded out of order never moves it back, unless
  /// the stored time is more than [disconnectResoundAfter] after [at]: that
  /// one was recorded while the phone's clock was ahead, and keeping it would
  /// hold on to a time that never comes. (INSERT OR REPLACE rather than an
  /// upsert, which older Android SQLite lacks.)
  Future<void> recordDisconnectSound(String userId, DateTime at) {
    final t = at.microsecondsSinceEpoch;
    return _db.rawInsert(
      'INSERT OR REPLACE INTO disconnect_sounds (user_id, sounded_at) '
      'SELECT ?, CASE WHEN prev > ? THEN ? ELSE max(?, prev) END '
      'FROM (SELECT coalesce((SELECT sounded_at FROM disconnect_sounds '
      'WHERE user_id = ?), 0) AS prev)',
      [userId, t + disconnectResoundAfter.inMicroseconds, t, t, userId],
    );
  }

  /// userId's most recently received alerts, newest first.
  Future<List<Alert>> recent(String userId, {int limit = 100}) async {
    final rows = await _db.query(
      'alerts',
      columns: ['alert'],
      where: 'user_id = ?',
      whereArgs: [userId],
      orderBy: 'received_at DESC',
      limit: limit,
    );
    return [for (final r in rows) Alert.fromBuffer(r['alert']! as List<int>)];
  }

  Future<Alert?> byId(String userId, String alertId) async {
    final rows = await _db.query(
      'alerts',
      columns: ['alert'],
      where: 'user_id = ? AND alert_id = ?',
      whereArgs: [userId, alertId],
    );
    return rows.isEmpty
        ? null
        : Alert.fromBuffer(rows.single['alert']! as List<int>);
  }

  /// userId's receipts not yet reported, oldest first.
  @override
  Future<List<PendingReceipt>> pendingReceipts(
    String userId, {
    int limit = 100,
  }) async {
    final rows = await _db.query(
      'alerts',
      columns: ['alert_id', 'received_at', 'delivery'],
      where: 'user_id = ? AND reported = ?',
      whereArgs: [userId, _pending],
      orderBy: 'received_at',
      limit: limit,
    );
    return [
      for (final r in rows)
        (
          alertId: r['alert_id']! as String,
          receivedAt: DateTime.fromMicrosecondsSinceEpoch(
            r['received_at']! as int,
            isUtc: true,
          ),
          delivery: Delivery.values.byName(r['delivery']! as String),
        ),
    ];
  }

  /// Marks receipts the backend accepted.
  @override
  Future<void> markReported(String userId, Iterable<String> alertIds) =>
      _mark(userId, alertIds, _reported);

  /// Marks receipts the backend refused for good, so they stop blocking the
  /// ones after them.
  @override
  Future<void> markRejected(String userId, Iterable<String> alertIds) =>
      _mark(userId, alertIds, _rejected);

  Future<void> _mark(
    String userId,
    Iterable<String> alertIds,
    int state,
  ) async {
    final ids = alertIds.toList();
    if (ids.isEmpty) return;
    await _db.update(
      'alerts',
      {'reported': state},
      where:
          'user_id = ? AND alert_id IN (${List.filled(ids.length, '?').join(',')})',
      whereArgs: [userId, ...ids],
    );
  }

  /// Closes the connection. Only for tests: the app and the background
  /// handler share it, so closing it in either breaks the other.
  Future<void> close() => _db.close();
}
