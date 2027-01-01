import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import '../models/log_entry.dart';

class LogService {
  static const int maxEntries = 1500;
  static const int _maxFileBytes = 2 * 1024 * 1024;
  static const int _fileFlushBatchSize = 48;
  static const Duration _fileFlushDelay = Duration(milliseconds: 400);

  static final StreamController<LogEntry> _controller = StreamController<LogEntry>.broadcast();
  static final List<LogEntry> _entries = [];
  static final List<LogEntry> _pendingFileEntries = [];
  static Timer? _fileFlushTimer;
  static File? _localFile;
  static Future<void> _fileOpChain = Future.value();
  static int _writeCount = 0;
  static bool _initialized = false;

  static Stream<LogEntry> get stream => _controller.stream;
  static List<LogEntry> get entries => List.unmodifiable(_entries);
  static String? get localLogFilePath => _localFile?.path;

  static List<LogEntry> get recentEntries {
    if (_entries.isEmpty) return const [];
    return _entries.length > 5
        ? _entries.sublist(_entries.length - 5)
        : List.unmodifiable(_entries);
  }

  static Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    if (Platform.isAndroid) return;

    try {
      final dir = await getApplicationSupportDirectory();
      final file = File('${dir.path}${Platform.pathSeparator}linkpc.log');
      if (!file.parent.existsSync()) {
        await file.parent.create(recursive: true);
      }
      _localFile = file;

      if (file.existsSync() && file.lengthSync() > 0 && _entries.isEmpty) {
        final lines = await file.readAsLines();
        final start = lines.length > maxEntries ? lines.length - maxEntries : 0;
        for (int i = start; i < lines.length; i++) {
          final line = lines[i].trim();
          if (line.isNotEmpty) {
            _entries.add(LogEntry.parse(line));
          }
        }
      }
    } catch (_) {}
  }

  static LogEntry log(
    String message, {
    LogLevel level = LogLevel.info,
    String tag = 'App',
    LogCategory? category,
    Map<String, dynamic>? fields,
    MethodChannel? androidChannel,
  }) {
    final entry = LogEntry(
      level: level,
      category: category ?? LogCategory.infer(tag: tag, message: message),
      tag: tag,
      message: LogEntry.stripAnsi(message).trim(),
      fields: fields,
    );

    _appendEntry(entry);

    if (Platform.isAndroid && androidChannel != null) {
      androidChannel.invokeMethod('writeLog', entry.toJson()).catchError((_) {});
    } else {
      _enqueueFileWrite(entry);
    }

    return entry;
  }

  static LogEntry logRaw(
    String rawLine, {
    LogLevel? defaultLevel,
    String? defaultTag,
    LogCategory? defaultCategory,
    MethodChannel? androidChannel,
  }) {
    final entry = LogEntry.parse(
      rawLine,
      defaultLevel: defaultLevel,
      defaultTag: defaultTag,
      defaultCategory: defaultCategory,
    );

    _appendEntry(entry);

    if (Platform.isAndroid && androidChannel != null) {
      androidChannel.invokeMethod('writeLog', entry.toJson()).catchError((_) {});
    } else {
      _enqueueFileWrite(entry);
    }

    return entry;
  }

  static void ingestNativeItem(dynamic rawItem) {
    final entry = LogEntry.parse(rawItem);
    _appendEntry(entry);
  }

  static void ingestNativeBatch(List<dynamic> rawItems) {
    if (rawItems.isEmpty) return;
    for (final item in rawItems) {
      final entry = LogEntry.parse(item);
      _appendEntry(entry);
    }
  }

  static List<LogEntry> replaceWithNativeLogs(List<dynamic> rawItems) {
    final parsed = rawItems.map((item) => LogEntry.parse(item)).toList();
    _entries.clear();
    if (parsed.length > maxEntries) {
      _entries.addAll(parsed.sublist(parsed.length - maxEntries));
    } else {
      _entries.addAll(parsed);
    }
    return List.unmodifiable(_entries);
  }

  static Future<void> clear({MethodChannel? androidChannel}) async {
    _entries.clear();
    if (Platform.isAndroid && androidChannel != null) {
      try {
        await androidChannel.invokeMethod('clearLogs');
        return;
      } catch (_) {}
    } else {
      _fileFlushTimer?.cancel();
      _fileFlushTimer = null;
      _pendingFileEntries.clear();
      final file = _localFile;
      if (file != null) {
        _fileOpChain = _fileOpChain.then((_) async {
          try {
            if (file.existsSync()) {
              await file.writeAsString('');
            }
          } catch (_) {}
        });
        await _fileOpChain;
      }
    }

    log(
      'Журнал диагностики очищен',
      level: LogLevel.info,
      tag: 'System',
      category: LogCategory.system,
    );
  }

  static Future<void> flush() async {
    _fileFlushTimer?.cancel();
    _fileFlushTimer = null;
    _flushPendingFileWrites();
    try {
      await _fileOpChain;
    } catch (_) {}
  }

  static void _appendEntry(LogEntry entry) {
    _entries.add(entry);
    if (_entries.length > maxEntries) {
      _entries.removeRange(0, _entries.length - maxEntries);
    }
    _controller.add(entry);
  }

  static void _enqueueFileWrite(LogEntry entry) {
    if (_localFile == null) return;
    _pendingFileEntries.add(entry);
    if (entry.level == LogLevel.error || _pendingFileEntries.length >= _fileFlushBatchSize) {
      _fileFlushTimer?.cancel();
      _fileFlushTimer = null;
      _flushPendingFileWrites();
      return;
    }
    _fileFlushTimer ??= Timer(_fileFlushDelay, () {
      _fileFlushTimer = null;
      _flushPendingFileWrites();
    });
  }

  static void _flushPendingFileWrites() {
    final file = _localFile;
    if (file == null || _pendingFileEntries.isEmpty) return;

    final batch = List<LogEntry>.from(_pendingFileEntries);
    _pendingFileEntries.clear();

    _fileOpChain = _fileOpChain.then((_) async {
      try {
        final payload = '${batch.map((e) => e.toJsonLine()).join('\n')}\n';
        await file.writeAsString(payload, mode: FileMode.append, flush: false);
        _writeCount += batch.length;
        if (_writeCount >= 200) {
          _writeCount = 0;
          if (file.existsSync() && file.lengthSync() > _maxFileBytes) {
            final lines = await file.readAsLines();
            if (lines.length > maxEntries) {
              final kept = lines.sublist(lines.length - (maxEntries ~/ 2));
              await file.writeAsString('${kept.join('\n')}\n');
            }
          }
        }
      } catch (_) {}
    });
  }
}
