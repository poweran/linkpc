package net.linkpc.client

import android.app.Activity
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import androidx.core.content.pm.PackageInfoCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream

class MainActivity: FlutterActivity() {
    private val TUNNEL_CHANNEL = "net.linkpc.client/tunnel"
    private val EVENT_CHANNEL = "net.linkpc.client/events"
    private val UPDATE_CHANNEL = "net.linkpc.client/update"
    private val VPN_REQUEST_CODE = 2052
    private val NOTIF_REQUEST_CODE = 2054
    private var pendingConfig: String? = null
    private var pendingRoutingMode: String? = null
    private var pendingResult: MethodChannel.Result? = null
    private var updateMethodChannel: MethodChannel? = null
    private var notifPromptCheckedThisSession = false

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        val logFile = java.io.File(getExternalFilesDir(null) ?: filesDir, "linkpc.log")
        VpnEvents.initLogFile(logFile)
    }

    override fun onPostResume() {
        super.onPostResume()
        if (!notifPromptCheckedThisSession) {
            notifPromptCheckedThisSession = true
            window?.decorView?.postDelayed({
                if (!isFinishing && !isDestroyed) {
                    requestNotificationPermissionIfNeeded()
                }
            }, 450L)
        }
    }

    override fun onResume() {
        super.onResume()
        InstallResultReceiver.cancelUpdateNotification(this)
        VpnEvents.setAppInForeground(true)
        when {
            LinkpcVpnService.isRunning -> {
                VpnEvents.sendStatus("connected", LinkpcVpnService.connectedTimeMillis, emitLog = false)
            }
            LinkpcVpnService.isStarting -> {
                VpnEvents.sendStatus("connecting", emitLog = false, isSync = true)
            }
            else -> {
                VpnEvents.sendStatus("disconnected", emitLog = false, isSync = true)
            }
        }
    }

    override fun onDestroy() {
        InstallResultReceiver.setResultListener(null)
        updateMethodChannel = null
        super.onDestroy()
    }

    override fun onPause() {
        super.onPause()
        VpnEvents.setAppInForeground(false)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // EventChannel for live Android + sing-box core logs and traffic telemetry
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENT_CHANNEL).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    VpnEvents.setEventSink(events)
                }

                override fun onCancel(arguments: Any?) {
                    VpnEvents.setEventSink(null)
                }
            }
        )

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TUNNEL_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val config = call.argument<String>("config")
                    val routingMode = call.argument<String>("routing_mode")
                    if (config.isNullOrEmpty()) {
                        result.error("INVALID_CONFIG", "Config cannot be empty", null)
                        return@setMethodCallHandler
                    }

                    val prepareIntent = VpnService.prepare(this)
                    if (prepareIntent != null) {
                        pendingConfig = config
                        pendingRoutingMode = routingMode
                        pendingResult = result
                        startActivityForResult(prepareIntent, VPN_REQUEST_CODE)
                    } else {
                        startVpnService(config, routingMode)
                        result.success(true)
                    }
                }
                "stop" -> {
                    val intent = Intent(this, LinkpcVpnService::class.java).apply {
                        action = LinkpcVpnService.ACTION_STOP
                    }
                    startService(intent)
                    result.success(true)
                }
                "status" -> {
                    result.success(LinkpcVpnService.isRunning)
                }
                "getLogs" -> {
                    result.success(VpnEvents.getLogs())
                }
                "clearLogs" -> {
                    VpnEvents.clear()
                    result.success(true)
                }
                "getLogFilePath" -> {
                    result.success(VpnEvents.getLogFilePath())
                }
                "writeLog" -> {
                    val entry = call.arguments as? Map<*, *>
                    if (entry != null) {
                        VpnEvents.appendExternalLog(entry)
                    }
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        val updateChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATE_CHANNEL)
        updateMethodChannel = updateChannel
        InstallResultReceiver.setResultListener { status, message ->
            runOnUiThread {
                try {
                    updateMethodChannel?.invokeMethod(
                        "onInstallResult",
                        mapOf("status" to status, "message" to message)
                    )
                } catch (_: Exception) {}
            }
        }
        updateChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getUpdateDir" -> {
                    val dir = File(filesDir, "updates").apply { mkdirs() }
                    result.success(dir.absolutePath)
                }
                "canRequestPackageInstalls" -> {
                    val allowed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        packageManager.canRequestPackageInstalls()
                    } else {
                        true
                    }
                    result.success(allowed)
                }
                "openInstallPermissionSettings" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        val intent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES).apply {
                            data = Uri.parse("package:$packageName")
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                    }
                    result.success(true)
                }
                "canPostNotifications" -> {
                    val granted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) ==
                            PackageManager.PERMISSION_GRANTED
                    } else {
                        true
                    }
                    result.success(granted)
                }
                "openNotificationSettings" -> {
                    try {
                        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                                putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                        } else {
                            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                                data = Uri.parse("package:$packageName")
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                        }
                        startActivity(intent)
                    } catch (_: Exception) {}
                    result.success(true)
                }
                "installApk" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrBlank()) {
                        result.error("INVALID_PATH", "APK path is empty", null)
                        return@setMethodCallHandler
                    }
                    val file = File(path)
                    if (!file.exists()) {
                        result.error("FILE_NOT_FOUND", "APK file does not exist", null)
                        return@setMethodCallHandler
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
                        result.success("PERMISSION_REQUIRED")
                        return@setMethodCallHandler
                    }
                    installApkViaPackageInstaller(file, result)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == VPN_REQUEST_CODE) {
            if (resultCode == Activity.RESULT_OK) {
                pendingConfig?.let {
                    startVpnService(it, pendingRoutingMode)
                    pendingResult?.success(true)
                }
            } else {
                pendingResult?.error("PERMISSION_DENIED", "VPN permission was denied", null)
            }
            pendingConfig = null
            pendingRoutingMode = null
            pendingResult = null
        }
    }

    private fun installApkViaPackageInstaller(file: File, result: MethodChannel.Result) {
        Thread({
            var session: PackageInstaller.Session? = null
            var sessionId = -1
            try {
                val installedCode = try {
                    val pkgInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        packageManager.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0))
                    } else {
                        @Suppress("DEPRECATION")
                        packageManager.getPackageInfo(packageName, 0)
                    }
                    PackageInfoCompat.getLongVersionCode(pkgInfo)
                } catch (_: Exception) { -1L }

                val archiveCode = try {
                    val archInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        packageManager.getPackageArchiveInfo(
                            file.absolutePath,
                            PackageManager.PackageInfoFlags.of(0)
                        )
                    } else {
                        @Suppress("DEPRECATION")
                        packageManager.getPackageArchiveInfo(file.absolutePath, 0)
                    }
                    if (archInfo != null) PackageInfoCompat.getLongVersionCode(archInfo) else -1L
                } catch (_: Exception) { -1L }

                VpnEvents.log(
                    "Update",
                    "Проверка APK перед установкой",
                    fields = mapOf(
                        "installedCode" to installedCode,
                        "archiveCode" to archiveCode,
                        "bytes" to file.length(),
                        "path" to file.absolutePath
                    )
                )

                if (installedCode > 0 && archiveCode > 0 && archiveCode <= installedCode) {
                    try { file.delete() } catch (_: Exception) {}
                    runOnUiThread {
                        result.success(
                            "DOWNGRADE: Установлена сборка ($installedCode), в файле ($archiveCode)"
                        )
                    }
                    return@Thread
                }

                val packageInstaller = packageManager.packageInstaller
                for (existing in packageInstaller.mySessions) {
                    try {
                        packageInstaller.abandonSession(existing.sessionId)
                    } catch (_: Exception) {}
                }

                val params = PackageInstaller.SessionParams(
                    PackageInstaller.SessionParams.MODE_FULL_INSTALL
                ).apply {
                    setAppPackageName(packageName)
                    setSize(file.length())
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_REQUIRED)
                    }
                }

                sessionId = packageInstaller.createSession(params)
                session = packageInstaller.openSession(sessionId)

                FileInputStream(file).use { input ->
                    session.openWrite("linkpc_update.apk", 0, file.length()).use { output ->
                        val buffer = ByteArray(64 * 1024)
                        while (true) {
                            val read = input.read(buffer)
                            if (read <= 0) break
                            output.write(buffer, 0, read)
                        }
                        session.fsync(output)
                    }
                }

                val callbackIntent = Intent(this, InstallResultReceiver::class.java)
                val pendingFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
                } else {
                    PendingIntent.FLAG_UPDATE_CURRENT
                }
                val pendingIntent = PendingIntent.getBroadcast(
                    this,
                    sessionId,
                    callbackIntent,
                    pendingFlags
                )

                session.commit(pendingIntent.intentSender)
                session.close()
                session = null

                runOnUiThread {
                    result.success("STARTED")
                }
            } catch (e: Exception) {
                try {
                    session?.abandon()
                } catch (_: Exception) {}
                VpnEvents.log(
                    "Update",
                    "PackageInstaller.Session недоступен (${e.message}), резервный запуск ACTION_VIEW",
                    level = "warn"
                )
                runOnUiThread {
                    launchApkViewFallback(file, result)
                }
            }
        }, "linkpc-apk-install").start()
    }

    private fun launchApkViewFallback(file: File, result: MethodChannel.Result) {
        try {
            val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(intent)
            result.success("STARTED")
        } catch (e: Exception) {
            result.error("INSTALL_ERROR", e.message, null)
        }
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) !=
                PackageManager.PERMISSION_GRANTED
            ) {
                val prefs = getSharedPreferences("linkpc_native_prefs", MODE_PRIVATE)
                if (!prefs.getBoolean("asked_notif_perm_v2", false)) {
                    requestPermissions(
                        arrayOf(android.Manifest.permission.POST_NOTIFICATIONS),
                        NOTIF_REQUEST_CODE
                    )
                }
            }
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == NOTIF_REQUEST_CODE && grantResults.isNotEmpty()) {
            val prefs = getSharedPreferences("linkpc_native_prefs", MODE_PRIVATE)
            prefs.edit().putBoolean("asked_notif_perm_v2", true).apply()
            val granted = grantResults[0] == PackageManager.PERMISSION_GRANTED
            VpnEvents.log(
                "System",
                if (granted) "Разрешение на уведомления получено" else "Разрешение на уведомления отклонено",
                level = if (granted) "info" else "warn"
            )
        }
    }

    private fun startVpnService(config: String, routingMode: String? = null) {
        val intent = Intent(this, LinkpcVpnService::class.java).apply {
            action = LinkpcVpnService.ACTION_START
            putExtra(LinkpcVpnService.EXTRA_CONFIG, config)
            if (!routingMode.isNullOrBlank()) {
                putExtra(LinkpcVpnService.EXTRA_ROUTING_MODE, routingMode)
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
        } catch (e: Exception) {
            android.util.Log.e("MainActivity", "startForegroundService failed, falling back to startService", e)
            try {
                startService(intent)
            } catch (_: Exception) {}
        }
    }
}
