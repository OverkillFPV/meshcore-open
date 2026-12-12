import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../connector/meshcore_connector.dart';
import '../connector/meshcore_protocol.dart';
import '../helpers/snack_bar_builder.dart';
import '../l10n/app_localizations.dart';
import '../l10n/l10n.dart';
import '../models/contact.dart';
import '../services/repeater_command_service.dart';
import '../theme/mesh_theme.dart';
import '../utils/app_logger.dart';
import '../utils/radio_guard.dart';
import '../widgets/mesh_ui.dart';
import '../widgets/radio_disconnected_banner.dart';
import '../widgets/sync_progress_overlay.dart';
import '../widgets/unsaved_changes_guard.dart';

/// One region defined on a repeater. `*` is the wildcard (unscoped) region,
/// which can toggle flooding but cannot be removed.
class RepeaterRegionEntry {
  final String name;
  final bool floodAllowed;

  const RepeaterRegionEntry({required this.name, required this.floodAllowed});

  bool get isWildcard => name == '*';

  String displayName(AppLocalizations l10n) =>
      isWildcard ? l10n.repeater_regionsWildcard : name;
}

/// Parses a `region list allowed` / `region list denied` reply: comma-separated
/// names, `-none-` when empty. A leading `#` (hashtag region) is stripped so
/// names round-trip into `region put`.
List<String> parseRepeaterRegionNames(String reply) {
  final trimmed = reply.trim();
  if (trimmed.isEmpty || trimmed == '-none-') return const [];
  return trimmed
      .split(',')
      .map((name) => name.trim())
      .where((name) => name.isNotEmpty && name != '-none-')
      .map((name) => name.startsWith('#') ? name.substring(1) : name)
      .toList();
}

/// Parses `region home` / `region home <name>` replies ("home is eu",
/// "home is now eu"). `*` means no home region and parses as null.
String? parseRepeaterRegionHome(String reply) {
  final match = RegExp(r'home is (?:now )?(.+)$').firstMatch(reply.trim());
  final name = match?.group(1)?.trim();
  if (name == null || name.isEmpty || name == '*') return null;
  return name;
}

/// Parses `region default` / `region default <name>` replies ("default scope
/// is eu", "default scope is now eu"). `<null>` parses as null.
String? parseRepeaterRegionDefault(String reply) {
  final match = RegExp(
    r'default scope is (?:now )?(.+)$',
  ).firstMatch(reply.trim());
  final name = match?.group(1)?.trim();
  if (name == null || name.isEmpty || name == '<null>') return null;
  return name;
}

/// Firmware region failures are `Err - ...`; anything else that is empty is
/// treated as a failure too.
bool isRepeaterRegionError(String reply) {
  final lower = reply.trim().toLowerCase();
  return lower.isEmpty || lower.startsWith('err');
}

enum RepeaterRegionEditKind { remove, add, flood, home, defaultRegion }

typedef RepeaterRegionSaveCommand = ({
  RepeaterRegionEditKind kind,
  String command,
  String action,
  String name,
  bool targetFlood,
});

List<RepeaterRegionEntry> applyRepeaterRegionPending({
  required List<RepeaterRegionEntry> baseline,
  required Set<String> adds,
  required Set<String> removes,
  required Set<String> floodToggles,
}) {
  final entries = <String, RepeaterRegionEntry>{
    for (final entry in baseline) entry.name: entry,
  };
  for (final name in removes) {
    entries.remove(name);
  }
  for (final name in adds) {
    entries.putIfAbsent(
      name,
      () => RepeaterRegionEntry(name: name, floodAllowed: true),
    );
  }
  for (final name in floodToggles) {
    final entry = entries[name];
    if (entry != null) {
      entries[name] = RepeaterRegionEntry(
        name: entry.name,
        floodAllowed: !entry.floodAllowed,
      );
    }
  }
  final result = entries.values.toList();
  result.sort((a, b) {
    if (a.isWildcard != b.isWildcard) return a.isWildcard ? -1 : 1;
    return a.name.compareTo(b.name);
  });
  return result;
}

