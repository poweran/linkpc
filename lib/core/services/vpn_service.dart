import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import '../constants/app_constants.dart';
import '../models/log_entry.dart';
import '../models/traffic_stats.dart';
import '../models/user_profile.dart';
import '../models/vpn_state.dart';
import 'api_service.dart';
import 'log_service.dart';
import 'storage_service.dart';

class VpnService {
  static const MethodChannel _channel = MethodChannel(AppConstants.tunnelChannel);
  static const EventChannel _eventChannel = EventChannel(AppConstants.eventChannel);
  static const MethodChannel _macOsChannel = MethodChannel(AppConstants.macOsChannel);
  static const MethodChannel _windowsChannel = MethodChannel(AppConstants.windowsChannel);

  static final StreamController<VpnStatus> _statusController = StreamController<VpnStatus>.broadcast();
  static final StreamController<TrafficStats> _trafficController = StreamController<TrafficStats>.broadcast();

  static VpnStatus _currentStatus = VpnStatus.disconnected;
  static TrafficStats _currentTraffic = TrafficStats.empty();
  static Timer? _desktopDurationTimer;
  static WebSocket? _desktopTrafficWs;
  static WebSocket? _desktopConnectionsWs;
  static int _desktopTelemetrySessionId = 0;
  static int _desktopLastRawUpSpeed = 0;
  static int _desktopLastRawDownSpeed = 0;
  static int _desktopLastTotalUp = 0;
  static int _desktopLastTotalDown = 0;
  static DateTime? _lastTraySyncAt;
  static DateTime? _connectedTimestamp;
  static Process? _desktopProcess;
  static bool _pendingAutoConnect = false;
  static Future<void> Function(Uri uri)? onExternalDeepLink;

  static const Set<String> _nonProxyOutboundTypes = {'direct', 'block', 'dns'};
  static UserProfile? _blockedProfile;
  static StreamSubscription<LogEntry>? _watchdogLogSub;
  static Timer? _subscriptionPollTimer;
  static final List<DateTime> _recentTransportErrorTimestamps = <DateTime>[];
  static bool _isVerifyingSubscription = false;
  static DateTime? _lastSubscriptionVerifyAt;
  static String? _lastLoggedBlockSignature;

  static UserProfile? get blockedProfile => _blockedProfile;

  static bool isProxyOutboundMap(Map<dynamic, dynamic> ob) {
    final type = ob['type']?.toString().trim().toLowerCase() ?? '';
    return type.isNotEmpty && !_nonProxyOutboundTypes.contains(type);
  }

  static bool hasUsableProxyOutboundInMap(Map<dynamic, dynamic> decoded) {
    final outbounds = decoded['outbounds'];
    if (outbounds is! List) return false;
    return outbounds.any((ob) => ob is Map && isProxyOutboundMap(ob));
  }

  static bool hasUsableProxyOutbound(String rawConfig) {
    if (rawConfig.trim().isEmpty) return false;
    try {
      final decoded = json.decode(rawConfig);
      if (decoded is! Map) return false;
      return hasUsableProxyOutboundInMap(decoded);
    } catch (_) {
      return false;
    }
  }

  static Future<void> onSubscriptionBlocked(UserProfile profile) async {
    _blockedProfile = profile;
    final sig = '${profile.token}:${profile.issue.name}';
    if (_lastLoggedBlockSignature != sig) {
      _lastLoggedBlockSignature = sig;
      logStructured(
        '${profile.blockTitle}: ${profile.blockMessage}',
        level: LogLevel.error,
        tag: 'Subscription',
        category: LogCategory.service,
        fields: {
          'client': profile.clientName,
          'issue': profile.issue.name,
        },
      );
    }

    if (_currentStatus == VpnStatus.connected ||
        _currentStatus == VpnStatus.connecting) {
      await stopTunnel(setErrorState: true);
    } else if (_currentStatus != VpnStatus.error) {
      _setStatus(VpnStatus.error);
    }
  }

  static void onSubscriptionActive() {
    final wasBlocked = _blockedProfile != null;
    _blockedProfile = null;
    _lastLoggedBlockSignature = null;
    _recentTransportErrorTimestamps.clear();
    if (wasBlocked && _currentStatus == VpnStatus.error) {
      _setStatus(VpnStatus.disconnected);
    }
  }

  static Future<UserProfile?> verifyActiveSubscription({bool force = false}) async {
    if (_isVerifyingSubscription) return null;
    final token = StorageService.getToken();
    if (token == null || token.isEmpty) return null;

    final now = DateTime.now();
    if (!force &&
        _lastSubscriptionVerifyAt != null &&
        now.difference(_lastSubscriptionVerifyAt!) <
            const Duration(seconds: 15)) {
      return null;
    }

    _isVerifyingSubscription = true;
    _lastSubscriptionVerifyAt = now;
    try {
      return await ApiService.fetchProfile(token);
    } catch (_) {
      return null;
    } finally {
      _isVerifyingSubscription = false;
    }
  }

  static bool _isUpstreamTransportFailureLog(LogEntry entry) {
    final msg = entry.message.toLowerCase();
    if (msg.contains('clientconn.close') ||
        msg.contains('invalid request user id') ||
        msg.contains('bad status code')) {
      return true;
    }
    if (entry.level == LogLevel.error &&
        (msg.contains('vless') ||
            msg.contains('httpupgrade') ||
            msg.contains('h2mux') ||
            (msg.contains('unexpected eof') && msg.contains('outbound')))) {
      return true;
    }
    return false;
  }

  static void _onWatchdogLogEntry(LogEntry entry) {
    if (_currentStatus != VpnStatus.connected) return;
    if (_connectedTimestamp != null &&
        DateTime.now().difference(_connectedTimestamp!) <
            const Duration(seconds: 2)) {
      return;
    }
    if (!_isUpstreamTransportFailureLog(entry)) return;

    final now = DateTime.now();
    _recentTransportErrorTimestamps.removeWhere(
      (ts) => now.difference(ts) > const Duration(seconds: 10),
    );
    _recentTransportErrorTimestamps.add(now);

    if (_recentTransportErrorTimestamps.length >= 3) {
      _recentTransportErrorTimestamps.clear();
      unawaited(verifyActiveSubscription());
    }
  }

  static void markPendingAutoConnect() {
    _pendingAutoConnect = true;
  }

  static bool consumePendingAutoConnect() {
    final val = _pendingAutoConnect;
    _pendingAutoConnect = false;
    return val;
  }

  static MethodChannel? get _activeDesktopTrayChannel {
    if (Platform.isMacOS) return _macOsChannel;
    if (Platform.isWindows) return _windowsChannel;
    return null;
  }

  static Future<void> showDesktopWindow() async {
    final channel = _activeDesktopTrayChannel;
    if (channel == null) return;
    try {
      await channel.invokeMethod('showWindow');
    } catch (_) {}
  }

  static VpnStatus get status => _currentStatus;
  static TrafficStats get traffic => _currentTraffic;
  static Stream<VpnStatus> get statusStream => _statusController.stream;
  static Stream<TrafficStats> get trafficStream => _trafficController.stream;
  static Stream<LogEntry> get logsStream => LogService.stream;

  static void init() {
    LogService.init();
    _watchdogLogSub ??= LogService.stream.listen(_onWatchdogLogEntry);
    if (Platform.isAndroid || Platform.isIOS) {
      _eventChannel.receiveBroadcastStream().listen(
        (dynamic event) {
          _handleNativeEvent(event);
        },
        onError: (dynamic error) {
          logStructured(
            'Ошибка канала событий туннеля',
            level: LogLevel.error,
            tag: 'Tunnel',
            category: LogCategory.service,
            fields: {'error': error.toString()},
          );
        },
      );
    } else if (Platform.isMacOS || Platform.isWindows) {
      _activeDesktopTrayChannel?.setMethodCallHandler(_handleDesktopTrayMethodCall);
      _syncDesktopTray(force: true);
      if (Platform.isMacOS) {
        unawaited(_restoreStaleMacOsSystemDnsIfIdle());
      } else if (Platform.isWindows) {
        unawaited(_restoreStaleWindowsSystemDnsIfIdle());
      }
    } else if (Platform.isLinux) {
      unawaited(_restoreStaleLinuxSystemDnsIfIdle());
    }
  }

  static Future<dynamic> _handleDesktopTrayMethodCall(MethodCall call) async {
    if (call.method == 'onDeepLink') {
      final raw = call.arguments?.toString().trim() ?? '';
      if (raw.isNotEmpty) {
        final uri = Uri.tryParse(raw);
        if (uri != null) {
          await onExternalDeepLink?.call(uri);
        }
      }
      return null;
    }
    if (call.method != 'trayAction') return null;
    final action = call.arguments?.toString() ?? '';
    switch (action) {
      case 'connect':
        var config = StorageService.getCachedConfig();
        if (_blockedProfile != null ||
            config == null ||
            !hasUsableProxyOutbound(config)) {
          final prof = await verifyActiveSubscription(force: true);
          config = (prof != null && !prof.isBlocked)
              ? prof.rawSingboxConfig
              : null;
        }
        if (config != null && hasUsableProxyOutbound(config)) {
          await startTunnel(config, routingMode: StorageService.getRoutingMode());
        } else {
          try {
            await _activeDesktopTrayChannel?.invokeMethod('showWindow');
          } catch (_) {}
        }
        break;
      case 'disconnect':
        await stopTunnel();
        break;
      case 'reconnect':
        var config = StorageService.getCachedConfig();
        if (_blockedProfile != null ||
            config == null ||
            !hasUsableProxyOutbound(config)) {
          final prof = await verifyActiveSubscription(force: true);
          config = (prof != null && !prof.isBlocked)
              ? prof.rawSingboxConfig
              : null;
        }
        if (config != null && hasUsableProxyOutbound(config)) {
          await stopTunnel();
          await Future.delayed(const Duration(milliseconds: 350));
          await startTunnel(config, routingMode: StorageService.getRoutingMode());
        } else {
          await stopTunnel(setErrorState: _blockedProfile != null);
          try {
            await _activeDesktopTrayChannel?.invokeMethod('showWindow');
          } catch (_) {}
        }
        break;
      case 'quit':
        await stopTunnel();
        exit(0);
    }
    return null;
  }

  static void _syncDesktopTray({bool force = false}) {
    final channel = _activeDesktopTrayChannel;
    if (channel == null) return;
    final now = DateTime.now();
    if (!force &&
        _lastTraySyncAt != null &&
        now.difference(_lastTraySyncAt!).inMilliseconds < 900) {
      return;
    }
    _lastTraySyncAt = now;
    channel.invokeMethod('updateTrayState', {
      'status': _currentStatus.name,
      'routingMode': StorageService.getRoutingMode(),
      'desktopMode': StorageService.getDesktopMode(),
      'downSpeed': _currentTraffic.downloadSpeedBytesPerSec,
      'upSpeed': _currentTraffic.uploadSpeedBytesPerSec,
      'totalBytes': _currentTraffic.totalDownloadedBytes + _currentTraffic.totalUploadedBytes,
    }).catchError((_) {});
  }

  static int _lastTotalDown = 0;
  static int _lastTotalUp = 0;
  static DateTime? _lastTrafficTimestamp;
  static double _smoothedDownSpeed = 0.0;
  static double _smoothedUpSpeed = 0.0;

  static void _handleNativeEvent(dynamic event) {
    if (event is Map) {
      final type = event['type'] as String?;
      if (type == 'status') {
        final stateStr = event['state'] as String? ?? 'disconnected';
        final connectedTimeMs = (event['connected_time'] as num?)?.toInt();
        final isSync = event['sync'] == true;
        final parsed = _parseStatus(stateStr);
        if (parsed == VpnStatus.disconnected && _blockedProfile != null) {
          if (_currentStatus != VpnStatus.error) {
            _setStatus(VpnStatus.error);
          }
          return;
        }
        if (isSync) {
          if (parsed == VpnStatus.disconnected && _currentStatus == VpnStatus.error) {
            return;
          }
          if (parsed == _currentStatus && parsed != VpnStatus.connected) {
            return;
          }
        }
        _setStatus(parsed, connectedTimeMs: connectedTimeMs);
      } else if (type == 'traffic') {
        final rawUpSpeed = (event['up_speed'] as num?)?.toInt() ?? 0;
        final rawDownSpeed = (event['down_speed'] as num?)?.toInt() ?? 0;
        final totalUp = (event['total_up'] as num?)?.toInt() ?? 0;
        final totalDown = (event['total_down'] as num?)?.toInt() ?? 0;

        _processTrafficSample(
          rawUpSpeed: rawUpSpeed,
          rawDownSpeed: rawDownSpeed,
          totalUp: totalUp,
          totalDown: totalDown,
        );
      } else if (type == 'log') {
        final rawEntry = event['entry'] ?? event['message'];
        if (rawEntry != null) {
          LogService.ingestNativeItem(rawEntry);
        }
      } else if (type == 'logs') {
        final rawEntries = (event['entries'] ?? event['messages']) as List<dynamic>? ?? [];
        LogService.ingestNativeBatch(rawEntries);
      }
    }
  }

