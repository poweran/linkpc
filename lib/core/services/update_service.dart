import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import '../constants/app_constants.dart';
import '../models/log_entry.dart';
import '../models/vpn_state.dart';
import 'storage_service.dart';
import 'vpn_service.dart';

enum UpdateStatus {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  readyToInstall,
  installing,
  permissionRequired,
  error,
}

class AppReleaseInfo {
  final String version;
  final String tagName;
  final String name;
  final String releaseNotes;
  final String htmlUrl;
  final String assetName;
  final String downloadUrl;
  final int assetSizeBytes;
  final DateTime? publishedAt;

  const AppReleaseInfo({
    required this.version,
    required this.tagName,
    required this.name,
    required this.releaseNotes,
    required this.htmlUrl,
    required this.assetName,
    required this.downloadUrl,
    required this.assetSizeBytes,
    this.publishedAt,
  });

  String get displayVersion =>
      version.startsWith('v') ? version : 'v$version';
}

class UpdateState {
  final UpdateStatus status;
  final String currentVersion;
  final AppReleaseInfo? availableRelease;
  final double progress;
  final int downloadedBytes;
  final int totalBytes;
  final String? downloadedFilePath;
  final String? message;
  final String? errorMessage;

  const UpdateState({
    required this.status,
    required this.currentVersion,
    this.availableRelease,
    this.progress = 0.0,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.downloadedFilePath,
    this.message,
    this.errorMessage,
  });

  bool get hasUpdate => availableRelease != null;

  bool get isBusy =>
      status == UpdateStatus.checking ||
      status == UpdateStatus.downloading ||
      status == UpdateStatus.installing;

  UpdateState copyWith({
    UpdateStatus? status,
    String? currentVersion,
    AppReleaseInfo? availableRelease,
    bool clearRelease = false,
    double? progress,
    int? downloadedBytes,
    int? totalBytes,
    String? downloadedFilePath,
    bool clearDownloadedFile = false,
    String? message,
    bool clearMessage = false,
    String? errorMessage,
    bool clearError = false,
  }) {
    return UpdateState(
      status: status ?? this.status,
      currentVersion: currentVersion ?? this.currentVersion,
      availableRelease:
          clearRelease ? null : (availableRelease ?? this.availableRelease),
      progress: progress ?? this.progress,
      downloadedBytes: downloadedBytes ?? this.downloadedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      downloadedFilePath: clearDownloadedFile
          ? null
          : (downloadedFilePath ?? this.downloadedFilePath),
      message: clearMessage ? null : (message ?? this.message),
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }
}

class UpdateService {
  static const MethodChannel _channel =
      MethodChannel(AppConstants.updateChannel);

  static const Duration _periodicCheckInterval = Duration(hours: 4);
  static const Duration _minAutoResumeInterval = Duration(hours: 4);

  static final StreamController<UpdateState> _stateController =
      StreamController<UpdateState>.broadcast();

  static UpdateState _state = UpdateState(
    status: UpdateStatus.idle,
    currentVersion: AppConstants.appVersion,
  );

  static Timer? _periodicTimer;
  static Timer? _startupTimer;
  static bool _initialized = false;
  static bool _isChecking = false;
  static bool _isDownloading = false;
  static bool _isInstalling = false;
  static bool _restoreTunnelAfterInstallCancel = false;
  static bool _awaitingFallbackInstallResume = false;

  static UpdateState get state => _state;
  static Stream<UpdateState> get stateStream => _stateController.stream;

  static void _emit(UpdateState next) {
    _state = next;
    if (!_stateController.isClosed) {
      _stateController.add(next);
    }
  }

  /// Initializes periodic background update checks and cleans stale temp files.
  static void init() {
    if (_initialized) return;
    _initialized = true;

    if (Platform.isAndroid) {
      _channel.setMethodCallHandler(_handleNativeUpdateCall);
    }

    _cleanupOldTempUpdates();

    _startupTimer?.cancel();
    _startupTimer = Timer(const Duration(seconds: 2), () {
      if (StorageService.getAutoUpdate()) {
        checkForUpdates();
      }
    });

    _periodicTimer?.cancel();
    _periodicTimer = Timer.periodic(_periodicCheckInterval, (_) {
      if (StorageService.getAutoUpdate()) {
        checkForUpdates();
      }
    });
  }

