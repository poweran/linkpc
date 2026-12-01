import 'package:flutter_test/flutter_test.dart';
import 'package:linkpc/core/models/log_entry.dart';

void main() {
  group('LogEntry parsing & serialization', () {
    test('parses JSON structured line and preserves fields', () {
      const jsonLine =
          '{"ts":"2026-11-30T15:05:12.345Z","level":"warn","category":"network","tag":"TUN","msg":"MTU adjusted","fields":{"mtu":1400,"fd":42}}';

      final entry = LogEntry.parse(jsonLine);

      expect(entry.level, LogLevel.warn);
      expect(entry.category, LogCategory.network);
      expect(entry.tag, 'TUN');
      expect(entry.message, 'MTU adjusted');
      expect(entry.fields['mtu'], 1400);
      expect(entry.fields['fd'], 42);

      final roundTrip = LogEntry.fromMap(entry.toJson());
      expect(roundTrip.level, LogLevel.warn);
      expect(roundTrip.category, LogCategory.network);
      expect(roundTrip.tag, 'TUN');
      expect(roundTrip.message, 'MTU adjusted');
      expect(roundTrip.fields['mtu'], 1400);
    });

    test('parses sing-box stdout line with ANSI escape codes and connection context', () {
      const sbLine =
          '\x1B[36m+0400 2026-11-30 19:01:02 INFO [12345 12ms] inbound/tun[tun-in]: inbound connection to google.com:443\x1B[0m';

      final entry = LogEntry.parse(sbLine, defaultTag: 'box');

      expect(entry.level, LogLevel.info);
      expect(entry.category, LogCategory.network);
      expect(entry.tag, 'box');
      expect(entry.fields['conn'], '12345');
      expect(entry.fields['elapsed'], '12ms');
      expect(entry.fields['component'], 'inbound/tun[tun-in]');
      expect(entry.message, 'inbound connection to google.com:443');
    });

    test('reclassifies sing-box network components from box tag into network category', () {
      const dnsLine =
          '{"ts":"2026-11-30T15:33:26.883Z","level":"info","category":"core","tag":"box","msg":"INFO[0016] [101 1ms] dns: exchanged A google.com. -> 142.250.74.46"}';
      const outboundLine =
          '{"ts":"2026-11-30T15:33:27.000Z","level":"info","category":"core","tag":"box","msg":"outbound connection to 142.250.74.46:443","fields":{"component":"outbound/vless[proxy]"}}';
      const routerLine =
          '{"ts":"2026-11-30T15:33:27.100Z","level":"info","category":"core","tag":"box","msg":"INFO[0016] [102 2ms] router: found package name: com.google.android.gms"}';

      expect(LogEntry.parse(dnsLine).category, LogCategory.network);
      expect(LogEntry.parse(outboundLine).category, LogCategory.network);
      expect(LogEntry.parse(routerLine).category, LogCategory.core);
    });

    test('does not classify DNS NOERROR as error level', () {
      final entry = LogEntry.parse('[19:01:02.100][box] dns: exchange google.com A -> NOERROR');

      expect(entry.level, LogLevel.info);
      expect(entry.category, LogCategory.network);
      expect(entry.tag, 'box');
    });

    test('corrects sing-box INFO prefix in JSON map even if stored level was error', () {
      const jsonLine =
          '{"ts":"2026-11-30T15:33:26.883Z","level":"error","category":"core","tag":"box","msg":"INFO[0016] [4289145957 2ms] router: found package name: com.google.android.gsf, com.google.android.gms"}';

      final entry = LogEntry.parse(jsonLine);

      expect(entry.level, LogLevel.info);
      expect(entry.category, LogCategory.core);
      expect(entry.tag, 'box');
      expect(entry.fields['tick'], '0016');
      expect(entry.fields['conn'], '4289145957');
      expect(entry.fields['elapsed'], '2ms');
      expect(entry.fields['component'], 'router');
      expect(entry.message, 'found package name: com.google.android.gsf, com.google.android.gms');
    });

    test('parses legacy bracketed SpeedTest log string', () {
      final entry = LogEntry.parse('[SpeedTest]: Ошибка скачивания https://example.com -> timeout');

      expect(entry.level, LogLevel.error);
      expect(entry.category, LogCategory.telemetry);
      expect(entry.tag, 'SpeedTest');
      expect(entry.message, 'Ошибка скачивания https://example.com -> timeout');
    });
  });

  group('LogEntry filtering & search', () {
    final entries = [
      LogEntry(
        level: LogLevel.info,
        category: LogCategory.network,
        tag: 'TUN',
        message: 'TUN интерфейс создан',
        fields: {'mtu': 1400, 'interface': 'wlan0'},
      ),
      LogEntry(
        level: LogLevel.error,
        category: LogCategory.core,
        tag: 'box',
        message: 'outbound dial timeout',
        fields: {'component': 'outbound/vless[proxy]', 'host': 'vless.linkpc.net'},
      ),
      LogEntry(
        level: LogLevel.warn,
        category: LogCategory.telemetry,
        tag: 'SpeedTest',
        message: 'Upload retry',
        fields: {'statusCode': 503},
      ),
    ];

    test('filters by level and category simultaneously', () {
      final res = entries
          .where((e) => e.matches(levels: {LogLevel.error}, categories: {LogCategory.core}))
          .toList();
      expect(res.length, 1);
      expect(res.first.tag, 'box');
    });

    test('searches across message, tag, and structured fields', () {
      expect(entries.where((e) => e.matches(query: 'wlan0')).length, 1);
      expect(entries.where((e) => e.matches(query: '503')).length, 1);
      expect(entries.where((e) => e.matches(query: 'outbound/vless')).length, 1);
      expect(entries.where((e) => e.matches(query: '1400')).length, 1);
      expect(entries.where((e) => e.matches(query: 'missing_term')).length, 0);
    });
  });
}
