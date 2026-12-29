import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/services/message_retry_service.dart';
import 'package:meshcore_open/services/path_history_service.dart';
import 'package:meshcore_open/services/storage_service.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

// One connector per file: NotificationService is a singleton whose replies
// stream can only be listened to once across the isolate.
void main() async {
  test('physics max per path; no-ML values', () async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
    final connector = MeshCoreConnector();
    final retryService = MessageRetryService();
    connector.initialize(
      retryService: retryService,
      pathHistoryService: PathHistoryService(StorageService()),
    );
    // airtime. Physics max per path (pinned from observed outputs):
    // 1050 direct, 1600 at 1 hop, 2150 at 2 hops, 1300 flood.
    expect(connector.calculateTimeout(pathLength: 0), 1050);
    expect(connector.calculateTimeout(pathLength: 1), 1600);
    expect(connector.calculateTimeout(pathLength: 2), 2150);
    expect(connector.calculateTimeout(pathLength: -1), 1300);
  });
}
