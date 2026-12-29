import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/connector/meshcore_protocol.dart';
import 'package:meshcore_open/models/cli_history_entry.dart';
import 'package:meshcore_open/services/ble_debug_log_service.dart';
import 'package:meshcore_open/services/storage_service.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _repeaterHex =
    '0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20';

Future<void> _init(Map<String, Object> values) async {
  SharedPreferences.setMockInitialValues(values);
  PrefsManager.reset();
  await PrefsManager.initialize();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CLI history persistence', () {
    test('entries saved by one screen load in the next', () async {
      await _init({});
      final storage = StorageService();
      final timestamp = DateTime(2026, 12, 1, 10, 30);
      await storage.saveCliHistory(_repeaterHex, [
        CliHistoryEntry(command: true, text: 'ver', timestamp: timestamp),
        CliHistoryEntry(command: false, text: 'OK', timestamp: timestamp),
      ]);

      final reloaded = await StorageService().loadCliHistory(_repeaterHex);
      expect(reloaded.map((e) => e.text), ['ver', 'OK']);
      expect(reloaded.first.command, isTrue);
      expect(reloaded.last.command, isFalse);
      expect(reloaded.first.timestamp, timestamp);
    });

    test('clear removes the saved history', () async {
      await _init({});
      final storage = StorageService();
      await storage.saveCliHistory(_repeaterHex, [
        CliHistoryEntry(
          command: true,
          text: 'clock',
          timestamp: DateTime(2026, 12, 1),
        ),
      ]);

      await storage.clearCliHistory(_repeaterHex);

      expect(await StorageService().loadCliHistory(_repeaterHex), isEmpty);
      expect(PrefsManager.instance.getKeys(), isEmpty);
    });

    test('saving an empty list clears the key', () async {
      await _init({});
      final storage = StorageService();
      await storage.saveCliHistory(_repeaterHex, [
        CliHistoryEntry(
          command: true,
          text: 'get name',
          timestamp: DateTime(2026, 12, 1),
        ),
      ]);

      await storage.saveCliHistory(_repeaterHex, []);

      expect(PrefsManager.instance.getKeys(), isEmpty);
    });

    test('the oldest lines beyond the cap are dropped first', () async {
      await _init({});
      final storage = StorageService();
      final entries = List.generate(
        StorageService.maxCliHistoryEntries + 5,
        (i) => CliHistoryEntry(
          command: true,
          text: 'cmd$i',
          timestamp: DateTime(2026, 12, 1).add(Duration(seconds: i)),
        ),
      );

      await storage.saveCliHistory(_repeaterHex, entries);

      final reloaded = await StorageService().loadCliHistory(_repeaterHex);
      expect(reloaded, hasLength(StorageService.maxCliHistoryEntries));
      expect(reloaded.first.text, 'cmd5');
      expect(reloaded.last.text, 'cmd${entries.length - 1}');
    });

    test('a malformed entry is skipped, not fatal', () async {
      await _init({
        'cli_history_$_repeaterHex': jsonEncode([
          {'type': 'command', 'text': 'ver', 'timestamp': 'not-a-date'},
          {
            'type': 'command',
            'text': 'clock',
            'timestamp': DateTime(2026, 12, 1).toIso8601String(),
          },
        ]),
      });

      final entries = await StorageService().loadCliHistory(_repeaterHex);
      expect(entries.map((e) => e.text), ['clock']);
    });
  });

  group('RX log persistence', () {
    Uint8List logRxFrame() =>
        Uint8List.fromList([pushCodeLogRxData, 0x28, 0xFC, 0xAA, 0xBB, 0xCC]);

    test('saved packets survive a fresh service', () async {
      await _init({});
      final storage = StorageService();
      final service = BleDebugLogService(storage);
      service.logFrame(logRxFrame(), outgoing: false);
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(service.persistedEntries, hasLength(1));

      final reloaded = await StorageService().loadRxLog();
      expect(reloaded, hasLength(1));
      expect(reloaded.first.payload, [0xAA, 0xBB, 0xCC]);
      expect(reloaded.first.snrDb, 10.0);
      expect(reloaded.first.rssiDbm, -4);
      service.dispose();
    });

    test('clear wipes the saved log', () async {
      await _init({});
      final storage = StorageService();
      final service = BleDebugLogService(storage);
      service.logFrame(logRxFrame(), outgoing: false);
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(service.persistedEntries, hasLength(1));

      await service.clear();

      expect(await StorageService().loadRxLog(), isEmpty);
      expect(PrefsManager.instance.getKeys(), isEmpty);
      service.dispose();
    });

    test('without storage the log stays in memory only', () async {
      await _init({});
      final service = BleDebugLogService();
      service.logFrame(logRxFrame(), outgoing: false);
      expect(service.rawLogRxEntries, hasLength(1));

      final reloaded = BleDebugLogService(StorageService());
      await reloaded.loadPersisted();
      expect(reloaded.rawLogRxEntries, isEmpty);
      service.dispose();
      reloaded.dispose();
    });
  });
}
