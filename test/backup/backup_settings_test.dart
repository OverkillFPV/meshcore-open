import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/models/app_settings.dart';
import 'package:meshcore_open/services/app_settings_service.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
  });

  test('backup companion settings default to off with three sends', () {
    final settings = AppSettings();
    expect(settings.backupCompanionEnabled, isFalse);
    expect(settings.backupCompanionSendAfterSends, 3);
  });

  test(
    'backup companion settings round-trip through AppSettings JSON',
    () async {
      final enabled = AppSettings().copyWith(
        backupCompanionEnabled: true,
        backupCompanionSendAfterSends: 7,
      );
      final reloaded = AppSettings.fromJson(enabled.toJson());

      expect(reloaded.backupCompanionEnabled, isTrue);
      expect(reloaded.backupCompanionSendAfterSends, 7);
    },
  );

  test('stored JSON without the backup keys falls back to the defaults', () {
    final json = AppSettings().toJson()
      ..remove('backup_companion_enabled')
      ..remove('backup_companion_send_after_sends');
    final reloaded = AppSettings.fromJson(json);

    expect(reloaded.backupCompanionEnabled, isFalse);
    expect(reloaded.backupCompanionSendAfterSends, 3);
  });

  test('the enable switch persists across a fresh service', () async {
    final service = AppSettingsService();
    await service.loadSettings();
    expect(service.settings.backupCompanionEnabled, isFalse);

    await service.setBackupCompanionEnabled(true);
    expect(service.settings.backupCompanionEnabled, isTrue);

    final relaunched = AppSettingsService();
    await relaunched.loadSettings();
    expect(relaunched.settings.backupCompanionEnabled, isTrue);
  });

  test('the send threshold persists and clamps above the maximum', () async {
    final service = AppSettingsService();
    await service.loadSettings();

    await service.setBackupCompanionSendAfterSends(6);
    expect(service.settings.backupCompanionSendAfterSends, 6);

    await service.setBackupCompanionSendAfterSends(11);
    expect(service.settings.backupCompanionSendAfterSends, 10);

    final relaunched = AppSettingsService();
    await relaunched.loadSettings();
    expect(relaunched.settings.backupCompanionSendAfterSends, 10);
  });

  test('the send threshold clamps below the minimum', () async {
    final service = AppSettingsService();
    await service.loadSettings();

    await service.setBackupCompanionSendAfterSends(0);
    expect(service.settings.backupCompanionSendAfterSends, 1);

    await service.setBackupCompanionSendAfterSends(-4);
    expect(service.settings.backupCompanionSendAfterSends, 1);
  });

  test(
    'threshold and switch survive together through persisted JSON',
    () async {
      final service = AppSettingsService();
      await service.loadSettings();
      await service.setBackupCompanionEnabled(true);
      await service.setBackupCompanionSendAfterSends(2);

      final relaunched = AppSettingsService();
      await relaunched.loadSettings();
      expect(relaunched.settings.backupCompanionEnabled, isTrue);
      expect(relaunched.settings.backupCompanionSendAfterSends, 2);
    },
  );
}
