import 'dart:async';
import 'dart:io';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../app.dart';
import '../../core/constants/app_colors.dart';
import '../../core/constants/app_constants.dart';
import '../../core/models/log_entry.dart';
import '../../core/models/traffic_stats.dart';
import '../../core/models/user_profile.dart';
import '../../core/models/vpn_state.dart';
import '../../core/services/api_service.dart';
import '../../core/services/ping_service.dart';
import '../../core/services/speed_test_service.dart';
import '../../core/services/storage_service.dart';
import '../../core/services/update_service.dart';
import '../../core/services/vpn_service.dart';
import '../../core/utils/formatters.dart';
import '../../core/utils/log_compactor.dart';
import '../widgets/connect_power_button.dart';
import '../widgets/cyber_card.dart';
import '../widgets/log_toggle_switch.dart';
import '../widgets/multidimensional_space.dart';
import '../widgets/smooth_log_reveal.dart';
import '../widgets/status_badge.dart';
import '../widgets/telemetry_bar.dart';
import '../widgets/traffic_card.dart';
import 'import_screen.dart';
import 'logs_screen.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with WidgetsBindingObserver, RouteAware {
  UserProfile _profile = UserProfile.empty();
  VpnStatus _status = VpnStatus.disconnected;
  TrafficStats _traffic = TrafficStats.empty();
  int? _downPingMs;
  int? _downJitterMs;
  int? _upPingMs;
  int? _upJitterMs;
  int? get _pingMs => _downPingMs;
  SpeedTestProgress? _speedTestProgress;
  SpeedTestResult? _lastSpeedTestResult;
  bool _isLoading = true;
  bool _isProfileRefreshing = false;
  String? _refreshingToken;
  String _routingMode = AppConstants.routeModeSmart;

  static const int _maxMiniLogs = 100;
  static const int _maxMiniAnimatedBatch = 16;
  static const int _maxMiniQueuedReveal = 80;
  static const int _keepMiniQueuedOnOverflow = 24;

  StreamSubscription<VpnStatus>? _statusSub;
  StreamSubscription<TrafficStats>? _trafficSub;
  StreamSubscription<LogEntry>? _logsSub;
  StreamSubscription<UpdateState>? _updateSub;
  StreamSubscription<UserProfile>? _profileSub;
  StreamSubscription<String>? _activeTokenSub;
  UpdateState _updateState = UpdateService.state;
  Timer? _miniRevealTimer;
  final List<LogEntry> _miniRevealQueue = [];
  List<LogEntry> _recentLogs = [];
  List<LogEntry> _miniLogs = [];
  List<LogGroup>? _cachedMiniGroups;
  final Map<int, LogGroup> _singleMiniGroupCache = {};
  final Set<int> _newMiniLogIds = {};
  final ValueNotifier<int> _miniLogsVersionNotifier = ValueNotifier<int>(0);
  late final LogAutoScrollController _miniLogsAutoScroll;
  bool _miniGroupSimilar = StorageService.getLogsGroupSimilar();
  bool _miniGroupTimeline = StorageService.getLogsGroupTimeline();
  bool _miniCompactMode = StorageService.getLogsCompactMode();
  bool _miniFoldContext = StorageService.getLogsFoldContext();
  Timer? _pingTimer;
  bool _isPingRunning = false;
  bool _isSpeedTestRunning = false;
  int _consecutivePingFailures = 0;

  // Measurement condition triggers:
  // 1. Window is active (foreground, focused, not hidden or minimized)
  bool _isWindowActive = true;
  // 2. Route is active (HomeScreen is top-most route, not covered by other screens/dialogs)
  bool _isRouteActive = true;
  // 3. TrafficCard is currently visible in viewport (not scrolled out of view)
  bool _isCardVisible = true;

  final GlobalKey _trafficCardKey = GlobalKey();
  final ScrollController _scrollController = ScrollController();

  /// Замер разрешен исключительно когда туннель подключен, окно активно,
  /// экран открыт и сам виджет с замером находится в видимой области экрана.
  bool get _shouldMeasure =>
      _status.isConnected && _isWindowActive && _isRouteActive && _isCardVisible;

  @override
  void initState() {
    super.initState();
    _miniLogsAutoScroll = LogAutoScrollController(
      topThreshold: 8.0,
      onResumedAtTop: _syncMiniLogsOnResume,
    );
    WidgetsBinding.instance.addObserver(this);
    _isWindowActive = (WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed) == AppLifecycleState.resumed;
    _initApp();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _checkCardVisibility();
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final modalRoute = ModalRoute.of(context);
    if (modalRoute != null) {
      LinkpcApp.routeObserver.subscribe(this, modalRoute);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final isActive = state == AppLifecycleState.resumed;
    if (_isWindowActive != isActive) {
      setState(() {
        _isWindowActive = isActive;
      });
      _onMeasurementConditionsChanged();
      if (isActive) {
        _loadNativeMiniLogs();
        UpdateService.onAppResumed();
        unawaited(VpnService.verifyActiveSubscription());
      }
    }
  }

  @override
  void didChangeMetrics() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _checkCardVisibility();
      }
    });
  }

  @override
  void didPushNext() {
    // Пользователь перешел на другой экран (Настройки, Логи, Импорт)
    _miniRevealTimer?.cancel();
    _miniRevealTimer = null;
    _miniRevealQueue.clear();
    setState(() {
      _isRouteActive = false;
    });
    _onMeasurementConditionsChanged();
  }

  @override
  void didPopNext() {
    // Пользователь вернулся на главный экран
    setState(() {
      _isRouteActive = true;
      _traffic = VpnService.traffic;
    });
    _refreshMiniLogsOnReturn();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _checkCardVisibility();
        _onMeasurementConditionsChanged();
      }
    });
  }

  void _checkCardVisibility() {
    if (!mounted) return;

    final modalRoute = ModalRoute.of(context);
    if (modalRoute != null && !modalRoute.isCurrent) {
      _updateCardVisibility(false);
      return;
    }

    final cardCtx = _trafficCardKey.currentContext;
    if (cardCtx == null) return;

    final renderBox = cardCtx.findRenderObject();
    if (renderBox is! RenderBox || !renderBox.hasSize || !renderBox.attached) {
      return;
    }

    final cardSize = renderBox.size;
    if (cardSize.width <= 0 || cardSize.height <= 0) {
      _updateCardVisibility(false);
      return;
    }

    final cardGlobalOffset = renderBox.localToGlobal(Offset.zero);
    final cardRect = cardGlobalOffset & cardSize;

    final mediaQuery = MediaQuery.maybeOf(context);
    final screenSize = mediaQuery?.size;
    if (screenSize == null) return;

    final screenRect = Offset.zero & screenSize;
    final intersection = cardRect.intersect(screenRect);

    final isVisible = !intersection.isEmpty && intersection.height > 10 && intersection.width > 10;
    _updateCardVisibility(isVisible);
  }

  void _updateCardVisibility(bool visible) {
    if (_isCardVisible != visible) {
      setState(() {
        _isCardVisible = visible;
      });
      _onMeasurementConditionsChanged();
    }
  }

  void _onMeasurementConditionsChanged() {
    if (!mounted) return;

    if (_shouldMeasure) {
      if (!_isSpeedTestRunning) {
        if (_pingTimer == null || !_pingTimer!.isActive) {
          _startPingTimer();
        }
        _refreshPing();
      }
    } else {
      _stopPingTimer();
      _cancelAndCloseConnections();
    }
  }

  void _stopPingTimer() {
    _pingTimer?.cancel();
    _pingTimer = null;
  }

  void _cancelAndCloseConnections() {
    _isPingRunning = false;
    _isSpeedTestRunning = false;
    PingService.stopAndClose();
    SpeedTestService.cancelTest();
  }

  Future<void> _initApp() async {
    _routingMode = StorageService.getRoutingMode();
    _status = VpnService.status;
    _traffic = VpnService.traffic;
    _updateState = UpdateService.state;

    _updateSub = UpdateService.stateStream.listen((state) {
      if (mounted) {
        setState(() => _updateState = state);
      }
    });

    _activeTokenSub = ApiService.activeTokenStream.listen((newToken) {
      if (!mounted) return;
      if (_profile.token != newToken) {
        setState(() {
          _isLoading = true;
          _isProfileRefreshing = true;
          _refreshingToken = newToken;
        });
      }
    });

    _profileSub = ApiService.profileStream.listen((prof) {
      if (!mounted) return;
      final activeToken = StorageService.getToken();
      if (activeToken != null &&
          activeToken.isNotEmpty &&
          prof.token != activeToken) {
        return;
      }
      setState(() {
        _profile = prof;
        _isLoading = false;
        _isProfileRefreshing = false;
        _refreshingToken = null;
      });
    });

    _statusSub = VpnService.statusStream.listen((status) {
      if (mounted) {
        setState(() => _status = status);
        PingService.resetClient();
        if (status.isConnected) {
          _consecutivePingFailures = 0;
          _onMeasurementConditionsChanged();
        } else {
          _consecutivePingFailures = 0;
          _stopPingTimer();
          _cancelAndCloseConnections();
          setState(() {
            _downPingMs = null;
            _downJitterMs = null;
            _upPingMs = null;
            _upJitterMs = null;
            _speedTestProgress = null;
            _lastSpeedTestResult = null;
          });
        }
      }
    });

    _trafficSub = VpnService.trafficStream.listen((traffic) {
      if (mounted && _isRouteActive) setState(() => _traffic = traffic);
    });

    _recentLogs = List.of(VpnService.recentLogs);
    _miniLogs = _takeLatestReversed(VpnService.logHistory);
    _logsSub = VpnService.logsStream.listen((entry) {
      if (!mounted || !_isRouteActive || !_miniLogsAutoScroll.autoScroll) return;
      _miniRevealQueue.add(entry);
      if (_miniRevealTimer == null || !_miniRevealTimer!.isActive) {
        _revealNextMiniLog();
      }
    });
    _loadNativeMiniLogs();

    final token = StorageService.getToken();
    if (token == null || token.isEmpty) {
      setState(() => _isLoading = false);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _openImportModal();
      });
      return;
    }

    final pendingTunConnect = VpnService.consumePendingAutoConnect();
    if (pendingTunConnect && _status == VpnStatus.disconnected) {
      final cached = StorageService.getCachedConfig();
      if (cached != null && VpnService.hasUsableProxyOutbound(cached)) {
        unawaited(VpnService.startTunnel(cached, routingMode: _routingMode));
      }
    }

    final showInitialImportNotice =
        ApiService.consumePendingInitialImportNotice();
    await _loadProfile(token);

    if (showInitialImportNotice && mounted) {
      if (_profile.isBlocked) {
        _showBlockedSubscriptionSnackBar(_profile);
      } else if (_profile.token == ApiService.normalizeToken(token)) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Профиль «${_profile.clientName}» успешно импортирован',
            ),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }

    if (_shouldMeasure) {
      _refreshPing();
      _startPingTimer();
    }

    // Auto-connect if enabled and subscription is active
    if (!_profile.isBlocked &&
        (StorageService.getAutoConnect() || pendingTunConnect) &&
        _status == VpnStatus.disconnected) {
      _toggleVpn();
    }
  }

  void _startPingTimer() {
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (mounted && _shouldMeasure) {
        _refreshPing();
      } else {
        _stopPingTimer();
        _cancelAndCloseConnections();
      }
    });
  }

  Future<void> _openCabinet() async {
    final uri = Uri.parse(AppConstants.webCabinetUrl);
    try {
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
    } catch (_) {}
  }

  void _showBlockedSubscriptionSnackBar(UserProfile prof) {
    if (!mounted || !prof.isBlocked) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        backgroundColor: AppColors.error,
        duration: const Duration(seconds: 5),
        content: Text(
          '${prof.blockTitle}: ${prof.blockMessage}',
          style: const TextStyle(color: Colors.white, fontSize: 12),
        ),
        action: SnackBarAction(
          label: prof.issue == SubscriptionIssue.notFound ? 'ИМПОРТ' : 'КАБИНЕТ',
          textColor: Colors.white,
          onPressed: prof.issue == SubscriptionIssue.notFound
              ? _openImportModal
              : _openCabinet,
        ),
      ),
    );
  }

  Future<void> _refreshPing() async {
    if (_isPingRunning || _isSpeedTestRunning || !_shouldMeasure) return;
    _isPingRunning = true;
    try {
      final res = await PingService.measureLatencyAndJitter(probeCount: 3);
      if (!mounted || !_shouldMeasure) return;
      if (res != null) {
        _consecutivePingFailures = 0;
        setState(() {
          _downPingMs = res.downLatencyMs;
          _downJitterMs = res.downJitterMs;
          _upPingMs = res.upLatencyMs;
          _upJitterMs = res.upJitterMs;
        });
      } else {
        _consecutivePingFailures++;
        if (_consecutivePingFailures >= 2) {
          if (_downPingMs != null || _upPingMs != null) {
            setState(() {
              _downPingMs = null;
              _downJitterMs = null;
              _upPingMs = null;
              _upJitterMs = null;
            });
          }
          unawaited(VpnService.verifyActiveSubscription());
        }
      }
    } finally {
      _isPingRunning = false;
    }
  }

  Future<void> _loadProfile(String token, {bool manual = false}) async {
    final cleanToken = ApiService.normalizeToken(token);
    if (cleanToken.isEmpty) return;
    if (_isProfileRefreshing && _refreshingToken == cleanToken) return;
    setState(() {
      _isLoading = true;
      _isProfileRefreshing = true;
      _refreshingToken = cleanToken;
    });
    try {
      final prof = await ApiService.fetchProfile(cleanToken);
      final currentActive = StorageService.getToken();
      if (currentActive != null &&
          currentActive.isNotEmpty &&
          currentActive != cleanToken) {
        return;
      }
      if (mounted) {
        setState(() {
          _profile = prof;
          _isLoading = false;
          _isProfileRefreshing = false;
          _refreshingToken = null;
        });
      }
      if (prof.isBlocked) {
        if (manual) {
          _showBlockedSubscriptionSnackBar(prof);
        }
        return;
      }
      if (manual) {
        VpnService.logStructured(
          'Конфигурация подписки обновлена вручную',
          tag: 'API',
          category: LogCategory.telemetry,
        );
        var restarted = false;
        if (_status.isConnected && prof.rawSingboxConfig.isNotEmpty) {
          await VpnService.stopTunnel();
          await Future.delayed(const Duration(milliseconds: 500));
          await VpnService.startTunnel(prof.rawSingboxConfig, routingMode: _routingMode);
          restarted = true;
        }
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                restarted
                    ? 'Конфигурация обновлена, туннель перезапущен'
                    : 'Конфигурация успешно обновлена',
              ),
              duration: const Duration(seconds: 2),
            ),
          );
        }
      }
    } on StaleProfileFetchException {
      return;
    } catch (e) {
      final currentActive = StorageService.getToken();
      if (currentActive != null &&
          currentActive.isNotEmpty &&
          currentActive != cleanToken) {
        return;
      }
      VpnService.logStructured(
        'Ошибка обновления профиля',
        level: LogLevel.error,
        tag: 'API',
        category: LogCategory.telemetry,
        fields: {'error': e.toString()},
      );
      final cached = StorageService.getCachedConfig();
      if (cached != null &&
          VpnService.hasUsableProxyOutbound(cached) &&
          _profile.rawSingboxConfig.isEmpty &&
          !_profile.isBlocked) {
        if (mounted) {
          setState(() {
            _profile = UserProfile(
              token: cleanToken,
              clientName: 'linkpc Gateway (Кэш)',
              planName: 'Активный профиль',
              rawSingboxConfig: cached,
            );
            _isLoading = false;
            _isProfileRefreshing = false;
            _refreshingToken = null;
          });
        }
      } else if (mounted) {
        setState(() {
          _isLoading = false;
          _isProfileRefreshing = false;
          _refreshingToken = null;
        });
      }
      if (mounted && (manual || cached == null)) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка обновления профиля: $e'),
            backgroundColor: AppColors.error,
          ),
        );
      }
    }
  }

  Future<void> _runSpeedTest() async {
    if (!_shouldMeasure || _isSpeedTestRunning) return;
    _isSpeedTestRunning = true;
    _stopPingTimer();
    _isPingRunning = false;
    bool testFailed = false;
    try {
      await SpeedTestService.runTest(
        onProgress: (progress) {
          if (!progress.isRunning && progress.phase == SpeedTestPhase.failed) {
            testFailed = true;
          }
          if (mounted) {
            setState(() {
              _speedTestProgress = progress;
              if (!progress.isRunning && SpeedTestService.lastResult != null) {
                final res = SpeedTestService.lastResult!;
                _lastSpeedTestResult = res;
                if (res.downLatencyMs > 0) {
                  _downPingMs = res.downLatencyMs;
                  _downJitterMs = res.downJitterMs;
                }
                if (res.upLatencyMs > 0) {
                  _upPingMs = res.upLatencyMs;
                  _upJitterMs = res.upJitterMs;
                }
              }
            });
          }
        },
      );
    } finally {
      _isSpeedTestRunning = false;
      if (testFailed && _status.isConnected) {
        unawaited(VpnService.verifyActiveSubscription());
      }
      if (mounted && _shouldMeasure) {
        _startPingTimer();
      }
    }
  }

  Future<void> _toggleVpn() async {
    if (_status.isConnected) {
      await VpnService.stopTunnel();
      return;
    }
    if (_status.isBusy) return;

    final token = StorageService.getToken();
    final cached = StorageService.getCachedConfig();
    final hasToken = token != null && token.isNotEmpty;

    if (!hasToken &&
        !VpnService.hasUsableProxyOutbound(_profile.rawSingboxConfig) &&
        (cached == null || !VpnService.hasUsableProxyOutbound(cached))) {
      _openImportModal();
      return;
    }

    if (_profile.isBlocked ||
        (!VpnService.hasUsableProxyOutbound(_profile.rawSingboxConfig) &&
            (cached == null || !VpnService.hasUsableProxyOutbound(cached)))) {
      if (hasToken) {
        await _loadProfile(token);
      }
      if (_profile.isBlocked) {
        await VpnService.onSubscriptionBlocked(_profile);
        _showBlockedSubscriptionSnackBar(_profile);
        return;
      }
    }

    final config = VpnService.hasUsableProxyOutbound(_profile.rawSingboxConfig)
        ? _profile.rawSingboxConfig
        : StorageService.getCachedConfig();

    if (config == null || !VpnService.hasUsableProxyOutbound(config)) {
      if (!hasToken) {
        _openImportModal();
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Не удалось получить рабочую конфигурацию подписки. Проверьте соединение и обновите профиль.',
            ),
            backgroundColor: AppColors.error,
          ),
        );
      }
      return;
    }

    await VpnService.startTunnel(config, routingMode: _routingMode);
  }

  void _openImportModal() async {
    final res = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (context) => const ImportScreen()),
    );
    if (res == true && mounted) {
      final token = StorageService.getToken();
      if (token != null && token.isNotEmpty && _profile.token != token) {
        await _loadProfile(token);
      }
    }
  }

  void _openSettings() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (context) => const SettingsScreen()),
    );
    setState(() {
      _routingMode = StorageService.getRoutingMode();
    });
  }

  void _openLogs() {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (context) => const LogsScreen()),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    LinkpcApp.routeObserver.unsubscribe(this);
    _scrollController.dispose();
    _miniLogsAutoScroll.dispose();
    _miniLogsVersionNotifier.dispose();
    _statusSub?.cancel();
    _trafficSub?.cancel();
    _logsSub?.cancel();
    _updateSub?.cancel();
    _profileSub?.cancel();
    _activeTokenSub?.cancel();
    _miniRevealTimer?.cancel();
    _stopPingTimer();
    _cancelAndCloseConnections();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isConnected = _status.isConnected;
    final isBlocked = !isConnected && _profile.isBlocked;
    final isHomeActive = _isWindowActive && _isRouteActive;
    final statusColor = isConnected
        ? AppColors.neonEmerald
        : (_status.isBusy
            ? AppColors.cyberCyan
            : ((_status.isError || isBlocked)
                ? AppColors.error
                : AppColors.textMuted));
    final statusLabel = isBlocked ? _profile.blockTitle : _status.label;

    return Scaffold(
      backgroundColor: AppColors.background,
      body: TickerMode(
        enabled: isHomeActive,
        child: MultidimensionalSpace(
          status: isBlocked ? VpnStatus.error : _status,
          trafficBytesPerSec: isConnected ? (_traffic.downloadSpeedBytesPerSec + _traffic.uploadSpeedBytesPerSec) : 0,
          pingMs: _pingMs,
          child: SafeArea(
            child: Column(
              children: [
                // Header Bar
                _buildHeader(context),

                // Real-time Telemetry Bar
                TelemetryBar(
                  statusText: isConnected
                      ? (_routingMode == AppConstants.routeModeSmart
                          ? 'Умный маршрут • РФ напрямую'
                          : 'Полный туннель • Весь трафик')
                      : (isBlocked
                          ? '${_profile.blockTitle} • Туннель остановлен'
                          : 'Шлюз готов к подключению'),
                ),

                if (_profile.isBlocked) _buildSubscriptionBlockedBanner(),
                if (_shouldShowUpdateBanner()) _buildUpdateBanner(),

                // Scrollable Main Content
                Expanded(
                  child: NotificationListener<ScrollNotification>(
                    onNotification: (notification) {
                      _checkCardVisibility();
                      return false;
                    },
                    child: SingleChildScrollView(
                      controller: _scrollController,
                      physics: const BouncingScrollPhysics(),
                      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 16.0),
                    child: Column(
                      children: [
                        const SizedBox(height: 8),

                        // Central Glowing Power Button
                        Center(
                          child: ConnectPowerButton(
                            status: isBlocked ? VpnStatus.error : _status,
                            trafficBytesPerSec: isConnected
                                ? (_traffic.downloadSpeedBytesPerSec + _traffic.uploadSpeedBytesPerSec)
                                : 0,
                            pingMs: _pingMs,
                            onTap: _toggleVpn,
                          ),
                        ),

                        const SizedBox(height: 10),

                        // Status Label & Routing Mode Badge
                        Text(
                          statusLabel,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: statusColor,
                            fontSize: 14.5,
                            fontWeight: FontWeight.w900,
                            fontFamily: 'monospace',
                            letterSpacing: 1.2,
                            shadows: [
                              if (isConnected || _status.isBusy || _status.isError || isBlocked)
                                Shadow(
                                  color: statusColor.withOpacity(0.55),
                                  blurRadius: 10,
                                ),
                            ],
                          ),
                        ),

                        const SizedBox(height: 8),

                        StatusBadge(
                          label: _routingMode == AppConstants.routeModeSmart
                              ? 'Умная маршрутизация'
                              : 'Полный туннель',
                          color: isConnected ? AppColors.neonEmerald : AppColors.cyberCyan,
                        ),

                        const SizedBox(height: 22),

                        // Live Traffic Card
                        TickerMode(
                          enabled: isHomeActive && _isCardVisible,
                          child: TrafficCard(
                            key: _trafficCardKey,
                            stats: _traffic,
                            isConnected: isConnected,
                            downPingMs: _downPingMs,
                            downJitterMs: _downJitterMs,
                            upPingMs: _upPingMs,
                            upJitterMs: _upJitterMs,
                            speedTestProgress: _speedTestProgress,
                            lastSpeedTestResult: _lastSpeedTestResult,
                            onRunSpeedTest: _runSpeedTest,
                          ),
                        ),

                        const SizedBox(height: 14),

                        // Real-time Diagnostics & Console Preview Card
                        ValueListenableBuilder<int>(
                          valueListenable: _miniLogsVersionNotifier,
                          builder: (context, _, __) => _buildDiagnosticsCard(),
                        ),

                        const SizedBox(height: 14),

                        // Subscription / Gateway Profile Card
                        _buildSubscriptionCard(),

                        const SizedBox(height: 24),
                      ],
                    ),
                  ),
                ),
              ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.voidDark.withOpacity(0.88),
        border: const Border(bottom: BorderSide(color: AppColors.border, width: 1)),
        boxShadow: [
          BoxShadow(
            color: AppColors.voidBlack.withOpacity(0.6),
            offset: const Offset(0, 4),
            blurRadius: 12,
          ),
        ],
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // Logo & Name
          Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: AppColors.voidBlack,
                  border: Border.all(color: AppColors.cyberCyan.withOpacity(0.6), width: 1.2),
                  boxShadow: [
                    BoxShadow(
                      color: AppColors.cyberCyan.withOpacity(0.25),
                      blurRadius: 8,
                    ),
                  ],
                ),
                child: const Center(
                  child: Text(
                    '>_',
                    style: TextStyle(
                      color: AppColors.cyberCyan,
                      fontSize: 14,
                      fontWeight: FontWeight.bold,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      RichText(
                        text: const TextSpan(
                          children: [
                            TextSpan(
                              text: 'link',
                              style: TextStyle(
                                color: AppColors.textPrimary,
                                fontSize: 18,
                                fontWeight: FontWeight.w900,
                                fontFamily: 'monospace',
                              ),
                            ),
                            TextSpan(
                              text: 'pc',
                              style: TextStyle(
                                color: AppColors.cyberCyan,
                                fontSize: 18,
                                fontWeight: FontWeight.w900,
                                fontFamily: 'monospace',
                                shadows: [
                                  Shadow(
                                    color: AppColors.cyberCyan,
                                    blurRadius: 10,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                        decoration: BoxDecoration(
                          color: AppColors.cyberCyan.withOpacity(0.12),
                          border: Border.all(color: AppColors.cyberCyan.withOpacity(0.45), width: 0.8),
                        ),
                        child: Text(
                          AppConstants.displayVersion,
                          style: const TextStyle(
                            color: AppColors.cyberCyan,
                            fontSize: 9.5,
                            fontWeight: FontWeight.bold,
                            fontFamily: 'monospace',
                            letterSpacing: 0.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const Text(
                    AppConstants.appTagline,
                    style: TextStyle(
                      color: AppColors.skyBlue,
                      fontSize: 8.5,
                      fontWeight: FontWeight.w600,
                      fontFamily: 'monospace',
                      letterSpacing: 1.0,
                    ),
                  ),
                ],
              ),
            ],
          ),

          // Actions: Prominent Terminal Logs Button & Settings
          Row(
            children: [
              InkWell(
                onTap: _openLogs,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5.5),
                  decoration: BoxDecoration(
                    color: AppColors.cyberCyan.withOpacity(0.12),
                    border: Border.all(color: AppColors.cyberCyan.withOpacity(0.65), width: 1),
                    boxShadow: [
                      BoxShadow(
                        color: AppColors.cyberCyan.withOpacity(0.15),
                        blurRadius: 8,
                      ),
                    ],
                  ),
                  child: const Row(
                    children: [
                      Icon(Icons.terminal_rounded, color: AppColors.cyberCyan, size: 15),
                      SizedBox(width: 5),
                      Text(
                        'ЛОГИ',
                        style: TextStyle(
                          color: AppColors.cyberCyan,
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          fontFamily: 'monospace',
                          letterSpacing: 0.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton(
                onPressed: _openSettings,
                tooltip: 'Настройки',
                icon: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    const Icon(Icons.tune_rounded, color: AppColors.textSecondary, size: 22),
                    if (_updateState.status == UpdateStatus.available ||
                        _updateState.status == UpdateStatus.readyToInstall ||
                        _updateState.status == UpdateStatus.permissionRequired)
                      Positioned(
                        right: -2,
                        top: -2,
                        child: Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: _updateState.status == UpdateStatus.permissionRequired
                                ? AppColors.warning
                                : AppColors.neonEmerald,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSubscriptionBlockedBanner() {
    final token = StorageService.getToken();
    final hasToken = token != null && token.isNotEmpty;
    IconData icon;
    switch (_profile.issue) {
      case SubscriptionIssue.trafficExhausted:
        icon = Icons.data_usage_rounded;
        break;
      case SubscriptionIssue.expired:
        icon = Icons.event_busy_rounded;
        break;
      case SubscriptionIssue.disabled:
        icon = Icons.block_rounded;
        break;
      case SubscriptionIssue.notFound:
        icon = Icons.key_off_rounded;
        break;
      case SubscriptionIssue.none:
        icon = Icons.warning_amber_rounded;
        break;
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.error.withOpacity(0.11),
        border: Border(
          bottom: BorderSide(color: AppColors.error.withOpacity(0.6), width: 1.2),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: AppColors.error, size: 17),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _profile.blockTitle,
                  style: const TextStyle(
                    color: AppColors.error,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w900,
                    fontFamily: 'monospace',
                    letterSpacing: 0.6,
                  ),
                ),
              ),
              InkWell(
                onTap: _profile.issue == SubscriptionIssue.notFound
                    ? _openImportModal
                    : _openCabinet,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: AppColors.error.withOpacity(0.2),
                    border: Border.all(color: AppColors.error),
                  ),
                  child: Text(
                    _profile.issue == SubscriptionIssue.notFound
                        ? 'СМЕНИТЬ КЛЮЧ'
                        : 'КАБИНЕТ',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
              ),
              if (hasToken) ...[
                const SizedBox(width: 6),
                InkWell(
                  onTap: _isProfileRefreshing
                      ? null
                      : () => _loadProfile(token, manual: true),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: AppColors.cyberCyan.withOpacity(0.12),
                      border: Border.all(color: AppColors.cyberCyan.withOpacity(0.7)),
                    ),
                    child: Text(
                      _isProfileRefreshing ? '...' : 'ПРОВЕРИТЬ',
                      style: const TextStyle(
                        color: AppColors.cyberCyan,
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 5),
          Text(
            _profile.blockMessage,
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 10.5,
              height: 1.35,
              fontFamily: 'monospace',
            ),
          ),
        ],
      ),
    );
  }

  bool _shouldShowUpdateBanner() {
    switch (_updateState.status) {
      case UpdateStatus.available:
      case UpdateStatus.downloading:
      case UpdateStatus.readyToInstall:
      case UpdateStatus.installing:
      case UpdateStatus.permissionRequired:
        return true;
      case UpdateStatus.error:
        return _updateState.availableRelease != null;
      case UpdateStatus.idle:
      case UpdateStatus.checking:
      case UpdateStatus.upToDate:
        return false;
    }
  }

  Widget _buildUpdateBanner() {
    final status = _updateState.status;
    final release = _updateState.availableRelease;
    final isPermission = status == UpdateStatus.permissionRequired;
    final isError = status == UpdateStatus.error;
    final accent = isError
        ? AppColors.error
        : (isPermission
            ? AppColors.warning
            : (status == UpdateStatus.readyToInstall || status == UpdateStatus.available
                ? AppColors.neonEmerald
                : AppColors.cyberCyan));

    String title = isError
        ? (_updateState.errorMessage ?? _updateState.message ?? 'Ошибка установки обновления')
        : (_updateState.message ?? 'Доступно обновление');
    String? actionLabel;
    VoidCallback? onAction;

    if (status == UpdateStatus.available && release != null) {
      actionLabel = Platform.isIOS ? 'ОТКРЫТЬ' : 'ОБНОВИТЬ';
      onAction = () => UpdateService.downloadAndInstall(autoInstall: true);
    } else if (status == UpdateStatus.readyToInstall) {
      actionLabel = 'УСТАНОВИТЬ';
      onAction = () => UpdateService.installDownloadedUpdate();
    } else if (status == UpdateStatus.permissionRequired) {
      actionLabel = 'РАЗРЕШИТЬ';
      onAction = () => UpdateService.openInstallPermissionSettings();
    } else if (isError && release != null) {
      actionLabel = 'ПОВТОРИТЬ';
      onAction = () => _updateState.downloadedFilePath != null
          ? UpdateService.installDownloadedUpdate()
          : UpdateService.downloadAndInstall(autoInstall: true);
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: accent.withOpacity(0.08),
        border: Border(
          bottom: BorderSide(color: accent.withOpacity(0.45), width: 1),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                isError
                    ? Icons.error_outline_rounded
                    : (isPermission
                        ? Icons.security_update_warning_rounded
                        : (status == UpdateStatus.downloading || status == UpdateStatus.installing
                            ? Icons.downloading_rounded
                            : Icons.system_update_rounded)),
                color: accent,
                size: 16,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: accent,
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    fontFamily: 'monospace',
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (actionLabel != null && onAction != null) ...[
                const SizedBox(width: 8),
                InkWell(
                  onTap: onAction,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: accent.withOpacity(0.16),
                      border: Border.all(color: accent),
                    ),
                    child: Text(
                      actionLabel,
                      style: TextStyle(
                        color: accent,
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
          if (status == UpdateStatus.downloading) ...[
            const SizedBox(height: 6),
            LinearProgressIndicator(
              value: _updateState.totalBytes > 0 ? _updateState.progress : null,
              backgroundColor: AppColors.voidBlack,
              valueColor: AlwaysStoppedAnimation<Color>(accent),
              minHeight: 3,
            ),
          ],
        ],
      ),
    );
  }

  List<LogEntry> _takeLatestReversed(List<LogEntry> history) {
    if (history.isEmpty) return const [];
    final start = history.length > _maxMiniLogs ? history.length - _maxMiniLogs : 0;
    final result = <LogEntry>[];
    for (int i = history.length - 1; i >= start; i--) {
      result.add(history[i]);
    }
    return result;
  }

  List<LogGroup> _groupedMiniLogs() {
    if (!_miniGroupSimilar) return const <LogGroup>[];
    return _cachedMiniGroups ??= LogCompactor.groupEntries(
      _miniLogs,
      maxBurstGap: const Duration(seconds: 4),
      maxInterveningBuckets: 0,
      byTimeline: _miniGroupTimeline,
    );
  }

  void _applyLatestMiniLogs({required bool animateNew}) {
    final prevNewestId = _miniLogs.isNotEmpty ? _miniLogs.first.id : -1;
    final latest = _takeLatestReversed(VpnService.logHistory);
    _miniLogs = latest;
    _cachedMiniGroups = null;
    _singleMiniGroupCache.clear();

    if (!animateNew || latest.isEmpty) {
      _newMiniLogIds.clear();
      return;
    }

    if (_miniGroupSimilar) {
      final groups = _groupedMiniLogs();
      final newIds = <int>[];
      for (final g in groups) {
        if (g.newest.id <= prevNewestId) break;
        newIds.add(g.newest.id);
        if (newIds.length > _maxMiniAnimatedBatch) break;
      }
      if (newIds.length <= _maxMiniAnimatedBatch) {
        _newMiniLogIds.addAll(newIds);
      }
    } else {
      final newIds = <int>[];
      for (final entry in latest) {
        if (entry.id <= prevNewestId) break;
        newIds.add(entry.id);
        if (newIds.length > _maxMiniAnimatedBatch) break;
      }
      if (newIds.length <= _maxMiniAnimatedBatch) {
        _newMiniLogIds.addAll(newIds);
      }
    }
  }

  int _nextMiniRevealDelayMs(int remaining) {
    if (remaining > 20) return 30;
    if (remaining > 10) return 45;
    if (remaining > 4) return 65;
    return 85;
  }

  void _onMiniRevealTimerTick() {
    _miniRevealTimer = null;
    if (_miniRevealQueue.isNotEmpty) {
      _revealNextMiniLog();
    }
  }

  void _revealNextMiniLog() {
    if (!mounted || !_isRouteActive || !_miniLogsAutoScroll.autoScroll) {
      _miniRevealQueue.clear();
      return;
    }
    if (_miniRevealQueue.isEmpty) return;

    if (_miniRevealQueue.length > _maxMiniQueuedReveal) {
      final overflowCount = _miniRevealQueue.length - _keepMiniQueuedOnOverflow;
      final overflow = _miniRevealQueue.sublist(0, overflowCount);
      _miniRevealQueue.removeRange(0, overflowCount);
      for (final e in overflow) {
        if (_miniLogs.isEmpty || e.id > _miniLogs.first.id) {
          _miniLogs.insert(0, e);
        }
      }
      if (_miniLogs.length > _maxMiniLogs) {
        _miniLogs.removeRange(_maxMiniLogs, _miniLogs.length);
      }
      _cachedMiniGroups = null;
      _singleMiniGroupCache.clear();
      _miniLogsVersionNotifier.value++;
    }

    LogEntry? next;
    while (_miniRevealQueue.isNotEmpty) {
      final candidate = _miniRevealQueue.removeAt(0);
      if (_miniLogs.isEmpty || candidate.id > _miniLogs.first.id) {
        next = candidate;
        break;
      }
    }
    if (next == null) return;
    final entry = next;

    _recentLogs = List.of(VpnService.recentLogs);
    _miniLogs.insert(0, entry);
    if (_miniLogs.length > _maxMiniLogs) {
      _miniLogs.removeRange(_maxMiniLogs, _miniLogs.length);
    }
    _cachedMiniGroups = null;
    _singleMiniGroupCache.clear();

    if (_miniGroupSimilar) {
      final groups = _groupedMiniLogs();
      if (groups.isNotEmpty &&
          groups.first.count == 1 &&
          groups.first.newest.id == entry.id) {
        _newMiniLogIds.add(entry.id);
      }
    } else {
      _newMiniLogIds.add(entry.id);
    }
    _miniLogsVersionNotifier.value++;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _newMiniLogIds.clear();
      if (_miniLogsAutoScroll.autoScroll) {
        _miniLogsAutoScroll.scrollToTopSmoothly();
      }
    });

    _miniRevealTimer = Timer(
      Duration(milliseconds: _nextMiniRevealDelayMs(_miniRevealQueue.length)),
      _onMiniRevealTimerTick,
    );
  }

  void _syncMiniLogsOnResume() {
    if (!mounted) return;
    _miniRevealTimer?.cancel();
    _miniRevealTimer = null;
    _miniRevealQueue.clear();
    final sc = _miniLogsAutoScroll.scrollController;
    final atTop = sc.hasClients && sc.offset <= _miniLogsAutoScroll.topThreshold;
    setState(() {
      _recentLogs = List.of(VpnService.recentLogs);
      _applyLatestMiniLogs(animateNew: atTop);
    });
    if (_newMiniLogIds.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _newMiniLogIds.clear();
      });
    }
  }

  Future<void> _loadNativeMiniLogs() async {
    final prevCount = _miniLogs.length;
    final loaded = await VpnService.getNativeLogs();
    if (!mounted) return;
    if (loaded.isEmpty && prevCount == 0) return;

    _miniRevealTimer?.cancel();
    _miniRevealTimer = null;
    _miniRevealQueue.clear();

    setState(() {
      _recentLogs = List.of(VpnService.recentLogs);
      if (_miniLogsAutoScroll.autoScroll || _miniLogs.isEmpty) {
        _applyLatestMiniLogs(animateNew: false);
      }
    });
  }

  void _refreshMiniLogsOnReturn() {
    _miniRevealTimer?.cancel();
    _miniRevealTimer = null;
    _miniRevealQueue.clear();
    final history = VpnService.logHistory;
    if (history.length < _miniLogs.length) {
      _miniLogsAutoScroll.autoScroll = true;
    }
    setState(() {
      _miniGroupSimilar = StorageService.getLogsGroupSimilar();
      _miniGroupTimeline = StorageService.getLogsGroupTimeline();
      _miniCompactMode = StorageService.getLogsCompactMode();
      _miniFoldContext = StorageService.getLogsFoldContext();
      _recentLogs = List.of(VpnService.recentLogs);
      _cachedMiniGroups = null;
      if (_miniLogsAutoScroll.autoScroll) {
        _applyLatestMiniLogs(animateNew: false);
      }
    });
    if (_miniLogsAutoScroll.autoScroll) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _miniLogsAutoScroll.autoScroll) {
          _miniLogsAutoScroll.scrollToTopSmoothly();
        }
      });
    }
  }

  LogGroup _singleMiniGroup(LogEntry entry) => _singleMiniGroupCache.putIfAbsent(
        entry.id,
        () => LogCompactor.singleGroup(entry, groupKey: 'mini_single_${entry.id}'),
      );

  void _copyAllHistory(String mode) {
    final newestFirst = VpnService.logHistory.reversed.toList(growable: false);
    final String text;
    final String label;
    switch (mode) {
      case 'compact':
        text = LogCompactor.formatCompactExport(newestFirst);
        label = 'Компактно (${newestFirst.length} записей)';
        break;
      case 'jsonl':
        text = newestFirst.map((e) => e.toJsonLine()).join('\n');
        label = '${newestFirst.length} записей (JSONL)';
        break;
      default:
        text = LogCompactor.formatPlainExport(newestFirst);
        label = 'Plain (${newestFirst.length} записей)';
    }

    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Скопировано: $label'),
        backgroundColor: AppColors.cyberCyan,
      ),
    );
  }

  Widget _buildDiagnosticsCard() {
    final hasErrors = _recentLogs.any((entry) => entry.level == LogLevel.error);
    final miniGroups = _groupedMiniLogs();
    final miniItemCount = _miniGroupSimilar ? miniGroups.length : _miniLogs.length;

    return CyberCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: _status.isConnected
                          ? AppColors.neonEmerald
                          : (_status == VpnStatus.error || hasErrors ? AppColors.error : AppColors.cyberCyan),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    'ЖУРНАЛ СОБЫТИЙ',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 11.5,
                      fontWeight: FontWeight.bold,
                      fontFamily: 'monospace',
                    ),
                  ),
                ],
              ),
              Row(
                children: [
                  ValueListenableBuilder<bool>(
                    valueListenable: _miniLogsAutoScroll.autoScrollNotifier,
                    builder: (context, isAutoScroll, _) {
                      if (isAutoScroll) return const SizedBox.shrink();
                      return Row(
                        children: [
                          InkWell(
                            onTap: _miniLogsAutoScroll.resumeAndScrollToTop,
                            child: const Padding(
                              padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                              child: Text(
                                '↑ К НОВЫМ',
                                style: TextStyle(
                                  color: AppColors.skyBlue,
                                  fontSize: 10,
                                  fontWeight: FontWeight.bold,
                                  fontFamily: 'monospace',
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                        ],
                      );
                    },
                  ),
                  InkWell(
                    onTap: _openLogs,
                    child: const Text(
                      'ЖУРНАЛ →',
                      style: TextStyle(
                        color: AppColors.cyberCyan,
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                LogToggleSwitch(
                  icon: Icons.dynamic_feed_rounded,
                  tooltip: 'Группировка',
                  value: _miniGroupSimilar,
                  activeColor: AppColors.textPrimary,
                  activeBorderColor: AppColors.textSecondary,
                  compact: true,
                  onChanged: (val) {
                    setState(() {
                      _miniGroupSimilar = val;
                      _cachedMiniGroups = null;
                    });
                    StorageService.setLogsGroupSimilar(val);
                  },
                ),
                const SizedBox(width: 6),
                LogToggleSwitch(
                  icon: Icons.timeline_rounded,
                  tooltip: 'Таймлайн',
                  value: _miniGroupTimeline,
                  activeColor: AppColors.textPrimary,
                  activeBorderColor: AppColors.textSecondary,
                  compact: true,
                  enabled: _miniGroupSimilar,
                  onChanged: (val) {
                    setState(() {
                      _miniGroupTimeline = val;
                      _cachedMiniGroups = null;
                    });
                    StorageService.setLogsGroupTimeline(val);
                  },
                ),
                const SizedBox(width: 6),
                LogToggleSwitch(
                  icon: Icons.density_small_rounded,
                  tooltip: 'Компактный вид',
                  value: _miniCompactMode,
                  activeColor: AppColors.textPrimary,
                  activeBorderColor: AppColors.textSecondary,
                  compact: true,
                  onChanged: (val) {
                    setState(() => _miniCompactMode = val);
                    StorageService.setLogsCompactMode(val);
                  },
                ),
                const SizedBox(width: 6),
                LogToggleSwitch(
                  icon: Icons.compress_rounded,
                  tooltip: 'Сжатие повторов',
                  value: _miniFoldContext,
                  activeColor: AppColors.textPrimary,
                  activeBorderColor: AppColors.textSecondary,
                  compact: true,
                  onChanged: (val) {
                    setState(() => _miniFoldContext = val);
                    StorageService.setLogsFoldContext(val);
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            height: 132,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: AppColors.voidBlack,
              border: Border.all(color: AppColors.border),
            ),
            child: miniItemCount == 0
                ? const Align(
                    alignment: Alignment.topLeft,
                    child: Text(
                      'Ожидание сетевой активности шлюза (включите тумблер)...',
                      style: TextStyle(color: AppColors.textMuted, fontSize: 10, fontFamily: 'monospace'),
                    ),
                  )
                : Listener(
                    onPointerSignal: (event) {
                      if (event is PointerScrollEvent) {
                        _miniLogsAutoScroll.onUserPointerScroll(
                          deltaDy: event.scrollDelta.dy,
                        );
                      }
                    },
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (notification) {
                        if (notification is ScrollStartNotification &&
                            notification.dragDetails != null) {
                          _miniLogsAutoScroll.onUserDragStart();
                        } else if (notification is ScrollUpdateNotification &&
                            notification.dragDetails == null) {
                          _miniLogsAutoScroll.onUserDragEnd();
                        } else if (notification is ScrollEndNotification) {
                          _miniLogsAutoScroll.onUserDragEnd();
                        }
                        // Keep inner mini-log scroll independent from HomeScreen visibility tracking.
                        return true;
                      },
                      child: Scrollbar(
                        controller: _miniLogsAutoScroll.scrollController,
                        thickness: 2.5,
                        radius: const Radius.circular(2),
                        child: ListView.builder(
                          controller: _miniLogsAutoScroll.scrollController,
                          physics: const ClampingScrollPhysics(),
                          padding: EdgeInsets.zero,
                          itemCount: miniItemCount,
                          itemBuilder: (context, index) {
                            final group = _miniGroupSimilar
                                ? miniGroups[index]
                                : _singleMiniGroup(_miniLogs[index]);
                            final prevGroup = index > 0
                                ? (_miniGroupSimilar
                                    ? miniGroups[index - 1]
                                    : _singleMiniGroup(_miniLogs[index - 1]))
                                : null;
                            final key = _miniGroupSimilar
                                ? ValueKey('mini_group_${group.groupKey}')
                                : ValueKey('mini_log_${group.newest.id}');

                            return SmoothLogReveal(
                              key: key,
                              animate: _newMiniLogIds.contains(group.newest.id),
                              onRevealStarted: () => _newMiniLogIds.remove(group.newest.id),
                              child: _buildMiniLogRow(group, prevGroup),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                _miniGroupSimilar
                    ? 'Групп: $miniItemCount (всего: ${VpnService.logHistory.length})'
                    : 'Записей в буфере: ${VpnService.logHistory.length}',
                style: const TextStyle(color: AppColors.textMuted, fontSize: 9.5, fontFamily: 'monospace'),
              ),
              PopupMenuButton<String>(
                padding: EdgeInsets.zero,
                color: AppColors.surface,
                onSelected: _copyAllHistory,
                itemBuilder: (context) => const [
                  PopupMenuItem(
                    value: 'plain',
                    child: Text(
                      'Копировать Plain (полный)',
                      style: TextStyle(color: AppColors.textPrimary, fontSize: 11.5, fontFamily: 'monospace'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'compact',
                    child: Text(
                      'Копировать компактно',
                      style: TextStyle(color: AppColors.neonEmerald, fontSize: 11.5, fontFamily: 'monospace'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'jsonl',
                    child: Text(
                      'Копировать JSONL',
                      style: TextStyle(color: AppColors.cyberCyan, fontSize: 11.5, fontFamily: 'monospace'),
                    ),
                  ),
                ],
                child: const Row(
                  children: [
                    Icon(Icons.copy_rounded, color: AppColors.cyberCyan, size: 12),
                    SizedBox(width: 4),
                    Text(
                      'СКОПИРОВАТЬ ▾',
                      style: TextStyle(color: AppColors.cyberCyan, fontSize: 10, fontWeight: FontWeight.bold, fontFamily: 'monospace'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMiniLogRow(LogGroup group, LogGroup? prevGroup) {
    final entry = group.newest;
    final color = entry.level == LogLevel.error
        ? AppColors.error
        : (entry.level == LogLevel.warn
            ? AppColors.warning
            : (entry.category == LogCategory.network
                ? AppColors.neonEmerald
                : AppColors.textSecondary));

    final sameContextAsPrev = _miniFoldContext &&
        prevGroup != null &&
        prevGroup.level == group.level &&
        LogCompactor.contextSignature(prevGroup.newest) ==
            LogCompactor.contextSignature(entry);
    final sameMinuteAsPrev = _miniFoldContext &&
        prevGroup != null &&
        group.count == 1 &&
        prevGroup.count == 1 &&
        prevGroup.newest.shortTime.substring(0, 5) == entry.shortTime.substring(0, 5);

    final timeStr = sameMinuteAsPrev
        ? '··:${entry.shortTime.substring(6)}'
        : entry.shortTime;

    final prefixTag = sameContextAsPrev
        ? '↳'
        : (_miniCompactMode
            ? (group.component ?? entry.tag)
            : entry.tag);

    final topBucket = group.valueBuckets.isNotEmpty ? group.valueBuckets.first : null;
    final topSummary = topBucket != null
        ? '${LogCompactor.shortenDisplayValue(topBucket.value)}'
            '${topBucket.count > 1 ? ' ×${topBucket.count}' : ''}'
            '${group.valueBuckets.length > 1 ? ' (+${group.valueBuckets.length - 1})' : ''}'
        : null;

    final msgText = sameContextAsPrev
        ? '↳ ${group.displayMessage}'
        : '[$prefixTag] ${group.displayMessage}';
    final elapsedText = group.elapsedStats?.rangeLabel;

    return Padding(
      padding: EdgeInsets.symmetric(vertical: _miniCompactMode ? 1.5 : 2.5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            timeStr,
            style: const TextStyle(
              fontFamily: 'monospace',
              fontSize: 9.5,
              color: AppColors.textMuted,
            ),
          ),
          const SizedBox(width: 4),
          Text(
            '[${entry.level.shortLabel}]',
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 9.5,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
          if (group.count > 1) ...[
            const SizedBox(width: 4),
            Text(
              '×${group.count}',
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 9.5,
                fontWeight: FontWeight.bold,
                color: AppColors.neonEmerald,
              ),
            ),
          ],
          const SizedBox(width: 4),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _miniCompactMode && topSummary != null
                      ? '$msgText · $topSummary'
                      : msgText,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 9.5,
                    color: color,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                if (_miniGroupSimilar && !_miniCompactMode)
                  AnimatedSize(
                    duration: const Duration(milliseconds: 240),
                    curve: Curves.easeInOutSine,
                    alignment: Alignment.topLeft,
                    child: topSummary != null
                        ? Text(
                            '  ↳ $topSummary',
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 8.5,
                              color: AppColors.cyberCyan,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          )
                        : const SizedBox(width: double.infinity, height: 0),
                  )
                else if (!_miniCompactMode && topSummary != null)
                  Text(
                    '  ↳ $topSummary',
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 8.5,
                      color: AppColors.cyberCyan,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
              ],
            ),
          ),
          if (elapsedText != null) ...[
            const SizedBox(width: 6),
            Text(
              elapsedText,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 8.5,
                color: AppColors.textMuted,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSubscriptionCard() {
    final token = StorageService.getToken();
    final hasToken = token != null && token.isNotEmpty;
    final isBlocked = _profile.isBlocked;
    final badgeColor = isBlocked
        ? AppColors.error
        : (hasToken ? AppColors.neonEmerald : AppColors.textMuted);

    return CyberCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Row(
                  children: [
                    Icon(
                      isBlocked ? Icons.gpp_bad_outlined : Icons.shield_outlined,
                      color: isBlocked ? AppColors.error : AppColors.cyberCyan,
                      size: 16,
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        _profile.clientName.toUpperCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: AppColors.textPrimary,
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                      decoration: BoxDecoration(
                        color: badgeColor.withOpacity(0.14),
                        border: Border.all(color: badgeColor.withOpacity(0.65), width: 0.8),
                      ),
                      child: Text(
                        _profile.statusBadgeText,
                        style: TextStyle(
                          color: badgeColor,
                          fontSize: 9,
                          fontWeight: FontWeight.bold,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              InkWell(
                onTap: _isProfileRefreshing
                    ? null
                    : (hasToken
                        ? () {
                            final latest = StorageService.getToken();
                            if (latest != null && latest.isNotEmpty) {
                              _loadProfile(latest, manual: true);
                            } else {
                              _openImportModal();
                            }
                          }
                        : _openImportModal),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  child: _isProfileRefreshing
                      ? const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(
                              width: 11,
                              height: 11,
                              child: CircularProgressIndicator(
                                strokeWidth: 1.8,
                                color: AppColors.cyberCyan,
                              ),
                            ),
                            SizedBox(width: 6),
                            Text(
                              'ОБНОВЛЕНИЕ...',
                              style: TextStyle(
                                color: AppColors.cyberCyan,
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                                fontFamily: 'monospace',
                              ),
                            ),
                          ],
                        )
                      : Text(
                          hasToken ? 'ОБНОВИТЬ' : 'ДОБАВИТЬ',
                          style: const TextStyle(
                            color: AppColors.cyberCyan,
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            fontFamily: 'monospace',
                          ),
                        ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'ТАРИФ: ${_profile.planName}',
                style: TextStyle(
                  color: isBlocked ? AppColors.error : AppColors.textSecondary,
                  fontSize: 11,
                  fontFamily: 'monospace',
                ),
              ),
              Text(
                'ДО: ${Formatters.formatDate(_profile.expiresAt)}',
                style: TextStyle(
                  color: _profile.isExpired ? AppColors.error : AppColors.textMuted,
                  fontSize: 11,
                  fontWeight: _profile.isExpired ? FontWeight.bold : FontWeight.normal,
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          // Multidimensional Traffic Progress Bar
          Container(
            height: 6,
            width: double.infinity,
            decoration: BoxDecoration(
              color: AppColors.voidBlack,
              border: Border.all(
                color: _profile.isTrafficExhausted
                    ? AppColors.error.withOpacity(0.7)
                    : AppColors.border,
              ),
            ),
            child: FractionallySizedBox(
              alignment: Alignment.centerLeft,
              widthFactor: _profile.hasTrafficLimit
                  ? _profile.usagePercent.clamp(0.0, 1.0)
                  : (hasToken ? 1.0 : 0.0),
              child: Container(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: _profile.isTrafficExhausted
                        ? const [AppColors.error, AppColors.error]
                        : [
                            _profile.usagePercent > 0.85 ? AppColors.warning : AppColors.deepCyan,
                            _profile.usagePercent > 0.85 ? AppColors.error : AppColors.cyberCyan,
                          ],
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: (_profile.isTrafficExhausted
                              ? AppColors.error
                              : (_profile.usagePercent > 0.85
                                  ? AppColors.warning
                                  : AppColors.cyberCyan))
                          .withOpacity(0.6),
                      blurRadius: 6,
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                _profile.hasTrafficLimit
                    ? (_profile.isTrafficExhausted
                        ? 'ИЗРАСХОДОВАНО: ${_profile.trafficUsedGb.toStringAsFixed(1)} GB (0 GB ОСТАТОК)'
                        : 'ОСТАТОК: ${_profile.remainingGb.toStringAsFixed(1)} GB')
                    : 'ИЗРАСХОДОВАНО: ${_profile.trafficUsedGb.toStringAsFixed(1)} GB',
                style: TextStyle(
                  color: _profile.isTrafficExhausted
                      ? AppColors.error
                      : AppColors.textPrimary,
                  fontSize: 10.5,
                  fontWeight: FontWeight.bold,
                  fontFamily: 'monospace',
                ),
              ),
              Text(
                _profile.hasTrafficLimit
                    ? 'ЛИМИТ: ${_profile.trafficTotalGb.toStringAsFixed(0)} GB'
                    : 'ЛИМИТ: БЕЗЛИМИТ',
                style: const TextStyle(
                  color: AppColors.textMuted,
                  fontSize: 10.5,
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
