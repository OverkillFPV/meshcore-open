import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../connector/meshcore_connector.dart';
import '../models/channel.dart';
import '../models/channel_message.dart';
import '../storage/prefs_manager.dart';
import 'app_debug_log_service.dart';
import 'app_settings_service.dart';

/// The transport the backup companion last connected through, remembered so
/// the backup link can come back by itself on the next launch.
class BackupCompanionTarget {
  static const String transportBluetooth = 'bluetooth';
  static const String transportUsb = 'usb';
  static const String transportTcp = 'tcp';

  final String transport;
  final String? bleRemoteId;
  final String? bleDisplayName;
  final String? tcpHost;
  final int? tcpPort;

  /// Serial port name; USB targets only, where reconnect needs the port the
  /// user picked.
  final String? portName;

  const BackupCompanionTarget({
    required this.transport,
    this.bleRemoteId,
    this.bleDisplayName,
    this.tcpHost,
    this.tcpPort,
    this.portName,
  });

  bool get canReconnect =>
      (transport == transportBluetooth && bleRemoteId != null) ||
      (transport == transportTcp && tcpHost != null && tcpPort != null) ||
      (transport == transportUsb && portName != null);

  Map<String, Object?> toJson() => <String, Object?>{
    'transport': transport,
    'bleRemoteId': bleRemoteId,
    'bleDisplayName': bleDisplayName,
    'tcpHost': tcpHost,
    'tcpPort': tcpPort,
    'portName': portName,
  };

  static BackupCompanionTarget? fromJson(Map<dynamic, dynamic> json) {
    final transport = json['transport'];
    if (transport is! String) return null;
    return BackupCompanionTarget(
      transport: transport,
      bleRemoteId: json['bleRemoteId'] as String?,
      bleDisplayName: json['bleDisplayName'] as String?,
      tcpHost: json['tcpHost'] as String?,
      tcpPort: json['tcpPort'] as int?,
      portName: json['portName'] as String?,
    );
  }
}

/// Owns the backup companion link: a second radio the primary connector can
/// route channel sends through when its own mesh view falls short. It is the
/// [BackupLink] registered on the primary and the sink the backup connector
/// forwards what it hears to.
class BackupCompanionService extends ChangeNotifier implements BackupLink {
  static const String _prefsKey = 'backup_companion_target';

  BackupCompanionService({
    required this.primaryConnector,
    required this.backupConnector,
    required this.appSettingsService,
    this.appDebugLogService,
  }) : rememberedTarget = _loadTarget();

  final MeshCoreConnector primaryConnector;
  final MeshCoreConnector backupConnector;
  final AppSettingsService appSettingsService;
  final AppDebugLogService? appDebugLogService;

  /// The transport last used to reach the backup companion, loaded at
  /// construction so a remembered link can resume before any UI opens.
  BackupCompanionTarget? rememberedTarget;

  @override
  bool get isConnected => backupConnector.isConnected;

  bool get canManage => appSettingsService.settings.backupCompanionEnabled;

  /// Wire the service into both connectors and start tracking settings.
  Future<void> initialize() async {
    appSettingsService.addListener(_onSettingsChanged);
    primaryConnector.backupLink = this;
    primaryConnector.backupServiceNotify = this;
    backupConnector.backupMessageSink = this;
    backupConnector.backupHashSink = this;
    backupConnector.onForwardQueueId = onBackupQueueId;
    backupConnector.onForwardErrQueueId = onBackupErrQueueId;
  }

  /// Reconnect the remembered target on launch, when the feature is on.
  Future<void> reconnectOnLaunch() async {
    final target = rememberedTarget;
    if (!canManage || target == null || !target.canReconnect) return;
    await connectViaTarget(target);
  }

  Future<bool> connectViaTarget(BackupCompanionTarget target) async {
    if (!target.canReconnect) return false;
    if (target.transport == BackupCompanionTarget.transportBluetooth) {
      return connectBleDevice(
        BluetoothDevice.fromId(target.bleRemoteId!),
        displayName: target.bleDisplayName,
      );
    }
    if (target.transport == BackupCompanionTarget.transportTcp) {
      return connectTcpEndpoint(target.tcpHost!, target.tcpPort!);
    }
    if (target.transport == BackupCompanionTarget.transportUsb) {
      return connectUsbPort(target.portName!);
    }
    return false;
  }

