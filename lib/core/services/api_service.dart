import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import '../constants/app_constants.dart';
import '../models/log_entry.dart';
import '../models/user_profile.dart';
import 'storage_service.dart';
import 'vpn_service.dart';

class ApiService {
  static final StreamController<UserProfile> _profileController =
      StreamController<UserProfile>.broadcast();

  static Stream<UserProfile> get profileStream => _profileController.stream;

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

  static String normalizeToken(String input) {
    var raw = input.trim();
    if (raw.startsWith('linkpc://sub?url=')) {
      raw = Uri.decodeComponent(raw.replaceFirst('linkpc://sub?url=', ''));
    }
    if (raw.contains('/sub/')) {
      final uri = Uri.tryParse(raw);
      if (uri != null && uri.pathSegments.isNotEmpty) {
        final idx = uri.pathSegments.indexOf('sub');
        if (idx >= 0 && idx + 1 < uri.pathSegments.length) {
          return uri.pathSegments[idx + 1];
        }
      }
    }
    return raw;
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
  }) async {
    final cleanToken = normalizeToken(token);
    final url = buildSubscriptionUrl(cleanToken);

    final client = _httpClient;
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

    await StorageService.saveToken(cleanToken);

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
