// Codex (OpenAI) — 21.12.2026
package com.hiddify.hiddify.bg

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.NetworkCapabilities
import android.net.wifi.WifiInfo
import android.os.Build
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import com.hiddify.core.api.v2.hcore.CoreClient
import com.hiddify.core.api.v2.hcore.CoreStates
import com.hiddify.core.api.v2.hcore.StartRequest
import com.hiddify.hiddify.Application
import com.hiddify.hiddify.MainActivity
import com.hiddify.hiddify.R
import com.hiddify.hiddify.Settings
import com.hiddify.hiddify.utils.GrpcClientProvider
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.net.InetSocketAddress
import java.net.Proxy
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

object MostRecovery {
    private const val ALERT=44014
    private val prefs get()=Application.application.getSharedPreferences("most_runtime",Context.MODE_PRIVATE)
    @Volatile var owner: VPNService?=null
        private set
    @Volatile private var worker:Job?=null
    @Volatile private var events=Channel<String>(Channel.CONFLATED)
    @Volatile private var live=false
    @Volatile private var stage="off"
    @Volatile private var latency=-1L
    @Volatile private var since=0L
    @Volatile private var lastChange=0L
    @Volatile private var lastRecovery=0L
    @Volatile private var reconnects=0
    @Volatile private var epoch=0L
    @Volatile private var manual=false
    @Volatile private var stopping=false
    @Volatile private var sessionStart=0L
    @Volatile private var errorCode=""
    fun acceptsTun(vpn: VPNService) = owner === vpn && !stopping
    private var linkId:List<Any?>?=null
    private val history by lazy {
        ArrayDeque<Pair<Long,String>>().apply {
            val wall=System.currentTimeMillis()
            prefs.getString("history","").orEmpty().lineSequence().take(160).forEach { line ->
                val t=line.substringBefore(' ').toLongOrNull()
                if(t!=null && wall-t in 0L..86400000L && line.length<=96) addLast(t to line.substringAfter(' '))
            }
        }
    }
    @Volatile private var picker=RoutePicker()
    @Volatile private var startupFault=false
    @Volatile private var cachePending=false
    @Volatile private var cacheBlocked=false
    private var cacheTried=false
    @Volatile private var closing=false
    fun closingCore(value:Boolean) { closing=value }