List<RepeaterRegionSaveCommand> buildRepeaterRegionSaveCommands({
  required AppLocalizations l10n,
  required List<RepeaterRegionEntry> baseline,
  required Set<String> adds,
  required Set<String> removes,
  required Set<String> floodToggles,
  required String? home,
  required String? baselineHome,
  required String? defaultRegion,
  required String? baselineDefault,
  required bool homeChanged,
  required bool defaultChanged,
}) {
  final current = applyRepeaterRegionPending(
    baseline: baseline,
    adds: adds,
    removes: removes,
    floodToggles: floodToggles,
  );
  final commands = <RepeaterRegionSaveCommand>[];

  for (final name in removes) {
    final entry = baseline.firstWhere(
      (entry) => entry.name == name,
      orElse: () => RepeaterRegionEntry(name: name, floodAllowed: true),
    );
    commands.add((
      kind: RepeaterRegionEditKind.remove,
      command: 'region remove ${entry.name}',
      action: l10n.repeater_regionsRemoveAction(entry.displayName(l10n)),
      name: name,
      targetFlood: false,
    ));
  }
  for (final name in adds) {
    commands.add((
      kind: RepeaterRegionEditKind.add,
      command: 'region put $name',
      action: l10n.repeater_regionsAddAction,
      name: name,
      targetFlood: false,
    ));
  }
  for (final name in floodToggles) {
    final entry = current.where((entry) => entry.name == name).firstOrNull;
    if (entry == null) continue;
    commands.add((
      kind: RepeaterRegionEditKind.flood,
      command:
          '${entry.floodAllowed ? 'allowf' : 'denyf'} ${entry.isWildcard ? '*' : entry.name}',
      action: entry.floodAllowed
          ? l10n.repeater_regionsFloodAllowTooltip
          : l10n.repeater_regionsFloodDenyTooltip,
      name: name,
      targetFlood: entry.floodAllowed,
    ));
  }
  if (homeChanged) {
    commands.add((
      kind: RepeaterRegionEditKind.home,
      command: 'region home ${home ?? '*'}',
      action: l10n.repeater_regionsHome,
      name: home ?? '',
      targetFlood: false,
    ));
  }
  if (defaultChanged) {
    commands.add((
      kind: RepeaterRegionEditKind.defaultRegion,
      command: 'region default ${defaultRegion ?? '<null>'}',
      action: l10n.repeater_regionsDefault,
      name: defaultRegion ?? '',
      targetFlood: false,
    ));
  }
  return commands;
}

/// Screen to manage a repeater's regions: list, add, remove, flood
/// permission, home region and default scope.
///
/// Edits are queued locally and sent by the app bar Save button, which
/// persists the batch with `region save` so changes survive a reboot.
/// Requires admin access to the repeater and firmware 1.12 or later (where
/// `region list` exists).
class RepeaterRegionsScreen extends StatefulWidget {
  final Contact repeater;

  const RepeaterRegionsScreen({super.key, required this.repeater});

  static Future<void> push(BuildContext context, {required Contact repeater}) {
    return Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (context) => RepeaterRegionsScreen(repeater: repeater),
      ),
    );
  }

  @override
  State<RepeaterRegionsScreen> createState() => _RepeaterRegionsScreenState();
}

class _RepeaterRegionsScreenState extends State<RepeaterRegionsScreen> {
  StreamSubscription<Uint8List>? _frameSubscription;
  RepeaterCommandService? _commandService;

  bool _isLoading = false;
  bool _saving = false;
  List<RepeaterRegionEntry>? _baselineEntries;
  String? _baselineHome;
  String? _baselineDefault;
  List<RepeaterRegionEntry>? _currentEntries;
  String? _currentHome;
  String? _currentDefault;

  final Set<String> _pendingAdds = {};
  final Set<String> _pendingRemoves = {};
  final Set<String> _pendingFlood = {};
  bool _homeDirty = false;
  bool _defaultDirty = false;

  int _resolveRepeaterIndex = -1;

  bool get _busy => _isLoading || _saving;

  bool get _hasChanges =>
      _pendingAdds.isNotEmpty ||
      _pendingRemoves.isNotEmpty ||
      _pendingFlood.isNotEmpty ||
      _homeDirty ||
      _defaultDirty;

  Contact _resolveRepeater(MeshCoreConnector connector) {
    if (_resolveRepeaterIndex >= 0 &&
        _resolveRepeaterIndex < connector.contacts.length &&
        connector.contacts[_resolveRepeaterIndex].publicKeyHex ==
            widget.repeater.publicKeyHex) {
      return connector.contacts[_resolveRepeaterIndex];
    }
    _resolveRepeaterIndex = connector.contacts.indexWhere(
      (c) => c.publicKeyHex == widget.repeater.publicKeyHex,
    );
    if (_resolveRepeaterIndex == -1) {
      return widget.repeater;
    }
    return connector.contacts[_resolveRepeaterIndex];
  }