  static void _processTrafficSample({
    required int rawUpSpeed,
    required int rawDownSpeed,
    required int totalUp,
    required int totalDown,
  }) {
    final now = DateTime.now();
    double effectiveDownSpeed = 0.0;
    double effectiveUpSpeed = 0.0;

    // Calculate accurate real-time speed from cumulative byte delta over exact elapsed wall-clock time
    if (_lastTrafficTimestamp != null && (_lastTotalDown > 0 || _lastTotalUp > 0)) {
      final elapsedSec = now.difference(_lastTrafficTimestamp!).inMicroseconds / 1000000.0;
      if (elapsedSec > 0.1 && elapsedSec < 10.0) {
        final deltaDown = totalDown >= _lastTotalDown ? (totalDown - _lastTotalDown) : 0;
        final deltaUp = totalUp >= _lastTotalUp ? (totalUp - _lastTotalUp) : 0;

        effectiveDownSpeed = deltaDown / elapsedSec;
        effectiveUpSpeed = deltaUp / elapsedSec;
      }
    }

    // Fallback to raw speed only if cumulative delta is not yet available (first sample or instantaneous spike)
    if (effectiveDownSpeed <= 0 && rawDownSpeed > 0) {
      effectiveDownSpeed = rawDownSpeed.toDouble();
    }
    if (effectiveUpSpeed <= 0 && rawUpSpeed > 0) {
      effectiveUpSpeed = rawUpSpeed.toDouble();
    }

    _lastTotalDown = totalDown;
    _lastTotalUp = totalUp;
    _lastTrafficTimestamp = now;

    // Apply Exponential Moving Average (EMA) for responsive and stable speed display
    if (effectiveDownSpeed > 0) {
      _smoothedDownSpeed = _smoothedDownSpeed > 0
          ? (_smoothedDownSpeed * 0.4 + effectiveDownSpeed * 0.6)
          : effectiveDownSpeed;
    } else {
      _smoothedDownSpeed = _smoothedDownSpeed * 0.65;
      if (_smoothedDownSpeed < 64) _smoothedDownSpeed = 0.0;
    }

    if (effectiveUpSpeed > 0) {
      _smoothedUpSpeed = _smoothedUpSpeed > 0
          ? (_smoothedUpSpeed * 0.4 + effectiveUpSpeed * 0.6)
          : effectiveUpSpeed;
    } else {
      _smoothedUpSpeed = _smoothedUpSpeed * 0.65;
      if (_smoothedUpSpeed < 64) _smoothedUpSpeed = 0.0;
    }

    Duration duration = Duration.zero;
    if (_connectedTimestamp == null && _currentStatus == VpnStatus.connected) {
      _connectedTimestamp = now;
    }
    if (_connectedTimestamp != null) {
      duration = now.difference(_connectedTimestamp!);
    }

    _currentTraffic = _currentTraffic.copyWith(
      uploadSpeedBytesPerSec: _smoothedUpSpeed.round(),
      downloadSpeedBytesPerSec: _smoothedDownSpeed.round(),
      totalUploadedBytes: totalUp,
      totalDownloadedBytes: totalDown,
      sessionDuration: duration,
    );
    _trafficController.add(_currentTraffic);
    _syncDesktopTray();
  }

  static VpnStatus _parseStatus(String s) {
    switch (s.toLowerCase()) {
      case 'connected':
        return VpnStatus.connected;
      case 'connecting':
        return VpnStatus.connecting;
      case 'disconnecting':
        return VpnStatus.disconnecting;
      case 'error':
        return VpnStatus.error;
      default:
        return VpnStatus.disconnected;
    }
  }

  static void _setStatus(VpnStatus s, {int? connectedTimeMs}) {
    _currentStatus = s;
    if (s == VpnStatus.connected) {
      if (connectedTimeMs != null && connectedTimeMs > 0) {
        _connectedTimestamp = DateTime.fromMillisecondsSinceEpoch(connectedTimeMs);
      } else {
        _connectedTimestamp ??= DateTime.now();
      }
      _recentTransportErrorTimestamps.clear();
      _subscriptionPollTimer?.cancel();
      _subscriptionPollTimer = Timer.periodic(
        const Duration(minutes: 3),
        (_) => unawaited(verifyActiveSubscription()),
      );
      final duration = _connectedTimestamp != null
          ? DateTime.now().difference(_connectedTimestamp!)
          : Duration.zero;
      _currentTraffic = _currentTraffic.copyWith(sessionDuration: duration);
      _trafficController.add(_currentTraffic);
    } else if (s == VpnStatus.connecting) {
      _subscriptionPollTimer?.cancel();
      _subscriptionPollTimer = null;
      _recentTransportErrorTimestamps.clear();
      _connectedTimestamp = null;
      _stopDesktopTelemetry();
      _lastTotalDown = 0;
      _lastTotalUp = 0;
      _lastTrafficTimestamp = null;
      _smoothedDownSpeed = 0.0;
      _smoothedUpSpeed = 0.0;
      _currentTraffic = TrafficStats.empty();
      _trafficController.add(_currentTraffic);
    } else if (s == VpnStatus.disconnected || s == VpnStatus.error) {
      _subscriptionPollTimer?.cancel();
      _subscriptionPollTimer = null;
      _recentTransportErrorTimestamps.clear();
      _connectedTimestamp = null;
      _stopDesktopTelemetry();
      _lastTotalDown = 0;
      _lastTotalUp = 0;
      _lastTrafficTimestamp = null;
      _smoothedDownSpeed = 0.0;
      _smoothedUpSpeed = 0.0;
      _currentTraffic = TrafficStats.empty();
      _trafficController.add(_currentTraffic);
    }
    _statusController.add(s);
    _syncDesktopTray(force: true);
  }

  static List<LogEntry> get logHistory => LogService.entries;

  static List<LogEntry> get recentLogs => LogService.recentEntries;

  static Future<List<LogEntry>> getNativeLogs() async {
    if (Platform.isAndroid) {
      try {
        final list = await _channel.invokeMethod<List<dynamic>>('getLogs');
        if (list != null && list.isNotEmpty) {
          return LogService.replaceWithNativeLogs(list);
        }
      } catch (_) {
        // ignore
      }
    } else {
      await LogService.init();
    }
    return LogService.entries;
  }

  static Future<void> clearLogs() async {
    await LogService.clear(androidChannel: _channel);
  }

  static Future<String?> getNativeLogFilePath() async {
    if (Platform.isAndroid) {
      try {
        return await _channel.invokeMethod<String>('getLogFilePath');
      } catch (_) {}
    } else {
      await LogService.init();
      return LogService.localLogFilePath;
    }
    return null;
  }

  static void logStructured(
    String message, {
    LogLevel level = LogLevel.info,
    String tag = 'Service',
    LogCategory? category,
    Map<String, dynamic>? fields,
  }) {
    LogService.log(
      message,
      level: level,
      tag: tag,
      category: category,
      fields: fields,
      androidChannel: _channel,
    );
  }

  static void log(
    String message, {
    LogLevel? level,
    String? tag,
    LogCategory? category,
    Map<String, dynamic>? fields,
  }) {
    if (level == null && tag == null && category == null && fields == null) {
      LogService.logRaw(message, androidChannel: _channel);
    } else {
      LogService.log(
        message,
        level: level ?? LogLevel.info,
        tag: tag ?? 'Service',
        category: category,
        fields: fields,
        androidChannel: _channel,
      );
    }
  }

  static const List<String> _smartDirectDomainSuffixes = [
    ".ru", ".su", ".рф", ".xn--p1ai",
    "vless.linkpc.net",
    "gosuslugi.ru", "sberbank.ru", "sber.ru", "sberbank.com", "tbank.ru", "tinkoff.ru",
    "vtb.ru", "alfabank.ru", "raiffeisen.ru", "gazprombank.ru", "open.ru", "psbank.ru",
    "sovcombank.ru", "rshb.ru", "cbr.ru", "nalog.gov.ru", "nalog.ru", "mos.ru", "spb.ru",
    "mir-pay.ru", "nspk.ru", "qiwi.com", "yoomoney.ru",
    "vk.com", "vk.me", "vk.ru", "vkvideo.ru", "vkplay.ru", "ok.ru",
    "mail.ru", "my.games", "rambler.ru",
    "ya.ru", "yandex.ru", "yandex.net", "yandex.com", "yandex.st", "yastatic.net",
    "yandexcloud.net", "yandex.cloud", "yandex.by", "yandex.kz", "yandex.uz",
    "yandex.az", "yandex.tm", "yandex.tj", "yandex.md", "yandex.com.tr",
    "dzen.ru", "kinopoisk.ru",
    "rutube.ru", "smotrim.ru", "1tv.ru", "kion.ru", "premier.one", "ivi.ru", "okko.tv",
    "avito.ru", "ozon.ru", "wildberries.ru", "aliexpress.ru", "cdek.ru", "pochta.ru",
    "mts.ru", "megafon.ru", "beeline.ru", "t2.ru", "tele2.ru", "rostelecom.ru", "dom.ru", "yota.ru",
    "steampowered.com", "steamcommunity.com", "steamgames.com", "steamusercontent.com",
    "steamcontent.com", "steamstatic.com", "steam-chat.com", "steamserver.net",
    "steamdeck.com", "valvesoftware.com", "valve.net", "s.team",
    "steamcommunity-a.akamaihd.net", "steamcdn-a.akamaihd.net",
    "epicgames.com", "unrealengine.com", "battle.net", "blizzard.com",
    "lesta.ru", "tanki.su", "korabli.su", "ea.com", "origin.com", "riotgames.com",
    "aifory.pro", "aifory.com", "aifory.io", "aifory.net",
  ];

  static const List<String> _smartDirectDomainKeywords = [
    "gosuslugi", "sberbank", "sber", "tinkoff", "tbank", "vtb", "alfabank",
    "yandex", "yastatic", "vkontakte", "avito", "kinopoisk", "rutube", "wildberries", "ozon",
    "steam", "valvesoftware", "lesta", "aifory",
  ];

  static const List<String> _smartDirectAndroidPackages = [
    "ru.yandex.music",
    "ru.yandex.taxi",
    "ru.yandex.searchplugin",
    "ru.yandex.yandexmaps",
    "ru.kinopoisk",
    "ru.sberbankmobile",
    "com.idamob.tinkoff.android",
    "ru.vtb24.mobilebanking.android",
    "ru.alfabank.mobile.android",
    "ru.gosuslugi.pos",
    "ru.rostel",
    "com.vkontakte.android",
    "ru.ok.android",
    "ru.ozon.app.android",
    "com.wildberries.ru",
    "com.avito.android",
    "ru.rutube.app",
    "ru.mail.mailapp",
  ];

  static const Set<String> _tcpCapableResolvers = {
    '1.1.1.1',
    '1.0.0.1',
    '8.8.8.8',
    '8.8.4.4',
    '9.9.9.9',
  };

  static const String _defaultDirectDnsServer = '8.8.8.8';
  static const String _altDirectDnsServer = '9.9.9.9';

  static bool _isRussianDnsAddress(String? value) {
    if (value == null) return false;
    final v = value.trim().toLowerCase();
    if (v.isEmpty) return false;
    return v.startsWith('77.88.8.') ||
        v.contains('://77.88.8.') ||
        v.startsWith('2a02:6b8::feed:') ||
        v.contains('dns.yandex.');
  }

  static const Set<String> _dialerTunedOutboundTypes = {
    'vless',
    'direct',
    'trojan',
    'vmess',
    'shadowsocks',
    'http',
    'socks',
  };

  static const List<String> _yandexMusicDesktopProcessNames = [
    "Яндекс Музыка",
    "Яндекс Музыка Helper",
    "Яндекс Музыка Helper (Renderer)",
    "Яндекс Музыка Helper (GPU)",
    "Яндекс Музыка Helper (Plugin)",
    "Yandex Music",
    "Yandex Music Helper",
    "Yandex Music Helper (Renderer)",
    "Yandex Music Helper (GPU)",
    "Yandex Music Helper (Plugin)",
    "Яндекс Музыка.exe",
    "Yandex Music.exe",
    "YandexMusic.exe",
    "yandex-music.exe",
    "yandex_music.exe",
    "yandex-music",
    "yandexmusic",
  ];

  static const String _yandexMusicProcessPathRegex =
      r'(?i).*(Яндекс Музыка|Yandex[ _-]?Music|YandexMusic).*';

  static const List<String> _ipv6OnlyProbeDomains = [
    'ipv6.msftncsi.com',
    'ipv6.msftconnecttest.com',
  ];

  static const Set<String> _supportedSingBoxRootKeys = {
    r'$schema',
    'log',
    'dns',
    'ntp',
    'certificate',
    'certificate_providers',
    'endpoints',
    'inbounds',
    'outbounds',
    'route',
    'services',
    'experimental',
  };

