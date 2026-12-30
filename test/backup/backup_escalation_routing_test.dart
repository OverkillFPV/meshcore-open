import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/connector/meshcore_protocol.dart';
import 'package:meshcore_open/models/channel.dart';
import 'package:meshcore_open/models/channel_message.dart';
import 'package:meshcore_open/review_mode/review_radio.dart';
import 'package:meshcore_open/services/app_settings_service.dart';
import 'package:meshcore_open/services/message_retry_service.dart';
import 'package:meshcore_open/services/path_history_service.dart';
import 'package:meshcore_open/services/storage_service.dart';
import 'package:meshcore_open/storage/history_store.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeBackupLink implements BackupLink {
  _FakeBackupLink({required this.connected});

  final bool connected;
  final List<({Uint8List frame, String? queueId})> sent = [];

  @override
  bool get isConnected => connected;

  @override
  Future<void> sendFrame(Uint8List frame, {String? queueId}) async {
    sent.add((frame: frame, queueId: queueId));
  }
}

late MeshCoreConnector connector;
late AppSettingsService settings;
late MessageRetryService retry;

Future<void> _waitFor(bool Function() condition, {int seconds = 25}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('Timed out waiting for condition');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
    HistoryStore.reset();

    settings = AppSettingsService();
    await settings.loadSettings();
    retry = MessageRetryService();
    connector = MeshCoreConnector();
    connector.initialize(
      retryService: retry,
      pathHistoryService: PathHistoryService(StorageService()),
      appSettingsService: settings,
    );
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
          connector.channelMapConfirmed,
    );
  });

  tearDownAll(() async {
    await connector.disconnect(manual: true);
    connector.dispose();
    retry.dispose();
  });

  Channel channel() => connector.channels.first;

  ChannelMessage? byText(String text) {
    for (final m in connector.getChannelMessages(channel())) {
      if (m.isOutgoing && m.text == text) return m;
    }
    return null;
  }

  // The post-inbound backoff and radio-quiet windows are spent before the
  // send under test is issued.
  Future<void> settleQuiet() =>
      Future<void>.delayed(const Duration(seconds: 9));

  test(
    'after the send ladder is walked the next prepared send goes to the backup link',
    () async {
      await settings.setBackupCompanionEnabled(true);
      await settings.setBackupCompanionSendViaBackupAfterRetries(true);
      final link = _FakeBackupLink(connected: true);
      connector.backupLink = link;

      await settleQuiet();
      const text = 'escalated to backup probe';
      await connector.sendChannelMessage(channel(), text);

      await _waitFor(() => link.sent.isNotEmpty, seconds: 90);
      final message = byText(text)!;
      expect(link.sent.length, 1);
      expect(link.sent.first.frame[0], cmdSendChannelTxtMsg);
      expect(link.sent.first.queueId, message.messageId);
      expect(connector.sentViaBackupMessageIds, contains(message.messageId));
      expect(message.status, ChannelMessageStatus.sent);
    },
    timeout: const Timeout(Duration(seconds: 180)),
  );

  test('a backup link that is not connected does not get the send', () async {
    await settings.setBackupCompanionEnabled(true);
    await settings.setBackupCompanionSendViaBackupAfterRetries(true);
    final link = _FakeBackupLink(connected: false);
    connector.backupLink = link;

    await settleQuiet();
    const text = 'backup link offline probe';
    await connector.sendChannelMessage(channel(), text);

    await _waitFor(() => byText(text) != null, seconds: 12);
    await settleQuiet();
    expect(link.sent, isEmpty);
    expect(
      connector.sentViaBackupMessageIds,
      isNot(contains(byText(text)!.messageId)),
    );
    expect(byText(text)!.status, ChannelMessageStatus.sent);
  }, timeout: const Timeout(Duration(seconds: 120)));

  test('with the feature off the send never reaches the backup link', () async {
    await settings.setBackupCompanionEnabled(false);
    await settings.setBackupCompanionSendViaBackupAfterRetries(true);
    final link = _FakeBackupLink(connected: true);
    connector.backupLink = link;

    await settleQuiet();
    const text = 'feature off probe';
    await connector.sendChannelMessage(channel(), text);

    await _waitFor(() => byText(text) != null, seconds: 12);
    await settleQuiet();
    expect(link.sent, isEmpty);
    expect(
      connector.sentViaBackupMessageIds,
      isNot(contains(byText(text)!.messageId)),
    );
  }, timeout: const Timeout(Duration(seconds: 120)));
}