    @Synchronized fun repairStopped():String {
        if(owner!=null || Settings.startedByUser || closing) return "busy"
        val result=CoreCache.isolate(File(Settings.workingDir))
        record("cache $result")
        return result
    }
    @Synchronized private fun cachePanic(vpn:VPNService) {
        if(!acceptsTun(vpn) || cacheBlocked) return
        if(cacheTried) {
            cacheBlocked=true
            errorCode="cache repeated"
        } else {
            cachePending=true
            errorCode="cache detected"
        }
        record(errorCode)
    }
    @Synchronized private fun repairClosed(vpn:VPNService) {
        if(!cachePending) return
        check(acceptsTun(vpn) && vpn.guarded && !cacheTried)
        cacheTried=true
        cachePending=false
        val result=CoreCache.isolate(File(Settings.workingDir),sessionStart)
        errorCode="cache $result"
        record(errorCode)
        cacheBlocked=result!="isolated" && result!="missing"
        check(!cacheBlocked)
    }
    suspend fun preflight(vpn:VPNService, path:String) {
        if (!acceptsTun(vpn)) return
        val count=picker.prepare(vpn,path) ?: return
        if (acceptsTun(vpn)) record("preflight $count")
    }
    // A failed startup may never reach openTun and activate the watchdog.
    fun startupFailure(path:String,code:Int,damaged:Boolean=false): Boolean {
        val vpn=owner ?: return false
        if (!acceptsTun(vpn) || path != prefs.getString("path",null)) return false
        record("#0 start rpc-"+code.coerceIn(0,99))
        if(!Settings.recoveryEnabled || code !in setOf(2,4,8,10,13,14)) return false
        synchronized(vpn) {
            if(!acceptsTun(vpn) || !vpn.blockApplications()) return false
            synchronized(this) {
                if(!acceptsTun(vpn)) return false
                if(damaged) cachePanic(vpn)
                epoch++; live=true; stage="blocked"; startupFault=true
                events.trySend("retry")
            }
        }
        warn(vpn)
        return true
    }
    private fun now()=SystemClock.elapsedRealtime()
    private fun stamp(source:String,path:String):String {
        val hash=MessageDigest.getInstance("SHA-256")
        for(s in listOf(Settings.routeSettings,Settings.pinSettings,Settings.serviceMode,source,path)) {
            hash.update(s.toByteArray()); hash.update(0.toByte())
        }
        for(p in setOf(source,path)) File(p).inputStream().use { input ->
            val buf=ByteArray(8192)
            while(true) { val n=input.read(buf); if(n<0) break; hash.update(buf,0,n) }
        }
        return android.util.Base64.encodeToString(hash.digest(),android.util.Base64.NO_WRAP)
    }
    fun prepare(path:String, source:String, port:Int, mapped:Boolean) {
        require(port in 1..65535 && mapped==path.endsWith(".most-routes.json"))
        if(mapped) {
            check(Build.VERSION.SDK_INT>=29 && !Settings.perAppProxyEnabled) {
                "Нужен Android 10+ без списков исключений VPN"
            }
        }
        val oldPath = prefs.getString("path",null).orEmpty()
        val leavingStrict = !Settings.strictServerModeEnabled && source == prefs.getString("source",null) &&
            (oldPath.endsWith(".most-strict.json") || prefs.getInt("strict",0)==1)
        check(prefs.edit().putString("path",path)
            .putInt("strict", if (Settings.strictServerModeEnabled) 1 else 0)
            .putInt("return_auto", if (leavingStrict) 1 else 0).putString("source",source)
            .putInt("port",port).putString("seal",stamp(source,path)).commit())
    }
    private fun request():StartRequest {
        val path=checkNotNull(prefs.getString("path",null))
        val source=checkNotNull(prefs.getString("source",null))
        val ordinary = path==source && Settings.routeSettings.isEmpty() && !Settings.strictServerModeEnabled
        check((ordinary && File(path).isFile) || prefs.getString("seal",null)==stamp(source,path)) {
            "Профиль или правила изменились. Откройте Most для подключения."
        }
        val mapped=path.endsWith(".most-routes.json")
        check(!mapped || !Settings.perAppProxyEnabled)
        return StartRequest(config_path=path,config_name="Most",enable_raw_config=mapped,
            disable_memory_limit=Settings.disableMemoryLimit)
    }
    private fun client()=GrpcClientProvider.grpcClient.create(CoreClient::class)
    fun resumeSaved() {
        val req=request()
        try {
            val response=GrpcClientProvider.recoveryClient().Start().executeBlocking(req)
            if(response.core_state!=CoreStates.STARTED) throw CoreFailure(response.message_type.value,CoreCache.damaged(response.message))
        } catch(e:Exception) {
            record("#0 start "+reason(e))
            if(!startupFailure(req.config_path,(e as? com.squareup.wire.GrpcException)?.grpcStatus?.code ?: 2,damaged(e))) throw e
        }
    }
    @Synchronized fun attach(service:VPNService) {
        worker?.cancel()
        cachePending=false; cacheTried=false; cacheBlocked=false
        sessionStart=System.currentTimeMillis()
        errorCode=""; stopping=false; startupFault=false; picker=RoutePicker()
        owner=service; epoch++; live=false; manual=false; linkId=null
        stage="starting"; since=now(); latency=-1; reconnects=0; lastChange=0; lastRecovery=0
        val queue=Channel<String>(Channel.CONFLATED)
        events=queue
        worker=CoroutineScope(Dispatchers.IO).launch { monitor(service,queue,picker) }
    }
    @Synchronized fun established() {
        if(owner==null || stopping) return
        if(!live) { live=true; signal("start") }
    }
    @Synchronized fun cancelPending() {
        stopping=true; epoch++; live=false; worker?.cancel(); worker=null; events.close()
    }
    @Synchronized fun stop(service:VPNService) {
        if(owner!==service) return
        record("service stopped")
        owner=null; epoch++; live=false; stage="off"; latency=-1; errorCode=""
        worker?.cancel(); worker=null; events.close()
        Application.notification.cancel(ALERT)
    }
    @Synchronized fun changed(link:DefaultNetworkListener.Link?) {
        if(owner==null || link?.identity()==linkId) return
        linkId=link?.identity(); epoch++; lastChange=System.currentTimeMillis()
        record("network "+(link?.kind?:"none"))
        if(live && !cacheBlocked) {
            stage=if(link?.ready==true) "checking" else "waiting"
            events.trySend("link")
        }
    }
    fun signal(reason:String) {
        if(!live) return
        if(reason=="manual") manual=true
        events.trySend(reason)
    }
    @Synchronized private fun record(text:String) {
        val time=System.currentTimeMillis()
        while(history.isNotEmpty() && (history.size>=160 || time-history.first().first>86400000)) history.removeFirst()
        history.addLast(time to text)
        prefs.edit().putString("history",history.joinToString("\n") { it.first.toString()+" "+it.second }).apply()
    }
    @Synchronized fun snapshot():Map<String,Any?> {
        val link=DefaultNetworkListener.state.value
        val vpn=owner
        val wifi=if(Build.VERSION.SDK_INT>=29) link?.caps?.transportInfo as? WifiInfo else null
        val lp=link?.properties
        val lockdown=if(Build.VERSION.SDK_INT>=29) vpn?.isLockdownEnabled else null
        return mapOf("active" to (live && vpn!=null), "sessionStart" to sessionStart,
            "error" to errorCode, "stage" to stage,"ms" to latency,"reconnects" to reconnects,
            "uptime" to if(live) (now()-since)/1000 else 0L,
            "lastChange" to lastChange,"lastRecovery" to lastRecovery,
            "transport" to (link?.kind?:"none"),"ready" to (link?.ready==true),
            "validated" to (link?.validated==true),"guard" to (vpn?.guarded==true),
            "lockdown" to lockdown,"always" to if(Build.VERSION.SDK_INT>=29) vpn?.isAlwaysOn else null,
            "battery_exempt" to (Build.VERSION.SDK_INT<23 || Application.powerManager.isIgnoringBatteryOptimizations(Application.application.packageName)),
            "sdk" to Build.VERSION.SDK_INT,"frequency" to wifi?.frequency,"rate" to wifi?.linkSpeed,
            "rssi" to wifi?.rssi,"mtu" to lp?.mtu,
            "v4" to lp?.linkAddresses?.any { it.address is java.net.Inet4Address },
            "v6" to lp?.linkAddresses?.any { it.address is java.net.Inet6Address },
            "ssid" to if(Settings.detailed) wifi?.ssid?.takeUnless { it=="<unknown ssid>" } else null,
            "bssid" to if(Settings.detailed) wifi?.bssid?.takeUnless { it=="02:00:00:00:00:00" } else null,
            "history" to history.filter { System.currentTimeMillis()-it.first<86400000 }.map { it.first.toString()+" "+it.second })
    }