  Future<bool> connectBleDevice(
    BluetoothDevice device, {
    String? displayName,
  }) async {
    try {
      await backupConnector.connect(device, displayName: displayName);
      if (!backupConnector.isConnected) return false;
    } catch (e) {
      appDebugLogService?.warn(
        'Backup companion BLE connect failed: $e',
        tag: 'Backup companion',
      );
      return false;
    }
    rememberedTarget = BackupCompanionTarget(
      transport: BackupCompanionTarget.transportBluetooth,
      bleRemoteId: device.remoteId.str,
      bleDisplayName: displayName,
    );
    await _persistTarget();
    notifyListeners();
    return true;
  }

  Future<bool> connectUsbPort(String portName) async {
    try {
      await backupConnector.connectUsb(portName: portName);
      if (!backupConnector.isConnected) return false;
    } catch (e) {
      appDebugLogService?.warn(
        'Backup companion USB connect failed: $e',
        tag: 'Backup companion',
      );
      return false;
    }
    rememberedTarget = BackupCompanionTarget(
      transport: BackupCompanionTarget.transportUsb,
      portName: portName,
    );
    await _persistTarget();
    notifyListeners();
    return true;
  }

  Future<bool> connectTcpEndpoint(String host, int port) async {
    try {
      await backupConnector.connectTcp(host: host, port: port);
      if (!backupConnector.isConnected) return false;
    } catch (e) {
      appDebugLogService?.warn(
        'Backup companion TCP connect failed: $e',
        tag: 'Backup companion',
      );
      return false;
    }
    rememberedTarget = BackupCompanionTarget(
      transport: BackupCompanionTarget.transportTcp,
      tcpHost: host,
      tcpPort: port,
    );
    await _persistTarget();
    notifyListeners();
    return true;
  }

  Future<void> disconnect() async {
    await backupConnector.disconnect(manual: true);
    notifyListeners();
  }

  /// Called by the backup connector for every group-text packet hash it hears;
  /// the primary ticks matching messages as having reached the mesh via
  /// backup.
  void onGroupPacketHash(String hash) {
    if (primaryConnector.heardViaBackupMessageIds.contains(hash)) return;
    primaryConnector.markHeardViaBackup(hash);
  }

  /// Called by the backup connector for channel messages it receives; they
  /// belong to the primary's store, filed under the primary channel with the
  /// exact same key (the primary owns the channel list; the 1-byte on-air
  /// hash alone collides across different keys, so it must not pick the
  /// channel). Messages on channels the primary does not list are dropped.
  void onIncomingChannelMessage(Channel? channel, ChannelMessage message) {
    final matched = channel == null || channel.isEmpty
        ? null
        : primaryConnector.channelsDuringSync
              .where(
                (c) =>
                    !c.isEmpty &&
                    c.storageId != null &&
                    c.storageId == Channel.storageIdForPsk(channel.psk),
              )
              .firstOrNull;
    if (matched == null) return;
    unawaited(
      primaryConnector.addBackupChannelMessage(
        matched.index,
        message.egress == 'via_backup'
            ? message
            : message.copyWith(egress: 'via_backup'),
      ),
    );
  }

  void onBackupQueueId(String queueId) =>
      primaryConnector.handleForwardedQueueId(queueId);

  void onBackupErrQueueId(String queueId) =>
      primaryConnector.handleForwardedErrQueueId(queueId);

  @override
  Future<void> sendFrame(Uint8List frame, {String? queueId}) async {
    await backupConnector.writeFrameOverTransport(frame, queueId: queueId);
  }

  @override
  void notifyListeners() {
    super.notifyListeners();
    // uiNotify() on both connectors lands here; the chat UI listens to the
    // primary connector, so wake it from the service too.
    primaryConnector.notifyListeners();
  }

  void _onSettingsChanged() {
    final settings = appSettingsService.settings;
    final target = rememberedTarget;
    if (settings.backupCompanionEnabled) {
      if (!backupConnector.isConnected &&
          target != null &&
          target.canReconnect) {
        unawaited(connectViaTarget(target));
      }
    } else if (backupConnector.isConnected) {
      unawaited(backupConnector.disconnect(manual: true));
    }
    notifyListeners();
  }

  Future<void> _persistTarget() async {
    final target = rememberedTarget;
    if (target == null) return;
    await PrefsManager.instance.setString(_prefsKey, jsonEncode(target));
  }

  static BackupCompanionTarget? _loadTarget() {
    final raw = PrefsManager.instance.getString(_prefsKey);
    if (raw == null) return null;
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return null;
      return BackupCompanionTarget.fromJson(json);
    } catch (_) {
      return null;
    }
  }
}
