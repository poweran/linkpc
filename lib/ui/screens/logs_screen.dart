import 'dart:async';
import 'dart:convert';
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
  static const int _maxAnimatedBatch = 8;

  final List<LogEntry> _logs = [];
  final List<LogEntry> _incomingBatch = [];
  final List<LogEntry> _pausedLogs = [];
  final Set<int> _newEntryIds = {};
  Timer? _batchFlushTimer;
  StreamSubscription<LogEntry>? _logSub;
  late final LogAutoScrollController _autoScrollController;
  final TextEditingController _searchController = TextEditingController();

  final Set<LogLevel> _selectedLevels = {};
  final Set<LogCategory> _selectedCategories = {};
  String _searchQuery = '';
  String? _logFilePath;
  final Set<String> _expandedKeys = {};
  final Set<String> _expandedFullGroupKeys = {};
  String? _selectedGroupKey;

  final GlobalKey _listViewportKey = GlobalKey();
  final Map<String, _MountedItemRef> _mountedItems = {};
  int _anchorRequestId = 0;

  bool _groupSimilar = StorageService.getLogsGroupSimilar();
  bool _compactMode = StorageService.getLogsCompactMode();
  bool _foldContext = StorageService.getLogsFoldContext();

  @override
  void initState() {
    super.initState();
    _autoScrollController = LogAutoScrollController(
      topThreshold: 12.0,
      onStateChanged: () {
        if (mounted) setState(() {});
      },
      onResumedAtTop: _flushPausedLogs,
    );

    _logs.addAll(_buildHeaderEntries());
    _logs.addAll(VpnService.logHistory);

    _loadNativeData();

    _logSub = VpnService.logsStream.listen((entry) {
      if (!mounted) return;
      _incomingBatch.add(entry);
      _batchFlushTimer ??= Timer(const Duration(milliseconds: 150), _flushIncomingBatch);
    });
  }

  void _flushIncomingBatch() {
    _batchFlushTimer = null;
    if (!mounted || _incomingBatch.isEmpty) return;

    final batch = List<LogEntry>.from(_incomingBatch);
    _incomingBatch.clear();

    if (_autoScrollController.autoScroll) {
      setState(() {
        _appendLogs(_logs, batch, animateMatches: true);
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _autoScrollController.autoScroll) {
          _autoScrollController.scrollToTopSmoothly();
        }
      });
    } else {
      // Keep the viewport anchored while the user reads older entries below.
      setState(() {
        _pausedLogs.addAll(batch);
        if (_pausedLogs.length > _maxLogs) {
          _pausedLogs.removeRange(0, _pausedLogs.length - _maxLogs);
        }
      });
    }
  }

  void _flushPausedLogs() {
    if (_pausedLogs.isEmpty) return;
    final atTop = _autoScrollController.scrollController.hasClients &&
        _autoScrollController.scrollController.offset <= _autoScrollController.topThreshold;
    _appendLogs(_logs, _pausedLogs, animateMatches: atTop);
    _pausedLogs.clear();
  }

  void _appendLogs(
    List<LogEntry> target,
    List<LogEntry> additions, {
    required bool animateMatches,
  }) {
    target.addAll(additions);
    if (target.length > _maxLogs) {
      target.removeRange(0, target.length - _maxLogs);
    }

    if (!animateMatches) return;

    final matching = additions.where((entry) => entry.matches(
      levels: _selectedLevels,
      categories: _selectedCategories,
      query: _searchQuery,
    )).toList();

    if (matching.isNotEmpty && matching.length <= _maxAnimatedBatch) {
      for (final entry in matching) {
        _newEntryIds.add(entry.id);
      }
    }
  }

  List<LogEntry> _buildHeaderEntries() {
    return [
      LogEntry(
        level: LogLevel.info,
        category: LogCategory.system,
        tag: 'System',
        message: 'Консоль диагностики linkpc инициализирована',
        fields: {
          'version': AppConstants.displayVersion,
          'core': 'sing-box (libbox)',
          'transport': 'XHTTP',
        },
      ),
    ];
  }

  Future<void> _loadNativeData() async {
    final prevCount = _logs.length;
    final nativeLogs = await VpnService.getNativeLogs();
    final path = await VpnService.getNativeLogFilePath();
    if (!mounted) return;

    if (!_autoScrollController.autoScroll && prevCount > 1) {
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
      _logs.addAll(_buildHeaderEntries());
      _logs.addAll(loaded);
      if (_logs.length > _maxLogs) {
        _logs.removeRange(0, _logs.length - _maxLogs);
      }

      if (prevCount > 1 && loaded.length > prevCount - 1) {
        final addedCount = loaded.length - (prevCount - 1);
        if (addedCount <= _maxAnimatedBatch) {
          final newer = loaded.sublist(loaded.length - addedCount);
          for (final entry in newer) {
            _newEntryIds.add(entry.id);
          }
        }
      }
    });

    if (_autoScrollController.autoScroll) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _autoScrollController.autoScroll) {
          _autoScrollController.scrollToTopSmoothly();
        }
      });
    }
  }

  /// Filtered logs in reverse-chronological order (newest at top, oldest at bottom).
  List<LogEntry> get _filteredLogs {
    final result = <LogEntry>[];
    for (int i = _logs.length - 1; i >= 0; i--) {
      final entry = _logs[i];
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

  Map<LogLevel, int> get _levelCounts {
    final counts = {
      for (final level in LogLevel.values) level: 0,
    };
    for (final entry in _logs) {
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
    final counts = {
      for (final cat in LogCategory.values) cat: 0,
    };
    for (final entry in _logs) {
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
      _selectedLevels.isNotEmpty || _selectedCategories.isNotEmpty || _searchQuery.trim().isNotEmpty;

  void _updateFilter(VoidCallback mutate) {
    final anchor = _captureScrollAnchor();
    setState(() {
      _newEntryIds.clear();
      mutate();
    });
    _scheduleRestoreAnchor(anchor);
  }

  void _updateViewMode(VoidCallback mutate) {
    final anchor = _captureScrollAnchor();
    setState(() {
      mutate();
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

      final groups = _groupSimilar ? LogCompactor.groupEntries(filtered) : null;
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
      _searchController.clear();
    });
  }

  void _copyLogs({required String mode}) {
    final allMatching = <LogEntry>[];
    final combined = [..._logs, ..._pausedLogs];
    for (int i = combined.length - 1; i >= 0; i--) {
      final entry = combined[i];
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
    _batchFlushTimer?.cancel();
    _batchFlushTimer = null;
    _anchorRequestId++;
    setState(() {
      _logs.clear();
      _incomingBatch.clear();
      _pausedLogs.clear();
      _newEntryIds.clear();
      _expandedKeys.clear();
      _expandedFullGroupKeys.clear();
      _selectedGroupKey = null;
      _mountedItems.clear();
      _autoScrollController.autoScroll = true;
      _logs.addAll(VpnService.logHistory);
    });
  }

  LogGroup _singleEntryGroup(LogEntry entry) {
    final common = <String, String>{};
    for (final f in entry.fields.entries) {
      if (f.key == 'component') continue;
      common[f.key] = f.value.toString();
    }
    return LogGroup(
      groupKey: 'single_${entry.id}',
      entries: [entry],
      displayMessage: entry.message,
      commonFields: common,
      variedFields: const {},
      variedParams: const {},
    );
  }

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
    _batchFlushTimer?.cancel();
    _logSub?.cancel();
    _autoScrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final filtered = _filteredLogs;
    final groups = _groupSimilar ? LogCompactor.groupEntries(filtered) : const <LogGroup>[];
    final itemCount = _groupSimilar ? groups.length : filtered.length;
    final levelCounts = _levelCounts;
    final categoryCounts = _categoryCounts;
    final isAutoScroll = _autoScrollController.autoScroll;
    final statusSuffix = isAutoScroll
        ? ' • АВТОСКРОЛЛ'
        : (_pausedLogs.isNotEmpty ? ' • ПАУЗА (+${_pausedLogs.length})' : ' • ПАУЗА');
    final countHeader = _groupSimilar
        ? '${groups.length} ГРУПП (${filtered.length}/${_logs.length})$statusSuffix'
        : '${filtered.length} / ${_logs.length} ЗАПИСЕЙ$statusSuffix';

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
            Text(
              countHeader,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: AppColors.skyBlue,
                fontSize: 9.5,
                fontFamily: 'monospace',
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            onPressed: () {
              if (isAutoScroll) {
                _autoScrollController.pause();
              } else {
                _autoScrollController.resumeAndScrollToTop();
              }
            },
            icon: Icon(
              isAutoScroll ? Icons.vertical_align_top_rounded : Icons.pause_circle_outline_rounded,
              color: isAutoScroll ? AppColors.cyberCyan : AppColors.textMuted,
              size: 20,
            ),
            tooltip: isAutoScroll
                ? 'Автопрокрутка к новым активна'
                : 'Автопрокрутка на паузе (нажмите, чтобы перейти к новым)',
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
          _buildSearchAndFilters(levelCounts, categoryCounts),
          if (_logFilePath != null && _logFilePath!.isNotEmpty)
            InkWell(
              onTap: () {
                Clipboard.setData(ClipboardData(text: _logFilePath!));
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Путь к файлу логов скопирован'),
                    backgroundColor: AppColors.cyberCyan,
                  ),
                );
              },
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                color: AppColors.voidDark,
                child: Row(
                  children: [
                    const Icon(Icons.insert_drive_file_outlined, size: 12, color: AppColors.textMuted),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'NDJSON: $_logFilePath',
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 9.5,
                          color: AppColors.textMuted,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const Icon(Icons.content_copy, size: 11, color: AppColors.textMuted),
                  ],
                ),
              ),
            ),
          const Divider(height: 1, color: AppColors.border),
          Expanded(
            child: Container(
              color: AppColors.voidBlack,
              child: itemCount == 0
                  ? _buildEmptyState()
                  : NotificationListener<ScrollStartNotification>(
                      onNotification: (notification) {
                        if (notification.dragDetails != null) {
                          _autoScrollController.onUserDragStart();
                        }
                        return false;
                      },
                      child: ListView.builder(
                        key: _listViewportKey,
                        controller: _autoScrollController.scrollController,
                        padding: EdgeInsets.all(_compactMode ? 8 : 10),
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
          ),
        ],
      ),
    );
  }

  Widget _buildSearchAndFilters(
    Map<LogLevel, int> levelCounts,
    Map<LogCategory, int> categoryCounts,
  ) {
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

    final hasMetadataRow = group.commonFields.isNotEmpty ||
        group.variedParams.isNotEmpty ||
        group.variedFields.isNotEmpty;

    return InkWell(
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
      borderRadius: BorderRadius.circular(6),
      child: Container(
        decoration: BoxDecoration(
          color: AppColors.voidDark,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: isExpanded ? levelColor.withOpacity(0.55) : AppColors.border,
            width: 1,
          ),
        ),
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                width: _compactMode ? 2.5 : 3,
                decoration: BoxDecoration(
                  color: levelColor,
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(6),
                    bottomLeft: Radius.circular(6),
                  ),
                ),
              ),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: _compactMode ? 7 : 9,
                    vertical: _compactMode ? 4 : 7,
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
                      _buildHighlightedText(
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
                      if (hasMetadataRow) ...[
                        SizedBox(height: _compactMode ? 3 : 6),
                        _buildMetadataSection(group),
                      ],
                      if (isExpanded) ...[
                        const SizedBox(height: 8),
                        _buildExpandedSection(group),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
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
    return Wrap(
      spacing: _compactMode ? 5 : 6,
      runSpacing: _compactMode ? 2 : 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          timeLabel,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: _compactMode ? 9.5 : 10,
            color: AppColors.textMuted,
          ),
        ),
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
        if (group.count > 1)
          _buildBadge('×${group.count}', AppColors.neonEmerald),
        if (sameContextAsPrev)
          const Text(
            '↳',
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 10,
              color: AppColors.textMuted,
            ),
          )
        else if (_compactMode)
          _buildHighlightedText(
            LogCompactor.compactContextLabel(entry),
            TextStyle(
              fontFamily: 'monospace',
              fontSize: 9.5,
              color: categoryColor,
            ),
          )
        else ...[
          _buildBadge(entry.category.label, categoryColor),
          _buildBadge(entry.tag.toUpperCase(), categoryColor, outlined: true),
          if (component != null && component.isNotEmpty)
            _buildHighlightedText(
              component,
              const TextStyle(
                fontFamily: 'monospace',
                fontSize: 10,
                color: AppColors.skyBlue,
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildMetadataSection(LogGroup group) {
    final tokens = <_MetadataToken>[];

    for (final p in group.variedParams.entries) {
      tokens.add(_MetadataToken(
        label: '${p.key}: ${_formatPreviewValues(p.value)}',
        accent: AppColors.cyberCyan,
      ));
    }
    for (final f in group.commonFields.entries) {
      final val = _compactMode ? LogCompactor.shortenDisplayValue(f.value) : f.value;
      tokens.add(_MetadataToken(
        label: '${f.key}=$val',
        accent: AppColors.textSecondary,
      ));
    }
    for (final f in group.variedFields.entries) {
      tokens.add(_MetadataToken(
        label: '${f.key}: ${_formatPreviewValues(f.value)}',
        accent: AppColors.skyBlue,
      ));
    }

    if (_compactMode) {
      return Wrap(
        spacing: 8,
        runSpacing: 2,
        children: tokens.map((t) {
          return _buildHighlightedText(
            t.label,
            TextStyle(
              fontFamily: 'monospace',
              fontSize: 9,
              color: t.accent,
            ),
          );
        }).toList(),
      );
    }

    return Wrap(
      spacing: 5,
      runSpacing: 4,
      children: tokens.map((t) {
        final isHighlighted = t.accent != AppColors.textSecondary;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(
              color: isHighlighted ? t.accent.withOpacity(0.45) : AppColors.border,
            ),
          ),
          child: _buildHighlightedText(
            t.label,
            TextStyle(
              fontFamily: 'monospace',
              fontSize: 9.5,
              color: t.accent,
            ),
          ),
        );
      }).toList(),
    );
  }

  String _formatPreviewValues(Map<String, int> counts) {
    final q = _searchQuery.trim().toLowerCase();
    final formatted = LogCompactor.formatValueCounts(counts);
    final ordered = q.isEmpty
        ? formatted
        : [
            ...formatted.where((s) => s.toLowerCase().contains(q)),
            ...formatted.where((s) => !s.toLowerCase().contains(q)),
          ];

    const maxPreview = 5;
    final shortened = ordered
        .take(maxPreview)
        .map((v) => _compactMode ? LogCompactor.shortenDisplayValue(v) : v)
        .toList();
    if (ordered.length > maxPreview) {
      shortened.add('+${ordered.length - maxPreview}');
    }
    return shortened.join(', ');
  }

  Widget _buildExpandedSection(LogGroup group) {
    if (group.count == 1) {
      final entry = group.newest;
      final pretty = const JsonEncoder.withIndent('  ').convert(entry.toJson());
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: AppColors.voidBlack,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: AppColors.borderSubtle),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'STRUCTURED JSON • ${entry.category.label}',
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 9.5,
                    fontWeight: FontWeight.bold,
                    color: AppColors.cyberCyan,
                  ),
                ),
                _buildCopySmallButton(
                  label: 'JSON',
                  textToCopy: pretty,
                  snackMessage: 'JSON запись скопирована',
                ),
              ],
            ),
            const SizedBox(height: 5),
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

    final showAll = _expandedFullGroupKeys.contains(group.groupKey);
    const previewCap = 40;
    final visibleEntries =
        showAll || group.entries.length <= previewCap
            ? group.entries
            : group.entries.sublist(0, previewCap);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: AppColors.voidBlack,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: AppColors.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'ВХОЖДЕНИЙ В ГРУППУ: ${group.count}',
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 9.5,
                  fontWeight: FontWeight.bold,
                  color: AppColors.neonEmerald,
                ),
              ),
              Row(
                children: [
                  _buildCopySmallButton(
                    label: 'PLAIN',
                    textToCopy: LogCompactor.formatPlainExport(group.entries),
                    snackMessage: 'Скопировано ${group.count} записей группы (Plain)',
                  ),
                  const SizedBox(width: 10),
                  _buildCopySmallButton(
                    label: 'КОМПАКТ',
                    textToCopy: LogCompactor.formatCompactExport(group.entries),
                    snackMessage: 'Скопирована компактная сводка группы',
                  ),
                ],
              ),
            ],
          ),
          if (group.variedParams.isNotEmpty || group.variedFields.isNotEmpty) ...[
            const SizedBox(height: 6),
            for (final p in group.variedParams.entries)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: SelectableText(
                  '${p.key}: ${LogCompactor.formatValueCounts(p.value, collapseContiguousInts: false).join(', ')}',
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 9.5,
                    color: AppColors.cyberCyan,
                  ),
                ),
              ),
            for (final f in group.variedFields.entries)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: SelectableText(
                  '${f.key}: ${LogCompactor.formatValueCounts(f.value, collapseContiguousInts: false).join(', ')}',
                  style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 9.5,
                    color: AppColors.skyBlue,
                  ),
                ),
              ),
          ],
          const Divider(height: 12, color: AppColors.border),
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
      ),
    );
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

  Widget _buildHighlightedText(String text, TextStyle baseStyle) {
    final q = _searchQuery.trim();
    if (q.isEmpty) {
      return Text(text, style: baseStyle);
    }

    final lowerText = text.toLowerCase();
    final lowerQuery = q.toLowerCase();
    if (!lowerText.contains(lowerQuery)) {
      return Text(text, style: baseStyle);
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

class _MetadataToken {
  const _MetadataToken({required this.label, required this.accent});

  final String label;
  final Color accent;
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
