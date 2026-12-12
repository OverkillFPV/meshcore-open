import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/models/contact.dart';
import 'package:meshcore_open/review_mode/review_frames.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MeshCoreConnector connector;
  late PathHistoryService history;
  late ReviewRadio radio;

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

  Future<Contact> connectForRepeater() async {
    radio = ReviewRadio(
      scheduledMessageInterval: const Duration(hours: 1),
      ackDelay: const Duration(milliseconds: 25),
      replyDelay: const Duration(hours: 1),
    );
    connector.reviewRadioFactoryForTest = () => radio;
    await connector.connectReview();
    addTearDown(connector.disconnect);
    await _waitFor(() => connector.contacts.any((c) => c.type == 2));
    return connector.contacts.firstWhere((c) => c.type == 2);
  }

  test('login success stores repeater firmware level', () async {
    final repeater = await connectForRepeater();
    radio.emitForTest(
      ReviewFrames.loginSuccess(
        publicKey: repeater.publicKey,
        serverTimeSecs: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        firmwareLevel: 1,
      ),
    );
    await pumpEventQueue();

    expect(connector.repeaterFirmwareLevelForContact(repeater), 1);
  });

  test('firmware level lookup is null before a login response', () async {
    final repeater = await connectForRepeater();

    expect(connector.repeaterFirmwareLevelForContact(repeater), isNull);
  });
}
