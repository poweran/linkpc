import '../models/log_entry.dart';

/// A single dynamic parameter extracted from a log message template.
class ExtractedParam {
  const ExtractedParam(this.key, this.value);

  final String key;
  final String value;
}

/// Normalized template and extracted parameter list for a log message.
class MessagePattern {
  const MessagePattern({
    required this.template,
    required this.slotKeys,
    required this.slotRanges,
    required this.params,
  });

  final String template;
  final List<String> slotKeys;
  final List<(int start, int end)> slotRanges;
  final List<ExtractedParam> params;
}

/// Aggregated latency statistics computed from `elapsed` fields within a group or bucket.
class ElapsedStats {
  const ElapsedStats({
    required this.count,
    required this.minMs,
    required this.maxMs,
    required this.avgMs,
    required this.p50Ms,
  });

  final int count;
  final double minMs;
  final double maxMs;
  final double avgMs;
  final double p50Ms;

  bool get isConstant => (maxMs - minMs).abs() < 0.05;

  String get rangeLabel =>
      isConstant ? formatMs(minMs) : '${formatMs(minMs)}–${formatMs(maxMs)}';

  static final RegExp _durationRegex = RegExp(
    r'^(\d+(?:\.\d+)?)\s*(ns|us|µs|ms|s|m|h)$',
  );

  static double? parseDurationMs(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.isEmpty) return null;
    final m = _durationRegex.firstMatch(trimmed);
    if (m == null) return null;
    final val = double.tryParse(m.group(1)!);
    if (val == null) return null;
    switch (m.group(2)!) {
      case 'ns':
        return val / 1000000.0;
      case 'us':
      case 'µs':
        return val / 1000.0;
      case 'ms':
        return val;
      case 's':
        return val * 1000.0;
      case 'm':
        return val * 60000.0;
      case 'h':
        return val * 3600000.0;
      default:
        return null;
    }
  }

  static String formatMs(double ms) {
    if (ms > 0 && ms < 1.0) {
      return '<1ms';
    }
    if (ms >= 1000.0) {
      final sec = ms / 1000.0;
      return sec >= 10 ? '${sec.toStringAsFixed(1)}s' : '${sec.toStringAsFixed(2)}s';
    }
    return '${ms.round()}ms';
  }

  static ElapsedStats? fromEntries(Iterable<LogEntry> entries) {
    final samples = <double>[];
    for (final entry in entries) {
      final ms = parseDurationMs(entry.fields['elapsed']?.toString());
      if (ms != null) samples.add(ms);
    }
    return fromSamples(samples);
  }

  static ElapsedStats? fromSamples(List<double> samples) {
    if (samples.isEmpty) return null;
    final sorted = List<double>.from(samples)..sort();
    var sum = 0.0;
    for (final s in sorted) {
      sum += s;
    }
    final mid = sorted.length ~/ 2;
    final p50 = sorted.length.isOdd
        ? sorted[mid]
        : (sorted[mid - 1] + sorted[mid]) / 2.0;
    return ElapsedStats(
      count: sorted.length,
      minMs: sorted.first,
      maxMs: sorted.last,
      avgMs: sum / sorted.length,
      p50Ms: p50,
    );
  }
}

/// Correlated breakdown for one distinct primary value inside a [LogGroup].
class LogValueBucket {
  const LogValueBucket({
    required this.key,
    required this.value,
    required this.count,
    required this.share,
    this.elapsedStats,
    this.secondaryValues = const [],
    this.connIds = const [],
    required this.newestTime,
    required this.oldestTime,
  });

  final String key;
  final String value;
  final int count;
  final double share;
  final ElapsedStats? elapsedStats;
  final List<String> secondaryValues;
  final List<String> connIds;
  final String newestTime;
  final String oldestTime;
}

/// Single aligned occurrence within a [LogGroup], preserving full field correlation.
class LogOccurrence {
  const LogOccurrence({
    required this.entry,
    required this.summaryText,
    this.primaryValue,
    this.elapsedMs,
    this.elapsedLabel,
    this.connId,
  });

  final LogEntry entry;
  final String summaryText;
  final String? primaryValue;
  final double? elapsedMs;
  final String? elapsedLabel;
  final String? connId;
}

/// A lossless group of similar [LogEntry] items sharing the same context and
/// parameterized message template.
class LogGroup {
  LogGroup({
    required this.groupKey,
    required this.entries,
    required this.displayMessage,
    required this.commonFields,
    required this.variedFields,
    required this.variedParams,
    this.diagnosticCommonFields = const {},
    this.diagnosticVariedFields = const {},
    this.elapsedStats,
    this.primaryKey,
    this.valueBuckets = const [],
    this.occurrences = const [],
  });

  final String groupKey;

  /// Original entries belonging to this group in newest-first order.
  final List<LogEntry> entries;

  /// Resolved template (constant parameters inlined; exact message when identical).
  final String displayMessage;

  /// Fields identical across every entry in the group (excluding `component`).
  final Map<String, String> commonFields;

  /// Fields that differ across entries in the group: key -> (value -> count).
  final Map<String, Map<String, int>> variedFields;

  /// Message parameters that differ across entries: slot -> (value -> count).
  final Map<String, Map<String, int>> variedParams;

