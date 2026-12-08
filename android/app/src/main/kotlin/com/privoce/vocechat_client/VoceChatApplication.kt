package com.privoce.vocechatclient

import android.app.Application

class VoceChatApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        VoceChatNotificationHelper.ensureNotificationChannel(this)
        VoceChatNotificationHelper.ensureServiceNotificationChannel(this)
    }
}
