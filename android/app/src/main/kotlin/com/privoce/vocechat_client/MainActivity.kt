package com.privoce.vocechatclient

import android.content.Intent
import android.os.Bundle
import androidx.annotation.NonNull
import androidx.lifecycle.Lifecycle
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    companion object {
        private const val NOTIFICATION_CHANNEL = "com.privoce.vocechatclient/notifications"
    }

    private var notificationMethodChannel: MethodChannel? = null
    private var pendingLocalNotificationData: Map<String, String>? = null
    private var keepAliveEnabled: Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        VoceChatNotificationHelper.ensureNotificationChannel(this)
        VoceChatNotificationHelper.ensureServiceNotificationChannel(this)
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
                        VoceChatNotificationHelper.ensureServiceNotificationChannel(this@MainActivity)
                        result.success(true)
                    }
                    "isDeviceInteractive" -> {
                        result.success(VoceChatNotificationHelper.isDeviceInteractive(this@MainActivity))
                    }
                    "isDeviceLocked" -> {
                        result.success(VoceChatNotificationHelper.isDeviceLocked(this@MainActivity))
                    }
                    "areNotificationsEnabled" -> {
                        result.success(VoceChatNotificationHelper.areNotificationsEnabled(this@MainActivity))
                    }
                    "showNotification" -> {
                        val title = call.argument<String>("title") ?: "VoceChat"
                        val body = call.argument<String>("body") ?: ""
                        val data = parseStringMap(call.argument<Map<*, *>>("data"))
                        val shown = VoceChatNotificationHelper.showMessageNotification(
                            applicationContext,
                            title,
                            body,
                            data
                        )
                        result.success(shown)
                    }
                    "markNotificationHandled" -> {
                        val body = call.argument<String>("body") ?: ""
                        val data = parseStringMap(call.argument<Map<*, *>>("data"))
                        VoceChatNotificationHelper.markMessageNotified(body, data)
                        result.success(true)
                    }
                    "startKeepAliveService" -> {
                        keepAliveEnabled = true
                        val started = if (lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
                            VoceChatKeepAliveService.start(this@MainActivity)
                        } else {
                            false
                        }
                        result.success(started)
                    }
                    "stopKeepAliveService" -> {
                        keepAliveEnabled = false
                        VoceChatKeepAliveService.stop(this@MainActivity)
                        result.success(true)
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

    private fun parseStringMap(rawData: Map<*, *>?): HashMap<String, String> {
        val data = HashMap<String, String>()
        rawData?.forEach { (key, value) ->
            if (key != null && value != null) {
                data[key.toString()] = value.toString()
            }
        }
        return data
    }

    override fun onStart() {
        super.onStart()
        if (keepAliveEnabled && !VoceChatKeepAliveService.isRunning) {
            VoceChatKeepAliveService.start(this)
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
        if (keepAliveEnabled && !VoceChatKeepAliveService.isRunning) {
            VoceChatKeepAliveService.start(this)
        }
        // Only clear tray message notifications once the screen is actually on and unlocked.
        if (VoceChatNotificationHelper.isDeviceInteractive(this) &&
            !VoceChatNotificationHelper.isDeviceLocked(this)
        ) {
            VoceChatNotificationHelper.cancelMessageNotifications(this)
        }
    }
}
