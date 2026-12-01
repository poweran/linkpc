import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/constants/app_colors.dart';
import '../../core/constants/app_constants.dart';
import '../../core/models/log_entry.dart';
import '../../core/services/vpn_service.dart';

class LogsScreen extends StatefulWidget {
  const LogsScreen({super.key});

  @override
  State<LogsScreen> createState() => _LogsScreenState();
}

class _LogsScreenState extends State<LogsScreen> {
  final List<LogEntry> _logs = [];
  final List<LogEntry> _pendingLogs = [];
  Timer? _batchFlushTimer;
  StreamSubscription<LogEntry>? _logSub;
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _searchController = TextEditingController();

  bool _autoScroll = true;
  final Set<LogLevel> _selectedLevels = {};
  final Set<LogCategory> _selectedCategories = {};
  String _searchQuery = '';
  String? _logFilePath;
  final Set<int> _expandedIds = {};

  @override
  void initState() {
    super.initState();
    _logs.addAll(_buildHeaderEntries());
    _logs.addAll(VpnService.logHistory);

    _loadNativeData();

    _logSub = VpnService.logsStream.listen((entry) {
      if (!mounted) return;
      _pendingLogs.add(entry);
      _batchFlushTimer ??= Timer(const Duration(milliseconds: 150), () {
        _batchFlushTimer = null;
        if (!mounted || _pendingLogs.isEmpty) return;
        setState(() {
          _logs.addAll(_pendingLogs);
          _pendingLogs.clear();
          if (_logs.length > 1500) {
            _logs.removeRange(0, _logs.length - 1500);
          }
        });
        if (_autoScroll && _scrollController.hasClients) {
          _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
        }
      });
    });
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
    final nativeLogs = await VpnService.getNativeLogs();
    final path = await VpnService.getNativeLogFilePath();
    if (!mounted) return;

    setState(() {
      _logFilePath = path;
      _logs.clear();
      _logs.addAll(_buildHeaderEntries());
      if (nativeLogs.isNotEmpty) {
        _logs.addAll(nativeLogs);
      } else if (VpnService.logHistory.isNotEmpty) {
        _logs.addAll(VpnService.logHistory);
      }
    });

    if (_autoScroll) {
      Future.delayed(const Duration(milliseconds: 150), () {
        if (mounted && _scrollController.hasClients) {
          _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
        }
      });
    }
  }

