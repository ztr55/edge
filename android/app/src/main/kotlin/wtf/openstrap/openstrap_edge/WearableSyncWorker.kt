package wtf.openstrap.openstrap_edge

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * One wake waiting for Dart. [begin] arms it, [take] hands it to Dart exactly
 * once, [finish] releases the worker. Dart PULLS the wake: a call into an
 * engine that is still starting would get lost before its handler exists.
 */
internal class PendingWake {
    private var latch: CountDownLatch? = null
    private var taken = false

    @Synchronized
    fun begin(): CountDownLatch {
        taken = false
        return CountDownLatch(1).also { latch = it }
    }

    @Synchronized
    fun take(): Boolean {
        if (latch == null || taken) return false
        taken = true
        return true
    }

    @Synchronized
    fun finish() {
        latch?.countDown()
        latch = null
    }
}

/**
 * Hourly sync of a ring or watch on an install without a band. WorkManager
 * keeps the schedule across process death and reboot; no foreground service and
 * no standing connection, because the device buffers its own history.
 *
 * Runs in the app's ONE FlutterEngine ([EdgeApplication.ensureEngine]), never
 * in a second isolate: an earlier Dart-side WorkManager sync did that and
 * collided with the app's database access (see main.dart). Whether a sync is
 * due is decided in Dart (lib/sync/wearable_sync.dart).
 */
class WearableSyncWorker(ctx: Context, params: WorkerParameters) : Worker(ctx, params) {
    companion object {
        private const val TAG = "WearableSyncWorker"
        private const val WORK_NAME = "edge_wearable_sync"
        private const val CHANNEL = "openstrap/wearable_sync"

        /** WorkManager stops a worker after 10 minutes. */
        private const val MAX_WAIT_MIN = 9L

        private val wake = PendingWake()

        fun register(engine: FlutterEngine, app: Context) {
            MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
                .setMethodCallHandler { call, result ->
                    when (call.method) {
                        "schedule" -> {
                            schedule(app)
                            result.success(null)
                        }
                        "cancel" -> {
                            WorkManager.getInstance(app).cancelUniqueWork(WORK_NAME)
                            result.success(null)
                        }
                        "takeWake" -> result.success(wake.take())
                        "wakeDone" -> {
                            wake.finish()
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                }
        }

        /** Idempotent: KEEP leaves a running schedule alone. */
        private fun schedule(app: Context) {
            WorkManager.getInstance(app).enqueueUniquePeriodicWork(
                WORK_NAME,
                ExistingPeriodicWorkPolicy.KEEP,
                PeriodicWorkRequestBuilder<WearableSyncWorker>(1, TimeUnit.HOURS).build(),
            )
        }
    }

    override fun doWork(): Result {
        val latch = wake.begin()
        Handler(Looper.getMainLooper()).post {
            try {
                val cache = FlutterEngineCache.getInstance()
                val running = cache.get(EdgeApplication.ENGINE_ID)
                if (running == null) {
                    // A cold start takes the wake itself, from main().
                    EdgeApplication.ensureEngine(applicationContext)
                } else {
                    MethodChannel(running.dartExecutor.binaryMessenger, CHANNEL)
                        .invokeMethod("wake", null)
                }
            } catch (e: Exception) {
                Log.w(TAG, "wake failed: $e")
                wake.finish()
            }
        }
        if (!latch.await(MAX_WAIT_MIN, TimeUnit.MINUTES)) {
            Log.w(TAG, "Dart did not finish within $MAX_WAIT_MIN min")
            wake.finish()
        }
        // Never retry(): the next hour is the retry, the device keeps its data.
        return Result.success()
    }

    override fun onStopped() = wake.finish()
}
