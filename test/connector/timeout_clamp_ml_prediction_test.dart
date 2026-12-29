import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/services/message_retry_service.dart';
import 'package:meshcore_open/services/path_history_service.dart';
import 'package:meshcore_open/services/storage_service.dart';
import 'package:meshcore_open/services/timeout_prediction_service.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

// One connector per file: NotificationService is a singleton whose replies
// stream can only be listened to once across the isolate.
void main() async {
  test('ML over physics max is clamped back on direct and multihop', () async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
    final connector = MeshCoreConnector();
    final retryService = MessageRetryService();
    final service = TimeoutPredictionService.noStorage();
    connector.initialize(
      retryService: retryService,
      pathHistoryService: PathHistoryService(StorageService()),
      timeoutPredictionService: service,
    );
    for (var i = 0; i < 12; i++) {
      service.recordObservation(
        contactKey: 'c',
        pathLength: i % 5,
        messageBytes: 30 + i,
        tripTimeMs: 1500,
      );
    }
    expect(service.hasModel, isTrue);
    // 1500 raw x 1.5 safety margin = 2250. Direct and multihop paths are
    // clamped back to their physics max (pinned from observed outputs);
    // flood — the only path that may run above its physics max — keeps ML.
    expect(service.predictTimeout(pathLength: 0, messageBytes: 100), 2250);
    expect(connector.calculateTimeout(pathLength: 0), 1050);
    expect(connector.calculateTimeout(pathLength: 1), 1600);
    expect(connector.calculateTimeout(pathLength: 2), 2150);
    expect(connector.calculateTimeout(pathLength: -1), 2250);
  });
}
