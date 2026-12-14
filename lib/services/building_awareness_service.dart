import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

/// Injection seam for tests: returns the building footprints covering the
/// given bounds.
typedef BuildingDataSource =
    Future<List<BuildingFootprint>> Function(
      LatLng southWest,
      LatLng northEast,
    );

/// A building outline with a cached bounding box for cheap point rejection.
///
/// [heightMeters] is the roof height above ground level: taken from the
/// `height` / `building:levels` tags when OpenStreetMap has them, otherwise a
/// mid-range default, because a footprint without height says nothing about
/// whether it blocks a radio path.
class BuildingFootprint {
  static const double defaultHeightMeters = 12.0;
  static const double minHeightMeters = 1.0;
  static const double maxReasonableHeightMeters = 300.0;
  static const double metersPerLevel = 3.0;

  final List<LatLng> ring;
  final double heightMeters;
  final double minLat;
  final double maxLat;
  final double minLon;
  final double maxLon;

  BuildingFootprint(this.ring, {double? heightMeters})
    : heightMeters =
          (heightMeters == null || !heightMeters.isFinite
                  ? defaultHeightMeters
                  : heightMeters)
              .clamp(minHeightMeters, maxReasonableHeightMeters)
              .toDouble(),
      minLat = ring.map((p) => p.latitude).reduce(math.min),
      maxLat = ring.map((p) => p.latitude).reduce(math.max),
      minLon = ring.map((p) => p.longitude).reduce(math.min),
      maxLon = ring.map((p) => p.longitude).reduce(math.max);

  bool contains(LatLng point) {
    if (point.latitude < minLat ||
        point.latitude > maxLat ||
        point.longitude < minLon ||
        point.longitude > maxLon) {
      return false;
    }
    var inside = false;
    for (int i = 0, j = ring.length - 1; i < ring.length; j = i++) {
      final yi = ring[i].latitude, xi = ring[i].longitude;
      final yj = ring[j].latitude, xj = ring[j].longitude;
      if ((yi > point.latitude) != (yj > point.latitude) &&
          point.longitude <
              (xj - xi) * (point.latitude - yi) / (yj - yi) + xi) {
        inside = !inside;
      }
    }
    return inside;
  }
}

/// Building footprints near a search area, fetched from Overpass API.
///
/// The location lab's terrain model explicitly omits clutter and buildings;
/// this service supplies the missing attenuation input: a path crossing
/// building footprints loses extra signal. Results are cached per area.
class BuildingAwarenessService {
  static const String endpoint = 'https://overpass-api.de/api/interpreter';
  static const Duration _cacheTtl = Duration(days: 7);
  static const int _maxFootprints = 1200;
  static const double _sampleStepMeters = 20.0;
  static const int _maxSamplesPerSegment = 160;

  static const Distance _distance = Distance();

  final http.Client _httpClient;
  final bool _ownsHttpClient;
  final BuildingDataSource? _buildingDataSource;
  final Map<String, _CachedBuildings> _cache = {};

  BuildingAwarenessService({
    http.Client? httpClient,
    BuildingDataSource? buildingDataSource,
  }) : _httpClient = httpClient ?? http.Client(),
       _ownsHttpClient = httpClient == null,
       _buildingDataSource = buildingDataSource;

  Future<List<BuildingFootprint>> buildingsIn(
    LatLng southWest,
    LatLng northEast,
  ) async {
    final key =
        '${southWest.latitude.toStringAsFixed(3)},'
        '${southWest.longitude.toStringAsFixed(3)},'
        '${northEast.latitude.toStringAsFixed(3)},'
        '${northEast.longitude.toStringAsFixed(3)}';
    final cached = _cache[key];
    if (cached != null && DateTime.now().isBefore(cached.expiresAt)) {
      return cached.footprints;
    }

    final source = _buildingDataSource;
    final fetched = source != null
        ? await source(southWest, northEast)
        : await _fetchOverpass(southWest, northEast);

    final footprints = <BuildingFootprint>[
      for (final footprint in fetched)
        if (footprint.ring.length >= 4) footprint,
    ];
    footprints.sort((a, b) {
      final da = _distance.as(LengthUnit.Meter, _ringCenter(a), _ringCenter(b));
      return da.compareTo(0);
    });
    final capped = footprints.length > _maxFootprints
        ? footprints.sublist(0, _maxFootprints)
        : footprints;
    _cache[key] = _CachedBuildings(
      footprints: capped,
      expiresAt: DateTime.now().add(_cacheTtl),
    );
    return capped;
  }

