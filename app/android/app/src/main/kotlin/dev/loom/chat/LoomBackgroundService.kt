package dev.loom.chat

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/** Keeps the authenticated Flutter engine and its existing WebSocket alive when the UI detaches. */
class LoomBackgroundService : Service() {
    private var activeRequest = 0

    override fun onBind(intent: Intent?): IBinder? = null

    @Suppress("DEPRECATION")
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL, "后台接收服务", NotificationManager.IMPORTANCE_LOW)
            )
            Notification.Builder(this, CHANNEL)
        } else {
            Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
        }
        val launch = Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        startForeground(NOTIFICATION_ID, notification
            .setContentTitle("Loom 后台接收")
            .setContentText("通过 Loom 服务器接收消息")
            .setSmallIcon(android.R.drawable.ic_dialog_email)
            .setOngoing(true)
            .setContentIntent(PendingIntent.getActivity(this, 0, launch, PendingIntent.FLAG_IMMUTABLE))
            .build())
        activeRequest = intent?.getIntExtra("request", 0) ?: request
        if (intent == null && engine == null) {
            try {
                engine = host?.currentEngine()
                if (engine == null) {
                    val context = applicationContext
                    val restoredEngine = FlutterEngine(context)
                    engine = restoredEngine
                    restored = true
                    handleDetached(context, restoredEngine)
                    restoredEngine.dartExecutor.executeDartEntrypoint(
                        DartExecutor.DartEntrypoint.createDefault()
                    )
                }
                Log.i(TAG, "Foreground service restored")
            } catch (error: RuntimeException) {
                Log.w(TAG, "Flutter restart failed: ${error.javaClass.simpleName}")
                releaseEngine()
            }
        }
        running = engine != null && activeRequest == request
        if (!running) {
            stopSelfResult(startId)
            return START_NOT_STICKY
        }
        return START_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        Log.i(TAG, "Task removed; foreground service running=$running")
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        if (activeRequest == request) releaseEngine()
        super.onDestroy()
    }

    companion object {
        private const val TAG = "LoomBackground"
        private const val CHANNEL = "loom_background_receiver"
        private const val NOTIFICATION_ID = 1071
        private var request = 0
        var engine: FlutterEngine? = null
            private set
        var host: MainActivity? = null
        var restored = false
            private set
        var running = false
            private set

        fun start(context: Context, current: FlutterEngine): String {
            if (engine === current) return if (running) "running" else "starting"
            engine = current
            request++
            return try {
                val intent = Intent(context, LoomBackgroundService::class.java).putExtra("request", request)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.startForegroundService(intent)
                else context.startService(intent)
                "starting"
            } catch (error: RuntimeException) {
                engine = null
                Log.w(TAG, "Service launch refused: ${error.javaClass.simpleName}")
                "start_failed"
            }
        }

        fun stop(context: Context) {
            request++
            context.stopService(Intent(context, LoomBackgroundService::class.java))
            releaseEngine()
        }

        private fun releaseEngine() {
            running = false
            restored = false
            val retained = engine
            engine = null
            if (host == null && retained != null) {
                Handler(Looper.getMainLooper()).post { retained.destroy() }
            }
        }

        fun handleDetached(context: Context, retained: FlutterEngine) {
            val messenger = retained.dartExecutor.binaryMessenger
            MethodChannel(messenger, "loom/device").setMethodCallHandler(null)
            val banners = LoomNotifications(context)
            MethodChannel(messenger, "loom/notifications").setMethodCallHandler { call, result ->
                when (call.method) {
                    "showMessage" -> {
                        val response = banners.showMessage(call)
                        Log.i(TAG, "Background notification: ${response?.get("status")}")
                        result.success(response)
                    }
                    "backgroundReceiverRestored" -> result.success(restored)
                    "startBackgroundReceiver" -> result.success(if (running) "running" else "start_failed")
                    "stopBackgroundReceiver" -> {
                        stop(context)
                        result.success(null)
                    }
                    "backgroundReceiverRunning" -> result.success(running)
                    else -> result.notImplemented()
                }
            }
        }
    }
}
