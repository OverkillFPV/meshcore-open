import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/connector/meshcore_protocol.dart';
import 'package:meshcore_open/models/contact.dart';
import 'package:meshcore_open/models/path_selection.dart';
import 'package:meshcore_open/review_mode/review_radio.dart';
import 'package:meshcore_open/services/message_retry_service.dart';
import 'package:meshcore_open/services/path_history_service.dart';
import 'package:meshcore_open/services/storage_service.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _waitFor(bool Function() condition, {int seconds = 8}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('Timed out waiting for condition');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

Uint8List _discoverResp({
  required int tag,
  required List<int> key,
  int snrQuarterDb = 20,
}) {
  final tagBytes = ByteData(4)..setUint32(0, tag, Endian.little);
  return Uint8List.fromList([
    pushCodeControlData,
    snrQuarterDb & 0xFF,
    (-70) & 0xFF,
    0,
    (controlSubtypeDiscoverResp << 4) | advTypeRepeater,
    (-8) & 0xFF,
    ...tagBytes.buffer.asUint8List(),
    ...key,
  ]);
}

class _ScanRadio extends ReviewRadio {
  _ScanRadio({required super.firmwareVerCode})
    : super(
        scheduledMessageInterval: const Duration(hours: 1),
        ackDelay: const Duration(milliseconds: 50),
        replyDelay: const Duration(hours: 1),
      );

  final List<Uint8List> sent = [];
  void Function(int tag)? onDiscoverRequest;

  @override
  void handle(Uint8List frame) {
    sent.add(Uint8List.fromList(frame));
    super.handle(frame);
    if (frame.isNotEmpty && frame[0] == cmdSendControlData) {
      final tag = ByteData.sublistView(frame, 3, 7).getUint32(0, Endian.little);
      onDiscoverRequest?.call(tag);
    }
  }
}

Uint8List _key(int first) => Uint8List(32)..[0] = first;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MeshCoreConnector connector;
  late PathHistoryService history;
  late _ScanRadio radio;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
    connector = MeshCoreConnector();
    history = PathHistoryService(StorageService());
    final retryService = MessageRetryService();
    connector.initialize(
      retryService: retryService,
      pathHistoryService: history,
    );
    addTearDown(() {
      connector.dispose();
      history.dispose();
      retryService.dispose();
    });
  });

  Future<void> connect() async {
    radio = _ScanRadio(firmwareVerCode: 14);
    connector.reviewRadioFactoryForTest = () => radio;
    await connector.connectReview();
    addTearDown(connector.disconnect);
    await _waitFor(() => connector.firmwareVerCode == 14);
    await _waitFor(
      () => connector.contacts.any((c) => c.type == advTypeRepeater),
    );
  }

  test('discovery reports heard first hops and a direct target', () async {
    await connect();
    final target = connector.contacts.firstWhere(
      (c) => c.type == advTypeRepeater,
    );

    radio.onDiscoverRequest = (tag) {
      radio.emitForTest(_discoverResp(tag: tag, key: _key(0xA1)));
      radio.emitForTest(_discoverResp(tag: tag, key: _key(0xB2)));
      radio.emitForTest(_discoverResp(tag: tag, key: target.publicKey));
    };

    final stopwatch = Stopwatch()..start();
    final (firstHops, targetHeardDirect) = await connector
        .discoverLoginFirstHops(
          target,
          timeout: const Duration(milliseconds: 600),
        );
    stopwatch.stop();

    expect(stopwatch.elapsed.inMilliseconds, lessThan(500));
    expect(firstHops, {'a1', 'b2'});
    expect(targetHeardDirect, isTrue, reason: 'target answered its scan');
  });

  test('scan asks repeaters only', () async {
    await connect();
    final target = connector.contacts.firstWhere(
      (c) => c.type == advTypeRepeater,
    );

    Uint8List? payload;
    radio.onDiscoverRequest = (tag) {
      payload = radio.sent.last;
    };

    await connector.discoverLoginFirstHops(
      target,
      timeout: const Duration(milliseconds: 400),
    );

    expect(payload, isNotNull);
    expect(payload![0], cmdSendControlData);
    expect(payload![1], controlSubtypeDiscoverReq << 4);
    expect(payload![2], 1 << advTypeRepeater);
  });

  group('selectAutoLoginPath', () {
    Future<Contact> freshContact() async {
      await connect();
      connector.deleteAllPaths();
      return connector.contacts.firstWhere((c) => c.type == advTypeRepeater);
    }

    test('no history + no discovery floods', () async {
      final contact = await freshContact();
      final selection = connector.selectAutoLoginPath(
        contact,
        attemptIndex: 0,
        directRetries: 3,
      );
      expect(selection.useFlood, isTrue);
    });

    test('heard target picks direct over the 1-hop history route', () async {
      final contact = await freshContact();
      history.recordPathResult(
        contact.publicKeyHex,
        const PathSelection(pathBytes: [0x77], hopCount: 1, useFlood: false),
        success: true,
        tripTimeMs: 1000,
      );
      await _waitFor(
        () => history.getRecentPaths(contact.publicKeyHex).isNotEmpty,
      );

      final selection = connector.selectAutoLoginPath(
        contact,
        attemptIndex: 0,
        directRetries: 3,
        targetHeardDirect: true,
      );
      expect(selection.hopCount, 0);
      expect(selection.useFlood, isFalse);
    });

    test('direct after one direct failure yields to the known route', () async {
      final contact = await freshContact();
      history.recordPathResult(
        contact.publicKeyHex,
        const PathSelection(pathBytes: [0x77], hopCount: 1, useFlood: false),
        success: true,
        tripTimeMs: 1000,
      );
      await _waitFor(
        () => history.getRecentPaths(contact.publicKeyHex).isNotEmpty,
      );
      final direct = const PathSelection(
        pathBytes: [],
        hopCount: 0,
        useFlood: false,
      );
      final selection = connector.selectAutoLoginPath(
        contact,
        attemptIndex: 1,
        directRetries: 3,
        recentSelections: [direct],
        targetHeardDirect: true,
      );
      expect(selection.hopCount, 1);
    });

    test('direct budget spent floods', () async {
      final contact = await freshContact();
      final selection = connector.selectAutoLoginPath(
        contact,
        attemptIndex: 2,
        directRetries: 2,
        targetHeardDirect: true,
      );
      expect(selection.useFlood, isTrue);
    });
  });
}
