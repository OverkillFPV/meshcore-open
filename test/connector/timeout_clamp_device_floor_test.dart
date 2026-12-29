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
  test(
    'device est_timeout: direct clamps to physics max, flood to hard cap',
    () async {
      SharedPreferences.setMockInitialValues({});
      PrefsManager.reset();
      await PrefsManager.initialize();
      final connector = MeshCoreConnector();
      final retryService = MessageRetryService();
      connector.initialize(
        retryService: retryService,
        pathHistoryService: PathHistoryService(StorageService()),
      );
      // Fallback airtime 50 ms. Device est_timeout: the direct path clamps to
      // its physics max (1050); the hard cap (45 s) remains the flood ceiling.
      expect(
        connector.calculateTimeout(pathLength: 0, deviceTimeoutMs: 900),
        900,
      );
      expect(
        connector.calculateTimeout(pathLength: -1, deviceTimeoutMs: 900),
        1300,
      );
      expect(
        connector.calculateTimeout(pathLength: -1, deviceTimeoutMs: 60000),
        45000,
      );
    },
  );
}