  static Future<dynamic> _handleNativeUpdateCall(MethodCall call) async {
    if (call.method != 'onInstallResult') return null;
    final args = call.arguments as Map?;
    if (args == null) return null;

    final status = (args['status'] as num?)?.toInt() ?? 1;
    final message = args['message']?.toString();

    if (status == 0) {
      _restoreTunnelAfterInstallCancel = false;
      _awaitingFallbackInstallResume = false;
      return null;
    }

    if (status == 3) {
      // PackageInstaller.STATUS_FAILURE_ABORTED
      _emit(
        _state.copyWith(
          status: UpdateStatus.readyToInstall,
          message: 'Установка отменена. Нажмите УСТАНОВИТЬ для повтора',
          clearError: true,
        ),
      );
      await _restoreTunnelIfNeeded('установка отменена');
      return null;
    }

    final shouldPurge = message != null &&
        (message.contains('DOWNGRADE') ||
            message.contains('INVALID') ||
            message.contains('CONFLICT'));
    if (shouldPurge) {
      final path = _state.downloadedFilePath;
      if (path != null) {
        try {
          final f = File(path);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }

    _emit(
      _state.copyWith(
        status: UpdateStatus.error,
        clearDownloadedFile: shouldPurge,
        errorMessage: message != null && message.isNotEmpty
            ? 'Ошибка установки ($status): $message'
            : 'Не удалось установить обновление (код $status)',
        message: 'Ошибка установки обновления',
      ),
    );
    await _restoreTunnelIfNeeded('ошибка установки (код $status)');
    return null;
  }

  /// Called when application returns to foreground.
  static Future<void> onAppResumed() async {
    if (Platform.isAndroid && _awaitingFallbackInstallResume) {
      _awaitingFallbackInstallResume = false;
      await _restoreTunnelIfNeeded('возврат из установщика');
    }

    if (Platform.isAndroid &&
        _state.status == UpdateStatus.permissionRequired &&
        _state.downloadedFilePath != null) {
      final granted = await canRequestPackageInstalls();
      if (granted) {
        await installDownloadedUpdate();
        return;
      }
    }

    if (!StorageService.getAutoUpdate()) return;
    if (_state.isBusy) return;

    final lastCheck = StorageService.getLastUpdateCheck();
    if (lastCheck == null ||
        DateTime.now().difference(lastCheck) >= _minAutoResumeInterval) {
      await checkForUpdates();
    }
  }

  /// Parses semantic version like "v1.0.85", "1.0.86+86", "v1.0.86-android" into [1, 0, 86].
  static List<int>? parseVersion(String raw) {
    var cleaned = raw.trim();
    if (cleaned.isEmpty) return null;
    if (cleaned.startsWith('v') || cleaned.startsWith('V')) {
      cleaned = cleaned.substring(1);
    }
    final plusIdx = cleaned.indexOf('+');
    if (plusIdx >= 0) {
      cleaned = cleaned.substring(0, plusIdx);
    }
    final dashIdx = cleaned.indexOf('-');
    if (dashIdx >= 0) {
      cleaned = cleaned.substring(0, dashIdx);
    }

    final parts = cleaned.split('.');
    if (parts.isEmpty || parts.length > 4) return null;

    final nums = <int>[];
    for (final p in parts) {
      final n = int.tryParse(p.trim());
      if (n == null || n < 0) return null;
      nums.add(n);
    }
    while (nums.length < 3) {
      nums.add(0);
    }
    return nums.take(3).toList(growable: false);
  }

  /// Normalizes version string without leading 'v' or suffixes.
  static String normalizeVersion(String raw) {
    final parsed = parseVersion(raw);
    if (parsed == null) {
      return raw.trim().replaceFirst(RegExp(r'^[vV]'), '');
    }
    return '${parsed[0]}.${parsed[1]}.${parsed[2]}';
  }

  /// Compares two semantic version strings. Returns >0 if [a] > [b], 0 if equal, <0 if [a] < [b].
  static int compareVersions(String a, String b) {
    final pa = parseVersion(a);
    final pb = parseVersion(b);
    if (pa == null || pb == null) {
      return a.compareTo(b);
    }
    for (int i = 0; i < 3; i++) {
      if (pa[i] != pb[i]) {
        return pa[i].compareTo(pb[i]);
      }
    }
    return 0;
  }

  static bool isNewerVersion(String candidate, String current) {
    return compareVersions(candidate, current) > 0;
  }

  static String currentPlatformKey() {
    if (Platform.isAndroid) return 'android';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isLinux) return 'linux';
    if (Platform.isIOS) return 'ios';
    return 'unknown';
  }

  static List<String> preferredAssetNamesForPlatform(String platform) {
    switch (platform) {
      case 'android':
        return const ['linkpc-android.apk', 'linkpc-android-arm64.apk'];
      case 'windows':
        return const ['linkpc-windows-x64.zip'];
      case 'macos':
        return const ['linkpc-macos.zip'];
      case 'linux':
        return const ['linkpc-linux-x64.tar.gz'];
      case 'ios':
        return const ['linkpc-ios.ipa'];
      default:
        return const [];
    }
  }

  /// Selects the best matching release asset for [platform] from GitHub release assets JSON.
  static Map<String, dynamic>? selectAssetForPlatform(
    List<dynamic> assets, {
    String? platform,
  }) {
    final target = platform ?? currentPlatformKey();
    final preferredNames = preferredAssetNamesForPlatform(target);

    final validAssets = assets
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .where((a) {
          final name = a['name']?.toString() ?? '';
          final url = a['browser_download_url']?.toString() ?? '';
          return name.isNotEmpty && url.isNotEmpty;
        })
        .toList();

    for (final exact in preferredNames) {
      for (final asset in validAssets) {
        if (asset['name']?.toString().toLowerCase() == exact.toLowerCase()) {
          return asset;
        }
      }
    }

    for (final asset in validAssets) {
      final name = asset['name']!.toString().toLowerCase();
      switch (target) {
        case 'android':
          if (name.endsWith('.apk')) return asset;
          break;
        case 'windows':
          if (name.endsWith('.zip') &&
              (name.contains('windows') || name.contains('win'))) {
            return asset;
          }
          break;
        case 'macos':
          if (name.endsWith('.zip') &&
              (name.contains('macos') || name.contains('darwin'))) {
            return asset;
          }
          break;
        case 'linux':
          if (name.endsWith('.tar.gz') && name.contains('linux')) {
            return asset;
          }
          break;
        case 'ios':
          if (name.endsWith('.ipa')) return asset;
          break;
      }
    }

    return null;
  }

  /// Finds the newest compatible release from GitHub Releases API JSON list.
  static AppReleaseInfo? findLatestCompatibleRelease(
    List<dynamic> releasesJson, {
    required String currentVersion,
    String? platform,
  }) {
    AppReleaseInfo? best;

    for (final item in releasesJson) {
      if (item is! Map) continue;
      final map = Map<String, dynamic>.from(item);
      if (map['draft'] == true || map['prerelease'] == true) continue;

      final tagName = map['tag_name']?.toString().trim() ?? '';
      if (tagName.isEmpty || parseVersion(tagName) == null) continue;
      if (!isNewerVersion(tagName, currentVersion)) continue;

      final assets = map['assets'] as List<dynamic>? ?? const [];
      final matchedAsset = selectAssetForPlatform(assets, platform: platform);
      if (matchedAsset == null) continue;

      final normalizedVer = normalizeVersion(tagName);
      if (best != null && !isNewerVersion(normalizedVer, best.version)) {
        continue;
      }

      DateTime? publishedAt;
      final pubStr = map['published_at']?.toString();
      if (pubStr != null && pubStr.isNotEmpty) {
        publishedAt = DateTime.tryParse(pubStr);
      }

      best = AppReleaseInfo(
        version: normalizedVer,
        tagName: tagName,
        name: map['name']?.toString().trim().isNotEmpty == true
            ? map['name'].toString().trim()
            : 'Release $tagName',
        releaseNotes: map['body']?.toString().trim() ?? '',
        htmlUrl: map['html_url']?.toString() ??
            AppConstants.githubLatestReleaseUrl,
        assetName: matchedAsset['name'].toString(),
        downloadUrl: matchedAsset['browser_download_url'].toString(),
        assetSizeBytes: (matchedAsset['size'] as num?)?.toInt() ?? 0,
        publishedAt: publishedAt,
      );
    }

    return best;
  }

  /// Checks GitHub for a newer release and automatically downloads/installs if auto-update is enabled.
  static Future<AppReleaseInfo?> checkForUpdates({
    bool manual = false,
  }) async {
    if (_isChecking || _isDownloading || _isInstalling) {
      return _state.availableRelease;
    }

    _isChecking = true;
    _emit(
      _state.copyWith(
        status: UpdateStatus.checking,
        message: 'Проверка обновлений на GitHub...',
        clearError: true,
      ),
    );

    try {
      final release = await _fetchLatestCompatibleRelease();
      await StorageService.setLastUpdateCheck(DateTime.now());

      if (release == null) {
        _emit(
          _state.copyWith(
            status: manual ? UpdateStatus.upToDate : UpdateStatus.idle,
            clearRelease: true,
            progress: 0.0,
            downloadedBytes: 0,
            totalBytes: 0,
            clearDownloadedFile: true,
            message: manual
                ? 'Установлена актуальная версия ${AppConstants.displayVersion}'
                : null,
            clearMessage: !manual,
            clearError: true,
          ),
        );
        return null;
      }

      VpnService.logStructured(
        'Найдена новая версия приложения на GitHub',
        tag: 'Update',
        category: LogCategory.system,
        fields: {
          'current': AppConstants.appVersion,
          'available': release.version,
          'asset': release.assetName,
        },
      );

      _emit(
        _state.copyWith(
          status: UpdateStatus.available,
          availableRelease: release,
          progress: 0.0,
          downloadedBytes: 0,
          totalBytes: release.assetSizeBytes,
          message: 'Доступно обновление ${release.displayVersion}',
          clearError: true,
        ),
      );

      final autoUpdate = StorageService.getAutoUpdate();
      if (autoUpdate && !Platform.isIOS) {
        await downloadAndInstall(
          autoInstall: true,
          installIfAlreadyDownloaded: false,
        );
      }

      return release;
    } catch (e) {
      VpnService.logStructured(
        'Не удалось проверить обновления GitHub',
        level: manual ? LogLevel.warn : LogLevel.info,
        tag: 'Update',
        category: LogCategory.system,
        fields: {'error': e.toString()},
      );

      _emit(
        _state.copyWith(
          status: manual ? UpdateStatus.error : UpdateStatus.idle,
          errorMessage: manual ? 'Ошибка проверки обновлений: $e' : null,
          clearError: !manual,
          clearMessage: !manual,
        ),
      );
      return null;
    } finally {
      _isChecking = false;
    }
  }

  static HttpClient _createUpdateHttpClient({
    Duration connectionTimeout = const Duration(seconds: 10),
  }) {
    final client = HttpClient()..connectionTimeout = connectionTimeout;
    if ((Platform.isMacOS || Platform.isWindows || Platform.isLinux) &&
        VpnService.status.isConnected &&
        StorageService.getDesktopMode() == AppConstants.desktopModeProxy) {
      client.findProxy = (uri) => 'PROXY 127.0.0.1:2080; DIRECT';
    }
    return client;
  }

  static Future<AppReleaseInfo?> _fetchLatestCompatibleRelease() async {
    final client = _createUpdateHttpClient(
      connectionTimeout: const Duration(seconds: 10),
    );
    try {
      final uri = Uri.parse(AppConstants.githubReleasesApiUrl);
      final req = await client.getUrl(uri);
      req.headers.set('User-Agent', 'linkpc-client/${AppConstants.appVersion}');
      req.headers.set('Accept', 'application/vnd.github+json');

      final res = await req.close().timeout(const Duration(seconds: 12));
      final body = await res.transform(utf8.decoder).join();

      if (res.statusCode == 200) {
        final decoded = json.decode(body);
        if (decoded is List) {
          return findLatestCompatibleRelease(
            decoded,
            currentVersion: AppConstants.appVersion,
          );
        }
        throw Exception('Некорректный формат ответа GitHub API');
      }

      // Fallback on rate limit (403/429) using GitHub redirect URL
      if (res.statusCode == 403 || res.statusCode == 429) {
        return await _fetchLatestViaRedirectFallback(client);
      }

      throw Exception('GitHub API HTTP ${res.statusCode}');
    } finally {
      client.close(force: true);
    }
  }

  static Future<AppReleaseInfo?> _fetchLatestViaRedirectFallback(
    HttpClient client,
  ) async {
    final req = await client.getUrl(Uri.parse(AppConstants.githubLatestReleaseUrl));
    req.followRedirects = false;
    req.headers.set('User-Agent', 'linkpc-client/${AppConstants.appVersion}');
    final res = await req.close().timeout(const Duration(seconds: 10));
    await res.drain<void>();

    final location = res.headers.value(HttpHeaders.locationHeader);
    if (location == null || !location.contains('/releases/tag/')) {
      return null;
    }

    final tagName = location.split('/releases/tag/').last.split('?').first.trim();
    if (tagName.isEmpty || !isNewerVersion(tagName, AppConstants.appVersion)) {
      return null;
    }

    final preferred = preferredAssetNamesForPlatform(currentPlatformKey());
    for (final assetName in preferred) {
      final downloadUrl =
          'https://github.com/${AppConstants.githubOwner}/${AppConstants.githubRepo}/releases/download/$tagName/$assetName';
      final probeReq = await client.headUrl(Uri.parse(downloadUrl));
      probeReq.followRedirects = false;
      probeReq.headers.set('User-Agent', 'linkpc-client/${AppConstants.appVersion}');
      final probeRes = await probeReq.close().timeout(const Duration(seconds: 10));
      await probeRes.drain<void>();

      if (probeRes.statusCode == 200 ||
          probeRes.statusCode == 302 ||
          probeRes.statusCode == 301) {
        final size = probeRes.contentLength > 0 ? probeRes.contentLength : 0;
        return AppReleaseInfo(
          version: normalizeVersion(tagName),
          tagName: tagName,
          name: 'Release $tagName',
          releaseNotes: '',
          htmlUrl: location,
          assetName: assetName,
          downloadUrl: downloadUrl,
          assetSizeBytes: size,
        );
      }
    }

    return null;
  }

  /// Downloads the available release asset and optionally installs it automatically.
  static Future<void> downloadAndInstall({
    bool autoInstall = true,
    bool installIfAlreadyDownloaded = true,
  }) async {
    final release = _state.availableRelease;
    if (release == null) return;

    if (Platform.isIOS) {
      await openReleasePage();
      return;
    }

    if (_isDownloading || _isInstalling) return;

    // If this exact file is already downloaded and valid, skip re-downloading
    final existingPath = _state.downloadedFilePath;
    if (existingPath != null && await _isValidDownloadedFile(existingPath, release)) {
      if (autoInstall && installIfAlreadyDownloaded) {
        await installDownloadedUpdate();
      }
      return;
    }

    _isDownloading = true;
    _emit(
      _state.copyWith(
        status: UpdateStatus.downloading,
        progress: 0.0,
        downloadedBytes: 0,
        totalBytes: release.assetSizeBytes,
        message: 'Загрузка ${release.displayVersion}...',
        clearError: true,
      ),
    );

    VpnService.logStructured(
      'Начата загрузка обновления',
      tag: 'Update',
      category: LogCategory.system,
      fields: {
        'version': release.version,
        'asset': release.assetName,
      },
    );

    final client = _createUpdateHttpClient(
      connectionTimeout: const Duration(seconds: 15),
    );
    IOSink? sink;
    File? partFile;

    try {
      final updateDir = await _resolveUpdateDirectory(release.version);
      final targetPath = '${updateDir.path}${Platform.pathSeparator}${release.assetName}';
      final targetFile = File(targetPath);

      if (await _isValidDownloadedFile(targetPath, release)) {
        _emit(
          _state.copyWith(
            status: UpdateStatus.readyToInstall,
            progress: 1.0,
            downloadedBytes: await targetFile.length(),
            totalBytes: await targetFile.length(),
            downloadedFilePath: targetPath,
            message: 'Обновление ${release.displayVersion} готово к установке',
          ),
        );
        if (autoInstall && installIfAlreadyDownloaded && _canAutoInstallNow()) {
          await installDownloadedUpdate();
        }
        return;
      }

      partFile = File('$targetPath.part');
      if (await partFile.exists()) {
        await partFile.delete();
      }

      final req = await client.getUrl(Uri.parse(release.downloadUrl));
      req.followRedirects = true;
      req.headers.set('User-Agent', 'linkpc-client/${AppConstants.appVersion}');

      final res = await req.close().timeout(const Duration(seconds: 25));
      if (res.statusCode != 200) {
        throw Exception('Ошибка загрузки: HTTP ${res.statusCode}');
      }

      final totalBytes = res.contentLength > 0
          ? res.contentLength
          : release.assetSizeBytes;
      sink = partFile.openWrite();

      int received = 0;
      DateTime lastUiEmit = DateTime.fromMillisecondsSinceEpoch(0);
      double lastProgress = -1;

      await for (final chunk in res) {
        sink.add(chunk);
        received += chunk.length;

        final progress = totalBytes > 0
            ? (received / totalBytes).clamp(0.0, 1.0)
            : 0.0;
        final now = DateTime.now();
        if (now.difference(lastUiEmit).inMilliseconds >= 150 ||
            (progress - lastProgress) >= 0.02) {
          lastUiEmit = now;
          lastProgress = progress;
          _emit(
            _state.copyWith(
              status: UpdateStatus.downloading,
              progress: progress,
              downloadedBytes: received,
              totalBytes: totalBytes,
              message: totalBytes > 0
                  ? 'Загрузка ${release.displayVersion}: ${(progress * 100).round()}%'
                  : 'Загрузка ${release.displayVersion}...',
            ),
          );
        }
      }

      await sink.flush();
      await sink.close();
      sink = null;

      final actualSize = await partFile.length();
      if (actualSize < 100 * 1024 ||
          (release.assetSizeBytes > 0 && actualSize != release.assetSizeBytes)) {
        throw Exception(
          'Файл обновления поврежден ($actualSize / ${release.assetSizeBytes} байт)',
        );
      }

      if (await targetFile.exists()) {
        await targetFile.delete();
      }
      await partFile.rename(targetPath);

      VpnService.logStructured(
        'Обновление успешно загружено',
        tag: 'Update',
        category: LogCategory.system,
        fields: {
          'version': release.version,
          'bytes': actualSize,
        },
      );

      _emit(
        _state.copyWith(
          status: UpdateStatus.readyToInstall,
          progress: 1.0,
          downloadedBytes: actualSize,
          totalBytes: actualSize,
          downloadedFilePath: targetPath,
          message: 'Обновление ${release.displayVersion} готово к установке',
          clearError: true,
        ),
      );

      if (autoInstall && _canAutoInstallNow()) {
        await installDownloadedUpdate();
      }
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (partFile != null && await partFile.exists()) {
          await partFile.delete();
        }
      } catch (_) {}

      VpnService.logStructured(
        'Ошибка загрузки обновления',
        level: LogLevel.error,
        tag: 'Update',
        category: LogCategory.system,
        fields: {'error': e.toString()},
      );

      _emit(
        _state.copyWith(
          status: UpdateStatus.error,
          errorMessage: 'Ошибка загрузки обновления: $e',
          message: 'Не удалось загрузить обновление',
        ),
      );
    } finally {
      _isDownloading = false;
      client.close(force: true);
    }
  }

