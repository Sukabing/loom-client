package dev.loom.chat

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

@Suppress("UNUSED_PARAMETER")
internal object LoomPushSdk {
    val provider: String? = null
    fun register(context: Context): Boolean = false
    fun token(context: Context): String? = null
    fun unregister(context: Context) = Unit
}

class LoomXiaomiReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) = Unit
}