  /// High-signal common fields excluding `component`, `tick`, `conn`, `elapsed`.
  final Map<String, String> diagnosticCommonFields;

  /// High-signal varied fields excluding `component`, `tick`, `conn`, `elapsed`.
  final Map<String, Map<String, int>> diagnosticVariedFields;

  /// Aggregated `elapsed` stats across entries in this group.
  final ElapsedStats? elapsedStats;

  /// Primary varied slot/field key used to build [valueBuckets].
  final String? primaryKey;

  /// Correlated breakdown grouped by [primaryKey], ordered by frequency and latency.
  final List<LogValueBucket> valueBuckets;

  /// Individual occurrences in newest-first order with correlated fields.
  final List<LogOccurrence> occurrences;

  int get count => entries.length;
  LogEntry get newest => entries.first;
  LogEntry get oldest => entries.last;
  LogLevel get level => newest.level;
  LogCategory get category => newest.category;
  String get tag => newest.tag;
  String? get component => newest.fields['component']?.toString();
  String? get singleConnId {
    if (entries.length == 1) {
      final c = entries.first.fields['conn']?.toString();
      return (c != null && c.isNotEmpty) ? c : null;
    }
    final c = commonFields['conn'];
    return (c != null && c.isNotEmpty) ? c : null;
  }

  bool get hasTimeRange =>
      count > 1 && newest.shortTime != oldest.shortTime;
}

class _RawMatch {
  const _RawMatch({
    required this.start,
    required this.end,
    required this.baseKey,
    required this.value,
    this.prefix = '',
  });

  final int start;
  final int end;
  final String baseKey;
  final String value;
  final String prefix;
}

/// Groups repetitive parameterized log messages and formats lossless compact views,
/// correlated breakdowns, and exports without dropping any log information.
class LogCompactor {
  static const Set<String> noiseFieldKeys = {'component', 'tick', 'conn', 'elapsed'};

  static final RegExp _tokenRegex = RegExp(
    r'''(?<pkg>(?<=found package name:\s).+$)|'''
    r'''(?<url>https?:\/\/[^\s"'<>]+)|'''
    r'''(?<uuid>\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b)|'''
    r'''(?<path>(?:[A-Za-z]:\\|\/)(?:[\w.\-]+(?:\/|\\))+[\w.\-]+)|'''
    r'''(?<ipv6>\[[0-9a-fA-F:]+\](?::\d{1,5})?)|'''
    r'''(?<ipv4>\b\d{1,3}(?:\.\d{1,3}){3}(?::\d{1,5})?\b)|'''
    r'''(?<kv>\b([a-zA-Z_][a-zA-Z0-9_]*)=([^\s,;]+))|'''
    r'''(?<size>\b\d+(?:\.\d+)?\s?(?:KiB|MiB|GiB|KB|MB|GB|TB|Kbps|Mbps|Gbps|bps|B)\b)|'''
    r'''(?<dur>\b\d+(?:\.\d+)?\s?(?:ns|us|µs|ms|s|m|h)\b)|'''
    r'''(?<host>\b(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,24}\b(?:\.(?=\s|$)|:\d{1,5}\b)?)|'''
    r'''(?<str>'[^'\n]{2,80}'|"[^"\n]{2,80}")|'''
    r'''(?<num>(?<![\w.])(?:#\d+|\bv?\d+(?:\.\d+)*\b))''',
  );

  static final RegExp _uuidExactRegex = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  static final RegExp _httpSchemeRegex = RegExp(r'^https?://');

  static const int _patternCacheMaxEntries = 2048;
  static final Map<String, MessagePattern> _patternCache = <String, MessagePattern>{};

  static const List<String> _primaryKeyPriority = [
    'pkg',
    'target',
    'domain',
    'url',
    'src',
    'addr',
    'addr#1',
    'ip',
    'uid',
    'path',
    'error',
    'str',
  ];