  static bool _canAutoInstallNow() {
    if (Platform.isAndroid) return true;
    // Avoid overwriting local debug build directory unless user taps install manually
    return kReleaseMode;
  }

  static Future<bool> _isValidDownloadedFile(
    String path,
    AppReleaseInfo release,
  ) async {
    final file = File(path);
    if (!await file.exists()) return false;
    final len = await file.length();
    if (len < 100 * 1024) return false;
    if (release.assetSizeBytes > 0 && len != release.assetSizeBytes) {
      return false;
    }
    return true;
  }

  /// Installs an already downloaded update package for the current platform.
  static Future<void> installDownloadedUpdate() async {
    final path = _state.downloadedFilePath;
    final release = _state.availableRelease;
    if (path == null || release == null || _isInstalling) return;

    if (!await File(path).exists()) {
      _emit(
        _state.copyWith(
          status: UpdateStatus.available,
          clearDownloadedFile: true,
          message: 'Файл обновления не найден, скачайте заново',
        ),
      );
      return;
    }

    _isInstalling = true;
    _emit(
      _state.copyWith(
        status: UpdateStatus.installing,
        message: 'Установка обновления ${release.displayVersion}...',
        clearError: true,
      ),
    );

    try {
      if (Platform.isAndroid) {
        await _installAndroidApk(path, release);
      } else if (Platform.isWindows) {
        await _installWindowsZip(path, release);
      } else if (Platform.isMacOS) {
        await _installMacOsZip(path, release);
      } else if (Platform.isLinux) {
        await _installLinuxTarGz(path, release);
      } else {
        await openReleasePage();
      }
    } catch (e) {
      VpnService.logStructured(
        'Ошибка установки обновления',
        level: LogLevel.error,
        tag: 'Update',
        category: LogCategory.system,
        fields: {'error': e.toString()},
      );
      _emit(
        _state.copyWith(
          status: UpdateStatus.error,
          errorMessage: 'Ошибка установки: $e',
          message: 'Не удалось установить обновление',
        ),
      );
      _awaitingFallbackInstallResume = false;
      await _restoreTunnelIfNeeded('ошибка запуска установщика');
    } finally {
      _isInstalling = false;
    }
  }

