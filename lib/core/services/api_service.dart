import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import '../constants/app_constants.dart';
import '../models/log_entry.dart';
import '../models/user_profile.dart';
import 'storage_service.dart';
import 'vpn_service.dart';

class StaleProfileFetchException implements Exception {
  const StaleProfileFetchException();

  @override
  String toString() => 'StaleProfileFetchException';
}

class ApiService {
  static final StreamController<UserProfile> _profileController =
      StreamController<UserProfile>.broadcast();
  static final StreamController<String> _activeTokenController =
      StreamController<String>.broadcast();

  static Stream<UserProfile> get profileStream => _profileController.stream;
  static Stream<String> get activeTokenStream => _activeTokenController.stream;

  static int _tokenRevision = 0;
  static int get tokenRevision => _tokenRevision;
  static String? _pendingActivatingToken;
  static bool _pendingInitialImportNotice = false;

  static void markPendingInitialImportNotice() {
    _pendingInitialImportNotice = true;
  }

  static bool consumePendingInitialImportNotice() {
    final val = _pendingInitialImportNotice;
    _pendingInitialImportNotice = false;
    return val;
  }

  @visibleForTesting
  static void resetStateForTest() {
    _tokenRevision = 0;
    _pendingActivatingToken = null;
    _pendingInitialImportNotice = false;
  }

  static http.Client get _httpClient {
    final io = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..badCertificateCallback = (X509Certificate cert, String host, int port) {
        if (host == 'vless.linkpc.net' ||
            host == '188.120.249.117' ||
            host.endsWith('linkpc.net')) {
          return true;
        }
        return false;
      };
    return IOClient(io);
  }

  static String? _extractRawCandidateFromLinkpcUri(Uri uri) {
    if (uri.scheme.toLowerCase() != 'linkpc') return null;

    String? candidate =
        uri.queryParameters['url'] ?? uri.queryParameters['token'];
    if (candidate == null || candidate.trim().isEmpty) {
      for (final entry in uri.queryParameters.entries) {
        final key = entry.key.toLowerCase();
        if ((key == 'url' || key == 'token') && entry.value.trim().isNotEmpty) {
          candidate = entry.value;
          break;
        }
      }
    }

    if (candidate == null || candidate.trim().isEmpty) {
      if (uri.path.contains('/sub/')) {
        candidate = uri.path;
      } else if (uri.host.toLowerCase() == 'sub' &&
          uri.pathSegments.isNotEmpty) {
        candidate = uri.pathSegments.first;
      } else if (uri.host.toLowerCase() == 'import' && uri.path.length > 1) {
        candidate = uri.path.substring(1);
      }
    }

    if (candidate == null || candidate.trim().isEmpty) return null;
    return candidate.trim();
  }

  static String? extractTokenFromUri(Uri uri) {
    final candidate = _extractRawCandidateFromLinkpcUri(uri);
    if (candidate == null || candidate.isEmpty) return null;
    final clean = normalizeToken(candidate);
    return clean.isEmpty ? null : clean;
  }