  /// Fraction (0..1) of the segment between [a] and [b] that passes inside
  /// building footprints. Sampled every ~20 m.
  double segmentObstructionFraction(
    LatLng a,
    LatLng b,
    List<BuildingFootprint> footprints,
  ) {
    if (footprints.isEmpty) return 0;
    final length = _distance.as(LengthUnit.Meter, a, b);
    if (length < _sampleStepMeters) return 0;
    final samples = math.min(
      _maxSamplesPerSegment,
      math.max(4, (length / _sampleStepMeters).ceil()),
    );
    var inside = 0;
    for (int i = 1; i <= samples; i++) {
      final t = i / (samples + 1);
      final p = LatLng(
        a.latitude + (b.latitude - a.latitude) * t,
        a.longitude + (b.longitude - a.longitude) * t,
      );
      for (final footprint in footprints) {
        if (footprint.contains(p)) {
          inside++;
          break;
        }
      }
    }
    return inside / samples;
  }

  /// Tallest roof height (meters above ground) over [point], 0 when the point
  /// is not inside any footprint.
  static double heightAt(LatLng point, List<BuildingFootprint> footprints) {
    var tallest = 0.0;
    for (final footprint in footprints) {
      if (footprint.heightMeters > tallest && footprint.contains(point)) {
        tallest = footprint.heightMeters;
      }
    }
    return tallest;
  }

  Future<List<BuildingFootprint>> _fetchOverpass(
    LatLng southWest,
    LatLng northEast,
  ) async {
    final query =
        '[out:json][timeout:30];'
        'way["building"]'
        '(${southWest.latitude},${southWest.longitude},'
        '${northEast.latitude},${northEast.longitude});'
        'out geom;';
    final response = await _httpClient.post(
      Uri.parse(endpoint),
      body: {'data': query},
    );
    if (response.statusCode != 200) {
      throw http.ClientException(
        'Overpass request failed (${response.statusCode})',
      );
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) return const [];
    final elements = decoded['elements'];
    if (elements is! List) return const [];
    final footprints = <BuildingFootprint>[];
    for (final element in elements) {
      if (element is! Map<String, dynamic>) continue;
      final geometry = element['geometry'];
      if (geometry is! List) continue;
      final ring = <LatLng>[];
      for (final node in geometry) {
        if (node is! Map<String, dynamic>) continue;
        final lat = node['lat'];
        final lon = node['lon'];
        if (lat is! num || lon is! num) continue;
        ring.add(LatLng(lat.toDouble(), lon.toDouble()));
      }
      if (ring.length < 4) continue;
      footprints.add(
        BuildingFootprint(ring, heightMeters: _taggedHeightMeters(element)),
      );
    }
    return footprints;
  }

  /// Roof height from OSM tags: an explicit `height` wins, otherwise floor
  /// count times a standard floor height. Null when the way says nothing.
  static double? _taggedHeightMeters(Map<String, dynamic> element) {
    final tags = element['tags'];
    if (tags is! Map<String, dynamic>) return null;
    final direct =
        _metricHeight(tags['height']) ??
        _metricHeight(tags['building:height']) ??
        _metricHeight(tags['min_height']);
    if (direct != null) return direct;
    final levels = _number(tags['building:levels']) ?? _number(tags['levels']);
    if (levels == null || levels <= 0) return null;
    return levels * BuildingFootprint.metersPerLevel;
  }

  static double? _metricHeight(Object? value) {
    if (value is num) return value.toDouble();
    if (value is! String) return null;
    final match = RegExp(r'^\s*(-?[0-9]+(?:[.,][0-9]+)?)').firstMatch(value);
    if (match == null) return null;
    final parsed = double.tryParse(match.group(1)!.replaceAll(',', '.'));
    if (parsed == null || parsed <= 0) return null;
    // Feet show up in OSM when the survey source was imperial.
    return value.contains('ft') || value.contains('feet')
        ? parsed * 0.3048
        : parsed;
  }

  static double? _number(Object? value) {
    if (value is num) return value.toDouble();
    if (value is! String) return null;
    return double.tryParse(value.trim());
  }

  static LatLng _ringCenter(BuildingFootprint f) {
    var lat = 0.0, lon = 0.0;
    for (final p in f.ring) {
      lat += p.latitude;
      lon += p.longitude;
    }
    return LatLng(lat / f.ring.length, lon / f.ring.length);
  }

  void dispose() {
    if (_ownsHttpClient) {
      _httpClient.close();
    }
  }
}

class _CachedBuildings {
  final List<BuildingFootprint> footprints;
  final DateTime expiresAt;

  const _CachedBuildings({required this.footprints, required this.expiresAt});
}
