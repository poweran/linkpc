import 'dart:async';
import 'dart:convert';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import '../../core/constants/app_colors.dart';
import '../../core/constants/app_constants.dart';
import '../../core/models/log_entry.dart';
import '../../core/services/storage_service.dart';
import '../../core/services/vpn_service.dart';
import '../../core/utils/log_compactor.dart';
import '../widgets/log_toggle_switch.dart';
import '../widgets/smooth_log_reveal.dart';

class LogsScreen extends StatefulWidget {
  const LogsScreen({super.key});

  @override
  State<LogsScreen> createState() => _LogsScreenState();
}

class _LogsScreenState extends State<LogsScreen> {
  static const int _maxLogs = 1500;
  static const int _maxQueuedReveal = 120;
  static const int _keepQueuedOnOverflow = 30;
  static final RegExp _slotRegex = RegExp(r'\{[a-zA-Z0-9_#]+\}');

  final List<LogEntry> _logs = [];
  final List<LogEntry> _revealQueue = [];
  final List<LogEntry> _pausedLogs = [];
  final Set<int> _newEntryIds = {};
  final ValueNotifier<int> _pausedCountNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> _logsVersionNotifier = ValueNotifier<int>(0);
  Timer? _revealTimer;
  StreamSubscription<LogEntry>? _logSub;
  late final LogAutoScrollController _autoScrollController;
  final TextEditingController _searchController = TextEditingController();

  List<LogEntry>? _cachedFilteredLogs;
  List<LogGroup>? _cachedGroups;
  Map<LogLevel, int>? _cachedLevelCounts;
  Map<LogCategory, int>? _cachedCategoryCounts;
  final Map<int, LogGroup> _singleGroupCache = {};

  final Set<LogLevel> _selectedLevels = {};
  final Set<LogCategory> _selectedCategories = {};
  String _searchQuery = '';
  String? _connFilter;
  String? _logFilePath;
  final Set<String> _expandedKeys = {};
  final Set<String> _expandedFullGroupKeys = {};
  final Map<String, int> _expandedTabByGroup = {};
  String? _selectedGroupKey;

  final GlobalKey _listViewportKey = GlobalKey();
  final Map<String, _MountedItemRef> _mountedItems = {};
  int _anchorRequestId = 0;

  bool _groupSimilar = StorageService.getLogsGroupSimilar();
  bool _groupTimeline = StorageService.getLogsGroupTimeline();
  bool _compactMode = StorageService.getLogsCompactMode();
  bool _foldContext = StorageService.getLogsFoldContext();

  @override
  void initState() {
    super.initState();
    _autoScrollController = LogAutoScrollController(
      topThreshold: 12.0,
      onResumedAtTop: _flushPausedLogs,
    );

    _logs.addAll(VpnService.logHistory);

    _loadNativeData();

    _logSub = VpnService.logsStream.listen((entry) {
      if (!mounted) return;
      if (!_autoScrollController.autoScroll) {
        _pausedLogs.add(entry);
        if (_pausedLogs.length > _maxLogs) {
          _pausedLogs.removeRange(0, _pausedLogs.length - _maxLogs);
        }
        _pausedCountNotifier.value = _pausedLogs.length;
        return;
      }

      _revealQueue.add(entry);
      if (_revealTimer == null || !_revealTimer!.isActive) {
        _revealNextFromQueue();
      }
    });
  }

  void _invalidateDerivedLogsCache({
    bool clearSingleCache = false,
    bool onlyGroups = false,
  }) {
    _cachedGroups = null;
    if (!onlyGroups) {
      _cachedFilteredLogs = null;
      _cachedLevelCounts = null;
      _cachedCategoryCounts = null;
      if (clearSingleCache) {
        _singleGroupCache.clear();
      }
    }
  }

  bool _matchesActiveFilters(LogEntry entry) {
    if (_connFilter != null && entry.fields['conn']?.toString() != _connFilter) {
      return false;
    }
    return entry.matches(
      levels: _selectedLevels,
      categories: _selectedCategories,
      query: _searchQuery,
    );
  }

  int _nextRevealDelayMs(int remaining) {
    if (remaining > 20) return 30;
    if (remaining > 10) return 45;
    if (remaining > 4) return 65;
    return 85;
  }

  void _onRevealTimerTick() {
    _revealTimer = null;
    if (_revealQueue.isNotEmpty) {
      _revealNextFromQueue();
    }
  }

