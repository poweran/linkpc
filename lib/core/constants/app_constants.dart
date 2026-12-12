class AppConstants {
  static const String appName = 'linkpc';

  /// Injected at compile-time via: flutter build ... --dart-define=APP_VERSION=v1.0.20
  /// Defaults to latest tag if not provided during build
  static const String rawVersion = String.fromEnvironment('APP_VERSION', defaultValue: 'v1.0.109');

  /// Clean semantic version without 'v' prefix (e.g. '1.0.17')
  static String get appVersion =>
      rawVersion.startsWith('v') ? rawVersion.substring(1) : rawVersion;

  /// Display version with 'v' prefix for UI tags and badges (e.g. 'v1.0.17')
  static String get displayVersion =>
      rawVersion.startsWith('v') ? rawVersion : 'v$rawVersion';

  static const String appTagline = 'HIGH-SPEED SECURE GATEWAY';

  // Endpoints
  static const String defaultBaseUrl = 'https://vless.linkpc.net';
  static const String subscriptionPath = '/sub/';
  static const String apiMePath = '/api/user/me';
  static const String pingTargetHost = 'vless.linkpc.net';
  static const String supportTelegram = 'https://t.me/InfinitySupport';
  static const String webCabinetUrl = 'https://vless.linkpc.net/cabinet';
  static const String githubOwner = 'poweran';
  static const String githubRepo = 'linkpc';
  static const String githubReleasesApiUrl =
      'https://api.github.com/repos/$githubOwner/$githubRepo/releases?per_page=15';
  static const String githubLatestReleaseUrl =
      'https://github.com/$githubOwner/$githubRepo/releases/latest';

  // Method Channels (Flutter <-> Native libbox / Desktop)
  static const String tunnelChannel = 'net.linkpc.client/tunnel';
  static const String eventChannel = 'net.linkpc.client/events';
  static const String updateChannel = 'net.linkpc.client/update';
  static const String macOsChannel = 'net.linkpc.client/macos';
  static const String windowsChannel = 'net.linkpc.client/windows';

  // Preferences Keys
  static const String prefUserToken = 'linkpc_user_token';
  static const String prefSubUrl = 'linkpc_sub_url';
  static const String prefRoutingMode = 'linkpc_routing_mode';
  static const String prefAdBlock = 'linkpc_ad_block';
  static const String prefAutoConnect = 'linkpc_auto_connect';
  static const String prefAutoUpdate = 'linkpc_auto_update';
  static const String prefLastUpdateCheck = 'linkpc_last_update_check';
  static const String prefCachedConfig = 'linkpc_cached_config';
  static const String prefLastPing = 'linkpc_last_ping';
  static const String prefDesktopMode = 'linkpc_desktop_mode';
  static const String prefLogsGroupSimilar = 'linkpc_logs_group_similar';
  static const String prefLogsGroupTimeline = 'linkpc_logs_group_timeline';
  static const String prefLogsCompactMode = 'linkpc_logs_compact_mode';
  static const String prefLogsFoldContext = 'linkpc_logs_fold_context';

  // Desktop Network Modes
  static const String desktopModeTun = 'tun';     // System-wide VPN (TUN, like Hiddify)
  static const String desktopModeProxy = 'proxy'; // System Proxy (Browsers only)

  // macOS Helper Paths
  static const String macOsHelperBinary = '/usr/local/bin/linkpc-sing-box';

  // Routing Modes
  static const String routeModeSmart = 'smart_ru_direct'; // Bypass Russian traffic
  static const String routeModeAll = 'route_all';         // Route all traffic through tunnel
}
