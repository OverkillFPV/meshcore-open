import 'dart:typed_data';

/// One saved RX log packet: the raw bytes with the signal the radio measured
/// when it arrived.
class RxLogEntry {
  final DateTime timestamp;
  final Uint8List payload;

  /// Radio signal measured for this packet, when the frame carried it.
  final double? snrDb;
  final int? rssiDbm;

  RxLogEntry({
    required this.timestamp,
    required this.payload,
    this.snrDb,
    this.rssiDbm,
  });

  String get hexPreview {
    const maxBytes = 64;
    final bytes = payload.length > maxBytes
        ? payload.sublist(0, maxBytes)
        : payload;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
    return payload.length > maxBytes ? '$hex …' : hex;
  }

  Map<String, dynamic> toJson() => {
    'timestamp': timestamp.toIso8601String(),
    'payload': payload,
    'snr': snrDb,
    'rssi': rssiDbm,
  };

  factory RxLogEntry.fromJson(Map<String, dynamic> json) {
    final payload = json['payload'];
    return RxLogEntry(
      timestamp: DateTime.parse(json['timestamp'] as String),
      payload: Uint8List.fromList(
        payload is List
            ? payload.cast<num>().map((b) => b.round()).toList()
            : [],
      ),
      snrDb: (json['snr'] as num?)?.toDouble(),
      rssiDbm: (json['rssi'] as num?)?.round(),
    );
  }
}
