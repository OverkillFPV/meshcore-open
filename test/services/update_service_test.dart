import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:meshcore_open/services/update_service.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:meshcore_open/utils/platform_info.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _releaseJson({
  String tag = 'v99.0.7',
  List<Map<String, dynamic>> assets = const [
    {
      'name': 'meshcore-open-99.0.7-android.apk',
      'browser_download_url':
          'https://github.com/owner/repo/releases/download/v99.0.7/app.apk',
      'size': 58720256,
    },
    {
      'name': 'SHA256SUMS.txt',
      'browser_download_url':
          'https://github.com/owner/repo/releases/download/v99.0.7/SHA256SUMS.txt',
      'size': 320,
    },
  ],
}) => {
  'tag_name': tag,
  'html_url': 'https://github.com/owner/repo/releases/tag/$tag',
  'assets': assets,
};

UpdateService _service(Map<String, dynamic>? body, int status) => UpdateService(
  client: MockClient((request) async {
    if (request.url.path.endsWith('/releases/latest')) {
      return http.Response(
        body == null ? '' : jsonEncode(body),
        status,
        request: request,
      );
    }
    return http.Response('', 404, request: request);
  }),
);

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
  });

  tearDown(() {
    PlatformInfo.debugIsAndroidOverride = null;
  });

  group('versionFromTag', () {
    test('reads the version out of the tag shapes CI releases', () {
      expect(UpdateService.versionFromTag('v99.0.7'), '99.0.7');
      expect(UpdateService.versionFromTag('RELEASE-99.0.7'), '99.0.7');
      expect(UpdateService.versionFromTag('BETA-99.10.2'), '99.10.2');
      expect(UpdateService.versionFromTag('Alpha3'), isNull);
      expect(UpdateService.versionFromTag('nightly'), isNull);
    });
  });

  group('isTagNewer', () {
    test('compares numeric segments, not strings', () {
      expect(UpdateService.isTagNewer('v99.10.0', '99.9.2'), isTrue);
      expect(UpdateService.isTagNewer('v99.0.10', '99.0.9'), isTrue);
      expect(UpdateService.isTagNewer('v99.0.7', '99.0.7'), isFalse);
      expect(UpdateService.isTagNewer('v99.0.6', '99.0.7'), isFalse);
      expect(UpdateService.isTagNewer('v1.0.100', '1.0.99'), isTrue);
    });

    test('tags without a version are never newer', () {
      expect(UpdateService.isTagNewer('nightly', '99.0.6'), isFalse);
    });
  });

  group('checkLatestRelease', () {
    test('parses the tag, page URL, and assets', () async {
      final release = await _service(_releaseJson(), 200).checkLatestRelease();
      expect(release, isNotNull);
      expect(release!.tag, 'v99.0.7');
      expect(release.url.path, '/owner/repo/releases/tag/v99.0.7');
      expect(release.assets.length, 2);
      expect(release.assets.first.sizeBytes, 58720256);
    });

    test('returns null for malformed payloads', () async {
      expect(
        await _service({
          'tag_name': null,
          'html_url': 'x',
        }, 200).checkLatestRelease(),
        isNull,
      );
    });

    test('throws on API failures', () async {
      await expectLater(
        _service(null, 403).checkLatestRelease(),
        throwsA(isA<Exception>()),
      );
    });
  });

  group('assetForCurrentPlatform', () {
    test('picks the Android APK on Android', () async {
      PlatformInfo.debugIsAndroidOverride = true;
      final asset = await UpdateService().assetForCurrentPlatform(
        ReleaseInfo(
          tag: 'v99.0.7',
          url: Uri.parse('https://github.com/owner/repo/releases/tag/v99.0.7'),
          assets: [
            ReleaseAsset(
              name: 'SHA256SUMS.txt',
              url: Uri.parse('https://example.com/sums'),
              sizeBytes: 320,
            ),
            ReleaseAsset(
              name: 'meshcore-open-99.0.7-android.apk',
              url: Uri.parse('https://example.com/app.apk'),
              sizeBytes: 58720256,
            ),
          ],
        ),
      );
      expect(asset?.name, 'meshcore-open-99.0.7-android.apk');
    });

    test('null when the release has no asset for the platform', () async {
      PlatformInfo.debugIsAndroidOverride = true;
      final asset = await UpdateService().assetForCurrentPlatform(
        ReleaseInfo(
          tag: 'v99.0.7',
          url: Uri.parse('https://github.com/owner/repo/releases/tag/v99.0.7'),
          assets: [
            ReleaseAsset(
              name: 'meshcore-open-99.0.7-macos.zip',
              url: Uri.parse('https://example.com/app.zip'),
              sizeBytes: 1,
            ),
          ],
        ),
      );
      expect(asset, isNull);
    });
  });

  group('startup throttle', () {
    test('runs once, then waits for the interval', () async {
      expect(UpdateService.shouldRunStartupCheck(), isTrue);
      expect(UpdateService.shouldRunStartupCheck(), isFalse);
    });

    test('remembers dismissed tags', () async {
      expect(UpdateService.isDismissedTag('v99.0.7'), isFalse);
      UpdateService.rememberDismissedTag('v99.0.7');
      expect(UpdateService.isDismissedTag('v99.0.7'), isTrue);
      expect(UpdateService.isDismissedTag('v99.0.8'), isFalse);
    });
  });
}
