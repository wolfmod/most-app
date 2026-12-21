// Codex (OpenAI) — 21.12.2026
package com.hiddify.hiddify.bg

import android.net.Network
import com.hiddify.core.libbox.InterfaceUpdateListener
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import java.net.NetworkInterface

object DefaultNetworkMonitor {
    @Volatile private var scope: CoroutineScope? = null
    private val listeners = MutableStateFlow<InterfaceUpdateListener?>(null)
    fun readLegacy(network: Network) { scope?.launch { DefaultNetworkListener.legacy(network) } }
    suspend fun require(): Network = DefaultNetworkListener.get()

    @Synchronized fun start() {
        if (scope!=null) return
        scope=CoroutineScope(SupervisorJob()+Dispatchers.IO).also { io ->
            io.launch {
                combine(DefaultNetworkListener.state, listeners) { link, listener -> link to listener }
                    .distinctUntilChanged { a,b -> a.second === b.second && a.first?.identity()==b.first?.identity() }
                    .collectLatest { (link, listener) ->
                        delay(if (link?.ready==true) 180 else 700)
                        if(listener!=null) send(listener,link)
                        MostRecovery.changed(link)
                    }
            }
        }
        DefaultNetworkListener.start()
    }
    fun setListener(listener: InterfaceUpdateListener?) { listeners.value=listener }
    private suspend fun send(listener: InterfaceUpdateListener, link: DefaultNetworkListener.Link?) {
        val name=link?.takeIf { it.ready }?.properties?.interfaceName
        if (name==null) {
            runCatching { listener.updateDefaultInterface("",-1,false,false) }
            return
        }
        repeat(10) {
            if (listener !== listeners.value || link.network!=DefaultNetworkListener.state.value?.network) return
            val index=runCatching { NetworkInterface.getByName(name)?.index }.getOrNull()
            if (index!=null && index>0) {
                runCatching { listener.updateDefaultInterface(name,index,false,false) }
                return
            }
            delay(100)
        }
    }
    suspend fun resetTransport() {
        val listener=listeners.value ?: return
        val link=DefaultNetworkListener.state.value?.takeIf { it.ready } ?: return
        // sing-box ignores duplicate name/index pairs. A confirmed stall needs a
        // lost/ready sequence to invoke ResetNetwork without closing the VPN TUN.
        send(listener,null)
        send(listener,link)
    }
    @Synchronized fun stop() {
        scope?.cancel()
        scope=null
        listeners.value=null
        DefaultNetworkListener.stop()
    }
}
