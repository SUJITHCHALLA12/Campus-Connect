package com.sujithchalla.campusconnect

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Foreground service that keeps Campus Connect reachable while
 * the app is backgrounded or the screen is off (v0.13).
 *
 * The service itself does no Bluetooth work. Its job is to hold
 * the app process at foreground priority — with a persistent
 * notification, as Android requires — so the single Flutter
 * engine (BLE advertising + scanning + links, repository,
 * reconnect sweep) keeps running instead of being frozen or
 * killed when the user leaves the app. The declared type is
 * `connectedDevice`: the service exists to maintain Bluetooth
 * connections, which is exactly that type's purpose.
 *
 * START_STICKY: if the system kills the process under memory
 * pressure it restarts the service, and [BackgroundEngine]
 * revives the Dart side headlessly. A user toggle-off stops the
 * service explicitly (see BackgroundBridge "stopService").
 */
class BackgroundService : Service() {

    companion object {
        const val SERVICE_CHANNEL_ID = "campus_connect_background"
        const val MESSAGE_CHANNEL_ID = "campus_connect_messages"
        private const val SERVICE_NOTIFICATION_ID = 4201
        private const val ACTION_STOP =
            "com.sujithchalla.campusconnect.action.STOP_BACKGROUND"

        /** True while the service is in the foreground state. */
        @Volatile
        var isRunning: Boolean = false
            private set

        fun start(context: Context) {
            val intent = Intent(context, BackgroundService::class.java)
            // Framework equivalent of ContextCompat
            // .startForegroundService — this codebase stays
            // androidx-free in its hand-written Kotlin.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun stop(context: Context) {
            val intent = Intent(context, BackgroundService::class.java)
                .setAction(ACTION_STOP)
            // startService on a running service delivers the stop
            // action; on a stopped one it briefly creates it, which
            // then stops itself — harmless either way.
            try {
                context.startService(intent)
            } catch (e: Exception) {
                // Background start restrictions can refuse this on
                // some OEM builds; stopService is the fallback.
                context.stopService(
                    Intent(context, BackgroundService::class.java)
                )
            }
        }

        /** Creates both notification channels (idempotent). */
        fun ensureChannels(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val manager = context.getSystemService(
                NotificationManager::class.java
            ) ?: return
            if (manager.getNotificationChannel(SERVICE_CHANNEL_ID) ==
                null
            ) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        SERVICE_CHANNEL_ID,
                        "Background mode",
                        NotificationManager.IMPORTANCE_LOW,
                    ).apply {
                        description =
                            "Shown while Campus Connect stays " +
                            "reachable in the background"
                    }
                )
            }
            if (manager.getNotificationChannel(MESSAGE_CHANNEL_ID) ==
                null
            ) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        MESSAGE_CHANNEL_ID,
                        "Messages",
                        NotificationManager.IMPORTANCE_HIGH,
                    ).apply {
                        description =
                            "New nearby messages received in the " +
                            "background"
                    }
                )
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(
        intent: Intent?,
        flags: Int,
        startId: Int,
    ): Int {
        if (intent?.action == ACTION_STOP) {
            @Suppress("DEPRECATION")
            stopForeground(true)
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            startForegroundWithNotification()
        } catch (e: Exception) {
            // On Android 14+ a connectedDevice foreground service
            // throws SecurityException if Bluetooth runtime permissions
            // were revoked, and Android 12+ can throw
            // ForegroundServiceStartNotAllowedException. Never crash
            // the app process over a background-service start failure.
            android.util.Log.w(
                "CampusConnect",
                "Failed to promote background service to foreground",
                e,
            )
            isRunning = false
            stopSelf()
            return START_NOT_STICKY
        }
        isRunning = true
        // Revive the Dart side if the process was restarted
        // without it (boot, sticky restart). No-op when the UI's
        // engine is already cached.
        BackgroundEngine.ensureRunning(applicationContext)
        return START_STICKY
    }

    override fun onDestroy() {
        isRunning = false
        super.onDestroy()
    }

    private fun startForegroundWithNotification() {
        ensureChannels(this)
        val launchIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingIntent = PendingIntent.getActivity(
            this,
            0,
            launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or
                PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, SERVICE_CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val notification = builder
            .setContentTitle("Campus Connect is on in the background")
            .setContentText(
                "Nearby chats keep working while your screen is off."
            )
            .setSmallIcon(applicationInfo.icon)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >=
            Build.VERSION_CODES.UPSIDE_DOWN_CAKE
        ) {
            startForeground(
                SERVICE_NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE,
            )
        } else {
            startForeground(SERVICE_NOTIFICATION_ID, notification)
        }
    }
}
