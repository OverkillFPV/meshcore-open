import 'package:flutter/material.dart';

import '../theme/mesh_theme.dart';

/// Muted monospace clock label for a saved log line, shared by the RX log and
/// the repeater CLI history.
class SavedEntryTimeLabel extends StatelessWidget {
  final DateTime timestamp;

  const SavedEntryTimeLabel({super.key, required this.timestamp});

  @override
  Widget build(BuildContext context) {
    final time = TimeOfDay.fromDateTime(timestamp);
    return Text(
      '${time.hour.toString().padLeft(2, '0')}:'
      '${time.minute.toString().padLeft(2, '0')}',
      style: MeshTheme.mono(
        fontSize: 12,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
  }
}