  /// Extracts a normalized message template and ordered dynamic parameters with
  /// semantic slot names for common network/sing-box events.
  static MessagePattern extractPattern(String message) {
    final cached = _patternCache.remove(message);
    if (cached != null) {
      _patternCache[message] = cached;
      return cached;
    }

    final rawMatches = <_RawMatch>[];
    for (final m in _tokenRegex.allMatches(message)) {
      if (m.namedGroup('pkg') != null) {
        rawMatches.add(_RawMatch(start: m.start, end: m.end, baseKey: 'pkg', value: m.group(0)!.trim()));
      } else if (m.namedGroup('url') != null) {
        rawMatches.add(_RawMatch(start: m.start, end: m.end, baseKey: 'url', value: m.group(0)!));
      } else if (m.namedGroup('uuid') != null) {
        rawMatches.add(_RawMatch(start: m.start, end: m.end, baseKey: 'uuid', value: m.group(0)!));
      } else if (m.namedGroup('path') != null) {
        rawMatches.add(_RawMatch(start: m.start, end: m.end, baseKey: 'path', value: m.group(0)!));
      } else if (m.namedGroup('ipv6') != null || m.namedGroup('ipv4') != null || m.namedGroup('host') != null) {
        rawMatches.add(_RawMatch(start: m.start, end: m.end, baseKey: 'addr', value: m.group(0)!));
      } else if (m.namedGroup('kv') != null) {
        final full = m.group(0)!;
        final eqIdx = full.indexOf('=');
        final key = full.substring(0, eqIdx);
        final val = full.substring(eqIdx + 1);
        rawMatches.add(_RawMatch(
          start: m.start,
          end: m.end,
          baseKey: key,
          value: val,
          prefix: '$key=',
        ));
      } else if (m.namedGroup('size') != null) {
        rawMatches.add(_RawMatch(start: m.start, end: m.end, baseKey: 'size', value: m.group(0)!));
      } else if (m.namedGroup('dur') != null) {
        rawMatches.add(_RawMatch(start: m.start, end: m.end, baseKey: 'dur', value: m.group(0)!));
      } else if (m.namedGroup('str') != null) {
        rawMatches.add(_RawMatch(start: m.start, end: m.end, baseKey: 'str', value: m.group(0)!));
      } else if (m.namedGroup('num') != null) {
        rawMatches.add(_RawMatch(start: m.start, end: m.end, baseKey: 'num', value: m.group(0)!));
      }
    }

    final MessagePattern pattern;
    if (rawMatches.isEmpty) {
      pattern = MessagePattern(
        template: message,
        slotKeys: const [],
        slotRanges: const [],
        params: const [],
      );
    } else {
      final semanticMatches = _applySemanticSlotNames(message, rawMatches);

      final totalCounts = <String, int>{};
      for (final rm in semanticMatches) {
        totalCounts[rm.baseKey] = (totalCounts[rm.baseKey] ?? 0) + 1;
      }

      final seenCounts = <String, int>{};
      final buffer = StringBuffer();
      final slotKeys = <String>[];
      final slotRanges = <(int, int)>[];
      final params = <ExtractedParam>[];
      var cursor = 0;

      for (final rm in semanticMatches) {
        if (rm.start > cursor) {
          buffer.write(message.substring(cursor, rm.start));
        }
        final idx = (seenCounts[rm.baseKey] ?? 0) + 1;
        seenCounts[rm.baseKey] = idx;
        final slotKey = (totalCounts[rm.baseKey]! > 1) ? '${rm.baseKey}#$idx' : rm.baseKey;
        final placeholder = '${rm.prefix}{$slotKey}';
        final placeholderStart = buffer.length + rm.prefix.length;
        buffer.write(placeholder);
        final placeholderEnd = buffer.length;

        slotKeys.add(slotKey);
        slotRanges.add((placeholderStart, placeholderEnd));
        params.add(ExtractedParam(slotKey, rm.value));
        cursor = rm.end;
      }
      if (cursor < message.length) {
        buffer.write(message.substring(cursor));
      }

      pattern = MessagePattern(
        template: buffer.toString(),
        slotKeys: List.unmodifiable(slotKeys),
        slotRanges: List.unmodifiable(slotRanges),
        params: List.unmodifiable(params),
      );
    }

    if (_patternCache.length >= _patternCacheMaxEntries) {
      _patternCache.remove(_patternCache.keys.first);
    }
    _patternCache[message] = pattern;
    return pattern;
  }

  static List<_RawMatch> _applySemanticSlotNames(String message, List<_RawMatch> raw) {
    final lower = message.toLowerCase();

    if (lower.startsWith('found user id:')) {
      return [
        for (int i = 0; i < raw.length; i++)
          i == 0 && raw[i].baseKey == 'num'
              ? _withKey(raw[i], 'uid')
              : raw[i],
      ];
    }

    if (lower.startsWith('outbound connection to ') ||
        lower.startsWith('outbound packet connection to ') ||
        lower.startsWith('outbound multiplex connection to ') ||
        lower.startsWith('outbound multiplex packet connection to ') ||
        lower.startsWith('inbound connection to ') ||
        lower.startsWith('inbound packet connection to ')) {
      return [
        for (int i = 0; i < raw.length; i++)
          i == 0 && raw[i].baseKey == 'addr'
              ? _withKey(raw[i], 'target')
              : raw[i],
      ];
    }

    if (lower.startsWith('inbound connection from ') ||
        lower.startsWith('inbound packet connection from ') ||
        lower.startsWith('inbound dns packet from ')) {
      return [
        for (int i = 0; i < raw.length; i++)
          i == 0 && raw[i].baseKey == 'addr'
              ? _withKey(raw[i], 'src')
              : raw[i],
      ];
    }

    if (lower.startsWith('lookup ')) {
      return [
        for (int i = 0; i < raw.length; i++)
          i == 0 && raw[i].baseKey == 'addr'
              ? _withKey(raw[i], 'domain')
              : raw[i],
      ];
    }

    if (lower.startsWith('exchanged ') || lower.startsWith('cached ')) {
      var addrOrdinal = 0;
      var numOrdinal = 0;
      final isSoa =
          lower.startsWith('exchanged soa ') || lower.startsWith('cached soa ');
      final isAOrAaaa = lower.startsWith('exchanged a ') ||
          lower.startsWith('exchanged aaaa ') ||
          lower.startsWith('cached a ') ||
          lower.startsWith('cached aaaa ');
      return [
        for (final rm in raw)
          if (rm.baseKey == 'addr')
            _withKey(
              rm,
              (() {
                addrOrdinal++;
                if (addrOrdinal == 1) return 'domain';
                if (isAOrAaaa) return 'ip';
                if (isSoa && addrOrdinal == 2) return 'ns';
                if (isSoa && addrOrdinal == 3) return 'mbox';
                return 'answer';
              })(),
            )
          else if (rm.baseKey == 'num')
            _withKey(
              rm,
              (() {
                numOrdinal++;
                if (numOrdinal == 1) return 'ttl';
                return 'num';
              })(),
            )
          else
            rm,
      ];
    }

    return raw;
  }