  static String normalizeToken(String input) {
    var raw = input.trim();
    while (raw.length >= 2 &&
        ((raw.startsWith('"') && raw.endsWith('"')) ||
            (raw.startsWith("'") && raw.endsWith("'")))) {
      raw = raw.substring(1, raw.length - 1).trim();
    }
    if (raw.isEmpty) return '';

    if (raw.toLowerCase().startsWith('linkpc://')) {
      final parsedLink = Uri.tryParse(raw);
      String? extracted =
          parsedLink != null ? _extractRawCandidateFromLinkpcUri(parsedLink) : null;
      if (extracted == null || extracted.isEmpty) {
        final lower = raw.toLowerCase();
        const urlPrefix = 'linkpc://sub?url=';
        const tokPrefix = 'linkpc://import?token=';
        if (lower.startsWith(urlPrefix)) {
          extracted = raw.substring(urlPrefix.length).trim();
        } else if (lower.startsWith(tokPrefix)) {
          extracted = raw.substring(tokPrefix.length).trim();
        }
      }
      if (extracted == null ||
          extracted.isEmpty ||
          extracted.toLowerCase().startsWith('linkpc://')) {
        return '';
      }
      raw = extracted;
    }

    for (var i = 0; i < 2; i++) {
      if (raw.contains('%2F') ||
          raw.contains('%2f') ||
          raw.contains('%3A') ||
          raw.contains('%3a')) {
        try {
          raw = Uri.decodeComponent(raw).trim();
        } catch (_) {
          break;
        }
      } else {
        break;
      }
    }

    if (raw.contains('/sub/')) {
      final uri = Uri.tryParse(raw);
      if (uri != null && uri.pathSegments.isNotEmpty) {
        final idx = uri.pathSegments.indexOf('sub');
        if (idx >= 0 && idx + 1 < uri.pathSegments.length) {
          final seg = uri.pathSegments[idx + 1].trim();
          if (seg.isNotEmpty) return seg;
        }
      }
      final match = RegExp(r'/sub/([^/?#\s&]+)').firstMatch(raw);
      if (match != null) {
        final seg = match.group(1)?.trim() ?? '';
        if (seg.isNotEmpty) return seg;
      }
    }

    return raw.split(RegExp(r'[/?#\s&]')).first.trim();
  }

  /// Immediately activates a newly imported subscription token, invalidating
  /// any in-flight profile fetches for previous tokens and clearing stale cache.
  static Future<String> activateToken(String rawInput) async {
    final clean = normalizeToken(rawInput);
    if (clean.isEmpty) return '';

    final previous = _pendingActivatingToken ?? StorageService.getToken();
    _pendingActivatingToken = clean;
    _tokenRevision++;
    try {
      await StorageService.saveToken(clean);
      if (previous != clean) {
        await StorageService.clearCachedConfig();
        VpnService.onSubscriptionActive();
      }
    } finally {
      if (_pendingActivatingToken == clean) {
        _pendingActivatingToken = null;
      }
    }

    _activeTokenController.add(clean);
    return clean;
  }

  static bool _isStaleFetch(
    String cleanToken,
    int startRevision, {
    required bool persistToken,
  }) {
    if (persistToken) {
      return _tokenRevision != startRevision;
    }
    final active = _pendingActivatingToken ?? StorageService.getToken();
    return active != null && active.isNotEmpty && active != cleanToken;
  }

  static String buildSubscriptionUrl(String token) {
    final cleanToken = normalizeToken(token);
    return '${AppConstants.defaultBaseUrl}${AppConstants.subscriptionPath}$cleanToken?format=singbox';
  }

