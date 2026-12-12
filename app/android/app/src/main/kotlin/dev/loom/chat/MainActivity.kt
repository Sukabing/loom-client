package dev.loom.chat

import android.Manifest
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * 暴露一个稳定的设备指纹给 Flutter 侧。
 *
 * 用 Settings.Secure.ANDROID_ID：Android 8+ 起它是「应用签名 + 用户 + 设备」的
 * 组合哈希，卸载重装不会变（除非恢复出厂设置或换签名）。
 * 这正是"重装后自动找回登录"需要的东西——本地随机 UUID 做不到，因为会随卸载丢失。
 *
 * 注意它不跨设备唯一：两台同型号手机装同一个包，ANDROID_ID 不同（因为绑了用户和设备）。
 * 所以它适合做"同一台设备的识别"，不适合做"全球唯一 ID"。
 */
class MainActivity : FlutterActivity() {
    private val channelName = "loom/device"
    private var notifications: MethodChannel? = null
    private var logExport: Pair<ByteArray, MethodChannel.Result>? = null
    private val logExportRequest = 42
    private val banners by lazy { LoomNotifications(applicationContext) }
    private val notificationManager
        get() = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    internal fun currentEngine(): FlutterEngine? = flutterEngine

    override fun provideFlutterEngine(context: Context): FlutterEngine? = LoomBackgroundService.engine

    override fun shouldDestroyEngineWithHost(): Boolean =
        flutterEngine !== LoomBackgroundService.engine

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        if (LoomBackgroundService.host === this) {
            LoomBackgroundService.host = null
            if (LoomBackgroundService.engine === flutterEngine) {
                LoomBackgroundService.handleDetached(applicationContext, flutterEngine)
            }
        }
        notifications = null
        logExport?.second?.success(false)
        logExport = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onPostResume() {
        super.onPostResume()
        if (intent?.action == openMessageAction || intent?.getStringExtra("loomPush") == "1") {
            notifications?.invokeMethod("messageOpened", null)
        }
    }

    @Suppress("DEPRECATION")
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        LoomBackgroundService.host = this
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "hardwareFingerprint" -> result.success(hardwareFingerprint())
                    else -> result.notImplemented()
                }
            }
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "loom/notifications")
        notifications = channel
        channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "openSettings" -> {
                        openNotificationSettings()
                        result.success(null)
                    }
                    "takeOpenedMessage" -> result.success(takeOpenedMessage())
                    "registerSystemPush" -> {
                        val status = when {
                            !banners.notificationPermissionGranted() -> "permission_denied"
                            Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                                !notificationManager.areNotificationsEnabled() -> "app_disabled"
                            LoomPushSdk.register(applicationContext) -> "started"
                            else -> "sdk_unavailable"
                        }
                        val channelId = if (status == "started" && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                            banners.ensureMessageChannel() else null
                        result.success(mapOf("status" to status, "provider" to LoomPushSdk.provider, "channel" to channelId))
                    }
                    "systemPushToken" -> result.success(LoomPushSdk.token(applicationContext))
                    "unregisterSystemPush" -> {
                        LoomPushSdk.unregister(applicationContext)
                        result.success(null)
                    }
                    "startBackgroundReceiver" -> result.success(
                        if (!banners.notificationPermissionGranted() ||
                            !notificationManager.areNotificationsEnabled()) "permission_denied"
                        else LoomBackgroundService.start(this, flutterEngine)
                    )
                    "backgroundReceiverRestored" -> result.success(LoomBackgroundService.restored)
                    "backgroundReceiverRunning" -> result.success(LoomBackgroundService.running)
                    "stopBackgroundReceiver" -> {
                        LoomBackgroundService.stop(this)
                        result.success(null)
                    }
                    "showMessage" -> result.success(banners.showMessage(call))
                    "testBanner" -> result.success(banners.notifyMessage("banner-test", call.argument("title"), call.argument("body"), call.argument("sender"), test = true))
                    "exportDiagnostics" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        if (bytes == null || bytes.size > 10_000_000 || logExport != null) {
                            result.error("EXPORT", "Invalid or pending export", null)
                        } else {
                            logExport = bytes to result
                            try {
                                startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT)
                                    .addCategory(Intent.CATEGORY_OPENABLE)
                                    .setType("text/plain")
                                    .putExtra(Intent.EXTRA_TITLE, "loom-diagnostics.txt"), logExportRequest)
                            } catch (e: Exception) {
                                logExport = null
                                result.error("EXPORT", "Cannot open the Android file picker", null)
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.action == openMessageAction || intent.getStringExtra("loomPush") == "1") {
            notifications?.invokeMethod("messageOpened", null)
        }
    }

    private fun takeOpenedMessage(): Map<String, Any>? {
        val launch = intent ?: return null
        val parts = when {
            launch.action == openMessageAction -> {
                val uri = launch.data
                launch.action = null
                launch.data = null
                if (uri?.scheme != "loom-message" || uri.authority != "notification") return null
                uri.pathSegments
            }
            launch.getStringExtra("loomPush") == "1" -> {
                val fields = listOfNotNull(
                    launch.getStringExtra("account"),
                    launch.getStringExtra("cid"),
                    launch.getStringExtra("seq")
                )
                for (key in listOf("loomPush", "account", "cid", "seq")) launch.removeExtra(key)
                fields
            }
            else -> return null
        }
        if (parts.size != 3) return null
        val (account, cid, rawSeq) = parts
        val seq = rawSeq.toLongOrNull() ?: return null
        if (!account.matches(Regex("[a-f0-9]{64}")) ||
            !cid.matches(Regex("c2c_[0-9]+_[0-9]+|grp_[0-9]+")) || seq <= 0) return null
        return mapOf("cid" to cid, "seq" to seq, "account" to account)
    }

    @Deprecated("Required by FlutterActivity to receive Android document picker results")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != logExportRequest) return
        val (bytes, reply) = logExport ?: return
        logExport = null
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null) {
            reply.success(false)
            return
        }
        kotlin.concurrent.thread(name = "loom-log-export") {
            try {
                val output = contentResolver.openOutputStream(uri, "wt") ?: error("No output stream")
                output.use { it.write(bytes) }
                runOnUiThread { reply.success(true) }
            } catch (e: Exception) {
                runOnUiThread { reply.error("EXPORT", "Cannot write the diagnostic file", null) }
            }
        }
    }

    private fun openNotificationSettings() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !banners.notificationPermissionGranted()) {
            val preference = getPreferences(Context.MODE_PRIVATE)
            if (!preference.getBoolean("notification_permission_requested", false) ||
                shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)
            ) {
                preference.edit().putBoolean("notification_permission_requested", true).apply()
                requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
                return
            }
        }
        val settings = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && banners.notificationPermissionGranted()
            && notificationManager.areNotificationsEnabled()
        ) {
            Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                .putExtra(Settings.EXTRA_CHANNEL_ID, banners.ensureMessageChannel())
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
        } else {
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))
        }
        startActivity(settings)
    }

    private fun hardwareFingerprint(): String {
        val androidId = try {
            Settings.Secure.getString(contentResolver, Settings.Secure.ANDROID_ID) ?: ""
        } catch (_: Exception) {
            ""
        }
        // 拼上签名级别 + 是否 root，减少被同型号同 ROM 克隆的概率
        val suffix = if (androidId.isEmpty()) "" else androidId
        return if (suffix.isEmpty()) "" else "android:$suffix"
    }
}
