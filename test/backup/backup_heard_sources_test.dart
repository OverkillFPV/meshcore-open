import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/connector/meshcore_protocol.dart';
import 'package:meshcore_open/connector/raw_packet.dart';
import 'package:meshcore_open/helpers/smaz.dart';
import 'package:meshcore_open/models/channel.dart';
import 'package:meshcore_open/models/channel_message.dart';
import 'package:meshcore_open/review_mode/review_frames.dart';
import 'package:meshcore_open/review_mode/review_radio.dart';
import 'package:meshcore_open/services/app_settings_service.dart';
import 'package:meshcore_open/services/backup_companion_service.dart';
import 'package:meshcore_open/services/message_retry_service.dart';
import 'package:meshcore_open/services/path_history_service.dart';
import 'package:meshcore_open/services/storage_service.dart';
import 'package:meshcore_open/storage/channel_message_store.dart';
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

// Fixed seconds per test so "same timestamp-second" is deterministic, and no
// two tests share a second.
const int _tsT1 = 1780200001;
const int _tsT2 = 1780200002;
const int _tsT3 = 1780200003;
const int _tsT4 = 1780200004;

const String _senderT1 = 'Alice';
const String _senderT2 = 'Bob';
const String _senderT3 = 'Carol';
const String _senderT4 = 'Dave';

// Texts use SMAZ dictionary words so they stay SMAZ-able: both receive paths
// decode the wire text before comparing.
const String _textT1 = 'the backup heard this one alone';
const String _textT2 = 'the main radio heard this one alone';
const String _textT3 = 'the backup heard this first and main joined';
const String _textT4 = 'the main radio heard this first and backup joined';
const String _textT5 = 'we sent this and the backup confirmed it';

const List<int> _pathCd = [0xCD];
const List<int> _pathAb = [0xAB];
const List<int> _pathEf = [0xEF];

const _deviceScope = 'abcdef012345';
const _channelId = '0123456789abcdef';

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

/// The raw-packet path builder (PUSH_CODE_LOG_RX_DATA): encrypts the whole
/// packet and hashes it, so arrivals on this path carry raw packet hashes.
({Uint8List frame, String hash}) _heardPacketRaw({
  required Uint8List psk,
  required String sender,
  required String text,
  required int timestampSecs,
  List<int> path = const [],
}) {
  final plain = BytesBuilder()
    ..add(
      Uint8List(4)
        ..buffer.asByteData().setUint32(0, timestampSecs, Endian.little),
    )
    ..addByte(0)
    ..add(utf8.encode('$sender: ${Smaz.encodeIfSmaller(text)}'))
    ..addByte(0);
  final encrypted = _encryptPadded(psk, plain.toBytes());
  final mac = _mac2(psk, encrypted);
  final channelHash = crypto.sha256.convert(psk).bytes[0];
  final payload = Uint8List.fromList([channelHash, ...mac, ...encrypted]);
  final pathLenRaw = path.isEmpty ? 0x00 : path.length;
  final frame = Uint8List.fromList([
    pushCodeLogRxData,
    40, // snr, scaled by 4
    -72,
    _headerNextHopGrpText,
    pathLenRaw,
    ...path,
    ...payload,
  ]);
  return (frame: frame, hash: computePacketHash(_grpTextPayloadType, payload));
}

/// The frame path builder (RESP_CODE_CHANNEL_MSG_RECV V3): the delivery the
/// backup connector forwards heard messages through to the primary store.
Uint8List _channelMessageFrame({
  required int channelIndex,
  required String sender,
  required String text,
  required int timestampSecs,
  List<int>? path,
}) {
  return ReviewFrames.channelMessage(
    channelIndex: channelIndex,
    sender: sender,
    message: Smaz.encodeIfSmaller(text),
    timestampSecs: timestampSecs,
    path: path == null || path.isEmpty ? null : Uint8List.fromList(path),
  );
}

Channel _channel(MeshCoreConnector connector) =>
    connector.channels.firstWhere((c) => c.psk.length == 16);

List<ChannelMessage> _primaryMessages() =>
    primary.getChannelMessages(_channel(primary));

List<ChannelMessage> _primaryMatching(String text) =>
    _primaryMessages().where((m) => m.text == text).toList();

/// The single live primary entry for [text]; stamping replaces entries, so
/// read it back from the connector instead of a captured copy.
ChannelMessage _live(String text) => _primaryMatching(text).single;

