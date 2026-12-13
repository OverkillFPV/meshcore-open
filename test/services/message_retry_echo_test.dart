import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:meshcore_open/connector/meshcore_protocol.dart';
import 'package:meshcore_open/models/contact.dart';
import 'package:meshcore_open/models/message.dart';
import 'package:meshcore_open/services/app_settings_service.dart';
import 'package:meshcore_open/services/message_retry_service.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';

Contact _contact({int pathLength = 1, List<int> path = const [0x11]}) =>
    Contact(
      publicKey: Uint8List.fromList(List<int>.generate(32, (i) => i + 1)),
      name: 'Test',
      type: 1,
      pathLength: pathLength,
      path: Uint8List.fromList(path),
      lastSeen: DateTime.now(),
    );

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await PrefsManager.initialize();
  });

  MessageRetryService buildService() {
    final service = MessageRetryService(
      sentWatchdogGrace: const Duration(milliseconds: 5),
    );
    addTearDown(service.dispose);
    return service;
  }

  test(
    'echo of a pending attempt settles the send and counts the repeat',
    () async {
      final settings = AppSettingsService();
      await settings.loadSettings();
      final contact = _contact();
      final service = buildService();
      final latest = <Message>[];
      int? sentTs;
      service.initialize(
        RetryServiceConfig(
          sendMessage: (_, _, _, timestampSeconds) async {
            sentTs = timestampSeconds;
          },
          addMessage: (_, message) => latest.add(message),
          updateMessage: (message) => latest.add(message),
          calculateTimeout:
              (_, _, {String? contactKey, int? deviceTimeoutMs}) => 10000,
          appSettingsService: settings,
        ),
      );

      await service.sendMessageWithRetry(contact: contact, text: 'hello');
      await pumpEventQueue();
      expect(latest.last.status, MessageStatus.pending);

      final applied = service.applyContactPacketEcho(
        destPrefixHex: pubKeyToHex(contact.publicKey).substring(0, 12),
        timestampSeconds: sentTs!,
        hops: 2,
        pathBytes: const [0xAA, 0xBB],
        pathHashWidth: 1,
        snrDb: -12.5,
        rssiDbm: -95,
      );

      expect(applied, isTrue);
      expect(latest.last.repeatCount, 1);
      expect(latest.last.pathLength, 2);
      expect(latest.last.pathBytes, [0xAA, 0xBB]);

      service.untrack(latest.last.messageId);
    },
  );

  test('echo of a failed attempt settles it as sent', () async {
    final settings = AppSettingsService();
    await settings.loadSettings();
    await settings.updateSettings(
      settings.settings.copyWith(directRetries: 0, floodRetries: 1),
    );
    final contact = _contact(pathLength: -1, path: const []);
    final service = buildService();
    final latest = <Message>[];
    int? sentTs;
    service.initialize(
      RetryServiceConfig(
        sendMessage: (_, _, _, timestampSeconds) async {
          sentTs = timestampSeconds;
        },
        addMessage: (_, message) => latest.add(message),
        updateMessage: (message) => latest.add(message),
        calculateTimeout: (_, _, {String? contactKey, int? deviceTimeoutMs}) =>
            15,
        appSettingsService: settings,
      ),
    );

    await service.sendMessageWithRetry(contact: contact, text: 'hello');
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(latest.last.status, MessageStatus.failed);

    final applied = service.applyContactPacketEcho(
      destPrefixHex: pubKeyToHex(contact.publicKey).substring(0, 12),
      timestampSeconds: sentTs!,
      hops: 3,
      pathBytes: const [0xAA, 0xBB, 0xCC],
      pathHashWidth: 1,
      snrDb: -14.0,
      rssiDbm: -100,
    );

    expect(applied, isTrue);
    expect(latest.last.status, MessageStatus.sent);
    expect(latest.last.repeatCount, 1);
  });

  test('echo of an untracked packet is ignored', () async {
    final settings = AppSettingsService();
    await settings.loadSettings();
    final contact = _contact();
    final service = buildService();
    service.initialize(
      RetryServiceConfig(
        sendMessage: (_, _, _, _) async {},
        addMessage: (_, _) {},
        updateMessage: (_) {},
        calculateTimeout: (_, _, {String? contactKey, int? deviceTimeoutMs}) =>
            10000,
        appSettingsService: settings,
      ),
    );

    await service.sendMessageWithRetry(contact: contact, text: 'hello');
    await pumpEventQueue();

    final applied = service.applyContactPacketEcho(
      destPrefixHex: '001122334455',
      timestampSeconds: 12345,
      hops: 1,
      pathBytes: const [0xAA],
      pathHashWidth: 1,
      snrDb: -10,
      rssiDbm: -90,
    );
    expect(applied, isFalse);

    service.untrack('unused');
  });
}
