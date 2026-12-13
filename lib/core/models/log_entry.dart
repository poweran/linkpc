import 'dart:convert';

enum LogLevel {
  debug,
  info,
  warn,
  error;

  String get shortLabel {
    switch (this) {
      case LogLevel.debug:
        return 'DBG';
      case LogLevel.info:
        return 'INF';
      case LogLevel.warn:
        return 'WRN';
      case LogLevel.error:
        return 'ERR';
    }
  }

  String get label {
    switch (this) {
      case LogLevel.debug:
        return 'DEBUG';
      case LogLevel.info:
        return 'INFO';
      case LogLevel.warn:
        return 'WARN';
      case LogLevel.error:
        return 'ERROR';
    }
  }

  static LogLevel fromString(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'trace':
      case 'debug':
      case 'dbg':
        return LogLevel.debug;
      case 'warn':
      case 'warning':
      case 'wrn':
        return LogLevel.warn;
      case 'error':
      case 'err':
      case 'fatal':
      case 'panic':
        return LogLevel.error;
      default:
        return LogLevel.info;
    }
  }
}

enum LogCategory {
  core,
  network,
  service,
  telemetry,
  system;

  String get label {
    switch (this) {
      case LogCategory.core:
        return 'ЯДРО';
      case LogCategory.network:
        return 'СЕТЬ / TUN';
      case LogCategory.service:
        return 'СЕРВИС';
      case LogCategory.telemetry:
        return 'ТЕЛЕМЕТРИЯ';
      case LogCategory.system:
        return 'СИСТЕМА';
    }
  }

  static LogCategory fromString(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'core':
      case 'box':
        return LogCategory.core;
      case 'network':
      case 'tun':
      case 'socket':
        return LogCategory.network;
      case 'service':
      case 'client':
      case 'status':
      case 'tunnel':
        return LogCategory.service;
      case 'telemetry':
      case 'speedtest':
      case 'ping':
      case 'api':
        return LogCategory.telemetry;
      case 'system':
      case 'app':
        return LogCategory.system;
      default:
        return LogCategory.service;
    }
  }

  static LogCategory infer({required String tag, String message = '', String? component}) {
    final t = tag.trim().toLowerCase();
    final comp = (component ?? '').trim().toLowerCase();
    final m = message.toLowerCase();

    if (t == 'box') {
      if (_isSingBoxNetworkEntry(comp, m)) {
        return LogCategory.network;
      }
      return LogCategory.core;
    }
    if (t == 'core' || t == 'router') {
      return LogCategory.core;
    }
    if (t == 'network' || t == 'tun' || t == 'socket' || t == 'dns') {
      return LogCategory.network;
    }
    if (t == 'speedtest' || t == 'ping' || t == 'api' || t == 'telemetry') {
      return LogCategory.telemetry;
    }
    if (t == 'system' || t == 'app' || t == 'storage') {
      return LogCategory.system;
    }
    if (t == 'service' || t == 'client' || t == 'status' || t == 'tunnel') {
      return LogCategory.service;
    }

    if (m.contains('tun') || m.contains('interface') || m.contains('интерфейс') || m.contains('маршрут')) {
      return LogCategory.network;
    }
    if (m.contains('sing-box') || m.contains('libbox') || m.contains('inbound/') || m.contains('outbound/')) {
      return LogCategory.core;
    }
    return LogCategory.service;
  }

  static bool _isSingBoxNetworkEntry(String comp, String msg) {
    if (comp.startsWith('inbound/') ||
        comp.startsWith('outbound/') ||
        comp.startsWith('dns') ||
        comp.startsWith('network') ||
        comp.startsWith('tun') ||
        comp.startsWith('socket') ||
        comp.startsWith('connection')) {
      return true;
    }
    return msg.startsWith('inbound connection') ||
        msg.startsWith('inbound packet connection') ||
        msg.startsWith('inbound dns ') ||
        msg.startsWith('outbound connection') ||
        msg.startsWith('outbound packet connection') ||
        msg.startsWith('outbound multiplex ') ||
        msg.startsWith('open connection') ||
        msg.startsWith('exchanged ') ||
        msg.startsWith('cached ') ||
        msg.startsWith('lookup ');
  }
}

