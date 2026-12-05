package net.linkpc.client

import android.app.Activity
import android.app.ActivityOptions
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageInstaller
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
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

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        val logFile = java.io.File(getExternalFilesDir(null) ?: filesDir, "linkpc.log")
        VpnEvents.initLogFile(logFile)
        handlePackageInstallIntent(intent)
        requestNotificationPermissionIfNeeded()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handlePackageInstallIntent(intent)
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

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATE_CHANNEL).setMethodCallHandler { call, result ->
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

                val callbackIntent = Intent(this, MainActivity::class.java).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                }
                val pendingFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
                } else {
                    PendingIntent.FLAG_UPDATE_CURRENT
                }
                val pendingIntent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    val options = ActivityOptions.makeBasic()
                        .setPendingIntentCreatorBackgroundActivityStartMode(
                            ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED
                        )
                    PendingIntent.getActivity(
                        this,
                        sessionId,
                        callbackIntent,
                        pendingFlags,
                        options.toBundle()
                    )
                } else {
                    PendingIntent.getActivity(
                        this,
                        sessionId,
                        callbackIntent,
                        pendingFlags
                    )
                }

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

    private fun handlePackageInstallIntent(intent: Intent?) {
        if (intent == null || !intent.hasExtra(PackageInstaller.EXTRA_STATUS)) return

        val status = intent.getIntExtra(
            PackageInstaller.EXTRA_STATUS,
            PackageInstaller.STATUS_FAILURE
        )
        val message = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)
        val confirmIntent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(Intent.EXTRA_INTENT)
        }

        // Consume extras so activity recreation / rotation does not replay install status
        intent.removeExtra(PackageInstaller.EXTRA_STATUS)
        intent.removeExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)
        intent.removeExtra(Intent.EXTRA_INTENT)

        when (status) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                if (confirmIntent != null) {
                    confirmIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    try {
                        startActivity(confirmIntent)
                    } catch (e: Exception) {
                        VpnEvents.log(
                            "Update",
                            "Не удалось открыть системное окно установки: ${e.message}",
                            level = "error"
                        )
                    }
                }
            }
            PackageInstaller.STATUS_SUCCESS -> {
                InstallResultReceiver.cancelUpdateNotification(this)
                VpnEvents.log("Update", "Приложение успешно обновлено")
            }
            PackageInstaller.STATUS_FAILURE_ABORTED -> {
                VpnEvents.log("Update", "Установка обновления отменена", level = "warn")
            }
            else -> {
                VpnEvents.log(
                    "Update",
                    "Ошибка установки APK (status=$status): ${message ?: "неизвестная ошибка"}",
                    level = "error"
                )
            }
        }
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) !=
                android.content.pm.PackageManager.PERMISSION_GRANTED
            ) {
                val prefs = getSharedPreferences("linkpc_native_prefs", MODE_PRIVATE)
                if (!prefs.getBoolean("asked_notif_perm", false)) {
                    prefs.edit().putBoolean("asked_notif_perm", true).apply()
                    requestPermissions(
                        arrayOf(android.Manifest.permission.POST_NOTIFICATIONS),
                        NOTIF_REQUEST_CODE
                    )
                }
            }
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
