package net.linkpc.client

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import org.json.JSONObject
import java.io.BufferedWriter
import java.io.File
import java.io.FileWriter
import java.util.*
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit

object VpnEvents {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val fileExecutor = Executors.newSingleThreadScheduledExecutor()
    @Volatile
    private var eventSink: EventChannel.EventSink? = null

    private val logLock = Any()
    private val logHistory = ArrayDeque<Map<String, Any>>(1500)
    private const val MAX_LOGS = 1500
    private const val FILE_FLUSH_DELAY_MS = 400L
    private const val FILE_FLUSH_BATCH_SIZE = 48
    private var logFile: File? = null

    private val fileQueueLock = Any()
    private val pendingFileEntries = ArrayList<Map<String, Any>>(FILE_FLUSH_BATCH_SIZE)
    private var scheduledFileFlush: ScheduledFuture<*>? = null

    @Volatile
    private var isAppInForeground = true
    private var lastUpSpeed: Long = 0L
    private var lastDownSpeed: Long = 0L
    private var lastTotalUp: Long = 0L
    private var lastTotalDown: Long = 0L
    @Volatile
    private var lastTrafficDispatchTime = 0L
    @Volatile
    private var lastLoggedStatus: String? = null

    private val pendingLogsLock = Any()
    private val pendingLogs = ArrayList<Map<String, Any>>()
    @Volatile
    private var isFlushScheduled = false

    private val ansiRegex = Regex("\u001B\\[[0-9;?]*[A-Za-z]")
    private val legacyLineRegex = Regex("^\\[([^\\]]+)\\](?:\\[([^\\]]+)\\])?\\s*(.*)$")
    private val singBoxPrefixRegex = Regex(
        "^(?:[+-]\\d{4}\\s+\\d{4}-\\d{2}-\\d{2}\\s+\\d{2}:\\d{2}:\\d{2}\\s+)?(TRACE|DEBUG|INFO|WARN|WARNING|ERROR|FATAL|PANIC)(?:\\[(\\d+)\\])?\\s*(.*)$",
        RegexOption.IGNORE_CASE
    )
    private val singBoxConnRegex = Regex("^\\[(\\d+)\\s+([^\\]]+)\\]\\s*(.*)$")
    private val singBoxComponentRegex = Regex("^([a-zA-Z0-9_/-]+(?:\\[[^\\]]+\\])?):\\s+(.*)$")

    private val flushLogsRunnable = Runnable {
        isFlushScheduled = false
        if (!isAppInForeground || eventSink == null) {
            synchronized(pendingLogsLock) { pendingLogs.clear() }
            return@Runnable
        }

        val batch = synchronized(pendingLogsLock) {
            if (pendingLogs.isEmpty()) null
            else {
                val list = ArrayList(pendingLogs)
                pendingLogs.clear()
                list
            }
        } ?: return@Runnable

        try {
            if (batch.size == 1) {
                eventSink?.success(mapOf("type" to "log", "entry" to batch[0]))
            } else {
                eventSink?.success(mapOf("type" to "logs", "entries" to batch))
            }
        } catch (_: Exception) {}
    }

    fun setAppInForeground(inForeground: Boolean) {
        isAppInForeground = inForeground
        if (!inForeground) {
            synchronized(pendingLogsLock) {
                pendingLogs.clear()
            }
            mainHandler.removeCallbacks(flushLogsRunnable)
            isFlushScheduled = false
            flushDiskNow()
        } else {
            if (lastTotalUp > 0 || lastTotalDown > 0) {
                lastTrafficDispatchTime = 0L
                sendTraffic(lastUpSpeed, lastDownSpeed, lastTotalUp, lastTotalDown)
            }
        }
    }

    fun initLogFile(file: File) {
        logFile = file
        try {
            file.parentFile?.mkdirs()
            if (file.exists() && file.length() > 0) {
                fileExecutor.execute {
                    loadLogsFromFile(file)
                }
            }
        } catch (_: Exception) {}
    }