class LogEntry {
  static int _nextId = 1;
  static final RegExp _ansiRegex = RegExp(r'\x1B\[[0-9;?]*[A-Za-z]');
  static final RegExp _legacyBracketRegex = RegExp(r'^\[([^\]]+)\](?:\[([^\]]+)\])?\s*(.*)$');
  static final RegExp _singBoxPrefixRegex = RegExp(
    r'^(?:([+-]\d{4}\s+\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2})\s+)?(TRACE|DEBUG|INFO|WARN|WARNING|ERROR|FATAL|PANIC)(?:\[(\d+)\])?\s*(.*)$',
    caseSensitive: false,
  );
  static final RegExp _singBoxConnRegex = RegExp(r'^\[(\d+)\s+([^\]]+)\]\s*(.*)$');
  static final RegExp _singBoxComponentRegex = RegExp(r'^([a-zA-Z0-9_/-]+(?:\[[^\]]+\])?):\s+(.*)$');
  static final RegExp _timeOnlyRegex = RegExp(r'^(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,3}))?$');

  final int id;
  final DateTime timestamp;
  final LogLevel level;
  final LogCategory category;
  final String tag;
  final String message;
  final Map<String, dynamic> fields;

  LogEntry({
    int? id,
    DateTime? timestamp,
    required this.level,
    required this.category,
    required this.tag,
    required this.message,
    Map<String, dynamic>? fields,
  })  : id = id ?? _nextId++,
        timestamp = timestamp ?? DateTime.now(),
        fields = fields == null || fields.isEmpty ? const {} : Map.unmodifiable(fields);

  late final String formattedTime = _computeFormattedTime();
  late final String shortTime = formattedTime.substring(0, 8);

  String _computeFormattedTime() {
    final local = timestamp.toLocal();
    final h = local.hour.toString().padLeft(2, '0');
    final m = local.minute.toString().padLeft(2, '0');
    final s = local.second.toString().padLeft(2, '0');
    final ms = local.millisecond.toString().padLeft(3, '0');
    return '$h:$m:$s.$ms';
  }

  Map<String, dynamic> toJson() {
    return {
      'ts': timestamp.toUtc().toIso8601String(),
      'level': level.name,
      'category': category.name,
      'tag': tag,
      'msg': message,
      if (fields.isNotEmpty) 'fields': fields,
    };
  }

  String toJsonLine() => jsonEncode(toJson());

  String toFormattedLine() {
    final fieldsSuffix = fields.isEmpty
        ? ''
        : ' | ${fields.entries.map((e) => '${e.key}=${e.value}').join(', ')}';
    return '[$formattedTime] [${level.label}] [$tag] $message$fieldsSuffix';
  }

  static String stripAnsi(String input) => input.replaceAll(_ansiRegex, '');

