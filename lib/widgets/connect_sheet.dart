import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../connector/meshcore_connector.dart';
import '../helpers/snack_bar_builder.dart';
import '../l10n/l10n.dart';
import '../screens/connect_screen.dart';
import '../screens/settings_screen.dart';
import '../screens/tcp_screen.dart';
import '../screens/usb_screen.dart';
import '../services/app_settings_service.dart';
import '../services/backup_companion_service.dart';
import '../storage/last_radio_store.dart';
import '../theme/theme_icons.dart';
import '../utils/dialog_utils.dart';
import '../utils/platform_info.dart';
import 'mesh_ui.dart';

/// Ways to get a radio connected: reconnect to the last one, pick another,
/// or stop a pending automatic reconnect. [backupRole] routes the sheet's
/// pick through the backup companion instead of the primary.
Future<void> showConnectSheet(BuildContext context, {bool backupRole = false}) {
  return showMeshSheet<void>(
    context,
    builder: (sheetContext) =>
        _ConnectSheet(hostContext: context, backupRole: backupRole),
  );
}

/// Management sheet for the backup companion link, opened from settings.
Future<void> showBackupCompanionSheet(BuildContext context) {
  return showMeshSheet<void>(
    context,
    builder: (_) => _BackupCompanionSheet(hostContext: context),
  );
}

class _ConnectSheet extends StatelessWidget {
  /// Context of the screen that opened the sheet; it outlives the sheet.
  final BuildContext hostContext;

  /// True when picks from this sheet are for the backup companion radio.
  final bool backupRole;

  const _ConnectSheet({required this.hostContext, this.backupRole = false});

  Future<void> _reconnect(BuildContext context, String name) async {
    final connector = context.read<MeshCoreConnector>();
    Navigator.of(context).pop();
    final connected = await connector.reconnectToLastRadio();
    if (connected || !hostContext.mounted) return;
    showDismissibleSnackBar(
      hostContext,
      content: Text(hostContext.l10n.connectSheet_reconnectFailed(name)),
    );
  }

  void _chooseRadio(BuildContext context, LastRadio? lastRadio) {
    Navigator.of(context).pop();
    if (!hostContext.mounted) return;
    final transport = switch (lastRadio?.transport) {
      LastRadio.transportUsb => MeshCoreTransportType.usb,
      LastRadio.transportTcp => MeshCoreTransportType.tcp,
      _ => MeshCoreTransportType.bluetooth,
    };
    Navigator.of(hostContext).push(
      MaterialPageRoute(
        builder: (_) =>
            ConnectScreen(initialTransport: transport, backupRole: backupRole),
      ),
    );
  }

  void _showBackupCompanionSheet(BuildContext context) {
    Navigator.of(context).pop();
    if (!hostContext.mounted) return;
    unawaited(
      showMeshSheet<void>(
        hostContext,
        builder: (_) => _BackupCompanionSheet(hostContext: hostContext),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final textTheme = Theme.of(context).textTheme;
    final connector = context.watch<MeshCoreConnector>();
    final lastRadio = connector.lastRadio;
    final name = connector.lastRadioName ?? '';
    final connecting = connector.state == MeshCoreConnectionState.connecting;
    final canReconnect =
        !PlatformInfo.isWeb &&
        lastRadio != null &&
        name.isNotEmpty &&
        (lastRadio.canReconnectBle || lastRadio.canReconnectTcp);
    final titleStyle = textTheme.titleMedium;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BottomSheetHeader(title: l10n.connectSheet_title),
        if (canReconnect)
          ListTile(
            minTileHeight: 64,
            leading: connecting
                ? const SizedBox.square(
                    dimension: 28,
                    child: CircularProgressIndicator(strokeWidth: 3),
                  )
                : Icon(
                    lastRadio.canReconnectTcp ? Icons.lan : Icons.bluetooth,
                    size: 28,
                  ),
            title: Text(l10n.connectSheet_reconnect(name), style: titleStyle),
            enabled: !connecting,
            onTap: () => _reconnect(context, name),
          ),
        ListTile(
          minTileHeight: 64,
          leading: const Icon(Icons.radio, size: 28),
          title: Text(l10n.connectSheet_chooseRadio, style: titleStyle),
          subtitle: Text(l10n.connectSheet_chooseRadioSubtitle),
          onTap: () => _chooseRadio(context, lastRadio),
        ),
        if (connector.isAutoReconnectScheduled)
          ListTile(
            minTileHeight: 64,
            leading: const Icon(Icons.sync_disabled, size: 28),
            title: Text(l10n.connectSheet_stopReconnecting, style: titleStyle),
            onTap: () {
              connector.cancelAutoReconnect();
              Navigator.of(context).pop();
            },
          ),
        if (context.read<BackupCompanionService>().canManage)
          ListTile(
            minTileHeight: 64,
            leading: const Icon(Icons.settings_backup_restore, size: 28),
            title: Text(l10n.backupCompanion_manage, style: titleStyle),
            onTap: () => _showBackupCompanionSheet(context),
          ),
        const SizedBox(height: 12),
      ],
    );
  }
}