    private fun loadLogsFromFile(file: File) {
        synchronized(logLock) {
            if (logHistory.isNotEmpty()) return
            try {
                val lines = file.readLines()
                val start = if (lines.size > MAX_LOGS) lines.size - MAX_LOGS else 0
                for (i in start until lines.size) {
                    val l = lines[i].trim()
                    if (l.isNotEmpty()) {
                        logHistory.addLast(parseStoredLine(l))
                    }
                }
            } catch (_: Exception) {}
        }
    }

    fun getLogFilePath(): String = logFile?.absolutePath ?: ""

    fun setEventSink(sink: EventChannel.EventSink?) {
        eventSink = sink
        if (sink == null) {
            synchronized(pendingLogsLock) { pendingLogs.clear() }
            mainHandler.removeCallbacks(flushLogsRunnable)
            isFlushScheduled = false
        }
    }

    private val utcCalendar = object : ThreadLocal<GregorianCalendar>() {
        override fun initialValue(): GregorianCalendar {
            return GregorianCalendar(TimeZone.getTimeZone("UTC"), Locale.US)
        }
    }
    private var writeCounter = 0

    private fun fastUtcIsoNow(): String {
        val cal = utcCalendar.get() ?: GregorianCalendar(TimeZone.getTimeZone("UTC"), Locale.US)
        cal.timeInMillis = System.currentTimeMillis()
        val year = cal.get(Calendar.YEAR)
        val month = cal.get(Calendar.MONTH) + 1
        val day = cal.get(Calendar.DAY_OF_MONTH)
        val hour = cal.get(Calendar.HOUR_OF_DAY)
        val minute = cal.get(Calendar.MINUTE)
        val second = cal.get(Calendar.SECOND)
        val millis = cal.get(Calendar.MILLISECOND)

        val sb = StringBuilder(24)
        sb.append(year).append('-')
        if (month < 10) sb.append('0')
        sb.append(month).append('-')
        if (day < 10) sb.append('0')
        sb.append(day).append('T')
        if (hour < 10) sb.append('0')
        sb.append(hour).append(':')
        if (minute < 10) sb.append('0')
        sb.append(minute).append(':')
        if (second < 10) sb.append('0')
        sb.append(second).append('.')
        if (millis < 100) sb.append('0')
        if (millis < 10) sb.append('0')
        sb.append(millis).append('Z')
        return sb.toString()
    }

    fun log(
        tag: String,
        message: String,
        level: String = "info",
        fields: Map<String, Any?>? = null
    ) {
        var cleanMsg = message.replace(ansiRegex, "").trim()
        if (cleanMsg.isEmpty()) return

        val normalizedTag = if (tag.equals("Error", ignoreCase = true)) "Service" else tag.trim().ifEmpty { "App" }
        val cleanFields = mutableMapOf<String, Any>()
        fields?.forEach { (k, v) ->
            if (v != null) cleanFields[k] = v
        }

        var explicitLevel = level
        val sbMatch = singBoxPrefixRegex.matchEntire(cleanMsg)
        if (sbMatch != null) {
            explicitLevel = sbMatch.groupValues[1]
            val sbTick = sbMatch.groupValues[2]
            if (sbTick.isNotEmpty()) {
                cleanFields.putIfAbsent("tick", sbTick)
            }
            cleanMsg = sbMatch.groupValues[3].trim()
        }

        if (normalizedTag.equals("box", ignoreCase = true) || sbMatch != null) {
            val connMatch = singBoxConnRegex.matchEntire(cleanMsg)
            if (connMatch != null) {
                cleanFields.putIfAbsent("conn", connMatch.groupValues[1])
                cleanFields.putIfAbsent("elapsed", connMatch.groupValues[2])
                cleanMsg = connMatch.groupValues[3].trim()
            }
            val compMatch = singBoxComponentRegex.matchEntire(cleanMsg)
            if (compMatch != null) {
                cleanFields.putIfAbsent("component", compMatch.groupValues[1])
                cleanMsg = compMatch.groupValues[2].trim()
            }
        }

        val normalizedLevel = normalizeLevel(explicitLevel, tag, cleanMsg, hasExplicitPrefix = sbMatch != null)
        val category = inferCategory(normalizedTag, cleanMsg, cleanFields["component"]?.toString())
        val ts = fastUtcIsoNow()

        val entry = linkedMapOf<String, Any>(
            "ts" to ts,
            "level" to normalizedLevel,
            "category" to category,
            "tag" to normalizedTag,
            "msg" to cleanMsg
        )
        if (cleanFields.isNotEmpty()) {
            entry["fields"] = cleanFields
        }

        logToAndroidLogcat(normalizedLevel, normalizedTag, cleanMsg, cleanFields)
        appendEntry(entry, emitToFlutter = true)
    }

