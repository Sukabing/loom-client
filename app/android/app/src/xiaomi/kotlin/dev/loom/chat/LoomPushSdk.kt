package dev.loom.chat

import android.content.Context
import android.content.pm.PackageManager
import com.xiaomi.mipush.sdk.MiPushClient
import com.xiaomi.mipush.sdk.PushMessageReceiver

internal object LoomPushSdk {
    val provider: String? = "xiaomi"
    @Suppress("DEPRECATION")
    fun register(context: Context): Boolean {
        val metadata = context.packageManager.getApplicationInfo(
            context.packageName, PackageManager.GET_META_DATA
        ).metaData ?: return false
        val id = metadata.getString("loom.xiaomi.appId") ?: return false
        val key = metadata.getString("loom.xiaomi.appKey") ?: return false
        MiPushClient.registerPush(context, id.removePrefix("literal:"), key.removePrefix("literal:"))
        return true
    }

    fun token(context: Context): String? = MiPushClient.getRegId(context)?.takeIf { it.isNotBlank() }

    fun unregister(context: Context) {
        MiPushClient.clearNotification(context)
        MiPushClient.unregisterPush(context)
    }
}

// Required by the AAR to route registration, arrival and click broadcasts.
// Notification display and tap routing use the vendor notification channel.
class LoomXiaomiReceiver : PushMessageReceiver()
