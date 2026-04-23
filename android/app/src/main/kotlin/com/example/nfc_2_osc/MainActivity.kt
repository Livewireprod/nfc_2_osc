package com.example.nfc_2_osc

import android.app.ActivityManager
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "nfc_2_osc/device_control"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getClientLockState" -> result.success(clientLockState())
                    "enableClientLock" -> {
                        runCatching { startLockTask() }
                        result.success(clientLockState())
                    }

                    "disableClientLock" -> {
                        runCatching { stopLockTask() }
                        result.success(clientLockState())
                    }

                    else -> result.notImplemented()
                }
            }
    }

    private fun clientLockState(): Map<String, Any> {
        return mapOf("isLocked" to isClientLockActive())
    }

    @Suppress("DEPRECATION")
    private fun isClientLockActive(): Boolean {
        val activityManager = getSystemService(ACTIVITY_SERVICE) as ActivityManager
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            activityManager.lockTaskModeState != ActivityManager.LOCK_TASK_MODE_NONE
        } else {
            activityManager.isInLockTaskMode
        }
    }
}
