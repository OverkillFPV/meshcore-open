import 'dart:convert';
import '../models/cli_history_entry.dart';
import '../models/delivery_observation.dart';
import '../models/packet_path.dart';
import '../models/path_history.dart';
import '../models/rssi_triangulation.dart';
import '../models/rx_log_entry.dart';
import '../storage/legacy_key_migration.dart';
import '../storage/prefs_manager.dart';
import '../storage/history_store.dart';
import '../utils/app_logger.dart';

/// Per-repeater clock sync, on top of the app-wide default.
///
/// A missing entry follows the Repeaters and Rooms setting. `true` and
/// `false` in the saved map are explicit On and Off from before that choice
/// existed, and they keep winning over the global default.
enum RepeaterClockSyncOverride { followDefault, on, off }

class StorageService {
  static const String _pathHistoryPrefix = 'path_history_';
  static const String _pendingMessagesKey = 'pending_messages';
  static const String _repeaterPasswordsKey = 'repeater_passwords';
  static const String _repeaterAutoClockSyncAfterLoginKey =
      'repeater_auto_clock_sync_after_login';
  static const String _deliveryObservationsKey = 'delivery_observations';
  static const String _packetPathsKey = 'packet_paths';
  static const String _rssiTriangulationSessionsKey =
      'rssi_triangulation_sessions';
  static const String _cliHistoryPrefix = 'cli_history_';
  static const String _rxLogPrefix = 'rx_log_entries_';

  /// Saved CLI history lines kept per repeater, oldest first.
  static const int maxCliHistoryEntries = 300;

  /// Saved RX log packets kept per radio, oldest first.
  static const int maxRxLogEntries = 500;

  /// App-wide keys (not scoped to a radio) that hold per-repeater data. Review
  /// mode snapshots and restores them so simulated logins leave nothing behind.
  static const List<String> globalRepeaterKeys = [
    _repeaterPasswordsKey,
    _repeaterAutoClockSyncAfterLoginKey,
  ];

  String _publicKeyHex = '';
  set setPublicKeyHex(String value) =>
      _publicKeyHex = value.length > 10 ? value.substring(0, 10) : '';

  /// The radio scope keys are currently written under; empty until a radio is
  /// bound.
  String get publicKeyHexScope => _publicKeyHex;

  String _pathHistoryKey(String contactPubKeyHex) => _publicKeyHex.isEmpty
      ? '$_pathHistoryPrefix$contactPubKeyHex'
      : '$_pathHistoryPrefix${_publicKeyHex}_$contactPubKeyHex';

  Future<Map<String, RepeaterClockSyncOverride>>
  _loadRepeaterClockSyncOverrides() async {
    final prefs = PrefsManager.instance;
    final jsonStr = prefs.getString(_repeaterAutoClockSyncAfterLoginKey);
    if (jsonStr == null) return {};

    try {
      final json = jsonDecode(jsonStr) as Map<String, dynamic>;
      final overrides = <String, RepeaterClockSyncOverride>{};
      for (final entry in json.entries) {
        final override = switch (entry.value) {
          true || 'on' => RepeaterClockSyncOverride.on,
          false || 'off' => RepeaterClockSyncOverride.off,
          _ => RepeaterClockSyncOverride.followDefault,
        };
        if (override != RepeaterClockSyncOverride.followDefault) {
          overrides[entry.key] = override;
        }
      }
      return overrides;
    } catch (e) {
      return {};
    }
  }

  Future<void> _saveRepeaterClockSyncOverrides(
    Map<String, RepeaterClockSyncOverride> overrides,
  ) async {
    final prefs = PrefsManager.instance;
    final stored = <String, bool>{
      for (final entry in overrides.entries)
        if (entry.value == RepeaterClockSyncOverride.on)
          entry.key: true
        else if (entry.value == RepeaterClockSyncOverride.off)
          entry.key: false,
    };
    if (stored.isEmpty) {
      await prefs.remove(_repeaterAutoClockSyncAfterLoginKey);
      return;
    }
    await prefs.setString(
      _repeaterAutoClockSyncAfterLoginKey,
      jsonEncode(stored),
    );
  }

  Future<RepeaterClockSyncOverride> getRepeaterClockSyncOverride(
    String repeaterPubKeyHex,
  ) async {
    final overrides = await _loadRepeaterClockSyncOverrides();
    return overrides[repeaterPubKeyHex] ??
        RepeaterClockSyncOverride.followDefault;
  }

  /// Whether this repeater should receive `clock sync` after login.
  ///
  /// An explicit per-repeater choice wins. Otherwise [globalDefault] applies.
  Future<bool> repeaterClockSyncAfterLogin(
    String repeaterPubKeyHex, {
    required bool globalDefault,
  }) async {
    return switch (await getRepeaterClockSyncOverride(repeaterPubKeyHex)) {
      RepeaterClockSyncOverride.followDefault => globalDefault,
      RepeaterClockSyncOverride.on => true,
      RepeaterClockSyncOverride.off => false,
    };
  }

