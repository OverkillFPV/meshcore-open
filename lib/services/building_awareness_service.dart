import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

/// Injection seam for tests: returns building outline rings (closed polygons
/// of [lat, lon] vertices) covering the given bounds.
typedef BuildingDataSource =
    Future<List<List<LatLng>>> Function(LatLng southWest, LatLng northEast);

/// A building outline with a cached bounding box for cheap point rejection.
class BuildingFootprint {
  final List<LatLng> ring;
  final double minLat;
  final double maxLat;
  final double minLon;
  final double maxLon;

  BuildingFootprint(this.ring)
    : minLat = ring.map((p) => p.latitude).reduce(math.min),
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
    final rings = source != null
        ? await source(southWest, northEast)
        : await _fetchOverpass(southWest, northEast);

    final footprints = <BuildingFootprint>[
      for (final ring in rings)
        if (ring.length >= 4) BuildingFootprint(ring),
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

  Future<List<List<LatLng>>> _fetchOverpass(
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
    final rings = <List<LatLng>>[];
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
      if (ring.length >= 4) rings.add(ring);
    }
    return rings;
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
