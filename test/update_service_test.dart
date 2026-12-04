import 'package:flutter_test/flutter_test.dart';
import 'package:linkpc/core/services/storage_service.dart';
import 'package:linkpc/core/services/update_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('UpdateService version parsing and comparison', () {
    test('parses standard, prefixed, and platform-suffixed tags', () {
      expect(UpdateService.parseVersion('v1.0.85'), [1, 0, 85]);
      expect(UpdateService.parseVersion('1.0.86+86'), [1, 0, 86]);
      expect(UpdateService.parseVersion('v1.2.3-android'), [1, 2, 3]);
      expect(UpdateService.parseVersion('V2.10.0-win'), [2, 10, 0]);
      expect(UpdateService.parseVersion('invalid'), isNull);
    });

    test('compares semantic versions numerically', () {
      expect(UpdateService.isNewerVersion('v1.0.86', '1.0.85'), isTrue);
      expect(UpdateService.isNewerVersion('v1.1.0', '1.0.99'), isTrue);
      expect(UpdateService.isNewerVersion('v2.0.0', '1.9.99'), isTrue);
      expect(UpdateService.isNewerVersion('v1.0.85', '1.0.85'), isFalse);
      expect(UpdateService.isNewerVersion('v1.0.84', '1.0.85'), isFalse);
      expect(UpdateService.isNewerVersion('v1.0.86-android', '1.0.85'), isTrue);
    });
  });

  group('UpdateService release and asset selection', () {
    final sampleReleases = [
      {
        'tag_name': 'v1.0.90',
        'name': 'Draft Release',
        'draft': true,
        'prerelease': false,
        'html_url': 'https://github.com/poweran/linkpc/releases/tag/v1.0.90',
        'assets': [
          {
            'name': 'linkpc-android.apk',
            'browser_download_url': 'https://example.com/draft.apk',
            'size': 35000000,
          },
        ],
      },
      {
        'tag_name': 'v1.0.89',
        'name': 'Pre-release',
        'draft': false,
        'prerelease': true,
        'html_url': 'https://github.com/poweran/linkpc/releases/tag/v1.0.89',
        'assets': [
          {
            'name': 'linkpc-android.apk',
            'browser_download_url': 'https://example.com/pre.apk',
            'size': 35000000,
          },
        ],
      },
      {
        'tag_name': 'v1.0.87',
        'name': 'Release v1.0.87 (Android only)',
        'draft': false,
        'prerelease': false,
        'html_url': 'https://github.com/poweran/linkpc/releases/tag/v1.0.87',
        'body': 'Android notification fix',
        'assets': [
          {
            'name': 'linkpc-android-arm64.apk',
            'browser_download_url': 'https://example.com/1.0.87-arm64.apk',
            'size': 35100000,
          },
          {
            'name': 'linkpc-android.apk',
            'browser_download_url': 'https://example.com/1.0.87.apk',
            'size': 35100000,
          },
        ],
      },
      {
        'tag_name': 'v1.0.86',
        'name': 'Release v1.0.86 (All platforms)',
        'draft': false,
        'prerelease': false,
        'html_url': 'https://github.com/poweran/linkpc/releases/tag/v1.0.86',
        'body': 'Cross-platform auto-update',
        'assets': [
          {
            'name': 'linkpc-windows-x64.zip',
            'browser_download_url': 'https://example.com/1.0.86-win.zip',
            'size': 25000000,
          },
          {
            'name': 'linkpc-macos.zip',
            'browser_download_url': 'https://example.com/1.0.86-mac.zip',
            'size': 28000000,
          },
          {
            'name': 'linkpc-linux-x64.tar.gz',
            'browser_download_url': 'https://example.com/1.0.86-linux.tar.gz',
            'size': 24000000,
          },
          {
            'name': 'linkpc-android.apk',
            'browser_download_url': 'https://example.com/1.0.86.apk',
            'size': 34000000,
          },
        ],
      },
    ];

    test('selects latest release matching Android and prefers linkpc-android.apk', () {
      final rel = UpdateService.findLatestCompatibleRelease(
        sampleReleases,
        currentVersion: '1.0.85',
        platform: 'android',
      );
      expect(rel, isNotNull);
      expect(rel!.version, '1.0.87');
      expect(rel.assetName, 'linkpc-android.apk');
      expect(rel.downloadUrl, 'https://example.com/1.0.87.apk');
    });

    test('skips Android-only v1.0.87 when running on Windows and picks v1.0.86', () {
      final rel = UpdateService.findLatestCompatibleRelease(
        sampleReleases,
        currentVersion: '1.0.85',
        platform: 'windows',
      );
      expect(rel, isNotNull);
      expect(rel!.version, '1.0.86');
      expect(rel.assetName, 'linkpc-windows-x64.zip');
    });

    test('returns null when already on latest compatible version', () {
      final rel = UpdateService.findLatestCompatibleRelease(
        sampleReleases,
        currentVersion: '1.0.86',
        platform: 'windows',
      );
      expect(rel, isNull);
    });

    test('matches macOS and Linux assets accurately', () {
      final mac = UpdateService.findLatestCompatibleRelease(
        sampleReleases,
        currentVersion: '1.0.85',
        platform: 'macos',
      );
      final linux = UpdateService.findLatestCompatibleRelease(
        sampleReleases,
        currentVersion: '1.0.85',
        platform: 'linux',
      );
      expect(mac?.assetName, 'linkpc-macos.zip');
      expect(linux?.assetName, 'linkpc-linux-x64.tar.gz');
    });
  });

  group('StorageService auto-update preference', () {
    test('defaults to true and persists changes', () async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.init();

      expect(StorageService.getAutoUpdate(), isTrue);
      await StorageService.setAutoUpdate(false);
      expect(StorageService.getAutoUpdate(), isFalse);
      await StorageService.setAutoUpdate(true);
      expect(StorageService.getAutoUpdate(), isTrue);
    });
  });
}
