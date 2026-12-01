import 'dart:collection';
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

  int get count => entries.length;
  LogEntry get newest => entries.first;
  LogEntry get oldest => entries.last;
  LogLevel get level => newest.level;
  LogCategory get category => newest.category;
  String get tag => newest.tag;
  String? get component => newest.fields['component']?.toString();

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

/// Groups repetitive parameterized log messages and formats lossless compact views
/// and exports without dropping any log information.
class LogCompactor {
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

  /// Extracts a normalized message template and ordered dynamic parameters.
  static MessagePattern extractPattern(String message) {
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

    if (rawMatches.isEmpty) {
      return MessagePattern(
        template: message,
        slotKeys: const [],
        slotRanges: const [],
        params: const [],
      );
    }

    final totalCounts = <String, int>{};
    for (final rm in rawMatches) {
      totalCounts[rm.baseKey] = (totalCounts[rm.baseKey] ?? 0) + 1;
    }

    final seenCounts = <String, int>{};
    final buffer = StringBuffer();
    final slotKeys = <String>[];
    final slotRanges = <(int, int)>[];
    final params = <ExtractedParam>[];
    var cursor = 0;

    for (final rm in rawMatches) {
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

    return MessagePattern(
      template: buffer.toString(),
      slotKeys: slotKeys,
      slotRanges: slotRanges,
      params: params,
    );
  }

  /// Groups newest-first [entries] by context and parameterized message template,
  /// preserving the position of each group's newest occurrence.
  static List<LogGroup> groupEntries(List<LogEntry> newestFirstEntries) {
    if (newestFirstEntries.isEmpty) return const [];

    final buckets = LinkedHashMap<String, List<_ParsedEntry>>();

    for (final entry in newestFirstEntries) {
      final pattern = extractPattern(entry.message);
      final component = entry.fields['component']?.toString() ?? '';
      final key =
          '${entry.level.index}|${entry.category.index}|${entry.tag}|$component|${pattern.template}';
      buckets.putIfAbsent(key, () => []).add(_ParsedEntry(entry, pattern));
    }

    final groups = <LogGroup>[];
    for (final bucket in buckets.entries) {
      final items = bucket.value;
      final entries = items.map((e) => e.entry).toList(growable: false);

      if (items.length == 1) {
        final single = items.first.entry;
        final common = <String, String>{};
        for (final f in single.fields.entries) {
          if (f.key == 'component') continue;
          common[f.key] = f.value.toString();
        }
        groups.add(
          LogGroup(
            groupKey: '${bucket.key}#${single.id}',
            entries: entries,
            displayMessage: single.message,
            commonFields: common,
            variedFields: const {},
            variedParams: const {},
          ),
        );
        continue;
      }

      // Check if every message is literally identical.
      final firstMsg = entries.first.message;
      final identicalMsg = entries.every((e) => e.message == firstMsg);

      var displayMessage = firstMsg;
      final variedParams = <String, Map<String, int>>{};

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

        // Inline constant parameters and renumber remaining varied slots sequentially
        // so removing a constant slot never leaves gaps like #4 -> #6.
        final variedBaseTotals = <String, int>{};
        for (final slotKey in firstPattern.slotKeys) {
          if (slotValueCounts[slotKey]!.length > 1) {
            final base = slotKey.split('#').first;
            variedBaseTotals[base] = (variedBaseTotals[base] ?? 0) + 1;
          }
        }

        final variedBaseSeen = <String, int>{};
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
          }
          pos = end;
        }
        if (pos < tpl.length) {
          buf.write(tpl.substring(pos));
        }
        displayMessage = buf.toString();
      }

      // Partition fields (excluding component) into common vs varied.
      final fieldKeys = <String>{};
      for (final e in entries) {
        for (final k in e.fields.keys) {
          if (k != 'component') fieldKeys.add(k);
        }
      }

      final commonFields = <String, String>{};
      final variedFields = <String, Map<String, int>>{};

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
          commonFields[key] = counts.keys.first;
        } else if (counts.isNotEmpty) {
          variedFields[key] = counts;
        }
      }

      groups.add(
        LogGroup(
          groupKey: bucket.key,
          entries: entries,
          displayMessage: displayMessage,
          commonFields: commonFields,
          variedFields: variedFields,
          variedParams: variedParams,
        ),
      );
    }

    return groups;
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
      final stripped = value.replaceFirst(RegExp(r'^https?://'), '');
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

  /// Formats [entries] as a lossless compact grouped summary containing all
  /// distinct parameters, frequencies, fields, and timestamps.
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
        '[$timePart]$countPart [${group.level.shortLabel}] [${group.category.label}/$source] ${group.displayMessage}',
      );
      if (group.commonFields.isNotEmpty) {
        out.writeln(
          '  common: ${group.commonFields.entries.map((e) => '${e.key}=${e.value}').join(', ')}',
        );
      }
      if (group.variedParams.isNotEmpty) {
        final paramsText = group.variedParams.entries.map((e) {
          final formatted = formatValueCounts(e.value);
          return '${e.key}=[${formatted.join(', ')}]';
        }).join(' | ');
        out.writeln('  params: $paramsText');
      }
      if (group.variedFields.isNotEmpty) {
        // Put high-signal diagnostic fields (e.g. elapsed, error) before noisy IDs (tick, conn).
        final orderedEntries = group.variedFields.entries.toList()
          ..sort((a, b) {
            int rank(String k) => (k == 'tick' || k == 'conn') ? 1 : 0;
            return rank(a.key).compareTo(rank(b.key));
          });
        final fieldsText = orderedEntries.map((e) {
          final formatted = formatValueCounts(e.value);
          return '${e.key}=[${formatted.join(', ')}]';
        }).join(' | ');
        out.writeln('  fields: $fieldsText');
      }
    }

    return out.toString().trimRight();
  }
}

class _ParsedEntry {
  const _ParsedEntry(this.entry, this.pattern);

  final LogEntry entry;
  final MessagePattern pattern;
}
