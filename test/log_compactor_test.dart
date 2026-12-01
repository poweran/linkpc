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
    });

    test('absorbs trailing DNS dot into addr slot without stray period', () {
      final entries = [
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'exchanged A play.googleapis.com. 107 IN A 172.217.114.4',
          fields: {'component': 'dns'},
        ),
        LogEntry(
          level: LogLevel.info,
          category: LogCategory.network,
          tag: 'box',
          message: 'exchanged A live.github.com. 23 IN A 140.82.112.26',
          fields: {'component': 'dns'},
        ),
      ];

      final groups = LogCompactor.groupEntries(entries);

      expect(groups.length, 1);
      expect(groups.first.displayMessage, 'exchanged A {addr#1} {num} IN A {addr#2}');
      expect(groups.first.variedParams['addr#1']?.keys,
          containsAll(['play.googleapis.com.', 'live.github.com.']));
    });

    test('inlines constant parameters and renumbers remaining slots sequentially', () {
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
        'exchanged SOA {addr#1} {num#1} IN SOA {addr#2} {addr#3} {num#2} {num#3} {num#4} 1209600 {num#5}',
      );
      expect(groups.first.variedParams.keys, isNot(contains('num#6')));
      expect(groups.first.variedParams['num#5']?.keys, containsAll(['86400', '3600']));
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

    test('formatCompactExport places diagnostic fields before tick and conn', () {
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
      expect(fieldsLine.indexOf('elapsed='), lessThan(fieldsLine.indexOf('tick=')));
      expect(fieldsLine.indexOf('elapsed='), lessThan(fieldsLine.indexOf('conn=')));
    });
  });
}
