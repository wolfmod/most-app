package com.hiddify.hiddify.bg

import com.hiddify.hiddify.IService
import com.hiddify.hiddify.IServiceCallback
import com.hiddify.hiddify.Settings
import com.hiddify.hiddify.constant.Action
import com.hiddify.hiddify.constant.Alert
import com.hiddify.hiddify.constant.Status
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.IBinder
import android.os.RemoteException
import android.util.Log
import androidx.appcompat.app.AppCompatActivity
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext


class ServiceConnection(private val context: Context, callback: Callback, private val register: Boolean = true) : ServiceConnection {
    companion object {
        private const val TAG = "ServiceConnection"
    }

    private val callback = ServiceCallback(callback)
    private var service: IService? = null
    private var bindingRequested = false
    private var reconnectAllowed = false

    val status get() = service?.status?.let { Status.values()[it] } ?: Status.Stopped

    @Synchronized
    fun connect() {
        reconnectAllowed = true
        if (bindingRequested) return
        val intent =
            runBlocking {
                withContext(Dispatchers.IO) {
                    Intent(context, Settings.serviceClass()).setAction(Action.SERVICE)
                }
            }
        bindingRequested = context.bindService(intent, this, AppCompatActivity.BIND_AUTO_CREATE)
        Log.d(TAG, "request connect")
    }

    // Codex (OpenAI) — 12.11.2026: an explicit stop must never recreate a binding.
    @Synchronized
    fun preventReconnect() {
        reconnectAllowed = false
    }

    @Synchronized
    fun disconnect() {
        reconnectAllowed = false
        clearService()
        try {
            if (bindingRequested) context.unbindService(this)
        } catch (_: IllegalArgumentException) {
        }
        bindingRequested = false
        Log.d(TAG, "request disconnect")
    }

    @Synchronized
    fun reconnect() {
        disconnect()
        connect()
        Log.d(TAG, "request reconnect")
    }

    @Synchronized
    override fun onServiceConnected(name: ComponentName, binder: IBinder) {
        if (!reconnectAllowed) {
            disconnect()
            return
        }
        val service = IService.Stub.asInterface(binder)
        this.service = service
        try {
            if (register) service.registerCallback(callback)
            callback.onServiceStatusChanged(service.status)
        } catch (e: RemoteException) {
            Log.e(TAG, "initialize service connection", e)
        }
        Log.d(TAG, "service connected")
    }

    private fun clearService() {
        val previousService = service
        service = null
        try {
            if (register) previousService?.unregisterCallback(callback)
        } catch (e: RemoteException) {
            Log.e(TAG, "cleanup service connection", e)
        }
    }

    @Synchronized
    override fun onServiceDisconnected(name: ComponentName?) {
        clearService()
        Log.d(TAG, "service disconnected")
    }

    @Synchronized
    override fun onBindingDied(name: ComponentName?) {
        if (reconnectAllowed) reconnect() else disconnect()
        Log.d(TAG, "service dead")
    }

    interface Callback {
        fun onServiceStatusChanged(status: Status)

        fun onServiceAlert(type: Alert, message: String?) {
        }
    }

    class ServiceCallback(private val callback: Callback) : IServiceCallback.Stub() {
        override fun onServiceStatusChanged(status: Int) {
            callback.onServiceStatusChanged(Status.values()[status])
        }

        override fun onServiceAlert(type: Int, message: String?) {
            callback.onServiceAlert(Alert.values()[type], message)
        }

        override fun onServiceWriteLog(message: String?) {
            //TODO("Not yet implemented")
        }

        override fun onServiceResetLogs(messages: List<String?>?) {
            //TODO("Not yet implemented")
        }
    }
}
