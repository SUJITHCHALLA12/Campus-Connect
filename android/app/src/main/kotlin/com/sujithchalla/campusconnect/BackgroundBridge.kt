package com.sujithchalla.campusconnect

import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * MethodChannel bridge for background operation (v0.13):
 * foreground-service control, message notifications, and the
 * battery / autostart settings the Dart side surfaces honestly
 * when the platform restricts background work.
 *
 * Hand-written (no plugin), following the WifiDirectHelper
 * pattern. Registered on every engine — the UI engine by
 * MainActivity, the headless background engine by
 * [BackgroundEngine] — because background Dart code needs the
 * same notifications the UI engine would post. All work uses
 * the application context, so re-registering on an engine
 * (e.g. when the UI attaches to the background engine) is a
 * plain handler swap with no state to lose.
 */
class BackgroundBridge private constructor(
    private val appContext: Context,
) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "com.sujithchalla.campusconnect/background"

        fun register(engine: FlutterEngine, context: Context) {
            val bridge = BackgroundBridge(context.applicationContext)
            MethodChannel(
                engine.dartExecutor.binaryMessenger,
                CHANNEL,
            ).setMethodCallHandler(bridge)
        }
    }

    override fun onMethodCall(
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        try {
            when (call.method) {
                "startService" -> {
                    BackgroundService.start(appContext)
                    result.success(true)
                }
                "stopService" -> {
                    BackgroundService.stop(appContext)
                    result.success(true)
                }
                "isServiceRunning" ->
                    result.success(BackgroundService.isRunning)
                "showMessageNotification" -> {
                    val id = call.argument<Int>("id") ?: 0
                    val title = call.argument<String>("title") ?: ""
                    val body = call.argument<String>("body") ?: ""
                    showMessageNotification(id, title, body)
                    result.success(true)
                }
                "isIgnoringBatteryOptimizations" ->
                    result.success(isIgnoringBatteryOptimizations())
                "requestBatteryExemption" ->
                    result.success(requestBatteryExemption())
                "openAutostartSettings" ->
                    result.success(openAutostartSettings())
                "manufacturer" ->
                    result.success(Build.MANUFACTURER ?: "")
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("background_error", e.message, null)
        }
    }

    private fun showMessageNotification(
        id: Int,
        title: String,
        body: String,
    ) {
        BackgroundService.ensureChannels(appContext)
        val manager = appContext.getSystemService(
            NotificationManager::class.java
        ) ?: return
        val launchIntent =
            Intent(appContext, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
        val pendingIntent = PendingIntent.getActivity(
            appContext,
            id,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or
                PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(
                appContext,
                BackgroundService.MESSAGE_CHANNEL_ID,
            )
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(appContext)
        }
        val notification = builder
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setSmallIcon(appContext.applicationInfo.icon)
            .setContentIntent(pendingIntent)
            .setAutoCancel(true)
            .build()
        manager.notify(id, notification)
    }

    private fun isIgnoringBatteryOptimizations(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        val power = appContext.getSystemService(
            PowerManager::class.java
        ) ?: return false
        return power.isIgnoringBatteryOptimizations(
            appContext.packageName
        )
    }

    /**
     * Opens the system dialog asking the user to exempt the app
     * from battery optimization. Returns false when the platform
     * refused to open anything (the Dart side then points the
     * user at the battery settings list instead).
     */
    private fun requestBatteryExemption(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        if (isIgnoringBatteryOptimizations()) return true
        val direct = Intent(
            Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
            Uri.parse("package:${appContext.packageName}"),
        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            appContext.startActivity(direct)
            true
        } catch (e: ActivityNotFoundException) {
            try {
                appContext.startActivity(
                    Intent(
                        Settings
                            .ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
                true
            } catch (e2: ActivityNotFoundException) {
                false
            }
        }
    }

    /**
     * Opens the OEM autostart manager where one exists (MIUI is
     * the one that matters in practice: without autostart,
     * Xiaomi kills background services and blocks boot start).
     * Falls back to the app's system details page. Returns true
     * when a MIUI autostart screen was opened, so the Dart side
     * can word its guidance correctly.
     */
    private fun openAutostartSettings(): Boolean {
        val miui = Intent().setComponent(
            ComponentName(
                "com.miui.securitycenter",
                "com.miui.permcenter.autostart" +
                    ".AutoStartManagementActivity",
            )
        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        try {
            appContext.startActivity(miui)
            return true
        } catch (e: Exception) {
            // Not MIUI (or the component moved) — app details is
            // the closest standard screen.
        }
        return try {
            appContext.startActivity(
                Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:${appContext.packageName}"),
                ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
            false
        } catch (e: Exception) {
            false
        }
    }
}