  static _RawMatch _withKey(_RawMatch rm, String key) {
    return _RawMatch(
      start: rm.start,
      end: rm.end,
      baseKey: key,
      value: rm.value,
      prefix: rm.prefix,
    );
  }

  static bool _isLifecycleBoundary(LogEntry entry) {
    final tagLower = entry.tag.toLowerCase();
    if (tagLower != 'tunnel' && tagLower != 'service' && tagLower != 'vpn') {
      return false;
    }
    final m = entry.message.toLowerCase();
    return m.contains('успешно запущен') ||
        m.contains('туннель остановлен') ||
        m.contains('sing-box started') ||
        m.contains('инициализация туннеля');
  }

  /// Returns the normalized grouping key for [entry] (context + message template),
  /// independent of chronological position or lifecycle epoch.
  static String baseGroupKey(LogEntry entry, [MessagePattern? pattern]) {
    final resolved = pattern ?? extractPattern(entry.message);
    final component = entry.fields['component']?.toString() ?? '';
    return '${entry.level.index}|${entry.category.index}|${entry.tag}|$component|${resolved.template}';
  }

  /// Groups newest-first [entries] by context and parameterized message template.
  ///
  /// When [byTimeline] is `true` (default), groups respect chronological order,
  /// [maxBurstGap], [maxInterveningBuckets], and [splitOnLifecycle].
  /// When [byTimeline] is `false`, all matching entries across the entire input
  /// are combined into a single group ordered by each group's newest entry.
  static List<LogGroup> groupEntries(
    List<LogEntry> newestFirstEntries, {
    Duration maxBurstGap = const Duration(seconds: 90),
    bool splitOnLifecycle = true,
    int? maxInterveningBuckets,
    bool byTimeline = true,
  }) {
    if (newestFirstEntries.isEmpty) return const [];

    final orderedBuckets = <_BurstBucket>[];
    final activeByContext = <String, _BurstBucket>{};
    var epoch = 0;

    for (final entry in newestFirstEntries) {
      final pattern = extractPattern(entry.message);
      final baseKey = baseGroupKey(entry, pattern);
      final activeKey = byTimeline ? '$epoch|$baseKey' : baseKey;

      final bucket = activeByContext[activeKey];
      final canMerge = bucket != null &&
          (!byTimeline ||
              (bucket.lastTimestamp.difference(entry.timestamp).abs() <=
                      maxBurstGap &&
                  (maxInterveningBuckets == null ||
                      (orderedBuckets.length - 1 - bucket.bucketIndex) <=
                          maxInterveningBuckets)));

      if (!canMerge) {
        final created = _BurstBucket(
          baseKey: baseKey,
          bucketIndex: orderedBuckets.length,
          items: [_ParsedEntry(entry, pattern)],
          lastTimestamp: entry.timestamp,
        );
        activeByContext[activeKey] = created;
        orderedBuckets.add(created);
      } else {
        bucket.items.add(_ParsedEntry(entry, pattern));
        bucket.lastTimestamp = entry.timestamp;
      }

      if (byTimeline && splitOnLifecycle && _isLifecycleBoundary(entry)) {
        epoch++;
      }
    }

    return [
      for (final bucket in orderedBuckets) _buildLogGroup(bucket),
    ];
  }

  /// Builds a standalone 1-entry [LogGroup] with full diagnostic & latency metadata.
  static LogGroup singleGroup(LogEntry entry, {String? groupKey}) {
    final pattern = extractPattern(entry.message);
    return _buildSingleGroup(
      groupKey: groupKey ?? 'single_${entry.id}',
      item: _ParsedEntry(entry, pattern),
    );
  }

  static LogGroup _buildSingleGroup({
    required String groupKey,
    required _ParsedEntry item,
  }) {
    final single = item.entry;
    final common = <String, String>{};
    final diagCommon = <String, String>{};
    for (final f in single.fields.entries) {
      if (f.key == 'component') continue;
      final val = f.value.toString();
      common[f.key] = val;
      if (!noiseFieldKeys.contains(f.key)) {
        diagCommon[f.key] = val;
      }
    }
    final elapsedStats = ElapsedStats.fromEntries([single]);
    final occurrence = LogOccurrence(
      entry: single,
      summaryText: _buildSingleOccurrenceSummary(single, item.pattern),
      primaryValue: item.pattern.params.isNotEmpty
          ? item.pattern.params.first.value
          : null,
      elapsedMs: ElapsedStats.parseDurationMs(single.fields['elapsed']?.toString()),
      elapsedLabel: single.fields['elapsed']?.toString(),
      connId: single.fields['conn']?.toString(),
    );
    return LogGroup(
      groupKey: groupKey,
      entries: [single],
      displayMessage: single.message,
      commonFields: common,
      variedFields: const {},
      variedParams: const {},
      diagnosticCommonFields: diagCommon,
      diagnosticVariedFields: const {},
      elapsedStats: elapsedStats,
      primaryKey: null,
      valueBuckets: const [],
      occurrences: [occurrence],
    );
  }