  static String? _headerCI(Map<String, String> headers, String lowerName) {
    final direct = headers[lowerName];
    if (direct != null) return direct;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == lowerName) {
        return entry.value;
      }
    }
    return null;
  }

  static String? decodeProfileTitle(String? rawHeader) {
    if (rawHeader == null) return null;
    var title = rawHeader.trim();
    if (title.isEmpty) return null;
    if (title.toLowerCase().startsWith('base64:')) {
      final b64 = title.substring(7).trim();
      try {
        title = utf8.decode(base64.decode(b64)).trim();
      } catch (_) {
        return null;
      }
    }
    if (title.startsWith('VLESS - ')) {
      title = title.substring(8).trim();
    } else if (title.startsWith('VLESS-')) {
      title = title.substring(6).trim();
    }
    return title.isEmpty ? null : title;
  }

  /// Pure parser for subscription HTTP response (headers + sing-box JSON body).
  static UserProfile parseSubscriptionResponse({
    required String token,
    required int statusCode,
    required String body,
    required Map<String, String> headers,
    bool rejectNotFound = false,
    DateTime? now,
  }) {
    final cleanToken = normalizeToken(token);

    if (statusCode == 404) {
      if (rejectNotFound) {
        throw Exception(
          'Подписка не найдена. Проверьте токен или ссылку в личном кабинете.',
        );
      }
      return UserProfile(
        token: cleanToken,
        clientName: decodeProfileTitle(_headerCI(headers, 'profile-title')) ??
            'Профиль не найден',
        planName: 'Подписка недействительна',
        hasTrafficLimit: false,
        trafficTotalGb: 0.0,
        isDisabled: true,
        issue: SubscriptionIssue.notFound,
        rawSingboxConfig: '',
      );
    }

    if (statusCode != 200) {
      throw Exception('Ошибка загрузки профиля: HTTP $statusCode');
    }

    Map<String, dynamic> decoded;
    try {
      final parsed = json.decode(body);
      if (parsed is! Map<String, dynamic> || parsed['outbounds'] is! List) {
        throw const FormatException('Missing outbounds');
      }
      decoded = parsed;
    } catch (_) {
      throw Exception('Неверный формат ответа конфигурации');
    }

    // Parse Subscription-Userinfo header if present:
    // "upload=1024; download=2048; total=107374182400; expire=1735689600"
    int upBytes = 0;
    int downBytes = 0;
    int totalBytes = 0;
    int expEpoch = 0;
    bool hasUserInfo = false;

    final userInfo = _headerCI(headers, 'subscription-userinfo');
    if (userInfo != null && userInfo.trim().isNotEmpty) {
      hasUserInfo = true;
      for (final part in userInfo.split(';')) {
        final kv = part.trim().split('=');
        if (kv.length == 2) {
          final k = kv[0].trim().toLowerCase();
          final v = int.tryParse(kv[1].trim()) ?? 0;
          if (k == 'upload') upBytes = v;
          if (k == 'download') downBytes = v;
          if (k == 'total') totalBytes = v;
          if (k == 'expire') expEpoch = v;
        }
      }
    }

    const bytesPerGb = 1024 * 1024 * 1024;
    final usedBytes = upBytes + downBytes;
    final hasTrafficLimit = totalBytes > 0;
    final usedGb = usedBytes / bytesPerGb;
    final totalGb = hasTrafficLimit
        ? (totalBytes / bytesPerGb)
        : (hasUserInfo ? 0.0 : 100.0);

    // 2147483647 is sent by vless-panel for perpetual subscriptions (expires_at == 0)
    final DateTime? expires = (expEpoch > 0 && expEpoch < 2147483647)
        ? DateTime.fromMillisecondsSinceEpoch(expEpoch * 1000)
        : null;

    final currentTime = now ?? DateTime.now();
    final isTrafficExhausted = hasTrafficLimit && usedBytes >= totalBytes;
    final isDateExpired = expires != null && currentTime.isAfter(expires);
    final hasProxyOutbound = VpnService.hasUsableProxyOutboundInMap(decoded);

    String? proxyTag;
    final outbounds = decoded['outbounds'] as List<dynamic>;
    for (final ob in outbounds) {
      if (ob is Map && VpnService.isProxyOutboundMap(ob)) {
        final tag = ob['tag']?.toString().trim();
        if (tag != null && tag.isNotEmpty) {
          proxyTag = tag;
          break;
        }
      }
    }

    final headerTitle = decodeProfileTitle(_headerCI(headers, 'profile-title'));
    final clientName = proxyTag ?? headerTitle ?? 'Защищенный шлюз';

    SubscriptionIssue issue = SubscriptionIssue.none;
    if (isTrafficExhausted) {
      issue = SubscriptionIssue.trafficExhausted;
    } else if (isDateExpired) {
      issue = SubscriptionIssue.expired;
    } else if (!hasProxyOutbound) {
      issue = SubscriptionIssue.disabled;
    }

    final isBlocked = issue != SubscriptionIssue.none;

    String planName = 'Выделенный XHTTP канал';
    switch (issue) {
      case SubscriptionIssue.trafficExhausted:
        planName = 'Трафик исчерпан';
        break;
      case SubscriptionIssue.expired:
        planName = 'Срок действия истек';
        break;
      case SubscriptionIssue.disabled:
        planName = 'Доступ приостановлен';
        break;
      case SubscriptionIssue.notFound:
        planName = 'Подписка недействительна';
        break;
      case SubscriptionIssue.none:
        break;
    }

    return UserProfile(
      token: cleanToken,
      clientName: clientName,
      planName: planName,
      trafficUsedGb: usedGb,
      trafficTotalGb: totalGb,
      hasTrafficLimit: hasUserInfo ? hasTrafficLimit : true,
      expiresAt: expires,
      isExpired: isDateExpired,
      isTrafficExhausted: isTrafficExhausted,
      isDisabled: !hasProxyOutbound,
      issue: issue,
      rawSingboxConfig: (!isBlocked && hasProxyOutbound) ? body : '',
    );
  }

  /// Downloads live sing-box JSON configuration from vless.linkpc.net
  static Future<UserProfile> fetchProfile(
    String token, {
    bool rejectNotFound = false,
    bool persistToken = false,
    http.Client? httpClient,
  }) async {
    final cleanToken = normalizeToken(token);
    if (cleanToken.isEmpty) {
      throw Exception('Токен подписки пуст');
    }

    final int startRevision = _tokenRevision;
    if (_isStaleFetch(cleanToken, startRevision, persistToken: persistToken)) {
      throw const StaleProfileFetchException();
    }

    final url = buildSubscriptionUrl(cleanToken);

    final client = httpClient ?? _httpClient;
    http.Response response;
    try {
      response = await client
          .get(
            Uri.parse(url),
            headers: {
              'User-Agent': 'linkpc-client/${AppConstants.appVersion}',
              'Accept': 'application/json',
            },
          )
          .timeout(const Duration(seconds: 10));
    } finally {
      client.close();
    }

    // Discard stale HTTP response if another token was activated while in flight
    if (_isStaleFetch(cleanToken, startRevision, persistToken: persistToken)) {
      throw const StaleProfileFetchException();
    }

    UserProfile profile;
    try {
      profile = parseSubscriptionResponse(
        token: cleanToken,
        statusCode: response.statusCode,
        body: response.body,
        headers: response.headers,
        rejectNotFound: rejectNotFound,
      );
    } catch (e) {
      VpnService.logStructured(
        'Ошибка загрузки профиля',
        level: LogLevel.error,
        tag: 'API',
        category: LogCategory.telemetry,
        fields: {
          'statusCode': response.statusCode,
          'error': e.toString(),
        },
      );
      rethrow;
    }

    if (_isStaleFetch(cleanToken, startRevision, persistToken: persistToken)) {
      throw const StaleProfileFetchException();
    }

    if (persistToken) {
      final previous = _pendingActivatingToken ?? StorageService.getToken();
      _pendingActivatingToken = cleanToken;
      _tokenRevision++;
      try {
        await StorageService.saveToken(cleanToken);
      } finally {
        if (_pendingActivatingToken == cleanToken) {
          _pendingActivatingToken = null;
        }
      }
      if (previous != cleanToken) {
        _activeTokenController.add(cleanToken);
      }
    } else {
      final currentSaved = StorageService.getToken();
      if (currentSaved == null || currentSaved.isEmpty) {
        await StorageService.saveToken(cleanToken);
      }
    }

    if (profile.isBlocked) {
      await StorageService.clearCachedConfig();
      await VpnService.onSubscriptionBlocked(profile);
    } else {
      await StorageService.setCachedConfig(profile.rawSingboxConfig);
      VpnService.onSubscriptionActive();
      VpnService.logStructured(
        'Профиль конфигурации обновлен',
        tag: 'API',
        category: LogCategory.telemetry,
        fields: {
          'gateway': profile.clientName,
          'usedGb': profile.trafficUsedGb.toStringAsFixed(2),
          'totalGb': profile.hasTrafficLimit
              ? profile.trafficTotalGb.toStringAsFixed(1)
              : 'unlimited',
        },
      );
    }

    _profileController.add(profile);
    return profile;
  }
}
