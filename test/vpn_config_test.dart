import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:linkpc/core/constants/app_constants.dart';
import 'package:linkpc/core/models/user_profile.dart';
import 'package:linkpc/core/services/api_service.dart';
import 'package:linkpc/core/services/storage_service.dart';
import 'package:linkpc/core/services/vpn_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ControlledHttpClient extends http.BaseClient {
  final Future<http.Response> Function(http.BaseRequest request) _handler;

  _ControlledHttpClient(this._handler);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final resp = await _handler(request);
    return http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode(resp.body)),
      resp.statusCode,
      headers: resp.headers,
      request: request,
    );
  }
}

void main() {
  group('VpnService.prepareConfig network optimizations', () {
    test('preserves DoH https for IP dns-remote and sets expanded DNS cache', () {
      final raw = jsonEncode({
        'dns': {
          'servers': [
            {'tag': 'dns-remote', 'type': 'https', 'server': '1.1.1.1', 'path': '/dns-query'},
            {'tag': 'dns-direct', 'type': 'udp', 'server': '77.88.8.8'},
          ],
          'rules': [],
        },
        'outbounds': [
          {
            'tag': 'proxy',
            'type': 'vless',
            'transport': {'type': 'http', 'path': '/xhttp'},
          },
          {'tag': 'direct', 'type': 'direct'},
        ],
        'route': {
          'rules': [
            {'port': 53, 'action': 'hijack-dns'},
          ],
        },
      });

      final prepared = jsonDecode(
        VpnService.prepareConfig(raw, routingMode: AppConstants.routeModeSmart),
      ) as Map<String, dynamic>;

      final dns = prepared['dns'] as Map<String, dynamic>;
      expect(dns['disable_cache'], false);
      expect(dns['cache_capacity'], 4096);
      expect(dns['independent_cache'], true);

      final servers = dns['servers'] as List<dynamic>;
      final remote = servers.first as Map<String, dynamic>;
      expect(remote['type'], 'https');
      expect(remote['path'], '/dns-query');

      final outbounds = prepared['outbounds'] as List<dynamic>;
      final vless = outbounds.first as Map<String, dynamic>;
      expect(vless['tcp_keep_alive'], '30s');
      expect(vless['tcp_keep_alive_interval'], '15s');
      expect(vless['connect_timeout'], '10s');
      expect((vless['transport'] as Map<String, dynamic>)['idle_timeout'], '15s');
      expect((vless['transport'] as Map<String, dynamic>)['ping_timeout'], '15s');

      final routeRules = (prepared['route']['rules'] as List).cast<Map<String, dynamic>>();
      expect(
        routeRules.any((r) => r['action'] == 'hijack-dns' && r['protocol'] == 'dns'),
        isTrue,
      );
      expect(
        routeRules.any((r) => r['action'] == 'hijack-dns' && r['port'] == 53 && r['protocol'] == null),
        isFalse,
      );

      final cacheFile = (prepared['experimental'] as Map<String, dynamic>)['cache_file'] as Map<String, dynamic>;
      expect(cacheFile['enabled'], true);
      expect(cacheFile['store_rdrc'], true);
      expect(cacheFile['path'], 'cache.db');
    });

    test('uses custom cacheFilePath when provided', () {
      final raw = jsonEncode({
        'dns': {'servers': [], 'rules': []},
        'outbounds': [],
        'route': {'rules': []},
      });

      final prepared = jsonDecode(
        VpnService.prepareConfig(
          raw,
          routingMode: AppConstants.routeModeAll,
          cacheFilePath: '/tmp/linkpc/cache.db',
        ),
      ) as Map<String, dynamic>;

      final cacheFile = (prepared['experimental'] as Map<String, dynamic>)['cache_file'] as Map<String, dynamic>;
      expect(cacheFile['enabled'], true);
      expect(cacheFile['store_rdrc'], true);
      expect(cacheFile['path'], '/tmp/linkpc/cache.db');
    });

    test('injects h2mux multiplex defaults for vless httpupgrade outbounds', () {
      final raw = jsonEncode({
        'dns': {'servers': [], 'rules': []},
        'outbounds': [
          {
            'tag': 'proxy',
            'type': 'vless',
            'transport': {'type': 'httpupgrade', 'path': '/xhttp'},
          },
        ],
        'route': {'rules': []},
      });

      final prepared = jsonDecode(
        VpnService.prepareConfig(raw, routingMode: AppConstants.routeModeSmart),
      ) as Map<String, dynamic>;

      final vless = (prepared['outbounds'] as List).first as Map<String, dynamic>;
      expect((vless['transport'] as Map<String, dynamic>)['path'], '/xhttp-up');
      final mux = vless['multiplex'] as Map<String, dynamic>;
      expect(mux['enabled'], true);
      expect(mux['protocol'], 'h2mux');
      expect(mux['max_connections'], 4);
      expect(mux['min_streams'], 4);
      expect(mux['padding'], false);

      final routeRules = (prepared['route']['rules'] as List).cast<Map<String, dynamic>>();
      expect(
        routeRules.any((r) => r['network'] == 'udp' && r['port'] == 443 && r['action'] == 'reject'),
        isFalse,
      );
      expect(
        routeRules.any((r) => r['protocol'] == 'quic' && r['action'] == 'reject'),
        isFalse,
      );
    });

    test('keeps UDP dns-remote when routed through h2mux outbound', () {
      final raw = jsonEncode({
        'dns': {
          'servers': [
            {'tag': 'dns-remote', 'type': 'udp', 'server': '1.1.1.1', 'detour': 'proxy'},
          ],
          'rules': [],
        },
        'outbounds': [
          {
            'tag': 'proxy',
            'type': 'vless',
            'transport': {'type': 'httpupgrade', 'path': '/xhttp-up'},
          },
        ],
        'route': {'rules': []},
      });

      final prepared = jsonDecode(
        VpnService.prepareConfig(raw, routingMode: AppConstants.routeModeSmart),
      ) as Map<String, dynamic>;

      final remote = (prepared['dns']['servers'] as List).first as Map<String, dynamic>;
      expect(remote['type'], 'udp');
      expect(remote['server'], '1.1.1.1');

      final preparedNoAdBlock = jsonDecode(
        VpnService.prepareConfig(
          raw,
          routingMode: AppConstants.routeModeSmart,
          enableAdBlock: false,
        ),
      ) as Map<String, dynamic>;
      final remoteClean = (preparedNoAdBlock['dns']['servers'] as List).first as Map<String, dynamic>;
      expect(remoteClean['type'], 'udp');
      expect(remoteClean['server'], '1.0.0.1');
    });

    test('strips server RU direct rules in route_all mode while preserving panel and server bypasses', () {
      final raw = jsonEncode({
        'dns': {
          'servers': [
            {'tag': 'dns-remote', 'type': 'udp', 'server': '1.1.1.1', 'detour': 'proxy'},
            {'tag': 'dns-direct', 'type': 'udp', 'server': '77.88.8.8'},
          ],
          'rules': [
            {'domain': ['vless.linkpc.net'], 'server': 'dns-direct'},
            {'domain_suffix': ['ru', 'yandex.ru'], 'server': 'dns-direct'},
            {'domain_keyword': ['yandex'], 'server': 'dns-direct'},
          ],
        },
        'outbounds': [
          {
            'tag': 'proxy',
            'type': 'vless',
            'transport': {'type': 'httpupgrade', 'path': '/xhttp-up'},
          },
          {'tag': 'direct', 'type': 'direct'},
        ],
        'route': {
          'rules': [
            {'domain': ['vless.linkpc.net'], 'outbound': 'direct'},
            {'domain_suffix': ['ru', 'yandex.ru'], 'outbound': 'direct'},
            {'domain_keyword': ['yandex'], 'outbound': 'direct'},
            {'ip_cidr': ['188.120.249.117/32'], 'outbound': 'direct'},
          ],
        },
      });

      final preparedAll = jsonDecode(
        VpnService.prepareConfig(raw, routingMode: AppConstants.routeModeAll),
      ) as Map<String, dynamic>;

      final dnsRules = (preparedAll['dns']['rules'] as List).cast<Map<String, dynamic>>();
      expect(dnsRules.any((r) => r['domain_suffix'] != null || r['domain_keyword'] != null), isFalse);
      expect(dnsRules.any((r) => r['domain'] is List && (r['domain'] as List).contains('vless.linkpc.net')), isTrue);

      final routeRules = (preparedAll['route']['rules'] as List).cast<Map<String, dynamic>>();
      expect(
        routeRules.any((r) => r['outbound'] == 'direct' && (r['domain_suffix'] != null || r['domain_keyword'] != null)),
        isFalse,
      );
      expect(
        routeRules.any((r) => r['outbound'] == 'direct' && r['domain'] is List && (r['domain'] as List).contains('vless.linkpc.net')),
        isTrue,
      );
      expect(
        routeRules.any((r) => r['outbound'] == 'direct' && r['ip_cidr'] is List && (r['ip_cidr'] as List).contains('188.120.249.117/32')),
        isTrue,
      );
    });

    test('attaches domain_resolver to hostname DoH dns-remote and upgrades public UDP remote DNS to TCP', () {
      final rawWithHostDoh = jsonEncode({
        'dns': {
          'servers': [
            {'tag': 'dns-remote', 'type': 'https', 'server': 'dns.google', 'path': '/dns-query'},
            {'tag': 'dns-direct', 'type': 'udp', 'server': '77.88.8.8'},
          ],
          'rules': [],
        },
        'outbounds': [],
        'route': {'rules': []},
      });

      final preparedHost = jsonDecode(
        VpnService.prepareConfig(rawWithHostDoh, routingMode: AppConstants.routeModeSmart),
      ) as Map<String, dynamic>;
      final remoteHost = (preparedHost['dns']['servers'] as List).first as Map<String, dynamic>;
      expect(remoteHost['type'], 'https');
      expect(remoteHost['domain_resolver'], 'dns-direct');

      final rawWithUdp = jsonEncode({
        'dns': {
          'servers': [
            {'tag': 'dns-remote', 'type': 'udp', 'server': '1.1.1.1'},
          ],
          'rules': [],
        },
        'outbounds': [],
        'route': {'rules': []},
      });

      final preparedUdp = jsonDecode(
        VpnService.prepareConfig(rawWithUdp, routingMode: AppConstants.routeModeAll),
      ) as Map<String, dynamic>;
      final remoteUdp = (preparedUdp['dns']['servers'] as List).first as Map<String, dynamic>;
      expect(remoteUdp['type'], 'tcp');
    });

    test('injects clash_api controller and secret when provided for desktop telemetry', () {
      final raw = jsonEncode({
        'dns': {'servers': [], 'rules': []},
        'outbounds': [],
        'route': {'rules': []},
      });

      final prepared = jsonDecode(
        VpnService.prepareConfig(
          raw,
          routingMode: AppConstants.routeModeSmart,
          clashApiController: '127.0.0.1:19090',
          clashApiSecret: 'test-secret-token',
        ),
      ) as Map<String, dynamic>;

      final clashApi = (prepared['experimental'] as Map<String, dynamic>)['clash_api']
          as Map<String, dynamic>;
      expect(clashApi['external_controller'], '127.0.0.1:19090');
      expect(clashApi['secret'], 'test-secret-token');
    });

    test('injects tun-in with mixed stack on desktop, gvisor on mobile, and short-circuits IPv6 NCSI probes', () {
      final raw = jsonEncode({
        'dns': {'servers': [], 'rules': []},
        'outbounds': [],
        'route': {'rules': []},
      });

      final preparedDesktop = jsonDecode(
        VpnService.prepareConfig(
          raw,
          routingMode: AppConstants.routeModeSmart,
          forceTunForTest: true,
          isMobileOverride: false,
        ),
      ) as Map<String, dynamic>;

      final inbounds = (preparedDesktop['inbounds'] as List).cast<Map<String, dynamic>>();
      expect(inbounds.any((i) => i['type'] == 'mixed' && i['listen_port'] == 2080), isTrue);
      final desktopTun = inbounds.firstWhere((i) => i['type'] == 'tun');
      expect(desktopTun['tag'], 'tun-in');
      expect(desktopTun['stack'], 'mixed');
      expect(desktopTun['mtu'], 1500);
      expect(desktopTun['auto_route'], true);
      expect(desktopTun['strict_route'], false);
      expect(desktopTun['endpoint_independent_nat'], true);
      expect(desktopTun['address'], ['172.19.0.1/30']);

      final dnsRules = (preparedDesktop['dns']['rules'] as List).cast<Map<String, dynamic>>();
      expect(
        dnsRules.any((r) =>
            r['action'] == 'predefined' &&
            r['rcode'] == 'NOERROR' &&
            r['domain'] is List &&
            (r['domain'] as List).contains('ipv6.msftncsi.com') &&
            (r['domain'] as List).contains('ipv6.msftconnecttest.com')),
        isTrue,
      );

      final preparedMobile = jsonDecode(
        VpnService.prepareConfig(
          raw,
          routingMode: AppConstants.routeModeSmart,
          forceTunForTest: true,
          isMobileOverride: true,
        ),
      ) as Map<String, dynamic>;
      final mobileTun = (preparedMobile['inbounds'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((i) => i['type'] == 'tun');
      expect(mobileTun['stack'], 'gvisor');
      expect(mobileTun['mtu'], 1400);
    });

    test('builds valid AppleScript without unescaped quotes for macOS TUN setup', () {
      final script = VpnService.buildMacOsTunSetupAppleScript(
        "/Users/test user/O'Brien/linkpc.app/Contents/MacOS/sing-box",
      );

      expect(script.startsWith('do shell script "'), isTrue);
      expect(script.endsWith('" with administrator privileges'), isTrue);

      final inner = script.substring(
        'do shell script "'.length,
        script.length - '" with administrator privileges'.length,
      );
      expect(RegExp(r'(?<!\\)"').hasMatch(inner), isFalse);
      expect(inner.contains(r"printf '%s\\n'"), isTrue);
      expect(inner.contains('/etc/sudoers.d/linkpc'), isTrue);
    });

    test('replaces Russian DNS servers and bypass rules with non-Russian DNS', () {
      final raw = jsonEncode({
        'dns': {
          'servers': [
            {'tag': 'dns-remote', 'type': 'https', 'server': '1.1.1.1', 'path': '/dns-query'},
            {'tag': 'dns-direct', 'type': 'udp', 'server': '77.88.8.8'},
            {'tag': 'dns-local', 'type': 'local'},
          ],
          'rules': [],
        },
        'outbounds': [
          {'tag': 'proxy', 'type': 'vless'},
          {'tag': 'direct', 'type': 'direct'},
        ],
        'route': {
          'rules': [
            {'ip_cidr': ['77.88.8.8/32', '77.88.8.1/32'], 'outbound': 'direct'},
          ],
        },
      });

      final prepared = jsonDecode(
        VpnService.prepareConfig(raw, routingMode: AppConstants.routeModeSmart),
      ) as Map<String, dynamic>;

      final servers = (prepared['dns']['servers'] as List).cast<Map<String, dynamic>>();
      final directSrv = servers.firstWhere((s) => s['tag'] == 'dns-direct');
      final localSrv = servers.firstWhere((s) => s['tag'] == 'dns-local');
      expect(directSrv['server'], '8.8.8.8');
      expect(localSrv['server'], '8.8.8.8');
      expect(
        servers.any((s) => (s['server']?.toString() ?? '').contains('77.88.8.')),
        isFalse,
      );

      final routeRules = (prepared['route']['rules'] as List).cast<Map<String, dynamic>>();
      expect(
        routeRules.any((r) =>
            r['ip_cidr'] is List &&
            ((r['ip_cidr'] as List).contains('77.88.8.8/32') ||
                (r['ip_cidr'] as List).contains('77.88.8.1/32'))),
        isFalse,
      );
      expect(
        routeRules.any((r) =>
            r['outbound'] == 'direct' &&
            r['ip_cidr'] is List &&
            (r['ip_cidr'] as List).contains('8.8.8.8/32')),
        isTrue,
      );
      expect(prepared['dns']['final'], 'dns-remote');
    });

    test('sets dns.final to dns-remote when raw config omits it or sets dns-direct', () {
      final raw = jsonEncode({
        'dns': {
          'servers': [
            {'tag': 'dns-remote', 'type': 'https', 'server': '1.1.1.1', 'path': '/dns-query'},
            {'tag': 'dns-direct', 'type': 'udp', 'server': '8.8.8.8'},
          ],
          'final': 'dns-direct',
          'rules': [],
        },
        'outbounds': [
          {'tag': 'proxy', 'type': 'vless'},
          {'tag': 'direct', 'type': 'direct'},
        ],
        'route': {'rules': []},
      });

      final prepared = jsonDecode(
        VpnService.prepareConfig(raw, routingMode: AppConstants.routeModeAll),
      ) as Map<String, dynamic>;

      expect(prepared['dns']['final'], 'dns-remote');
    });

    test('sets systemDnsAddress to 8.8.8.8 and builds PowerShell 5.1 compatible DNS scripts', () {
      expect(VpnService.systemDnsAddress, '8.8.8.8');

      expect(
        VpnService.parseMacOsDnsOutput("There aren't any DNS Servers set on Wi-Fi."),
        ['Empty'],
      );
      expect(
        VpnService.parseMacOsDnsOutput('8.8.8.8\n172.19.0.2\n1.1.1.1\n'),
        ['8.8.8.8', '1.1.1.1'],
      );
      expect(
        VpnService.parseMacOsDnsOutput('172.19.0.2\n'),
        ['Empty'],
      );

      final setScript = VpnService.buildWindowsSetSystemDnsScript();
      expect(setScript.contains('Get-NetAdapter'), isTrue);
      expect(setScript.contains('Set-DnsClientServerAddress'), isTrue);
      expect(setScript.contains('Clear-DnsClientCache'), isTrue);
      expect(setScript.contains('LINKPC_DNS_BACKUP_PATH'), isTrue);
      expect(setScript.contains('LINKPC_TARGET_DNS'), isTrue);
      expect(setScript.contains('-AsHashtable'), isFalse);

      final restoreScript = VpnService.buildWindowsRestoreSystemDnsScript();
      expect(restoreScript.contains('Get-NetAdapter'), isTrue);
      expect(restoreScript.contains('Set-DnsClientServerAddress'), isTrue);
      expect(restoreScript.contains('-ResetServerAddresses'), isTrue);
      expect(restoreScript.contains('Clear-DnsClientCache'), isTrue);
      expect(restoreScript.contains('LINKPC_DNS_BACKUP_PATH'), isTrue);
      expect(restoreScript.contains('-AsHashtable'), isFalse);
    });

    test('always ensures direct DNS and route bypass for subscription panel host in Full Tunnel', () {
      final raw = jsonEncode({
        'dns': {
          'servers': [
            {'tag': 'dns-remote', 'type': 'udp', 'server': '1.1.1.1', 'detour': 'proxy'},
            {'tag': 'dns-direct', 'type': 'udp', 'server': '8.8.8.8'},
          ],
          'rules': [],
        },
        'outbounds': [
          {'tag': 'proxy', 'type': 'vless'},
          {'tag': 'direct', 'type': 'direct'},
        ],
        'route': {'rules': []},
      });

      final prepared = jsonDecode(
        VpnService.prepareConfig(raw, routingMode: AppConstants.routeModeAll),
      ) as Map<String, dynamic>;

      final dnsRules = (prepared['dns']['rules'] as List).cast<Map<String, dynamic>>();
      expect(
        dnsRules.any((r) =>
            r['server'] == 'dns-direct' &&
            r['domain'] is List &&
            (r['domain'] as List).contains('vless.linkpc.net')),
        isTrue,
      );

      final routeRules = (prepared['route']['rules'] as List).cast<Map<String, dynamic>>();
      expect(
        routeRules.any((r) =>
            r['outbound'] == 'direct' &&
            r['domain'] is List &&
            (r['domain'] as List).contains('vless.linkpc.net')),
        isTrue,
      );
    });

    test('strips unsupported top-level version and panel metadata fields from sing-box config', () {
      final raw = jsonEncode({
        r'$schema': 'https://sing-box.sagernet.org/schema.json',
        'version': 1,
        'remarks': 'VLESS - Infinity',
        'meta': {'panel': 'vless-panel'},
        'dns': {
          'servers': [
            {'tag': 'dns-remote', 'type': 'udp', 'server': '1.1.1.1', 'detour': 'proxy'},
            {'tag': 'dns-direct', 'type': 'udp', 'server': '8.8.8.8'},
          ],
          'rules': [],
        },
        'outbounds': [
          {
            'tag': 'proxy',
            'type': 'vless',
            'transport': {'type': 'httpupgrade', 'path': '/xhttp-up'},
          },
          {'tag': 'direct', 'type': 'direct'},
        ],
        'route': {'rules': []},
      });

      final prepared = jsonDecode(
        VpnService.prepareConfig(raw, routingMode: AppConstants.routeModeSmart),
      ) as Map<String, dynamic>;

      expect(prepared.containsKey('version'), isFalse);
      expect(prepared.containsKey('remarks'), isFalse);
      expect(prepared.containsKey('meta'), isFalse);
      expect(prepared[r'$schema'], 'https://sing-box.sagernet.org/schema.json');
      expect(prepared['outbounds'], isA<List>());
      expect(prepared['dns'], isA<Map>());
      expect(prepared['route'], isA<Map>());
      expect(prepared['experimental'], isA<Map>());
    });
  });

  group('Subscription quota, expiration, and suspension detection', () {
    test('detects traffic exhaustion and preserves real client name from Profile-Title', () {
      final disabledBody = jsonEncode({
        'version': 1,
        'outbounds': [
          {'type': 'block', 'tag': 'block'},
        ],
      });

      expect(VpnService.hasUsableProxyOutbound(disabledBody), isFalse);

      final profile = ApiService.parseSubscriptionResponse(
        token: 'a741eb322c3895821c5abdd4fe78b7b4',
        statusCode: 200,
        body: disabledBody,
        headers: {
          'Subscription-Userinfo':
              'upload=39228193999; download=175520753995; total=214748364800; expire=1798142833',
          'Profile-Title': 'VLESS - Infinity',
        },
        now: DateTime(2026, 12, 20, 13, 15),
      );

      expect(profile.isBlocked, isTrue);
      expect(profile.isTrafficExhausted, isTrue);
      expect(profile.issue, SubscriptionIssue.trafficExhausted);
      expect(profile.clientName, 'Infinity');
      expect(profile.remainingGb, 0.0);
      expect(profile.rawSingboxConfig, isEmpty);
      expect(profile.blockTitle, 'ЛИМИТ ТРАФИКА ИСЧЕРПАН');
    });

    test('detects expired and admin-disabled subscriptions distinctly', () {
      final disabledBody = jsonEncode({
        'version': 1,
        'outbounds': [
          {'type': 'block', 'tag': 'block'},
        ],
      });

      final expired = ApiService.parseSubscriptionResponse(
        token: 'tok1',
        statusCode: 200,
        body: disabledBody,
        headers: {
          'subscription-userinfo':
              'upload=1024; download=2048; total=107374182400; expire=1700000000',
          'profile-title': 'base64:${base64.encode(utf8.encode('VLESS - Клиент'))}',
        },
        now: DateTime(2026, 12, 20),
      );
      expect(expired.isBlocked, isTrue);
      expect(expired.isExpired, isTrue);
      expect(expired.issue, SubscriptionIssue.expired);
      expect(expired.clientName, 'Клиент');
      expect(expired.blockTitle, 'СРОК ПОДПИСКИ ИСТЕК');

      final suspended = ApiService.parseSubscriptionResponse(
        token: 'tok2',
        statusCode: 200,
        body: disabledBody,
        headers: {
          'subscription-userinfo':
              'upload=1024; download=2048; total=107374182400; expire=1893456000',
          'profile-title': 'VLESS - TestUser',
        },
        now: DateTime(2026, 12, 20),
      );
      expect(suspended.isBlocked, isTrue);
      expect(suspended.isTrafficExhausted, isFalse);
      expect(suspended.isExpired, isFalse);
      expect(suspended.issue, SubscriptionIssue.disabled);
      expect(suspended.blockTitle, 'ПОДПИСКА ПРИОСТАНОВЛЕНА');
    });

    test('handles unlimited active subscription and deleted 404 subscription', () {
      final activeBody = jsonEncode({
        'outbounds': [
          {'type': 'vless', 'tag': 'Infinity - XHTTP'},
          {'type': 'direct', 'tag': 'direct'},
        ],
      });

      expect(VpnService.hasUsableProxyOutbound(activeBody), isTrue);

      final unlimited = ApiService.parseSubscriptionResponse(
        token: 'tok3',
        statusCode: 200,
        body: activeBody,
        headers: {
          'subscription-userinfo': 'upload=1073741824; download=2147483648; expire=2147483647',
        },
        now: DateTime(2026, 12, 20),
      );
      expect(unlimited.isBlocked, isFalse);
      expect(unlimited.hasTrafficLimit, isFalse);
      expect(unlimited.expiresAt, isNull);
      expect(unlimited.rawSingboxConfig, activeBody);

      final notFound = ApiService.parseSubscriptionResponse(
        token: 'tok4',
        statusCode: 404,
        body: 'Subscription not found',
        headers: const {},
      );
      expect(notFound.isBlocked, isTrue);
      expect(notFound.issue, SubscriptionIssue.notFound);

      expect(
        () => ApiService.parseSubscriptionResponse(
          token: 'tok4',
          statusCode: 404,
          body: 'Subscription not found',
          headers: const {},
          rejectNotFound: true,
        ),
        throwsException,
      );
    });
  });

  group('Deep link parsing and stale token race protection', () {
    test('normalizes subscription URLs, deep links, quotes, and query parameters', () {
      const expected = 'a741eb322c3895821c5abdd4fe78b7b4';

      expect(
        ApiService.extractTokenFromUri(
          Uri.parse(
            'linkpc://sub?url=https%3A%2F%2Fvless.linkpc.net%2Fsub%2F$expected',
          ),
        ),
        expected,
      );
      expect(
        ApiService.extractTokenFromUri(
          Uri.parse('linkpc://import?token=$expected'),
        ),
        expected,
      );
      expect(
        ApiService.normalizeToken(
          '"linkpc://sub?url=https%3A%2F%2Fvless.linkpc.net%2Fsub%2F$expected"',
        ),
        expected,
      );
      expect(
        ApiService.normalizeToken(
          'https://vless.linkpc.net/sub/$expected?format=singbox#Infinity',
        ),
        expected,
      );
      expect(ApiService.normalizeToken('  $expected  '), expected);
    });

    test('in-flight old token fetch cannot overwrite newly activated deep-link token', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const oldToken = '581730588c0d1a0be69c1bdbead04691';
      const newToken = 'a741eb322c3895821c5abdd4fe78b7b4';

      SharedPreferences.setMockInitialValues({
        AppConstants.prefUserToken: oldToken,
      });
      await StorageService.init();
      await StorageService.saveToken(oldToken);
      ApiService.resetStateForTest();

      final oldCompleter = Completer<http.Response>();
      final staleFuture = expectLater(
        ApiService.fetchProfile(
          oldToken,
          httpClient: _ControlledHttpClient((_) => oldCompleter.future),
        ),
        throwsA(isA<StaleProfileFetchException>()),
      );

      final activeNewBody = jsonEncode({
        'outbounds': [
          {'type': 'vless', 'tag': 'Infinity - XHTTP'},
          {'type': 'direct', 'tag': 'direct'},
        ],
      });

      final imported = await ApiService.activateToken(
        'linkpc://sub?url=https%3A%2F%2Fvless.linkpc.net%2Fsub%2F$newToken',
      );
      expect(imported, newToken);
      expect(StorageService.getToken(), newToken);

      final freshProfile = await ApiService.fetchProfile(
        newToken,
        httpClient: _ControlledHttpClient(
          (_) async => http.Response(
            activeNewBody,
            200,
            headers: const {'Profile-Title': 'VLESS - Infinity'},
          ),
        ),
      );
      expect(freshProfile.token, newToken);
      expect(freshProfile.isBlocked, isFalse);

      // Complete stale request after new deep-link import finished
      oldCompleter.complete(
        http.Response('Subscription not found', 404),
      );

      await staleFuture;
      expect(StorageService.getToken(), newToken);
      expect(StorageService.getCachedConfig(), activeNewBody);
    });
  });
}