  Future<void> setRepeaterClockSyncOverride(
    String repeaterPubKeyHex,
    RepeaterClockSyncOverride override,
  ) async {
    final overrides = await _loadRepeaterClockSyncOverrides();
    if (override == RepeaterClockSyncOverride.followDefault) {
      overrides.remove(repeaterPubKeyHex);
    } else {
      overrides[repeaterPubKeyHex] = override;
    }
    await _saveRepeaterClockSyncOverrides(overrides);
  }

  Future<bool> getRepeaterAutoClockSyncAfterLoginEnabled(
    String repeaterPubKeyHex,
  ) async {
    return repeaterClockSyncAfterLogin(repeaterPubKeyHex, globalDefault: false);
  }

  Future<void> setRepeaterAutoClockSyncAfterLoginEnabled(
    String repeaterPubKeyHex,
    bool enabled,
  ) async {
    await setRepeaterClockSyncOverride(
      repeaterPubKeyHex,
      enabled ? RepeaterClockSyncOverride.on : RepeaterClockSyncOverride.off,
    );
  }

  Future<void> savePathHistory(
    String contactPubKeyHex,
    ContactPathHistory history,
  ) async {
    final prefs = HistoryStore.instance;
    final key = _pathHistoryKey(contactPubKeyHex);
    final jsonStr = jsonEncode(history.toJson());
    await prefs.setString(key, jsonStr);
  }

  Future<ContactPathHistory?> loadPathHistory(String contactPubKeyHex) async {
    final prefs = HistoryStore.instance;
    final scope = _publicKeyHex;
    final allowLegacyMigration =
        scope.isNotEmpty && canMigrateLegacyKeys(scope);
    final key = _pathHistoryKey(contactPubKeyHex);
    var jsonStr = await prefs.getString(key);
    final legacyKey = '$_pathHistoryPrefix$contactPubKeyHex';
    if (jsonStr == null && allowLegacyMigration) {
      // Move the pre-scoping history into the first radio that loads it so
      // learned routes survive the upgrade without leaking into other radios.
      final legacy = await prefs.getString(legacyKey);
      if (legacy != null) {
        if (await prefs.setString(key, legacy)) {
          await prefs.remove(legacyKey);
        }
        jsonStr = legacy;
      }
    } else if (jsonStr == null && scope.isEmpty) {
      jsonStr = await prefs.getString(legacyKey);
    }

    if (jsonStr == null) return null;

    try {
      final json = jsonDecode(jsonStr) as Map<String, dynamic>;
      return ContactPathHistory.fromJson(contactPubKeyHex, json);
    } catch (e) {
      return null;
    }
  }

  Future<void> clearPathHistory(String contactPubKeyHex) async {
    final prefs = HistoryStore.instance;
    await prefs.remove(_pathHistoryKey(contactPubKeyHex));
    await prefs.remove('$_pathHistoryPrefix$contactPubKeyHex');
  }

  /// Clears the path histories of the connected radio only. Histories of other
  /// radios are left alone; with no radio scope set, everything is cleared.
  Future<void> clearAllPathHistories() async {
    final prefs = HistoryStore.instance;
    final scopedPrefix = _publicKeyHex.isEmpty
        ? _pathHistoryPrefix
        : '$_pathHistoryPrefix${_publicKeyHex}_';
    // Pre-scoping keys (no radio prefix) would otherwise be migrated into this
    // radio on the next load and bring the cleared routes back.
    final clearLegacy =
        _publicKeyHex.isNotEmpty && canMigrateLegacyKeys(_publicKeyHex);
    final pathHistoryKeys = (await prefs.getKeys()).where((key) {
      if (key.startsWith(scopedPrefix)) return true;
      return clearLegacy &&
          key.startsWith(_pathHistoryPrefix) &&
          !key.substring(_pathHistoryPrefix.length).contains('_');
    }).toList();

    for (final key in pathHistoryKeys) {
      await prefs.remove(key);
    }
  }

  Future<Map<String, String>> loadPendingMessages() async {
    final prefs = PrefsManager.instance;
    final jsonStr = prefs.getString(_pendingMessagesKey);

    if (jsonStr == null) return {};

    try {
      final json = jsonDecode(jsonStr) as Map<String, dynamic>;
      return json.map((key, value) => MapEntry(key, value as String));
    } catch (e) {
      return {};
    }
  }

  Future<void> savePendingMessages(Map<String, String> pending) async {
    final prefs = PrefsManager.instance;
    final jsonStr = jsonEncode(pending);
    await prefs.setString(_pendingMessagesKey, jsonStr);
  }

