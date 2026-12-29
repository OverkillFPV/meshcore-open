/// One line of a repeater's saved CLI history: a sent command or its reply.
class CliHistoryEntry {
  final bool command;
  final String text;
  final DateTime timestamp;

  /// True for entries restored from storage; the screen time-labels them.
  final bool persisted;

  CliHistoryEntry({
    required this.command,
    required this.text,
    required this.timestamp,
    this.persisted = false,
  });

  Map<String, dynamic> toJson() => {
    'type': command ? 'command' : 'response',
    'text': text,
    'timestamp': timestamp.toIso8601String(),
  };

  factory CliHistoryEntry.fromJson(Map<String, dynamic> json) {
    return CliHistoryEntry(
      command: json['type'] == 'command',
      text: json['text'] as String? ?? '',
      timestamp: DateTime.parse(json['timestamp'] as String),
    );
  }
}
