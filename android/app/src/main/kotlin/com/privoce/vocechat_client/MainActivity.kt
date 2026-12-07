package com.privoce.vocechatclient

import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.os.Bundle
import androidx.annotation.NonNull
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val NOTIFICATION_CHANNEL = "com.privoce.vocechatclient/notifications"
    }

    private var notificationMethodChannel: MethodChannel? = null
    private var pendingLocalNotificationData: Map<String, String>? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        VoceChatNotificationHelper.ensureNotificationChannel(this)
        pendingLocalNotificationData =
            VoceChatNotificationHelper.extractLocalNotificationData(intent)
    }

    override fun configureFlutterEngine(@NonNull flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        notificationMethodChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            NOTIFICATION_CHANNEL
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "ensureChannel" -> {
                        VoceChatNotificationHelper.ensureNotificationChannel(this@MainActivity)
                        result.success(true)
                    }
                    "isDeviceInteractive" -> {
                        result.success(VoceChatNotificationHelper.isDeviceInteractive(this@MainActivity))
                    }
                    "isDeviceLocked" -> {
                        result.success(VoceChatNotificationHelper.isDeviceLocked(this@MainActivity))
                    }
                    "showNotification" -> {
                        val title = call.argument<String>("title") ?: "VoceChat"
                        val body = call.argument<String>("body") ?: ""
                        val rawData = call.argument<Map<*, *>>("data")
                        val data = HashMap<String, String>()
                        rawData?.forEach { (key, value) ->
                            if (key != null && value != null) {
                                data[key.toString()] = value.toString()
                            }
                        }
                        val shown = VoceChatNotificationHelper.showMessageNotification(
                            this@MainActivity,
                            title,
                            body,
                            data
                        )
                        result.success(shown)
                    }
                    "getInitialLocalNotification" -> {
                        val data = pendingLocalNotificationData
                        pendingLocalNotificationData = null
                        result.success(data)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val localData = VoceChatNotificationHelper.extractLocalNotificationData(intent)
        if (localData != null) {
            val channel = notificationMethodChannel
            if (channel != null) {
                channel.invokeMethod("onNotificationTapped", localData)
            } else {
                pendingLocalNotificationData = localData
            }
        }
    }

    override fun onResume() {
        super.onResume()
        // Only clear tray notifications once the screen is actually on and unlocked.
        if (VoceChatNotificationHelper.isDeviceInteractive(this) &&
            !VoceChatNotificationHelper.isDeviceLocked(this)
        ) {
            closeAllNotifications()
        }
    }

    private fun closeAllNotifications() {
        val notificationManager =
            getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        notificationManager.cancelAll()
    }
}