  Future<void> clearPendingMessages() async {
    final prefs = PrefsManager.instance;
    await prefs.remove(_pendingMessagesKey);
  }

  /// Save a repeater password by public key hex
  Future<void> saveRepeaterPassword(
    String repeaterPubKeyHex,
    String password,
  ) async {
    final prefs = PrefsManager.instance;
    final passwords = await loadRepeaterPasswords();
    passwords[repeaterPubKeyHex] = password;
    final jsonStr = jsonEncode(passwords);
    await prefs.setString(_repeaterPasswordsKey, jsonStr);
  }

  /// Load all saved repeater passwords (map of pubKeyHex -> password)
  Future<Map<String, String>> loadRepeaterPasswords() async {
    final prefs = PrefsManager.instance;
    final jsonStr = prefs.getString(_repeaterPasswordsKey);

    if (jsonStr == null) return {};

    try {
      final json = jsonDecode(jsonStr) as Map<String, dynamic>;
      return json.map((key, value) => MapEntry(key, value as String));
    } catch (e) {
      return {};
    }
  }

  /// Get a specific repeater's saved password
  Future<String?> getRepeaterPassword(String repeaterPubKeyHex) async {
    final passwords = await loadRepeaterPasswords();
    return passwords[repeaterPubKeyHex];
  }

  /// Remove a saved repeater password
  Future<void> removeRepeaterPassword(String repeaterPubKeyHex) async {
    final prefs = PrefsManager.instance;
    final passwords = await loadRepeaterPasswords();
    passwords.remove(repeaterPubKeyHex);
    final jsonStr = jsonEncode(passwords);
    await prefs.setString(_repeaterPasswordsKey, jsonStr);
  }

  /// Clear all saved repeater passwords
  Future<void> clearAllRepeaterPasswords() async {
    final prefs = PrefsManager.instance;
    await prefs.remove(_repeaterPasswordsKey);
  }

  Future<void> saveDeliveryObservations(
    List<DeliveryObservation> observations,
  ) async {
    final prefs = PrefsManager.instance;
    final jsonStr = jsonEncode(observations.map((o) => o.toJson()).toList());
    await prefs.setString(_deliveryObservationsKey, jsonStr);
  }

  Future<List<DeliveryObservation>> loadDeliveryObservations() async {
    final prefs = PrefsManager.instance;
    final jsonStr = prefs.getString(_deliveryObservationsKey);

    if (jsonStr == null) return [];

    final List<dynamic> list;
    try {
      list = jsonDecode(jsonStr) as List<dynamic>;
    } catch (e) {
      appLogger.warn('Stored delivery observations are unreadable: $e');
      return [];
    }
    final observations = <DeliveryObservation>[];
    for (final e in list) {
      try {
        observations.add(
          DeliveryObservation.fromJson(e as Map<String, dynamic>),
        );
      } catch (err) {
        appLogger.warn('Skipping malformed delivery observation: $err');
      }
    }
    return observations;
  }

  Future<void> clearDeliveryObservations() async {
    final prefs = PrefsManager.instance;
    await prefs.remove(_deliveryObservationsKey);
  }

  Future<void> saveRssiTriangulationSession(
    RssiTriangulationSession session,
  ) async {
    final prefs = PrefsManager.instance;
    final sessions = await loadRssiTriangulationSessions();
    final index = sessions.indexWhere((s) => s.id == session.id);
    session.updatedAt = DateTime.now();
    if (index >= 0) {
      sessions[index] = session;
    } else {
      sessions.add(session);
    }
    sessions.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final capped = sessions.length > 24 ? sessions.sublist(0, 24) : sessions;
    await prefs.setString(
      _rssiTriangulationSessionsKey,
      jsonEncode(capped.map((s) => s.toJson()).toList()),
    );
  }

  Future<List<RssiTriangulationSession>> loadRssiTriangulationSessions() async {
    final prefs = PrefsManager.instance;
    final jsonStr = prefs.getString(_rssiTriangulationSessionsKey);
    if (jsonStr == null) return [];

    final List<dynamic> list;
    try {
      list = jsonDecode(jsonStr) as List<dynamic>;
    } catch (e) {
      appLogger.warn('Stored triangulation sessions are unreadable: $e');
      return [];
    }
    final sessions = <RssiTriangulationSession>[];
    for (final e in list) {
      try {
        sessions.add(
          RssiTriangulationSession.fromJson(e as Map<String, dynamic>),
        );
      } catch (err) {
        appLogger.warn('Skipping malformed triangulation session: $err');
      }
    }
    return sessions;
  }

