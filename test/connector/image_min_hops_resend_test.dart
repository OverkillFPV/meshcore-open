import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/connector/meshcore_protocol.dart';
import 'package:meshcore_open/models/channel.dart';
import 'package:meshcore_open/review_mode/review_radio.dart';
import 'package:meshcore_open/review_mode/review_script.dart';
import 'package:meshcore_open/services/app_debug_log_service.dart';
import 'package:meshcore_open/services/app_settings_service.dart';
import 'package:meshcore_open/services/image_chunk_transport.dart';
import 'package:meshcore_open/services/message_retry_service.dart';
import 'package:meshcore_open/services/path_history_service.dart';
import 'package:meshcore_open/services/storage_service.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:meshcore_open/widgets/image_send_codec_binding.dart';
import 'package:pointycastle/export.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _waitFor(bool Function() condition, {int seconds = 30}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('Timed out waiting for condition');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

Uint8List _psk(int slot) =>
    Channel.parsePskHex(ReviewScript.channels[slot].pskHex);

/// A raw-log frame for a repeater re-flooding [blob] on [psk]'s channel at
/// [hops] repeaters, encrypted the way createGroupDatagram does.
Uint8List _logRxGroupData(Uint8List psk, Uint8List blob, {required int hops}) {
  final plain = <int>[
    dataTypeAeicImage & 0xFF,
    dataTypeAeicImage >> 8,
    blob.length,
    ...blob,
  ];
  final padded = Uint8List(((plain.length + 15) ~/ 16) * 16)
    ..setRange(0, plain.length, plain);
  final cipher = ECBBlockCipher(AESEngine())..init(true, KeyParameter(psk));
  final encrypted = Uint8List(padded.length);
  for (var i = 0; i < padded.length; i += 16) {
    cipher.processBlock(padded, i, encrypted, i);
  }
  final key32 = Uint8List(32)..setRange(0, 16, psk);
  final mac = crypto.Hmac(crypto.sha256, key32).convert(encrypted).bytes;
  final channelHash = crypto.sha256.convert(psk).bytes[0];
  return Uint8List.fromList([
    pushCodeLogRxData,
    40, // snr
    0xA0, // rssi
    0x19, // flood route, GRP_DATA payload
    hops, // path length: one 1-byte hash per hop
    for (var i = 0; i < hops; i++) 0x42 + i,
    channelHash,
    mac[0],
    mac[1],
    ...encrypted,
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MeshCoreConnector connector;
  late AppDebugLogService debugLog;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
    final settings = AppSettingsService();
    await settings.loadSettings();
    await settings.setChannelMinHopsEnabled(true);
    await settings.setChannelMinHops(2);
    await settings.setChannelMinHopsRetries(2);
    debugLog = AppDebugLogService()..setEnabled(true);
    connector = MeshCoreConnector();
    connector.initialize(
      retryService: MessageRetryService(),
      pathHistoryService: PathHistoryService(StorageService()),
      appSettingsService: settings,
      appDebugLogService: debugLog,
    );
    connector.reviewRadioFactoryForTest = () => ReviewRadio(
      scheduledMessageInterval: const Duration(hours: 1),
      ackDelay: const Duration(milliseconds: 50),
      replyDelay: const Duration(hours: 1),
    );
    await connector.connectReview();
    await _waitFor(() => connector.channelMapConfirmed, seconds: 8);
  });

  tearDownAll(() async {
    await connector.disconnect();
    connector.dispose();
  });

  Future<ImageChunkSet> sendImage({
    required int slot,
    required int imgId,
  }) async {
    final chunkSet = buildImageChunks(
      payload: Uint8List.fromList(List<int>.generate(200, (i) => i & 0xFF)),
      metadata: const ImageStreamMetadata(rate: ImageCodecRatePoint.standard),
      senderPrefix: senderPrefixFromKey(connector.selfPublicKey)!,
      imgId: imgId,
    );
    expect(
      await connector.sendImageChunks(
        chunkSet.blobs,
        channelIndex: slot,
        interChunkDelay: Duration.zero,
      ),
      isTrue,
    );
    return chunkSet;
  }

  bool resent(int imgId) => debugLog.entries.any(
    (e) =>
        e.tag == 'Image resend' &&
        e.message.contains('Image $imgId:') &&
        e.message.contains('resending'),
  );

  test('a chunk echoed short of the required hops is resent', () async {
    final chunkSet = await sendImage(slot: 0, imgId: 91);
    expect(chunkSet.blobs.length, 3);
    // Watched from the moment the send finishes.
    expect(connector.imageResendProgress(0, 91), isNotNull);

    // Chunks 1 and 2 travelled 2 hops; chunk 0 only reached 1.
    connector.handleFrameForTest(
      _logRxGroupData(_psk(0), chunkSet.blobs[1], hops: 2),
    );
    connector.handleFrameForTest(
      _logRxGroupData(_psk(0), chunkSet.blobs[2], hops: 2),
    );
    connector.handleFrameForTest(
      _logRxGroupData(_psk(0), chunkSet.blobs[0], hops: 1),
    );

    await _waitFor(() => resent(91));
    final line = debugLog.entries.lastWhere(
      (e) => e.tag == 'Image resend' && e.message.contains('Image 91:'),
    );
    expect(line.message, contains('1 of 3'));
  });

  test('a chunk echoed at the required hops is not resent', () async {
    final chunkSet = await sendImage(slot: 0, imgId: 92);
    for (var i = 0; i < chunkSet.blobs.length; i++) {
      connector.handleFrameForTest(
        _logRxGroupData(_psk(0), chunkSet.blobs[i], hops: 2),
      );
    }
    // Longer than the echo window plus a resend round: nothing is short, so
    // nothing goes out and the watch is closed.
    await Future<void>.delayed(const Duration(seconds: 17));
    expect(resent(92), isFalse);
    expect(connector.imageResendProgress(0, 92), isNull);
  });
}
