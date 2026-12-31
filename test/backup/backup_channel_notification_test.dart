import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/models/channel.dart';
import 'package:meshcore_open/review_mode/review_frames.dart';
import 'package:meshcore_open/review_mode/review_radio.dart';
import 'package:meshcore_open/services/app_settings_service.dart';
import 'package:meshcore_open/services/backup_companion_service.dart';
import 'package:meshcore_open/services/message_retry_service.dart';
import 'package:meshcore_open/services/notification_service.dart';
import 'package:meshcore_open/services/path_history_service.dart';
import 'package:meshcore_open/services/storage_service.dart';
import 'package:meshcore_open/storage/history_store.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _NoopNotificationsPlatform extends FlutterLocalNotificationsPlatform {}

late MeshCoreConnector primary;
late MeshCoreConnector backup;
late BackupCompanionService service;
late AppSettingsService settings;
final shown = <(String?, String?)>[];

Future<void> _waitFor(bool Function() condition, {int seconds = 25}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('Timed out waiting for condition');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<void> _connectReview(MeshCoreConnector connector) async {
  connector.reviewRadioFactoryForTest = () => ReviewRadio(
    scheduledMessageInterval: const Duration(hours: 1),
    ackDelay: const Duration(milliseconds: 20),
    replyDelay: const Duration(hours: 1),
  );
  await connector.connectReview();
  await _waitFor(
    () =>
        connector.isConnected &&
        connector.channels.isNotEmpty &&
        connector.channelMapConfirmed &&
        connector.selfName != null,
  );
}

/// The review radio's second channel. The review script's own messages land
/// on channel 0, so channel 1 has no traffic but the one delivered here.
Channel _channel1(MeshCoreConnector connector) =>
    connector.channels.firstWhere((c) => c.index == 1);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('dexterous.com/flutter/local_notifications');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
    HistoryStore.reset();

    shown.clear();
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final arguments = call.arguments;
          if (call.method == 'show' && arguments is Map) {
            final details = arguments['platformSpecifics'];
            shown.add((
              arguments['payload'] as String?,
              details is Map ? details['channelId'] as String? : null,
            ));
          }
          if (call.method == 'initialize') return true;
          if (call.method == 'areNotificationsEnabled') return true;
          return null;
        });
    NotificationService().resetForTest();

    settings = AppSettingsService();
    await settings.loadSettings();
    primary = MeshCoreConnector();
    backup = MeshCoreConnector()..backupRole = true;
    final primaryRetry = MessageRetryService();
    final backupRetry = MessageRetryService();
    primary.initialize(
      retryService: primaryRetry,
      pathHistoryService: PathHistoryService(StorageService()),
      appSettingsService: settings,
    );
    backup.initialize(
      retryService: backupRetry,
      pathHistoryService: PathHistoryService(StorageService()),
    );
    addTearDown(() {
      primary.dispose();
      backup.dispose();
      primaryRetry.dispose();
      backupRetry.dispose();
    });
    service = BackupCompanionService(
      primaryConnector: primary,
      backupConnector: backup,
      appSettingsService: settings,
    );
    await service.initialize();
    addTearDown(service.dispose);

    await _connectReview(primary);
    await _connectReview(backup);
    // Let the post-connect backoff and radio-quiet windows age out.
    await Future<void>.delayed(const Duration(seconds: 9));
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    FlutterLocalNotificationsPlatform.instance = _NoopNotificationsPlatform();
    debugDefaultTargetPlatformOverride = null;
    NotificationService().resetForTest();
  });

  test(
    'a group message heard on the backup counts and notifies on the primary',
    () async {
      const text = 'the backup heard this group message';
      // Baseline after the quiet window so setup traffic (which already
      // flushed) is excluded; the review script sends nothing more during the
      // test window.
      final unreadBefore = _channel1(primary).unreadCount;
      shown.clear();

      backup.handleFrameForTest(
        ReviewFrames.channelMessage(
          channelIndex: _channel1(backup).index,
          sender: 'Alice',
          message: text,
          timestampSecs: 1780200001,
        ),
      );

      await _waitFor(
        () => primary
            .getChannelMessages(_channel1(primary))
            .any((m) => m.text == text),
      );
      expect(
        primary
            .getChannelMessages(_channel1(primary))
            .where((m) => m.text == text)
            .single
            .egress,
        'via_backup',
      );

      // The backup connector never notifies itself; the primary posts it on
      // the channel-messages Android channel for its conversation, after the
      // coalescing timer flushes.
      await _waitFor(() => shown.contains(('channel:1', 'channel_messages')));
      expect(_channel1(primary).unreadCount, unreadBefore + 1);
    },
    timeout: const Timeout(Duration(seconds: 120)),
  );
}
