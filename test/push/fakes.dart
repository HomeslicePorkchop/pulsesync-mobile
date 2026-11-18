import 'dart:async';

import 'package:pulsesync_mobile/push/token_cleanup.dart';
import 'package:pulsesync_mobile/push/token_registrar.dart';

class FakePushTokens implements PushTokens {
  bool allowed = true;
  String? token = 'fcm-1';
  int deletes = 0;
  int gets = 0;
  final refreshes = StreamController<String>.broadcast();

  /// When set, requestPermission waits for it, like an open dialog.
  Completer<void>? permissionDialog;

  /// When set, deleteToken waits for it, like a dead network.
  Completer<void>? deleting;

  /// When set, getToken waits for it, like FCM minting a token slowly.
  Completer<void>? fetching;

  /// Whether getToken also notes in [log] when it has finished.
  bool logFetches = false;

  /// When set, deleteToken notes here when it has finished.
  List<String>? log;

  /// When set, deleteToken fails with it, like no network.
  Object? deleteError;

  /// Per-call outcomes, used up in order before [deleteError]: an error to
  /// fail with, or null to succeed.
  final deleteOutcomes = <Object?>[];

  @override
  Future<bool> requestPermission() async {
    await permissionDialog?.future;
    return allowed;
  }

  @override
  Future<String?> getToken() async {
    gets++;
    await fetching?.future;
    if (logFetches) log?.add('getToken done');
    return token;
  }

  /// [refreshes], through a controller of its own per listener: cancelling
  /// a plain subscription returns a root-zone future, which never completes
  /// in testWidgets' fake time, but onCancel's completes in the caller's.
  /// The extra controller delays each refresh by one more microtask.
  @override
  Stream<String> get onTokenRefresh {
    StreamSubscription<String>? forward;
    late final StreamController<String> controller;
    controller = StreamController(
      onListen: () => forward = refreshes.stream.listen(controller.add),
      onCancel: () async => unawaited(forward?.cancel()),
    );
    return controller.stream;
  }

  @override
  Future<void> deleteToken() async {
    deletes++;
    final outcome = deleteOutcomes.isEmpty
        ? deleteError
        : deleteOutcomes.removeAt(0);
    await deleting?.future;
    if (outcome case final e?) throw e;
    log?.add('deleteToken done');
  }
}

class FakePendingDelete implements PendingDelete {
  bool pending = false;

  /// Every write, in order.
  final writes = <String>[];

  @override
  Future<bool> isPending() async => pending;

  @override
  Future<void> mark() async {
    writes.add('mark');
    pending = true;
  }

  @override
  Future<void> clear() async {
    writes.add('clear');
    pending = false;
  }
}
