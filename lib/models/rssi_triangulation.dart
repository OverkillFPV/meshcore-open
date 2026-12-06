import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

/// One RSSI observation at a known walking position. RSSI samples are dBm
/// values collected from repeated pings at the same point; the session
/// averages them when the point is captured.
class RssiTestPoint {
  final String id;
  final String label;
  final double latitude;
  final double longitude;

  /// Ping RSSI samples in dBm, newest last. Manual points keep one sample.
  final List<int> rssiSamples;
  final bool manual;
  final DateTime measuredAt;

  RssiTestPoint({
    required this.id,
    required this.label,
    required this.latitude,
    required this.longitude,
    required this.rssiSamples,
    this.manual = false,
    DateTime? measuredAt,
  }) : measuredAt = measuredAt ?? DateTime.now();

  int get sampleCount => rssiSamples.length;

  bool get hasMeasurement => rssiSamples.isNotEmpty;

  double? get avgRssiDbm =>
      hasMeasurement ? rssiSamples.reduce((a, b) => a + b) / sampleCount : null;

  double? get medianRssiDbm {
    if (!hasMeasurement) return null;
    final sorted = [...rssiSamples]..sort();
    final mid = sorted.length ~/ 2;
    return sorted.length.isOdd
        ? sorted[mid].toDouble()
        : (sorted[mid - 1] + sorted[mid]) / 2.0;
  }

  /// Spread of the averaged pings in dB; a large spread means the point is
  /// noisy and the solver down-weights it.
  double? get spreadDb {
    final mean = avgRssiDbm;
    if (mean == null || sampleCount < 2) return 0;
    final variance =
        rssiSamples
            .map((s) => (s - mean) * (s - mean))
            .reduce((a, b) => a + b) /
        sampleCount;
    return math.sqrt(variance);
  }

  LatLng get latLng => LatLng(latitude, longitude);

  Map<String, dynamic> toJson() => {
    'id': id,
    'label': label,
    'lat': latitude,
    'lon': longitude,
    'rssi': rssiSamples,
    'manual': manual,
    'measured_at': measuredAt.toIso8601String(),
  };

  factory RssiTestPoint.fromJson(Map<String, dynamic> json) {
    final samples = (json['rssi'] as List<dynamic>? ?? [])
        .map((s) => (s as num).round())
        .toList();
    return RssiTestPoint(
      id: json['id'] as String,
      label: json['label'] as String? ?? '',
      latitude: (json['lat'] as num).toDouble(),
      longitude: (json['lon'] as num).toDouble(),
      rssiSamples: samples,
      manual: json['manual'] as bool? ?? false,
      measuredAt: DateTime.parse(json['measured_at'] as String),
    );
  }
}

/// A saved triangulation survey: the target being hunted plus the averaged
/// RSSI observations collected while walking.
class RssiTriangulationSession {
  final String id;
  final String targetKeyHex;
  final String targetName;
  final DateTime createdAt;
  DateTime updatedAt;
  final List<RssiTestPoint> points;

  RssiTriangulationSession({
    required this.id,
    required this.targetKeyHex,
    required this.targetName,
    DateTime? createdAt,
    DateTime? updatedAt,
    List<RssiTestPoint>? points,
  }) : createdAt = createdAt ?? DateTime.now(),
       updatedAt = updatedAt ?? DateTime.now(),
       points = points ?? [];

  int get measuredPointCount => points.where((p) => p.hasMeasurement).length;

  Map<String, dynamic> toJson() => {
    'id': id,
    'target_key': targetKeyHex,
    'target_name': targetName,
    'created_at': createdAt.toIso8601String(),
    'updated_at': updatedAt.toIso8601String(),
    'points': points.map((p) => p.toJson()).toList(),
  };

  factory RssiTriangulationSession.fromJson(Map<String, dynamic> json) {
    return RssiTriangulationSession(
      id: json['id'] as String,
      targetKeyHex: json['target_key'] as String? ?? '',
      targetName: json['target_name'] as String? ?? '',
      createdAt: DateTime.parse(json['created_at'] as String),
      updatedAt: DateTime.parse(json['updated_at'] as String),
      points: (json['points'] as List<dynamic>? ?? [])
          .map((p) => RssiTestPoint.fromJson(p as Map<String, dynamic>))
          .toList(),
    );
  }
}
