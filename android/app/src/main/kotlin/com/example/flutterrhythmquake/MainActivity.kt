package com.example.flutterrhythmquake

import android.content.Intent
import android.app.ActivityManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.util.Log
import android.provider.Settings
import android.view.WindowInsets
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var externalSubtitles: ExternalSubtitleWindow? = null
    private var mobileEewCard: MobileEewCardWindow? = null

    private companion object {
        const val SYSTEM_SETTINGS_CHANNEL = "flutterrhythmquake/system_settings"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        externalSubtitles = ExternalSubtitleWindow(this, flutterEngine.dartExecutor.binaryMessenger)
        mobileEewCard = MobileEewCardWindow(this, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SYSTEM_SETTINGS_CHANNEL,
        ).setMethodCallHandler { call, result ->
            try {
                if (call.method == "setExcludeFromRecents") {
                    val exclude = call.argument<Boolean>("exclude") ?: false
                    result.success(applyExcludeFromRecents(exclude))
                    return@setMethodCallHandler
                }
                if (call.method == "getBackgroundPowerStatus") {
                    val power = getSystemService(POWER_SERVICE) as PowerManager
                    val activity = getSystemService(ACTIVITY_SERVICE) as ActivityManager
                    result.success(mapOf(
                        "batteryOptimizationExempt" to (
                            Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
                                power.isIgnoringBatteryOptimizations(packageName)
                        ),
                        "powerSaveMode" to power.isPowerSaveMode,
                        "backgroundRestricted" to if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P)
                            activity.isBackgroundRestricted else null,
                    ))
                    return@setMethodCallHandler
                }
                val intent = when (call.method) {
                    "openNotificationSettings" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                            putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                        }
                    } else {
                        appDetailsIntent()
                    }
                    "openBatteryOptimizationSettings" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                    } else {
                        appDetailsIntent()
                    }
                    "openAppSettings" -> appDetailsIntent()
                    else -> {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                }
                startActivity(intent)
                result.success(true)
            } catch (error: Exception) {
                result.error("SYSTEM_SETTINGS_FAILED", error.message, null)
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        mobileEewCard?.dispose()
        mobileEewCard = null
        externalSubtitles?.dispose()
        externalSubtitles = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun appDetailsIntent() = Intent(
        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
        Uri.parse("package:$packageName"),
    )

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        applySavedExcludeFromRecents()
    }

    override fun onResume() {
        super.onResume()
        applySavedExcludeFromRecents()
    }

    override fun onPostResume() {
        super.onPostResume()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.insetsController?.hide(WindowInsets.Type.statusBars())
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN)
        }
        mobileEewCard?.setActivityResumed(true)
    }

    override fun onPause() {
        mobileEewCard?.setActivityResumed(false)
        super.onPause()
    }

    private external fun nativeExcludeFromRecents(enabled: Boolean, hide: Boolean): Boolean

    private fun applySavedExcludeFromRecents() {
        try {
            val prefs = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
            val enabled = prefs.getBoolean("flutter.background_enabled", false)
            val hide = prefs.getBoolean("flutter.background_hide_from_recents", false)
            System.loadLibrary("rq_station_core")
            applyExcludeFromRecents(nativeExcludeFromRecents(enabled, hide))
        } catch (error: LinkageError) {
            Log.e("RhythmQuake", "Rust recents policy unavailable", error)
        } catch (_: Exception) {
        }
    }

    private fun applyExcludeFromRecents(exclude: Boolean): Boolean {
        return try {
            val activityManager = getSystemService(ACTIVITY_SERVICE) as ActivityManager
            for (task in activityManager.appTasks) {
                task.setExcludeFromRecents(exclude)
            }
            true
        } catch (_: Exception) {
            false
        }
    }
}