/// Management sheet for the backup companion link: current status, reconnect
/// to the remembered target, ways to connect, and the sends threshold.
class _BackupCompanionSheet extends StatelessWidget {
  /// Context of the screen that opened the sheet; it outlives the sheet.
  final BuildContext hostContext;

  const _BackupCompanionSheet({required this.hostContext});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final textTheme = Theme.of(context).textTheme;
    final service = context.watch<BackupCompanionService>();
    final appSettingsService = context.watch<AppSettingsService>();
    final titleStyle = textTheme.titleMedium;
    final target = service.rememberedTarget;
    final connected = service.isConnected;

    final transportLabel = switch (target?.transport) {
      BackupCompanionTarget.transportBluetooth =>
        l10n.backupCompanion_transportBluetooth,
      BackupCompanionTarget.transportUsb => l10n.backupCompanion_transportUsb,
      _ => l10n.backupCompanion_transportTcp,
    };

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BottomSheetHeader(title: l10n.backupCompanion_title),
        ListTile(
          minTileHeight: 64,
          leading: Icon(connected ? Icons.link : Icons.link_off, size: 28),
          title: Text(
            connected
                ? l10n.backupCompanion_connected
                : l10n.backupCompanion_disconnected,
            style: titleStyle,
          ),
        ),
        if (target != null && target.canReconnect)
          ListTile(
            minTileHeight: 64,
            leading: const Icon(Icons.sync, size: 28),
            title: Text(
              l10n.backupCompanion_reconnect(transportLabel),
              style: titleStyle,
            ),
            onTap: () {
              Navigator.of(context).pop();
              unawaited(service.connectViaTarget(target));
            },
          ),
        ListTile(
          minTileHeight: 64,
          leading: const Icon(Icons.usb, size: 28),
          title: Text(l10n.backupCompanion_connectUsb, style: titleStyle),
          onTap: () {
            Navigator.of(context).pop();
            if (!hostContext.mounted) return;
            Navigator.of(hostContext).push(
              MaterialPageRoute(
                builder: (_) => const UsbScreen(backupRole: true),
              ),
            );
          },
        ),
        ListTile(
          minTileHeight: 64,
          leading: const Icon(Icons.lan, size: 28),
          title: Text(l10n.backupCompanion_connectTcp, style: titleStyle),
          onTap: () {
            Navigator.of(context).pop();
            if (!hostContext.mounted) return;
            Navigator.of(hostContext).push(
              MaterialPageRoute(
                builder: (_) => const TcpScreen(backupRole: true),
              ),
            );
          },
        ),
        PopupMenuButton<int>(
          onSelected: (value) => unawaited(
            appSettingsService.setBackupCompanionSendAfterSends(value),
          ),
          itemBuilder: (menuContext) => [
            for (var value = 1; value <= 10; value++)
              PopupMenuItem(value: value, child: Text('$value')),
          ],
          child: ListTile(
            minTileHeight: 64,
            leading: const Icon(Icons.route, size: 28),
            title: Text(l10n.backupCompanion_sendAfter, style: titleStyle),
            trailing: Text(
              '${appSettingsService.settings.backupCompanionSendAfterSends}',
            ),
          ),
        ),
        if (connected)
          ListTile(
            minTileHeight: 64,
            leading: const Icon(Icons.logout, size: 28),
            title: Text(l10n.backupCompanion_disconnect, style: titleStyle),
            onTap: () {
              Navigator.of(context).pop();
              unawaited(service.disconnect());
            },
          ),
        const SizedBox(height: 12),
      ],
    );
  }
}

