import 'dart:async';
import 'dart:io';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:app_links/app_links.dart';
import 'app.dart';
import 'core/constants/app_colors.dart';
import 'core/models/log_entry.dart';
import 'core/models/user_profile.dart';
import 'core/models/vpn_state.dart';
import 'core/services/api_service.dart';
import 'core/services/log_service.dart';
import 'core/services/storage_service.dart';
import 'core/services/update_service.dart';
import 'core/services/vpn_service.dart';

class LinkpcHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..badCertificateCallback = (X509Certificate cert, String host, int port) {
        if (host == 'vless.linkpc.net' || host == '188.120.249.117' || host.endsWith('linkpc.net')) {
          return true;
        }
        return false;
      };
  }
}

void main(List<String> args) async {
  HttpOverrides.global = LinkpcHttpOverrides();
  WidgetsFlutterBinding.ensureInitialized();

  // Initialize persistence & VPN service
  await StorageService.init();
  await LogService.init();
  VpnService.onExternalDeepLink = _handleIncomingUri;
  if (args.contains('--tun-connect')) {
    VpnService.markPendingAutoConnect();
  }
  VpnService.init();
  UpdateService.init();

  // Ensure system proxy is reverted when application exits
  if (!Platform.isWindows && !Platform.isAndroid && !Platform.isIOS) {
    try {
      ProcessSignal.sigint.watch().listen((_) async {
        await VpnService.stopTunnel();
        exit(0);
      });
      ProcessSignal.sigterm.watch().listen((_) async {
        await VpnService.stopTunnel();
        exit(0);
      });
    } catch (_) {}
  }

  AppLifecycleListener(
    onExitRequested: () async {
      await VpnService.stopTunnel();
      return AppExitResponse.exit;
    },
  );

  // Resolve any cold-start deep link BEFORE mounting HomeScreen so _initApp()
  // never reads or refreshes a stale previous token.
  await _prepareAndListenDeepLinks(args);

  runApp(const LinkpcApp());
}

String? _lastHandledDeepLink;
DateTime? _lastHandledDeepLinkAt;

bool _isDuplicateDeepLink(Uri uri) {
  final raw = uri.toString().trim();
  if (raw.isEmpty) return false;
  final now = DateTime.now();
  if (_lastHandledDeepLink == raw &&
      _lastHandledDeepLinkAt != null &&
      now.difference(_lastHandledDeepLinkAt!) <
          const Duration(milliseconds: 1800)) {
    return true;
  }
  _lastHandledDeepLink = raw;
  _lastHandledDeepLinkAt = now;
  return false;
}

Uri? _extractDeepLinkFromArgs(List<String> args) {
  for (final rawArg in args) {
    var cleaned = rawArg.trim();
    while (cleaned.length >= 2 &&
        ((cleaned.startsWith('"') && cleaned.endsWith('"')) ||
            (cleaned.startsWith("'") && cleaned.endsWith("'")))) {
      cleaned = cleaned.substring(1, cleaned.length - 1).trim();
    }
    if (cleaned.toLowerCase().startsWith('linkpc://')) {
      final parsed = Uri.tryParse(cleaned);
      if (parsed != null) return parsed;
    }
  }
  return null;
}

Future<void> _prepareAndListenDeepLinks(List<String> args) async {
  Uri? initialUri = _extractDeepLinkFromArgs(args);

  AppLinks? appLinks;
  try {
    appLinks = AppLinks();
    initialUri ??= await appLinks
        .getInitialLink()
        .timeout(const Duration(milliseconds: 1200), onTimeout: () => null);
  } catch (e) {
    VpnService.logStructured(
      'Ошибка чтения стартового deep link',
      level: LogLevel.warn,
      tag: 'App',
      category: LogCategory.system,
      fields: {'error': e.toString()},
    );
  }

  if (initialUri != null) {
    final token = ApiService.extractTokenFromUri(initialUri);
    if (token != null && token.isNotEmpty) {
      _isDuplicateDeepLink(initialUri);
      await ApiService.activateToken(token);
      ApiService.markPendingInitialImportNotice();
    }
  }

  try {
    appLinks?.uriLinkStream.listen((uri) {
      unawaited(_handleIncomingUri(uri));
    });
  } catch (e) {
    VpnService.logStructured(
      'Ошибка инициализации deep links',
      level: LogLevel.warn,
      tag: 'App',
      category: LogCategory.system,
      fields: {'error': e.toString()},
    );
  }
}

void _showDeepLinkFeedback(UserProfile prof, {bool tunnelRestarted = false}) {
  final messenger = LinkpcApp.scaffoldMessengerKey.currentState;
  if (messenger == null) return;
  messenger.hideCurrentSnackBar();
  if (prof.isBlocked) {
    messenger.showSnackBar(
      SnackBar(
        backgroundColor: AppColors.error,
        duration: const Duration(seconds: 4),
        content: Text(
          '${prof.blockTitle}: ${prof.blockMessage}',
          style: const TextStyle(color: Colors.white, fontSize: 12),
        ),
      ),
    );
    return;
  }
  messenger.showSnackBar(
    SnackBar(
      duration: const Duration(seconds: 3),
      content: Text(
        tunnelRestarted
            ? 'Профиль «${prof.clientName}» импортирован, туннель перезапущен'
            : 'Профиль «${prof.clientName}» успешно импортирован',
      ),
    ),
  );
}

void _showDeepLinkErrorSnackBar(String message) {
  final messenger = LinkpcApp.scaffoldMessengerKey.currentState;
  if (messenger == null) return;
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(
    SnackBar(
      backgroundColor: AppColors.error,
      duration: const Duration(seconds: 4),
      content: Text(
        'Ошибка импорта подписки: $message',
        style: const TextStyle(color: Colors.white, fontSize: 12),
      ),
    ),
  );
}

Future<void> _handleIncomingUri(Uri uri) async {
  if (uri.scheme.toLowerCase() != 'linkpc') return;
  final clean = ApiService.extractTokenFromUri(uri);
  if (clean == null || clean.isEmpty) return;
  if (_isDuplicateDeepLink(uri)) return;

  final wasTunnelActive = VpnService.status.isConnected ||
      VpnService.status == VpnStatus.connecting;

  await ApiService.activateToken(clean);
  unawaited(VpnService.showDesktopWindow());
  LinkpcApp.navigatorKey.currentState?.popUntil((route) => route.isFirst);

  try {
    final prof = await ApiService.fetchProfile(clean);
    var restarted = false;
    if (!prof.isBlocked &&
        wasTunnelActive &&
        VpnService.hasUsableProxyOutbound(prof.rawSingboxConfig)) {
      await VpnService.stopTunnel();
      await Future.delayed(const Duration(milliseconds: 500));
      await VpnService.startTunnel(
        prof.rawSingboxConfig,
        routingMode: StorageService.getRoutingMode(),
      );
      restarted = true;
    }
    _showDeepLinkFeedback(prof, tunnelRestarted: restarted);
  } on StaleProfileFetchException {
    // Superseded by a newer subscription import
  } catch (err) {
    VpnService.logStructured(
      'Ошибка обработки deep link подписки',
      level: LogLevel.warn,
      tag: 'App',
      category: LogCategory.telemetry,
      fields: {'error': err.toString()},
    );
    _showDeepLinkErrorSnackBar(
      err.toString().replaceFirst('Exception: ', ''),
    );
  }
}
