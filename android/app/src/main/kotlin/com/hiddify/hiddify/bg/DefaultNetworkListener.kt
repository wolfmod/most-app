// Codex (OpenAI) — 21.12.2026
package com.hiddify.hiddify.bg

import android.net.*
import android.os.Build
import com.hiddify.hiddify.Application
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeout

// One subscription owned by BoxService. Never query ConnectivityManager from a callback.
object DefaultNetworkListener {
    data class Link(val network: Network, val caps: NetworkCapabilities? = null,
                    val properties: LinkProperties? = null, val blocked: Boolean = false) {
        val physical get() = caps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) != true
        val kind get() = when {
            caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true -> "wifi"
            caps?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true -> "cellular"
            caps?.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) == true -> "ethernet"
            else -> "other"
        }
        val ready get() = physical && !blocked && properties?.interfaceName != null &&
            caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true &&
            !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL)
        val validated get() = caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true
        fun identity() = listOf(network, kind, properties?.interfaceName, properties?.linkAddresses,
            properties?.routes, properties?.dnsServers, properties?.mtu, blocked, validated, ready)
    }
    val state = MutableStateFlow<Link?>(null)
    @Volatile private var current: Watch? = null
    private val manager get() = Application.connectivity

    private class Watch : ConnectivityManager.NetworkCallback() {
        @Synchronized override fun onAvailable(network: Network) {
            if (current !== this) return
            state.value = Link(network)
            if (Build.VERSION.SDK_INT < 26) DefaultNetworkMonitor.readLegacy(network)
        }
        @Synchronized fun update(net: Network, f: (Link)->Link?) {
            val old = state.value ?: return
            if (current === this && old.network == net) state.value = f(old)
        }
        override fun onLost(network: Network) = update(network) { null }
        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) =
            update(network) { it.copy(caps=caps) }
        override fun onLinkPropertiesChanged(network: Network, lp: LinkProperties) =
            update(network) { it.copy(properties=lp) }
        override fun onBlockedStatusChanged(network: Network, blocked: Boolean) =
            update(network) { it.copy(blocked=blocked) }
    }
    fun legacy(network: Network) {
        val lp=manager.getLinkProperties(network)
        val caps=manager.getNetworkCapabilities(network)
        current?.update(network) { it.copy(properties=lp,caps=caps) }
    }
    @Synchronized fun start() {
        if (current!=null) return
        val request=NetworkRequest.Builder().addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED).build()
        val cb=Watch()
        current=cb
        try {
            if (Build.VERSION.SDK_INT >= 31) manager.registerBestMatchingNetworkCallback(request,cb,
                android.os.Handler(android.os.Looper.getMainLooper()))
            else manager.requestNetwork(request,cb)
        } catch (e: RuntimeException) {
            current=null
            throw e
        }
    }
    @Synchronized fun renew() {
        val previous = current ?: return
        current = null
        try {
            start()
        } catch (e: RuntimeException) {
            current = previous
            throw e
        }
        runCatching { manager.unregisterNetworkCallback(previous) }
    }
    @Synchronized fun stop() {
        val old=current
        current=null
        if(old!=null) runCatching { manager.unregisterNetworkCallback(old) }
        state.value=null
    }
    suspend fun get(): Network = withTimeout(8000) {
        state.filterNotNull().first { it.ready }.network
    }
}
