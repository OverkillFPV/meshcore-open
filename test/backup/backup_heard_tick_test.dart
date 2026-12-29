import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/connector/meshcore_protocol.dart';
import 'package:meshcore_open/connector/raw_packet.dart';
import 'package:meshcore_open/models/channel_message.dart';
import 'package:meshcore_open/review_mode/review_radio.dart';
import 'package:meshcore_open/services/app_settings_service.dart';
import 'package:meshcore_open/services/backup_companion_service.dart';
import 'package:meshcore_open/services/message_retry_service.dart';
import 'package:meshcore_open/services/path_history_service.dart';
import 'package:meshcore_open/services/storage_service.dart';
import 'package:meshcore_open/storage/history_store.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:pointycastle/export.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Header bits: route 1 (next hop), payload type 5 (GRP_TXT), version 0.
const int _headerNextHopGrpText = 0x15;
const int _grpTextPayloadType = 5;

late MeshCoreConnector primary;
late MeshCoreConnector backup;
late BackupCompanionService service;
late AppSettingsService settings;
late MessageRetryService primaryRetry;
late MessageRetryService backupRetry;

Future<void> _waitFor(bool Function() condition, {int seconds = 25}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('Timed out waiting for condition');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Uint8List _encryptPadded(Uint8List psk, Uint8List plain) {
  final padded = Uint8List(((plain.length + 15) ~/ 16) * 16)
    ..setRange(0, plain.length, plain);
  final cipher = ECBBlockCipher(AESEngine())..init(true, KeyParameter(psk));
  final out = Uint8List(padded.length);
  for (var i = 0; i < padded.length; i += 16) {
    cipher.processBlock(padded, i, out, i);
  }
  return out;
}

List<int> _mac2(Uint8List psk, Uint8List encrypted) {
  final key32 = Uint8List(32)..setRange(0, psk.length, psk);
  final mac = crypto.Hmac(crypto.sha256, key32).convert(encrypted).bytes;
  return [mac[0], mac[1]];
}

({Uint8List frame, String hash}) _heardPacket({
  required Uint8List psk,
  required String sender,
  required String text,
  required int timestampSecs,
}) {
  final plain = BytesBuilder()
    ..add(
      Uint8List(4)
        ..buffer.asByteData().setUint32(0, timestampSecs, Endian.little),
    )
    ..addByte(0)
    ..add(utf8.encode('$sender: $text'))
    ..addByte(0);
  final encrypted = _encryptPadded(psk, plain.toBytes());
  final mac = _mac2(psk, encrypted);
  final channelHash = crypto.sha256.convert(psk).bytes[0];
  final payload = Uint8List.fromList([channelHash, ...mac, ...encrypted]);
  final frame = Uint8List.fromList([
    pushCodeLogRxData,
    40, // snr, scaled by 4
    -72,
    _headerNextHopGrpText,
    0x01, // one path hash of width 1
    0xAB,
    ...payload,
  ]);
  return (frame: frame, hash: computePacketHash(_grpTextPayloadType, payload));
}

/// The live list entry for the primary send with [hash]; stamping replaces
/// the entry, so read it back from the connector instead of a captured copy.
ChannelMessage? _liveSend(String hash) {
  final channel = primary.channels.firstWhere((c) => c.psk.length == 16);
  for (final m in primary.getChannelMessages(channel)) {
    if (m.isOutgoing && m.packetHash == hash) return m;
  }
  return null;
}

/// Sends on the primary, then feeds it the raw packet echo that gives the send
/// its packet hash, and returns the message with it.
Future<({ChannelMessage message, String hash})> _sendAndEcho(
  String text,
) async {
  final channel = primary.channels.firstWhere((c) => c.psk.length == 16);
  await primary.sendChannelMessage(channel, text);
  final sent = primary
      .getChannelMessages(channel)
      .lastWhere((m) => m.isOutgoing && m.text == text);

  final predicted = _heardPacket(
    psk: channel.psk,
    sender: primary.selfName!,
    text: text,
    timestampSecs: sent.timestamp.millisecondsSinceEpoch ~/ 1000,
  );
  primary.handleFrameForTest(predicted.frame);
  await _waitFor(
    () => primary
        .getChannelMessages(channel)
        .any((m) => m.isOutgoing && m.packetHash == predicted.hash),
    seconds: 12,
  );
  final message = primary
      .getChannelMessages(channel)
      .lastWhere((m) => m.isOutgoing && m.packetHash == predicted.hash);
  return (message: message, hash: predicted.hash);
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
    primaryRetry = MessageRetryService();
    backupRetry = MessageRetryService();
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

    primary.reviewRadioFactoryForTest = () => ReviewRadio(
      scheduledMessageInterval: const Duration(hours: 1),
      ackDelay: const Duration(milliseconds: 20),
      replyDelay: const Duration(hours: 1),
    );
    await primary.connectReview();
    await _waitFor(
      () =>
          primary.isConnected &&
          primary.channels.isNotEmpty &&
          primary.channelMapConfirmed &&
          primary.selfName != null,
    );
    // Let the post-send backoff and radio-quiet windows age out.
    await Future<void>.delayed(const Duration(seconds: 9));
  });

  tearDownAll(() async {
    await primary.disconnect(manual: true);
    primary.dispose();
    backup.dispose();
    primaryRetry.dispose();
    backupRetry.dispose();
  });

  test(
    'initialize wires the service into both connectors as main.dart does',
    () async {
      expect(primary.backupLink, same(service));
      expect(primary.backupServiceNotify, same(service));
      expect(backup.backupMessageSink, same(service));
      expect(backup.backupHashSink, same(service));
      expect(backup.onForwardQueueId, isNotNull);
      expect(backup.onForwardErrQueueId, isNotNull);
      expect(service.canManage, isFalse);
      expect(service.rememberedTarget, isNull);
    },
  );

  test(
    'the hash path from the backup reaches the primary matching send',
    () async {
      final ticked = await _sendAndEcho('hash path probe');
      expect(ticked.message.heardViaBackup, isFalse);
      expect(primary.heardViaBackupMessageIds, isEmpty);

      var notifies = 0;
      void listener() => notifies++;
      primary.addListener(listener);
      addTearDown(() => primary.removeListener(listener));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      notifies = 0;

      service.onGroupPacketHash(ticked.hash);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      // With markHeardViaBackup stamping correctly, the hash path lands the
      // tick on the matching send and notifies once.
      expect(_liveSend(ticked.hash)!.heardViaBackup, isTrue);
      expect(primary.heardViaBackupMessageIds, contains(ticked.hash));
      expect(notifies, greaterThan(0));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'a hash the primary already recorded is deduped without notifying',
    () async {
      const hash = 'aabbccddeeff0011';
      var notifies = 0;
      void listener() => notifies++;
      service.addListener(listener);
      primary.addListener(listener);
      addTearDown(() {
        service.removeListener(listener);
        primary.removeListener(listener);
      });

      primary.heardViaBackupMessageIds.add(hash);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      notifies = 0;

      service.onGroupPacketHash(hash);
      service.onGroupPacketHash(hash);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(primary.heardViaBackupMessageIds, contains(hash));
      expect(notifies, 0);
    },
  );

  test(
    'the tick stamps the matching send as heard via backup and notifies once',
    () async {
      final ticked = await _sendAndEcho('intended tick probe');

      var notifies = 0;
      void listener() => notifies++;
      primary.addListener(listener);
      addTearDown(() => primary.removeListener(listener));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      notifies = 0;

      service.onGroupPacketHash(ticked.hash);
      await _waitFor(() => notifies > 0, seconds: 3);
      expect(_liveSend(ticked.hash)!.heardViaBackup, isTrue);
      expect(primary.heardViaBackupMessageIds, contains(ticked.hash));

      notifies = 0;
      service.onGroupPacketHash(ticked.hash);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(notifies, 0);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
