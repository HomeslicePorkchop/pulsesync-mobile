package com.pulsesync.pulsesync_mobile

import android.app.KeyguardManager
import android.content.ActivityNotFoundException
import android.content.Intent
import android.os.Bundle
import android.provider.Settings
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        // The screens show patient data: keep it out of screenshots, screen
        // recordings and the recent-apps preview. Before super, so the first
        // frame is covered too.
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        super.onCreate(savedInstanceState)
    }

    // The app requires a secure screen lock (#10); lib/device_lock.dart.
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.pulsesync.pulsesync_mobile/device_lock",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "isDeviceSecure" ->
                    result.success(getSystemService(KeyguardManager::class.java).isDeviceSecure)
                "openSecuritySettings" ->
                    try {
                        startActivity(Intent(Settings.ACTION_SECURITY_SETTINGS))
                        result.success(null)
                    } catch (notFound: ActivityNotFoundException) {
                        // Some builds lack the security page: Settings' top
                        // level, then.
                        try {
                            startActivity(Intent(Settings.ACTION_SETTINGS))
                            result.success(null)
                        } catch (e: ActivityNotFoundException) {
                            result.error("no_settings", e.message, null)
                        }
                    }
                else -> result.notImplemented()
            }
        }
    }
}
