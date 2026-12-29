import 'dart:async';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../helpers/snack_bar_builder.dart';
import '../l10n/l10n.dart';
import '../services/update_service.dart';
import '../utils/platform_info.dart';

/// What the update prompt did, so the caller can report it.
enum UpdatePromptOutcome {
  nothing,
  openedRelease,
  launchedInstaller,
  installPermissionNeeded,
  installFailed,
  downloadFailed,
  checkFailed,
}

/// Manual check from the About screen: reports what it found and prompts an
/// update when the release is newer.
Future<UpdatePromptOutcome> runUpdateCheckNow(BuildContext context) async {
  final service = UpdateService();
  final info = await PackageInfo.fromPlatform();
  if (!context.mounted) return UpdatePromptOutcome.nothing;
  return _checkAndPrompt(context, service, info.version, nagDismissed: false);
}

/// Post-startup check on Android (the one platform that can install its own
/// download): runs at most once per [updateCheckInterval] and prompts once
/// per release tag. Silent otherwise.
Future<void> maybeRunStartupUpdateCheck(BuildContext context) async {
  if (!PlatformInfo.isAndroid) return;
  if (!UpdateService.shouldRunStartupCheck()) return;
  final service = UpdateService();
  final info = await PackageInfo.fromPlatform();
  if (!context.mounted) return;
  await _checkAndPrompt(context, service, info.version, nagDismissed: true);
}

Future<UpdatePromptOutcome> _checkAndPrompt(
  BuildContext context,
  UpdateService service,
  String currentVersion, {
  required bool nagDismissed,
}) async {
  final l10n = context.l10n;
  final ReleaseInfo? release;
  try {
    release = await service.checkLatestRelease();
  } catch (_) {
    if (!context.mounted) return UpdatePromptOutcome.nothing;
    _snack(context, l10n.update_checkFailed);
    return UpdatePromptOutcome.checkFailed;
  }
  if (!context.mounted || release == null) {
    if (context.mounted) _snack(context, l10n.update_checkFailed);
    return UpdatePromptOutcome.checkFailed;
  }
  if (!UpdateService.isTagNewer(release.tag, currentVersion)) {
    // Startup checks stay silent when there is nothing new; only the manual
    // check on the About screen reports "up to date".
    if (!nagDismissed && context.mounted) {
      _snack(context, l10n.update_upToDate(currentVersion));
    }
    return UpdatePromptOutcome.nothing;
  }
  if (nagDismissed && UpdateService.isDismissedTag(release.tag)) {
    return UpdatePromptOutcome.nothing;
  }
  final outcome = await _showPrompt(context, service, release, currentVersion);
  if (!context.mounted) return outcome;
  switch (outcome) {
    case UpdatePromptOutcome.launchedInstaller:
      _snack(context, l10n.update_openingInstaller);
    case UpdatePromptOutcome.installPermissionNeeded:
      _snack(context, l10n.update_installPermissionNeeded);
    case UpdatePromptOutcome.installFailed:
      _snack(context, l10n.update_installFailed);
    case UpdatePromptOutcome.downloadFailed:
      _snack(context, l10n.update_downloadFailed);
    case UpdatePromptOutcome.checkFailed:
      _snack(context, l10n.update_checkFailed);
    default:
      break;
  }
  return outcome;
}

Future<UpdatePromptOutcome> _showPrompt(
  BuildContext context,
  UpdateService service,
  ReleaseInfo release,
  String currentVersion,
) async {
  final result = await showDialog<UpdatePromptOutcome>(
    context: context,
    builder: (dialogContext) => _UpdateDialog(
      service: service,
      release: release,
      currentVersion: currentVersion,
      showDismiss: true,
    ),
  );
  return result ?? UpdatePromptOutcome.nothing;
}

void _snack(BuildContext context, String message) {
  showDismissibleSnackBar(context, content: Text(message));
}

class _UpdateDialog extends StatefulWidget {
  final UpdateService service;
  final ReleaseInfo release;
  final String currentVersion;
  final bool showDismiss;

  const _UpdateDialog({
    required this.service,
    required this.release,
    required this.currentVersion,
    required this.showDismiss,
  });

  @override
  State<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<_UpdateDialog> {
  bool _downloading = false;
  double? _progress;

  bool get _canInstall => PlatformInfo.isAndroid;

  String get _newVersion =>
      UpdateService.versionFromTag(widget.release.tag) ?? widget.release.tag;

  Future<void> _downloadAndInstall() async {
    if (_downloading) return;
    setState(() => _downloading = true);
    final asset = await widget.service.assetForCurrentPlatform(widget.release);
    if (asset == null) {
      if (!mounted) return;
      setState(() => _downloading = false);
      _openReleasePage();
      return;
    }
    try {
      final file = await widget.service.downloadAsset(
        asset,
        onProgress: (received, total) {
          if (!mounted || total <= 0) return;
          setState(() => _progress = received / total);
        },
      );
      final status = await widget.service.installAndroidPackage(file);
      if (!mounted) return;
      Navigator.pop(context, switch (status) {
        'launched' => UpdatePromptOutcome.launchedInstaller,
        'permissionNeeded' => UpdatePromptOutcome.installPermissionNeeded,
        _ => UpdatePromptOutcome.installFailed,
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _downloading = false);
      Navigator.pop(context, UpdatePromptOutcome.downloadFailed);
    }
  }

  Future<void> _openReleasePage() async {
    final opened = await launchUrl(
      widget.release.url,
      mode: LaunchMode.externalApplication,
    );
    if (opened && mounted) {
      Navigator.pop(context, UpdatePromptOutcome.openedRelease);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AlertDialog(
      title: Text(l10n.update_availableTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(l10n.update_availableBody(_newVersion, widget.currentVersion)),
          if (_downloading)
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: SizedBox(
                width: 220,
                child: LinearProgressIndicator(
                  value: _progress?.clamp(0.0, 1.0),
                ),
              ),
            ),
        ],
      ),
      actions: [
        if (_canInstall)
          TextButton.icon(
            onPressed: _downloading ? null : _downloadAndInstall,
            icon: _downloading
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: Center(
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                : const Icon(Icons.system_update_alt),
            label: Text(l10n.update_downloadAndInstall),
          ),
        TextButton(
          onPressed: _openReleasePage,
          child: Text(l10n.update_openReleasePage),
        ),
        if (widget.showDismiss)
          TextButton(
            onPressed: () {
              UpdateService.rememberDismissedTag(widget.release.tag);
              Navigator.pop(context);
            },
            child: Text(l10n.update_later),
          ),
      ],
    );
  }
}
