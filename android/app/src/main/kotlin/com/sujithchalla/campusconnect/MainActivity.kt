package com.sujithchalla.campusconnect

import android.content.Context
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var wifiDirectHelper: WifiDirectHelper? = null

    // Background operation (v0.13): the UI shares one cached
    // engine with the background service (see BackgroundEngine).
    // Using provideFlutterEngine (instead of getCachedEngineId)
    // reuses the cached headless engine if one is already running
    // and creates + caches a fresh `main` engine on normal cold
    // launches — getCachedEngineId throws if the cache is empty.
    override fun provideFlutterEngine(context: Context): FlutterEngine =
        BackgroundEngine.getOrCreateUiEngine(context)

    // Closing the UI must not kill the engine: with background
    // mode on, the engine is what keeps chats alive after the
    // user leaves the app.
    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Background-mode bridge (service control, message
        // notifications, battery/autostart settings). Registered
        // here as well as in BackgroundEngine so the channel
        // exists on whichever path created this engine. Guarded
        // for the same reason as Wi-Fi Direct below.
        try {
            BackgroundBridge.register(flutterEngine, applicationContext)
        } catch (e: Exception) {
            android.util.Log.e("CampusConnect", "Background bridge setup failed", e)
        }
        // Raw Wi-Fi Direct fallback for fast file transfer (see
        // WifiDirectHelper.kt). The helper owns the MethodChannel
        // handler; MainActivity only wires it up and disposes it.
        // Guarded: Wi-Fi Direct is a fallback transport — a failure
        // here must never take the app down at launch. If setup
        // fails, the Dart side sees an unavailable channel and file
        // transfer falls back to BLE.
        try {
            val helper = WifiDirectHelper(this)
            val channel = MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                WifiDirectHelper.CHANNEL,
            )
            helper.bind(channel)
            channel.setMethodCallHandler(helper)
            wifiDirectHelper = helper
        } catch (e: Exception) {
            android.util.Log.e("CampusConnect", "Wi-Fi Direct setup failed", e)
            wifiDirectHelper = null
        }
    }

    override fun onDestroy() {
        wifiDirectHelper?.dispose()
        wifiDirectHelper = null
        super.onDestroy()
    }
}
