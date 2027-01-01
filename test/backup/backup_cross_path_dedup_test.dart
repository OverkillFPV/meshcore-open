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
// two tests share a second (a cross-test collision would make counts ambiguous).
const int _tsT1 = 1780100001;
const int _tsT2 = 1780100002;
const int _tsT3 = 1780100003;
const int _tsT4 = 1780100004;
const int _tsT5 = 1780100005;
const int _tsT9 = 1780100009;
const int _tsT10 = 1780100010;

// Senders kept distinct per test for the same reason. They must not match the
// review script's self name, which the raw path drops when the path is empty.
const String _senderT1 = 'Alice';
const String _senderT2 = 'Bob';
const String _senderT3 = 'Carol';
const String _senderT4 = 'Dave';
const String _senderT5 = 'Erin';
const String _senderT9 = 'Frank';
const String _senderT10 = 'Gina';

// Texts use SMAZ dictionary words so they stay SMAZ-able: both receive paths
// run the wire text through the SMAZ prefix decoder before comparing, so these
// texts decode identically whether or not the builder compressed them.
const String _textT1 = 'the backup heard this packet first';
const String _textT2 = 'the primary mesh heard this packet first';
const String _textT3a = 'the same sender says one thing';
const String _textT3b = 'the same sender says another thing';
const String _textT4 = 'the frame path and the raw path agree';
const String _textT5 = 'the backup heard this one live';
const String _textT6 = 'we sent this and the backup heard it';
const String _textT7 = 'we sent this and both paths heard it';
const String _textT8 = 'this one is only on the primary list';
const String _textT9 = 'the backup heard this on a colliding hash';
const String _textT10 = 'the primary has this exact key only';

// T6/T7 are our own sends, so their builder sender is deliberately the review
// script's self name: with a path byte the raw path keeps them.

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
/// [path] is the repeater path bytes — empty for a direct arrival, a mesh
/// repeat when non-empty. Wire text passes through the SMAZ compressor,
/// matching what a firmware would send for a compressible message.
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

/// The frame path builder (RESP_CODE_CHANNEL_MSG_RECV V3), the same delivery
/// the existing sync-pipeline tests use. This is the pipeline the backup
/// connector forwards heard messages through to the primary store.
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

Channel _named(MeshCoreConnector connector, String name) =>
    connector.channels.firstWhere((c) => c.name == name);

List<ChannelMessage> _primaryMessages() =>
    primary.getChannelMessages(_channel(primary));

List<ChannelMessage> _primaryMatching(String text) =>
    _primaryMessages().where((m) => m.text == text).toList();

/// The single live primary entry for [text]; stamping replaces entries, so
/// read it back from the connector instead of a captured copy.
ChannelMessage _live(String text) => _primaryMatching(text).single;

