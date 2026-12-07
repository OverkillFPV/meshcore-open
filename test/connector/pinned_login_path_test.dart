import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/connector/meshcore_protocol.dart';
import 'package:meshcore_open/models/contact.dart';
import 'package:meshcore_open/models/path_selection.dart';
import 'package:meshcore_open/review_mode/review_radio.dart';
import 'package:meshcore_open/services/app_settings_service.dart';
import 'package:meshcore_open/services/message_retry_service.dart';
import 'package:meshcore_open/services/path_history_service.dart';
import 'package:meshcore_open/services/storage_service.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';

class _RecordingReviewRadio extends ReviewRadio {
  final List<Uint8List> sent = [];

  _RecordingReviewRadio()
    : super(
        scheduledMessageInterval: const Duration(hours: 1),
        ackDelay: const Duration(hours: 1),
      );

  @override
  void handle(Uint8List frame) {
    sent.add(Uint8List.fromList(frame));
    super.handle(frame);
  }
}

Future<void> _waitFor(bool Function() condition, {int seconds = 8}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('Timed out waiting for condition');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MeshCoreConnector connector;
  late PathHistoryService history;
  late MessageRetryService retries;
  late AppSettingsService settings;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
    settings = AppSettingsService();
    await settings.loadSettings();
    connector = MeshCoreConnector();
    history = PathHistoryService(StorageService());
    retries = MessageRetryService();
    connector.initialize(
      retryService: retries,
      pathHistoryService: history,
      appSettingsService: settings,
    );
  });

  tearDownAll(() {
    connector.dispose();
    history.dispose();
    retries.dispose();
  });

  setUp(() async {
    await settings.resetRoutingSettingsToDefault();
    await settings.updateSettings(
      settings.settings.copyWith(
        autoRouteRotationEnabled: false,
        directRetries: 2,
        floodRetries: 2,
      ),
    );
  });

  Future<Contact> connectAndPickRepeater() async {
    final radio = _RecordingReviewRadio();
    connector.reviewRadioFactoryForTest = () => radio;
    await connector.connectReview();
    addTearDown(connector.disconnect);
    await _waitFor(
      () => connector.contacts.any((c) => c.type == advTypeRepeater),
    );
    return connector.contacts.firstWhere((c) => c.type == advTypeRepeater);
  }

  test(
    'pinned login path wins over rotation and auto path selection',
    () async {
      final contact = await connectAndPickRepeater();

      connector.pinLoginPath(
        contact,
        const PathSelection(pathBytes: [0x22], hopCount: 1, useFlood: false),
      );

      expect(connector.isLoginPathPinned(contact), isTrue);
      final selection = await connector.preparePathForContactSend(contact);
      expect(selection.hopCount, 1);
      expect(selection.pathBytes, [0x22]);

      final stored = connector.contacts.firstWhere(
        (c) => c.publicKeyHex == contact.publicKeyHex,
      );
      expect(stored.pathLength, 1);
      expect(stored.path, [0x22]);
    },
  );

  test('manual auto routing clears the pinned login path', () async {
    final contact = await connectAndPickRepeater();

    connector.pinLoginPath(
      contact,
      const PathSelection(pathBytes: [0x22], hopCount: 1, useFlood: false),
    );
    await connector.setPathOverride(contact, pathLen: null);

    expect(connector.isLoginPathPinned(contact), isFalse);
  });

  test('manual path overrides are used ahead of pinned paths', () async {
    final contact = await connectAndPickRepeater();

    connector.pinLoginPath(
      contact,
      const PathSelection(pathBytes: [0x22], hopCount: 1, useFlood: false),
    );
    await connector.setPathOverride(
      contact,
      pathLen: 1,
      pathBytes: Uint8List.fromList([0x33]),
    );

    final selection = connector.resolvePinnedPathSelection(contact);
    expect(selection.hopCount, 1);
    expect(selection.pathBytes, [0x33]);
  });

  test('disconnect clears pinned login paths', () async {
    final contact = await connectAndPickRepeater();

    connector.pinLoginPath(
      contact,
      const PathSelection(pathBytes: [0x22], hopCount: 1, useFlood: false),
    );
    await connector.disconnect();

    expect(connector.isLoginPathPinned(contact), isFalse);
  });
}
