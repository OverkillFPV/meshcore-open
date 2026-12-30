import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../connector/meshcore_connector.dart';
import '../l10n/l10n.dart';
import '../services/app_settings_service.dart';
import '../services/backup_companion_service.dart';
import '../theme/mesh_theme.dart';
import '../widgets/mesh_ui.dart';
import '../helpers/snack_bar_builder.dart';
import '../utils/main_navigation.dart';

class TcpScreen extends StatefulWidget {
  const TcpScreen({super.key, this.backupRole = false});

  final bool backupRole;

  @override
  State<TcpScreen> createState() => _TcpScreenState();
}

class _TcpScreenState extends State<TcpScreen> {
  late final TextEditingController _hostController;
  late final TextEditingController _portController;
  late final MeshCoreConnector _connector;

  /// The link a connect from this tab would use: the backup companion's own
  /// connector when opened from the backup sheet, the primary otherwise.
  late final MeshCoreConnector _activeConnector;
  late final VoidCallback _connectionListener;
  bool _navigatedToChannels = false;
  bool _startedConnect = false;
  String? _hostError;
  String? _portError;

  @override
  void initState() {
    super.initState();
    _hostController = TextEditingController(
      text: context.read<AppSettingsService>().settings.tcpServerAddress,
    );
    _portController = TextEditingController(
      text: context.read<AppSettingsService>().settings.tcpServerPort > 0
          ? context.read<AppSettingsService>().settings.tcpServerPort.toString()
          : '',
    );
    _connector = context.read<MeshCoreConnector>();
    _activeConnector = widget.backupRole
        ? context.read<BackupCompanionService>().backupConnector
        : _connector;

    _connectionListener = () {
      if (!mounted) return;
      // A backup link has no session of its own to navigate to; the sheet
      // reports its status.
      if (widget.backupRole) return;
      if (_connector.state == MeshCoreConnectionState.disconnected) {
        _navigatedToChannels = false;
      }
      // Only navigate while this route is on top; otherwise a reconnect
      // would replace whatever screen the user has pushed above it.
      final isCurrentRoute = ModalRoute.of(context)?.isCurrent ?? true;
      if (_connector.state == MeshCoreConnectionState.connected &&
          _connector.isTcpTransportConnected &&
          isCurrentRoute &&
          !_navigatedToChannels) {
        context.read<AppSettingsService>().setTcpServerAddress(
          _hostController.text,
        );
        context.read<AppSettingsService>().setTcpServerPort(
          int.tryParse(_portController.text) ?? 0,
        );
        context.read<AppSettingsService>().addTcpConnectionHistory(
          _connector.activeTcpEndpoint ??
              '${_hostController.text.trim()}:${_portController.text.trim()}',
        );
        _navigatedToChannels = true;
        navigateToMainAfterConnect(context);
      }
    };
    _connector.addListener(_connectionListener);
  }

