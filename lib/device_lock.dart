import 'package:flutter/services.dart';

/// Whether the phone has a secure screen lock: a PIN, pattern or password.
/// The app requires one (#10). Without it, anyone holding the phone can open
/// the app's patients and alerts, and a notification's private visibility
/// hides nothing.
abstract class DeviceLock {
  Future<bool> isSecure();

  /// Opens Android's security settings, where the user sets a screen lock.
  Future<void> openSettings();
}

/// [DeviceLock] through MainActivity's channel (KeyguardManager).
class PlatformDeviceLock implements DeviceLock {
  const PlatformDeviceLock();

  static const _channel = MethodChannel(
    'com.pulsesync.pulsesync_mobile/device_lock',
  );

  @override
  Future<bool> isSecure() async =>
      await _channel.invokeMethod<bool>('isDeviceSecure') ?? false;

  @override
  Future<void> openSettings() =>
      _channel.invokeMethod<void>('openSecuritySettings');
}