/// Sends [text] on the primary, then feeds it the raw packet echo that gives
/// the send its packet hash, so a backup arrival of the same packet — and the
/// tick — have something to match. Returns the send's timestamp-second, the
/// packet hash, and the exact frame the backup can hear again.
Future<({int timestampSecs, String hash, Uint8List frame})>
_sendAndHashOnPrimary(String text) async {
  final channel = _channel(primary);
  await primary.sendChannelMessage(channel, text);
  final sent = primary
      .getChannelMessages(channel)
      .lastWhere((m) => m.isOutgoing && m.text == text);
  final timestampSecs = sent.timestamp.millisecondsSinceEpoch ~/ 1000;
  final echo = _heardPacketRaw(
    psk: channel.psk,
    sender: primary.selfName!,
    text: text,
    timestampSecs: timestampSecs,
    path: const [0xAB],
  );
  primary.handleFrameForTest(echo.frame);
  await _waitFor(
    () => primary
        .getChannelMessages(channel)
        .any((m) => m.isOutgoing && m.packetHash == echo.hash),
    seconds: 12,
  );
  return (timestampSecs: timestampSecs, hash: echo.hash, frame: echo.frame);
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

  // Delivering a group-text frame on the backup connector stores its copy on
  // the backup (in-memory only, storage unbound — expected) and forwards the
  // full message to the primary through the service:
  // backupMessageSink.onIncomingChannelMessage →
  // primary.addBackupChannelMessage, stamped egress='via_backup' on first
  // arrival. Both paths feed that sink: the frame pipeline
  // (RESP_CODE_CHANNEL_MSG_RECV V3) and the live raw-packet path
  // (PUSH_CODE_LOG_RX_DATA), so every group-text arrival the backup hears
  // reaches the primary store, whichever path it arrived on.

  test(
    'backup-first: the primary store keeps one entry and the mesh repeat merges into it',
    () async {
      final slot = _channel(primary).index;

      // Arrival 1: the backup hears the packet directly (no path bytes) and
      // forwards it; the primary store entry comes through the service.
      backup.handleFrameForTest(
        _channelMessageFrame(
          channelIndex: slot,
          sender: _senderT1,
          text: _textT1,
          timestampSecs: _tsT1,
        ),
      );
      await _waitFor(() => _primaryMatching(_textT1).length == 1);
      expect(_primaryMatching(_textT1).single.egress, 'via_backup');

      // Arrival 2: the same packet reaches the primary's own raw path with a
      // path byte — a mesh repeat. Its raw packet hash is a different namespace
      // from the forwarded entry's c: content hash, so the same-second
      // sender/text heuristic must merge, not add a second entry.
      primary.handleFrameForTest(
        _heardPacketRaw(
          psk: _channel(primary).psk,
          sender: _senderT1,
          text: _textT1,
          timestampSecs: _tsT1,
          path: const [0xAB],
        ).frame,
      );
      await _waitFor(() => _primaryMatching(_textT1).single.repeatCount == 1);

      expect(_primaryMatching(_textT1), hasLength(1));
      final entry = _primaryMatching(_textT1).single;
      expect(entry.egress, 'via_backup');
      expect(entry.repeatCount, 1);
      expect(entry.isOutgoing, isFalse);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'primary-first: the mesh arrival keeps its egress and the backup copy merges into it',
    () async {
      final slot = _channel(primary).index;

      // Arrival 1: the same packet arrives live on the primary's own raw path
      // with path bytes. It is stored straight away with default mesh egress.
      primary.handleFrameForTest(
        _heardPacketRaw(
          psk: _channel(primary).psk,
          sender: _senderT2,
          text: _textT2,
          timestampSecs: _tsT2,
          path: const [0xAB],
        ).frame,
      );
      await _waitFor(() => _primaryMatching(_textT2).length == 1);
      expect(_primaryMatching(_textT2).single.egress, 'mesh');

      // Arrival 2: the backup hears it directly and forwards it. The forwarded
      // copy (c: content hash) must merge into the raw-hash entry.
      backup.handleFrameForTest(
        _channelMessageFrame(
          channelIndex: slot,
          sender: _senderT2,
          text: _textT2,
          timestampSecs: _tsT2,
        ),
      );
      await _waitFor(() => _primaryMatching(_textT2).single.repeatCount == 1);

      expect(_primaryMatching(_textT2), hasLength(1));
      final entry = _primaryMatching(_textT2).single;
      expect(entry.egress, 'mesh');
      expect(entry.repeatCount, 1);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'same namespace, different text: the same sender in the same second stays two entries',
    () async {
      final slot = _channel(primary).index;

      // Arrival 1 on the primary, then arrival 2 through the backup — same
      // sender, same timestamp-second, but different text: different content
      // hashes in the same namespace, so dedup must NOT merge them.
      primary.handleFrameForTest(
        _channelMessageFrame(
          channelIndex: slot,
          sender: _senderT3,
          text: _textT3a,
          timestampSecs: _tsT3,
        ),
      );
      await _waitFor(() => _primaryMatching(_textT3a).length == 1);

      backup.handleFrameForTest(
        _channelMessageFrame(
          channelIndex: slot,
          sender: _senderT3,
          text: _textT3b,
          timestampSecs: _tsT3,
        ),
      );
      await _waitFor(() => _primaryMatching(_textT3b).length == 1);

      expect(_primaryMatching(_textT3a), hasLength(1));
      expect(_primaryMatching(_textT3b), hasLength(1));
      final first = _primaryMatching(_textT3a).single;
      final second = _primaryMatching(_textT3b).single;
      expect(second.messageId, isNot(first.messageId));
      expect(first.egress, 'mesh');
      expect(second.egress, 'via_backup');
      expect(first.repeatCount, 0);
      expect(second.repeatCount, 0);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'sync-path first, raw-path second: cross-namespace merge into one entry',
    () async {
      final slot = _channel(primary).index;

      // Arrival 1: the backup's frame pipeline (content hash, 'c:' prefix).
      backup.handleFrameForTest(
        _channelMessageFrame(
          channelIndex: slot,
          sender: _senderT4,
          text: _textT4,
          timestampSecs: _tsT4,
        ),
      );
      await _waitFor(() => _primaryMatching(_textT4).length == 1);
      final forwarded = _primaryMatching(_textT4).single;
      expect(forwarded.egress, 'via_backup');
      expect(forwarded.packetHash, startsWith('c:'));
      final messageId = forwarded.messageId;

      // Arrival 2: the same packet on the primary's raw path (packet hash).
      // Exact-hash dedup cannot match across namespaces, so the
      // same-second/sender/text heuristic merges it into the forwarded entry.
      primary.handleFrameForTest(
        _heardPacketRaw(
          psk: _channel(primary).psk,
          sender: _senderT4,
          text: _textT4,
          timestampSecs: _tsT4,
          path: const [0xAB],
        ).frame,
      );
      await _waitFor(() => _primaryMatching(_textT4).single.repeatCount == 1);

      expect(_primaryMatching(_textT4), hasLength(1));
      final entry = _primaryMatching(_textT4).single;
      expect(entry.messageId, messageId);
      expect(entry.packetHash, startsWith('c:'));
      expect(entry.egress, 'via_backup');
      expect(entry.repeatCount, 1);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  // From here on the arrivals are live raw packets on the backup: the raw path
  // forwards the full message, so the primary store entry is the forwarded
  // copy, stamped on first arrival.

  test(
    'backup live raw arrival: the full message is forwarded once and stamped',
    () async {
      final heard = _heardPacketRaw(
        psk: _channel(backup).psk,
        sender: _senderT5,
        text: _textT5,
        timestampSecs: _tsT5,
        path: const [0xCD],
      );
      final primaryHashes = primary.heardViaBackupMessageIds.length;

      var notifies = 0;
      void listener() => notifies++;
      primary.addListener(listener);
      addTearDown(() => primary.removeListener(listener));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      notifies = 0;

      backup.handleFrameForTest(heard.frame);
      await _waitFor(() => notifies > 0, seconds: 6);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(_primaryMatching(_textT5), hasLength(1));
      final entry = _live(_textT5);
      expect(entry.egress, 'via_backup');
      expect(entry.packetHash, heard.hash);
      // Forwarded once: a second entry would mean a double forward, and the
      // hash tick for another node's packet has no matching send.
      expect(primary.heardViaBackupMessageIds.length, primaryHashes);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'self-send tick: the backup raw arrival ticks the send and the frame pipeline duplicate merges',
    () async {
      final sent = await _sendAndHashOnPrimary(_textT6);
      expect(_live(_textT6).isOutgoing, isTrue);
      expect(_live(_textT6).heardViaBackup, isFalse);
      expect(_live(_textT6).packetHash, sent.hash);

      var notifies = 0;
      void listener() => notifies++;
      primary.addListener(listener);
      addTearDown(() => primary.removeListener(listener));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      notifies = 0;

      // The backup hears the same packet: the hash sink ticks the send, and the
      // forwarded copy merges into it by exact hash match. The connector
      // batcher coalesces the tick, forward and relay notifies into one flush,
      // so poll for both the stamp and the notify.
      backup.handleFrameForTest(sent.frame);
      await _waitFor(() => _live(_textT6).heardViaBackup && notifies == 1);
      expect(_live(_textT6).repeatCount, 2);
      expect(primary.heardViaBackupMessageIds, contains(sent.hash));

      // The same packet arrives on the backup via the frame pipeline: the
      // duplicate forward merges through the cross-namespace heuristic without
      // adding a second entry, and the tick is not stamped twice.
      backup.handleFrameForTest(
        _channelMessageFrame(
          channelIndex: _channel(primary).index,
          sender: primary.selfName!,
          text: _textT6,
          timestampSecs: sent.timestampSecs,
          path: const [0xAB],
        ),
      );
      await _waitFor(() => notifies > 1);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(notifies, 2);
      expect(_primaryMatching(_textT6), hasLength(1));
      expect(_live(_textT6).heardViaBackup, isTrue);
      expect(_live(_textT6).packetHash, sent.hash);
      expect(_live(_textT6).repeatCount, 3);
      expect(
        _primaryMessages().where((m) => m.heardViaBackup).toList(),
        hasLength(1),
      );
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'primary raw arrival first: the backup raw arrival merges, the entry keeps mesh egress',
    () async {
      final sent = await _sendAndHashOnPrimary(_textT7);
      expect(_live(_textT7).isOutgoing, isTrue);
      expect(_live(_textT7).egress, 'mesh');

      var notifies = 0;
      void listener() => notifies++;
      primary.addListener(listener);
      addTearDown(() => primary.removeListener(listener));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      notifies = 0;

      // The same packet on the backup: exact hash match, so the forwarded copy
      // merges into the entry and its stamp is dropped; the hash sink ticks the
      // send because the hash matches a primary outgoing message.
      backup.handleFrameForTest(sent.frame);
      await _waitFor(() => notifies > 0, seconds: 6);
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(_primaryMatching(_textT7), hasLength(1));
      final entry = _live(_textT7);
      expect(entry.egress, 'mesh');
      expect(entry.heardViaBackup, isTrue);
      expect(entry.packetHash, sent.hash);
      expect(entry.repeatCount, 2);
      expect(primary.heardViaBackupMessageIds, contains(sent.hash));
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'forwarded arrivals are filed under the primary channel with the exact key',
    () async {
      // A backup arrival is filed under the primary's channel with the exact
      // same key, not under the index the backup radio reported. The radios'
      // first channels share the same key (the simulated Public).
      backup.handleFrameForTest(
        _channelMessageFrame(
          channelIndex: _channel(backup).index,
          sender: _senderT1,
          text: _textT8,
          timestampSecs: _tsT1,
        ),
      );
      await _waitFor(() => _primaryMatching(_textT8).length == 1);
      expect(_live(_textT8).egress, 'via_backup');
      expect(_live(_textT8).isOutgoing, isFalse);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'a colliding first hash byte does not move a backup arrival to another channel',
    () async {
      // The broadcast channel and one named review channel share their on-air
      // 1-byte key hash, so key-hash-only matching must not pick the wrong
      // channel: the message belongs to the primary's broadcast channel.
      final broadcast = _named(primary, 'Public');
      final colliding = _named(primary, 'Hiking Group');

      backup.handleFrameForTest(
        _channelMessageFrame(
          channelIndex: _named(backup, 'Public').index,
          sender: _senderT9,
          text: _textT9,
          timestampSecs: _tsT9,
        ),
      );
      await _waitFor(() => _primaryMatching(_textT9).length == 1);
      expect(_live(_textT9).egress, 'via_backup');
      expect(_live(_textT9).isOutgoing, isFalse);
      expect(primary.getChannelMessages(broadcast), contains(_live(_textT9)));
      expect(
        primary.getChannelMessages(colliding),
        isNot(contains(_live(_textT9))),
      );
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'a backup arrival whose key only collides on the first byte is dropped',
    () async {
      // The backup heard this on a channel the primary does not have: it shares
      // only the first hash byte with the primary's channel, so the forwarded
      // copy is dropped instead of being filed under the colliding channel.
      backup.handleFrameForTest(
        _channelMessageFrame(
          channelIndex: _named(backup, 'Hiking Group').index,
          sender: _senderT10,
          text: _textT10,
          timestampSecs: _tsT10,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(_primaryMatching(_textT10), isEmpty);
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );
}