  @override
  void dispose() {
    _hostController.dispose();
    _portController.dispose();
    _connector.removeListener(_connectionListener);
    // Only cancel a connection this tab started; an automatic reconnect is
    // left alone.
    if (!widget.backupRole &&
        _startedConnect &&
        !_navigatedToChannels &&
        _connector.activeTransport == MeshCoreTransportType.tcp &&
        _connector.state != MeshCoreConnectionState.disconnected) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_connector.disconnect(manual: true));
      });
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final history = context
        .watch<AppSettingsService>()
        .settings
        .tcpConnectionHistory;
    return Scaffold(
      body: SafeArea(
        top: false,
        child: Selector<MeshCoreConnector, MeshCoreConnector>(
          selector: (context, connector) => _activeConnector,
          builder: (context, connector, child) {
            final isConnecting =
                connector.state == MeshCoreConnectionState.connecting &&
                connector.activeTransport == MeshCoreTransportType.tcp;
            // Connect is only available from a fully disconnected state —
            // scanning, connecting, or an active session must settle first.
            final isButtonDisabled =
                connector.state != MeshCoreConnectionState.disconnected;
            return ListView(
              padding: const EdgeInsets.only(top: 8, bottom: 32),
              children: [
                // Connection form
                MeshCard(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        controller: _hostController,
                        decoration: InputDecoration(
                          labelText: context.l10n.tcpHostLabel,
                          hintText: context.l10n.tcpHostHint,
                          errorText: _hostError,
                          errorMaxLines: 3,
                        ),
                        enabled: !isConnecting,
                        keyboardType: TextInputType.url,
                        onChanged: (_) {
                          if (_hostError != null) {
                            setState(() => _hostError = null);
                          }
                        },
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _portController,
                        decoration: InputDecoration(
                          labelText: context.l10n.tcpPortLabel,
                          hintText: context.l10n.tcpPortHint,
                          errorText: _portError,
                          errorMaxLines: 3,
                        ),
                        enabled: !isConnecting,
                        keyboardType: TextInputType.number,
                        onChanged: (_) {
                          if (_portError != null) {
                            setState(() => _portError = null);
                          }
                        },
                      ),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        key: const Key('tcp_connect_button'),
                        onPressed: isButtonDisabled
                            ? null
                            : () {
                                HapticFeedback.lightImpact();
                                _connectTcp();
                              },
                        icon: isConnecting
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.lan),
                        label: Text(
                          isConnecting
                              ? context.l10n.scanner_connecting
                              : context.l10n.common_connect,
                        ),
                      ),
                    ],
                  ),
                ),

                // Connection history
                if (history.isNotEmpty) ...[
                  SectionHeader(context.l10n.tcpHistoryHeader),
                  for (final endpoint in history)
                    MeshCard(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 2,
                      ),
                      onTap: isButtonDisabled
                          ? null
                          : () => _useEndpoint(endpoint),
                      child: Row(
                        children: [
                          Icon(
                            Icons.history,
                            size: 20,
                            color: Theme.of(
                              context,
                            ).colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              endpoint,
                              style: MeshTheme.mono(
                                fontSize: 15,
                                color: Theme.of(context).colorScheme.onSurface,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.delete_outline),
                            color: Theme.of(
                              context,
                            ).colorScheme.onSurfaceVariant,
                            tooltip: context.l10n.common_remove,
                            onPressed: () => _removeEndpoint(endpoint),
                          ),
                        ],
                      ),
                    ),
                ],

                // Last used endpoint
                if (connector.activeTcpEndpoint != null &&
                    connector.isTcpTransportConnected) ...[
                  SectionHeader(context.l10n.tcpConnectedToHeader),
                  MeshCard(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.lan,
                          size: 20,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            connector.activeTcpEndpoint!,
                            style: MeshTheme.mono(
                              fontSize: 15,
                              color: Theme.of(context).colorScheme.onSurface,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }

  /// Fills the form from a saved `host:port` endpoint and connects.
  void _useEndpoint(String endpoint) {
    final split = endpoint.lastIndexOf(':');
    if (split <= 0) {
      _hostController.text = endpoint;
      _portController.clear();
    } else {
      _hostController.text = endpoint.substring(0, split);
      _portController.text = endpoint.substring(split + 1);
    }
    setState(() {
      _hostError = null;
      _portError = null;
    });
    _connectTcp();
  }

  void _removeEndpoint(String endpoint) {
    context.read<AppSettingsService>().removeTcpConnectionHistory(endpoint);
  }

  Future<void> _connectTcp() async {
    if (_activeConnector.state == MeshCoreConnectionState.connecting ||
        _activeConnector.state == MeshCoreConnectionState.connected ||
        _activeConnector.state == MeshCoreConnectionState.disconnecting) {
      return;
    }

    final host = _hostController.text.trim();
    final parsedPort = int.tryParse(_portController.text.trim());
    final hostError = host.isEmpty ? context.l10n.tcpErrorHostRequired : null;
    final portError = parsedPort == null || parsedPort < 1 || parsedPort > 65535
        ? context.l10n.tcpErrorPortInvalid
        : null;
    setState(() {
      _hostError = hostError;
      _portError = portError;
    });
    if (hostError != null || portError != null || parsedPort == null) {
      return;
    }

    _startedConnect = true;
    try {
      if (widget.backupRole) {
        final connected = await context
            .read<BackupCompanionService>()
            .connectTcpEndpoint(host, parsedPort);
        if (!mounted) return;
        if (connected) {
          showDismissibleSnackBar(
            context,
            content: Text(context.l10n.backupCompanion_connectSuccess),
          );
          // Back to the sheet that opened this tab; it reports the link's
          // status and keeps the threshold control.
          Navigator.of(context).maybePop();
        } else {
          _showError(context.l10n.backupCompanion_connectFailed);
        }
      } else {
        await _connector.connectTcp(host: host, port: parsedPort);
      }
    } catch (error) {
      if (!mounted) return;
      _showError(_friendlyErrorMessage(error));
    }
  }

  void _showError(String message) {
    if (!mounted) return;
    showDismissibleSnackBar(
      context,
      content: Text(message),
      backgroundColor: Theme.of(context).colorScheme.error,
    );
  }

  String _friendlyErrorMessage(Object error) {
    if (error is UnsupportedError) {
      return context.l10n.tcpErrorUnsupported;
    }
    if (error is TimeoutException) {
      return context.l10n.tcpErrorTimedOut;
    }
    if (error is StateError) {
      return context.l10n.tcpConnectionFailed(error.message);
    }
    if (error is ArgumentError) {
      return context.l10n.tcpConnectionFailed(
        error.message?.toString() ?? error.toString(),
      );
    }
    return context.l10n.tcpConnectionFailed(error.toString());
  }
}