  bool _matchesRepeaterPrefix(Uint8List prefix) {
    final target = widget.repeater.publicKey;
    if (target.length < 6 || prefix.length < 6) return false;
    for (int i = 0; i < 6; i++) {
      if (prefix[i] != target[i]) return false;
    }
    return true;
  }

  @override
  void initState() {
    super.initState();
    final connector = Provider.of<MeshCoreConnector>(context, listen: false);
    _commandService = RepeaterCommandService(connector);
    _frameSubscription = connector.receivedFrames.listen(_onFrame);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load();
    });
  }

  @override
  void dispose() {
    _frameSubscription?.cancel();
    _commandService?.dispose();
    super.dispose();
  }

  void _onFrame(Uint8List frame) {
    if (frame.isEmpty) return;
    if (frame[0] == respCodeContactMsgRecv ||
        frame[0] == respCodeContactMsgRecvV3) {
      final parsed = parseContactMessageText(frame);
      if (parsed == null) return;
      if (!_matchesRepeaterPrefix(parsed.senderPrefix)) return;
      _commandService?.handleResponse(widget.repeater, parsed.text);
    }
  }

  bool _ensureConnected() {
    final connector = Provider.of<MeshCoreConnector>(context, listen: false);
    if (connector.isConnected) return true;
    showDismissibleSnackBar(
      context,
      content: Text(context.l10n.repeater_radioDisconnected),
      backgroundColor: Theme.of(context).colorScheme.error,
    );
    return false;
  }

  Future<String> _send(String command) async {
    final connector = Provider.of<MeshCoreConnector>(context, listen: false);
    final repeater = _resolveRepeater(connector);
    return _commandService!.sendCommand(repeater, command, retries: 1);
  }

  void _rebuildCurrent() {
    final baseline = _baselineEntries;
    if (baseline == null) {
      _currentEntries = null;
      return;
    }
    _pendingAdds.removeWhere(
      (name) => baseline.any((entry) => entry.name == name),
    );
    _pendingRemoves.removeWhere(
      (name) => !baseline.any((entry) => entry.name == name),
    );
    _pendingFlood.removeWhere(
      (name) =>
          !baseline.any((entry) => entry.name == name) &&
          !_pendingAdds.contains(name),
    );
    _currentEntries = applyRepeaterRegionPending(
      baseline: baseline,
      adds: _pendingAdds,
      removes: _pendingRemoves,
      floodToggles: _pendingFlood,
    );
    if (!_homeDirty) _currentHome = _baselineHome;
    if (!_defaultDirty) _currentDefault = _baselineDefault;
    _homeDirty = _currentHome != _baselineHome;
    _defaultDirty = _currentDefault != _baselineDefault;
  }

  Future<void> _load() async {
    if (_commandService == null) return;
    if (!_ensureConnected()) return;
    final l10n = context.l10n;
    setState(() => _isLoading = true);
    try {
      final allowed = await _send('region list allowed');
      final denied = await _send('region list denied');
      if (!mounted) return;
      final allowedOk = !isRepeaterRegionError(allowed);
      final deniedOk = !isRepeaterRegionError(denied);
      if (!allowedOk && !deniedOk) {
        setState(() => _isLoading = false);
        showDismissibleSnackBar(
          context,
          content: Text(
            l10n.repeater_regionsLoadFailed(
              denied.trim().isEmpty ? 'unknown' : denied.trim(),
            ),
          ),
          backgroundColor: Theme.of(context).colorScheme.error,
        );
        return;
      }
      final entries = <RepeaterRegionEntry>[
        for (final name in parseRepeaterRegionNames(allowedOk ? allowed : ''))
          RepeaterRegionEntry(name: name, floodAllowed: true),
        for (final name in parseRepeaterRegionNames(deniedOk ? denied : ''))
          RepeaterRegionEntry(name: name, floodAllowed: false),
      ];
      String? home;
      String? defaultRegion;
      try {
        home = parseRepeaterRegionHome(await _send('region home'));
      } catch (e) {
        appLogger.error(
          'Error loading home region: $e',
          tag: 'RepeaterRegionsScreen',
        );
      }
      try {
        defaultRegion = parseRepeaterRegionDefault(
          await _send('region default'),
        );
      } catch (e) {
        appLogger.error(
          'Error loading default region: $e',
          tag: 'RepeaterRegionsScreen',
        );
      }
      if (!mounted) return;
      setState(() {
        _baselineEntries = entries;
        _baselineHome = home;
        _baselineDefault = defaultRegion;
        _rebuildCurrent();
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _isLoading = false);
      showDismissibleSnackBar(
        context,
        content: Text(l10n.repeater_regionsLoadFailed(e.toString())),
        backgroundColor: Theme.of(context).colorScheme.error,
      );
    }
  }

  void _queueAdd(String name) {
    final trimmed = name.trim();
    if (_currentEntries?.any((entry) => entry.name == trimmed) ?? false) {
      showDismissibleSnackBar(
        context,
        content: Text(context.l10n.repeater_regionsAlreadyAdded(trimmed)),
        backgroundColor: Theme.of(context).colorScheme.error,
      );
      return;
    }
    _pendingRemoves.remove(trimmed);
    if (_baselineEntries?.any((entry) => entry.name == trimmed) ?? false) {
      _pendingAdds.remove(trimmed);
    } else {
      _pendingAdds.add(trimmed);
    }
    _pendingFlood.remove(trimmed);
    setState(_rebuildCurrent);
  }

  void _queueRemove(RepeaterRegionEntry entry) {
    _pendingAdds.remove(entry.name);
    _pendingFlood.remove(entry.name);
    if (_baselineEntries?.any((e) => e.name == entry.name) ?? false) {
      _pendingRemoves.add(entry.name);
    } else {
      _pendingRemoves.remove(entry.name);
    }
    setState(_rebuildCurrent);
  }

  void _queueToggleFlood(RepeaterRegionEntry entry) {
    final existsOnRepeater =
        _baselineEntries?.any((e) => e.name == entry.name) ?? false;
    if (!existsOnRepeater && !_pendingAdds.contains(entry.name)) return;
    if (_pendingFlood.contains(entry.name)) {
      _pendingFlood.remove(entry.name);
    } else {
      _pendingFlood.add(entry.name);
    }
    setState(_rebuildCurrent);
  }

  void _setHomeRegion(String? name) {
    if (name == _currentHome) return;
    setState(() {
      _currentHome = name;
      _homeDirty = name != _baselineHome;
    });
  }

  void _setDefaultRegion(String? name) {
    if (name == _currentDefault) return;
    setState(() {
      _currentDefault = name;
      _defaultDirty = name != _baselineDefault;
    });
  }

  void _applyRegionSaveSuccess(RepeaterRegionSaveCommand command) {
    final baseline = _baselineEntries;
    if (baseline == null) return;
    switch (command.kind) {
      case RepeaterRegionEditKind.remove:
        baseline.removeWhere((entry) => entry.name == command.name);
        _pendingRemoves.remove(command.name);
        _rebuildCurrent();
        break;
      case RepeaterRegionEditKind.add:
        baseline.add(
          RepeaterRegionEntry(name: command.name, floodAllowed: true),
        );
        _pendingAdds.remove(command.name);
        _rebuildCurrent();
        break;
      case RepeaterRegionEditKind.flood:
        final index = baseline.indexWhere(
          (entry) => entry.name == command.name,
        );
        if (index >= 0) {
          baseline[index] = RepeaterRegionEntry(
            name: command.name,
            floodAllowed: command.targetFlood,
          );
        }
        _pendingFlood.remove(command.name);
        _rebuildCurrent();
        break;
      case RepeaterRegionEditKind.home:
        _baselineHome = _currentHome;
        _homeDirty = false;
        break;
      case RepeaterRegionEditKind.defaultRegion:
        _baselineDefault = _currentDefault;
        _defaultDirty = false;
        break;
    }
  }

  Future<bool> _saveChanges() async {
    final baseline = _baselineEntries;
    if (_saving ||
        !_hasChanges ||
        baseline == null ||
        _commandService == null) {
      return false;
    }
    if (!ensureRadioConnected(context)) return false;

    final l10n = context.l10n;
    final commands = buildRepeaterRegionSaveCommands(
      l10n: l10n,
      baseline: baseline,
      adds: Set<String>.of(_pendingAdds),
      removes: Set<String>.of(_pendingRemoves),
      floodToggles: Set<String>.of(_pendingFlood),
      home: _currentHome,
      baselineHome: _baselineHome,
      defaultRegion: _currentDefault,
      baselineDefault: _baselineDefault,
      homeChanged: _homeDirty,
      defaultChanged: _defaultDirty,
    );
    if (commands.isEmpty) return false;

    setState(() => _saving = true);
    final failures = <String>[];
    var persistedEdit = false;

    for (final command in commands) {
      var success = false;
      var error = '';
      try {
        final response = await _send(command.command);
        success = !isRepeaterRegionError(response);
        if (!success) error = response.trim();
      } catch (e) {
        error = e.toString();
      }
      if (!mounted) return false;

      if (success) {
        setState(() {
          _applyRegionSaveSuccess(command);
          if (command.kind != RepeaterRegionEditKind.defaultRegion) {
            persistedEdit = true;
          }
        });
      } else {
        failures.add(
          l10n.repeater_actionFailed(
            command.action,
            error.isEmpty ? 'unknown' : error,
          ),
        );
      }
      await Future.delayed(const Duration(milliseconds: 200));
    }

    if (persistedEdit) {
      try {
        final saved = await _send('region save');
        if (isRepeaterRegionError(saved)) {
          failures.add(
            l10n.repeater_actionFailed(l10n.common_save, saved.trim()),
          );
        }
      } catch (e) {
        failures.add(
          l10n.repeater_actionFailed(l10n.common_save, e.toString()),
        );
      }
    }

    if (!mounted) return false;
    setState(() => _saving = false);

    if (failures.isEmpty) {
      showDismissibleSnackBar(
        context,
        content: Text(l10n.repeater_settingsSaved),
      );
    } else {
      showDismissibleSnackBar(
        context,
        content: Text(
          l10n.repeater_settingsPartialFailure(failures.join('; ')),
        ),
        backgroundColor: Theme.of(context).colorScheme.error,
      );
    }
    return failures.isEmpty && !_hasChanges;
  }

  Future<void> _confirmRemove(RepeaterRegionEntry entry) async {
    final l10n = context.l10n;
    final name = entry.displayName(l10n);
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.repeater_regionsRemoveConfirmTitle),
        content: Text(l10n.repeater_regionsRemoveConfirmMessage(name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(l10n.common_cancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogContext).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(l10n.repeater_confirm),
          ),
        ],
      ),
    );
    if (ok == true && mounted) _queueRemove(entry);
  }

  Future<void> _showAddDialog() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _AddRegionDialog(),
    );
    if (name == null || !mounted) return;
    _queueAdd(name);
  }

  Widget _buildScopeSelector({
    required String label,
    required String helper,
    required String? value,
    required List<String> options,
    required ValueChanged<String?> onChanged,
  }) {
    final l10n = context.l10n;
    final choices = <String>{...options, ?value}.toList()..sort();
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: DropdownButtonFormField<String>(
        key: ValueKey('$label:$value'),
        isExpanded: true,
        initialValue: value,
        decoration: InputDecoration(
          labelText: label,
          helperText: helper,
          helperMaxLines: 3,
          border: const OutlineInputBorder(),
        ),
        items: [
          DropdownMenuItem(
            value: null,
            child: Text(
              l10n.repeater_regionsDefaultNone,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          for (final option in choices)
            DropdownMenuItem(
              value: option,
              child: Text(option, overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: _busy ? null : onChanged,
      ),
    );
  }

  Widget _buildScopeCard(List<RepeaterRegionEntry> entries) {
    final l10n = context.l10n;
    final options = entries
        .where((entry) => !entry.isWildcard)
        .map((entry) => entry.name)
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildScopeSelector(
          label: l10n.repeater_regionsHome,
          helper: l10n.repeater_regionsHomeHelper,
          value: _currentHome,
          options: options,
          onChanged: _setHomeRegion,
        ),
        _buildScopeSelector(
          label: l10n.repeater_regionsDefault,
          helper: l10n.repeater_regionsDefaultHelper,
          value: _currentDefault,
          options: options,
          onChanged: _setDefaultRegion,
        ),
      ],
    );
  }

  Widget _buildRegionTile(RepeaterRegionEntry entry) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    return MeshCard(
      key: ValueKey(entry.name),
      padding: const EdgeInsets.only(left: 14, right: 4),
      child: Row(
        children: [
          Icon(
            Icons.landscape,
            color: entry.isWildcard
                ? scheme.onSurfaceVariant
                : MeshPalette.blue,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              entry.displayName(l10n),
              style: Theme.of(context).textTheme.bodyMedium,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          StatusChip(
            label: entry.floodAllowed
                ? l10n.repeater_regionsFloodAllowed
                : l10n.repeater_regionsFloodDenied,
            color: entry.floodAllowed ? MeshPalette.signal : MeshPalette.warn,
          ),
          IconButton(
            tooltip: entry.floodAllowed
                ? l10n.repeater_regionsFloodDenyTooltip
                : l10n.repeater_regionsFloodAllowTooltip,
            icon: Icon(
              entry.floodAllowed ? Icons.block : Icons.check_circle_outline,
              color: entry.floodAllowed ? scheme.error : MeshPalette.signal,
            ),
            onPressed: _busy ? null : () => _queueToggleFlood(entry),
          ),
          if (!entry.isWildcard)
            IconButton(
              tooltip: l10n.repeater_regionsRemoveTooltip,
              icon: Icon(Icons.delete_outline, color: scheme.error),
              onPressed: _busy ? null : () => _confirmRemove(entry),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final connected = context.watch<MeshCoreConnector>().isConnected;
    final entries = _currentEntries;
    final canSave = connected && !_busy;

    return UnsavedChangesGuard(
      hasChanges: _hasChanges,
      canSave: canSave,
      message: l10n.repeater_unsavedChangesMessage,
      onSave: _saveChanges,
      child: Scaffold(
        appBar: AppBar(
          title: Text(l10n.repeater_regionsScreenTitle),
          centerTitle: true,
          actions: [
            IconButton(
              icon: _isLoading
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.refresh),
              tooltip: l10n.repeater_regionsRefresh,
              onPressed: _busy || !connected ? null : _load,
            ),
            SaveChangesAction(
              visible: _hasChanges,
              onPressed: canSave ? _saveChanges : null,
            ),
          ],
          bottom: MeshProgressAppBarBottom(active: _saving),
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: _busy || !connected ? null : _showAddDialog,
          icon: const Icon(Icons.add),
          label: Text(l10n.repeater_regionsAdd),
        ),
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              const RadioDisconnectedBanner(),
              Expanded(
                child: _isLoading && entries == null
                    ? const Center(child: CircularProgressIndicator())
                    : entries == null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(32),
                          child: Text(
                            l10n.repeater_regionsLoadHint,
                            textAlign: TextAlign.center,
                            style: Theme.of(context).textTheme.bodyMedium,
                          ),
                        ),
                      )
                    : ListView(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
                        children: [
                          MeshCard(
                            margin: const EdgeInsets.only(bottom: 8),
                            child: _buildScopeCard(entries),
                          ),
                          if (entries.isEmpty)
                            Padding(
                              padding: const EdgeInsets.all(24),
                              child: Text(
                                l10n.repeater_regionsEmpty,
                                textAlign: TextAlign.center,
                                style: Theme.of(context).textTheme.bodyMedium,
                              ),
                            )
                          else
                            for (final entry in entries)
                              _buildRegionTile(entry),
                        ],
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Region-name entry, restricted to the characters the firmware accepts
/// (lowercase letters, digits and hyphens, up to 30 characters).
class _AddRegionDialog extends StatefulWidget {
  const _AddRegionDialog();

  @override
  State<_AddRegionDialog> createState() => _AddRegionDialogState();
}

class _AddRegionDialogState extends State<_AddRegionDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _controller.text.trim();
    if (name.isEmpty) return;
    Navigator.pop(context, name);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.settings_regionName),
      content: TextField(
        controller: _controller,
        autofocus: true,
        textInputAction: TextInputAction.send,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          hintText: l10n.settings_regionNameHint,
          border: const OutlineInputBorder(),
        ),
        inputFormatters: <TextInputFormatter>[
          FilteringTextInputFormatter.allow(RegExp("[a-z0-9-]")),
        ],
        maxLength: 30,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.common_cancel),
        ),
        ListenableBuilder(
          listenable: _controller,
          builder: (context, _) => TextButton(
            onPressed: _controller.text.trim().isEmpty ? null : _submit,
            child: Text(l10n.common_add),
          ),
        ),
      ],
    );
  }
}