  factory LogEntry.fromMap(Map<dynamic, dynamic> map, {int? id}) {
    final tsRaw = map['ts'] ?? map['timestamp'];
    DateTime parsedTs = DateTime.now();
    if (tsRaw is int) {
      parsedTs = DateTime.fromMillisecondsSinceEpoch(tsRaw);
    } else if (tsRaw is String && tsRaw.isNotEmpty) {
      parsedTs = DateTime.tryParse(tsRaw) ?? _parseTimeOnly(tsRaw) ?? DateTime.now();
    }

    final rawMsg = stripAnsi((map['msg'] ?? map['message'] ?? '').toString()).trim();
    final rawTag = (map['tag'] ?? map['source'] ?? 'App').toString().trim();
    final tag = rawTag.isEmpty ? 'App' : rawTag;

    var level = map['level'] != null
        ? LogLevel.fromString(map['level'].toString())
        : _inferLevel(tag, rawMsg);

    var category = map['category'] != null
        ? LogCategory.fromString(map['category'].toString())
        : LogCategory.infer(tag: tag, message: rawMsg);

    final fields = <String, dynamic>{};
    final rawFields = map['fields'] ?? map['meta'];
    if (rawFields is Map) {
      for (final entry in rawFields.entries) {
        if (entry.value != null) {
          fields[entry.key.toString()] = entry.value;
        }
      }
    }

    var msg = rawMsg;
    final sbMatch = _singBoxPrefixRegex.firstMatch(msg);
    if (sbMatch != null) {
      final sbLevel = sbMatch.group(2);
      final sbTick = sbMatch.group(3);
      final sbRest = sbMatch.group(4)?.trim() ?? '';

      if (sbLevel != null) {
        level = LogLevel.fromString(sbLevel);
      }
      if (sbTick != null && sbTick.isNotEmpty) {
        fields.putIfAbsent('tick', () => sbTick);
      }
      msg = _extractSingBoxContext(sbRest, fields);
    } else if (tag.toLowerCase() == 'box' && !fields.containsKey('component')) {
      msg = _extractSingBoxContext(msg, fields);
    }

    if (tag.toLowerCase() == 'box') {
      category = LogCategory.infer(
        tag: tag,
        message: msg.isEmpty ? rawMsg : msg,
        component: fields['component']?.toString(),
      );
    }

    return LogEntry(
      id: id,
      timestamp: parsedTs,
      level: level,
      category: category,
      tag: tag,
      message: msg.isEmpty ? rawMsg : msg,
      fields: fields,
    );
  }

  static String _extractSingBoxContext(String input, Map<String, dynamic> fields) {
    var rest = input;
    final connMatch = _singBoxConnRegex.firstMatch(rest);
    if (connMatch != null) {
      fields.putIfAbsent('conn', () => connMatch.group(1));
      fields.putIfAbsent('elapsed', () => connMatch.group(2));
      rest = connMatch.group(3)?.trim() ?? '';
    }
    final compMatch = _singBoxComponentRegex.firstMatch(rest);
    if (compMatch != null) {
      fields.putIfAbsent('component', () => compMatch.group(1));
      rest = compMatch.group(2)?.trim() ?? rest;
    }
    return rest;
  }

  static LogEntry parse(
    dynamic input, {
    int? id,
    LogLevel? defaultLevel,
    String? defaultTag,
    LogCategory? defaultCategory,
  }) {
    if (input is Map) {
      return LogEntry.fromMap(input, id: id);
    }

    final cleaned = stripAnsi(input.toString()).trim();
    if (cleaned.startsWith('{') && cleaned.endsWith('}')) {
      try {
        final decoded = jsonDecode(cleaned);
        if (decoded is Map<String, dynamic>) {
          return LogEntry.fromMap(decoded, id: id);
        }
      } catch (_) {}
    }

    DateTime ts = DateTime.now();
    String tag = defaultTag ?? 'App';
    String msg = cleaned;
    LogLevel? detectedLevel = defaultLevel;
    final fields = <String, dynamic>{};

    // 1. Check bracketed prefixes: [12:34:56.789][Tag] message or [Tag]: message
    final bracketMatch = _legacyBracketRegex.firstMatch(msg);
    if (bracketMatch != null) {
      final first = bracketMatch.group(1)?.trim() ?? '';
      final second = bracketMatch.group(2)?.trim();
      final rest = bracketMatch.group(3)?.trim() ?? '';

      final maybeTime = _parseTimeOnly(first) ?? DateTime.tryParse(first);
      if (maybeTime != null) {
        ts = maybeTime;
        if (second != null && second.isNotEmpty) {
          tag = second;
        }
        msg = rest;
      } else if (first.isNotEmpty) {
        tag = first;
        if (second != null && second.isNotEmpty) {
          fields['subtag'] = second;
        }
        msg = rest.startsWith(':') ? rest.substring(1).trim() : rest;
      }
    }

    // 2. Check sing-box format inside msg (e.g. "+0400 2026-11-30 19:01:02 INFO [12 0ms] router: ...")
    final sbMatch = _singBoxPrefixRegex.firstMatch(msg);
    if (sbMatch != null) {
      final sbTime = sbMatch.group(1);
      final sbLevel = sbMatch.group(2);
      final sbTick = sbMatch.group(3);
      var sbRest = sbMatch.group(4)?.trim() ?? '';

      if (sbTime != null) {
        ts = _parseSingBoxTimestamp(sbTime) ?? ts;
      }
      if (sbLevel != null) {
        detectedLevel = LogLevel.fromString(sbLevel);
      }
      if (sbTick != null && sbTick.isNotEmpty) {
        fields['tick'] = sbTick;
      }

      msg = _extractSingBoxContext(sbRest, fields);
      if (tag == 'App' || tag.toLowerCase() == 'core') {
        tag = 'box';
      }
    } else if (tag == 'box') {
      // Also inspect sing-box connection/component prefix if it came via libbox CommandClient without INFO prefix
      msg = _extractSingBoxContext(msg, fields);
    }

    if (tag.toLowerCase() == 'error') {
      detectedLevel = LogLevel.error;
    }

    final finalLevel = detectedLevel ?? _inferLevel(tag, msg);
    final finalCategory = defaultCategory ??
        LogCategory.infer(
          tag: tag,
          message: msg,
          component: fields['component']?.toString(),
        );

    return LogEntry(
      id: id,
      timestamp: ts,
      level: finalLevel,
      category: finalCategory,
      tag: tag,
      message: msg.isEmpty ? cleaned : msg,
      fields: fields,
    );
  }

