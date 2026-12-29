import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/connector/meshcore_protocol.dart';
import 'package:meshcore_open/models/channel.dart';
import 'package:meshcore_open/models/channel_message.dart';
import 'package:meshcore_open/review_mode/review_frames.dart';
import 'package:meshcore_open/review_mode/review_radio.dart';
import 'package:meshcore_open/services/app_settings_service.dart';
import 'package:meshcore_open/services/backup_companion_service.dart';
import 'package:meshcore_open/services/message_retry_service.dart';
import 'package:meshcore_open/services/path_history_service.dart';
import 'package:meshcore_open/services/storage_service.dart';
import 'package:meshcore_open/storage/history_store.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Answers the connect handshake but never a channel send, so the send's
// pending queue entry stays open until the forwarded ack is delivered.
class _SilentOnChannelSendRadio extends ReviewRadio {
  _SilentOnChannelSendRadio()
    : super(
        scheduledMessageInterval: const Duration(hours: 1),
        ackDelay: const Duration(hours: 1),
        replyDelay: const Duration(hours: 1),
      );

  @override
  void handle(Uint8List frame) {
    if (frame.isNotEmpty && frame[0] == cmdSendChannelTxtMsg) return;
    super.handle(frame);
  }
}

Future<void> _waitFor(bool Function() condition, {int seconds = 25}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('Timed out waiting for condition');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

late MeshCoreConnector primary;
late MeshCoreConnector backup;
late BackupCompanionService service;
late List<MessageRetryService> retries;

Future<void> _connect(MeshCoreConnector connector) async {
  connector.reviewRadioFactoryForTest = _SilentOnChannelSendRadio.new;
  await connector.connectReview();
  await _waitFor(
    () =>
        connector.isConnected &&
        connector.channels.isNotEmpty &&
        connector.channelMapConfirmed,
  );
}

Channel _channel(MeshCoreConnector connector) => connector.channels.first;

ChannelMessage? _byId(String id) {
  for (final m in primary.getChannelMessages(_channel(primary))) {
    if (m.messageId == id) return m;
  }
  return null;
}

/// Starts a real channel send whose pending queue entry stays open and
/// returns its message id.
Future<String> _pendingSend(String text) async {
  unawaited(
    primary
        .sendChannelMessage(_channel(primary), text)
        .catchError((Object _) {}),
  );
  await _waitFor(
    () => primary
        .getChannelMessages(_channel(primary))
        .where((m) => m.isOutgoing && m.text == text)
        .isNotEmpty,
  );
  // The quiet and backoff windows are already spent from the earlier send, so
  // the frame goes out and registers on the pending ack queue promptly.
  await Future<void>.delayed(const Duration(seconds: 2));
  final message = primary
      .getChannelMessages(_channel(primary))
      .lastWhere((m) => m.isOutgoing && m.text == text);
  expect(message.status, ChannelMessageStatus.pending);
  return message.messageId;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
    HistoryStore.reset();

    final settings = AppSettingsService();
    await settings.loadSettings();

    final primaryRetry = MessageRetryService();
    final backupRetry = MessageRetryService();
    retries = [primaryRetry, backupRetry];
    primary = MeshCoreConnector();
    backup = MeshCoreConnector()..backupRole = true;
    primary.initialize(
      retryService: primaryRetry,
      pathHistoryService: PathHistoryService(StorageService()),
      appSettingsService: settings,
    );
    backup.initialize(
      retryService: backupRetry,
      pathHistoryService: PathHistoryService(StorageService()),
    );

    service = BackupCompanionService(
      primaryConnector: primary,
      backupConnector: backup,
      appSettingsService: settings,
    );
    await service.initialize();

    expect(primary.backupLink, same(service));
    expect(primary.backupServiceNotify, same(service));
    expect(backup.backupMessageSink, same(service));
    expect(backup.backupHashSink, same(service));
    expect(backup.onForwardQueueId, isNotNull);
    expect(backup.onForwardErrQueueId, isNotNull);

    await _connect(primary);
    await _connect(backup);
    // Let the post-inbound backoff and radio-quiet windows age out.
    await Future<void>.delayed(const Duration(seconds: 9));
  });

  tearDownAll(() async {
    await primary.disconnect(manual: true);
    await backup.disconnect(manual: true);
    primary.dispose();
    backup.dispose();
    for (final retry in retries) {
      retry.dispose();
    }
  });

  test(
    'handleForwardedQueueId resolves the primary pending send as sent',
    () async {
      final messageId = await _pendingSend('forwarded ok probe');

      service.onBackupQueueId(messageId);

      await _waitFor(
        () => _byId(messageId)!.status == ChannelMessageStatus.sent,
        seconds: 8,
      );
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test('handleForwardedErrQueueId fails the primary pending send', () async {
    final messageId = await _pendingSend('forwarded err probe');

    service.onBackupErrQueueId(messageId);

    await _waitFor(
      () => _byId(messageId)!.status == ChannelMessageStatus.failed,
      seconds: 8,
    );
  }, timeout: const Timeout(Duration(seconds: 90)));

  test(
    'an OK for a frame written over the backup resolves the primary send',
    () async {
      final messageId = await _pendingSend('chain ok probe');

      unawaited(
        backup.writeFrameOverTransport(
          buildSendChannelTextMsgFrame(
            _channel(primary).index,
            'chain ok probe',
          ),
          queueId: messageId,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      backup.handleFrameForTest(ReviewFrames.ok());

      await _waitFor(
        () => _byId(messageId)!.status == ChannelMessageStatus.sent,
        seconds: 10,
      );
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'an ERR for a frame written over the backup fails the primary send',
    () async {
      final messageId = await _pendingSend('chain err probe');

      unawaited(
        backup.writeFrameOverTransport(
          buildSendChannelTextMsgFrame(
            _channel(primary).index,
            'chain err probe',
          ),
          queueId: messageId,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      backup.handleFrameForTest(ReviewFrames.err());

      await _waitFor(
        () => _byId(messageId)!.status == ChannelMessageStatus.failed,
        seconds: 10,
      );
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