  static LogGroup _buildLogGroup(_BurstBucket bucket) {
    final items = bucket.items;
    final entries = items.map((e) => e.entry).toList(growable: false);
    final stableGroupKey = '${bucket.baseKey}#id${entries.last.id}';

    if (items.length == 1) {
      return _buildSingleGroup(groupKey: stableGroupKey, item: items.first);
    }

    final firstMsg = entries.first.message;
    final identicalMsg = entries.every((e) => e.message == firstMsg);

    var displayMessage = firstMsg;
    final variedParams = <String, Map<String, int>>{};
    final perItemVariedParams = List<Map<String, String>>.generate(
      items.length,
      (_) => <String, String>{},
      growable: false,
    );

    if (!identicalMsg) {
      final firstPattern = items.first.pattern;
      final slotValueCounts = <String, Map<String, int>>{
        for (final k in firstPattern.slotKeys) k: <String, int>{},
      };

      for (final item in items) {
        for (final p in item.pattern.params) {
          final counts = slotValueCounts[p.key];
          if (counts != null) {
            counts[p.value] = (counts[p.value] ?? 0) + 1;
          }
        }
      }

      final variedBaseTotals = <String, int>{};
      for (final slotKey in firstPattern.slotKeys) {
        if (slotValueCounts[slotKey]!.length > 1) {
          final base = slotKey.split('#').first;
          variedBaseTotals[base] = (variedBaseTotals[base] ?? 0) + 1;
        }
      }

      final variedBaseSeen = <String, int>{};
      final rawToCleanKey = <String, String>{};
      final tpl = firstPattern.template;
      final buf = StringBuffer();
      var pos = 0;
      for (int i = 0; i < firstPattern.slotKeys.length; i++) {
        final slotKey = firstPattern.slotKeys[i];
        final (start, end) = firstPattern.slotRanges[i];
        if (start > pos) {
          buf.write(tpl.substring(pos, start));
        }
        final counts = slotValueCounts[slotKey]!;
        if (counts.length == 1) {
          buf.write(counts.keys.first);
        } else {
          final base = slotKey.split('#').first;
          final nextNum = (variedBaseSeen[base] ?? 0) + 1;
          variedBaseSeen[base] = nextNum;
          final cleanKey = variedBaseTotals[base]! > 1 ? '$base#$nextNum' : base;
          buf.write('{$cleanKey}');
          variedParams[cleanKey] = counts;
          rawToCleanKey[slotKey] = cleanKey;
        }
        pos = end;
      }
      if (pos < tpl.length) {
        buf.write(tpl.substring(pos));
      }
      displayMessage = buf.toString();

      for (int idx = 0; idx < items.length; idx++) {
        for (final p in items[idx].pattern.params) {
          final cleanKey = rawToCleanKey[p.key];
          if (cleanKey != null) {
            perItemVariedParams[idx][cleanKey] = p.value;
          }
        }
      }
    }

    // Partition fields (excluding component) into common vs varied, plus diagnostic subsets.
    final fieldKeys = <String>{};
    for (final e in entries) {
      for (final k in e.fields.keys) {
        if (k != 'component') fieldKeys.add(k);
      }
    }

    final commonFields = <String, String>{};
    final variedFields = <String, Map<String, int>>{};
    final diagCommonFields = <String, String>{};
    final diagVariedFields = <String, Map<String, int>>{};

    for (final key in fieldKeys) {
      final counts = <String, int>{};
      var presentCount = 0;
      for (final e in entries) {
        if (e.fields.containsKey(key)) {
          presentCount++;
          final valStr = e.fields[key].toString();
          counts[valStr] = (counts[valStr] ?? 0) + 1;
        }
      }
      if (presentCount == entries.length && counts.length == 1) {
        final val = counts.keys.first;
        commonFields[key] = val;
        if (!noiseFieldKeys.contains(key)) {
          diagCommonFields[key] = val;
        }
      } else if (counts.isNotEmpty) {
        variedFields[key] = counts;
        if (!noiseFieldKeys.contains(key)) {
          diagVariedFields[key] = counts;
        }
      }
    }

    final elapsedStats = ElapsedStats.fromEntries(entries);
    final primaryKey = _selectPrimaryKey(variedParams, diagVariedFields);
    final valueBuckets = _buildValueBuckets(
      primaryKey: primaryKey,
      items: items,
      perItemVariedParams: perItemVariedParams,
      variedParams: variedParams,
      diagVariedFields: diagVariedFields,
    );
    final occurrences = _buildOccurrences(
      items: items,
      primaryKey: primaryKey,
      perItemVariedParams: perItemVariedParams,
      diagVariedFields: diagVariedFields,
    );

    return LogGroup(
      groupKey: stableGroupKey,
      entries: entries,
      displayMessage: displayMessage,
      commonFields: commonFields,
      variedFields: variedFields,
      variedParams: variedParams,
      diagnosticCommonFields: diagCommonFields,
      diagnosticVariedFields: diagVariedFields,
      elapsedStats: elapsedStats,
      primaryKey: primaryKey,
      valueBuckets: valueBuckets,
      occurrences: occurrences,
    );
  }

