package com.privoce.vocechatclient

import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

class VoceChatKeepAliveService : Service() {
    companion object {
        private const val TAG = "VoceChatKeepAlive"

        @Volatile
        var isRunning: Boolean = false
            private set

        fun start(context: Context): Boolean {
            val appContext = context.applicationContext
            return try {
                val intent = Intent(appContext, VoceChatKeepAliveService::class.java)
                ContextCompat.startForegroundService(appContext, intent)
                true
            } catch (e: Exception) {
                Log.w(TAG, "Unable to start keep-alive foreground service: ${e.message}")
                false
            }
        }

        fun stop(context: Context) {
            val appContext = context.applicationContext
            try {
                appContext.stopService(Intent(appContext, VoceChatKeepAliveService::class.java))
            } catch (e: Exception) {
                Log.w(TAG, "Unable to stop keep-alive foreground service: ${e.message}")
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        VoceChatNotificationHelper.ensureServiceNotificationChannel(this)

        val openIntent = Intent(this, MainActivity::class.java).apply {
            this.flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingIntentFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pendingIntent = PendingIntent.getActivity(this, 0, openIntent, pendingIntentFlags)

        val notification = NotificationCompat.Builder(
            this,
            VoceChatNotificationHelper.SERVICE_CHANNEL_ID
        )
            .setSmallIcon(R.drawable.ic_stat_vocechat)
            .setContentTitle(getString(R.string.keep_alive_service_title))
            .setContentText(getString(R.string.keep_alive_service_text))
            .setPriority(NotificationCompat.PRIORITY_MIN)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setVisibility(NotificationCompat.VISIBILITY_SECRET)
            .setOngoing(true)
            .setSilent(true)
            .setShowWhen(false)
            .setContentIntent(pendingIntent)
            .build()

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                ServiceCompat.startForeground(
                    this,
                    VoceChatNotificationHelper.SERVICE_NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING
                )
            } else {
                startForeground(VoceChatNotificationHelper.SERVICE_NOTIFICATION_ID, notification)
            }
            isRunning = true
        } catch (e: Exception) {
            Log.w(TAG, "Failed to enter foreground state: ${e.message}")
            isRunning = false
            stopSelf()
        }

        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        stopForegroundCompat()
        stopSelf()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        isRunning = false
        stopForegroundCompat()
        super.onDestroy()
    }

    private fun stopForegroundCompat() {
        try {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {
        }
    }
}
