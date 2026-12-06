package com.sujithchalla.campusconnect

import android.content.Context
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugins.GeneratedPluginRegistrant

/**
 * Owns the single Flutter engine shared by the UI and background
 * operation (v0.13).
 *
 * The engine lives in [FlutterEngineCache] under [CACHE_ID]:
 *  - A normal launcher start lets MainActivity create the engine
 *    (it looks the same id up and caches its own engine there).
 *  - [BackgroundService], started at boot or restarted by the
 *    system after the process was killed, calls [ensureRunning]:
 *    with no cached engine it creates one headlessly and runs the
 *    Dart `backgroundMain` entrypoint, which brings up the
 *    database, identity, repository and BLE stack without a UI.
 *    When the user later opens the app, MainActivity attaches to
 *    this same engine and `backgroundMain` notices the view and
 *    runs the app UI on the already-live services.
 *
 * Exactly one engine ever exists per process, so there is exactly
 * one BLE stack and one database connection — the two-engine
 * problem (two GATT stacks fighting over the radio) cannot occur.
 */
object BackgroundEngine {
    const val CACHE_ID = "campus_connect_background_engine"
    private const val ENTRYPOINT = "backgroundMain"

    fun cachedEngine(): FlutterEngine? =
        FlutterEngineCache.getInstance().get(CACHE_ID)

    /**
     * Returns the already-cached engine (if [BackgroundService]
     * started it headlessly or an earlier [MainActivity] left it
     * alive) or creates, caches, and returns a fresh UI engine.
     *
     * Note: [MainActivity] uses `provideFlutterEngine` with this
     * helper instead of `getCachedEngineId()`, because FlutterActivity
     * throws `IllegalStateException` when `getCachedEngineId()` points
     * to a key that is not yet in [FlutterEngineCache].
     */
    fun getOrCreateUiEngine(context: Context): FlutterEngine {
        cachedEngine()?.let { return it }
        val appContext = context.applicationContext
        val engine = FlutterEngine(appContext)
        FlutterEngineCache.getInstance().put(CACHE_ID, engine)
        return engine
    }

    /**
     * Starts the headless Dart engine if none is cached yet.
     * Must be called on the main thread (service / receiver
     * callbacks already are). Failures are swallowed: background
     * operation is best-effort and must never crash the host —
     * the persistent notification still tells the user the mode
     * is on, and the next app open retries via the normal path.
     */
    fun ensureRunning(context: Context) {
        if (cachedEngine() != null) return
        try {
            val appContext = context.applicationContext
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(appContext)
            loader.ensureInitializationComplete(appContext, null)
            val engine = FlutterEngine(appContext)
            GeneratedPluginRegistrant.registerWith(engine)
            BackgroundBridge.register(engine, appContext)
            engine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(
                    loader.findAppBundlePath(),
                    ENTRYPOINT,
                )
            )
            FlutterEngineCache.getInstance().put(CACHE_ID, engine)
        } catch (e: Exception) {
            android.util.Log.e(
                "CampusConnect",
                "Background engine start failed",
                e,
            )
        }
    }
}
