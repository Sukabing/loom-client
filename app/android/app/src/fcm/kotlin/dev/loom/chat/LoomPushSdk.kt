package dev.loom.chat

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import com.google.firebase.FirebaseApp
import com.google.firebase.messaging.FirebaseMessaging

internal object LoomPushSdk {
    const val provider = "fcm"
    private var currentToken: String? = null
    private var generation = 0

    fun register(context: Context): Boolean {
        if (FirebaseApp.getApps(context).isEmpty() && FirebaseApp.initializeApp(context) == null) {
            return false
        }
        val request = ++generation
        val messaging = FirebaseMessaging.getInstance()
        messaging.isAutoInitEnabled = true
        messaging.token.addOnSuccessListener { token ->
            if (generation == request) currentToken = token
        }
        return true
    }

    @Suppress("UNUSED_PARAMETER")
    fun token(context: Context): String? = currentToken

    fun unregister(context: Context) {
        generation++
        currentToken = null
        if (FirebaseApp.getApps(context).isEmpty()) return
        val messaging = FirebaseMessaging.getInstance()
        messaging.isAutoInitEnabled = false
        messaging.deleteToken()
    }
}

// The shared manifest disables this receiver in FCM builds.
class LoomXiaomiReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) = Unit
}
