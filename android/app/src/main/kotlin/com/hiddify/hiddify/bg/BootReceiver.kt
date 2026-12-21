package com.hiddify.hiddify.bg
import android.content.BroadcastReceiver
import android.content.Context

import android.content.Intent
import com.hiddify.hiddify.MainActivity
import com.hiddify.hiddify.Settings
import kotlinx.coroutines.DelicateCoroutinesApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext


class BootReceiver : BroadcastReceiver() {
    @OptIn(DelicateCoroutinesApi::class)
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED -> {
            }

            else -> return
        }
        val pending=goAsync()
        GlobalScope.launch(Dispatchers.IO) {
            try {
            if (Settings.startedByUser && Settings.resumeEnabled) {
                withContext(Dispatchers.Main) {
                    Settings.startCoreAfterStartingService=true //H
                    BoxService.start()
                }
            }
            } finally { pending.finish() }
        }
    }
}