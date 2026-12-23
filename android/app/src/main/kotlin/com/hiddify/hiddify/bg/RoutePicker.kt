// Codex (OpenAI) — 23.12.2026
package com.hiddify.hiddify.bg

import com.hiddify.core.api.v2.hcommon.Empty
import com.hiddify.core.api.v2.hcommon.ResponseCode
import com.hiddify.core.api.v2.hcore.OutboundGroup
import com.hiddify.core.api.v2.hcore.SelectOutboundRequest
import com.hiddify.core.api.v2.hcore.UrlTestRequest
import com.hiddify.hiddify.Settings
import com.hiddify.hiddify.utils.GrpcClientProvider
import java.io.File
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import kotlinx.coroutines.*
import org.json.JSONObject

/** One picker per VPN session. No profile data goes into the diagnostics. */
internal class RoutePicker {
    private data class Endpoint(val tag: String, val socket: InetSocketAddress?)
    @Volatile private var endpoints = emptyList<Endpoint>()
    private val prefs get() = com.hiddify.hiddify.Application.application
        .getSharedPreferences("most_runtime", android.content.Context.MODE_PRIVATE)
    private fun marker(tag: String): String {
        val bytes = java.security.MessageDigest.getInstance("SHA-256")
            .digest((Settings.activeConfigPath + "\u0000" + tag).toByteArray())
        return android.util.Base64.encodeToString(bytes, android.util.Base64.NO_WRAP)
    }
    private var lastPicked: String? = null
        set(value) {
            field = value
            prefs.edit().putString("auto_choice", value?.let { marker(it) } ?: "").apply()
        }
    @Volatile private var prepared: Pair<Any,List<String>>? = null

    private fun read(path: String): List<Endpoint> {
        if (Settings.strictServerModeEnabled || !Settings.recoveryEnabled) return emptyList()
        val file = File(path)
        if (file.length() !in 1..4194304) return emptyList()
        val list = JSONObject(file.readText()).getJSONArray("outbounds")
        if (list.length() > 256) return emptyList()
        return (0 until list.length()).mapNotNull { i ->
            val item = list.getJSONObject(i)
            val tag = item.optString("tag")
            if (item.optString("type") != "vless" || tag.isBlank() || tag.contains("§hide§") ||
                tag in setOf("balance","lowest","direct","select","block") ||
                item.optString("detour") !in setOf("", "direct")) return@mapNotNull null
            val host = item.optString("server")
            val port = item.optInt("server_port")
            // Do not perform external DNS lookups or send credentials during preflight.
            val octets = host.split('.').mapNotNull { it.toIntOrNull()?.takeIf { n -> n in 0..255 } }
            val target = if (octets.size == 4 && octets.joinToString(".") == host && port in 1..65535) {
                val ip = InetAddress.getByAddress(octets.map { it.toByte() }.toByteArray())
                if (ip.isAnyLocalAddress || ip.isLinkLocalAddress || ip.isSiteLocalAddress ||
                    ip.isLoopbackAddress || ip.isMulticastAddress || octets.first() !in 1..223 ||
                    (octets.first()==100 && octets[1] in 64..127)) null else InetSocketAddress(ip,port)
            } else null
            Endpoint(tag,target)
        }.takeIf { items -> items.map { it.tag }.distinct().size == items.size }.orEmpty()
    }

    private suspend fun reachable(vpn: VPNService, link: DefaultNetworkListener.Link) = coroutineScope {
        endpoints.filter { it.socket != null }.take(8).map { endpoint ->
            async(Dispatchers.IO) {
                runCatching {
                    Socket().use { s ->
                        s.tcpNoDelay = true
                        check(vpn.protect(s))
                        link.network.bindSocket(s)
                        s.connect(endpoint.socket, 1200)
                        endpoint.tag
                    }
                }.getOrNull()
            }
        }.awaitAll().filterNotNull()
    }

    suspend fun prepare(vpn: VPNService, path: String): Int? {
        endpoints = runCatching { read(path) }.getOrDefault(emptyList())
        if (endpoints.size < 2) return null
        val link = DefaultNetworkListener.state.value?.takeIf { it.ready } ?: return null
        val results = reachable(vpn,link)
        prepared = link.network to results
        return results.size
    }

    private fun selected(): OutboundGroup? {
        val call = GrpcClientProvider.routeClient().OutboundsInfo()
        return try {
            val (sink,source) = call.executeBlocking()
            sink.write(Empty())
            sink.close()
            source.read()?.items?.firstOrNull { it.tag == "select" && it.selectable }
        } finally {
            call.cancel()
        }
    }

    suspend fun choose(vpn: VPNService, startup: Boolean, valid: () -> Boolean,
                       verify: () -> Boolean, log: (String) -> Unit): Boolean {
        fun allowed() = valid() && !Settings.strictServerModeEnabled && Settings.recoveryEnabled && !vpn.guarded
        if (!allowed() || endpoints.size < 2) return false
        val link = DefaultNetworkListener.state.value?.takeIf { it.ready } ?: return false
        val group = selected() ?: return false
        if (!allowed()) return false
        val original = group.selected
        val resumeAuto = startup && prefs.getInt("return_auto",0) == 1
        if (resumeAuto) {
            prefs.edit().putInt("return_auto",0).apply()
            if (endpoints.any { it.tag == original }) lastPicked = original
        }
        val auto = lastPicked ?: original.takeIf { marker(it) == prefs.getString("auto_choice","") }
        if (!RoutePolicy.automatic(original,auto,Settings.strictServerModeEnabled)) return false
        val failed = if (startup) null else (group.items.firstOrNull { it.tag == original }
            ?.group_selected_tag ?: original)
        val since = System.currentTimeMillis() - if (startup) 6000 else 1000
        val client = GrpcClientProvider.routeClient()
        if (!allowed()) return false
        client.UrlTest().executeBlocking(UrlTestRequest(tag="select"))
        val ready = prepared?.takeIf { startup && it.first == link.network }?.second ?: reachable(vpn,link)
        prepared = null
        delay(if (startup && ready.isNotEmpty()) 350 else 950)
        if (!allowed()) return false
        val fresh = selected()?.takeIf { it.selected == original } ?: return false
        val samples = fresh.items.filter { !it.is_group && it.is_visible && it.type.equals("vless",true) }
            .map { RoutePolicy.Sample(it.tag,it.url_test_delay,it.url_test_time?.toEpochMilli() ?: 0) }
        val tags = RoutePolicy.candidates(samples,endpoints.map { it.tag }.toSet(),ready,
            failed,since,System.currentTimeMillis())
        fun select(name: String): Boolean {
            if (!allowed()) return false
            return client.SelectOutbound().executeBlocking(
                SelectOutboundRequest(group_tag="select",outbound_tag=name)).code == ResponseCode.OK
        }
        var current = original
        var confirmed = false
        try {
            for (candidate in tags) {
                if (!allowed() || selected()?.selected != current) return false
                if (current != candidate && !select(candidate)) continue
                current = candidate
                lastPicked = candidate
                log("switch")
                if (allowed() && verify() && allowed()) {
                    confirmed = true
                    log("confirmed")
                    return true
                }
            }
            log("exhausted")
        } finally {
            // Never undo a selection made by the user or write into a stopped session.
            if (current != original && allowed() && current == lastPicked && !confirmed &&
                selected()?.selected == current && select(original)) lastPicked = original
        }
        return false
    }
}