  static String? _selectPrimaryKey(
    Map<String, Map<String, int>> variedParams,
    Map<String, Map<String, int>> diagVariedFields,
  ) {
    final candidates = <String>[
      ...variedParams.keys,
      ...diagVariedFields.keys,
    ];
    if (candidates.isEmpty) return null;

    for (final preferred in _primaryKeyPriority) {
      if (candidates.contains(preferred)) return preferred;
    }
    for (final c in candidates) {
      if (!c.startsWith('num') && c != 'ttl') return c;
    }
    return candidates.first;
  }

  static List<LogValueBucket> _buildValueBuckets({
    required String? primaryKey,
    required List<_ParsedEntry> items,
    required List<Map<String, String>> perItemVariedParams,
    required Map<String, Map<String, int>> variedParams,
    required Map<String, Map<String, int>> diagVariedFields,
  }) {
    if (primaryKey == null) return const [];

    final fromParams = variedParams.containsKey(primaryKey);
    final grouped = <String, List<int>>{};

    for (int i = 0; i < items.length; i++) {
      final rawVal = fromParams
          ? perItemVariedParams[i][primaryKey]
          : items[i].entry.fields[primaryKey]?.toString();
      final val = (rawVal == null || rawVal.isEmpty) ? '—' : rawVal;
      grouped.putIfAbsent(val, () => []).add(i);
    }

    final total = items.length;
    final buckets = <LogValueBucket>[];
    for (final entry in grouped.entries) {
      final indices = entry.value;
      final elapsedSamples = <double>[];
      final secondaryCounts = <String, int>{};
      final connSet = <String>{};

      for (final idx in indices) {
        final e = items[idx].entry;
        final ms = ElapsedStats.parseDurationMs(e.fields['elapsed']?.toString());
        if (ms != null) elapsedSamples.add(ms);
        final conn = e.fields['conn']?.toString();
        if (conn != null && conn.isNotEmpty) connSet.add(conn);

        final sec = _extractSecondaryLabel(
          primaryKey: primaryKey,
          variedParamsForItem: perItemVariedParams[idx],
          entry: e,
          diagVariedFields: diagVariedFields,
        );
        if (sec != null && sec.isNotEmpty) {
          secondaryCounts[sec] = (secondaryCounts[sec] ?? 0) + 1;
        }
      }

      final sortedSecondary = secondaryCounts.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      final secondaryList = sortedSecondary
          .take(3)
          .map((e) => e.value > 1 ? '${e.key} ×${e.value}' : e.key)
          .toList(growable: false);

      buckets.add(
        LogValueBucket(
          key: primaryKey,
          value: entry.key,
          count: indices.length,
          share: total > 0 ? indices.length / total : 0.0,
          elapsedStats: ElapsedStats.fromSamples(elapsedSamples),
          secondaryValues: secondaryList,
          connIds: connSet.toList(growable: false),
          newestTime: items[indices.first].entry.shortTime,
          oldestTime: items[indices.last].entry.shortTime,
        ),
      );
    }

    buckets.sort((a, b) {
      final byCount = b.count.compareTo(a.count);
      if (byCount != 0) return byCount;
      final aMax = a.elapsedStats?.maxMs ?? -1;
      final bMax = b.elapsedStats?.maxMs ?? -1;
      return bMax.compareTo(aMax);
    });

    return buckets;
  }

  static String? _extractSecondaryLabel({
    required String primaryKey,
    required Map<String, String> variedParamsForItem,
    required LogEntry entry,
    required Map<String, Map<String, int>> diagVariedFields,
  }) {
    final parts = <String>[];
    for (final p in variedParamsForItem.entries) {
      if (p.key == primaryKey || p.key == 'ttl' || p.key.startsWith('num')) continue;
      parts.add(p.value);
    }
    for (final k in diagVariedFields.keys) {
      if (k == primaryKey) continue;
      final v = entry.fields[k]?.toString();
      if (v != null && v.isNotEmpty) {
        parts.add('$k=$v');
      }
    }
    if (parts.isEmpty) return null;
    return parts.join(' • ');
  }

