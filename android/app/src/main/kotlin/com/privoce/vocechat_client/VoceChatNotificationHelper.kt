package com.privoce.vocechatclient

import android.Manifest
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.os.Build
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import java.util.concurrent.atomic.AtomicInteger

object VoceChatNotificationHelper {
    private const val TAG = "VoceChatNotification"

    const val CHANNEL_ID = "vocechat_messages"
    const val SERVICE_CHANNEL_ID = "vocechat_service"
    const val SERVICE_NOTIFICATION_ID = 10001
    const val EXTRA_LOCAL_NOTIFICATION = "vocechat_from_local_notification"

    private const val MID_DEDUP_TTL_MS = 30_000L
    private const val FINGERPRINT_DEDUP_TTL_MS = 10_000L
    private val VIBRATION_PATTERN = longArrayOf(0L, 250L, 150L, 250L)

    private val DATA_KEYS = listOf(
        "vocechat_server_id",
        "vocechat_from_uid",
        "vocechat_to_uid",
        "vocechat_to_gid",
        "vocechat_mid"
    )

    private val nextNotificationId = AtomicInteger(20000)
    private val dedupLock = Any()
    private val recentNotifications = LinkedHashMap<String, Long>()

    fun ensureNotificationChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return
        }

        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        val soundUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
        val audioAttributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_NOTIFICATION_COMMUNICATION_INSTANT)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()

        val channel = NotificationChannel(
            CHANNEL_ID,
            context.getString(R.string.notification_channel_messages_name),
            NotificationManager.IMPORTANCE_HIGH
        ).apply {
            description = context.getString(R.string.notification_channel_messages_desc)
            enableLights(true)
            enableVibration(true)
            vibrationPattern = VIBRATION_PATTERN
            setShowBadge(true)
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
            setSound(soundUri, audioAttributes)
        }

        notificationManager.createNotificationChannel(channel)
    }

    fun ensureServiceNotificationChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return
        }

        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        val channel = NotificationChannel(
            SERVICE_CHANNEL_ID,
            context.getString(R.string.notification_channel_service_name),
            NotificationManager.IMPORTANCE_MIN
        ).apply {
            description = context.getString(R.string.notification_channel_service_desc)
            enableLights(false)
            enableVibration(false)
            setShowBadge(false)
            lockscreenVisibility = Notification.VISIBILITY_SECRET
            setSound(null, null)
        }

        notificationManager.createNotificationChannel(channel)
    }

    fun isDeviceInteractive(context: Context): Boolean {
        val powerManager = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
        return powerManager?.isInteractive ?: true
    }

    fun isDeviceLocked(context: Context): Boolean {
        val keyguardManager = context.getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        return keyguardManager?.isKeyguardLocked ?: false
    }

    fun areNotificationsEnabled(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) {
                return false
            }
        }
        return NotificationManagerCompat.from(context).areNotificationsEnabled()
    }

    private fun buildDedupKeys(body: String, data: Map<String, String>): Pair<String?, String?> {
        val mid = data["vocechat_mid"]?.trim().orEmpty()
        val serverId = data["vocechat_server_id"]?.trim().orEmpty()
        val toGid = data["vocechat_to_gid"]?.trim().orEmpty()
        val fromUid = data["vocechat_from_uid"]?.trim().orEmpty()
        val chatKey = if (toGid.isNotEmpty()) "G:$toGid" else "U:$fromUid"
        val normalizedBody = body.trim()

        val midKey = if (mid.isNotEmpty()) "mid:$serverId:$mid" else null
        val fpKey = if (normalizedBody.isNotEmpty() || fromUid.isNotEmpty()) {
            "fp:$serverId:$chatKey:$fromUid:$normalizedBody"
        } else {
            null
        }
        return Pair(midKey, fpKey)
    }

    private fun pruneDedupCacheLocked(now: Long) {
        val iterator = recentNotifications.entries.iterator()
        while (iterator.hasNext()) {
            val entry = iterator.next()
            val ttl = if (entry.key.startsWith("mid:")) MID_DEDUP_TTL_MS else FINGERPRINT_DEDUP_TTL_MS
            if (now - entry.value > ttl) {
                iterator.remove()
            }
        }
    }

    fun markMessageNotified(body: String, data: Map<String, String>) {
        val (midKey, fpKey) = buildDedupKeys(body, data)
        if (midKey == null && fpKey == null) return
        val now = System.currentTimeMillis()
        synchronized(dedupLock) {
            pruneDedupCacheLocked(now)
            if (midKey != null) recentNotifications[midKey] = now
            if (fpKey != null) recentNotifications[fpKey] = now
        }
    }

    private fun checkAndMarkDuplicate(body: String, data: Map<String, String>): Boolean {
        val (midKey, fpKey) = buildDedupKeys(body, data)
        if (midKey == null && fpKey == null) return false
        val now = System.currentTimeMillis()
        synchronized(dedupLock) {
            pruneDedupCacheLocked(now)
            val isMidDup = midKey != null && recentNotifications.containsKey(midKey)
            val isFpDup = fpKey != null && recentNotifications.containsKey(fpKey)
            if (isMidDup || isFpDup) {
                if (midKey != null) recentNotifications[midKey] = now
                if (fpKey != null) recentNotifications[fpKey] = now
                return true
            }
            if (midKey != null) recentNotifications[midKey] = now
            if (fpKey != null) recentNotifications[fpKey] = now
            return false
        }
    }

    fun showMessageNotification(
        context: Context,
        title: String,
        body: String,
        data: Map<String, String>
    ): Boolean {
        val appContext = context.applicationContext
        ensureNotificationChannel(appContext)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                appContext,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) {
                Log.w(TAG, "Skipping notification: POST_NOTIFICATIONS permission not granted")
                return false
            }
        }

        if (!NotificationManagerCompat.from(appContext).areNotificationsEnabled()) {
            Log.w(TAG, "Skipping notification: app notifications disabled in Android settings")
            return false
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager =
                appContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val channel = manager.getNotificationChannel(CHANNEL_ID)
            if (channel != null && channel.importance == NotificationManager.IMPORTANCE_NONE) {
                Log.w(TAG, "Skipping notification: channel $CHANNEL_ID is blocked by user")
                return false
            }
        }

        val mid = data["vocechat_mid"]?.trim().orEmpty()
        val targetTag = if (mid.isNotEmpty()) "vocechat_msg_$mid" else null

        if (targetTag != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val manager =
                appContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val alreadyShown = manager.activeNotifications.any { it.tag == targetTag }
            if (alreadyShown) {
                markMessageNotified(body, data)
                Log.d(TAG, "Skipping notification: $targetTag is already active in tray")
                return false
            }
        }

        if (checkAndMarkDuplicate(body, data)) {
            Log.d(TAG, "Skipping duplicate notification for mid=$mid")
            return false
        }

        val requestCode = nextNotificationId.incrementAndGet()
        if (requestCode > 1_000_000) {
            nextNotificationId.set(20000)
        }

        val intent = Intent(appContext, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(EXTRA_LOCAL_NOTIFICATION, true)
            for ((key, value) in data) {
                putExtra(key, value)
            }
        }

        val pendingIntentFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }

        val pendingIntent = PendingIntent.getActivity(
            appContext,
            requestCode,
            intent,
            pendingIntentFlags
        )

        val resolvedTitle = title.ifBlank { "VoceChat" }
        val soundUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
        val ticker = if (body.isNotBlank()) "$resolvedTitle: $body" else resolvedTitle

        val notification = NotificationCompat.Builder(appContext, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_vocechat)
            .setContentTitle(resolvedTitle)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setTicker(ticker)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_MESSAGE)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setDefaults(NotificationCompat.DEFAULT_ALL)
            .setSound(soundUri)
            .setVibrate(VIBRATION_PATTERN)
            .setWhen(System.currentTimeMillis())
            .setShowWhen(true)
            .setAutoCancel(true)
            .setContentIntent(pendingIntent)
            .build()

        val notificationManager = NotificationManagerCompat.from(appContext)
        if (mid.isNotEmpty()) {
            notificationManager.notify("vocechat_msg_$mid", 0, notification)
        } else {
            notificationManager.notify(requestCode, notification)
        }
        return true
    }

    fun cancelMessageNotifications(context: Context) {
        val notificationManager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            for (sbn in notificationManager.activeNotifications) {
                if (sbn.id == SERVICE_NOTIFICATION_ID && sbn.tag == null) {
                    continue
                }
                notificationManager.cancel(sbn.tag, sbn.id)
            }
        } else {
            notificationManager.cancelAll()
        }
    }

    fun extractLocalNotificationData(intent: Intent?): Map<String, String>? {
        if (intent == null || !intent.getBooleanExtra(EXTRA_LOCAL_NOTIFICATION, false)) {
            return null
        }

        val payload = HashMap<String, String>()
        for (key in DATA_KEYS) {
            val value = intent.getStringExtra(key)
            if (!value.isNullOrEmpty()) {
                payload[key] = value
            }
        }
        return if (payload.isEmpty()) null else payload
    }
}
