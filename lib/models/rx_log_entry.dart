import 'dart:typed_data';

import '../connector/raw_packet.dart';

/// One saved RX log packet: the raw bytes with the signal the radio measured
/// when it arrived.
class RxLogEntry {
  final DateTime timestamp;
  final Uint8List payload;

  /// Radio signal measured for this packet, when the frame carried it.
  final double snr;
  final int rssi;

  /// Which copy of its packet this is (1 for the first heard on its link),
  /// counting copies no longer kept.
  final int copy;

  /// The link it was heard on ([BleDebugLogService.link]).
  final int link;

  /// The radio's noise floor when it was heard; null without a recent
  /// reading.
  final int? noiseFloorDbm;

  double? get snrDb => snr;
  int? get rssiDbm => rssi;

  RxLogEntry({
    required this.timestamp,
    required this.payload,
    required this.snr,
    required this.rssi,
    this.copy = 1,
    this.link = 0,
    this.noiseFloorDbm,
    String? packetHash,
  }) : _packetHash = packetHash;

  final String? _packetHash;

  /// [RawPacket.hash], or null when the bytes can't be read as a packet.
  late final String? packetHash =
      _packetHash ?? RawPacket.tryParse(payload)?.hash;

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
    'snr': snr,
    'rssi': rssi,
    'copy': copy,
    'link': link,
    if (noiseFloorDbm != null) 'noise_floor': noiseFloorDbm,
    if (packetHash != null) 'packet_hash': packetHash,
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
      snr: (json['snr'] as num?)?.toDouble() ?? 0,
      rssi: (json['rssi'] as num?)?.round() ?? 0,
      copy: (json['copy'] as num?)?.round() ?? 1,
      link: (json['link'] as num?)?.round() ?? 0,
      noiseFloorDbm: (json['noise_floor'] as num?)?.round(),
      packetHash: json['packet_hash'] as String?,
    );
  }
}