  static List<LogOccurrence> _buildOccurrences({
    required List<_ParsedEntry> items,
    required String? primaryKey,
    required List<Map<String, String>> perItemVariedParams,
    required Map<String, Map<String, int>> diagVariedFields,
  }) {
    return [
      for (int i = 0; i < items.length; i++)
        (() {
          final e = items[i].entry;
          final elapsedStr = e.fields['elapsed']?.toString();
          final elapsedMs = ElapsedStats.parseDurationMs(elapsedStr);
          final connId = e.fields['conn']?.toString();
          final primaryVal = primaryKey != null
              ? (perItemVariedParams[i][primaryKey] ?? e.fields[primaryKey]?.toString())
              : null;

          final summaryParts = <String>[];
          if (primaryVal != null && primaryVal.isNotEmpty) {
            summaryParts.add(primaryVal);
          }
          for (final p in perItemVariedParams[i].entries) {
            if (p.key == primaryKey) continue;
            if (p.key == 'ttl') {
              summaryParts.add('ttl=${p.value}');
            } else if (!p.key.startsWith('num')) {
              summaryParts.add('→ ${p.value}');
            }
          }
          for (final k in diagVariedFields.keys) {
            if (k == primaryKey) continue;
            final v = e.fields[k]?.toString();
            if (v != null && v.isNotEmpty) {
              summaryParts.add('$k=$v');
            }
          }
          if (summaryParts.isEmpty) {
            summaryParts.add(e.message);
          }

          return LogOccurrence(
            entry: e,
            summaryText: summaryParts.join('  '),
            primaryValue: primaryVal,
            elapsedMs: elapsedMs,
            elapsedLabel: elapsedStr,
            connId: (connId != null && connId.isNotEmpty) ? connId : null,
          );
        })(),
    ];
  }

  static String _buildSingleOccurrenceSummary(LogEntry entry, MessagePattern pattern) {
    if (pattern.params.isNotEmpty) {
      return pattern.params.map((p) => p.value).join('  ');
    }
    return entry.message;
  }

  /// Finds all entries across [allLogs] sharing [connId], ordered chronologically (oldest -> newest).
  static List<LogEntry> traceByConnection(List<LogEntry> allLogs, String connId) {
    final traced = <LogEntry>[];
    for (final entry in allLogs) {
      if (entry.fields['conn']?.toString() == connId) {
        traced.add(entry);
      }
    }
    traced.sort((a, b) {
      final byTs = a.timestamp.compareTo(b.timestamp);
      return byTs != 0 ? byTs : a.id.compareTo(b.id);
    });
    return traced;
  }

  /// Formats a map of `value -> count` losslessly, collapsing contiguous
  /// single-count integer sequences (including fixed-width zero-padded sequences
  /// like `0001..0005`) when compacting.
  static List<String> formatValueCounts(
    Map<String, int> counts, {
    bool collapseContiguousInts = true,
  }) {
    if (counts.isEmpty) return const [];

    if (collapseContiguousInts && counts.length >= 3 && counts.values.every((c) => c == 1)) {
      final ints = <int>[];
      int? padWidth;
      var compatible = true;

      for (final k in counts.keys) {
        final parsed = int.tryParse(k);
        if (parsed == null || parsed < 0) {
          compatible = false;
          break;
        }
        final isZeroPadded = k.length > 1 && k.startsWith('0');
        if (isZeroPadded) {
          if (padWidth == null && ints.isEmpty) {
            padWidth = k.length;
          } else if (padWidth != k.length) {
            compatible = false;
            break;
          }
        } else if (padWidth != null || parsed.toString() != k) {
          compatible = false;
          break;
        }
        ints.add(parsed);
      }

      if (compatible) {
        ints.sort();
        final runs = <String>[];
        var runStart = ints.first;
        var runEnd = ints.first;
        for (int i = 1; i < ints.length; i++) {
          if (ints[i] == runEnd + 1) {
            runEnd = ints[i];
          } else {
            runs.add(_formatIntRun(runStart, runEnd, padWidth: padWidth));
            runStart = ints[i];
            runEnd = ints[i];
          }
        }
        runs.add(_formatIntRun(runStart, runEnd, padWidth: padWidth));
        return runs;
      }
    }

    return counts.entries
        .map((e) => e.value > 1 ? '${e.key} ×${e.value}' : e.key)
        .toList(growable: false);
  }

  static String _formatIntRun(int start, int end, {int? padWidth}) {
    String fmt(int n) => padWidth != null ? n.toString().padLeft(padWidth, '0') : '$n';
    if (end - start >= 2) return '${fmt(start)}..${fmt(end)}';
    if (end == start + 1) return '${fmt(start)}, ${fmt(end)}';
    return fmt(start);
  }

  /// Visually shortens long identifiers (UUIDs, filesystem paths, long URLs)
  /// for compact display while keeping raw values intact for expand & export.
  static String shortenDisplayValue(String value) {
    if (_uuidExactRegex.hasMatch(value)) {
      return '${value.substring(0, 6)}…${value.substring(value.length - 4)}';
    }
    if ((value.startsWith('/') || value.contains(':\\')) && value.length > 28) {
      final sep = value.contains('\\') ? '\\' : '/';
      final parts = value.split(sep).where((p) => p.isNotEmpty).toList();
      if (parts.length >= 2) {
        return '…$sep${parts[parts.length - 2]}$sep${parts.last}';
      }
    }
    if (value.startsWith('http://') || value.startsWith('https://')) {
      final stripped = value.replaceFirst(_httpSchemeRegex, '');
      if (stripped.length > 34) {
        return '${stripped.substring(0, 26)}…${stripped.substring(stripped.length - 6)}';
      }
      return stripped;
    }
    if (value.length > 44) {
      return '${value.substring(0, 26)}…${value.substring(value.length - 12)}';
    }
    return value;
  }

