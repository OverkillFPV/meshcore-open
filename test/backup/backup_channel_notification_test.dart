import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/models/channel.dart';
import 'package:meshcore_open/review_mode/review_frames.dart';
import 'package:meshcore_open/review_mode/review_radio.dart';
import 'package:meshcore_open/review_mode/review_script.dart';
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
final shown = <(String?, String?, String?)>[];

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

Uint8List _pskOfKey(int keyIndex) {
  final hex = ReviewScript.channels
      .firstWhere((c) => c.index == keyIndex)
      .pskHex;
  return Uint8List.fromList(
    List.generate(
      hex.length ~/ 2,
      (i) => int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16),
    ),
  );
}

/// Put a channel on [connector]'s radio through the public setChannel API and
/// wait for the refreshed list to land, so this radio's slot/name for a key
/// differs from the other radio's, exactly like two real radios configured
/// independently.
Future<void> _setChannelOnRadio(
  MeshCoreConnector connector,
  int slot,
  String name,
  int keyIndex,
) async {
  await connector.setChannel(slot, name, _pskOfKey(keyIndex));
  await _waitFor(
    () => connector.channels.any((c) => c.index == slot && c.name == name),
  );
}

Channel channelByIndex(MeshCoreConnector connector, int index) =>
    connector.channels.firstWhere((c) => c.index == index);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('dexterous.com/flutter/local_notifications');

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
    HistoryStore.reset();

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
              arguments['title'] as String?,
            ));
          }
          if (call.method == 'initialize') return true;
          if (call.method == 'areNotificationsEnabled') return true;
          return null;
        });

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
    // Make the two radios' names for the shared keys differ, and give the
    // backup a slot the primary holds a different key in, so key-matching and
    // slot-matching cannot be confused.
    await _setChannelOnRadio(primary, 0, 'Primary key A', 0);
    await _setChannelOnRadio(backup, 2, 'Backup hiking key', 1);
    // Let the post-connect backoff and radio-quiet windows age out.
    await Future<void>.delayed(const Duration(seconds: 9));
  });

  tearDownAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    FlutterLocalNotificationsPlatform.instance = _NoopNotificationsPlatform();
    debugDefaultTargetPlatformOverride = null;
    NotificationService().resetForTest();
  });

  test(
    'a message heard on a slot the radios disagree about files and notifies under the primary channel for its key',
    () async {
      const text = 'the backup heard this on its own slot for the hiking key';
      // The backup radio reports slot 2 for the hiking key; the primary holds
      // a different key there. Matching must follow the key, not the slot.
      expect(channelByIndex(backup, 2).name, 'Backup hiking key');
      expect(channelByIndex(primary, 2).name, isNot('Backup hiking key'));

      final hiking = channelByIndex(primary, 1);
      final slot2 = channelByIndex(primary, 2);
      final hikingUnreadBefore = hiking.unreadCount;
      final slot2UnreadBefore = slot2.unreadCount;
      shown.clear();

      backup.handleFrameForTest(
        ReviewFrames.channelMessage(
          channelIndex: 2,
          sender: 'Carol',
          message: text,
          timestampSecs: 1780200101,
        ),
      );

      await _waitFor(
        () => primary.getChannelMessages(hiking).any((m) => m.text == text),
      );
      expect(
        primary
            .getChannelMessages(hiking)
            .where((m) => m.text == text)
            .single
            .egress,
        'via_backup',
      );

      await _waitFor(
        () => shown.contains(('channel:1', 'channel_messages', 'Hiking Group')),
      );
      expect(hiking.unreadCount, hikingUnreadBefore + 1);
      // The slot the frame reported belongs to another key on the primary; its
      // unread must stay untouched.
      expect(slot2.unreadCount, slot2UnreadBefore);
    },
    timeout: const Timeout(Duration(seconds: 120)),
  );

  test(
    'the notification names the primary channel matched by key, not the name the backup reported',
    () async {
      const text = 'the backup heard this on the key renamed on the primary';
      expect(channelByIndex(backup, 0).name, 'Public');
      expect(channelByIndex(primary, 0).name, 'Primary key A');

      final keyA = channelByIndex(primary, 0);
      final unreadBefore = keyA.unreadCount;
      shown.clear();

      backup.handleFrameForTest(
        ReviewFrames.channelMessage(
          channelIndex: 0,
          sender: 'Alice',
          message: text,
          timestampSecs: 1780200201,
        ),
      );

      await _waitFor(
        () => primary.getChannelMessages(keyA).any((m) => m.text == text),
      );
      expect(
        primary
            .getChannelMessages(keyA)
            .where((m) => m.text == text)
            .single
            .egress,
        'via_backup',
      );

      await _waitFor(
        () =>
            shown.contains(('channel:0', 'channel_messages', 'Primary key A')),
      );
      expect(keyA.unreadCount, unreadBefore + 1);
    },
    timeout: const Timeout(Duration(seconds: 120)),
  );

  test(
    'a group message heard on the backup counts and notifies on the primary',
    () async {
      const text = 'the backup heard this group message';
      // Both radios hold the hiking key at the same slot here; the primary
      // still files, names and counts it by its own list.
      expect(channelByIndex(backup, 1).name, 'Hiking Group');
      expect(channelByIndex(primary, 1).name, 'Hiking Group');

      final hiking = channelByIndex(primary, 1);
      final unreadBefore = hiking.unreadCount;
      shown.clear();

      backup.handleFrameForTest(
        ReviewFrames.channelMessage(
          channelIndex: 1,
          sender: 'Bob',
          message: text,
          timestampSecs: 1780200301,
        ),
      );

      await _waitFor(
        () => primary.getChannelMessages(hiking).any((m) => m.text == text),
      );
      expect(
        primary
            .getChannelMessages(hiking)
            .where((m) => m.text == text)
            .single
            .egress,
        'via_backup',
      );

      await _waitFor(
        () => shown.contains(('channel:1', 'channel_messages', 'Hiking Group')),
      );
      expect(hiking.unreadCount, unreadBefore + 1);
    },
    timeout: const Timeout(Duration(seconds: 120)),
  );
}
