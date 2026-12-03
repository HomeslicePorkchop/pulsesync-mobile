import 'package:path/path.dart' as p;
import 'package:pulsesync_schemas/pulsesync_schemas.dart';
import 'package:sqflite/sqflite.dart';

import 'alert_push.dart';
import 'receipt_reporter.dart';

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
        version: 1,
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
        },
      ),
    );
    return AlertStore._(db);
  }

  /// Drops alerts received more than [alertRetention] ago, by the phone's
  /// clock. The app calls it at start; the background handler doesn't, to
  /// keep work off the path to showing an alert.
  Future<void> prune({DateTime Function() now = DateTime.now}) => _db.delete(
    'alerts',
    where: 'received_at < ?',
    whereArgs: [now().subtract(alertRetention).microsecondsSinceEpoch],
  );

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
    return [for (final r in rows) _decode(r)];
  }

  Future<Alert?> byId(String userId, String alertId) async {
    final rows = await _db.query(
      'alerts',
      columns: ['alert'],
      where: 'user_id = ? AND alert_id = ?',
      whereArgs: [userId, alertId],
    );
    return rows.isEmpty ? null : _decode(rows.single);
  }

  /// A saved alert, cut to a push's fields: builds before #10 saved whatever
  /// the push carried, patient and reading included.
  static Alert _decode(Map<String, Object?> row) =>
      pushFields(Alert.fromBuffer(row['alert']! as List<int>));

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
