import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, HttpException, Process;

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../storage/prefs_manager.dart';
import '../utils/app_logger.dart';
import '../utils/platform_info.dart';

/// GitHub repo whose latest release the updater checks, as `owner/repo`.
const String updateRepo = String.fromEnvironment(
  'MESHCORE_UPDATE_REPO',
  defaultValue: 'OverkillFPV/meshcore-open',
);

/// The only platform that can install a download itself: Android sideloads
/// the APK; every other platform gets a link to the release page.
const String _androidApkSuffix = '-android.apk';

/// How long a finished check stays fresh before the startup check re-runs.
const Duration updateCheckInterval = Duration(hours: 24);

/// Prefs keys for the startup-check throttle and the dismissed release.
const String lastCheckKey = 'update_last_check_ms';
const String dismissedTagKey = 'update_dismissed_tag';

/// One downloadable file attached to a release.
class ReleaseAsset {
  final String name;
  final Uri url;

  /// Asset size in bytes as GitHub reports it, 0 when unknown.
  final int sizeBytes;

  const ReleaseAsset({
    required this.name,
    required this.url,
    required this.sizeBytes,
  });
}

/// The latest published release of [updateRepo].
class ReleaseInfo {
  /// The tag the release was cut from, e.g. `v99.0.7`.
  final String tag;

  /// The release page URL, shown on platforms that cannot self-install.
  final Uri url;
  final List<ReleaseAsset> assets;

  const ReleaseInfo({
    required this.tag,
    required this.url,
    required this.assets,
  });
}

/// Checks GitHub releases for a newer version and, on Android, downloads and
/// installs the matching asset.
class UpdateService {
  static const MethodChannel _channel = MethodChannel(
    'meshcore_open/package_install',
  );

  final http.Client _client;

  UpdateService({http.Client? client}) : _client = client ?? http.Client();

  /// Fetches the latest release of [updateRepo], or null when the published
  /// release has no parseable version. Throws on transport failures.
  Future<ReleaseInfo?> checkLatestRelease() async {
    final uri = Uri.https(
      'api.github.com',
      '/repos/$updateRepo/releases/latest',
    );
    final response = await _client
        .get(uri, headers: const {'Accept': 'application/vnd.github+json'})
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw HttpException(
        'GitHub releases API returned ${response.statusCode}',
        uri: uri,
      );
    }
    final json = jsonDecode(utf8.decode(response.bodyBytes));
    if (json is! Map ||
        json['tag_name'] is! String ||
        json['html_url'] is! String) {
      return null;
    }
    final tag = json['tag_name'] as String;
    final url = Uri.tryParse(json['html_url'] as String);
    if (url == null) return null;
    final assets = <ReleaseAsset>[];
    for (final entry in (json['assets'] as List?) ?? const <dynamic>[]) {
      if (entry is! Map) continue;
      final name = entry['name'];
      final downloadUrl = Uri.tryParse(
        entry['browser_download_url'] as String? ?? '',
      );
      if (name is! String || downloadUrl == null) continue;
      assets.add(
        ReleaseAsset(
          name: name,
          url: downloadUrl,
          sizeBytes: (entry['size'] as num?)?.toInt() ?? 0,
        ),
      );
    }
    return ReleaseInfo(tag: tag, url: url, assets: assets);
  }

  static final RegExp _versionPattern = RegExp(r'\d+(?:\.\d+)+');

  /// The version number embedded in a release tag (`v99.0.7` or
  /// `RELEASE-99.0.7` -> `99.0.7`), or null when the tag has none.
  static String? versionFromTag(String tag) =>
      _versionPattern.firstMatch(tag)?.group(0);

  /// Whether [tag]'s version is newer than the running [currentVersion]
  /// (`99.0.7` > `99.0.6`, `99.10.0` > `99.9.2`). Tags without a version are
  /// never newer.
  static bool isTagNewer(String tag, String currentVersion) {
    final tagVersion = versionFromTag(tag);
    return tagVersion != null &&
        compareVersions(tagVersion, currentVersion) > 0;
  }

  /// Numeric segment-by-segment comparison of two dotted versions.
  static int compareVersions(String a, String b) {
    final left = a.split('.');
    final right = b.split('.');
    final segments = left.length > right.length ? left.length : right.length;
    for (var i = 0; i < segments; i++) {
      final l = i < left.length ? (int.tryParse(left[i]) ?? 0) : 0;
      final r = i < right.length ? (int.tryParse(right[i]) ?? 0) : 0;
      if (l != r) return l > r ? 1 : -1;
    }
    return 0;
  }

  /// The release file for the current platform, named the way CI stages it
  /// (`meshcore-open-<version>-<platform>.<ext>`), or null when the release
  /// has no asset for it (iOS and web install elsewhere than the hosted app).
  FutureOr<ReleaseAsset?> assetForCurrentPlatform(ReleaseInfo release) async {
    final suffix = await _platformAssetSuffix();
    if (suffix == null) return null;
    for (final asset in release.assets) {
      if (asset.name.endsWith(suffix)) return asset;
    }
    return null;
  }

  static Future<String?> _platformAssetSuffix() async {
    if (PlatformInfo.isAndroid) return _androidApkSuffix;
    if (PlatformInfo.isWindows) return '-windows-x64.zip';
    if (PlatformInfo.isMacOS) return '-macos.zip';
    if (PlatformInfo.isLinux) {
      // The Linux assets are per-architecture; ask the kernel which we run.
      final result = await Process.run('uname', ['-m']);
      final machine = (result.stdout as String).trim();
      return machine == 'aarch64' || machine == 'arm64'
          ? '-linux-aarch64.AppImage'
          : '-linux-x86_64.AppImage';
    }
    return null;
  }

  /// Downloads [asset] into the app cache directory, reporting progress in
  /// bytes against the size GitHub reports (0 when unknown). Native only;
  /// callers on web link to the release page instead.
  Future<File> downloadAsset(
    ReleaseAsset asset, {
    void Function(int received, int total)? onProgress,
  }) async {
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/${asset.name}');
    final request = http.Request('GET', asset.url);
    final response = await _client
        .send(request)
        .timeout(const Duration(minutes: 10));
    if (response.statusCode != 200) {
      throw HttpException(
        'Download returned ${response.statusCode}',
        uri: asset.url,
      );
    }
    final sink = file.openWrite();
    try {
      var received = 0;
      await for (final chunk in response.stream) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, asset.sizeBytes);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    appLogger.info('Downloaded update asset ${asset.name}', tag: 'Update');
    return file;
  }

  /// Hands a downloaded APK to the Android installer. Returns `launched`,
  /// `permissionNeeded` (the installer settings page was opened instead), or
  /// `failed`.
  Future<String> installAndroidPackage(File file) async {
    final result = await _channel.invokeMethod<String>('install', {
      'path': file.path,
    });
    return result ?? 'failed';
  }

  /// Whether the startup check should run now: at most once per
  /// [updateCheckInterval]. Records the check either way, so a failing
  /// server does not get hit on every launch.
  static bool shouldRunStartupCheck() {
    final prefs = PrefsManager.instance;
    final last = prefs.getInt(lastCheckKey) ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - last < updateCheckInterval.inMilliseconds) return false;
    prefs.setInt(lastCheckKey, now);
    return true;
  }

  /// Records that [tag]'s prompt was dismissed, so it is not shown again.
  static void rememberDismissedTag(String tag) {
    PrefsManager.instance.setString(dismissedTagKey, tag);
  }

  static bool isDismissedTag(String tag) =>
      PrefsManager.instance.getString(dismissedTagKey) == tag;
}