  Future<void> deleteRssiTriangulationSession(String id) async {
    final prefs = PrefsManager.instance;
    final sessions = await loadRssiTriangulationSessions();
    sessions.removeWhere((s) => s.id == id);
    await prefs.setString(
      _rssiTriangulationSessionsKey,
      jsonEncode(sessions.map((s) => s.toJson()).toList()),
    );
  }

  String get _scopedPacketPathsKey => _publicKeyHex.isEmpty
      ? _packetPathsKey
      : '${_packetPathsKey}_$_publicKeyHex';

  Future<void> saveObservedPaths(List<ObservedPath> paths) async {
    final prefs = PrefsManager.instance;
    final jsonStr = jsonEncode(paths.map((p) => p.toJson()).toList());
    await prefs.setString(_scopedPacketPathsKey, jsonStr);
  }

  Future<List<ObservedPath>> loadObservedPaths() async {
    final prefs = PrefsManager.instance;
    final jsonStr = prefs.getString(_scopedPacketPathsKey);

    if (jsonStr == null) return [];

    final List<dynamic> list;
    try {
      list = jsonDecode(jsonStr) as List<dynamic>;
    } catch (e) {
      appLogger.warn('Stored packet paths are unreadable: $e');
      return [];
    }
    final paths = <ObservedPath>[];
    for (final e in list) {
      try {
        paths.add(ObservedPath.fromJson(e as Map<String, dynamic>));
      } catch (err) {
        appLogger.warn('Skipping malformed packet path record: $err');
      }
    }
    return paths;
  }

  String _cliHistoryKey(String repeaterPubKeyHex) => _publicKeyHex.isEmpty
      ? '$_cliHistoryPrefix$repeaterPubKeyHex'
      : '$_cliHistoryPrefix${_publicKeyHex}_$repeaterPubKeyHex';

  Future<List<CliHistoryEntry>> loadCliHistory(String repeaterPubKeyHex) async {
    final jsonStr = PrefsManager.instance.getString(
      _cliHistoryKey(repeaterPubKeyHex),
    );

    if (jsonStr == null) return [];

    final List<dynamic> list;
    try {
      list = jsonDecode(jsonStr) as List<dynamic>;
    } catch (e) {
      appLogger.warn('Stored CLI history is unreadable: $e');
      return [];
    }
    final entries = <CliHistoryEntry>[];
    for (final e in list) {
      try {
        entries.add(CliHistoryEntry.fromJson(e as Map<String, dynamic>));
      } catch (err) {
        appLogger.warn('Skipping malformed CLI history entry: $err');
      }
    }
    return entries;
  }

  Future<void> saveCliHistory(
    String repeaterPubKeyHex,
    List<CliHistoryEntry> entries,
  ) async {
    final kept = entries.length > maxCliHistoryEntries
        ? entries.sublist(entries.length - maxCliHistoryEntries)
        : entries;
    final prefs = PrefsManager.instance;
    if (kept.isEmpty) {
      await prefs.remove(_cliHistoryKey(repeaterPubKeyHex));
      return;
    }
    await prefs.setString(
      _cliHistoryKey(repeaterPubKeyHex),
      jsonEncode(kept.map((e) => e.toJson()).toList()),
    );
  }

  Future<void> clearCliHistory(String repeaterPubKeyHex) async {
    final prefs = PrefsManager.instance;
    await prefs.remove(_cliHistoryKey(repeaterPubKeyHex));
  }

  String _rxLogKey() =>
      _publicKeyHex.isEmpty ? _rxLogPrefix : '$_rxLogPrefix$_publicKeyHex';

  Future<List<RxLogEntry>> loadRxLog() async {
    final jsonStr = PrefsManager.instance.getString(_rxLogKey());

    if (jsonStr == null) return [];

    final List<dynamic> list;
    try {
      list = jsonDecode(jsonStr) as List<dynamic>;
    } catch (e) {
      appLogger.warn('Stored RX log is unreadable: $e');
      return [];
    }
    final entries = <RxLogEntry>[];
    for (final e in list) {
      try {
        entries.add(RxLogEntry.fromJson(e as Map<String, dynamic>));
      } catch (err) {
        appLogger.warn('Skipping malformed RX log entry: $err');
      }
    }
    return entries;
  }

  Future<void> saveRxLog(List<RxLogEntry> entries) async {
    final kept = entries.length > maxRxLogEntries
        ? entries.sublist(entries.length - maxRxLogEntries)
        : entries;
    final prefs = PrefsManager.instance;
    if (kept.isEmpty) {
      await prefs.remove(_rxLogKey());
      return;
    }
    await prefs.setString(
      _rxLogKey(),
      jsonEncode(kept.map((e) => e.toJson()).toList()),
    );
  }

  Future<void> clearRxLog() async {
    final prefs = PrefsManager.instance;
    await prefs.remove(_rxLogKey());
  }
}
