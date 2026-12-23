package com.hiddify.hiddify

import android.Manifest
import com.hiddify.hiddify.bg.MostRecovery
import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.net.Uri
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.util.Base64
import com.google.gson.Gson
import com.google.gson.annotations.SerializedName
import com.hiddify.hiddify.Application.Companion.packageManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.flutter.plugin.common.StandardMethodCodec
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.launch
import java.io.ByteArrayOutputStream


class PlatformSettingsHandler : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware,
    PluginRegistry.ActivityResultListener {
    private var channel: MethodChannel? = null
    private var activity: Activity? = null
    private var pendingReport: Pair<ByteArray,MethodChannel.Result>? = null
    private lateinit var ignoreRequestResult: MethodChannel.Result

    companion object {
        const val channelName = "com.hiddify.app/platform"

        const val SAVE_REPORT = 44141
        const val REQUEST_IGNORE_BATTERY_OPTIMIZATIONS = 44
        val gson = Gson()

        enum class Trigger(val method: String) {
            MostNetworkState("most_network_state"),
            IsIgnoringBatteryOptimizations("is_ignoring_battery_optimizations"),
            RequestIgnoreBatteryOptimizations("request_ignore_battery_optimizations"),
            GetInstalledPackages("get_installed_packages"),
            GetPackagesIcon("get_package_icon"),
        }
    }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        val taskQueue = flutterPluginBinding.binaryMessenger.makeBackgroundTaskQueue()
        channel = MethodChannel(
            flutterPluginBinding.binaryMessenger,
            channelName,
            StandardMethodCodec.INSTANCE,
            taskQueue
        )
        channel!!.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivity() {
        pendingReport?.second?.error("detached","Окно закрыто",null)
        pendingReport=null
        activity = null
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode == SAVE_REPORT) {
            val (bytes, result)=pendingReport ?: return false
            pendingReport=null
            if(resultCode==Activity.RESULT_CANCELED) {
                result.success(false)
                return true
            }
            val uri=data?.data
            GlobalScope.launch(kotlinx.coroutines.Dispatchers.IO) {
                result.reply {
                    check(resultCode==Activity.RESULT_OK && uri?.scheme=="content")
                    checkNotNull(Application.application.contentResolver.openOutputStream(checkNotNull(uri),"wt"))
                        .use { it.write(bytes); it.flush() }
                    true
                }
            }
            return true
        }
        if (requestCode == REQUEST_IGNORE_BATTERY_OPTIMIZATIONS) {
            ignoreRequestResult.success(resultCode == Activity.RESULT_OK)
            return true
        }
        return false
    }

    data class AppItem(
        @SerializedName("package-name") val packageName: String,
        @SerializedName("name") val name: String,
        @SerializedName("is-system-app") val isSystemApp: Boolean
    )

    private inline fun MethodChannel.Result.reply(block:()->Any?) {
        try { success(block()) } catch (_: Exception) {
            error("most_unavailable","Функция недоступна. Проверьте настройки VPN.",null)
        }
    }

    @SuppressLint("BatteryLife")
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "most_save_report" -> GlobalScope.launch(kotlinx.coroutines.Dispatchers.Main) {
                if (pendingReport!=null) return@launch result.error("busy","Уже открыто",null)
                try {
                    val bytes=checkNotNull(call.argument<ByteArray>("bytes"))
                    require(bytes.size in 1..524288)
                    pendingReport=bytes to result
                    val intent=Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type="text/plain"
                        putExtra(Intent.EXTRA_TITLE,"Most-"+System.currentTimeMillis()+".txt")
                    }
                    checkNotNull(activity).startActivityForResult(intent,SAVE_REPORT)
                } catch (_:Exception) {
                    pendingReport=null
                    result.error("save_failed","Сохранение недоступно",null)
                }
            }
            "most_cancel" -> result.reply { MostRecovery.cancelPending(); null }
            "most_prepare" -> result.reply {
                MostRecovery.prepare(call.argument<String>("path")!!,call.argument<String>("source")!!,
                    call.argument<Int>("port")!!,call.argument<Boolean>("mapped")!!)
                null
            }
            "most_repair_cache" -> GlobalScope.launch(kotlinx.coroutines.Dispatchers.IO) {
                result.reply { MostRecovery.repairStopped() }
            }
            "most_start_fault" -> GlobalScope.launch(kotlinx.coroutines.Dispatchers.IO) {
                result.reply {
                    MostRecovery.startupFailure(call.argument<String>("path")!!,call.argument<Int>("code")!!,
                        call.argument<Boolean>("cache") == true)
                }
            }
            "most_status" -> result.reply { MostRecovery.snapshot() }
            "most_check", "most_reconnect" -> {
                MostRecovery.signal(if(call.method=="most_check") "check" else "manual")
                result.success(null)
            }
            "most_speed" -> GlobalScope.launch(kotlinx.coroutines.Dispatchers.IO) {
                result.reply { MostRecovery.measure() }
            }
            "most_vpn_settings" -> result.reply {
                Application.application.startActivity(Intent("android.net.vpn.SETTINGS").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                null
            }
            // Codex (OpenAI) — 12.11.2026: no SSID, IP, identifiers or browsing data.
            Trigger.MostNetworkState.method -> {
                result.runCatching {
                    val manager = Application.application.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
                    val caps = manager.getNetworkCapabilities(manager.activeNetwork)
                    val transport = when {
                        caps == null -> "none"
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cellular"
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> "ethernet"
                        caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) -> "vpn"
                        else -> "other"
                    }
                    success(mapOf(
                        "sdk" to Build.VERSION.SDK_INT,
                        "model" to Build.MODEL,
                        "transport" to transport,
                        "validated" to (caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) ?: false),
                        "internet" to (caps?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) ?: false),
                        "system_vpn" to (caps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ?: false),
                        "battery_exempt" to Application.powerManager.isIgnoringBatteryOptimizations(Application.application.packageName)
                    ))
                }
            }
            Trigger.IsIgnoringBatteryOptimizations.method -> {
                result.runCatching {
                    success(
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                            Application.powerManager.isIgnoringBatteryOptimizations(Application.application.packageName)
                        } else {
                            true
                        }
                    )
                }
            }

            Trigger.RequestIgnoreBatteryOptimizations.method -> {
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
                    return result.success(true)
                }
                val intent = Intent(
                    android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:${Application.application.packageName}")
                )
                ignoreRequestResult = result
                activity?.startActivityForResult(intent, REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
            }

            Trigger.GetInstalledPackages.method -> {
                GlobalScope.launch {
                    result.runCatching {
                        val flag = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                            PackageManager.GET_PERMISSIONS
                        } else {
                            @Suppress("DEPRECATION")
                            PackageManager.GET_PERMISSIONS
                        }
                        val installedPackages =
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                                packageManager.getInstalledPackages(
                                    PackageManager.PackageInfoFlags.of(
                                        flag.toLong()
                                    )
                                )
                            } else {
                                @Suppress("DEPRECATION")
                                packageManager.getInstalledPackages(flag)
                            }
                        val list = mutableListOf<AppItem>()
                        installedPackages.forEach {
                            if (it.packageName != Application.application.packageName && it.packageName.contains(".") &&
                                (it.requestedPermissions?.contains(Manifest.permission.INTERNET) == true
                                        || it.packageName == "android")
                            ) {
                                list.add(
                                    AppItem(
                                        it.packageName,
                                        it.applicationInfo?.loadLabel(packageManager).toString(),
                                        (it.applicationInfo?.flags?.and(ApplicationInfo.FLAG_SYSTEM) == 1)
                                    )
                                )
                            }
                        }
                        list.sortBy { it.name }
                        success(gson.toJson(list))
                    }.onFailure { result.error("apps","Список приложений недоступен",null) }
                }
            }

            Trigger.GetPackagesIcon.method -> {
                result.runCatching {
                    val args = call.arguments as Map<*, *>
                    val packageName =
                        args["packageName"] as String
                    val drawable = packageManager.getApplicationIcon(packageName)
                    val bitmap = Bitmap.createBitmap(
                        drawable.intrinsicWidth,
                        drawable.intrinsicHeight,
                        Bitmap.Config.ARGB_8888
                    )
                    val canvas = Canvas(bitmap)
                    drawable.setBounds(0, 0, canvas.width, canvas.height)
                    drawable.draw(canvas)
                    val byteArrayOutputStream = ByteArrayOutputStream()
                    bitmap.compress(Bitmap.CompressFormat.PNG, 100, byteArrayOutputStream)
                    val base64: String =
                        Base64.encodeToString(byteArrayOutputStream.toByteArray(), Base64.NO_WRAP)
                    success(base64)
                }
            }

            else -> result.notImplemented()
        }
    }
}