/// Compact Connect button for app bars and read-only bars. While a connect
/// or an automatic reconnect is under way it says so instead.
class ConnectButton extends StatelessWidget {
  /// Icon only, for narrow app bars.
  final bool iconOnly;

  const ConnectButton({super.key, this.iconOnly = false});

  @override
  Widget build(BuildContext context) {
    final reconnecting = context.select<MeshCoreConnector, bool>(
      (connector) =>
          connector.state == MeshCoreConnectionState.connecting ||
          connector.isAutoReconnectScheduled,
    );
    if (reconnecting) return _ReconnectingChip(compact: iconOnly);
    final label = context.l10n.common_connect;
    if (iconOnly) {
      return IconButton(
        icon: const Icon(Icons.link),
        tooltip: label,
        onPressed: () => showConnectSheet(context),
      );
    }
    return FilledButton.tonalIcon(
      style: FilledButton.styleFrom(
        minimumSize: const Size(48, 48),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        visualDensity: VisualDensity.standard,
      ),
      icon: const Icon(Icons.link, size: 20),
      label: Text(label),
      onPressed: () => showConnectSheet(context),
    );
  }
}

class _ReconnectingChip extends StatelessWidget {
  final bool compact;

  const _ReconnectingChip({required this.compact});

  @override
  Widget build(BuildContext context) {
    final label = context.l10n.appBar_reconnecting;
    final scheme = Theme.of(context).colorScheme;
    const spinner = SizedBox.square(
      dimension: 18,
      child: CircularProgressIndicator(strokeWidth: 2.5),
    );
    return Semantics(
      container: true,
      button: true,
      child: Tooltip(
        message: label,
        // The visible label already names it for screen readers.
        excludeFromSemantics: !compact,
        // Filled like the Connect button it replaces, so it stays readable
        // over a chat background.
        child: Material(
          color: scheme.surfaceContainerHigh,
          shape: const StadiumBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => showConnectSheet(context),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    spinner,
                    if (!compact) ...[
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelLarge
                              ?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Overflow-menu entry of the main screens: Disconnect (after confirming,
/// staying on the screen offline) while connected, Connect otherwise.
/// [screenContext] must outlive the menu, as onTap runs after it closes.
PopupMenuItem<T> connectionMenuItem<T>(
  BuildContext screenContext,
  BuildContext menuContext,
) {
  final connector = screenContext.read<MeshCoreConnector>();
  final l10n = menuContext.l10n;
  if (connector.isConnected) {
    return PopupMenuItem<T>(
      child: MeshMenuItemRow(
        icon: Icons.logout,
        iconColor: Theme.of(menuContext).colorScheme.error,
        label: l10n.common_disconnect,
      ),
      onTap: () => showDisconnectDialog(screenContext, connector),
    );
  }
  return PopupMenuItem<T>(
    child: MeshMenuItemRow(icon: Icons.link, label: l10n.common_connect),
    onTap: () => showConnectSheet(screenContext),
  );
}

/// Overflow-menu entry that opens [SettingsScreen].
/// [screenContext] must outlive the menu, as onTap runs after it closes.
PopupMenuItem<T> settingsMenuItem<T>(
  BuildContext screenContext,
  BuildContext menuContext,
) {
  return PopupMenuItem<T>(
    child: MeshMenuItemRow(
      leading: const ThemedIcon(ThemeIconSlot.settings, size: 20),
      label: menuContext.l10n.settings_title,
    ),
    onTap: () => Navigator.push(
      screenContext,
      MaterialPageRoute(builder: (_) => const SettingsScreen()),
    ),
  );
}

/// Trailing app-level section shared by the main views' overflow menus:
/// an optional [PopupMenuDivider] (omitted when [hasPrecedingItems] is false)
/// followed by [connectionMenuItem] and [settingsMenuItem].
List<PopupMenuEntry<T>> mainOverflowTrailingItems<T>(
  BuildContext screenContext,
  BuildContext menuContext, {
  bool hasPrecedingItems = true,
}) {
  return <PopupMenuEntry<T>>[
    if (hasPrecedingItems) const PopupMenuDivider(),
    connectionMenuItem<T>(screenContext, menuContext),
    settingsMenuItem<T>(screenContext, menuContext),
  ];
}