  static Future<bool> canRequestPackageInstalls() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('canRequestPackageInstalls') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> openInstallPermissionSettings() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('openInstallPermissionSettings');
    } catch (e) {
      VpnService.logStructured(
        'Не удалось открыть настройки разрешений установки',
        level: LogLevel.warn,
        tag: 'Update',
        category: LogCategory.system,
        fields: {'error': e.toString()},
      );
    }
  }

  static Future<void> openReleasePage() async {
    final url = _state.availableRelease?.htmlUrl ??
        AppConstants.githubLatestReleaseUrl;
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  static Future<void> _restoreTunnelIfNeeded(String reason) async {
    if (!_restoreTunnelAfterInstallCancel) return;
    _restoreTunnelAfterInstallCancel = false;

    if (VpnService.status.isConnected || VpnService.status.isBusy) return;

    final cachedConfig = StorageService.getCachedConfig();
    if (cachedConfig == null || cachedConfig.trim().isEmpty) return;

    final routingMode = StorageService.getRoutingMode();
    VpnService.logStructured(
      'Восстановление туннеля в исходное состояние ($reason)',
      tag: 'Update',
      category: LogCategory.system,
      fields: {'routingMode': routingMode},
    );
    await VpnService.startTunnel(cachedConfig, routingMode: routingMode);
  }

  static Future<void> _installAndroidApk(
    String apkPath,
    AppReleaseInfo release,
  ) async {
    final canInstall = await canRequestPackageInstalls();
    if (!canInstall) {
      _emit(
        _state.copyWith(
          status: UpdateStatus.permissionRequired,
          message: 'Разрешите установку из этого источника для обновления',
        ),
      );
      return;
    }

    // Remember whether VPN was active before installer stop so we can restore it on cancel/error.
    final shouldStopTunnel =
        VpnService.status.isConnected || VpnService.status.isBusy;
    _restoreTunnelAfterInstallCancel = shouldStopTunnel;
    _awaitingFallbackInstallResume = false;

    // Stop active VPN tunnel before PackageInstaller / Play Protect checks so killing
    // LinkpcVpnService mid-install does not break Play Protect connectivity.
    if (shouldStopTunnel) {
      VpnService.logStructured(
        'Остановка туннеля перед запуском установщика обновлений',
        tag: 'Update',
        category: LogCategory.system,
      );
      await VpnService.stopTunnel();
      await Future.delayed(const Duration(milliseconds: 800));
    }

    final result = await _channel.invokeMethod<String>(
      'installApk',
      {'path': apkPath},
    );

    if (result == 'PERMISSION_REQUIRED') {
      _emit(
        _state.copyWith(
          status: UpdateStatus.permissionRequired,
          message: 'Разрешите установку из этого источника для обновления',
        ),
      );
      await _restoreTunnelIfNeeded('требуется разрешение на установку');
      return;
    }

    if (result != null && result.startsWith('DOWNGRADE:')) {
      try {
        final f = File(apkPath);
        if (await f.exists()) await f.delete();
      } catch (_) {}
      _emit(
        _state.copyWith(
          status: UpdateStatus.error,
          clearDownloadedFile: true,
          errorMessage: result.replaceFirst('DOWNGRADE:', '').trim(),
          message: 'Версия APK устарела или повреждена — нажмите для повтора',
        ),
      );
      await _restoreTunnelIfNeeded('несовместимая версия APK');
      return;
    }

    if (result == 'STARTED_FALLBACK') {
      _awaitingFallbackInstallResume = true;
    }

    VpnService.logStructured(
      'Запущен системный установщик Android APK',
      tag: 'Update',
      category: LogCategory.system,
      fields: {'version': release.version},
    );

    _emit(
      _state.copyWith(
        status: UpdateStatus.readyToInstall,
        message: 'Подтвердите установку ${release.displayVersion}',
      ),
    );
  }

  static Future<void> _installWindowsZip(
    String zipPath,
    AppReleaseInfo release,
  ) async {
    final tempDir = File(zipPath).parent;
    final stagingDir = Directory('${tempDir.path}\\extracted');
    if (await stagingDir.exists()) {
      await stagingDir.delete(recursive: true);
    }
    await stagingDir.create(recursive: true);

    final escapedZip = _escapePsSingleQuote(zipPath);
    final escapedDest = _escapePsSingleQuote(stagingDir.path);
    final extractRes = await Process.run(
      'powershell',
      [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-Command',
        "Expand-Archive -LiteralPath '$escapedZip' -DestinationPath '$escapedDest' -Force",
      ],
    );

    if (extractRes.exitCode != 0) {
      throw Exception('Ошибка распаковки zip: ${extractRes.stderr}');
    }

    final sourceDir = await _locateExtractedAppDir(stagingDir, 'linkpc.exe');
    if (sourceDir == null) {
      throw Exception('В архиве обновления не найден linkpc.exe');
    }

    final currentExe = Platform.resolvedExecutable;
    final installDir = File(currentExe).parent.path;
    final writable = await _isDirectoryWritable(installDir);
    final shouldRestoreTunnel =
        VpnService.status.isConnected || VpnService.status.isBusy;
    _restoreTunnelAfterInstallCancel = shouldRestoreTunnel;
    if (shouldRestoreTunnel) {
      await VpnService.stopTunnel();
    }

    final scriptPath = '${tempDir.path}\\apply_update.ps1';
    final copyTarget = _escapePsSingleQuote(installDir);
    final copySource = _escapePsSingleQuote('${sourceDir.path}\\*');
    final exeEscaped = _escapePsSingleQuote(currentExe);
    final dirEscaped = _escapePsSingleQuote(installDir);
    final tempEscaped = _escapePsSingleQuote(tempDir.path);

    final psScript = '''
\$ErrorActionPreference = 'Stop'
try { Wait-Process -Id $pid -Timeout 20 -ErrorAction SilentlyContinue } catch {}
Start-Sleep -Milliseconds 500
try {
  Get-Process -Name 'sing-box' -ErrorAction SilentlyContinue |
    Where-Object { \$_.Path -and \$_.Path.StartsWith('$dirEscaped', [System.StringComparison]::OrdinalIgnoreCase) } |
    Stop-Process -Force -ErrorAction SilentlyContinue
} catch {}
Start-Sleep -Milliseconds 300
for (\$attempt = 1; \$attempt -le 4; \$attempt++) {
  try {
    Copy-Item -Path '$copySource' -Destination '$copyTarget' -Recurse -Force
    break
  } catch {
    if (\$attempt -ge 4) { throw }
    Start-Sleep -Milliseconds 500
  }
}
Start-Process -FilePath '$exeEscaped' -WorkingDirectory '$dirEscaped'
try { Remove-Item -Path '$tempEscaped' -Recurse -Force -ErrorAction SilentlyContinue } catch {}
''';

    await File(scriptPath).writeAsString(psScript, flush: true);

    if (writable) {
      await Process.start(
        'powershell',
        [
          '-NoProfile',
          '-ExecutionPolicy',
          'Bypass',
          '-WindowStyle',
          'Hidden',
          '-File',
          scriptPath,
        ],
        mode: ProcessStartMode.detached,
      );
    } else {
      final escapedScript = _escapePsSingleQuote(scriptPath);
      await Process.start(
        'powershell',
        [
          '-NoProfile',
          '-ExecutionPolicy',
          'Bypass',
          '-WindowStyle',
          'Hidden',
          '-Command',
          "Start-Process powershell -Verb RunAs -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File','$escapedScript'",
        ],
        mode: ProcessStartMode.detached,
      );
    }

    _restoreTunnelAfterInstallCancel = false;
    VpnService.logStructured(
      'Перезапуск Windows клиента для завершения обновления',
      tag: 'Update',
      category: LogCategory.system,
      fields: {'version': release.version},
    );

    await Future.delayed(const Duration(milliseconds: 250));
    exit(0);
  }

  static Future<void> _installMacOsZip(
    String zipPath,
    AppReleaseInfo release,
  ) async {
    final exePath = Platform.resolvedExecutable;
    const marker = '.app/Contents/MacOS/';
    final markerIdx = exePath.indexOf(marker);
    if (markerIdx < 0) {
      throw Exception('Не удалось определить путь .app bundle');
    }
    final appBundlePath = '${exePath.substring(0, markerIdx)}.app';
    if (appBundlePath.startsWith('/Volumes/') ||
        appBundlePath.contains('/AppTranslocation/')) {
      throw Exception(
        'Переместите linkpc.app в папку «Программы» (/Applications) перед обновлением',
      );
    }
    final parentDir = Directory(appBundlePath).parent.path;

    final tempDir = File(zipPath).parent;
    final stagingDir = Directory('${tempDir.path}/extracted');
    if (await stagingDir.exists()) {
      await stagingDir.delete(recursive: true);
    }
    await stagingDir.create(recursive: true);

    final extractRes = await Process.run(
      '/usr/bin/ditto',
      ['-xk', zipPath, stagingDir.path],
    );
    if (extractRes.exitCode != 0) {
      throw Exception('Ошибка распаковки macOS архива: ${extractRes.stderr}');
    }

    final newAppDir = await _locateMacAppBundle(stagingDir);
    if (newAppDir == null) {
      throw Exception('В архиве обновления не найден linkpc.app');
    }

    final writable = await _isDirectoryWritable(parentDir);
    final shouldRestoreTunnel =
        VpnService.status.isConnected || VpnService.status.isBusy;
    _restoreTunnelAfterInstallCancel = shouldRestoreTunnel;
    if (shouldRestoreTunnel) {
      await VpnService.stopTunnel();
    }

    final scriptPath = '${tempDir.path}/apply_update.sh';
    final qNewApp = _escapeShSingleQuote(newAppDir.path);
    final qOldApp = _escapeShSingleQuote(appBundlePath);
    final qBackupApp = _escapeShSingleQuote('$appBundlePath.bak');
    final qTemp = _escapeShSingleQuote(tempDir.path);

    final updateBlock = '''
rm -rf $qBackupApp
if [ -d $qOldApp ]; then
  mv $qOldApp $qBackupApp || exit 1
fi
if mv $qNewApp $qOldApp; then
  rm -rf $qBackupApp
  xattr -cr $qOldApp 2>/dev/null || true
else
  rm -rf $qOldApp
  mv $qBackupApp $qOldApp 2>/dev/null || true
  exit 1
fi''';

    String scriptBody;
    if (writable) {
      scriptBody = '''#!/bin/sh
APP_PID=$pid
while kill -0 "\$APP_PID" 2>/dev/null; do
  sleep 0.2
done
sleep 0.3
$updateBlock
open -n $qOldApp
rm -rf $qTemp
''';
    } else {
      final privScriptPath = '${tempDir.path}/apply_priv.sh';
      await File(privScriptPath).writeAsString('#!/bin/sh\n$updateBlock\n', flush: true);
      await Process.run('chmod', ['+x', privScriptPath]);

      final scptPath = '${tempDir.path}/elevate.scpt';
      final escapedPrivForAppleScript = privScriptPath
          .replaceAll('\\', '\\\\')
          .replaceAll('"', '\\"');
      await File(scptPath).writeAsString(
        'do shell script "/bin/sh " & quoted form of "$escapedPrivForAppleScript" with administrator privileges\n',
        flush: true,
      );
      final qScpt = _escapeShSingleQuote(scptPath);
      scriptBody = '''#!/bin/sh
APP_PID=$pid
while kill -0 "\$APP_PID" 2>/dev/null; do
  sleep 0.2
done
sleep 0.3
osascript $qScpt
open -n $qOldApp
rm -rf $qTemp
''';
    }

    await File(scriptPath).writeAsString(scriptBody, flush: true);
    await Process.run('chmod', ['+x', scriptPath]);

    _restoreTunnelAfterInstallCancel = false;
    await Process.start(
      '/bin/sh',
      [scriptPath],
      mode: ProcessStartMode.detached,
    );

    VpnService.logStructured(
      'Перезапуск macOS клиента для завершения обновления',
      tag: 'Update',
      category: LogCategory.system,
      fields: {'version': release.version},
    );

    await Future.delayed(const Duration(milliseconds: 250));
    exit(0);
  }

  static Future<void> _installLinuxTarGz(
    String tarPath,
    AppReleaseInfo release,
  ) async {
    final tempDir = File(tarPath).parent;
    final stagingDir = Directory('${tempDir.path}/extracted');
    if (await stagingDir.exists()) {
      await stagingDir.delete(recursive: true);
    }
    await stagingDir.create(recursive: true);

    final extractRes = await Process.run(
      'tar',
      ['-xzf', tarPath, '-C', stagingDir.path],
    );
    if (extractRes.exitCode != 0) {
      throw Exception('Ошибка распаковки Linux архива: ${extractRes.stderr}');
    }

    final sourceDir = await _locateExtractedAppDir(stagingDir, 'linkpc');
    if (sourceDir == null) {
      throw Exception('В архиве обновления не найден исполняемый файл linkpc');
    }

    final currentExe = Platform.resolvedExecutable;
    final installDir = File(currentExe).parent.path;
    final writable = await _isDirectoryWritable(installDir);
    if (!writable) {
      throw Exception(
        'Нет прав на запись в каталог установки: $installDir',
      );
    }

    await VpnService.stopTunnel();

    final scriptPath = '${tempDir.path}/apply_update.sh';
    final qSource = _escapeShSingleQuote(sourceDir.path);
    final qInstall = _escapeShSingleQuote(installDir);
    final qExe = _escapeShSingleQuote(currentExe);
    final qSingBox = _escapeShSingleQuote('$installDir/sing-box');
    final qTemp = _escapeShSingleQuote(tempDir.path);

    final scriptBody = '''#!/bin/sh
APP_PID=$pid
while kill -0 "\$APP_PID" 2>/dev/null; do
  sleep 0.2
done
sleep 0.3
cp -rf $qSource/. $qInstall/
chmod +x $qExe
if [ -f $qSingBox ]; then
  chmod +x $qSingBox
fi
nohup $qExe >/dev/null 2>&1 &
rm -rf $qTemp
''';

    await File(scriptPath).writeAsString(scriptBody, flush: true);
    await Process.run('chmod', ['+x', scriptPath]);

    await Process.start(
      '/bin/sh',
      [scriptPath],
      mode: ProcessStartMode.detached,
    );

    VpnService.logStructured(
      'Перезапуск Linux клиента для завершения обновления',
      tag: 'Update',
      category: LogCategory.system,
      fields: {'version': release.version},
    );

    await Future.delayed(const Duration(milliseconds: 250));
    exit(0);
  }

  static Future<Directory> _resolveUpdateDirectory(String version) async {
    final safeVer = normalizeVersion(version);
    if (Platform.isAndroid) {
      final nativeDir = await _channel.invokeMethod<String>('getUpdateDir');
      if (nativeDir != null && nativeDir.isNotEmpty) {
        final dir = Directory('$nativeDir/$safeVer');
        if (!await dir.exists()) {
          await dir.create(recursive: true);
        }
        return dir;
      }
      final support = await getApplicationSupportDirectory();
      final dir = Directory('${support.path}/updates/$safeVer');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    }

    final temp = await getTemporaryDirectory();
    final dir = Directory(
      '${temp.path}${Platform.pathSeparator}linkpc_update_$safeVer',
    );
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static Future<void> _cleanupOldTempUpdates() async {
    try {
      if (Platform.isAndroid) {
        final nativeDir = await _channel.invokeMethod<String>('getUpdateDir');
        if (nativeDir != null && nativeDir.isNotEmpty) {
          final dir = Directory(nativeDir);
          if (await dir.exists()) {
            await for (final entity in dir.list()) {
              if (entity is File) {
                // Remove any legacy root-level APK/part files without version subfolder
                await entity.delete().catchError((_) => entity);
              } else if (entity is Directory) {
                final folderVer = entity.path.split(Platform.pathSeparator).last;
                if (!isNewerVersion(folderVer, AppConstants.appVersion)) {
                  await entity.delete(recursive: true).catchError((_) => entity);
                }
              }
            }
          }
        }
      } else if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        final temp = await getTemporaryDirectory();
        if (await temp.exists()) {
          await for (final entity in temp.list()) {
            if (entity is Directory &&
                entity.path.split(Platform.pathSeparator).last.startsWith('linkpc_update_')) {
              final stat = await entity.stat();
              if (DateTime.now().difference(stat.modified).inHours >= 1) {
                await entity.delete(recursive: true).catchError((_) => entity);
              }
            }
          }
        }
      }
    } catch (_) {}
  }

  static Future<Directory?> _locateExtractedAppDir(
    Directory root,
    String expectedBinaryName,
  ) async {
    final direct = File('${root.path}${Platform.pathSeparator}$expectedBinaryName');
    if (await direct.exists()) return root;

    await for (final entity in root.list()) {
      if (entity is Directory) {
        final nested = File(
          '${entity.path}${Platform.pathSeparator}$expectedBinaryName',
        );
        if (await nested.exists()) return entity;
      }
    }
    return null;
  }

  static Future<Directory?> _locateMacAppBundle(Directory root) async {
    final direct = Directory('${root.path}/linkpc.app');
    if (await direct.exists()) return direct;

    await for (final entity in root.list()) {
      if (entity is Directory && entity.path.endsWith('.app')) {
        return entity;
      }
    }
    return null;
  }

  static Future<bool> _isDirectoryWritable(String dirPath) async {
    final probe = File(
      '$dirPath${Platform.pathSeparator}.linkpc_write_test_${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      await probe.writeAsString('ok', flush: true);
      await probe.delete();
      return true;
    } catch (_) {
      return false;
    }
  }

  static String _escapePsSingleQuote(String value) {
    return value.replaceAll("'", "''");
  }

  static String _escapeShSingleQuote(String value) {
    return "'${value.replaceAll("'", "'\\''")}'";
  }
}