  /// Returns a stable context signature for consecutive-row deduplication.
  static String contextSignature(LogEntry entry) {
    final comp = entry.fields['component']?.toString() ?? '';
    return '${entry.category.index}|${entry.tag}|$comp';
  }

  /// Returns a concise context label merging category, tag, and component
  /// without redundant prefixes (e.g. omitting `box` when `component` exists).
  static String compactContextLabel(LogEntry entry) {
    final comp = entry.fields['component']?.toString();
    final cat = entry.category.label;
    if (comp != null && comp.isNotEmpty) {
      if (entry.tag.toLowerCase() == 'box') {
        return '$cat · $comp';
      }
      return '$cat · ${entry.tag} · $comp';
    }
    return '$cat · ${entry.tag}';
  }

  /// Formats [entries] as standard plain log lines (one line per original entry).
  static String formatPlainExport(List<LogEntry> entries) {
    return entries.map((e) => e.toFormattedLine()).join('\n');
  }

  /// Formats [entries] as an aligned, lossless compact grouped summary containing
  /// correlated value buckets, latency stats, fields, and timestamps.
  static String formatCompactExport(List<LogEntry> entries) {
    if (entries.isEmpty) return '';
    final groups = groupEntries(entries);
    final out = StringBuffer();
    out.writeln(
      '=== linkpc compact logs: ${entries.length} записей → ${groups.length} групп ===',
    );

    for (final group in groups) {
      final comp = group.component;
      final source = comp != null && comp.isNotEmpty
          ? (group.tag.toLowerCase() == 'box' ? comp : '${group.tag}/$comp')
          : group.tag;
      final timePart = group.count == 1
          ? group.newest.formattedTime
          : '${group.oldest.formattedTime}..${group.newest.formattedTime}';
      final countPart = group.count > 1 ? ' ×${group.count}' : '';
      final elapsedPart = group.elapsedStats != null
          ? ' (${group.elapsedStats!.rangeLabel})'
          : '';

      if (group.count == 1) {
        final fieldsPart = group.commonFields.isEmpty
            ? ''
            : ' | ${group.commonFields.entries.map((e) => '${e.key}=${e.value}').join(', ')}';
        out.writeln(
          '[$timePart] [${group.level.shortLabel}] [${group.category.label}/$source] ${group.displayMessage}$fieldsPart',
        );
        continue;
      }

      out.writeln(
        '[$timePart]$countPart$elapsedPart [${group.level.shortLabel}] [${group.category.label}/$source] ${group.displayMessage}',
      );
      if (group.diagnosticCommonFields.isNotEmpty) {
        out.writeln(
          '  common: ${group.diagnosticCommonFields.entries.map((e) => '${e.key}=${e.value}').join(', ')}',
        );
      }
      if (group.valueBuckets.isNotEmpty) {
        var maxValWidth = 12;
        for (final b in group.valueBuckets) {
          if (b.value.length > maxValWidth) maxValWidth = b.value.length;
        }
        if (maxValWidth > 36) maxValWidth = 36;
        for (final b in group.valueBuckets) {
          final paddedVal = b.value.padRight(maxValWidth);
          final cntStr = '×${b.count}'.padRight(4);
          final latStr = b.elapsedStats != null ? b.elapsedStats!.rangeLabel : '';
          final secStr = b.secondaryValues.isNotEmpty ? '  (${b.secondaryValues.join(', ')})' : '';
          out.writeln('  • $paddedVal  $cntStr  $latStr$secStr'.trimRight());
        }
      }
      final fieldSegments = <String>[];
      if (group.variedFields.isNotEmpty) {
        final orderedEntries = group.variedFields.entries.toList()
          ..sort((a, b) {
            int rank(String k) {
              if (k == 'elapsed') return 0;
              if (k == 'tick' || k == 'conn') return 2;
              return 1;
            }
            return rank(a.key).compareTo(rank(b.key));
          });
        for (final e in orderedEntries) {
          if (e.key == 'elapsed' && group.elapsedStats != null) {
            final s = group.elapsedStats!;
            fieldSegments.add(
              'elapsed=${s.rangeLabel} (p50=${ElapsedStats.formatMs(s.p50Ms)})',
            );
          } else {
            final formatted = formatValueCounts(e.value);
            fieldSegments.add('${e.key}=[${formatted.join(', ')}]');
          }
        }
      }
      for (final traceKey in const ['tick', 'conn']) {
        final commonVal = group.commonFields[traceKey];
        if (commonVal != null && commonVal.isNotEmpty) {
          fieldSegments.add('$traceKey=$commonVal');
        }
      }
      if (fieldSegments.isNotEmpty) {
        out.writeln('  fields: ${fieldSegments.join(' | ')}');
      }
    }

    return out.toString().trimRight();
  }
}

class _BurstBucket {
  _BurstBucket({
    required this.baseKey,
    required this.bucketIndex,
    required this.items,
    required this.lastTimestamp,
  });

  final String baseKey;
  final int bucketIndex;
  final List<_ParsedEntry> items;
  DateTime lastTimestamp;
}

class _ParsedEntry {
  const _ParsedEntry(this.entry, this.pattern);

  final LogEntry entry;
  final MessagePattern pattern;
}