  static LogLevel _inferLevel(String tag, String message) {
    final t = tag.toLowerCase();
    final lower = message.toLowerCase();
    final hasErrorWord = (lower.contains('error') && !lower.contains('noerror')) ||
        lower.contains('ошибка') ||
        lower.contains('[err]') ||
        lower.contains('fatal') ||
        lower.contains('panic') ||
        lower.contains('exception') ||
        lower.contains('критическая') ||
        t == 'error';
    if (hasErrorWord) return LogLevel.error;

    if (lower.contains('warn') ||
        lower.contains('предупреждение') ||
        lower.contains('⚠️') ||
        lower.contains('отклонена') ||
        lower.contains('переподключение')) {
      return LogLevel.warn;
    }
    if (lower.contains('debug') || lower.contains('trace')) {
      return LogLevel.debug;
    }
    return LogLevel.info;
  }

  static DateTime? _parseTimeOnly(String raw) {
    final m = _timeOnlyRegex.firstMatch(raw.trim());
    if (m == null) return null;
    final now = DateTime.now();
    final hour = int.tryParse(m.group(1)!) ?? 0;
    final min = int.tryParse(m.group(2)!) ?? 0;
    final sec = int.tryParse(m.group(3)!) ?? 0;
    final msRaw = m.group(4) ?? '0';
    final ms = int.tryParse(msRaw.padRight(3, '0')) ?? 0;
    return DateTime(now.year, now.month, now.day, hour, min, sec, ms);
  }

  static DateTime? _parseSingBoxTimestamp(String raw) {
    // Format: "+0400 2026-11-30 19:01:02"
    final parts = raw.trim().split(RegExp(r'\s+'));
    if (parts.length == 3) {
      final tz = parts[0];
      final date = parts[1];
      final time = parts[2];
      return DateTime.tryParse('${date}T$time$tz');
    }
    return DateTime.tryParse(raw);
  }

  bool matches({
    Set<LogLevel>? levels,
    Set<LogCategory>? categories,
    String query = '',
  }) {
    if (levels != null && levels.isNotEmpty && !levels.contains(level)) {
      return false;
    }
    if (categories != null && categories.isNotEmpty && !categories.contains(category)) {
      return false;
    }
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return true;

    if (message.toLowerCase().contains(q)) return true;
    if (tag.toLowerCase().contains(q)) return true;
    if (level.label.toLowerCase().contains(q)) return true;
    if (category.label.toLowerCase().contains(q)) return true;
    if (formattedTime.toLowerCase().contains(q)) return true;
    for (final entry in fields.entries) {
      if (entry.key.toLowerCase().contains(q)) return true;
      if (entry.value.toString().toLowerCase().contains(q)) return true;
    }
    return false;
  }
}
