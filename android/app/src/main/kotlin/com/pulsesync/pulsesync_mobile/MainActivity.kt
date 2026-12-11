package com.pulsesync.pulsesync_mobile

import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        // The screens show patient data: keep it out of screenshots, screen
        // recordings and the recent-apps preview. Before super, so the first
        // frame is covered too. Debug builds turn it off (R.bool.flag_secure
        // in src/debug) so demos can be recorded; profile and release keep it.
        if (resources.getBoolean(R.bool.flag_secure)) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
        super.onCreate(savedInstanceState)
    }
}