  /// Injects inbounds (mixed proxy 2080 + tun) and routing rules into sing-box config
  static String prepareConfig(
    String rawConfig, {
    required String routingMode,
    bool enableTun = true,
    String? cacheFilePath,
    bool enableAdBlock = true,
    String? clashApiController,
    String? clashApiSecret,
    bool forceTunForTest = false,
    bool? isMobileOverride,
  }) {
    try {
      final decoded = json.decode(rawConfig);
      if (decoded is! Map) return rawConfig;
      final map = Map<String, dynamic>.from(decoded);

      // Strip unsupported top-level metadata fields (e.g. "version" injected by subscription panels)
      // because sing-box config decoder uses DisallowUnknownFields() and fails with:
      // `decode config: version: json: unknown field "version"`.
      map.removeWhere((key, _) => !_supportedSingBoxRootKeys.contains(key));

      // Enable sing-box log engine for real-time mobile & desktop telemetry
      map['log'] = {
        "disabled": false,
        "level": "info",
        "timestamp": true
      };

      // Ensure mixed inbound on 127.0.0.1:2080 is always active for system proxy routing
      // Modern sing-box 1.11+: legacy inbound sniff fields are replaced by route rules
      final inbounds = <Map<String, dynamic>>[
        {
          "type": "mixed",
          "tag": "mixed-in",
          "listen": "127.0.0.1",
          "listen_port": 2080,
        }
      ];

      // Inject TUN inbound on Mobile (Android / iOS), macOS, and Windows (when enableTun is active).
      // Mobile (Android/iOS) uses "gvisor" because non-root VpnService cannot use kernel system stack.
      // Desktop (Windows Wintun / macOS utun / Linux) runs elevated with "mixed" stack (system TCP + packet NAT),
      // eliminating userspace gVisor TCP `endpoint not connected` errors and triple PreMatch process lookups.
      final bool isMobile =
          isMobileOverride ?? (Platform.isAndroid || Platform.isIOS);
      if (isMobile ||
          forceTunForTest ||
          ((Platform.isMacOS || Platform.isWindows) && enableTun)) {
        final tunInbound = <String, dynamic>{
          "type": "tun",
          "tag": "tun-in",
          "address": ["172.19.0.1/30"],
          "mtu": isMobile ? 1400 : 1500,
          "auto_route": true,
          "strict_route": false,
          "stack": isMobile ? "gvisor" : "mixed",
          "endpoint_independent_nat": true,
        };
        // Bypass Russian apps on Android directly at TUN level (skips gvisor overhead)
        if (Platform.isAndroid && routingMode == AppConstants.routeModeSmart) {
          tunInbound["exclude_package"] = _smartDirectAndroidPackages;
        }
        inbounds.add(tunInbound);
      }

      map['inbounds'] = inbounds;

      // Normalize outbounds transport path and apply fast mobile dialer/keepalive defaults
      final muxOutboundTags = <String>{};
      final outbounds = (map['outbounds'] as List<dynamic>?) ?? [];
      for (final ob in outbounds) {
        if (ob is Map) {
          final obType = ob['type']?.toString() ?? '';
          if (_dialerTunedOutboundTypes.contains(obType)) {
            ob['tcp_keep_alive'] ??= '30s';
            ob['tcp_keep_alive_interval'] ??= '15s';
            ob['connect_timeout'] ??= '10s';
          }
          if (ob['transport'] is Map) {
            final t = ob['transport'] as Map;
            if (t['type'] == 'httpupgrade' && t['path'] == '/xhttp') {
              t['path'] = '/xhttp-up';
            }
            if (obType == 'vless' && t['type'] == 'httpupgrade') {
              ob['multiplex'] ??= {
                'enabled': true,
                'protocol': 'h2mux',
                'max_connections': 4,
                'min_streams': 4,
                'padding': false,
              };
            }
            if (t['type'] == 'http') {
              t['idle_timeout'] ??= '15s';
              t['ping_timeout'] ??= '15s';
            }
          }
          if (ob['multiplex'] is Map &&
              (ob['multiplex'] as Map)['enabled'] == true) {
            final tag = ob['tag']?.toString();
            if (tag != null && tag.isNotEmpty) {
              muxOutboundTags.add(tag);
            }
          }
        }
      }

      // Ensure DNS servers do not have invalid detour: direct (causes fatal error in sing-box),
      // keep DoH (https) or reliable TCP DNS for non-mux queries, keep UDP over h2mux,
      // and enable expanded DNS cache.
      final dns = map['dns'] is Map
          ? Map<String, dynamic>.from(map['dns'] as Map)
          : <String, dynamic>{};
      dns['strategy'] = 'ipv4_only';
      dns['disable_cache'] = false;
      dns['cache_capacity'] ??= 4096;
      dns['independent_cache'] = true;
      final dnsServers = (dns['servers'] as List<dynamic>?) ?? [];
      final remoteDnsHosts = <String>{};
      for (final srv in dnsServers) {
        if (srv is Map && srv['tag'] == 'dns-remote') {
          final s = srv['server']?.toString().trim();
          final a = srv['address']?.toString().trim();
          if (s != null && s.isNotEmpty) remoteDnsHosts.add(s);
          if (a != null && a.isNotEmpty) remoteDnsHosts.add(a);
        }
      }
      final fallbackDirectDns = remoteDnsHosts.contains(_defaultDirectDnsServer)
          ? _altDirectDnsServer
          : _defaultDirectDnsServer;

      String? directDnsTag;
      String? directDnsIp;
      for (final srv in dnsServers) {
        if (srv is Map) {
          if (srv['detour'] == 'direct') {
            srv.remove('detour');
          }
          final tag = srv['tag']?.toString();
          final rawServer = srv['server']?.toString();
          final rawAddress = srv['address']?.toString();
          if (srv['type'] == 'local' ||
              _isRussianDnsAddress(rawServer) ||
              _isRussianDnsAddress(rawAddress)) {
            srv['type'] = 'udp';
            srv['server'] = fallbackDirectDns;
            srv.remove('address');
            srv.remove('path');
          }
          final server = srv['server']?.toString();
          final address = srv['address']?.toString();
          if (directDnsTag == null &&
              tag != null &&
              tag.isNotEmpty &&
              tag != 'dns-remote' &&
              (tag == 'dns-direct' ||
                  tag == 'direct' ||
                  server == fallbackDirectDns ||
                  address == fallbackDirectDns)) {
            directDnsTag = tag;
            final candidate = server ?? address;
            if (candidate != null &&
                InternetAddress.tryParse(candidate) != null &&
                !remoteDnsHosts.contains(candidate)) {
              directDnsIp = candidate;
            }
          }
        }
      }
      String? remoteDnsTag;
      for (final srv in dnsServers) {
        if (srv is Map) {
          final tag = srv['tag']?.toString();
          final detour = srv['detour']?.toString();
          if (tag == 'dns-remote') {
            remoteDnsTag = 'dns-remote';
          } else if (remoteDnsTag == null &&
              tag != null &&
              tag.isNotEmpty &&
              detour != null &&
              detour.isNotEmpty &&
              detour != 'direct') {
            remoteDnsTag = tag;
          }
          if (tag == 'dns-remote') {
            var server = srv['server']?.toString() ?? '';
            if ((srv['type'] == 'udp' || srv['type'] == 'tcp') &&
                (server == '1.1.1.1' || server == '1.0.0.1')) {
              server = enableAdBlock ? '1.1.1.1' : '1.0.0.1';
              srv['server'] = server;
            }
            final isIp = InternetAddress.tryParse(server) != null;
            if (srv['type'] == 'https') {
              if (!isIp) {
                if (directDnsTag != null) {
                  srv['domain_resolver'] ??= directDnsTag;
                } else {
                  srv['type'] = 'tcp';
                  srv.remove('path');
                }
              }
            } else if (srv['type'] == 'udp' && _tcpCapableResolvers.contains(server)) {
              final usesMux = detour != null && muxOutboundTags.contains(detour);
              if (!usesMux) {
                srv['type'] = 'tcp';
              }
            }
          }
        }
      }
      if (remoteDnsTag != null) {
        final currentFinal = dns['final']?.toString();
        if (routingMode == AppConstants.routeModeAll ||
            currentFinal == null ||
            currentFinal.isEmpty ||
            currentFinal == directDnsTag ||
            currentFinal == 'dns-direct' ||
            currentFinal == 'local') {
          dns['final'] = remoteDnsTag;
        }
      }
      final dnsRules = (dns['rules'] as List<dynamic>?) ?? [];
      if (routingMode == AppConstants.routeModeSmart && directDnsTag != null) {
        final hasSmartDnsRule = dnsRules.any((r) =>
            r is Map &&
            r['domain_suffix'] is List &&
            (r['domain_suffix'] as List).contains('yastatic.net'));
        if (!hasSmartDnsRule) {
          final anyIdx = dnsRules.indexWhere((r) => r is Map && r['outbound'] == 'any');
          final dnsInsertIdx = anyIdx >= 0 ? anyIdx + 1 : 0;
          dnsRules.insert(dnsInsertIdx, {
            "domain_suffix": _smartDirectDomainSuffixes,
            "server": directDnsTag,
          });
          dnsRules.insert(dnsInsertIdx + 1, {
            "domain_keyword": _smartDirectDomainKeywords,
            "server": directDnsTag,
          });
        }
      } else if (routingMode == AppConstants.routeModeAll) {
        // Strip server-injected RU direct DNS rules when user chooses Full Tunnel
        dnsRules.removeWhere((r) =>
            r is Map &&
            (directDnsTag == null || r['server'] == directDnsTag || r['server'] == 'dns-direct') &&
            (r['domain_suffix'] is List || r['domain_keyword'] is List));
      }

      // Short-circuit IPv6-only Windows NCSI probe domains locally (0ms empty NOERROR)
      // so svchost.exe doesn't send futile A queries through the remote VPN tunnel (~415ms SOA).
      dnsRules.removeWhere((r) =>
          r is Map &&
          r['action'] == 'predefined' &&
          r['domain'] is List &&
          (r['domain'] as List).contains('ipv6.msftncsi.com'));
      final anyDnsIdx = dnsRules.indexWhere((r) => r is Map && r['outbound'] == 'any');
      final probeInsertIdx = anyDnsIdx >= 0 ? anyDnsIdx + 1 : 0;
      dnsRules.insert(probeInsertIdx, {
        "domain": _ipv6OnlyProbeDomains,
        "action": "predefined",
        "rcode": "NOERROR",
      });

      final panelHost =
          Uri.tryParse(AppConstants.defaultBaseUrl)?.host ?? 'vless.linkpc.net';
      if (directDnsTag != null && panelHost.isNotEmpty) {
        final hasPanelDnsRule = dnsRules.any((r) =>
            r is Map &&
            r['server'] == directDnsTag &&
            r['domain'] is List &&
            (r['domain'] as List).contains(panelHost));
        if (!hasPanelDnsRule) {
          dnsRules.insert(probeInsertIdx + 1, {
            "domain": [panelHost],
            "server": directDnsTag,
          });
        }
      }

      dns['rules'] = dnsRules;
      map['dns'] = dns;

      final route = map['route'] is Map
          ? Map<String, dynamic>.from(map['route'] as Map)
          : <String, dynamic>{};
      route['auto_detect_interface'] = true;
      final defaultResolver = remoteDnsTag ?? directDnsTag;
      if (defaultResolver != null && defaultResolver.isNotEmpty) {
        route['default_domain_resolver'] ??= defaultResolver;
      }
      final rules = (route['rules'] as List<dynamic>?) ?? [];

      // Strip any Russian DNS IPs from existing route rules
      rules.removeWhere((r) {
        if (r is! Map) return false;
        final cidrs = r['ip_cidr'];
        if (cidrs is! List) return false;
        cidrs.removeWhere((c) => _isRussianDnsAddress(c?.toString()));
        return cidrs.isEmpty;
      });

      // Reject IPv6 traffic instantly with TCP RST instead of dropping into a blackhole,
      // so dual-stack mobile browsers (Happy Eyeballs RFC 8305) immediately connect via IPv4 tunnel
      rules.removeWhere((r) => r is Map && r['ip_version'] == 6);
      rules.insert(0, {
        "ip_version": 6,
        "action": "reject"
      });

      // Ensure action: sniff is enabled immediately after IPv6 rejection so domain/protocol rules can match
      final existingSniffIdx = rules.indexWhere((r) => r is Map && r['action'] == 'sniff');
      final Map<String, dynamic> sniffRule = existingSniffIdx >= 0
          ? Map<String, dynamic>.from(rules.removeAt(existingSniffIdx) as Map)
          : <String, dynamic>{"action": "sniff"};
      rules.insert(1, sniffRule);

      // Ensure DNS hijacking only catches sniff-verified DNS traffic so malformed
      // or non-DNS packets on port 53 do not trigger unpack errors in router.
      rules.removeWhere((r) =>
          r is Map &&
          r['action'] == 'hijack-dns' &&
          r['port'] == 53 &&
          r['protocol'] == null);
      final bool hasProtocolHijackDns = rules.any((r) =>
          r is Map && r['action'] == 'hijack-dns' && r['protocol'] == 'dns');
      if (!hasProtocolHijackDns) {
        final sniffIdx = rules.indexWhere((r) => r is Map && r['action'] == 'sniff');
        final dnsInsertIdx = sniffIdx >= 0 ? sniffIdx + 1 : 1;
        rules.insert(dnsInsertIdx, {
          "protocol": "dns",
          "action": "hijack-dns"
        });
      }

      // Reject Private DNS (port 853 / DoT) cleanly with TCP RST so Android doesn't hang on validation probe
      // and prevent sing-box from logging "open connection to ... using outbound/block[block]: operation not permitted" ERROR
      rules.removeWhere((r) {
        if (r is! Map) return false;
        final p = r['port'];
        if (p == 853) return true;
        if (p is List && p.contains(853)) return true;
        return false;
      });
      final lastDnsIdx = rules.lastIndexWhere((r) => r is Map && (r['action'] == 'hijack-dns' || r['protocol'] == 'dns' || r['port'] == 53));
      final dotInsertIdx = lastDnsIdx >= 0 ? lastDnsIdx + 1 : rules.length;
      rules.insert(dotInsertIdx, {
        "port": 853,
        "action": "reject"
      });

      // Insert direct routing rules right after DoT rejection (before any catch-all proxy rules)
      int directInsertIdx = dotInsertIdx + 1;

      // Always allow direct access to the subscription panel host so quota/expiration checks work even if tunnel fails
      if (panelHost.isNotEmpty) {
        final hasPanelRouteRule = rules.any((r) =>
            r is Map &&
            r['outbound'] == 'direct' &&
            r['domain'] is List &&
            (r['domain'] as List).contains(panelHost));
        if (!hasPanelRouteRule) {
          rules.insert(directInsertIdx++, {
            "domain": [panelHost],
            "outbound": "direct"
          });
        }
      }

      // Ensure direct DNS IP bypasses the tunnel directly
      if (directDnsIp != null) {
        final directCidr = '$directDnsIp/32';
        final bool hasDirectDnsRule = rules.any(
          (r) => r is Map && r['ip_cidr'] is List && (r['ip_cidr'] as List).contains(directCidr),
        );
        if (!hasDirectDnsRule) {
          rules.insert(directInsertIdx++, {
            "ip_cidr": [directCidr],
            "outbound": "direct"
          });
        }
      }

      // Ensure private LAN ranges bypass the tunnel directly
      final bool hasPrivateRule = rules.any((r) => r is Map && r['ip_is_private'] == true);
      if (!hasPrivateRule) {
        rules.insert(directInsertIdx++, {
          "ip_is_private": true,
          "outbound": "direct"
        });
      }

      // Smart Mode: Direct routing for Russian domains, services, banks, games, and RU Android apps
      if (routingMode == AppConstants.routeModeSmart) {
        if (Platform.isAndroid) {
          final hasPkgRule = rules.any((r) =>
              r is Map &&
              r['outbound'] == 'direct' &&
              r['package_name'] is List &&
              (r['package_name'] as List).contains('ru.yandex.music'));
          if (!hasPkgRule) {
            rules.insert(directInsertIdx++, {
              "package_name": _smartDirectAndroidPackages,
              "outbound": "direct"
            });
          }
        } else if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
          final hasProcRegexRule = rules.any((r) =>
              r is Map &&
              r['outbound'] == 'direct' &&
              r['process_path_regex'] is List &&
              (r['process_path_regex'] as List).contains(_yandexMusicProcessPathRegex));
          if (!hasProcRegexRule) {
            rules.insert(directInsertIdx++, {
              "process_path_regex": [_yandexMusicProcessPathRegex],
              "outbound": "direct"
            });
          }

          final hasProcNameRule = rules.any((r) =>
              r is Map &&
              r['outbound'] == 'direct' &&
              r['process_name'] is List &&
              (r['process_name'] as List).contains('Yandex Music'));
          if (!hasProcNameRule) {
            rules.insert(directInsertIdx++, {
              "process_name": _yandexMusicDesktopProcessNames,
              "outbound": "direct"
            });
          }
        }

        final hasSmartDomainSuffixRule = rules.any((r) =>
            r is Map &&
            r['outbound'] == 'direct' &&
            r['domain_suffix'] is List &&
            (r['domain_suffix'] as List).contains('yastatic.net'));
        if (!hasSmartDomainSuffixRule) {
          rules.insert(directInsertIdx++, {
            "domain_suffix": _smartDirectDomainSuffixes,
            "outbound": "direct"
          });
        }

        final hasSmartDomainKeywordRule = rules.any((r) =>
            r is Map &&
            r['outbound'] == 'direct' &&
            r['domain_keyword'] is List &&
            (r['domain_keyword'] as List).contains('yastatic'));
        if (!hasSmartDomainKeywordRule) {
          rules.insert(directInsertIdx++, {
            "domain_keyword": _smartDirectDomainKeywords,
            "outbound": "direct"
          });
        }
      } else {
        // Full Tunnel mode: remove server-injected RU direct routing rules,
        // keeping only panel domain, private LAN, and VPN server IP bypasses.
        rules.removeWhere((r) =>
            r is Map &&
            r['outbound'] == 'direct' &&
            (r['domain_suffix'] is List ||
                r['domain_keyword'] is List ||
                r['package_name'] is List ||
                r['process_name'] is List ||
                r['process_path_regex'] is List));
      }

      // Never reject QUIC/UDP-443 in route rules: in Mixed/GVisor TUN stacks, post-sniff UDP
      // rejection drops packets without ICMP Port Unreachable, blackholing Firefox/Safari HTTP/3
      // after DNS HTTPS (`alpn="h2,h3"`) or `Alt-Svc: h3=":443"` upgrades. Let QUIC flow via h2mux/xudp.
      rules.removeWhere(
          (r) => r is Map && r['protocol'] == 'quic' && r['action'] == 'reject');

      route['rules'] = rules;
      map['route'] = route;

      // Persist sing-box route/DNS resolution cache (rdrc) across tunnel restarts
      final experimental = map['experimental'] is Map
          ? Map<String, dynamic>.from(map['experimental'] as Map)
          : <String, dynamic>{};
      final cacheFile = experimental['cache_file'] is Map
          ? Map<String, dynamic>.from(experimental['cache_file'] as Map)
          : <String, dynamic>{};
      cacheFile['enabled'] = true;
      cacheFile['store_rdrc'] = true;
      if (cacheFilePath != null && cacheFilePath.isNotEmpty) {
        cacheFile['path'] = cacheFilePath;
      } else {
        cacheFile['path'] ??= 'cache.db';
      }
      experimental['cache_file'] = cacheFile;
      if (clashApiController != null && clashApiController.isNotEmpty) {
        final clashApi = experimental['clash_api'] is Map
            ? Map<String, dynamic>.from(experimental['clash_api'] as Map)
            : <String, dynamic>{};
        clashApi['external_controller'] = clashApiController;
        if (clashApiSecret != null && clashApiSecret.isNotEmpty) {
          clashApi['secret'] = clashApiSecret;
        }
        experimental['clash_api'] = clashApi;
      }
      map['experimental'] = experimental;

      return const JsonEncoder.withIndent('  ').convert(map);
    } catch (e) {
      return rawConfig;
    }
  }

  /// Locate sing-box binary on desktop, or auto-download if missing
  static Future<String?> _findOrDownloadSingBox() async {
    final exeName = Platform.isWindows ? 'sing-box.exe' : 'sing-box';

    // 1. Check in same folder as running application
    final appDir = File(Platform.resolvedExecutable).parent.path;
    final adjacent = File('$appDir${Platform.pathSeparator}$exeName');
    if (adjacent.existsSync()) {
      if (!Platform.isWindows) {
        try {
          await Process.run('chmod', ['+x', adjacent.path]);
          if (Platform.isMacOS) {
            await Process.run('xattr', ['-c', adjacent.path]);
          }
        } catch (_) {}
      }
      return adjacent.path;
    }

    // 2. Check in Application Support / AppData directory
    final appSupportDir = await getApplicationSupportDirectory();
    final localBinary = File('${appSupportDir.path}${Platform.pathSeparator}$exeName');
    if (localBinary.existsSync()) {
      // Validate file size: full sing-box binary is ~40MB - 60MB. Ignore/remove corrupt partial files.
      if (localBinary.lengthSync() > 10000000) {
        if (!Platform.isWindows) {
          try {
            await Process.run('chmod', ['+x', localBinary.path]);
            if (Platform.isMacOS) {
              await Process.run('xattr', ['-c', localBinary.path]);
            }
          } catch (_) {}
        }
        return localBinary.path;
      } else {
        try {
          localBinary.deleteSync();
        } catch (_) {}
      }
    }

    // 3. Check system PATH locations on macOS / Linux
    if (!Platform.isWindows) {
      for (final sysPath in ['/opt/homebrew/bin/sing-box', '/usr/local/bin/sing-box', '/usr/bin/sing-box']) {
        if (File(sysPath).existsSync()) {
          return sysPath;
        }
      }
    }

    // 4. Auto-download from linkpc gateway server
    logStructured(
      'Загрузка ядра sing-box с сервера linkpc...',
      tag: 'Core',
      category: LogCategory.core,
    );
    final downloadUrl = Platform.isWindows
        ? 'https://vless.linkpc.net/downloads/sing-box.exe'
        : (Platform.isMacOS
            ? 'https://vless.linkpc.net/downloads/sing-box-darwin'
            : 'https://vless.linkpc.net/downloads/sing-box');

    try {
      final res = await http.get(Uri.parse(downloadUrl));
      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        await localBinary.parent.create(recursive: true);
        await localBinary.writeAsBytes(res.bodyBytes);
        if (!Platform.isWindows) {
          await Process.run('chmod', ['+x', localBinary.path]);
          if (Platform.isMacOS) {
            try {
              await Process.run('xattr', ['-c', localBinary.path]);
            } catch (_) {}
          }
        }
        logStructured(
          'Ядро sing-box успешно загружено и подготовлено',
          tag: 'Core',
          category: LogCategory.core,
          fields: {'path': localBinary.path, 'bytes': res.bodyBytes.length},
        );
        return localBinary.path;
      } else {
        logStructured(
          'Сервер вернул неожиданный статус при загрузке ядра',
          level: LogLevel.error,
          tag: 'Core',
          category: LogCategory.core,
          fields: {'statusCode': res.statusCode},
        );
      }
    } catch (e) {
      logStructured(
        'Не удалось автоматически загрузить ядро',
        level: LogLevel.error,
        tag: 'Core',
        category: LogCategory.core,
        fields: {'error': e.toString()},
      );
    }

    return null;
  }

  /// Resolve persistent cache.db path for Desktop sing-box process
  static Future<String?> _resolveDesktopCacheFilePath() async {
    if (!(Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
      return null;
    }
    try {
      final supportDir = await getApplicationSupportDirectory();
      if (!supportDir.existsSync()) {
        await supportDir.create(recursive: true);
      }
      return '${supportDir.path}${Platform.pathSeparator}cache.db';
    } catch (_) {
      return null;
    }
  }

  static Future<int> _allocateLoopbackPort() async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    await socket.close();
    return port;
  }

  static String _generateClashSecret() {
    const chars = 'abcdef0123456789';
    final rng = Random.secure();
    return List.generate(24, (_) => chars[rng.nextInt(chars.length)]).join();
  }

  static Future<bool> _isMacOsHelperCurrent(String bundledPath, String helperPath) async {
    if (!File(helperPath).existsSync()) return false;
    try {
      final check = await Process.run('sudo', ['-n', helperPath, 'version']);
      if (check.exitCode != 0) return false;
      final bundledVer = await Process.run(bundledPath, ['version']);
      if (bundledVer.exitCode == 0) {
        final a = bundledVer.stdout.toString().trim();
        final b = check.stdout.toString().trim();
        if (a.isNotEmpty && b.isNotEmpty && a != b) {
          logStructured(
            'Обнаружена новая версия ядра sing-box, требуется обновление системного TUN модуля',
            tag: 'TUN',
            category: LogCategory.network,
          );
          return false;
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _terminateMacOsSingBoxProcesses() async {
    try {
      await Process.run('sudo', ['-n', '/usr/bin/pkill', '-f', 'linkpc-sing-box']);
    } catch (_) {}

    // Wait briefly for utun teardown and port release so reconnects don't race
    for (int i = 0; i < 12; i++) {
      try {
        final pgrep = await Process.run('/usr/bin/pgrep', ['-f', 'linkpc-sing-box']);
        if (pgrep.exitCode != 0) break;
      } catch (_) {
        break;
      }
      await Future.delayed(const Duration(milliseconds: 100));
    }
  }

  static void _attachDesktopProcessListeners(
    Process proc, {
    required void Function(int code) onExit,
  }) {
    const utf8Decoder = Utf8Decoder(allowMalformed: true);
    proc.stdout
        .transform(utf8Decoder)
        .transform(const LineSplitter())
        .listen((line) {
      LogService.logRaw(line, defaultTag: 'box');
    });

    proc.stderr
        .transform(utf8Decoder)
        .transform(const LineSplitter())
        .listen((line) {
      LogService.logRaw(line, defaultTag: 'box');
    });

    proc.exitCode.then((code) {
      onExit(code);
      logStructured(
        'Ядро sing-box завершило работу',
        level: code == 0 ? LogLevel.info : LogLevel.warn,
        tag: 'Core',
        category: LogCategory.core,
        fields: {'exitCode': code},
      );
      if (_currentStatus == VpnStatus.connected) {
        stopTunnel();
      }
    });
  }

  /// Start VPN Tunnel
  static Future<void> startTunnel(String rawConfig, {required String routingMode}) async {
    if (_currentStatus.isBusy || _currentStatus.isConnected) return;

    if (!hasUsableProxyOutbound(rawConfig)) {
      final reason = _blockedProfile != null && _blockedProfile!.blockMessage.isNotEmpty
          ? '${_blockedProfile!.blockTitle}: ${_blockedProfile!.blockMessage}'
          : 'Конфигурация подписки не содержит активного прокси-узла (подписка отключена или лимит исчерпан).';
      logStructured(
        reason,
        level: LogLevel.error,
        tag: 'Subscription',
        category: LogCategory.service,
      );
      _setStatus(VpnStatus.error);
      return;
    }

    _blockedProfile = null;
    _setStatus(VpnStatus.connecting);
    final desktopMode = StorageService.getDesktopMode();
    final isTun = desktopMode == AppConstants.desktopModeTun;
    logStructured(
      'Инициализация защищенного шлюза linkpc...',
      tag: 'Service',
      category: LogCategory.service,
      fields: {'routingMode': routingMode, 'tun': isTun},
    );

    final isDesktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;
    final cacheFilePath = await _resolveDesktopCacheFilePath();
    final enableAdBlock = StorageService.getAdBlock();
    int? clashApiPort;
    String? clashApiSecret;
    if (isDesktop) {
      try {
        clashApiPort = await _allocateLoopbackPort();
        clashApiSecret = _generateClashSecret();
      } catch (_) {}
    }

    final processedConfig = prepareConfig(
      rawConfig,
      routingMode: routingMode,
      enableTun: isTun,
      cacheFilePath: cacheFilePath,
      enableAdBlock: enableAdBlock,
      clashApiController: clashApiPort != null ? '127.0.0.1:$clashApiPort' : null,
      clashApiSecret: clashApiSecret,
    );

    // Desktop handling: Windows, macOS, Linux
    if (isDesktop) {
      await _startDesktopTunnel(
        processedConfig,
        rawConfig: rawConfig,
        routingMode: routingMode,
        isTun: isTun,
        clashApiPort: clashApiPort,
        clashApiSecret: clashApiSecret,
      );
      return;
    }

    // Mobile handling: Android, iOS
    try {
      final res = await _channel.invokeMethod<bool>('start', {
        'config': processedConfig,
        'routing_mode': routingMode,
      });

      if (res == true) {
        // On Android, LinkpcVpnService emits the real 'connected' status and log
        // once libbox finishes asynchronous startup.
        if (!Platform.isAndroid) {
          logStructured(
            'Туннель linkpc успешно запущен',
            tag: 'Service',
            category: LogCategory.service,
          );
          _setStatus(VpnStatus.connected);
        }
      } else {
        logStructured(
          'Не удалось инициализировать туннель',
          level: LogLevel.error,
          tag: 'Service',
          category: LogCategory.service,
        );
        _setStatus(VpnStatus.error);
      }
    } catch (e) {
      logStructured(
        'Ошибка запуска туннеля',
        level: LogLevel.error,
        tag: 'Service',
        category: LogCategory.service,
        fields: {'error': e.toString()},
      );
      _setStatus(VpnStatus.error);
    }
  }

  /// Desktop Tunnel Runner
  static Future<void> _startDesktopTunnel(
    String configJson, {
    required String rawConfig,
    required String routingMode,
    required bool isTun,
    int? clashApiPort,
    String? clashApiSecret,
  }) async {
    final binaryPath = await _findOrDownloadSingBox();
    if (binaryPath == null) {
      logStructured(
        'sing-box не найден. Поместите sing-box рядом с linkpc.',
        level: LogLevel.error,
        tag: 'Core',
        category: LogCategory.core,
      );
      _setStatus(VpnStatus.error);
      return;
    }

    // Write config to temporary directory ensuring parent folder exists
    final tempDir = await getTemporaryDirectory();
    final configFile = File('${tempDir.path}${Platform.pathSeparator}linkpc_config.json');
    try {
      if (!configFile.parent.existsSync()) {
        await configFile.parent.create(recursive: true);
      }
      await configFile.writeAsString(configJson);
      if (!Platform.isWindows) {
        try {
          await Process.run('chmod', ['644', configFile.path]);
        } catch (_) {}
      }
    } catch (e) {
      logStructured(
        'Ошибка записи файла конфигурации',
        level: LogLevel.error,
        tag: 'Service',
        category: LogCategory.service,
        fields: {'error': e.toString()},
      );
      _setStatus(VpnStatus.error);
      return;
    }

    // On macOS in TUN mode, run with elevated privileges via authorized helper (like Hiddify)
    if (Platform.isMacOS && isTun) {
      await _startMacOsTunTunnel(
        binaryPath,
        configFile.path,
        rawConfig: rawConfig,
        routingMode: routingMode,
        clashApiPort: clashApiPort,
        clashApiSecret: clashApiSecret,
      );
      return;
    }

    // On Windows in TUN mode, run elevated via UAC + Wintun (or fall back to System Proxy if declined)
    if (Platform.isWindows && isTun) {
      await _startWindowsTunTunnel(
        binaryPath,
        configFile.path,
        rawConfig: rawConfig,
        routingMode: routingMode,
        clashApiPort: clashApiPort,
        clashApiSecret: clashApiSecret,
      );
      return;
    }

    // Standard desktop execution (Linux, or Windows/macOS System Proxy mode)
    await _startDesktopStandardTunnel(
      binaryPath,
      configFile.path,
      isMacProxy: Platform.isMacOS && !isTun,
      isWindowsProxy: Platform.isWindows && !isTun,
      clashApiPort: clashApiPort,
      clashApiSecret: clashApiSecret,
    );
  }

  /// Ensures wintun.dll is available next to sing-box.exe on Windows for TUN mode
  static Future<bool> _ensureWindowsWintun(String targetDir) async {
    final adjacent = File('$targetDir\\wintun.dll');
    if (adjacent.existsSync() && adjacent.lengthSync() > 50000) {
      return true;
    }
    final appDir = File(Platform.resolvedExecutable).parent.path;
    final appWintun = File('$appDir\\wintun.dll');
    if (appWintun.existsSync() && appWintun.lengthSync() > 50000) {
      try {
        await appWintun.copy(adjacent.path);
        return true;
      } catch (_) {}
    }

    logStructured(
      'Загрузка драйвера Wintun для TUN режима Windows...',
      tag: 'TUN',
      category: LogCategory.network,
    );
    try {
      final res = await http
          .get(Uri.parse('https://vless.linkpc.net/downloads/wintun.dll'))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode == 200 && res.bodyBytes.length > 50000) {
        await adjacent.parent.create(recursive: true);
        await adjacent.writeAsBytes(res.bodyBytes);
        return true;
      }
    } catch (e) {
      logStructured(
        'Не удалось загрузить wintun.dll',
        level: LogLevel.warn,
        tag: 'TUN',
        category: LogCategory.network,
        fields: {'error': e.toString()},
      );
    }
    return false;
  }

  static Future<void> _fallbackToDesktopProxy(
    String binaryPath, {
    required String rawConfig,
    required String routingMode,
    int? clashApiPort,
    String? clashApiSecret,
  }) async {
    await StorageService.setDesktopMode(AppConstants.desktopModeProxy);
    _syncDesktopTray(force: true);
    final cacheFilePath = await _resolveDesktopCacheFilePath();
    final enableAdBlock = StorageService.getAdBlock();
    final proxyConfig = prepareConfig(
      rawConfig,
      routingMode: routingMode,
      enableTun: false,
      cacheFilePath: cacheFilePath,
      enableAdBlock: enableAdBlock,
      clashApiController: clashApiPort != null ? '127.0.0.1:$clashApiPort' : null,
      clashApiSecret: clashApiSecret,
    );
    final tempDir = await getTemporaryDirectory();
    final configFile = File('${tempDir.path}${Platform.pathSeparator}linkpc_config.json');
    await configFile.writeAsString(proxyConfig);
    await _startDesktopStandardTunnel(
      binaryPath,
      configFile.path,
      isMacProxy: Platform.isMacOS,
      isWindowsProxy: Platform.isWindows,
      clashApiPort: clashApiPort,
      clashApiSecret: clashApiSecret,
    );
  }

  /// Windows TUN Runner (routes entire system traffic via Wintun with UAC elevation)
  static Future<void> _startWindowsTunTunnel(
    String binaryPath,
    String configFilePath, {
    required String rawConfig,
    required String routingMode,
    int? clashApiPort,
    String? clashApiSecret,
  }) async {
    bool isAdmin = false;
    try {
      isAdmin = await _windowsChannel.invokeMethod<bool>('isElevated') ?? false;
    } catch (_) {}

    if (!isAdmin) {
      logStructured(
        'Запрос прав администратора Windows (UAC) для включения TUN режима',
        tag: 'TUN',
        category: LogCategory.network,
      );
      bool launched = false;
      try {
        launched = await _windowsChannel.invokeMethod<bool>('relaunchElevated') ?? false;
      } catch (_) {}

      if (launched) {
        logStructured(
          'Перезапуск linkpc с правами администратора для активации TUN...',
          tag: 'TUN',
          category: LogCategory.network,
        );
        await Future.delayed(const Duration(milliseconds: 120));
        exit(0);
      }

      logStructured(
        'Права администратора не предоставлены, переход в режим системного прокси',
        level: LogLevel.warn,
        tag: 'TUN',
        category: LogCategory.network,
      );
      await _fallbackToDesktopProxy(
        binaryPath,
        rawConfig: rawConfig,
        routingMode: routingMode,
        clashApiPort: clashApiPort,
        clashApiSecret: clashApiSecret,
      );
      return;
    }

    final wintunOk = await _ensureWindowsWintun(File(binaryPath).parent.path);
    if (!wintunOk) {
      logStructured(
        'wintun.dll не найден, переход в режим системного прокси Windows',
        level: LogLevel.warn,
        tag: 'TUN',
        category: LogCategory.network,
      );
      await _fallbackToDesktopProxy(
        binaryPath,
        rawConfig: rawConfig,
        routingMode: routingMode,
        clashApiPort: clashApiPort,
        clashApiSecret: clashApiSecret,
      );
      return;
    }

    // Ensure Windows system web proxy is turned off so it doesn't conflict with Wintun TUN
    await _setWindowsProxy(enabled: false);

    logStructured(
      'Запуск ядра sing-box в режиме TUN (Wintun системный шлюз)',
      tag: 'Core',
      category: LogCategory.core,
    );

    await _startDesktopStandardTunnel(
      binaryPath,
      configFilePath,
      isWindowsProxy: false,
      isWindowsTun: true,
      clashApiPort: clashApiPort,
      clashApiSecret: clashApiSecret,
    );
  }

  /// macOS TUN Runner (routes entire system traffic like Hiddify)
  static Future<void> _startMacOsTunTunnel(
    String binaryPath,
    String configFilePath, {
    required String rawConfig,
    required String routingMode,
    int? clashApiPort,
    String? clashApiSecret,
  }) async {
    const helperBinary = AppConstants.macOsHelperBinary;

    // 1. Terminate any previous orphaned instance and wait for clean utun release
    await _terminateMacOsSingBoxProcesses();

    // 2. Check if helper binary exists, matches bundled core version, and has passwordless sudo authorization
    bool isAuthorized = await _isMacOsHelperCurrent(binaryPath, helperBinary);

    // 3. If not authorized or outdated, ask the user once via native macOS administrator prompt
    if (!isAuthorized) {
      logStructured(
        'Запрос прав администратора macOS для включения TUN режима',
        tag: 'TUN',
        category: LogCategory.network,
      );
      final ok = await _setupMacOsTunHelper(binaryPath);
      if (ok) {
        isAuthorized = true;
      } else {
        logStructured(
          'Права администратора не предоставлены, переход в режим системного прокси',
          level: LogLevel.warn,
          tag: 'TUN',
          category: LogCategory.network,
        );
        // Fallback to proxy mode
        await _fallbackToDesktopProxy(
          binaryPath,
          rawConfig: rawConfig,
          routingMode: routingMode,
          clashApiPort: clashApiPort,
          clashApiSecret: clashApiSecret,
        );
        return;
      }
    }

    logStructured(
      'Запуск ядра sing-box в режиме TUN (системный шлюз)',
      tag: 'Core',
      category: LogCategory.core,
    );

    try {
      _desktopProcess = await Process.start(
        'sudo',
        ['-n', helperBinary, 'run', '-c', configFilePath],
        workingDirectory: '/tmp',
        mode: ProcessStartMode.normal,
      );

      bool processExited = false;
      int? earlyExitCode;
      _attachDesktopProcessListeners(
        _desktopProcess!,
        onExit: (code) {
          processExited = true;
          earlyExitCode = code;
        },
      );

      // Wait 800ms for sing-box to initialize utun and install routing tables
      await Future.delayed(const Duration(milliseconds: 800));

      if (processExited) {
        logStructured(
          'Ядро sing-box аварийно завершилось, подключение прервано',
          level: LogLevel.error,
          tag: 'Core',
          category: LogCategory.core,
          fields: {'exitCode': earlyExitCode},
        );
        _setStatus(VpnStatus.error);
        return;
      }

      // Ensure standard macOS web proxy is turned off so it doesn't conflict with TUN routing
      await _setMacOsProxy(enabled: false);
      // Always replace macOS system DNS with 8.8.8.8 while the gateway is active
      await _setMacOsSystemDns(enabled: true);

      logStructured(
        'Шлюз linkpc активен (TUN режим). Весь системный трафик защищен.',
        tag: 'TUN',
        category: LogCategory.network,
      );
      _setStatus(VpnStatus.connected);
      _startDesktopTelemetry(port: clashApiPort, secret: clashApiSecret);
    } catch (e) {
      logStructured(
        'Ошибка запуска процесса TUN',
        level: LogLevel.error,
        tag: 'TUN',
        category: LogCategory.network,
        fields: {'error': e.toString()},
      );
      _setStatus(VpnStatus.error);
    }
  }

  static String _shellSingleQuote(String value) =>
      "'${value.replaceAll("'", "'\\''")}'";

  static String _escapeAppleScriptString(String value) =>
      value.replaceAll(r'\', r'\\').replaceAll('"', r'\"');

  /// Builds a valid AppleScript `do shell script` command that installs and authorizes the macOS TUN helper.
  static String buildMacOsTunSetupAppleScript(
    String sourceBinary, {
    String helperBinary = AppConstants.macOsHelperBinary,
  }) {
    final qSource = _shellSingleQuote(sourceBinary);
    final qHelper = _shellSingleQuote(helperBinary);
    final qSudoersEntry = _shellSingleQuote(
      'ALL ALL=(ALL) NOPASSWD: $helperBinary, /usr/bin/pkill, /usr/sbin/networksetup, /usr/bin/killall -HUP mDNSResponder',
    );
    final cmd = 'mkdir -p /usr/local/bin /etc/sudoers.d && '
        'rm -f $qHelper && '
        'cp -f $qSource $qHelper && '
        'chown root:wheel $qHelper && '
        'chmod 755 $qHelper && '
        '(xattr -c $qHelper 2>/dev/null || true) && '
        "printf '%s\\n' $qSudoersEntry > /etc/sudoers.d/linkpc && "
        'chown root:wheel /etc/sudoers.d/linkpc && '
        'chmod 0440 /etc/sudoers.d/linkpc';
    return 'do shell script "${_escapeAppleScriptString(cmd)}" with administrator privileges';
  }

  /// Authorizes sing-box to run with root permissions for TUN mode via macOS osascript
  static Future<bool> _setupMacOsTunHelper(String sourceBinary) async {
    try {
      final script = buildMacOsTunSetupAppleScript(sourceBinary);
      final res = await Process.run('osascript', ['-e', script]);

      if (res.exitCode == 0) {
        logStructured(
          'Системный TUN модуль linkpc успешно авторизован',
          tag: 'TUN',
          category: LogCategory.network,
        );
        return true;
      } else {
        logStructured(
          'Авторизация TUN отклонена',
          level: LogLevel.warn,
          tag: 'TUN',
          category: LogCategory.network,
          fields: {'stderr': res.stderr.toString().trim()},
        );
        return false;
      }
    } catch (e) {
      logStructured(
        'Ошибка авторизации TUN',
        level: LogLevel.error,
        tag: 'TUN',
        category: LogCategory.network,
        fields: {'error': e.toString()},
      );
      return false;
    }
  }

  /// Standard desktop process runner (Windows, Linux, or macOS System Proxy mode)
  static Future<void> _startDesktopStandardTunnel(
    String binaryPath,
    String configFilePath, {
    bool isMacProxy = false,
    bool isWindowsProxy = false,
    bool isWindowsTun = false,
    int? clashApiPort,
    String? clashApiSecret,
  }) async {
    logStructured(
      'Запуск ядра sing-box',
      tag: 'Core',
      category: LogCategory.core,
      fields: {'binary': binaryPath},
    );

    try {
      final workDir = File(binaryPath).parent.path;
      _desktopProcess = await Process.start(
        binaryPath,
        ['run', '-c', configFilePath],
        workingDirectory: workDir,
        mode: ProcessStartMode.normal,
      );

      bool processExited = false;
      int? earlyExitCode;
      _attachDesktopProcessListeners(
        _desktopProcess!,
        onExit: (code) {
          processExited = true;
          earlyExitCode = code;
        },
      );

      // Allow 700ms for sing-box to bind 127.0.0.1:2080 / Wintun
      await Future.delayed(const Duration(milliseconds: 700));

      if (processExited) {
        logStructured(
          'Ядро sing-box аварийно завершилось, подключение прервано',
          level: LogLevel.error,
          tag: 'Core',
          category: LogCategory.core,
          fields: {'exitCode': earlyExitCode},
        );
        _setStatus(VpnStatus.error);
        return;
      }

      if (isWindowsProxy) {
        logStructured(
          'Применение системного прокси Windows',
          tag: 'Network',
          category: LogCategory.network,
          fields: {'proxy': '127.0.0.1:2080'},
        );
        await _setWindowsProxy(enabled: true, proxy: '127.0.0.1:2080');
        await _setWindowsSystemDns(enabled: true, waitForTun: false);
      } else if (isWindowsTun) {
        await _setWindowsSystemDns(enabled: true, waitForTun: true);
        logStructured(
          'Шлюз linkpc активен (Wintun TUN режим). Весь системный трафик защищен.',
          tag: 'TUN',
          category: LogCategory.network,
        );
      } else if (isMacProxy) {
        logStructured(
          'Применение системного прокси macOS',
          tag: 'Network',
          category: LogCategory.network,
          fields: {'proxy': '127.0.0.1:2080'},
        );
        await _setMacOsProxy(enabled: true, host: '127.0.0.1', port: 2080);
        await _setMacOsSystemDns(enabled: true);
      } else if (Platform.isLinux) {
        await _setLinuxSystemDns(enabled: true);
      }

      if (!isWindowsTun) {
        logStructured(
          'Шлюз linkpc активен. Трафик защищен и перенаправлен.',
          tag: 'Service',
          category: LogCategory.service,
        );
      }
      _setStatus(VpnStatus.connected);
      _startDesktopTelemetry(port: clashApiPort, secret: clashApiSecret);
    } catch (e) {
      logStructured(
        'Ошибка запуска процесса sing-box',
        level: LogLevel.error,
        tag: 'Core',
        category: LogCategory.core,
        fields: {'error': e.toString()},
      );
      _setStatus(VpnStatus.error);
    }
  }

  /// Stop VPN Tunnel
  static Future<void> stopTunnel({bool setErrorState = false}) async {
    if (!setErrorState) {
      _blockedProfile = null;
    }
    if (_currentStatus == VpnStatus.disconnected ||
        (_currentStatus == VpnStatus.error && setErrorState)) {
      return;
    }
    if (_currentStatus == VpnStatus.error && !setErrorState) {
      _setStatus(VpnStatus.disconnected);
      return;
    }

    _setStatus(VpnStatus.disconnecting);
    _stopDesktopTelemetry();
    logStructured(
      setErrorState
          ? 'Автоматическая остановка шлюза linkpc (подписка неактивна)...'
          : 'Остановка сетевого шлюза linkpc...',
      level: setErrorState ? LogLevel.warn : LogLevel.info,
      tag: 'Service',
      category: LogCategory.service,
    );

    if (_desktopProcess != null) {
      _desktopProcess!.kill();
      _desktopProcess = null;
    }

    if (Platform.isWindows) {
      await _setWindowsProxy(enabled: false);
      await _setWindowsSystemDns(enabled: false);
    } else if (Platform.isMacOS) {
      await _terminateMacOsSingBoxProcesses();
      await _setMacOsProxy(enabled: false);
      await _setMacOsSystemDns(enabled: false);
    } else if (Platform.isLinux) {
      await _setLinuxSystemDns(enabled: false);
    }

    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await _channel.invokeMethod('stop');
      } catch (_) {}
    }

    _setStatus(setErrorState ? VpnStatus.error : VpnStatus.disconnected);
    logStructured(
      setErrorState
          ? 'Шлюз остановлен из-за ограничения подписки. Сетевые настройки восстановлены.'
          : 'Шлюз отключен. Трафик возвращен в стандартный сетевой интерфейс.',
      level: setErrorState ? LogLevel.warn : LogLevel.info,
      tag: 'Service',
      category: LogCategory.service,
    );
  }

  /// Windows System Proxy Configuration via Registry and WinINet API
  static Future<void> _setWindowsProxy({required bool enabled, String proxy = '127.0.0.1:2080'}) async {
    try {
      if (enabled) {
        await Process.run('reg', [
          'add',
          r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
          '/v', 'ProxyEnable',
          '/t', 'REG_DWORD',
          '/d', '1',
          '/f'
        ]);
        await Process.run('reg', [
          'add',
          r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
          '/v', 'ProxyServer',
          '/t', 'REG_SZ',
          '/d', proxy,
          '/f'
        ]);
        await Process.run('reg', [
          'add',
          r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
          '/v', 'ProxyOverride',
          '/t', 'REG_SZ',
          '/d', r'<local>;localhost;127.*;10.*;172.16.*;192.168.*',
          '/f'
        ]);
      } else {
        await Process.run('reg', [
          'add',
          r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
          '/v', 'ProxyEnable',
          '/t', 'REG_DWORD',
          '/d', '0',
          '/f'
        ]);
      }

      // Notify Windows WinINet to immediately apply proxy to all open browsers and apps
      await Process.run('powershell', [
        '-WindowStyle', 'Hidden',
        '-Command',
        r'try { Add-Type -TypeDefinition "using System; using System.Runtime.InteropServices; public class WinINet { [DllImport(\"wininet.dll\")] public static extern bool InternetSetOption(IntPtr hInternet, int dwOption, IntPtr lpBuffer, int dwBufferLength); }"; [WinINet]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0); [WinINet]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0); } catch {}'
      ]);
    } catch (e) {
      logStructured(
        'Ошибка изменения настроек прокси Windows',
        level: LogLevel.error,
        tag: 'Network',
        category: LogCategory.network,
        fields: {'error': e.toString()},
      );
    }
  }

  /// macOS System Proxy Configuration
  static Future<void> _setMacOsProxy({required bool enabled, String host = '127.0.0.1', int port = 2080}) async {
    try {
      final netRes = await Process.run('networksetup', ['-listnetworkserviceorder']);
      final services = _parseMacNetworkServices(netRes.stdout.toString());

      for (final service in services) {
        if (enabled) {
          logStructured(
            'Настройка системного прокси macOS',
            tag: 'Network',
            category: LogCategory.network,
            fields: {'service': service, 'proxy': '$host:$port'},
          );
          await Process.run('networksetup', ['-setwebproxy', service, host, port.toString()]);
          await Process.run('networksetup', ['-setsecurewebproxy', service, host, port.toString()]);
          await Process.run('networksetup', ['-setsocksfirewallproxy', service, host, port.toString()]);
          await Process.run('networksetup', [
            '-setproxybypassdomains',
            service,
            'localhost',
            '127.0.0.1',
            '*.local',
            '169.254/16',
            '10.0.0.0/8',
            '172.16.0.0/12',
            '192.168.0.0/16',
          ]);
        } else {
          logStructured(
            'Отключение системного прокси macOS',
            tag: 'Network',
            category: LogCategory.network,
            fields: {'service': service},
          );
          await Process.run('networksetup', ['-setwebproxystate', service, 'off']);
          await Process.run('networksetup', ['-setsecurewebproxystate', service, 'off']);
          await Process.run('networksetup', ['-setsocksfirewallproxystate', service, 'off']);
          await Process.run('networksetup', ['-setproxybypassdomains', service, 'Empty']);
        }
      }
    } catch (e) {
      logStructured(
        'Ошибка изменения настроек прокси macOS',
        level: LogLevel.error,
        tag: 'Network',
        category: LogCategory.network,
        fields: {'error': e.toString()},
      );
    }
  }

  static const String systemDnsAddress = '8.8.8.8';
  static const String _legacyMacOsTunDnsAddress = '172.19.0.2';
  static const String _macOsDnsBackupFileName = 'linkpc_macos_dns_backup.json';
  static const String _windowsDnsBackupFileName = 'linkpc_windows_dns_backup.json';
  static const String _linuxDnsBackupFileName = 'linkpc_linux_dns_backup.json';

  static Future<File?> _resolveSupportBackupFile(String fileName) async {
    try {
      final supportDir = await getApplicationSupportDirectory();
      return File('${supportDir.path}${Platform.pathSeparator}$fileName');
    } catch (_) {
      return null;
    }
  }

  static Future<File?> _resolveMacOsDnsBackupFile() =>
      _resolveSupportBackupFile(_macOsDnsBackupFileName);

  static Future<File?> _resolveWindowsDnsBackupFile() =>
      _resolveSupportBackupFile(_windowsDnsBackupFileName);

  static Future<File?> _resolveLinuxDnsBackupFile() =>
      _resolveSupportBackupFile(_linuxDnsBackupFileName);

  static Future<void> _restoreStaleMacOsSystemDnsIfIdle() async {
    if (!Platform.isMacOS || _currentStatus != VpnStatus.disconnected) return;
    final backupFile = await _resolveMacOsDnsBackupFile();
    if (backupFile != null && backupFile.existsSync()) {
      await _setMacOsSystemDns(enabled: false);
    }
  }

  static Future<void> _restoreStaleWindowsSystemDnsIfIdle() async {
    if (!Platform.isWindows || _currentStatus != VpnStatus.disconnected) return;
    final backupFile = await _resolveWindowsDnsBackupFile();
    if (backupFile != null && backupFile.existsSync()) {
      await _setWindowsSystemDns(enabled: false);
    }
  }

  static Future<void> _restoreStaleLinuxSystemDnsIfIdle() async {
    if (!Platform.isLinux || _currentStatus != VpnStatus.disconnected) return;
    final backupFile = await _resolveLinuxDnsBackupFile();
    if (backupFile != null && backupFile.existsSync()) {
      await _setLinuxSystemDns(enabled: false);
    }
  }

  static Future<ProcessResult> _runMacOsNetworkSetup(List<String> args) async {
    final res = await Process.run('networksetup', args);
    if (res.exitCode == 0) return res;
    try {
      return await Process.run('sudo', ['-n', '/usr/sbin/networksetup', ...args]);
    } catch (_) {
      return res;
    }
  }

  static Future<void> _flushMacOsDnsCache() async {
    try {
      await Process.run('dscacheutil', ['-flushcache']);
    } catch (_) {}
    try {
      await Process.run('sudo', ['-n', '/usr/bin/killall', '-HUP', 'mDNSResponder']);
    } catch (_) {}
  }

  static List<String> parseMacOsDnsOutput(String output) {
    final trimmed = output.trim();
    if (trimmed.isEmpty || trimmed.toLowerCase().contains("aren't any")) {
      return const ['Empty'];
    }
    final servers = trimmed
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && line != _legacyMacOsTunDnsAddress)
        .toList();
    return servers.isEmpty ? const ['Empty'] : servers;
  }

  /// Overrides or restores macOS system DNS servers for active interfaces while the gateway runs.
  static Future<void> _setMacOsSystemDns({required bool enabled}) async {
    try {
      final netRes = await Process.run('networksetup', ['-listnetworkserviceorder']);
      final services = _parseMacNetworkServices(netRes.stdout.toString());
      final backupFile = await _resolveMacOsDnsBackupFile();

      if (enabled) {
        final backupExistedBefore = backupFile != null && backupFile.existsSync();
        final Map<String, List<String>> backup = {};
        if (backupExistedBefore) {
          try {
            final decoded = json.decode(await backupFile.readAsString());
            if (decoded is Map) {
              decoded.forEach((k, v) {
                if (v is List) {
                  backup[k.toString()] = v.map((e) => e.toString()).toList();
                }
              });
            }
          } catch (_) {}
        }

        for (final service in services) {
          if (!backup.containsKey(service)) {
            final cur = await Process.run('networksetup', ['-getdnsservers', service]);
            backup[service] = parseMacOsDnsOutput(cur.stdout.toString());
          }
        }

        if (backupFile != null) {
          try {
            if (!backupFile.parent.existsSync()) {
              await backupFile.parent.create(recursive: true);
            }
            await backupFile.writeAsString(json.encode(backup));
          } catch (_) {}
        }

        bool anyUpdated = false;
        for (final service in services) {
          final res = await _runMacOsNetworkSetup(
            ['-setdnsservers', service, systemDnsAddress],
          );
          if (res.exitCode == 0) {
            anyUpdated = true;
          } else {
            logStructured(
              'Не удалось заменить системный DNS macOS на $systemDnsAddress',
              level: LogLevel.warn,
              tag: 'Network',
              category: LogCategory.network,
              fields: {'service': service, 'stderr': res.stderr.toString().trim()},
            );
          }
        }
        if (anyUpdated) {
          await _flushMacOsDnsCache();
          logStructured(
            'Системный DNS macOS заменен на $systemDnsAddress',
            tag: 'Network',
            category: LogCategory.network,
            fields: {'dns': systemDnsAddress, 'services': services.join(', ')},
          );
        } else if (!backupExistedBefore && backupFile != null && backupFile.existsSync()) {
          try {
            await backupFile.delete();
          } catch (_) {}
        }
      } else {
        final Map<String, List<String>> backup = {};
        final hasBackup = backupFile != null && backupFile.existsSync();
        if (hasBackup) {
          try {
            final decoded = json.decode(await backupFile.readAsString());
            if (decoded is Map) {
              decoded.forEach((k, v) {
                if (v is List) {
                  backup[k.toString()] = v.map((e) => e.toString()).toList();
                }
              });
            }
          } catch (_) {}
        }

        bool anyRestored = false;
        for (final entry in backup.entries) {
          final dnsArgs = entry.value.isEmpty ? const ['Empty'] : entry.value;
          final res = await _runMacOsNetworkSetup(['-setdnsservers', entry.key, ...dnsArgs]);
          if (res.exitCode == 0) {
            anyRestored = true;
          }
        }

        for (final service in services) {
          if (backup.containsKey(service)) continue;
          final cur = await Process.run('networksetup', ['-getdnsservers', service]);
          if (cur.stdout.toString().contains(_legacyMacOsTunDnsAddress)) {
            final res = await _runMacOsNetworkSetup(['-setdnsservers', service, 'Empty']);
            if (res.exitCode == 0) {
              anyRestored = true;
            }
          }
        }

        if (hasBackup) {
          try {
            await backupFile.delete();
          } catch (_) {}
        }

        if (anyRestored) {
          await _flushMacOsDnsCache();
          logStructured(
            'Системный DNS macOS восстановлен',
            tag: 'Network',
            category: LogCategory.network,
          );
        }
      }
    } catch (e) {
      logStructured(
        'Ошибка изменения системного DNS macOS',
        level: LogLevel.warn,
        tag: 'Network',
        category: LogCategory.network,
        fields: {'error': e.toString()},
      );
    }
  }

  /// Builds a PowerShell 5.1+ script that backs up Windows physical adapter DNS settings
  /// and replaces active adapters' DNS with `$env:LINKPC_TARGET_DNS` (8.8.8.8).
  static String buildWindowsSetSystemDnsScript() {
    return r'''
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$backupPath = $env:LINKPC_DNS_BACKUP_PATH
$targetDns = if ($env:LINKPC_TARGET_DNS) { $env:LINKPC_TARGET_DNS } else { '8.8.8.8' }
$waitForTun = $env:LINKPC_WAIT_FOR_TUN -eq '1'
if ($waitForTun) {
  for ($i = 0; $i -lt 8; $i++) {
    $hasTun = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
      $_.Status -eq 'Up' -and ($_.InterfaceDescription -match 'Wintun|WireGuard|sing-box|TAP-Windows' -or $_.Name -match '^(tun|utun|sing-tun|wintun)\d*$')
    }).Count -gt 0
    if ($hasTun) { break }
    Start-Sleep -Milliseconds 250
  }
}
$backupExistedBefore = $backupPath -and (Test-Path -LiteralPath $backupPath)
$backup = @{}
if ($backupExistedBefore) {
  try {
    $rawJson = [System.IO.File]::ReadAllText($backupPath, [System.Text.Encoding]::UTF8)
    if ($rawJson.Trim()) {
      $raw = $rawJson | ConvertFrom-Json
      foreach ($prop in $raw.PSObject.Properties) {
        $entry = $prop.Value
        $servers = @()
        if ($entry -and $null -ne $entry.servers) {
          $servers = @($entry.servers | ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ -and $_ -ne '172.19.0.2' })
        }
        $backup[$prop.Name] = @{
          alias = if ($entry -and $entry.alias) { $entry.alias.ToString() } else { '' }
          servers = $servers
        }
      }
    }
  } catch {}
}
$adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -and $_.Name -notmatch 'Loopback' })
foreach ($a in $adapters) {
  $isTun = ($a.InterfaceDescription -match 'Wintun|WireGuard|sing-box|TAP-Windows') -or ($a.Name -match '^(tun|utun|sing-tun|wintun)\d*$')
  $guid = if ($a.InterfaceGuid) { $a.InterfaceGuid.ToString() } else { '' }
  if (-not $isTun -and $guid -and -not $backup.ContainsKey($guid)) {
    $staticServers = @()
    try {
      $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$guid"
      if (Test-Path -LiteralPath $regPath) {
        $regProps = Get-ItemProperty -LiteralPath $regPath -Name NameServer -ErrorAction SilentlyContinue
        $nsVal = if ($regProps -and $regProps.NameServer) { $regProps.NameServer.ToString().Trim() } else { '' }
        if ($nsVal) {
          $staticServers = @($nsVal -split '[,\s]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -ne '172.19.0.2' })
        }
      }
    } catch {}
    $backup[$guid] = @{
      alias = $a.Name
      servers = @($staticServers)
    }
  }
}
if ($backupPath -and $backup.Count -gt 0) {
  try {
    $parent = Split-Path -Parent $backupPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
      New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($backupPath, ($backup | ConvertTo-Json -Depth 4 -Compress), $utf8NoBom)
  } catch {}
}
$updated = 0
$applied = @()
$errors = @()
foreach ($a in $adapters) {
  try {
    Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses @($targetDns) -ErrorAction Stop
    $updated++
    $applied += $a.Name
  } catch {
    $errors += "$($a.Name): $($_.Exception.Message)"
  }
}
if ($updated -gt 0) {
  Clear-DnsClientCache -ErrorAction SilentlyContinue
} elseif (-not $backupExistedBefore -and $backupPath -and (Test-Path -LiteralPath $backupPath)) {
  Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
}
@{ updated = $updated; adapters = @($applied); errors = @($errors) } | ConvertTo-Json -Depth 3 -Compress
''';
  }

  /// Builds a PowerShell 5.1+ script that restores backed-up Windows adapter DNS settings.
  static String buildWindowsRestoreSystemDnsScript() {
    return r'''
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$backupPath = $env:LINKPC_DNS_BACKUP_PATH
if (-not $backupPath -or -not (Test-Path -LiteralPath $backupPath)) {
  @{ restored = 0; errors = @() } | ConvertTo-Json -Depth 3 -Compress
  exit 0
}
$restored = 0
$errors = @()
try {
  $rawJson = [System.IO.File]::ReadAllText($backupPath, [System.Text.Encoding]::UTF8)
  if ($rawJson.Trim()) {
    $raw = $rawJson | ConvertFrom-Json
    $allAdapters = @(Get-NetAdapter -ErrorAction SilentlyContinue)
    foreach ($prop in $raw.PSObject.Properties) {
      $guid = $prop.Name
      $entry = $prop.Value
      $alias = if ($entry -and $entry.alias) { $entry.alias.ToString() } else { '' }
      $adapter = $allAdapters | Where-Object { $_.InterfaceGuid.ToString() -eq $guid } | Select-Object -First 1
      if (-not $adapter -and $alias) {
        $adapter = $allAdapters | Where-Object { $_.Name -eq $alias } | Select-Object -First 1
      }
      if ($adapter) {
        $servers = @()
        if ($entry -and $null -ne $entry.servers) {
          $servers = @($entry.servers | ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ })
        }
        try {
          if ($servers.Count -eq 0) {
            Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ResetServerAddresses -ErrorAction Stop
          } else {
            Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $servers -ErrorAction Stop
          }
          $restored++
        } catch {
          $errors += "$($adapter.Name): $($_.Exception.Message)"
        }
      }
    }
  }
} catch {
  $errors += $_.Exception.Message
}
Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
if ($restored -gt 0) {
  Clear-DnsClientCache -ErrorAction SilentlyContinue
}
@{ restored = $restored; errors = @($errors) } | ConvertTo-Json -Depth 3 -Compress
''';
  }

  static Map<String, dynamic>? _parseLastJsonObject(String stdout) {
    final lines = stdout
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.startsWith('{') && l.endsWith('}'))
        .toList();
    if (lines.isEmpty) return null;
    try {
      final decoded = json.decode(lines.last);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// Overrides or restores Windows system DNS servers across active adapters.
  static Future<void> _setWindowsSystemDns({
    required bool enabled,
    bool waitForTun = false,
  }) async {
    try {
      final backupFile = await _resolveWindowsDnsBackupFile();
      if (backupFile == null) return;

      if (enabled) {
        try {
          await _windowsChannel.invokeMethod('setDnsBackupPath', backupFile.path);
        } catch (_) {}
      }

      final script = enabled
          ? buildWindowsSetSystemDnsScript()
          : buildWindowsRestoreSystemDnsScript();

      final env = <String, String>{
        'LINKPC_DNS_BACKUP_PATH': backupFile.path,
        if (enabled) 'LINKPC_TARGET_DNS': systemDnsAddress,
        if (enabled) 'LINKPC_WAIT_FOR_TUN': waitForTun ? '1' : '0',
      };

      final res = await Process.run(
        'powershell',
        [
          '-NoProfile',
          '-NonInteractive',
          '-WindowStyle',
          'Hidden',
          '-ExecutionPolicy',
          'Bypass',
          '-Command',
          script,
        ],
        environment: env,
        includeParentEnvironment: true,
      ).timeout(const Duration(seconds: 12));

      final payload = _parseLastJsonObject(res.stdout.toString());
      if (enabled) {
        final updated = (payload?['updated'] as num?)?.toInt() ?? 0;
        final adapters = (payload?['adapters'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .toList() ??
            const <String>[];
        final errors = (payload?['errors'] as List<dynamic>?)
                ?.map((e) => e.toString())
                .toList() ??
            const <String>[];
        if (updated > 0) {
          logStructured(
            'Системный DNS Windows заменен на $systemDnsAddress',
            tag: 'Network',
            category: LogCategory.network,
            fields: {'dns': systemDnsAddress, 'adapters': adapters.join(', ')},
          );
        } else {
          logStructured(
            'Не удалось заменить системный DNS Windows на $systemDnsAddress',
            level: LogLevel.warn,
            tag: 'Network',
            category: LogCategory.network,
            fields: {
              if (errors.isNotEmpty) 'errors': errors.join('; '),
              if (res.stderr.toString().trim().isNotEmpty)
                'stderr': res.stderr.toString().trim(),
            },
          );
        }
      } else {
        final restored = (payload?['restored'] as num?)?.toInt() ?? 0;
        if (restored > 0) {
          logStructured(
            'Системный DNS Windows восстановлен',
            tag: 'Network',
            category: LogCategory.network,
          );
        }
      }
    } catch (e) {
      logStructured(
        'Ошибка изменения системного DNS Windows',
        level: LogLevel.warn,
        tag: 'Network',
        category: LogCategory.network,
        fields: {'error': e.toString()},
      );
    }
  }

  static Future<String?> _getNmcliField(String uuid, String field) async {
    final res = await Process.run(
      'nmcli',
      ['-g', field, 'connection', 'show', uuid],
    ).timeout(const Duration(seconds: 5));
    if (res.exitCode != 0) return null;
    return res.stdout.toString().trim();
  }

  /// Best-effort override/restore of Linux system DNS via NetworkManager (`nmcli`).
  static Future<void> _setLinuxSystemDns({required bool enabled}) async {
    try {
      final backupFile = await _resolveLinuxDnsBackupFile();
      if (backupFile == null) return;

      if (enabled) {
        final listRes = await Process.run(
          'nmcli',
          ['-t', '-f', 'UUID,TYPE,DEVICE', 'connection', 'show', '--active'],
        ).timeout(const Duration(seconds: 5));
        if (listRes.exitCode != 0) return;

        final backupExistedBefore = backupFile.existsSync();
        final Map<String, Map<String, String>> backup = {};
        if (backupExistedBefore) {
          try {
            final decoded = json.decode(await backupFile.readAsString());
            if (decoded is Map) {
              decoded.forEach((k, v) {
                if (v is Map) {
                  backup[k.toString()] = v.map(
                    (ek, ev) => MapEntry(ek.toString(), ev.toString()),
                  );
                }
              });
            }
          } catch (_) {}
        }

        final targets = <({String uuid, String device})>[];
        for (final line in listRes.stdout.toString().split('\n')) {
          final parts = line.trim().split(':');
          if (parts.length < 3) continue;
          final uuid = parts[0].trim();
          final type = parts[1].trim();
          final device = parts[2].trim();
          if (uuid.isEmpty || device.isEmpty) continue;
          if (type != '802-11-wireless' && type != '802-3-ethernet') continue;
          targets.add((uuid: uuid, device: device));
          if (!backup.containsKey(uuid)) {
            final curDns = await _getNmcliField(uuid, 'ipv4.dns') ?? '';
            final curIgnore =
                await _getNmcliField(uuid, 'ipv4.ignore-auto-dns') ?? 'no';
            backup[uuid] = {
              'device': device,
              'dns': curDns,
              'ignoreAutoDns': curIgnore.isEmpty ? 'no' : curIgnore,
            };
          }
        }
        if (targets.isEmpty) return;

        if (!backupFile.parent.existsSync()) {
          await backupFile.parent.create(recursive: true);
        }
        await backupFile.writeAsString(json.encode(backup));

        final updatedDevices = <String>[];
        for (final target in targets) {
          final modRes = await Process.run(
            'nmcli',
            [
              'connection',
              'modify',
              target.uuid,
              'ipv4.dns',
              systemDnsAddress,
              'ipv4.ignore-auto-dns',
              'yes',
            ],
          ).timeout(const Duration(seconds: 5));
          if (modRes.exitCode == 0) {
            await Process.run(
              'nmcli',
              ['device', 'reapply', target.device],
            ).timeout(const Duration(seconds: 5));
            updatedDevices.add(target.device);
          }
        }

        if (updatedDevices.isNotEmpty) {
          logStructured(
            'Системный DNS Linux заменен на $systemDnsAddress',
            tag: 'Network',
            category: LogCategory.network,
            fields: {'dns': systemDnsAddress, 'devices': updatedDevices.join(', ')},
          );
        } else if (!backupExistedBefore && backupFile.existsSync()) {
          try {
            await backupFile.delete();
          } catch (_) {}
        }
      } else {
        if (!backupFile.existsSync()) return;
        final decoded = json.decode(await backupFile.readAsString());
        bool anyRestored = false;
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            final uuid = entry.key.toString();
            final data = entry.value is Map ? entry.value as Map : const {};
            final prevDns = data['dns']?.toString() ?? '';
            final prevIgnore = data['ignoreAutoDns']?.toString() ?? 'no';
            final device = data['device']?.toString() ?? '';
            final modRes = await Process.run(
              'nmcli',
              [
                'connection',
                'modify',
                uuid,
                'ipv4.dns',
                prevDns,
                'ipv4.ignore-auto-dns',
                prevIgnore.isEmpty ? 'no' : prevIgnore,
              ],
            ).timeout(const Duration(seconds: 5));
            if (modRes.exitCode == 0) {
              anyRestored = true;
              if (device.isNotEmpty) {
                await Process.run(
                  'nmcli',
                  ['device', 'reapply', device],
                ).timeout(const Duration(seconds: 5));
              }
            }
          }
        }
        try {
          await backupFile.delete();
        } catch (_) {}
        if (anyRestored) {
          logStructured(
            'Системный DNS Linux восстановлен',
            tag: 'Network',
            category: LogCategory.network,
          );
        }
      }
    } catch (e) {
      logStructured(
        'Не удалось изменить системный DNS Linux',
        level: LogLevel.warn,
        tag: 'Network',
        category: LogCategory.network,
        fields: {'error': e.toString()},
      );
    }
  }

  static List<String> _parseMacNetworkServices(String output) {
    final services = <String>[];
    final lines = output.split('\n');
    final regex = RegExp(r'^\(\d+\)\s+(.+?)(?:\s+\(Hardware Port:.*)?$');
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.startsWith('*')) continue;
      final match = regex.firstMatch(trimmed);
      if (match != null) {
        final name = match.group(1)?.trim();
        if (name != null && name.isNotEmpty && !services.contains(name)) {
          services.add(name);
        }
      }
    }

    final physical = services.where((s) {
      final l = s.toLowerCase();
      return l.contains('wi-fi') || l.contains('ethernet') || l.contains('lan') || l.contains('usb');
    }).toList();

    return physical.isNotEmpty ? physical : (services.isNotEmpty ? services : ['Wi-Fi', 'Ethernet']);
  }

  static void _startDesktopTelemetry({int? port, String? secret}) {
    if (Platform.isAndroid || Platform.isIOS) return;
    _stopDesktopTelemetry();

    final sessionId = ++_desktopTelemetrySessionId;
    _desktopLastRawUpSpeed = 0;
    _desktopLastRawDownSpeed = 0;
    _desktopLastTotalUp = 0;
    _desktopLastTotalDown = 0;

    // Keep session duration clock moving smoothly even when traffic is idle
    _desktopDurationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_currentStatus != VpnStatus.connected || _desktopTelemetrySessionId != sessionId) return;
      final duration = _connectedTimestamp != null
          ? DateTime.now().difference(_connectedTimestamp!)
          : Duration.zero;
      _currentTraffic = _currentTraffic.copyWith(sessionDuration: duration);
      _trafficController.add(_currentTraffic);
      _syncDesktopTray();
    });

    if (port == null || port <= 0) return;

    final headers = <String, dynamic>{
      if (secret != null && secret.isNotEmpty) 'Authorization': 'Bearer $secret',
    };

    _connectDesktopWebSocket(
      url: 'ws://127.0.0.1:$port/traffic',
      headers: headers,
      sessionId: sessionId,
      onAssign: (ws) => _desktopTrafficWs = ws,
      onMessage: (data) {
        final up = (data['up'] as num?)?.toInt() ?? 0;
        final down = (data['down'] as num?)?.toInt() ?? 0;
        _desktopLastRawUpSpeed = up;
        _desktopLastRawDownSpeed = down;
        _processTrafficSample(
          rawUpSpeed: up,
          rawDownSpeed: down,
          totalUp: _desktopLastTotalUp,
          totalDown: _desktopLastTotalDown,
        );
      },
    );

    _connectDesktopWebSocket(
      url: 'ws://127.0.0.1:$port/connections',
      headers: headers,
      sessionId: sessionId,
      onAssign: (ws) => _desktopConnectionsWs = ws,
      onMessage: (data) {
        final totalUp = (data['uploadTotal'] as num?)?.toInt() ?? _desktopLastTotalUp;
        final totalDown = (data['downloadTotal'] as num?)?.toInt() ?? _desktopLastTotalDown;
        _desktopLastTotalUp = totalUp;
        _desktopLastTotalDown = totalDown;
        _processTrafficSample(
          rawUpSpeed: _desktopLastRawUpSpeed,
          rawDownSpeed: _desktopLastRawDownSpeed,
          totalUp: totalUp,
          totalDown: totalDown,
        );
      },
    );
  }

  static Future<void> _connectDesktopWebSocket({
    required String url,
    required Map<String, dynamic> headers,
    required int sessionId,
    required void Function(WebSocket ws) onAssign,
    required void Function(Map<String, dynamic> data) onMessage,
  }) async {
    for (int attempt = 0; attempt < 6; attempt++) {
      if (_currentStatus != VpnStatus.connected || _desktopTelemetrySessionId != sessionId) {
        return;
      }
      try {
        final ws = await WebSocket.connect(url, headers: headers).timeout(const Duration(seconds: 3));
        if (_currentStatus != VpnStatus.connected || _desktopTelemetrySessionId != sessionId) {
          await ws.close();
          return;
        }
        onAssign(ws);
        ws.listen(
          (raw) {
            if (_currentStatus != VpnStatus.connected || _desktopTelemetrySessionId != sessionId) {
              return;
            }
            if (raw is String && raw.isNotEmpty) {
              try {
                final decoded = json.decode(raw);
                if (decoded is Map<String, dynamic>) {
                  onMessage(decoded);
                }
              } catch (_) {}
            }
          },
          onError: (_) {},
          onDone: () {},
          cancelOnError: true,
        );
        return;
      } catch (_) {
        await Future.delayed(const Duration(milliseconds: 300));
      }
    }
  }

  static void _stopDesktopTelemetry() {
    _desktopTelemetrySessionId++;
    _desktopDurationTimer?.cancel();
    _desktopDurationTimer = null;
    try {
      _desktopTrafficWs?.close();
    } catch (_) {}
    _desktopTrafficWs = null;
    try {
      _desktopConnectionsWs?.close();
    } catch (_) {}
    _desktopConnectionsWs = null;
    _desktopLastRawUpSpeed = 0;
    _desktopLastRawDownSpeed = 0;
    _desktopLastTotalUp = 0;
    _desktopLastTotalDown = 0;
  }
}
