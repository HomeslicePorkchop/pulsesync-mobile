import 'dart:async';

import 'package:pulsesync_mobile/device_lock.dart';

class FakeDeviceLock implements DeviceLock {
  bool secure = true;

  /// When set, isSecure fails with it, like a missing platform channel.
  Object? error;
  int settingsOpened = 0;

  /// When set, isSecure waits for it, like a slow platform channel.
  Completer<void>? checking;

  @override
  Future<bool> isSecure() async {
    await checking?.future;
    if (error case final e?) throw e;
    return secure;
  }

  @override
  Future<void> openSettings() async => settingsOpened++;
}