    fun appendExternalLog(rawEntry: Map<*, *>) {
        val ts = (rawEntry["ts"] as? String)?.takeIf { it.isNotBlank() }
            ?: fastUtcIsoNow()
        val tag = (rawEntry["tag"] as? String)?.trim()?.ifEmpty { "App" } ?: "App"
        val msg = (rawEntry["msg"] as? String)?.replace(ansiRegex, "")?.trim() ?: ""
        if (msg.isEmpty()) return

        val level = normalizeLevel(rawEntry["level"] as? String ?: "info", tag, msg)
        val category = (rawEntry["category"] as? String)?.trim()?.ifEmpty { null }
            ?: inferCategory(tag, msg)

        val cleanFields = mutableMapOf<String, Any>()
        val rawFields = rawEntry["fields"]
        if (rawFields is Map<*, *>) {
            rawFields.forEach { (k, v) ->
                if (k != null && v != null) {
                    cleanFields[k.toString()] = v
                }
            }
        }

        val entry = linkedMapOf<String, Any>(
            "ts" to ts,
            "level" to level,
            "category" to category,
            "tag" to tag,
            "msg" to msg
        )
        if (cleanFields.isNotEmpty()) {
            entry["fields"] = cleanFields
        }

        appendEntry(entry, emitToFlutter = false)
    }

    private fun appendEntry(entry: Map<String, Any>, emitToFlutter: Boolean) {
        synchronized(logLock) {
            logHistory.addLast(entry)
            if (logHistory.size > MAX_LOGS) {
                logHistory.removeFirst()
            }
        }

        if (logFile != null) {
            val isError = entry["level"] == "error"
            var shouldFlushNow = false
            synchronized(fileQueueLock) {
                pendingFileEntries.add(entry)
                if (isError || pendingFileEntries.size >= FILE_FLUSH_BATCH_SIZE) {
                    shouldFlushNow = true
                    scheduledFileFlush?.cancel(false)
                    scheduledFileFlush = null
                } else if (scheduledFileFlush == null) {
                    scheduledFileFlush = fileExecutor.schedule(
                        { flushPendingFileEntries() },
                        FILE_FLUSH_DELAY_MS,
                        TimeUnit.MILLISECONDS
                    )
                }
            }
            if (shouldFlushNow) {
                fileExecutor.execute { flushPendingFileEntries() }
            }
        }

        if (emitToFlutter && isAppInForeground && eventSink != null) {
            synchronized(pendingLogsLock) {
                pendingLogs.add(entry)
                if (!isFlushScheduled) {
                    isFlushScheduled = true
                    mainHandler.postDelayed(flushLogsRunnable, 150)
                }
            }
        }
    }

    fun flushDiskNow() {
        synchronized(fileQueueLock) {
            scheduledFileFlush?.cancel(false)
            scheduledFileFlush = null
            if (pendingFileEntries.isEmpty()) return
        }
        fileExecutor.execute { flushPendingFileEntries() }
    }

    private fun flushPendingFileEntries() {
        val batch = synchronized(fileQueueLock) {
            scheduledFileFlush = null
            if (pendingFileEntries.isEmpty()) return
            val copy = ArrayList(pendingFileEntries)
            pendingFileEntries.clear()
            copy
        }
        val targetFile = logFile ?: return
        try {
            BufferedWriter(FileWriter(targetFile, true)).use { writer ->
                for (item in batch) {
                    writer.write(toJsonString(item))
                    writer.newLine()
                }
            }
            writeCounter += batch.size
            if (writeCounter >= 200) {
                writeCounter = 0
                if (targetFile.length() > 2 * 1024 * 1024) {
                    pruneLogFile(targetFile)
                }
            }
        } catch (_: Exception) {}
    }

