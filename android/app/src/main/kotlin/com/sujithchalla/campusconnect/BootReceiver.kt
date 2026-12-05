package com.sujithchalla.campusconnect

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import java.io.File

/**
 * Restarts background operation after a device reboot (v0.13)
 * when — and only when — the user had background mode enabled.
 *
 * The enabled flag lives in Dart's SharedPreferences, which on
 * Android is the `FlutterSharedPreferences` XML file with every
 * key prefixed `flutter.`. There is no supported native API for
 * reading another component's preferences before the engine
 * exists, so this reads the file directly and looks for the one
 * boolean. If the file is missing or unreadable the answer is
 * "not enabled" — background mode never starts uninvited.
 *
 * Starting a foreground service from a BOOT_COMPLETED receiver
 * is one of Android's explicit exemptions from the background
 * FGS-start restrictions (Android 12+). OEM autostart managers
 * (MIUI especially) can still block it; the app surfaces that
 * honestly in its background settings instead of pretending.
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != "android.intent.action.QUICKBOOT_POWERON"
        ) {
            return
        }
        if (!backgroundModeEnabled(context)) return
        try {
            BackgroundService.start(context.applicationContext)
        } catch (e: Exception) {
            // Blocked (OEM autostart, policy): the next manual
            // app open re-starts the service from the Dart side,
            // which also self-heals this state.
            android.util.Log.w(
                "CampusConnect",
                "Boot start of background service refused",
                e,
            )
        }
    }

    private fun backgroundModeEnabled(context: Context): Boolean {
        val prefsFile = File(
            context.filesDir.parentFile,
            "shared_prefs/FlutterSharedPreferences.xml",
        )
        if (!prefsFile.exists()) return false
        val text = try {
            prefsFile.readText()
        } catch (e: Exception) {
            return false
        }
        return text.contains(
            "name=\"flutter.background_mode_enabled\" value=\"true\""
        )
    }
}