List<String> tagsFor(ChannelMessage entry, List<int> path) =>
    entry.pathSources[ChannelMessage.pathKey(path)] ?? const [];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
    HistoryStore.reset();
    ChannelMessageStore().forgetArchive();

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

    await _connectReview(primary);
    await _connectReview(backup);
    // Let the post-connect backoff and radio-quiet windows age out.
    await Future<void>.delayed(const Duration(seconds: 9));
  });

  tearDownAll(() async {
    await primary.disconnect(manual: true);
    await backup.disconnect(manual: true);
    primary.dispose();
    backup.dispose();
    primaryRetry.dispose();
    backupRetry.dispose();
  });

  test(
    'a backup-only arrival is tagged backup and reads as backup-only',
    () async {
      final slot = _channel(backup).index;
      backup.handleFrameForTest(
        _channelMessageFrame(
          channelIndex: slot,
          sender: _senderT1,
          text: _textT1,
          timestampSecs: _tsT1,
        ),
      );
      await _waitFor(() => _primaryMatching(_textT1).length == 1);
      final entry = _live(_textT1);
      expect(entry.heardSources, [ChannelMessage.sourceBackup]);
      expect(entry.backupOnlyHeard, isTrue);
      expect(entry.dualHeardViaBackup, isFalse);
      expect(entry.heardByBackupRadio, isTrue);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test('a primary arrival is tagged main and shows no backup badge', () async {
    primary.handleFrameForTest(
      _heardPacketRaw(
        psk: _channel(primary).psk,
        sender: _senderT2,
        text: _textT2,
        timestampSecs: _tsT2,
        path: _pathEf,
      ).frame,
    );
    await _waitFor(() => _primaryMatching(_textT2).length == 1);
    final entry = _live(_textT2);
    expect(entry.heardSources, [ChannelMessage.sourceMain]);
    expect(entry.backupOnlyHeard, isFalse);
    expect(entry.dualHeardViaBackup, isFalse);
    expect(tagsFor(entry, _pathEf), [ChannelMessage.sourceMain]);
  }, timeout: const Timeout(Duration(seconds: 90)));

  test(
    'backup-first arrival keeps its path tag and the primary merge reads dual',
    () async {
      final slot = _channel(backup).index;
      backup.handleFrameForTest(
        _channelMessageFrame(
          channelIndex: slot,
          sender: _senderT3,
          text: _textT3,
          timestampSecs: _tsT3,
          path: _pathCd,
        ),
      );
      await _waitFor(() => _primaryMatching(_textT3).length == 1);
      expect(tagsFor(_live(_textT3), _pathCd), [ChannelMessage.sourceBackup]);

      // The same packet on the primary's raw path with other path bytes: a
      // mesh repeat that merges via the same-second heuristic.
      primary.handleFrameForTest(
        _heardPacketRaw(
          psk: _channel(primary).psk,
          sender: _senderT3,
          text: _textT3,
          timestampSecs: _tsT3,
          path: _pathAb,
        ).frame,
      );
      await _waitFor(() => _primaryMatching(_textT3).single.repeatCount == 1);

      final entry = _live(_textT3);
      expect(
        entry.heardSources,
        containsAll([ChannelMessage.sourceMain, ChannelMessage.sourceBackup]),
      );
      expect(entry.backupOnlyHeard, isFalse);
      expect(entry.dualHeardViaBackup, isTrue);
      expect(tagsFor(entry, _pathCd), [ChannelMessage.sourceBackup]);
      expect(tagsFor(entry, _pathAb), [ChannelMessage.sourceMain]);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'primary-first arrival keeps its tag and the backup forward adds its own',
    () async {
      primary.handleFrameForTest(
        _heardPacketRaw(
          psk: _channel(primary).psk,
          sender: _senderT4,
          text: _textT4,
          timestampSecs: _tsT4,
          path: _pathEf,
        ).frame,
      );
      await _waitFor(() => _primaryMatching(_textT4).length == 1);

      backup.handleFrameForTest(
        _channelMessageFrame(
          channelIndex: _channel(backup).index,
          sender: _senderT4,
          text: _textT4,
          timestampSecs: _tsT4,
        ),
      );
      await _waitFor(() => _primaryMatching(_textT4).single.repeatCount == 1);

      final entry = _live(_textT4);
      expect(
        entry.heardSources,
        containsAll([ChannelMessage.sourceMain, ChannelMessage.sourceBackup]),
      );
      expect(entry.backupOnlyHeard, isFalse);
      expect(entry.dualHeardViaBackup, isTrue);
      expect(tagsFor(entry, _pathEf), [ChannelMessage.sourceMain]);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'a send whose hash the primary knows gets the backup tag when backup hears it',
    () async {
      final channel = _channel(primary);
      await primary.sendChannelMessage(channel, _textT5);
      final sent = primary
          .getChannelMessages(channel)
          .lastWhere((m) => m.isOutgoing && m.text == _textT5);
      final timestampSecs = sent.timestamp.millisecondsSinceEpoch ~/ 1000;
      final echo = _heardPacketRaw(
        psk: channel.psk,
        sender: primary.selfName!,
        text: _textT5,
        timestampSecs: timestampSecs,
        path: _pathAb,
      );

      // The primary hears its own echo first: that gives the send its packet
      // hash and the main tag.
      primary.handleFrameForTest(echo.frame);
      await _waitFor(
        () => primary
            .getChannelMessages(channel)
            .any((m) => m.isOutgoing && m.packetHash == echo.hash),
        seconds: 12,
      );
      expect(_live(_textT5).heardSources, contains(ChannelMessage.sourceMain));

      // The backup hears the same packet: the hash tick adds its tag.
      backup.handleFrameForTest(echo.frame);
      await _waitFor(() => _live(_textT5).heardViaBackup);

      final entry = _live(_textT5);
      expect(
        entry.heardSources,
        containsAll([ChannelMessage.sourceMain, ChannelMessage.sourceBackup]),
      );
      expect(tagsFor(entry, _pathAb), contains(ChannelMessage.sourceMain));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test('heard sources and path tags survive a store round-trip', () async {
    final store = ChannelMessageStore()..setPublicKeyHex = _deviceScope;
    final message = ChannelMessage(
      senderName: 'Alice',
      text: 'sources must persist',
      timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      isOutgoing: false,
      channelIndex: 0,
      heardSources: const [ChannelMessage.sourceBackup],
      pathSources: const {
        '3Q==': [ChannelMessage.sourceBackup],
      },
    );

    await store.saveChannelMessages(_channelId, [message]);
    final loaded = await store.loadChannelMessages(_channelId);

    expect(loaded.single.heardSources, [ChannelMessage.sourceBackup]);
    expect(loaded.single.pathSources['3Q=='], [ChannelMessage.sourceBackup]);
    expect(loaded.single.backupOnlyHeard, isTrue);
  });
}