    private fun logToAndroidLogcat(
        level: String,
        tag: String,
        msg: String,
        fields: Map<String, Any>
    ) {
        // Only forward warnings and errors to Android logcat; all entries remain
        // available in memory, EventSink, and linkpc.log for full in-app viewing.
        if (level != "error" && level != "warn") return
        val suffix = if (fields.isEmpty()) "" else " | " + fields.entries.joinToString(", ") { "${it.key}=${it.value}" }
        val line = "[$tag] $msg$suffix"
        when (level) {
            "error" -> android.util.Log.e("linkpc", line)
            "warn" -> android.util.Log.w("linkpc", line)
        }
    }

    private fun normalizeLevel(
        rawLevel: String,
        tag: String,
        msg: String,
        hasExplicitPrefix: Boolean = false
    ): String {
        val l = rawLevel.trim().lowercase(Locale.US)
        if (l == "error" || l == "err" || l == "fatal" || l == "panic") return "error"
        if (l == "warn" || l == "warning") return "warn"
        if (l == "debug" || l == "trace") return "debug"
        if (hasExplicitPrefix && l == "info") return "info"

        if (tag.equals("Error", ignoreCase = true)) return "error"
        val lower = msg.lowercase(Locale.US)
        val hasError = (lower.contains("error") && !lower.contains("noerror")) ||
            lower.contains("ошибка") ||
            lower.contains("fatal") ||
            lower.contains("panic") ||
            lower.contains("критическая")
        if (hasError) return "error"
        if (lower.contains("warn") || lower.contains("предупреждение") || lower.contains("переподключение")) {
            return "warn"
        }
        return "info"
    }

    private fun inferCategory(tag: String, msg: String, component: String? = null): String {
        val t = tag.trim().lowercase(Locale.US)
        val comp = (component ?: "").trim().lowercase(Locale.US)
        val m = msg.lowercase(Locale.US)

        if (t == "box") {
            return if (isSingBoxNetworkEntry(comp, m)) "network" else "core"
        }

        return when (t) {
            "core", "router" -> "core"
            "network", "tun", "socket", "dns" -> "network"
            "speedtest", "ping", "api", "telemetry" -> "telemetry"
            "system", "app", "storage" -> "system"
            "service", "client", "status", "tunnel" -> "service"
            else -> {
                when {
                    m.contains("tun") || m.contains("маршрут") || m.contains("интерфейс") -> "network"
                    m.contains("sing-box") || m.contains("libbox") -> "core"
                    else -> "service"
                }
            }
        }
    }

    private fun isSingBoxNetworkEntry(comp: String, msg: String): Boolean {
        if (comp.startsWith("inbound/") ||
            comp.startsWith("outbound/") ||
            comp.startsWith("dns") ||
            comp.startsWith("network") ||
            comp.startsWith("tun") ||
            comp.startsWith("socket") ||
            comp.startsWith("connection")
        ) {
            return true
        }
        return msg.startsWith("inbound connection") ||
            msg.startsWith("inbound packet connection") ||
            msg.startsWith("outbound connection") ||
            msg.startsWith("outbound packet connection") ||
            msg.startsWith("open connection") ||
            msg.startsWith("exchanged ") ||
            msg.startsWith("lookup ")
    }

    private fun toJsonString(entry: Map<String, Any>): String {
        val json = JSONObject()
        entry.forEach { (k, v) ->
            if (v is Map<*, *>) {
                val nested = JSONObject()
                v.forEach { (fk, fv) ->
                    if (fk != null && fv != null) nested.put(fk.toString(), fv)
                }
                json.put(k, nested)
            } else {
                json.put(k, v)
            }
        }
        return json.toString()
    }