    private fun http(seconds:Long)=OkHttpClient.Builder()
        .proxy(Proxy(Proxy.Type.HTTP,InetSocketAddress("127.0.0.1",prefs.getInt("port",12334))))
        .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
        .callTimeout(seconds,TimeUnit.SECONDS).build()

    private class CoreFailure(val code:Int,val damaged:Boolean): Exception()
    private fun damaged(e:Exception) = when(e) {
        is CoreFailure -> e.damaged
        is com.squareup.wire.GrpcException -> CoreCache.damaged(e.grpcMessage)
        else -> false
    }
    private fun reason(e:Exception) = when (e) {
        is CoreFailure -> "core-" + e.code
        is com.squareup.wire.GrpcException -> {
            val detail=e.grpcMessage.orEmpty().lowercase()
            when {
                "address already in use" in detail -> "port-busy"
                "permission denied" in detail -> "permission"
                "rule-set" in detail || "rule set" in detail -> "rules"
                "network is unreachable" in detail -> "network"
                "lookup " in detail -> "dns"
                "timeout" in detail || "deadline exceeded" in detail -> "timeout"
                else -> "rpc-"+e.grpcStatus.code
            }
        }
        is java.net.ConnectException -> "refused"
        is java.net.UnknownHostException -> "dns"
        is javax.net.ssl.SSLException -> "tls"
        is java.io.InterruptedIOException -> "timeout"
        is java.io.IOException -> "io"
        is SecurityException -> "permission"
        else -> "failed"
    }
    private fun probe(alt:Boolean):Pair<Long?,String> = try {
        val url=if(alt) "https://cp.cloudflare.com/generate_204" else "https://www.gstatic.com/generate_204"
        val start=now()
        http(4).newCall(Request.Builder().url(url).header("Connection","close").build()).execute().use {
            if(it.code==204) (now()-start) to "" else null to ("http-"+it.code)
        }
    } catch (e:Exception) { null to reason(e) }

    fun measure():Double {
        check(live && stage=="ok")
        val generation=epoch
        val size=2097152
        val request=Request.Builder().url("https://speed.cloudflare.com/__down?bytes="+size).build()
        return http(15).newCall(request).execute().use { result ->
            check(result.code==200)
            val stream=checkNotNull(result.body).byteStream()
            val buf=ByteArray(16384)
            val start=System.nanoTime()
            var count=0
            while(count<size && live && epoch==generation) {
                val read=stream.read(buf,0,minOf(buf.size,size-count))
                if(read<0) break
                count+=read
            }
            check(count==size && live && epoch==generation)
            count*8000.0/(System.nanoTime()-start).coerceAtLeast(1)
        }
    }