  List<LogEntry> get _filteredLogs {
    return _logs.where((entry) {
      return entry.matches(
        levels: _selectedLevels,
        categories: _selectedCategories,
        query: _searchQuery,
      );
    }).toList();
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

  void _resetFilters() {
    setState(() {
      _selectedLevels.clear();
      _selectedCategories.clear();
      _searchQuery = '';
      _searchController.clear();
    });
  }

  void _copyLogs({required bool asJson}) {
    final filtered = _filteredLogs;
    final textToCopy = asJson
        ? filtered.map((e) => e.toJsonLine()).join('\n')
        : filtered.map((e) => e.toFormattedLine()).join('\n');
    Clipboard.setData(ClipboardData(text: textToCopy));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          asJson
              ? 'Скопировано ${filtered.length} записей (JSONL)'
              : 'Скопировано ${filtered.length} записей лога',
        ),
        backgroundColor: AppColors.cyberCyan,
      ),
    );
  }

  Future<void> _clearLogs() async {
    await VpnService.clearLogs();
    if (!mounted) return;
    setState(() {
      _logs.clear();
      _expandedIds.clear();
      _logs.addAll(VpnService.logHistory);
    });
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
    _scrollController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final filtered = _filteredLogs;
    final levelCounts = _levelCounts;
    final categoryCounts = _categoryCounts;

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
              '${filtered.length} / ${_logs.length} ЗАПИСЕЙ${_autoScroll ? " • АВТОСКРОЛЛ" : ""}',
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
              setState(() {
                _autoScroll = !_autoScroll;
              });
              if (_autoScroll && _scrollController.hasClients) {
                _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
              }
            },
            icon: Icon(
              _autoScroll ? Icons.vertical_align_bottom_rounded : Icons.pause_circle_outline_rounded,
              color: _autoScroll ? AppColors.cyberCyan : AppColors.textMuted,
              size: 20,
            ),
            tooltip: _autoScroll ? 'Автопрокрутка активна' : 'Автопрокрутка на паузе',
          ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.copy_rounded, color: AppColors.cyberCyan, size: 20),
            tooltip: 'Копировать логи',
            color: AppColors.surface,
            onSelected: (value) {
              _copyLogs(asJson: value == 'jsonl');
            },
            itemBuilder: (context) => [
              const PopupMenuItem(
                value: 'text',
                child: Text(
                  'Копировать как текст',
                  style: TextStyle(color: AppColors.textPrimary, fontSize: 12, fontFamily: 'monospace'),
                ),
              ),
              const PopupMenuItem(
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
              child: filtered.isEmpty
                  ? _buildEmptyState()
                  : ListView.separated(
                      controller: _scrollController,
                      padding: const EdgeInsets.all(10),
                      itemCount: filtered.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 6),
                      itemBuilder: (context, index) => _buildLogCard(filtered[index]),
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
                    onChanged: (value) {
                      setState(() {
                        _searchQuery = value;
                      });
                    },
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
                                setState(() {
                                  _searchQuery = '';
                                });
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
                  onTap: () => setState(() => _selectedLevels.clear()),
                ),
                const SizedBox(width: 6),
                for (final level in [LogLevel.error, LogLevel.warn, LogLevel.info, LogLevel.debug]) ...[
                  _buildFilterChip(
                    label: '${level.label} (${levelCounts[level] ?? 0})',
                    isSelected: _selectedLevels.contains(level),
                    color: _levelColor(level),
                    onTap: () {
                      setState(() {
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
                  onTap: () => setState(() => _selectedCategories.clear()),
                ),
                const SizedBox(width: 6),
                for (final cat in LogCategory.values) ...[
                  _buildFilterChip(
                    label: '${cat.label} (${categoryCounts[cat] ?? 0})',
                    isSelected: _selectedCategories.contains(cat),
                    color: _categoryColor(cat),
                    onTap: () {
                      setState(() {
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

  Widget _buildLogCard(LogEntry entry) {
    final levelColor = _levelColor(entry.level);
    final categoryColor = _categoryColor(entry.category);
    final isExpanded = _expandedIds.contains(entry.id);
    final component = entry.fields['component']?.toString();
    final extraFields = Map<String, dynamic>.from(entry.fields)..remove('component');

    return InkWell(
      onTap: () {
        setState(() {
          if (!_expandedIds.remove(entry.id)) {
            _expandedIds.add(entry.id);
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
                width: 3,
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
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            entry.formattedTime,
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 10,
                              color: AppColors.textMuted,
                            ),
                          ),
                          _buildBadge(entry.level.shortLabel, levelColor),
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
                      ),
                      const SizedBox(height: 5),
                      _buildHighlightedText(
                        entry.message,
                        TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11,
                          color: entry.level == LogLevel.error
                              ? AppColors.error
                              : AppColors.textPrimary,
                          height: 1.35,
                        ),
                      ),
                      if (extraFields.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 5,
                          runSpacing: 4,
                          children: extraFields.entries.map((field) {
                            return Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              decoration: BoxDecoration(
                                color: AppColors.surface,
                                borderRadius: BorderRadius.circular(4),
                                border: Border.all(color: AppColors.border),
                              ),
                              child: _buildHighlightedText(
                                '${field.key}=${field.value}',
                                const TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 9.5,
                                  color: AppColors.textSecondary,
                                ),
                              ),
                            );
                          }).toList(),
                        ),
                      ],
                      if (isExpanded) ...[
                        const SizedBox(height: 8),
                        Container(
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
                                  InkWell(
                                    onTap: () {
                                      final pretty = const JsonEncoder.withIndent('  ').convert(entry.toJson());
                                      Clipboard.setData(ClipboardData(text: pretty));
                                      ScaffoldMessenger.of(context).showSnackBar(
                                        const SnackBar(
                                          content: Text('JSON запись скопирована'),
                                          backgroundColor: AppColors.cyberCyan,
                                        ),
                                      );
                                    },
                                    child: const Row(
                                      children: [
                                        Icon(Icons.copy_rounded, size: 12, color: AppColors.cyberCyan),
                                        SizedBox(width: 4),
                                        Text(
                                          'JSON',
                                          style: TextStyle(
                                            fontFamily: 'monospace',
                                            fontSize: 9.5,
                                            fontWeight: FontWeight.bold,
                                            color: AppColors.cyberCyan,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 5),
                              SelectableText(
                                const JsonEncoder.withIndent('  ').convert(entry.toJson()),
                                style: const TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 10,
                                  color: AppColors.textSecondary,
                                  height: 1.35,
                                ),
                              ),
                            ],
                          ),
                        ),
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
