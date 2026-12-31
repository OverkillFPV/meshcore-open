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

  Future<void> settleQuiet() =>
      Future<void>.delayed(const Duration(seconds: 9));

  test(
    'min-hops ladder: the third retry rides the backup link',
    () async {
      await settings.setBackupCompanionEnabled(true);
      await settings.setBackupCompanionSendViaBackupAfterRetries(true);
      await settings.setChannelMinHopsEnabled(true);
      await settings.setChannelMinHops(2);
      await settings.setChannelMinHopsRetries(3);
      final link = _FakeBackupLink(connected: true);
      connector.backupLink = link;

      await settleQuiet();
      const text = 'minhops ladder probe';
      await connector.sendChannelMessage(channel(), text);

      await _waitFor(() => link.sent.isNotEmpty, seconds: 100);
      final message = byText(text)!;
      expect(link.sent.first.queueId, message.messageId);
      expect(message.status, ChannelMessageStatus.sent);
    },
    timeout: const Timeout(Duration(seconds: 220)),
  );

  test(
    'with the toggle off, a never-echoed send never rides the backup link',
    () async {
      await settings.setBackupCompanionEnabled(true);
      await settings.setBackupCompanionSendViaBackupAfterRetries(false);
      await settings.setChannelMinHopsEnabled(false);
      final link = _FakeBackupLink(connected: true);
      connector.backupLink = link;

      await settleQuiet();
      const text = 'toggle off probe';
      await connector.sendChannelMessage(channel(), text);

      await _waitFor(() => byText(text) != null, seconds: 12);
      // Long enough for the previous test's message watchers to finish firing,
      // so a stray claim on the shared link is attributable to them.
      await Future<void>.delayed(const Duration(seconds: 130));
      expect(
        link.sent.map((s) => s.queueId),
        isNot(contains(byText(text)!.messageId)),
      );
      expect(
        connector.sentViaBackupMessageIds,
        isNot(contains(byText(text)!.messageId)),
      );
    },
    timeout: const Timeout(Duration(seconds: 300)),
  );
}
