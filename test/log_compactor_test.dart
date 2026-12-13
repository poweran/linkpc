import 'package:flutter_test/flutter_test.dart';
import 'package:linkpc/core/models/log_entry.dart';
import 'package:linkpc/core/utils/log_compactor.dart';

void main() {
  group('LogCompactor grouping & pattern extraction', () {
    test('groups found package name lines regardless of package count', () {
      final entries = [
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.core,
          tag: 'box',
          message: 'found package name: com.android.vending',
          fields: {'component': 'router', 'tick': '0269', 'conn': '101'},
        ),
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.core,
          tag: 'box',
          message: 'found package name: com.google.android.gsf, com.google.android.gms',
          fields: {'component': 'router', 'tick': '0268', 'conn': '102'},
        ),
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.core,
          tag: 'box',
          message:
              'found package name: com.google.android.networkstack.tethering, com.google.android.networkstack',
          fields: {'component': 'router', 'tick': '0267', 'conn': '103'},
        ),
      ];

      final groups = LogCompactor.groupEntries(entries);

      expect(groups.length, 1);
      expect(groups.first.count, 3);
      expect(groups.first.displayMessage, 'found package name: {pkg}');
      expect(groups.first.variedParams['pkg']?.length, 3);
      expect(groups.first.primaryKey, 'pkg');
      expect(groups.first.valueBuckets.length, 3);
    });

    test('uses semantic DNS slots for exchanged A and absorbs trailing DNS dot', () {
      final entries = [
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'exchanged A play.googleapis.com. 107 IN A 172.217.114.4',
          fields: {'component': 'dns', 'elapsed': '42ms'},
        ),
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'exchanged A live.github.com. 23 IN A 140.82.112.26',
          fields: {'component': 'dns', 'elapsed': '180ms'},
        ),
      ];

      final groups = LogCompactor.groupEntries(entries);

      expect(groups.length, 1);
      expect(groups.first.displayMessage, 'exchanged A {domain} {ttl} IN A {ip}');
      expect(
        groups.first.variedParams['domain']?.keys,
        containsAll(['play.googleapis.com.', 'live.github.com.']),
      );
      expect(groups.first.primaryKey, 'domain');
      final githubBucket = groups.first.valueBuckets.firstWhere(
        (b) => b.value == 'live.github.com.',
      );
      expect(githubBucket.elapsedStats?.maxMs, 180);
      expect(githubBucket.secondaryValues, ['140.82.112.26']);
    });

    test('inlines constant parameters and renumbers remaining slots sequentially in SOA', () {
      final entries = [
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'exchanged SOA shalltry.com. 281 IN SOA ns1.aws.net. host.aws.net. 1 7200 900 1209600 86400',
          fields: {'component': 'dns'},
        ),
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'exchanged SOA github.com. 386 IN SOA dns1.p08.nsone.net. host.nsone.net. 2 43200 7200 1209600 3600',
          fields: {'component': 'dns'},
        ),
      ];

      final groups = LogCompactor.groupEntries(entries);

      expect(groups.length, 1);
      expect(
        groups.first.displayMessage,
        'exchanged SOA {domain} {ttl} IN SOA {ns} {mbox} {num#1} {num#2} {num#3} 1209600 {num#4}',
      );
      expect(groups.first.variedParams.keys, isNot(contains('num#5')));
      expect(groups.first.variedParams['num#4']?.keys, containsAll(['86400', '3600']));
    });

    test('correlates elapsed latency and conn per target bucket', () {
      final entries = [
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'outbound connection to 140.82.112.25:443',
          fields: {'component': 'outbound/vless[p]', 'tick': '0082', 'conn': '111', 'elapsed': '431ms'},
        ),
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'outbound connection to 1.1.1.1:53',
          fields: {'component': 'outbound/vless[p]', 'tick': '0081', 'conn': '222', 'elapsed': '3ms'},
        ),
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'outbound connection to 1.1.1.1:53',
          fields: {'component': 'outbound/vless[p]', 'tick': '0080', 'conn': '333', 'elapsed': '6ms'},
        ),
      ];

      final groups = LogCompactor.groupEntries(entries);

      expect(groups.length, 1);
      final g = groups.first;
      expect(g.displayMessage, 'outbound connection to {target}');
      expect(g.elapsedStats?.rangeLabel, '3ms–431ms');
      expect(g.diagnosticCommonFields, isEmpty);
      expect(g.diagnosticVariedFields, isEmpty);

      expect(g.valueBuckets.first.value, '1.1.1.1:53');
      expect(g.valueBuckets.first.count, 2);
      expect(g.valueBuckets.first.elapsedStats?.rangeLabel, '3ms–6ms');
      expect(g.valueBuckets.last.value, '140.82.112.25:443');
      expect(g.valueBuckets.last.elapsedStats?.rangeLabel, '431ms');
    });

    test('splits bursts separated by large time gaps or tunnel lifecycle events', () {
      final base = DateTime(2026, 12, 2, 2, 58, 0);
      final newestFirst = [
        LogEntry(
          timestamp: base.add(const Duration(minutes: 5)),
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'outbound connection to 1.1.1.1:53',
          fields: {'component': 'outbound/vless[p]', 'elapsed': '5ms'},
        ),
        LogEntry(
          timestamp: base.add(const Duration(minutes: 4, seconds: 50)),
          level: LogLevel.info,
          category: LogCategory.service,
          tag: 'Tunnel',
          message: 'Туннель linkpc успешно запущен и готов к передаче данных',
        ),
        LogEntry(
          timestamp: base,
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'outbound connection to 8.8.8.8:53',
          fields: {'component': 'outbound/vless[p]', 'elapsed': '12ms'},
        ),
      ];

      final groups = LogCompactor.groupEntries(newestFirst);

      expect(groups.length, 3);
      expect(groups[0].newest.message, contains('1.1.1.1:53'));
      expect(groups[1].newest.tag, 'Tunnel');
      expect(groups[2].newest.message, contains('8.8.8.8:53'));
    });

    test('traces full chronological lifecycle by conn ID', () {
      final t0 = DateTime(2026, 12, 2, 2, 58, 25, 100);
      final logs = [
        LogEntry(
          id: 3,
          timestamp: t0.add(const Duration(milliseconds: 300)),
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'outbound connection to 140.82.112.25:443',
          fields: {'component': 'outbound/vless', 'conn': '1136680151', 'elapsed': '328ms'},
        ),
        LogEntry(
          id: 1,
          timestamp: t0,
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'inbound connection from 172.19.0.1:53224',
          fields: {'component': 'inbound/tun', 'conn': '1136680151', 'elapsed': '0ms'},
        ),
        LogEntry(
          id: 99,
          timestamp: t0.add(const Duration(milliseconds: 50)),
          level: LogLevel.info,
          category: LogCategory.core,
          tag: 'box',
          message: 'found user id: 1051',
          fields: {'component': 'router', 'conn': '999999'},
        ),
        LogEntry(
          id: 2,
          timestamp: t0.add(const Duration(milliseconds: 20)),
          level: LogLevel.info,
          category: LogCategory.core,
          tag: 'box',
          message: 'found user id: 10134',
          fields: {'component': 'router', 'conn': '1136680151', 'elapsed': '0ms'},
        ),
      ];

      final traced = LogCompactor.traceByConnection(logs, '1136680151');

      expect(traced.length, 3);
      expect(traced.map((e) => e.id).toList(), [1, 2, 3]);
    });

    test('collapses both plain and zero-padded contiguous integer sequences', () {
      expect(
        LogCompactor.formatValueCounts({'101': 1, '102': 1, '103': 1, '104': 1}),
        ['101..104'],
      );
      expect(
        LogCompactor.formatValueCounts({'0001': 1, '0002': 1, '0003': 1, '0005': 1}),
        ['0001..0003', '0005'],
      );
    });

    test('formatCompactExport prints correlated buckets and diagnostic fields before tick and conn', () {
      final entries = [
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'outbound connection to 1.1.1.1:443',
          fields: {'component': 'outbound/vless[p]', 'tick': '0001', 'conn': '11', 'elapsed': '12ms'},
        ),
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'outbound connection to 8.8.8.8:443',
          fields: {'component': 'outbound/vless[p]', 'tick': '0002', 'conn': '22', 'elapsed': '18ms'},
        ),
      ];

      final exported = LogCompactor.formatCompactExport(entries);
      final fieldsLine = exported.split('\n').firstWhere((l) => l.contains('fields:'));
      expect(exported, contains('• 1.1.1.1:443'));
      expect(exported, contains('12ms'));
      expect(fieldsLine.indexOf('elapsed='), lessThan(fieldsLine.indexOf('tick=')));
      expect(fieldsLine.indexOf('elapsed='), lessThan(fieldsLine.indexOf('conn=')));
    });

    test('uses semantic DNS slots for cached records and preserves shared conn in compact export', () {
      final entries = [
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'cached CNAME ipv6.msftncsi.com.edgesuite.net. 223 IN CNAME a978.i6g1.akamai.net.',
          fields: {'component': 'dns', 'conn': '1057623310', 'elapsed': '0ms'},
        ),
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'cached CNAME ipv6.msftncsi.com. 223 IN CNAME ipv6.msftncsi.com.edgesuite.net.',
          fields: {'component': 'dns', 'conn': '1057623310', 'elapsed': '0ms'},
        ),
      ];

      final groups = LogCompactor.groupEntries(entries);
      expect(groups.length, 1);
      expect(groups.first.displayMessage, 'cached CNAME {domain} 223 IN CNAME {answer}');
      expect(groups.first.primaryKey, 'domain');

      final exported = LogCompactor.formatCompactExport(entries);
      expect(exported, contains('cached CNAME {domain} 223 IN CNAME {answer}'));
      expect(exported, contains('fields: conn=1057623310'));
    });
  });
}