    private fun warn(vpn:VPNService, offline:Boolean=false) {
        val manager=Application.notification
        val channel="most_connection_alerts"
        if(Build.VERSION.SDK_INT>=26) manager.createNotificationChannel(
            NotificationChannel(channel,"Сбои VPN",NotificationManager.IMPORTANCE_HIGH))
        val intent=PendingIntent.getActivity(vpn,44,Intent(vpn,MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val text=if(vpn.guarded) "Интернет приостановлен. Откройте Most для проверки."
            else if (offline) "Ожидаем сеть. Most проверит связь после её появления."
            else "Защита не подтверждена. Проверьте настройки VPN в Android."
        runCatching {
            manager.notify(ALERT, NotificationCompat.Builder(vpn,channel).setSmallIcon(R.drawable.ic_stat_logo)
                .setPriority(NotificationCompat.PRIORITY_HIGH).setContentTitle("Most • Нет связи через VPN")
                .setContentText(text).setStyle(NotificationCompat.BigTextStyle().bigText(text))
                .setOnlyAlertOnce(true).setOngoing(true).setContentIntent(intent).build())
        }
    }
    private suspend fun monitor(vpn:VPNService, queue:Channel<String>, routes:RoutePicker) {
        val policy=RecoveryPolicy()
        var wait=60000L
        var attempt=0
        var alternate=false
        var sequence=0L
        var lastStep=0L
        var rebuild=false
        var coldFailures=0
        var firstCheck=true
        while(currentCoroutineContext().isActive && owner===vpn) {
            val event=withTimeoutOrNull(wait) { queue.receiveCatching().getOrNull() }?:"timer"
            wait=if(Application.powerManager.isInteractive) 45000L else 180000L
            if(!live || owner!==vpn || stopping) continue
            if(cacheBlocked) {
                if(!manual) continue
                // Explicit reconnect may retry the core, never rotate twice in a session.
                cacheBlocked=false
                rebuild=true
            }
            if(event=="wake" && now()-lastStep<12000 && stage=="ok") continue
            if(event=="link") {
                policy.transition()
                delay(if(DefaultNetworkListener.state.value?.ready==true) 300 else 900)
            }
            val generation=epoch
            val link=DefaultNetworkListener.state.value
            if(link?.ready!=true) {
                if (stage!="waiting") record("network none")
                stage="waiting"; latency=-1; policy.transition(); wait=15000
                // Do not restart when offline. Warn only for sustained outages.
                delay(2000)
                if (epoch==generation && owner===vpn && live && DefaultNetworkListener.state.value?.ready!=true) {
                    warn(vpn, offline=true)
                }
                continue
            }
            policy.onReady(link.network to link.kind)
            if(event=="link" && !Settings.networkChecks && !vpn.guarded && !manual) {
                stage="unknown";continue
            }
            if(event=="start") delay(450)
            if(epoch!=generation || owner!==vpn) continue
            if(attempt==0 || (policy.failures==0 && event!="retry")) { sequence=now();attempt++ }
            val recovering=policy.failures>0
            val startingOver=startupFault || cachePending
            val forced=manual || (startingOver && link.validated)
            if(forced) startupFault=false
            if(startingOver) rebuild=true
            manual=false
            if(event!="timer" || vpn.guarded) stage="checking"
            // A proxy still responding behind a parked TUN is not a working VPN.
            fun valid()=owner===vpn && epoch==generation && live && !stopping
            var measured:Long?=null
            suspend fun choose(startup:Boolean) {
                if(!valid() || vpn.guarded || !link.validated || !Settings.recoveryEnabled ||
                    Settings.strictServerModeEnabled) return
                try {
                    routes.choose(vpn,startup,::valid,{
                        val (ms,why)=probe(alternate)
                        measured=ms
                        if(ms==null && valid()) {
                            alternate=!alternate
                            record("#$attempt probe $why")
                        }
                        ms!=null
                    }) { action -> if(valid()) record("#$attempt route $action") }
                } catch(e:CancellationException) { throw e }
                catch(e:Exception) { if(valid()) record("#$attempt selector "+reason(e)) }
            }
            if(firstCheck && !forced && !vpn.guarded) {
                firstCheck=false
                choose(true)
            }
            if(!valid()) continue
            val (result, error)=if(forced || vpn.guarded) null to "" else if(measured!=null)
                measured to "" else probe(alternate)
            if(epoch!=generation || owner!==vpn || !live) continue
            if(error.isNotEmpty()) {
                errorCode="probe "+error
                record("#$attempt "+errorCode)
            }
            lastStep=now()
            latency=result?:-1
            alternate=result==null && !alternate
            // A network without confirmed internet must not spend its restart budget.
            var step=policy.decide(now(),link.kind,true,result,Settings.recoveryEnabled,
                Settings.slowRecovery,link.validated)
            if(forced) step=RecoveryPolicy.Step.RESTART
            if(step==RecoveryPolicy.Step.REFRESH && result==null && !vpn.guarded) {
                choose(false)
                if(!valid()) continue
                if(measured!=null) {
                    latency=measured!!
                    step=policy.decide(now(),link.kind,true,measured,true,false,link.validated)
                }
            }
            record("#"+attempt+" "+event+" "+step.name+" "+latency+"ms")
            when(step) {
                RecoveryPolicy.Step.WAIT -> stage="waiting"
                RecoveryPolicy.Step.HEALTHY -> {
                    if(vpn.guarded) { stage="blocked";continue }
                    stage="ok"; errorCode=""; rebuild=false; coldFailures=0; Application.notification.cancel(ALERT)
                    if(event=="retry" || recovering) {
                        lastRecovery=System.currentTimeMillis()
                        record("#"+attempt+" verified "+(now()-sequence)+"ms")
                    }
                }
                RecoveryPolicy.Step.CONFIRM -> {stage="checking";wait=700}
                RecoveryPolicy.Step.REFRESH -> {
                    stage="recovering"
                    runCatching { DefaultNetworkMonitor.resetTransport() }
                    wait=1200
                }
                RecoveryPolicy.Step.RESTART, RecoveryPolicy.Step.HOLD -> {
                    synchronized(vpn) {
                        if(owner===vpn && epoch==generation && live) vpn.blockApplications()
                    }
                    if(owner!==vpn || epoch!=generation || !live) continue
                    stage=if(vpn.guarded) "blocked" else "failed"
                    warn(vpn)
                    wait=if(link.validated && Settings.recoveryEnabled)
                        policy.remaining(now()).coerceIn(1500L,40000L) else 15000
                    if(!vpn.guarded) {
                        errorCode="guard failed"
                        record("#$attempt "+errorCode)
                        continue
                    }
                    if(step==RecoveryPolicy.Step.HOLD) continue
                    var phase="profile"
                    fun failure(e:Exception) {
                        if(owner!==vpn || !live) return
                        vpn.blockApplications()
                        if((phase=="start" || phase=="restart") && damaged(e)) {
                            cachePanic(vpn)
                            if(cachePending) queue.trySend("retry")
                        } else if(!cacheBlocked) {
                            errorCode=phase+" "+reason(e)
                            record("#$attempt "+errorCode)
                        }
                        stage=if(vpn.guarded) "blocked" else "failed"
                        warn(vpn)
                    }
                    try {
                        val req=request()
                        if(!valid()) continue
                        reconnects++
                        stage="recovering"
                        var cold=forced || rebuild
                        // Until a fresh HTTPS check succeeds, escalate the next retry.
                        rebuild=true
                        if(!cold) {
                            try {
                                phase="restart"
                                val response=GrpcClientProvider.recoveryClient().Restart().executeBlocking(req)
                                if(response.core_state!=CoreStates.STARTED) throw CoreFailure(response.message_type.value,CoreCache.damaged(response.message))
                                phase="tun"
                                check(!vpn.guarded)
                            } catch(e:Exception) {
                                cold=true
                                failure(e)
                            }
                        }
                        if(!valid()) continue
                        if(cold) {
                            if(!vpn.guarded || cacheBlocked) continue
                            stage="recovering"
                            record("#$attempt rebuild")
                            coldFailures++
                            if(coldFailures>=2) {
                                record("#$attempt service reset")
                                vpn.resetSession(::valid)
                                if(!valid()) continue
                            }
                            vpn.rebuildCore(::valid, {
                                phase=it
                                if(it=="setup" && valid()) repairClosed(vpn)
                            }) {
                                phase="profile"
                                val checked=request()
                                if(valid()) {
                                    phase="start"
                                    val response=GrpcClientProvider.recoveryClient().Start().executeBlocking(checked)
                                    if(response.core_state!=CoreStates.STARTED) throw CoreFailure(response.message_type.value,CoreCache.damaged(response.message))
                                    phase="tun"
                                    check(!vpn.guarded)
                                }
                            }
                        }
                        delay(650)
                        if(valid()) {
                            firstCheck=true
                            queue.trySend("retry")
                        }
                    } catch(e:CancellationException) { throw e }
                    catch(e:Exception) { failure(e) }
                }
            }
        }
    }
}
