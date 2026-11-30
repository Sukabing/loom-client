package dev.loom.chat

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Person
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build

internal const val openMessageAction = "dev.loom.chat.OPEN_MESSAGE"

internal class LoomNotifications(private val context: Context) {
    private val messageChannel = "loom_message_banners"
    private val notificationManager =
        context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    fun notificationPermissionGranted(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    fun showMessage(call: io.flutter.plugin.common.MethodCall): Map<String, Any>? {
        val cid = call.argument<String>("cid") ?: return null
        return notifyMessage(
            cid, call.argument("title"), call.argument("body"), call.argument("sender"),
            call.argument<Number>("seq")?.toLong(), call.argument("account")
        )
    }

    @android.annotation.TargetApi(Build.VERSION_CODES.O)
    fun ensureMessageChannel(): String {
        if (notificationManager.getNotificationChannel(messageChannel) != null) return messageChannel

        // 已创建频道的重要性不能修改。升级时保留用户在旧频道上选定的设置。
        val previous = notificationManager.getNotificationChannel("loom_messages")
        val preservePrevious = previous != null && (
            previous.importance != NotificationManager.IMPORTANCE_DEFAULT ||
                previous.sound == null ||
                (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && previous.hasUserSetImportance())
            )
        if (preservePrevious) return previous.id

        notificationManager.createNotificationChannel(
            NotificationChannel(messageChannel, "消息横幅", NotificationManager.IMPORTANCE_HIGH)
                .apply {
                    description = "私聊和群聊的新消息提醒"
                    setSound(
                        RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION),
                        AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_NOTIFICATION).build()
                    )
                }
        )
        return messageChannel
    }

    @Suppress("DEPRECATION")
    fun notifyMessage(
        cid: String,
        title: String?,
        body: String?,
        sender: String?,
        seq: Long? = null,
        account: String? = null,
        test: Boolean = false
    ): Map<String, Any> {
        if (!notificationPermissionGranted()) return mapOf("status" to "permission_denied")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && !notificationManager.areNotificationsEnabled()) {
            return mapOf("status" to "app_disabled")
        }

        val channel = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) ensureMessageChannel() else null
        val configuredChannel = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && channel != null)
            notificationManager.getNotificationChannel(channel) else null
        val importance = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
            configuredChannel?.importance ?: 0 else 4
        if (importance == 0) return mapOf("status" to "channel_disabled", "importance" to importance)
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && channel != null) {
            Notification.Builder(context, channel)
        } else {
            Notification.Builder(context)
                .setPriority(Notification.PRIORITY_HIGH)
                .setDefaults(Notification.DEFAULT_SOUND)
        }
        val target = if (!test && seq != null && seq > 0 && account != null) {
            Uri.Builder().scheme("loom-message").authority("notification")
                .appendPath(account).appendPath(cid).appendPath(seq.toString()).build()
        } else null
        val launch = if (target == null) context.packageManager.getLaunchIntentForPackage(context.packageName)
            ?: return mapOf("status" to "launcher_missing")
        else Intent(context, MainActivity::class.java).setAction(openMessageAction).setData(target)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val notificationTag = target?.toString() ?: cid
        val messageIntent = PendingIntent.getActivity(
            context, 0, launch, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        builder.setContentIntent(messageIntent)
        val generic = if (test) "这是一条横幅测试通知" else "你有新消息"
        val preview = body ?: generic
        if (!sender.isNullOrBlank()) {
            val isGroup = cid.startsWith("grp_")
            val timestamp = System.currentTimeMillis()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                val self = Person.Builder().setName("我").build()
                val author = Person.Builder().setName(sender).build()
                val style = Notification.MessagingStyle(self)
                    .setGroupConversation(isGroup)
                    .addMessage(preview, timestamp, author)
                if (isGroup) style.setConversationTitle("群聊")
                builder.setStyle(style)
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                val style = Notification.MessagingStyle("我").addMessage(preview, timestamp, sender)
                if (isGroup) style.setConversationTitle("群聊")
                builder.setStyle(style)
            }
        }
        val publicNotification = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && channel != null)
            Notification.Builder(context, channel) else Notification.Builder(context)
        val publicPreview = publicNotification.setSmallIcon(android.R.drawable.ic_dialog_email)
            .setContentTitle("Loom").setContentText(generic).build()
        builder.setPublicVersion(publicPreview)

        notificationManager.notify(notificationTag, 1, builder.setCategory(Notification.CATEGORY_MESSAGE)
            .setSmallIcon(android.R.drawable.ic_dialog_email)
            .setContentTitle(title ?: "Loom").setContentText(preview)
            .setVisibility(Notification.VISIBILITY_PRIVATE).setAutoCancel(true).build())

        return mapOf(
            "status" to "posted", "importance" to importance,
            "soundConfigured" to (Build.VERSION.SDK_INT < Build.VERSION_CODES.O || configuredChannel?.sound != null),
            "interruptionFilter" to notificationManager.currentInterruptionFilter
        )
    }
}