    private fun parseStoredLine(line: String): Map<String, Any> {
        if (line.startsWith("{") && line.endsWith("}")) {
            try {
                val obj = JSONObject(line)
                val map = linkedMapOf<String, Any>()
                obj.keys().forEach { key ->
                    val value = obj.opt(key)
                    if (value != null && value != JSONObject.NULL) {
                        if (value is JSONObject) {
                            val nested = linkedMapOf<String, Any>()
                            value.keys().forEach { nk ->
                                val nv = value.opt(nk)
                                if (nv != null && nv != JSONObject.NULL) {
                                    nested[nk] = nv
                                }
                            }
                            map[key] = nested
                        } else {
                            map[key] = value
                        }
                    }
                }
                if (map.containsKey("msg")) return map
            } catch (_: Exception) {}
        }

        val match = legacyLineRegex.matchEntire(line)
        val ts = match?.groupValues?.getOrNull(1)?.takeIf { it.isNotBlank() }
            ?: fastUtcIsoNow()
        val tag = match?.groupValues?.getOrNull(2)?.takeIf { it.isNotBlank() } ?: "App"
        val msg = match?.groupValues?.getOrNull(3)?.takeIf { it.isNotBlank() } ?: line
        return linkedMapOf(
            "ts" to ts,
            "level" to normalizeLevel("info", tag, msg),
            "category" to inferCategory(tag, msg),
            "tag" to tag,
            "msg" to msg
        )
    }

    private fun pruneLogFile(file: File) {
        try {
            val lines = file.readLines()
            if (lines.size > MAX_LOGS) {
                val kept = lines.subList(lines.size - MAX_LOGS / 2, lines.size)
                file.writeText(kept.joinToString("\n") + "\n")
            }
        } catch (_: Exception) {}
    }

    fun sendStatus(status: String, connectedTime: Long = 0L, emitLog: Boolean = true, isSync: Boolean = false) {
        val effectiveTime = if (connectedTime > 0) connectedTime else LinkpcVpnService.connectedTimeMillis
        if (emitLog && status != lastLoggedStatus) {
            lastLoggedStatus = status
            log(
                tag = "Status",
                message = "Состояние VPN изменено: $status",
                level = if (status == "error") "error" else "info",
                fields = buildMap {
                    put("state", status)
                    if (effectiveTime > 0) put("connectedTime", effectiveTime)
                }
            )
        }
        mainHandler.post {
            try {
                val map = mutableMapOf<String, Any>(
                    "type" to "status",
                    "state" to status
                )
                if (status == "connected" && effectiveTime > 0) {
                    map["connected_time"] = effectiveTime
                }
                if (isSync) {
                    map["sync"] = true
                }
                eventSink?.success(map)
            } catch (_: Exception) {}
        }
    }

    fun sendTraffic(upSpeed: Long, downSpeed: Long, totalUp: Long, totalDown: Long) {
        lastUpSpeed = upSpeed
        lastDownSpeed = downSpeed
        lastTotalUp = totalUp
        lastTotalDown = totalDown
        if (!isAppInForeground || eventSink == null) return

        val now = android.os.SystemClock.elapsedRealtime()
        if (now - lastTrafficDispatchTime < 250) return
        lastTrafficDispatchTime = now

        mainHandler.post {
            try {
                eventSink?.success(
                    mapOf(
                        "type" to "traffic",
                        "up_speed" to upSpeed,
                        "down_speed" to downSpeed,
                        "total_up" to totalUp,
                        "total_down" to totalDown
                    )
                )
            } catch (_: Exception) {}
        }
    }

    fun getLogs(): List<Map<String, Any>> {
        synchronized(logLock) {
            if (logHistory.isEmpty()) {
                val file = logFile
                if (file != null && file.exists() && file.length() > 0) {
                    try {
                        val lines = file.readLines()
                        val start = if (lines.size > MAX_LOGS) lines.size - MAX_LOGS else 0
                        for (i in start until lines.size) {
                            val l = lines[i].trim()
                            if (l.isNotEmpty()) {
                                logHistory.addLast(parseStoredLine(l))
                            }
                        }
                    } catch (_: Exception) {}
                }
            }
            return ArrayList(logHistory)
        }
    }

    fun clear() {
        synchronized(logLock) {
            logHistory.clear()
        }
        synchronized(fileQueueLock) {
            pendingFileEntries.clear()
            scheduledFileFlush?.cancel(false)
            scheduledFileFlush = null
        }
        val targetFile = logFile
        if (targetFile != null) {
            fileExecutor.execute {
                try {
                    if (targetFile.exists()) targetFile.writeText("")
                } catch (_: Exception) {}
            }
        }
        log("System", "Журнал диагностики очищен", level = "info")
    }
}
