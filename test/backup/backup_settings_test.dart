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

  test('backup companion settings default to off', () {
    final settings = AppSettings();
    expect(settings.backupCompanionEnabled, isFalse);
    expect(settings.backupCompanionSendViaBackupAfterRetries, isFalse);
  });

  test(
    'backup companion settings round-trip through AppSettings JSON',
    () async {
      final enabled = AppSettings().copyWith(
        backupCompanionEnabled: true,
        backupCompanionSendViaBackupAfterRetries: true,
      );
      final reloaded = AppSettings.fromJson(enabled.toJson());

      expect(reloaded.backupCompanionEnabled, isTrue);
      expect(reloaded.backupCompanionSendViaBackupAfterRetries, isTrue);
    },
  );

  test('stored JSON without the backup keys falls back to the defaults', () {
    final json = AppSettings().toJson()
      ..remove('backup_companion_enabled')
      ..remove('backup_companion_send_via_backup_after_retries');
    final reloaded = AppSettings.fromJson(json);

    expect(reloaded.backupCompanionEnabled, isFalse);
    expect(reloaded.backupCompanionSendViaBackupAfterRetries, isFalse);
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

  test(
    'the send-via-backup checkbox persists across a fresh service',
    () async {
      final service = AppSettingsService();
      await service.loadSettings();
      expect(
        service.settings.backupCompanionSendViaBackupAfterRetries,
        isFalse,
      );

      await service.setBackupCompanionSendViaBackupAfterRetries(true);
      expect(service.settings.backupCompanionSendViaBackupAfterRetries, isTrue);

      final relaunched = AppSettingsService();
      await relaunched.loadSettings();
      expect(
        relaunched.settings.backupCompanionSendViaBackupAfterRetries,
        isTrue,
      );
    },
  );

  test('both switches survive together through persisted JSON', () async {
    final service = AppSettingsService();
    await service.loadSettings();
    await service.setBackupCompanionEnabled(true);
    await service.setBackupCompanionSendViaBackupAfterRetries(true);

    final relaunched = AppSettingsService();
    await relaunched.loadSettings();
    expect(relaunched.settings.backupCompanionEnabled, isTrue);
    expect(
      relaunched.settings.backupCompanionSendViaBackupAfterRetries,
      isTrue,
    );
  });
}