  void _revealNextFromQueue() {
    if (!mounted || _revealQueue.isEmpty) return;

    if (!_autoScrollController.autoScroll) {
      _pausedLogs.addAll(_revealQueue);
      _revealQueue.clear();
      if (_pausedLogs.length > _maxLogs) {
        _pausedLogs.removeRange(0, _pausedLogs.length - _maxLogs);
      }
      _pausedCountNotifier.value = _pausedLogs.length;
      return;
    }

    if (_revealQueue.length > _maxQueuedReveal) {
      final overflowCount = _revealQueue.length - _keepQueuedOnOverflow;
      final overflow = _revealQueue.sublist(0, overflowCount);
      _revealQueue.removeRange(0, overflowCount);
      _appendLogs(_logs, overflow);
      _invalidateDerivedLogsCache();
      _logsVersionNotifier.value++;
    }

    final skipped = <LogEntry>[];
    LogEntry? nextMatch;
    while (_revealQueue.isNotEmpty) {
      final candidate = _revealQueue.removeAt(0);
      if (_matchesActiveFilters(candidate)) {
        nextMatch = candidate;
        break;
      }
      skipped.add(candidate);
    }

    if (skipped.isEmpty && nextMatch == null) return;

    final additions = <LogEntry>[
      ...skipped,
      if (nextMatch != null) nextMatch,
    ];
    _appendLogsIncremental(additions, newMatch: nextMatch);
    _logsVersionNotifier.value++;

    if (nextMatch != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _newEntryIds.clear();
        if (_autoScrollController.autoScroll) {
          _autoScrollController.scrollToTopSmoothly();
        }
      });
      _revealTimer = Timer(
        Duration(milliseconds: _nextRevealDelayMs(_revealQueue.length)),
        _onRevealTimerTick,
      );
    }
  }

  void _appendLogsIncremental(
    List<LogEntry> additions, {
    LogEntry? newMatch,
  }) {
    final prevLen = _logs.length;
    _logs.addAll(additions);
    var overflowed = false;
    if (_logs.length > _maxLogs) {
      overflowed = true;
      final removeCount = _logs.length - _maxLogs;
      for (int i = 0; i < removeCount; i++) {
        _singleGroupCache.remove(_logs[i].id);
      }
      _logs.removeRange(0, removeCount);
    }

    if (overflowed || prevLen == 0) {
      _invalidateDerivedLogsCache();
      if (newMatch != null) {
        if (_groupSimilar) {
          final groups = _groupedLogs(_filteredLogs);
          if (groups.isNotEmpty &&
              groups.first.count == 1 &&
              groups.first.newest.id == newMatch.id) {
            _newEntryIds.add(newMatch.id);
          }
        } else {
          _newEntryIds.add(newMatch.id);
        }
      }
      return;
    }

    final trimmedQuery = _searchQuery.trim();
    if (_cachedLevelCounts != null) {
      for (final entry in additions) {
        if (_connFilter != null && entry.fields['conn']?.toString() != _connFilter) {
          continue;
        }
        if (_selectedCategories.isNotEmpty &&
            !_selectedCategories.contains(entry.category)) {
          continue;
        }
        if (trimmedQuery.isNotEmpty && !entry.matches(query: _searchQuery)) {
          continue;
        }
        _cachedLevelCounts![entry.level] =
            (_cachedLevelCounts![entry.level] ?? 0) + 1;
      }
    }

    if (_cachedCategoryCounts != null) {
      for (final entry in additions) {
        if (_connFilter != null && entry.fields['conn']?.toString() != _connFilter) {
          continue;
        }
        if (_selectedLevels.isNotEmpty &&
            !_selectedLevels.contains(entry.level)) {
          continue;
        }
        if (trimmedQuery.isNotEmpty && !entry.matches(query: _searchQuery)) {
          continue;
        }
        _cachedCategoryCounts![entry.category] =
            (_cachedCategoryCounts![entry.category] ?? 0) + 1;
      }
    }

    if (newMatch != null) {
      _cachedFilteredLogs?.insert(0, newMatch);
      if (_groupSimilar) {
        if (_cachedGroups != null) {
          if (_cachedGroups!.isEmpty) {
            final created = LogCompactor.groupEntries(
              [newMatch],
              maxBurstGap: const Duration(seconds: 4),
              maxInterveningBuckets: 0,
              byTimeline: _groupTimeline,
            );
            _cachedGroups!.addAll(created);
            _newEntryIds.add(newMatch.id);
          } else if (_groupTimeline) {
            final first = _cachedGroups!.first;
            final probe = LogCompactor.groupEntries(
              [newMatch, first.newest],
              maxBurstGap: const Duration(seconds: 4),
              maxInterveningBuckets: 0,
            );
            if (probe.length == 1) {
              final merged = LogCompactor.groupEntries(
                [newMatch, ...first.entries],
                maxBurstGap: const Duration(seconds: 4),
                maxInterveningBuckets: 0,
              );
              _cachedGroups![0] = merged.first;
            } else {
              _cachedGroups!.insert(0, probe.first);
              _newEntryIds.add(newMatch.id);
            }
          } else {
            final newBaseKey = LogCompactor.baseGroupKey(newMatch);
            final matchIndex = _cachedGroups!.indexWhere(
              (g) => LogCompactor.baseGroupKey(g.newest) == newBaseKey,
            );
            if (matchIndex != -1) {
              final existing = _cachedGroups!.removeAt(matchIndex);
              final merged = LogCompactor.groupEntries(
                [newMatch, ...existing.entries],
                byTimeline: false,
              );
              _cachedGroups!.insert(0, merged.first);
            } else {
              final created = LogCompactor.groupEntries(
                [newMatch],
                byTimeline: false,
              );
              _cachedGroups!.insert(0, created.first);
              _newEntryIds.add(newMatch.id);
            }
          }
        } else {
          final groups = _groupedLogs(_filteredLogs);
          if (groups.isNotEmpty &&
              groups.first.count == 1 &&
              groups.first.newest.id == newMatch.id) {
            _newEntryIds.add(newMatch.id);
          }
        }
      } else {
        _newEntryIds.add(newMatch.id);
      }
    }
  }

  void _flushPausedLogs() {
    if (_pausedLogs.isEmpty || !mounted) return;
    final atTop = _autoScrollController.scrollController.hasClients &&
        _autoScrollController.scrollController.offset <= _autoScrollController.topThreshold;
    final paused = List<LogEntry>.from(_pausedLogs);
    _pausedLogs.clear();
    _pausedCountNotifier.value = 0;

    if (atTop && paused.length <= 16) {
      _revealQueue.addAll(paused);
      if (_revealTimer == null || !_revealTimer!.isActive) {
        _revealNextFromQueue();
      }
      return;
    }

    setState(() {
      _appendLogs(_logs, paused);
      _invalidateDerivedLogsCache();
    });
  }

  void _appendLogs(
    List<LogEntry> target,
    List<LogEntry> additions,
  ) {
    target.addAll(additions);
    if (target.length > _maxLogs) {
      final removeCount = target.length - _maxLogs;
      for (int i = 0; i < removeCount; i++) {
        _singleGroupCache.remove(target[i].id);
      }
      target.removeRange(0, removeCount);
    }
  }

  Future<void> _loadNativeData() async {
    final prevCount = _logs.length;
    final nativeLogs = await VpnService.getNativeLogs();
    final path = await VpnService.getNativeLogFilePath();
    if (!mounted) return;

    if (!_autoScrollController.autoScroll && prevCount > 0) {
      setState(() {
        _logFilePath = path;
      });
      return;
    }

    final loaded = nativeLogs.isNotEmpty
        ? nativeLogs
        : (VpnService.logHistory.isNotEmpty ? VpnService.logHistory : const <LogEntry>[]);

    setState(() {
      _logFilePath = path;
      _logs.clear();
      _logs.addAll(loaded);
      if (_logs.length > _maxLogs) {
        _logs.removeRange(0, _logs.length - _maxLogs);
      }
      _invalidateDerivedLogsCache(clearSingleCache: true);

      if (prevCount > 0 && loaded.length > prevCount) {
        final addedCount = loaded.length - prevCount;
        if (addedCount <= 12) {
          final newer = loaded.sublist(loaded.length - addedCount);
          for (final entry in newer) {
            _newEntryIds.add(entry.id);
          }
        }
      }
    });

    if (_autoScrollController.autoScroll || _newEntryIds.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _newEntryIds.clear();
        if (_autoScrollController.autoScroll) {
          _autoScrollController.scrollToTopSmoothly();
        }
      });
    }
  }

  /// Filtered logs in reverse-chronological order (newest at top, oldest at bottom).
  List<LogEntry> get _filteredLogs {
    return _cachedFilteredLogs ??= _computeFilteredLogs();
  }

  List<LogEntry> _computeFilteredLogs() {
    final result = <LogEntry>[];
    for (int i = _logs.length - 1; i >= 0; i--) {
      final entry = _logs[i];
      if (_connFilter != null && entry.fields['conn']?.toString() != _connFilter) {
        continue;
      }
      if (entry.matches(
        levels: _selectedLevels,
        categories: _selectedCategories,
        query: _searchQuery,
      )) {
        result.add(entry);
      }
    }
    return result;
  }

  List<LogGroup> _groupedLogs(List<LogEntry> filtered) {
    if (!_groupSimilar) return const <LogGroup>[];
    return _cachedGroups ??= LogCompactor.groupEntries(
      filtered,
      maxBurstGap: const Duration(seconds: 4),
      maxInterveningBuckets: 0,
      byTimeline: _groupTimeline,
    );
  }

  Map<LogLevel, int> get _levelCounts {
    return _cachedLevelCounts ??= _computeLevelCounts();
  }

  Map<LogLevel, int> _computeLevelCounts() {
    final counts = {
      for (final level in LogLevel.values) level: 0,
    };
    for (final entry in _logs) {
      if (_connFilter != null && entry.fields['conn']?.toString() != _connFilter) {
        continue;
      }
      if (_selectedCategories.isNotEmpty && !_selectedCategories.contains(entry.category)) {
        continue;
      }
      if (_searchQuery.trim().isNotEmpty && !entry.matches(query: _searchQuery)) {
        continue;
      }
      counts[entry.level] = (counts[entry.level] ?? 0) + 1;
    }
    return counts;
  }

  Map<LogCategory, int> get _categoryCounts {
    return _cachedCategoryCounts ??= _computeCategoryCounts();
  }

  Map<LogCategory, int> _computeCategoryCounts() {
    final counts = {
      for (final cat in LogCategory.values) cat: 0,
    };
    for (final entry in _logs) {
      if (_connFilter != null && entry.fields['conn']?.toString() != _connFilter) {
        continue;
      }
      if (_selectedLevels.isNotEmpty && !_selectedLevels.contains(entry.level)) {
        continue;
      }
      if (_searchQuery.trim().isNotEmpty && !entry.matches(query: _searchQuery)) {
        continue;
      }
      counts[entry.category] = (counts[entry.category] ?? 0) + 1;
    }
    return counts;
  }

  bool get _hasActiveFilters =>
      _selectedLevels.isNotEmpty ||
      _selectedCategories.isNotEmpty ||
      _searchQuery.trim().isNotEmpty ||
      _connFilter != null;

  void _updateFilter(VoidCallback mutate) {
    final anchor = _captureScrollAnchor();
    setState(() {
      _newEntryIds.clear();
      mutate();
      _invalidateDerivedLogsCache();
    });
    _scheduleRestoreAnchor(anchor);
  }

  void _updateViewMode(VoidCallback mutate) {
    final anchor = _captureScrollAnchor();
    final prevGroupSimilar = _groupSimilar;
    final prevGroupTimeline = _groupTimeline;
    setState(() {
      mutate();
      if (_groupSimilar != prevGroupSimilar ||
          _groupTimeline != prevGroupTimeline) {
        _invalidateDerivedLogsCache(onlyGroups: true);
      }
    });
    _scheduleRestoreAnchor(anchor);
  }

  _ScrollAnchor? _captureScrollAnchor() {
    if (_mountedItems.isEmpty) return null;
    final listCtx = _listViewportKey.currentContext;
    final listRo = listCtx?.findRenderObject();
    if (listRo is! RenderBox || !listRo.hasSize || !listRo.attached) return null;

    final listTop = listRo.localToGlobal(Offset.zero).dy;
    final listHeight = listRo.size.height;
    final listBottom = listTop + listHeight;

    final visible = <_VisibleItemMetrics>[];
    for (final item in _mountedItems.values) {
      if (!item.context.mounted) continue;
      final ro = item.context.findRenderObject();
      if (ro is! RenderBox || !ro.hasSize || !ro.attached) continue;
      final top = ro.localToGlobal(Offset.zero).dy;
      final bottom = top + ro.size.height;
      if (bottom > listTop + 6 && top < listBottom - 6) {
        visible.add(_VisibleItemMetrics(
          ref: item,
          relDy: top - listTop,
          height: ro.size.height,
        ));
      }
    }
    if (visible.isEmpty) return null;
    visible.sort((a, b) => a.ref.index.compareTo(b.ref.index));

    // Prefer the selected/expanded item if visible in the viewport;
    // otherwise anchor to the first visible item at the top of the viewport.
    _VisibleItemMetrics? chosen;
    if (_selectedGroupKey != null) {
      for (final v in visible) {
        if (v.ref.group.groupKey == _selectedGroupKey) {
          chosen = v;
          break;
        }
      }
    }
    if (chosen == null && _expandedKeys.isNotEmpty) {
      for (final v in visible) {
        if (_expandedKeys.contains(v.ref.group.groupKey)) {
          chosen = v;
          break;
        }
      }
    }
    chosen ??= visible.first;

    final primaryId = chosen.ref.group.newest.id;
    final logIndex = _logs.indexWhere((e) => e.id == primaryId);
    final maxAllowedDy = (listHeight - 32.0).clamp(0.0, listHeight);
    final minAllowedDy = -(chosen.height - 16.0).clamp(0.0, chosen.height);
    final clampedDy = chosen.relDy.clamp(minAllowedDy, maxAllowedDy);

    return _ScrollAnchor(
      primaryEntryId: primaryId,
      entryIds: {for (final e in chosen.ref.group.entries) e.id},
      logIndex: logIndex,
      timestamp: chosen.ref.group.newest.timestamp,
      relDy: clampedDy,
    );
  }

  void _scheduleRestoreAnchor(_ScrollAnchor? anchor) {
    if (anchor == null) return;
    final requestId = ++_anchorRequestId;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || requestId != _anchorRequestId) return;
      if (!_autoScrollController.scrollController.hasClients) return;

      final filtered = _filteredLogs;
      if (filtered.isEmpty) return;

      final groups = _groupSimilar ? _groupedLogs(filtered) : null;
      final itemCount = _groupSimilar ? groups!.length : filtered.length;
      if (itemCount == 0) return;

      int? exactIndex;
      if (_groupSimilar) {
        for (int i = 0; i < groups!.length; i++) {
          if (groups[i].entries.any((e) => anchor.entryIds.contains(e.id))) {
            exactIndex = i;
            break;
          }
        }
      } else {
        for (int i = 0; i < filtered.length; i++) {
          if (anchor.entryIds.contains(filtered[i].id)) {
            exactIndex = i;
            break;
          }
        }
      }

      late final int targetIndex;
      late final double desiredRelDy;

      if (exactIndex != null) {
        targetIndex = exactIndex;
        desiredRelDy = anchor.relDy;
      } else {
        targetIndex = _findClosestSurvivingIndex(
          anchor: anchor,
          filtered: filtered,
          groups: groups,
        );
        desiredRelDy = _compactMode ? 8.0 : 10.0;
      }

      final targetItemKey = _groupSimilar
          ? 'group_${groups![targetIndex].groupKey}'
          : 'log_${filtered[targetIndex].id}';

      _scrollToTargetItem(
        targetIndex: targetIndex,
        desiredRelDy: desiredRelDy,
        targetItemKey: targetItemKey,
        itemCount: itemCount,
        requestId: requestId,
      );
    });
  }

  int _findClosestSurvivingIndex({
    required _ScrollAnchor anchor,
    required List<LogEntry> filtered,
    required List<LogGroup>? groups,
  }) {
    final itemCount = groups != null ? groups.length : filtered.length;
    if (anchor.logIndex >= 0) {
      final idToPos = <int, int>{};
      for (int i = 0; i < _logs.length; i++) {
        idToPos[_logs[i].id] = i;
      }
      var bestIdx = 0;
      var bestDist = 1 << 30;
      var bestIsOlderOrEqual = false;

      for (int i = 0; i < itemCount; i++) {
        final entry = groups != null ? groups[i].newest : filtered[i];
        final pos = idToPos[entry.id] ?? -1;
        if (pos < 0) continue;
        final dist = (pos - anchor.logIndex).abs();
        final isOlderOrEqual = pos <= anchor.logIndex;
        if (dist < bestDist ||
            (dist == bestDist && isOlderOrEqual && !bestIsOlderOrEqual)) {
          bestDist = dist;
          bestIdx = i;
          bestIsOlderOrEqual = isOlderOrEqual;
        }
      }
      return bestIdx;
    }

    var bestIdx = 0;
    var bestMs = 1 << 62;
    for (int i = 0; i < itemCount; i++) {
      final entry = groups != null ? groups[i].newest : filtered[i];
      final diff = entry.timestamp.difference(anchor.timestamp).inMilliseconds.abs();
      if (diff < bestMs) {
        bestMs = diff;
        bestIdx = i;
      }
    }
    return bestIdx;
  }

  void _scrollToTargetItem({
    required int targetIndex,
    required double desiredRelDy,
    required String targetItemKey,
    required int itemCount,
    required int requestId,
    int attempt = 0,
  }) {
    if (!mounted || requestId != _anchorRequestId) return;
    final sc = _autoScrollController.scrollController;
    if (!sc.hasClients) return;
    final pos = sc.position;

    final mountedRef = _mountedItems[targetItemKey];
    if (mountedRef != null && mountedRef.context.mounted) {
      final ro = mountedRef.context.findRenderObject();
      if (ro is RenderBox && ro.hasSize && ro.attached) {
        final viewport = RenderAbstractViewport.of(ro);
        final revealTopOffset = viewport.getOffsetToReveal(ro, 0.0).offset;
        final targetOffset = (revealTopOffset - desiredRelDy)
            .clamp(pos.minScrollExtent, pos.maxScrollExtent);
        _autoScrollController.jumpToProgrammatic(targetOffset, syncAutoScroll: true);
        return;
      }
    }

    if (targetIndex == 0) {
      _autoScrollController.jumpToProgrammatic(
        pos.minScrollExtent,
        syncAutoScroll: true,
      );
      return;
    }

    if (attempt >= 5 || itemCount <= 1) {
      _autoScrollController.jumpToProgrammatic(sc.offset, syncAutoScroll: true);
      return;
    }

    double estimatedOffset;
    if (_mountedItems.isNotEmpty) {
      final sortedMounted = _mountedItems.values.toList()
        ..sort((a, b) => a.index.compareTo(b.index));
      final firstM = sortedMounted.first;
      final lastM = sortedMounted.last;
      final avgHeight = _estimateAverageMountedHeight(sortedMounted);
      if (targetIndex < firstM.index) {
        estimatedOffset = sc.offset - (firstM.index - targetIndex) * avgHeight;
      } else if (targetIndex > lastM.index) {
        estimatedOffset = sc.offset + (targetIndex - lastM.index) * avgHeight;
      } else {
        estimatedOffset = (targetIndex / itemCount) * pos.maxScrollExtent;
      }
    } else {
      estimatedOffset = (targetIndex / itemCount) * pos.maxScrollExtent;
    }

    final clamped = estimatedOffset.clamp(pos.minScrollExtent, pos.maxScrollExtent);
    _autoScrollController.jumpToProgrammatic(clamped, syncAutoScroll: false);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollToTargetItem(
        targetIndex: targetIndex,
        desiredRelDy: desiredRelDy,
        targetItemKey: targetItemKey,
        itemCount: itemCount,
        requestId: requestId,
        attempt: attempt + 1,
      );
    });
  }

  double _estimateAverageMountedHeight(List<_MountedItemRef> sortedMounted) {
    var total = 0.0;
    var count = 0;
    for (final item in sortedMounted) {
      if (!item.context.mounted) continue;
      final ro = item.context.findRenderObject();
      if (ro is RenderBox && ro.hasSize && ro.attached) {
        total += ro.size.height;
        count++;
      }
    }
    if (count > 0) return total / count;
    return _compactMode ? 48.0 : 80.0;
  }

  void _resetFilters() {
    _updateFilter(() {
      _selectedLevels.clear();
      _selectedCategories.clear();
      _searchQuery = '';
      _connFilter = null;
      _searchController.clear();
    });
  }

  void _copyLogs({required String mode}) {
    final allMatching = <LogEntry>[];
    final combined = [..._logs, ..._pausedLogs];
    for (int i = combined.length - 1; i >= 0; i--) {
      final entry = combined[i];
      if (_connFilter != null && entry.fields['conn']?.toString() != _connFilter) {
        continue;
      }
      if (entry.matches(
        levels: _selectedLevels,
        categories: _selectedCategories,
        query: _searchQuery,
      )) {
        allMatching.add(entry);
      }
    }

    final String textToCopy;
    final String label;
    switch (mode) {
      case 'compact':
        textToCopy = LogCompactor.formatCompactExport(allMatching);
        label = 'Компактно (${allMatching.length} записей)';
        break;
      case 'jsonl':
        textToCopy = allMatching.map((e) => e.toJsonLine()).join('\n');
        label = '${allMatching.length} записей (JSONL)';
        break;
      default:
        textToCopy = LogCompactor.formatPlainExport(allMatching);
        label = 'Plain (${allMatching.length} записей)';
    }

    Clipboard.setData(ClipboardData(text: textToCopy));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Скопировано: $label'),
        backgroundColor: AppColors.cyberCyan,
      ),
    );
  }

  Future<void> _clearLogs() async {
    await VpnService.clearLogs();
    if (!mounted) return;
    _revealTimer?.cancel();
    _revealTimer = null;
    _anchorRequestId++;
    setState(() {
      _logs.clear();
      _revealQueue.clear();
      _pausedLogs.clear();
      _pausedCountNotifier.value = 0;
      _newEntryIds.clear();
      _expandedKeys.clear();
      _expandedFullGroupKeys.clear();
      _expandedTabByGroup.clear();
      _selectedGroupKey = null;
      _mountedItems.clear();
      _autoScrollController.autoScroll = true;
      _logs.addAll(VpnService.logHistory);
      _invalidateDerivedLogsCache(clearSingleCache: true);
    });
  }

  LogGroup _singleEntryGroup(LogEntry entry) => _singleGroupCache.putIfAbsent(
        entry.id,
        () => LogCompactor.singleGroup(entry, groupKey: 'single_${entry.id}'),
      );

  Color _levelColor(LogLevel level) {
    switch (level) {
      case LogLevel.error:
        return AppColors.error;
      case LogLevel.warn:
        return AppColors.warning;
      case LogLevel.debug:
        return AppColors.neonViolet;
      case LogLevel.info:
        return AppColors.cyberCyan;
    }
  }

  Color _categoryColor(LogCategory category) {
    switch (category) {
      case LogCategory.network:
        return AppColors.neonEmerald;
      case LogCategory.core:
        return AppColors.skyBlue;
      case LogCategory.telemetry:
        return AppColors.hologramPurple;
      case LogCategory.service:
        return AppColors.cyberCyan;
      case LogCategory.system:
        return AppColors.textSecondary;
    }
  }

  @override
  void dispose() {
    _revealTimer?.cancel();
    _logSub?.cancel();
    _autoScrollController.dispose();
    _pausedCountNotifier.dispose();
    _logsVersionNotifier.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.voidBlack,
      appBar: AppBar(
        backgroundColor: AppColors.voidDark,
        elevation: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'ТЕРМИНАЛ / ЛОГИ',
              style: TextStyle(
                color: AppColors.textPrimary,
                fontSize: 13,
                fontWeight: FontWeight.bold,
                fontFamily: 'monospace',
                letterSpacing: 0.8,
              ),
            ),
            AnimatedBuilder(
              animation: Listenable.merge([
                _autoScrollController.autoScrollNotifier,
                _pausedCountNotifier,
                _logsVersionNotifier,
              ]),
              builder: (context, _) {
                final filtered = _filteredLogs;
                final groups = _groupedLogs(filtered);
                final isAutoScroll = _autoScrollController.autoScroll;
                final pausedCount = _pausedCountNotifier.value;
                final statusSuffix = isAutoScroll
                    ? ' • АВТОСКРОЛЛ'
                    : (pausedCount > 0 ? ' • ПАУЗА (+$pausedCount)' : ' • ПАУЗА');
                final countHeader = _groupSimilar
                    ? '${groups.length} ГРУПП (${filtered.length}/${_logs.length})$statusSuffix'
                    : '${filtered.length} / ${_logs.length} ЗАПИСЕЙ$statusSuffix';
                return Text(
                  countHeader,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AppColors.skyBlue,
                    fontSize: 9.5,
                    fontFamily: 'monospace',
                  ),
                );
              },
            ),
          ],
        ),
        actions: [
          ValueListenableBuilder<bool>(
            valueListenable: _autoScrollController.autoScrollNotifier,
            builder: (context, isAutoScroll, _) {
              return IconButton(
                onPressed: () {
                  if (isAutoScroll) {
                    _autoScrollController.pause();
                  } else {
                    _autoScrollController.resumeAndScrollToTop();
                  }
                },
                icon: Icon(
                  isAutoScroll
                      ? Icons.vertical_align_top_rounded
                      : Icons.pause_circle_outline_rounded,
                  color: isAutoScroll ? AppColors.cyberCyan : AppColors.textMuted,
                  size: 20,
                ),
                tooltip: isAutoScroll
                    ? 'Автопрокрутка к новым активна'
                    : 'Автопрокрутка на паузе (нажмите, чтобы перейти к новым)',
              );
            },
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.copy_rounded, color: AppColors.cyberCyan, size: 20),
            tooltip: 'Копировать логи',
            color: AppColors.surface,
            onSelected: (value) => _copyLogs(mode: value),
            itemBuilder: (context) => const [
              PopupMenuItem(
                value: 'plain',
                child: Text(
                  'Копировать как Plain (полный текст)',
                  style: TextStyle(color: AppColors.textPrimary, fontSize: 12, fontFamily: 'monospace'),
                ),
              ),
              PopupMenuItem(
                value: 'compact',
                child: Text(
                  'Копировать компактно (без потерь)',
                  style: TextStyle(color: AppColors.neonEmerald, fontSize: 12, fontFamily: 'monospace'),
                ),
              ),
              PopupMenuItem(
                value: 'jsonl',
                child: Text(
                  'Копировать как JSONL',
                  style: TextStyle(color: AppColors.cyberCyan, fontSize: 12, fontFamily: 'monospace'),
                ),
              ),
            ],
          ),
          IconButton(
            onPressed: _clearLogs,
            icon: const Icon(Icons.delete_sweep_rounded, color: AppColors.textMuted, size: 20),
            tooltip: 'Очистить',
          ),
        ],
      ),
      body: Column(
        children: [
          _buildSearchAndFilters(),
          InkWell(
            onTap: (_logFilePath != null && _logFilePath!.isNotEmpty)
                ? () {
                    Clipboard.setData(ClipboardData(text: _logFilePath!));
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Путь к файлу логов скопирован'),
                        backgroundColor: AppColors.cyberCyan,
                      ),
                    );
                  }
                : null,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              color: AppColors.voidDark,
              child: Row(
                children: [
                  const Icon(Icons.terminal_rounded, size: 12, color: AppColors.textMuted),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      (_logFilePath != null && _logFilePath!.isNotEmpty)
                          ? '${AppConstants.displayVersion} • libbox/XHTTP • $_logFilePath'
                          : '${AppConstants.displayVersion} • sing-box (libbox) • XHTTP',
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 9.5,
                        color: AppColors.textMuted,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (_logFilePath != null && _logFilePath!.isNotEmpty)
                    const Icon(Icons.content_copy, size: 11, color: AppColors.textMuted),
                ],
              ),
            ),
          ),
          const Divider(height: 1, color: AppColors.border),
          Expanded(
            child: ValueListenableBuilder<int>(
              valueListenable: _logsVersionNotifier,
              builder: (context, _, __) {
                final filtered = _filteredLogs;
                final groups = _groupedLogs(filtered);
                final itemCount = _groupSimilar ? groups.length : filtered.length;

                return Container(
                  color: AppColors.voidBlack,
                  child: itemCount == 0
                      ? _buildEmptyState()
                      : Listener(
                          onPointerSignal: (event) {
                            if (event is PointerScrollEvent) {
                              _autoScrollController.onUserPointerScroll(
                                deltaDy: event.scrollDelta.dy,
                              );
                            }
                          },
                          child: NotificationListener<ScrollNotification>(
                            onNotification: (notification) {
                              if (notification is ScrollStartNotification &&
                                  notification.dragDetails != null) {
                                _autoScrollController.onUserDragStart();
                              } else if (notification is ScrollUpdateNotification &&
                                  notification.dragDetails == null) {
                                _autoScrollController.onUserDragEnd();
                              } else if (notification is ScrollEndNotification) {
                                _autoScrollController.onUserDragEnd();
                              }
                              return false;
                            },
                            child: ListView.builder(
                              key: _listViewportKey,
                              controller: _autoScrollController.scrollController,
                              padding: EdgeInsets.all(_compactMode ? 8 : 10),
                              cacheExtent: 450,
                              addAutomaticKeepAlives: false,
                              itemCount: itemCount,
                              itemBuilder: (context, index) {
                                final group = _groupSimilar
                                    ? groups[index]
                                    : _singleEntryGroup(filtered[index]);
                                final prevGroup = index > 0
                                    ? (_groupSimilar ? groups[index - 1] : _singleEntryGroup(filtered[index - 1]))
                                    : null;
                                final isLast = index == itemCount - 1;
                                final gap = _compactMode ? 3.0 : 6.0;
                                final itemKeyStr = _groupSimilar
                                    ? 'group_${group.groupKey}'
                                    : 'log_${group.newest.id}';

                                return _MountedLogItem(
                                  key: ValueKey('mounted_$itemKeyStr'),
                                  itemKey: itemKeyStr,
                                  group: group,
                                  index: index,
                                  registry: _mountedItems,
                                  child: SmoothLogReveal(
                                    key: ValueKey(itemKeyStr),
                                    animate: _newEntryIds.contains(group.newest.id),
                                    onRevealStarted: () => _newEntryIds.remove(group.newest.id),
                                    child: Padding(
                                      padding: EdgeInsets.only(bottom: isLast ? 0 : gap),
                                      child: _buildLogGroupCard(group, prevGroup),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                        ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchAndFilters() {
    return Container(
      color: AppColors.voidDark,
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 36,
                  child: TextField(
                    controller: _searchController,
                    onChanged: (value) => _updateFilter(() => _searchQuery = value),
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      color: AppColors.textPrimary,
                    ),
                    decoration: InputDecoration(
                      hintText: 'Поиск по тексту, тегу, компоненту, полям...',
                      hintStyle: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        color: AppColors.textMuted,
                      ),
                      prefixIcon: const Icon(Icons.search_rounded, size: 16, color: AppColors.cyberCyan),
                      suffixIcon: _searchQuery.isNotEmpty
                          ? IconButton(
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                              icon: const Icon(Icons.close_rounded, size: 15, color: AppColors.textMuted),
                              onPressed: () {
                                _searchController.clear();
                                _updateFilter(() => _searchQuery = '');
                              },
                            )
                          : null,
                      filled: true,
                      fillColor: AppColors.voidBlack,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: AppColors.border),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: AppColors.cyberCyan),
                      ),
                    ),
                  ),
                ),
              ),
              if (_hasActiveFilters) ...[
                const SizedBox(width: 6),
                InkWell(
                  onTap: _resetFilters,
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    height: 36,
                    padding: const EdgeInsets.symmetric(horizontal: 9),
                    decoration: BoxDecoration(
                      color: AppColors.surface,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: AppColors.borderSubtle),
                    ),
                    alignment: Alignment.center,
                    child: const Icon(Icons.filter_alt_off_rounded, size: 16, color: AppColors.warning),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          ValueListenableBuilder<int>(
            valueListenable: _logsVersionNotifier,
            builder: (context, _, __) {
              final levelCounts = _levelCounts;
              final categoryCounts = _categoryCounts;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _buildFilterChip(
                          label: 'ВСЕ УРОВНИ',
                          isSelected: _selectedLevels.isEmpty,
                          color: AppColors.cyberCyan,
                          onTap: () => _updateFilter(() => _selectedLevels.clear()),
                        ),
                        const SizedBox(width: 6),
                        for (final level in [LogLevel.error, LogLevel.warn, LogLevel.info, LogLevel.debug]) ...[
                          _buildFilterChip(
                            label: '${level.label} (${levelCounts[level] ?? 0})',
                            isSelected: _selectedLevels.contains(level),
                            color: _levelColor(level),
                            onTap: () {
                              _updateFilter(() {
                                if (!_selectedLevels.remove(level)) {
                                  _selectedLevels.add(level);
                                }
                              });
                            },
                          ),
                          const SizedBox(width: 6),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _buildFilterChip(
                          label: 'ВСЕ ИСТОЧНИКИ',
                          isSelected: _selectedCategories.isEmpty,
                          color: AppColors.skyBlue,
                          onTap: () => _updateFilter(() => _selectedCategories.clear()),
                        ),
                        const SizedBox(width: 6),
                        for (final cat in LogCategory.values) ...[
                          _buildFilterChip(
                            label: '${cat.label} (${categoryCounts[cat] ?? 0})',
                            isSelected: _selectedCategories.contains(cat),
                            color: _categoryColor(cat),
                            onTap: () {
                              _updateFilter(() {
                                if (!_selectedCategories.remove(cat)) {
                                  _selectedCategories.add(cat);
                                }
                              });
                            },
                          ),
                          const SizedBox(width: 6),
                        ],
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
          const SizedBox(height: 6),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                LogToggleSwitch(
                  label: 'ГРУППИРОВКА',
                  value: _groupSimilar,
                  activeColor: AppColors.neonEmerald,
                  onChanged: (val) {
                    _updateViewMode(() {
                      _groupSimilar = val;
                      _expandedKeys.clear();
                      _selectedGroupKey = null;
                    });
                    StorageService.setLogsGroupSimilar(val);
                  },
                ),
                const SizedBox(width: 6),
                LogToggleSwitch(
                  label: 'ТАЙМЛАЙН',
                  value: _groupTimeline,
                  activeColor: AppColors.skyBlue,
                  enabled: _groupSimilar,
                  onChanged: (val) {
                    _updateViewMode(() {
                      _groupTimeline = val;
                      _expandedKeys.clear();
                      _selectedGroupKey = null;
                    });
                    StorageService.setLogsGroupTimeline(val);
                  },
                ),
                const SizedBox(width: 6),
                LogToggleSwitch(
                  label: 'КОМПАКТНЫЙ ВИД',
                  value: _compactMode,
                  activeColor: AppColors.cyberCyan,
                  onChanged: (val) {
                    _updateViewMode(() => _compactMode = val);
                    StorageService.setLogsCompactMode(val);
                  },
                ),
                const SizedBox(width: 6),
                LogToggleSwitch(
                  label: 'СЖАТИЕ ПОВТОРОВ',
                  value: _foldContext,
                  activeColor: AppColors.hologramPurple,
                  onChanged: (val) {
                    _updateViewMode(() => _foldContext = val);
                    StorageService.setLogsFoldContext(val);
                  },
                ),
              ],
            ),
          ),
          if (_connFilter != null) ...[
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: AppColors.skyBlue.withOpacity(0.14),
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: AppColors.skyBlue.withOpacity(0.5)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.timeline_rounded, size: 13, color: AppColors.skyBlue),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'ТРАССА СОЕДИНЕНИЯ: #$_connFilter',
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        color: AppColors.skyBlue,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  InkWell(
                    onTap: () => _updateFilter(() => _connFilter = null),
                    child: const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                      child: Icon(Icons.close_rounded, size: 14, color: AppColors.skyBlue),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildFilterChip({
    required String label,
    required bool isSelected,
    required Color color,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(4),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: isSelected ? color.withOpacity(0.16) : AppColors.voidBlack,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: isSelected ? color : AppColors.border,
            width: 1,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 10,
            fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
            color: isSelected ? color : AppColors.textMuted,
          ),
        ),
      ),
    );
  }

  Widget _buildLogGroupCard(LogGroup group, LogGroup? previousGroup) {
    final entry = group.newest;
    final levelColor = _levelColor(group.level);
    final categoryColor = _categoryColor(group.category);
    final isExpanded = _expandedKeys.contains(group.groupKey);
    final component = group.component;

    final sameContextAsPrev = _foldContext &&
        previousGroup != null &&
        previousGroup.level == group.level &&
        LogCompactor.contextSignature(previousGroup.newest) ==
            LogCompactor.contextSignature(entry);
    final sameMinuteAsPrev = _foldContext &&
        previousGroup != null &&
        group.count == 1 &&
        previousGroup.count == 1 &&
        previousGroup.newest.formattedTime.substring(0, 6) ==
            entry.formattedTime.substring(0, 6);

    final timeLabel = group.count > 1
        ? (group.hasTimeRange
            ? '${group.oldest.shortTime}–${group.newest.shortTime}'
            : group.newest.formattedTime)
        : (sameMinuteAsPrev
            ? '··:${entry.formattedTime.substring(6)}'
            : entry.formattedTime);

    final hasPreview = group.valueBuckets.isNotEmpty ||
        group.diagnosticCommonFields.isNotEmpty ||
        (group.count > 1 && group.diagnosticVariedFields.isNotEmpty);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        setState(() {
          if (_expandedKeys.remove(group.groupKey)) {
            if (_selectedGroupKey == group.groupKey) {
              _selectedGroupKey = _expandedKeys.isNotEmpty ? _expandedKeys.last : null;
            }
          } else {
            _expandedKeys.add(group.groupKey);
            _selectedGroupKey = group.groupKey;
          }
        });
      },
      child: Container(
        decoration: BoxDecoration(
          color: AppColors.voidDark,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: isExpanded ? levelColor.withOpacity(0.55) : AppColors.border,
            width: 1,
          ),
        ),
        child: Stack(
          children: [
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              width: _compactMode ? 2.5 : 3,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: levelColor,
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(5),
                    bottomLeft: Radius.circular(5),
                  ),
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(
                (_compactMode ? 2.5 : 3) + (_compactMode ? 7 : 9),
                _compactMode ? 4 : 7,
                _compactMode ? 7 : 9,
                _compactMode ? 4 : 7,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildCardHeader(
                    group: group,
                    timeLabel: timeLabel,
                    levelColor: levelColor,
                    categoryColor: categoryColor,
                    component: component,
                    sameContextAsPrev: sameContextAsPrev,
                  ),
                  SizedBox(height: _compactMode ? 2.5 : 5),
                  _buildMessageText(
                    group.displayMessage,
                    TextStyle(
                      fontFamily: 'monospace',
                      fontSize: _compactMode ? 10.5 : 11,
                      color: group.level == LogLevel.error
                          ? AppColors.error
                          : AppColors.textPrimary,
                      height: _compactMode ? 1.25 : 1.35,
                    ),
                  ),
                  if (_groupSimilar)
                    AnimatedSize(
                      duration: const Duration(milliseconds: 280),
                      curve: Curves.easeOutSine,
                      alignment: Alignment.topCenter,
                      child: hasPreview
                          ? Padding(
                              padding: EdgeInsets.only(top: _compactMode ? 3 : 6),
                              child: _buildGroupPreview(group),
                            )
                          : const SizedBox(width: double.infinity, height: 0),
                    )
                  else if (hasPreview) ...[
                    SizedBox(height: _compactMode ? 3 : 6),
                    _buildGroupPreview(group),
                  ],
                  if (isExpanded) ...[
                    const SizedBox(height: 8),
                    _buildExpandedSection(group),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCardHeader({
    required LogGroup group,
    required String timeLabel,
    required Color levelColor,
    required Color categoryColor,
    required String? component,
    required bool sameContextAsPrev,
  }) {
    final entry = group.newest;
    final elapsedStats = group.elapsedStats;
    final singleConn = group.singleConnId;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Text(
          timeLabel,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: _compactMode ? 9 : 9.5,
            color: AppColors.textMuted,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        SizedBox(width: _compactMode ? 5 : 6),
        if (_compactMode)
          Text(
            entry.level.shortLabel,
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 9.5,
              fontWeight: FontWeight.bold,
              color: levelColor,
            ),
          )
        else
          _buildBadge(entry.level.shortLabel, levelColor),
        if (group.count > 1) ...[
          const SizedBox(width: 5),
          _buildBadge('×${group.count}', AppColors.neonEmerald),
        ],
        const SizedBox(width: 6),
        Expanded(
          child: sameContextAsPrev
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: 2.3),
                  child: Text(
                    '↳',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 10,
                      color: AppColors.textMuted,
                    ),
                  ),
                )
              : Row(
                  children: [
                    if (!_compactMode) ...[
                      _buildBadge(entry.category.label, categoryColor),
                      const SizedBox(width: 5),
                    ],
                    Expanded(
                      child: _buildHighlightedText(
                        _compactMode
                            ? LogCompactor.compactContextLabel(entry)
                            : (component != null && component.isNotEmpty
                                ? (entry.tag.toLowerCase() == 'box'
                                    ? component
                                    : '${entry.tag} · $component')
                                : entry.tag),
                        TextStyle(
                          fontFamily: 'monospace',
                          fontSize: _compactMode ? 9.5 : 10,
                          color: _compactMode
                              ? categoryColor
                              : (component != null && component.isNotEmpty
                                  ? AppColors.skyBlue
                                  : categoryColor),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
        ),
        if (elapsedStats != null) ...[
          const SizedBox(width: 6),
          _buildLatencyPill(elapsedStats),
        ],
        if (singleConn != null) ...[
          const SizedBox(width: 5),
          _buildConnPill(singleConn),
        ],
      ],
    );
  }

  Widget _buildGroupPreview(LogGroup group) {
    final buckets = group.valueBuckets;
    final diagCommon = group.diagnosticCommonFields;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (buckets.isNotEmpty)
          if (_compactMode)
            _buildCompactBucketSummary(buckets)
          else
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
              decoration: BoxDecoration(
                color: AppColors.voidBlack.withOpacity(0.65),
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: AppColors.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (int i = 0; i < buckets.length && i < 3; i++)
                    _buildValueBucketRow(
                      buckets[i],
                      isLast: i == buckets.length - 1 || i == 2,
                      showBar: false,
                      showConn: false,
                    ),
                  if (buckets.length > 3)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Text(
                        '+ ещё ${buckets.length - 3} знач. · нажмите для таблицы',
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 9,
                          color: AppColors.textMuted,
                        ),
                      ),
                    ),
                ],
              ),
            ),
        if (diagCommon.isNotEmpty) ...[
          if (buckets.isNotEmpty) SizedBox(height: _compactMode ? 2 : 4),
          Wrap(
            spacing: 5,
            runSpacing: 3,
            children: diagCommon.entries.map((f) {
              final val = LogCompactor.shortenDisplayValue(f.value);
              return Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: AppColors.border),
                ),
                child: _buildHighlightedText(
                  '${f.key}=$val',
                  const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 9,
                    color: AppColors.textSecondary,
                  ),
                ),
              );
            }).toList(),
          ),
        ],
      ],
    );
  }

  Widget _buildCompactBucketSummary(List<LogValueBucket> buckets) {
    final top = buckets.first;
    final topVal = LogCompactor.shortenDisplayValue(top.value);
    final sec = top.secondaryValues.isNotEmpty
        ? ' → ${LogCompactor.shortenDisplayValue(top.secondaryValues.first)}'
        : '';
    final extraCount = buckets.length > 1 ? '  (+${buckets.length - 1} др.)' : '';
    return Row(
      children: [
        Expanded(
          child: _buildHighlightedText(
            '↳ $topVal$sec$extraCount',
            const TextStyle(
              fontFamily: 'monospace',
              fontSize: 9.5,
              color: AppColors.cyberCyan,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (top.count > 1) ...[
          const SizedBox(width: 6),
          Text(
            '×${top.count}',
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 9,
              fontWeight: FontWeight.bold,
              color: AppColors.neonEmerald,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildValueBucketRow(
    LogValueBucket bucket, {
    required bool isLast,
    bool showBar = true,
    bool showConn = true,
  }) {
    final displayVal = LogCompactor.shortenDisplayValue(bucket.value);
    final secText = bucket.secondaryValues.isNotEmpty
        ? '→ ${bucket.secondaryValues.join(', ')}'
        : null;
    final lat = bucket.elapsedStats;
    final latColor = _latencyColor(lat?.maxMs);

    return Container(
      margin: EdgeInsets.only(bottom: isLast ? 0 : 3),
      child: Stack(
        children: [
          if (showBar)
            Positioned.fill(
              child: Align(
                alignment: Alignment.centerLeft,
                child: FractionallySizedBox(
                  widthFactor: bucket.share.clamp(0.03, 1.0),
                  child: Container(
                    decoration: BoxDecoration(
                      color: AppColors.cyberCyan.withOpacity(0.08),
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                ),
              ),
            ),
          Padding(
            padding: EdgeInsets.symmetric(
              horizontal: showBar ? 5 : 0,
              vertical: showBar ? 3 : 1.5,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildHighlightedText(
                        displayVal,
                        const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 9.5,
                          color: AppColors.textPrimary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (secText != null)
                        _buildHighlightedText(
                          secText,
                          const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 8.5,
                            color: AppColors.skyBlue,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  width: 36,
                  child: Text(
                    '×${bucket.count}',
                    textAlign: TextAlign.right,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 9.5,
                      fontWeight: FontWeight.bold,
                      color: AppColors.neonEmerald,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                SizedBox(
                  width: 74,
                  child: Text(
                    lat?.rangeLabel ?? '—',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 9,
                      color: latColor,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                if (showConn && bucket.connIds.length == 1) ...[
                  const SizedBox(width: 6),
                  _buildConnPill(bucket.connIds.first),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildExpandedSection(LogGroup group) {
    if (group.count == 1) {
      return _buildSingleExpandedSection(group.newest);
    }

    final hasBuckets = group.valueBuckets.isNotEmpty;
    final defaultTab = hasBuckets ? 0 : 1;
    var activeTab = _expandedTabByGroup[group.groupKey] ?? defaultTab;
    if (!hasBuckets && activeTab == 0) activeTab = 1;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: AppColors.voidBlack,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: AppColors.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      if (hasBuckets) ...[
                        _buildSegmentTab(
                          label: 'СВОДКА (${group.valueBuckets.length})',
                          selected: activeTab == 0,
                          color: AppColors.cyberCyan,
                          onTap: () => setState(() {
                            _expandedTabByGroup[group.groupKey] = 0;
                          }),
                        ),
                        const SizedBox(width: 5),
                      ],
                      _buildSegmentTab(
                        label: 'СОБЫТИЯ (${group.count})',
                        selected: activeTab == 1,
                        color: AppColors.neonEmerald,
                        onTap: () => setState(() {
                          _expandedTabByGroup[group.groupKey] = 1;
                        }),
                      ),
                      const SizedBox(width: 5),
                      _buildSegmentTab(
                        label: 'RAW',
                        selected: activeTab == 2,
                        color: AppColors.skyBlue,
                        onTap: () => setState(() {
                          _expandedTabByGroup[group.groupKey] = 2;
                        }),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 6),
              _buildCopySmallButton(
                label: 'PLAIN',
                textToCopy: LogCompactor.formatPlainExport(group.entries),
                snackMessage: 'Скопировано ${group.count} записей группы (Plain)',
              ),
              const SizedBox(width: 8),
              _buildCopySmallButton(
                label: 'КОМПАКТ',
                textToCopy: LogCompactor.formatCompactExport(group.entries),
                snackMessage: 'Скопирована компактная сводка группы',
              ),
            ],
          ),
          if (group.elapsedStats != null) ...[
            const SizedBox(height: 6),
            _buildElapsedSummaryBar(group.elapsedStats!),
          ],
          const Divider(height: 12, color: AppColors.border),
          if (activeTab == 0 && hasBuckets)
            _buildBucketsTable(group)
          else if (activeTab == 1)
            _buildOccurrencesTable(group)
          else
            _buildRawGroupLines(group),
        ],
      ),
    );
  }

  Widget _buildSingleExpandedSection(LogEntry entry) {
    final pretty = const JsonEncoder.withIndent('  ').convert(entry.toJson());
    final showJson = _expandedTabByGroup['single_${entry.id}'] == 1;
    final connId = entry.fields['conn']?.toString();

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: AppColors.voidBlack,
        borderRadius: BorderRadius.circular(5),
        border: Border.all(color: AppColors.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _buildSegmentTab(
                label: 'ПОЛЯ',
                selected: !showJson,
                color: AppColors.cyberCyan,
                onTap: () => setState(() {
                  _expandedTabByGroup['single_${entry.id}'] = 0;
                }),
              ),
              const SizedBox(width: 5),
              _buildSegmentTab(
                label: 'JSON',
                selected: showJson,
                color: AppColors.skyBlue,
                onTap: () => setState(() {
                  _expandedTabByGroup['single_${entry.id}'] = 1;
                }),
              ),
              const Spacer(),
              if (connId != null && connId.isNotEmpty) ...[
                InkWell(
                  onTap: () => _showConnectionTraceSheet(connId),
                  borderRadius: BorderRadius.circular(4),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: AppColors.skyBlue.withOpacity(0.14),
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: AppColors.skyBlue.withOpacity(0.45)),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.timeline_rounded, size: 11, color: AppColors.skyBlue),
                        SizedBox(width: 4),
                        Text(
                          'ТРАССА',
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 9,
                            fontWeight: FontWeight.bold,
                            color: AppColors.skyBlue,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              _buildCopySmallButton(
                label: 'JSON',
                textToCopy: pretty,
                snackMessage: 'JSON запись скопирована',
              ),
            ],
          ),
          const Divider(height: 12, color: AppColors.border),
          if (!showJson) ...[
            _buildAlignedKeyValueRow('время', entry.formattedTime),
            _buildAlignedKeyValueRow('источник', '${entry.category.label} / ${entry.tag}'),
            for (final f in entry.fields.entries)
              _buildAlignedKeyValueRow(
                f.key,
                f.value.toString(),
                onTap: f.key == 'conn'
                    ? () => _showConnectionTraceSheet(f.value.toString())
                    : null,
              ),
          ] else
            SelectableText(
              pretty,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 10,
                color: AppColors.textSecondary,
                height: 1.35,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildAlignedKeyValueRow(String key, String value, {VoidCallback? onTap}) {
    final valWidget = Text(
      value,
      style: TextStyle(
        fontFamily: 'monospace',
        fontSize: 9.5,
        color: onTap != null ? AppColors.skyBlue : AppColors.textPrimary,
        decoration: onTap != null ? TextDecoration.underline : null,
        decorationColor: AppColors.skyBlue,
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 84,
            child: Text(
              key,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 9.5,
                color: AppColors.textMuted,
              ),
            ),
          ),
          Expanded(
            child: onTap != null
                ? InkWell(onTap: onTap, child: valWidget)
                : SelectableText(
                    value,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 9.5,
                      color: AppColors.textPrimary,
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildElapsedSummaryBar(ElapsedStats stats) {
    return Row(
      children: [
        const Text(
          'ЗАДЕРЖКА:',
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 9,
            color: AppColors.textMuted,
          ),
        ),
        const SizedBox(width: 6),
        Text(
          'min ${ElapsedStats.formatMs(stats.minMs)}  ·  p50 ${ElapsedStats.formatMs(stats.p50Ms)}  ·  max ${ElapsedStats.formatMs(stats.maxMs)}',
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 9,
            color: _latencyColor(stats.maxMs),
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }

  Widget _buildBucketsTable(LogGroup group) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.only(bottom: 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'ЗНАЧЕНИЕ',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 8.5,
                    color: AppColors.textMuted,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              SizedBox(
                width: 36,
                child: Text(
                  'ШТ',
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 8.5,
                    color: AppColors.textMuted,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              SizedBox(
                width: 74,
                child: Text(
                  'ЗАДЕРЖКА',
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 8.5,
                    color: AppColors.textMuted,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
        ),
        for (int i = 0; i < group.valueBuckets.length; i++)
          _buildValueBucketRow(
            group.valueBuckets[i],
            isLast: i == group.valueBuckets.length - 1,
            showBar: true,
            showConn: true,
          ),
      ],
    );
  }

  Widget _buildOccurrencesTable(LogGroup group) {
    final showAll = _expandedFullGroupKeys.contains(group.groupKey);
    const previewCap = 40;
    final visible = showAll || group.occurrences.length <= previewCap
        ? group.occurrences
        : group.occurrences.sublist(0, previewCap);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Padding(
          padding: EdgeInsets.only(bottom: 4),
          child: Row(
            children: [
              SizedBox(
                width: 76,
                child: Text(
                  'ВРЕМЯ',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 8.5,
                    color: AppColors.textMuted,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              SizedBox(
                width: 48,
                child: Text(
                  'МС',
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 8.5,
                    color: AppColors.textMuted,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'ДЕТАЛИ',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 8.5,
                    color: AppColors.textMuted,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
        ),
        for (final occ in visible)
          Padding(
            padding: const EdgeInsets.only(bottom: 3),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                SizedBox(
                  width: 76,
                  child: Text(
                    occ.entry.formattedTime,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 9,
                      color: AppColors.textMuted,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                SizedBox(
                  width: 48,
                  child: Text(
                    occ.elapsedLabel ?? '—',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 9,
                      color: _latencyColor(occ.elapsedMs),
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _buildHighlightedText(
                    occ.summaryText,
                    const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 9.5,
                      color: AppColors.textSecondary,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (occ.connId != null) ...[
                  const SizedBox(width: 6),
                  _buildConnPill(occ.connId!),
                ],
              ],
            ),
          ),
        if (!showAll && group.occurrences.length > previewCap)
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: InkWell(
              onTap: () {
                setState(() {
                  _expandedFullGroupKeys.add(group.groupKey);
                });
              },
              child: Text(
                'ПОКАЗАТЬ ВСЕ ${group.occurrences.length} ЗАПИСЕЙ',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 9.5,
                  fontWeight: FontWeight.bold,
                  color: AppColors.cyberCyan,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildRawGroupLines(LogGroup group) {
    final showAll = _expandedFullGroupKeys.contains(group.groupKey);
    const previewCap = 40;
    final visibleEntries = showAll || group.entries.length <= previewCap
        ? group.entries
        : group.entries.sublist(0, previewCap);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final item in visibleEntries)
          Padding(
            padding: const EdgeInsets.only(bottom: 3),
            child: SelectableText(
              item.toFormattedLine(),
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 9.5,
                color: AppColors.textSecondary,
                height: 1.3,
              ),
            ),
          ),
        if (!showAll && group.entries.length > previewCap)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: InkWell(
              onTap: () {
                setState(() {
                  _expandedFullGroupKeys.add(group.groupKey);
                });
              },
              child: Text(
                'ПОКАЗАТЬ ВСЕ ${group.entries.length} ЗАПИСЕЙ',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 9.5,
                  fontWeight: FontWeight.bold,
                  color: AppColors.cyberCyan,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildSegmentTab({
    required String label,
    required bool selected,
    required Color color,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(4),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2.5),
        decoration: BoxDecoration(
          color: selected ? color.withOpacity(0.18) : Colors.transparent,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(
            color: selected ? color.withOpacity(0.65) : AppColors.border,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 9,
            fontWeight: FontWeight.bold,
            color: selected ? color : AppColors.textMuted,
          ),
        ),
      ),
    );
  }

  Widget _buildLatencyPill(ElapsedStats stats) {
    final color = _latencyColor(stats.maxMs);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: color.withOpacity(0.12),
        borderRadius: BorderRadius.circular(3),
        border: Border.all(color: color.withOpacity(0.35), width: 0.8),
      ),
      child: Text(
        stats.rangeLabel,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 8.5,
          fontWeight: FontWeight.bold,
          color: color,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }

  Widget _buildConnPill(String connId) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _showConnectionTraceSheet(connId),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(
          color: AppColors.skyBlue.withOpacity(0.12),
          borderRadius: BorderRadius.circular(3),
          border: Border.all(color: AppColors.skyBlue.withOpacity(0.4), width: 0.8),
        ),
        child: Text(
          '#${_shortConn(connId)}',
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 8.5,
            fontWeight: FontWeight.bold,
            color: AppColors.skyBlue,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }

  String _shortConn(String connId) {
    if (connId.length <= 6) return connId;
    return connId.substring(connId.length - 5);
  }

  Color _latencyColor(double? ms) {
    if (ms == null) return AppColors.textMuted;
    if (ms >= 2000) return AppColors.error;
    if (ms >= 500) return AppColors.warning;
    if (ms >= 100) return AppColors.cyberCyan;
    return AppColors.textSecondary;
  }

  void _showConnectionTraceSheet(String connId) {
    final combined = [..._logs, ..._pausedLogs];
    final traced = LogCompactor.traceByConnection(combined, connId);
    final elapsedStats = ElapsedStats.fromEntries(traced);

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.voidDark,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
        side: BorderSide(color: AppColors.borderSubtle),
      ),
      builder: (sheetCtx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.62,
          minChildSize: 0.35,
          maxChildSize: 0.92,
          builder: (_, scrollCtrl) {
            return Column(
              children: [
                Container(
                  margin: const EdgeInsets.only(top: 8, bottom: 6),
                  width: 36,
                  height: 3.5,
                  decoration: BoxDecoration(
                    color: AppColors.borderSubtle,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 4, 14, 8),
                  child: Row(
                    children: [
                      const Icon(Icons.timeline_rounded, color: AppColors.skyBlue, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'СОЕДИНЕНИЕ #$connId',
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                                color: AppColors.textPrimary,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              traced.isEmpty
                                  ? 'События не найдены'
                                  : '${traced.length} шагов • ${traced.first.shortTime}–${traced.last.shortTime}'
                                      '${elapsedStats != null ? ' • max ${ElapsedStats.formatMs(elapsedStats.maxMs)}' : ''}',
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 9.5,
                                color: AppColors.textMuted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      TextButton(
                        onPressed: () {
                          Navigator.of(sheetCtx).pop();
                          _updateFilter(() {
                            _connFilter = connId;
                            _expandedKeys.clear();
                          });
                        },
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          minimumSize: Size.zero,
                        ),
                        child: const Text(
                          'В ЛЕНТУ',
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                            color: AppColors.neonEmerald,
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      _buildCopySmallButton(
                        label: 'КОПИЯ',
                        textToCopy: LogCompactor.formatPlainExport(traced),
                        snackMessage: 'Цепочка #$connId скопирована (${traced.length} шагов)',
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1, color: AppColors.border),
                Expanded(
                  child: traced.isEmpty
                      ? const Center(
                          child: Text(
                            'Нет записей для этого conn ID',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11,
                              color: AppColors.textMuted,
                            ),
                          ),
                        )
                      : ListView.builder(
                          controller: scrollCtrl,
                          padding: const EdgeInsets.all(12),
                          itemCount: traced.length,
                          itemBuilder: (_, idx) {
                            final step = traced[idx];
                            final isLast = idx == traced.length - 1;
                            final stepColor = _levelColor(step.level);
                            final comp = step.fields['component']?.toString() ?? step.tag;
                            final elapsedStr = step.fields['elapsed']?.toString();
                            final elapsedMs = ElapsedStats.parseDurationMs(elapsedStr);

                            return IntrinsicHeight(
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  SizedBox(
                                    width: 18,
                                    child: Column(
                                      children: [
                                        const SizedBox(height: 5),
                                        Container(
                                          width: 7,
                                          height: 7,
                                          decoration: BoxDecoration(
                                            color: stepColor,
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                        if (!isLast)
                                          Expanded(
                                            child: Container(
                                              width: 1.2,
                                              color: AppColors.borderSubtle,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Padding(
                                      padding: const EdgeInsets.only(bottom: 10),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 6,
                                        ),
                                        decoration: BoxDecoration(
                                          color: AppColors.surface,
                                          borderRadius: BorderRadius.circular(5),
                                          border: Border.all(
                                            color: step.level == LogLevel.error
                                                ? AppColors.error.withOpacity(0.55)
                                                : AppColors.border,
                                          ),
                                        ),
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              children: [
                                                Text(
                                                  step.formattedTime,
                                                  style: const TextStyle(
                                                    fontFamily: 'monospace',
                                                    fontSize: 9,
                                                    color: AppColors.textMuted,
                                                    fontFeatures: [FontFeature.tabularFigures()],
                                                  ),
                                                ),
                                                const SizedBox(width: 6),
                                                Expanded(
                                                  child: Text(
                                                    comp,
                                                    style: const TextStyle(
                                                      fontFamily: 'monospace',
                                                      fontSize: 9.5,
                                                      fontWeight: FontWeight.bold,
                                                      color: AppColors.skyBlue,
                                                    ),
                                                    overflow: TextOverflow.ellipsis,
                                                  ),
                                                ),
                                                if (elapsedStr != null)
                                                  Text(
                                                    elapsedStr,
                                                    style: TextStyle(
                                                      fontFamily: 'monospace',
                                                      fontSize: 9,
                                                      fontWeight: FontWeight.bold,
                                                      color: _latencyColor(elapsedMs),
                                                      fontFeatures: const [
                                                        FontFeature.tabularFigures(),
                                                      ],
                                                    ),
                                                  ),
                                              ],
                                            ),
                                            const SizedBox(height: 3),
                                            SelectableText(
                                              step.message,
                                              style: TextStyle(
                                                fontFamily: 'monospace',
                                                fontSize: 10,
                                                color: step.level == LogLevel.error
                                                    ? AppColors.error
                                                    : AppColors.textPrimary,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildMessageText(String text, TextStyle baseStyle) {
    final q = _searchQuery.trim();
    if (q.isNotEmpty) {
      return _buildHighlightedText(text, baseStyle);
    }

    if (!_slotRegex.hasMatch(text)) {
      return Text(text, style: baseStyle);
    }

    final spans = <TextSpan>[];
    var cursor = 0;
    for (final m in _slotRegex.allMatches(text)) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, m.start)));
      }
      spans.add(
        TextSpan(
          text: m.group(0),
          style: baseStyle.copyWith(
            color: AppColors.cyberCyan,
            fontWeight: FontWeight.bold,
          ),
        ),
      );
      cursor = m.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }
    return RichText(text: TextSpan(style: baseStyle, children: spans));
  }

  Widget _buildCopySmallButton({
    required String label,
    required String textToCopy,
    required String snackMessage,
  }) {
    return InkWell(
      onTap: () {
        Clipboard.setData(ClipboardData(text: textToCopy));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(snackMessage),
            backgroundColor: AppColors.cyberCyan,
          ),
        );
      },
      child: Row(
        children: [
          const Icon(Icons.copy_rounded, size: 12, color: AppColors.cyberCyan),
          const SizedBox(width: 4),
          Text(
            label,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 9.5,
              fontWeight: FontWeight.bold,
              color: AppColors.cyberCyan,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBadge(String text, Color color, {bool outlined = false}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
      decoration: BoxDecoration(
        color: outlined ? Colors.transparent : color.withOpacity(0.18),
        borderRadius: BorderRadius.circular(3),
        border: Border.all(
          color: outlined ? color.withOpacity(0.55) : color.withOpacity(0.4),
          width: 0.8,
        ),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 9,
          fontWeight: FontWeight.bold,
          color: color,
        ),
      ),
    );
  }

  Widget _buildHighlightedText(
    String text,
    TextStyle baseStyle, {
    int? maxLines,
    TextOverflow? overflow,
  }) {
    final q = _searchQuery.trim();
    if (q.isEmpty) {
      return Text(text, style: baseStyle, maxLines: maxLines, overflow: overflow);
    }

    final lowerText = text.toLowerCase();
    final lowerQuery = q.toLowerCase();
    if (!lowerText.contains(lowerQuery)) {
      return Text(text, style: baseStyle, maxLines: maxLines, overflow: overflow);
    }

    final spans = <TextSpan>[];
    int start = 0;
    while (true) {
      final index = lowerText.indexOf(lowerQuery, start);
      if (index < 0) {
        if (start < text.length) {
          spans.add(TextSpan(text: text.substring(start)));
        }
        break;
      }
      if (index > start) {
        spans.add(TextSpan(text: text.substring(start, index)));
      }
      spans.add(
        TextSpan(
          text: text.substring(index, index + q.length),
          style: baseStyle.copyWith(
            backgroundColor: AppColors.cyberCyan.withOpacity(0.28),
            color: AppColors.textPrimary,
            fontWeight: FontWeight.bold,
          ),
        ),
      );
      start = index + q.length;
    }

    return RichText(
      maxLines: maxLines,
      overflow: overflow ?? TextOverflow.clip,
      text: TextSpan(style: baseStyle, children: spans),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.terminal_rounded, color: AppColors.textMuted, size: 32),
            const SizedBox(height: 10),
            Text(
              _hasActiveFilters
                  ? 'Совпадений не найдено'
                  : 'Журнал событий пока пуст',
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
                fontFamily: 'monospace',
                fontWeight: FontWeight.bold,
              ),
            ),
            if (_hasActiveFilters) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: _resetFilters,
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: AppColors.cyberCyan),
                  foregroundColor: AppColors.cyberCyan,
                ),
                icon: const Icon(Icons.filter_alt_off_rounded, size: 15),
                label: const Text(
                  'СБРОСИТЬ ФИЛЬТРЫ',
                  style: TextStyle(fontFamily: 'monospace', fontSize: 10.5),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _MountedItemRef {
  const _MountedItemRef(this.context, this.group, this.index);

  final BuildContext context;
  final LogGroup group;
  final int index;
}

class _VisibleItemMetrics {
  const _VisibleItemMetrics({
    required this.ref,
    required this.relDy,
    required this.height,
  });

  final _MountedItemRef ref;
  final double relDy;
  final double height;
}

class _ScrollAnchor {
  const _ScrollAnchor({
    required this.primaryEntryId,
    required this.entryIds,
    required this.logIndex,
    required this.timestamp,
    required this.relDy,
  });

  final int primaryEntryId;
  final Set<int> entryIds;
  final int logIndex;
  final DateTime timestamp;
  final double relDy;
}

/// Registers mounted list item contexts and indices so filter/mode updates
/// can anchor scroll position to the selected or first visible item.
class _MountedLogItem extends StatefulWidget {
  const _MountedLogItem({
    super.key,
    required this.itemKey,
    required this.group,
    required this.index,
    required this.registry,
    required this.child,
  });

  final String itemKey;
  final LogGroup group;
  final int index;
  final Map<String, _MountedItemRef> registry;
  final Widget child;

  @override
  State<_MountedLogItem> createState() => _MountedLogItemState();
}

class _MountedLogItemState extends State<_MountedLogItem> {
  void _register() {
    widget.registry[widget.itemKey] = _MountedItemRef(
      context,
      widget.group,
      widget.index,
    );
  }

  @override
  void initState() {
    super.initState();
    _register();
  }

  @override
  void didUpdateWidget(covariant _MountedLogItem oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.itemKey != widget.itemKey &&
        oldWidget.registry[oldWidget.itemKey]?.context == context) {
      oldWidget.registry.remove(oldWidget.itemKey);
    }
    _register();
  }

  @override
  void dispose() {
    if (widget.registry[widget.itemKey]?.context == context) {
      widget.registry.remove(widget.itemKey);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
