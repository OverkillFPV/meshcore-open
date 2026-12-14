import 'dart:convert';
import 'dart:async';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import 'building_awareness_service.dart';

typedef ElevationDataSource =
    Future<List<double?>> Function(List<LatLng> points);

class LineOfSightSample {
  final double distanceMeters;

  /// Terrain plus the effective-Earth bulge, without buildings.
  final double groundMeters;

  /// Roof height above ground at this sample, 0 when nothing is built there.
  final double buildingMeters;

  /// [groundMeters] plus [buildingMeters]: the top of the obstacle.
  final double terrainMeters;
  final double lineHeightMeters;
  final double refractedHeightMeters;

  /// 60 % of the first Fresnel radius required at this sample.
  final double fresnelRequiredMeters;
  final double clearanceMeters;

  /// [clearanceMeters] minus [fresnelRequiredMeters]: negative when the beam
  /// clears the ground but not enough of the Fresnel zone.
  final double fresnelClearanceMeters;

  const LineOfSightSample({
    required this.distanceMeters,
    required this.groundMeters,
    required this.buildingMeters,
    required this.terrainMeters,
    required this.lineHeightMeters,
    required this.refractedHeightMeters,
    required this.fresnelRequiredMeters,
    required this.clearanceMeters,
    required this.fresnelClearanceMeters,
  });
}

class LineOfSightObstruction {
  final int sampleIndex;
  final LatLng point;
  final double distanceMeters;
  final double clearanceMeters;
  final double obstructionMeters;
  final double terrainMeters;
  final double lineHeightMeters;
  final double buildingMeters;

  const LineOfSightObstruction({
    required this.sampleIndex,
    required this.point,
    required this.distanceMeters,
    required this.clearanceMeters,
    required this.obstructionMeters,
    required this.terrainMeters,
    required this.lineHeightMeters,
    this.buildingMeters = 0,
  });
}

class LineOfSightResult {
  final bool hasData;
  final bool isClear;

  /// True when every sample clears 60 % of the first Fresnel zone, the
  /// usual requirement for a usable radio path.
  final bool meetsFresnel;

  /// Smallest `clearance - 60 % Fresnel radius` along the path.
  final double minFresnelClearanceMeters;
  final double totalDistanceMeters;
  final double maxObstructionMeters;
  final double? firstObstructionDistanceMeters;
  final List<LineOfSightSample> samples;
  final List<LineOfSightObstruction> obstructions;
  final String? errorMessage;
  final double usedKFactor;
  final double? frequencyMHz;

  const LineOfSightResult({
    required this.hasData,
    required this.isClear,
    required this.meetsFresnel,
    required this.minFresnelClearanceMeters,
    required this.totalDistanceMeters,
    required this.maxObstructionMeters,
    required this.firstObstructionDistanceMeters,
    required this.samples,
    required this.obstructions,
    required this.usedKFactor,
    this.frequencyMHz,
    this.errorMessage,
  });

  const LineOfSightResult.error({
    required this.totalDistanceMeters,
    required this.errorMessage,
    this.usedKFactor = 4.0 / 3.0,
    this.frequencyMHz,
  }) : hasData = false,
       isClear = false,
       meetsFresnel = false,
       minFresnelClearanceMeters = 0,
       maxObstructionMeters = 0,
       firstObstructionDistanceMeters = null,
       samples = const [],
       obstructions = const [];
}

class LineOfSightPathSegment {
  final int index;
  final LatLng start;
  final LatLng end;
  final LineOfSightResult result;

  const LineOfSightPathSegment({
    required this.index,
    required this.start,
    required this.end,
    required this.result,
  });
}

class LineOfSightPathResult {
  final List<LineOfSightPathSegment> segments;
  final int clearSegments;
  final int blockedSegments;
  final int unknownSegments;

  const LineOfSightPathResult({
    required this.segments,
    required this.clearSegments,
    required this.blockedSegments,
    required this.unknownSegments,
  });
}

class LineOfSightService {
  static const String errorElevationUnavailable =
      'los_error_elevation_unavailable';
  static const String errorInvalidInput = 'los_error_invalid_input';

  static const double _earthRadiusMeters = 6371000.0;
  static const double _speedOfLightMetersPerSecond = 299792458.0;

  /// Fraction of the first Fresnel zone that must stay clear for a usable
  /// radio path (the standard 60 %).
  static const double fresnelClearanceFraction = 0.6;
  static const double _targetSampleSpacingMeters = 100.0;
  static const int _minSampleCount = 21;
  static const int _maxSampleCount = 301;
  static const Distance _distance = Distance();
  static const Duration _cacheTtl = Duration(hours: 24);
  static const int _maxFetchAttempts = 4; // initial try + 3 retries
  static const int _maxPointsPerElevationRequest = 100;
  static const int _maxConcurrentElevationRequests = 8;
  static const Duration _initialBackoff = Duration(milliseconds: 300);
  static const double _baselineFrequencyMHz = 915.0;
  static const double _baselineKFactor = 4.0 / 3.0;

  static double get baselineFrequencyMHz => _baselineFrequencyMHz;
  static double get baselineKFactor => _baselineKFactor;

  final http.Client _httpClient;
  final bool _ownsHttpClient;
  final ElevationDataSource? _elevationDataSource;
  final Map<String, _CachedElevation> _elevationCache = {};

  LineOfSightService({
    http.Client? httpClient,
    ElevationDataSource? elevationDataSource,
  }) : _httpClient = httpClient ?? http.Client(),
       _ownsHttpClient = httpClient == null,
       _elevationDataSource = elevationDataSource;

  Future<LineOfSightPathResult> analyzePath(
    List<LatLng> points, {
    double startAntennaHeightMeters = 1.5,
    double endAntennaHeightMeters = 1.5,
    double? frequencyMHz,
    double obstructionToleranceMeters = 0.0,
    List<BuildingFootprint>? buildings,
  }) async {
    if (points.length < 2) {
      return const LineOfSightPathResult(
        segments: [],
        clearSegments: 0,
        blockedSegments: 0,
        unknownSegments: 0,
      );
    }

    final segments = <LineOfSightPathSegment>[];
    var clearSegments = 0;
    var blockedSegments = 0;
    var unknownSegments = 0;

    final kFactor = kFactorForFrequency(frequencyMHz);
    for (int i = 0; i < points.length - 1; i++) {
      final result = await analyzeLink(
        points[i],
        points[i + 1],
        startAntennaHeightMeters: startAntennaHeightMeters,
        endAntennaHeightMeters: endAntennaHeightMeters,
        kFactor: kFactor,
        frequencyMHz: frequencyMHz,
        obstructionToleranceMeters: obstructionToleranceMeters,
        buildings: buildings,
      );

      segments.add(
        LineOfSightPathSegment(
          index: i,
          start: points[i],
          end: points[i + 1],
          result: result,
        ),
      );

      if (!result.hasData) {
        unknownSegments++;
      } else if (result.isClear) {
        clearSegments++;
      } else {
        blockedSegments++;
      }
    }

    return LineOfSightPathResult(
      segments: segments,
      clearSegments: clearSegments,
      blockedSegments: blockedSegments,
      unknownSegments: unknownSegments,
    );
  }

  Future<LineOfSightResult> analyzeLink(
    LatLng start,
    LatLng end, {
    double startAntennaHeightMeters = 1.5,
    double endAntennaHeightMeters = 1.5,
    required double kFactor,
    double? frequencyMHz,
    double obstructionToleranceMeters = 0.0,
    List<BuildingFootprint>? buildings,
  }) async {
    final totalDistanceMeters = _distance.as(LengthUnit.Meter, start, end);
    if (totalDistanceMeters <= 1) {
      return LineOfSightResult(
        hasData: true,
        isClear: true,
        meetsFresnel: true,
        minFresnelClearanceMeters: 0,
        totalDistanceMeters: totalDistanceMeters,
        maxObstructionMeters: 0,
        firstObstructionDistanceMeters: null,
        samples: const [],
        obstructions: const [],
        usedKFactor: kFactor,
        frequencyMHz: frequencyMHz,
      );
    }

    final samplePoints = _buildSamplePoints(start, end, totalDistanceMeters);
    final elevations = await fetchElevations(samplePoints);

    if (elevations.any((e) => e == null)) {
      return LineOfSightResult.error(
        totalDistanceMeters: totalDistanceMeters,
        errorMessage: errorElevationUnavailable,
        usedKFactor: kFactor,
        frequencyMHz: frequencyMHz,
      );
    }

    return computeFromElevations(
      points: samplePoints,
      elevations: elevations.cast<double>(),
      startAntennaHeightMeters: startAntennaHeightMeters,
      endAntennaHeightMeters: endAntennaHeightMeters,
      kFactor: kFactor,
      frequencyMHz: frequencyMHz,
      obstructionToleranceMeters: obstructionToleranceMeters,
      obstructionHeightsMeters: buildings == null || buildings.isEmpty
          ? null
          : [
              for (final point in samplePoints)
                BuildingAwarenessService.heightAt(point, buildings),
            ],
    );
  }

  static LineOfSightResult computeFromElevations({
    required List<LatLng> points,
    required List<double> elevations,
    double startAntennaHeightMeters = 1.5,
    double endAntennaHeightMeters = 1.5,
    required double kFactor,
    double? frequencyMHz,
    double obstructionToleranceMeters = 0.0,
    List<double>? obstructionHeightsMeters,
  }) {
    if (points.length < 2 ||
        elevations.length != points.length ||
        (obstructionHeightsMeters != null &&
            obstructionHeightsMeters.length != points.length)) {
      return LineOfSightResult.error(
        totalDistanceMeters: 0,
        errorMessage: errorInvalidInput,
        usedKFactor: kFactor,
        frequencyMHz: frequencyMHz,
      );
    }

    final totalDistanceMeters = _distance.as(
      LengthUnit.Meter,
      points.first,
      points.last,
    );
    final effectiveEarthRadius = _earthRadiusMeters * kFactor;
    final startLineHeight = elevations.first + startAntennaHeightMeters;
    final endLineHeight = elevations.last + endAntennaHeightMeters;
    final wavelengthMeters =
        _speedOfLightMetersPerSecond /
        ((frequencyMHz ?? _baselineFrequencyMHz) * 1e6);

    var maxObstructionMeters = 0.0;
    double? firstObstructionDistanceMeters;
    final samples = <LineOfSightSample>[];
    final obstructions = <LineOfSightObstruction>[];
    var isClear = true;
    var meetsFresnel = true;
    var minFresnelClearanceMeters = double.infinity;
    LineOfSightObstruction? clusterWorstObstruction;

    for (int i = 0; i < points.length; i++) {
      final fraction = points.length == 1 ? 0.0 : i / (points.length - 1);
      final distanceFromStart = totalDistanceMeters * fraction;
      final lineHeight =
          startLineHeight + (endLineHeight - startLineHeight) * fraction;

      final earthBulge =
          (distanceFromStart * (totalDistanceMeters - distanceFromStart)) /
          (2 * effectiveEarthRadius);
      final groundHeight = elevations[i] + earthBulge;
      final buildingHeight = obstructionHeightsMeters?[i] ?? 0.0;
      final terrainHeight = groundHeight + buildingHeight;
      final clearance = lineHeight - terrainHeight;
      final unrefBulge =
          (distanceFromStart * (totalDistanceMeters - distanceFromStart)) /
          (2 * _earthRadiusMeters);
      final refractedHeight = lineHeight + (unrefBulge - earthBulge);
      final fresnelRequired =
          fresnelClearanceFraction *
          math.sqrt(
            wavelengthMeters *
                distanceFromStart *
                (totalDistanceMeters - distanceFromStart) /
                totalDistanceMeters,
          );
      final fresnelClearance = clearance - fresnelRequired;
      if (fresnelClearance < minFresnelClearanceMeters) {
        minFresnelClearanceMeters = fresnelClearance;
      }
      if (fresnelClearance < 0) meetsFresnel = false;

      if (clearance < -obstructionToleranceMeters) {
        isClear = false;
        final obstruction = -clearance;
        if (obstruction > maxObstructionMeters) {
          maxObstructionMeters = obstruction;
        }
        firstObstructionDistanceMeters ??= distanceFromStart;
        final candidate = LineOfSightObstruction(
          sampleIndex: i,
          point: points[i],
          distanceMeters: distanceFromStart,
          clearanceMeters: clearance,
          obstructionMeters: obstruction,
          terrainMeters: terrainHeight,
          lineHeightMeters: lineHeight,
          buildingMeters: buildingHeight,
        );
        if (clusterWorstObstruction == null ||
            candidate.obstructionMeters >
                clusterWorstObstruction.obstructionMeters) {
          clusterWorstObstruction = candidate;
        }
      } else if (clusterWorstObstruction != null) {
        obstructions.add(clusterWorstObstruction);
        clusterWorstObstruction = null;
      }

      samples.add(
        LineOfSightSample(
          distanceMeters: distanceFromStart,
          groundMeters: groundHeight,
          buildingMeters: buildingHeight,
          terrainMeters: terrainHeight,
          lineHeightMeters: lineHeight,
          refractedHeightMeters: refractedHeight,
          fresnelRequiredMeters: fresnelRequired,
          clearanceMeters: clearance,
          fresnelClearanceMeters: fresnelClearance,
        ),
      );
    }
    if (clusterWorstObstruction != null) {
      obstructions.add(clusterWorstObstruction);
    }

    return LineOfSightResult(
      hasData: true,
      isClear: isClear,
      meetsFresnel: meetsFresnel,
      minFresnelClearanceMeters: minFresnelClearanceMeters.isFinite
          ? minFresnelClearanceMeters
          : 0,
      totalDistanceMeters: totalDistanceMeters,
      maxObstructionMeters: maxObstructionMeters,
      firstObstructionDistanceMeters: firstObstructionDistanceMeters,
      samples: samples,
      obstructions: obstructions,
      usedKFactor: kFactor,
      frequencyMHz: frequencyMHz,
    );
  }

  static double kFactorForFrequency(double? frequencyMHz) {
    if (frequencyMHz == null) return _baselineKFactor;
    final delta =
        (frequencyMHz - _baselineFrequencyMHz) / _baselineFrequencyMHz;
    final adjustment = delta * 0.15;
    final scaled = _baselineKFactor * (1 + adjustment);
    return scaled.clamp(1.1, 1.6).toDouble();
  }

  List<LatLng> _buildSamplePoints(
    LatLng start,
    LatLng end,
    double distanceMeters,
  ) {
    // ~100 m spacing: DEM cells are ~30 m and a narrow ridge is easy to miss
    // when samples are hundreds of metres apart.
    final sampleCount =
        (distanceMeters / _targetSampleSpacingMeters).ceil() + 1;
    final count = sampleCount.clamp(_minSampleCount, _maxSampleCount);
    final bearing = _distance.bearing(start, end);

    final points = <LatLng>[];
    for (int i = 0; i < count; i++) {
      final t = i / (count - 1);
      // Great-circle stepping keeps samples on the track: a linear lat/lon
      // blend drifts off it, and distances are fractions of the geodesic.
      if (t <= 0) {
        points.add(start);
      } else if (t >= 1) {
        points.add(end);
      } else {
        points.add(_distance.offset(start, distanceMeters * t, bearing));
      }
    }
    return points;
  }

  /// Fetches elevations for [points], serving cache hits (24 h TTL) and
  /// requesting the rest in chunks of at most [_maxPointsPerElevationRequest]
  /// because the upstream API rejects larger batches.
  Future<List<double?>> fetchElevations(List<LatLng> points) async {
    final dataSource = _elevationDataSource;
    if (dataSource != null) {
      return dataSource(points);
    }

    final uncached = <int, LatLng>{};
    final values = List<double?>.filled(points.length, null);
    for (int i = 0; i < points.length; i++) {
      final key = _cacheKey(points[i]);
      final cached = _readCachedValue(key);
      if (cached != null) {
        values[i] = cached;
      } else {
        uncached[i] = points[i];
      }
    }

    if (uncached.isEmpty) return values;

    final indices = uncached.keys.toList();
    final chunks = <Map<int, LatLng>>[];
    for (
      int start = 0;
      start < indices.length;
      start += _maxPointsPerElevationRequest
    ) {
      final end = math.min(
        start + _maxPointsPerElevationRequest,
        indices.length,
      );
      chunks.add({
        for (final i in indices.sublist(start, end)) i: uncached[i]!,
      });
    }
    // Run chunks in parallel batches; sequential requests make a coverage
    // run take tens of seconds on a phone.
    for (
      int start = 0;
      start < chunks.length;
      start += _maxConcurrentElevationRequests
    ) {
      final end = math.min(
        start + _maxConcurrentElevationRequests,
        chunks.length,
      );
      await Future.wait([
        for (final chunk in chunks.sublist(start, end))
          _fetchElevationChunk(chunk, points, values),
      ]);
    }
    return values;
  }

  Future<void> _fetchElevationChunk(
    Map<int, LatLng> uncached,
    List<LatLng> points,
    List<double?> values,
  ) async {
    final latCsv = uncached.values
        .map((p) => p.latitude.toStringAsFixed(6))
        .join(',');
    final lonCsv = uncached.values
        .map((p) => p.longitude.toStringAsFixed(6))
        .join(',');

    final uri = Uri.parse(
      'https://api.open-meteo.com/v1/elevation?latitude=$latCsv&longitude=$lonCsv',
    );

    final response = await _getWithBackoff(uri);
    if (response.statusCode != 200) {
      return;
    }

    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      return;
    }
    final elevations = decoded['elevation'];
    if (elevations is! List) {
      return;
    }

    final indices = uncached.keys.toList();
    for (int i = 0; i < math.min(indices.length, elevations.length); i++) {
      final value = elevations[i];
      if (value is! num) continue;
      final index = indices[i];
      final elevation = value.toDouble();
      values[index] = elevation;
      _elevationCache[_cacheKey(points[index])] = _CachedElevation(
        value: elevation,
        expiresAt: DateTime.now().add(_cacheTtl),
      );
    }
  }

  Future<http.Response> _getWithBackoff(Uri uri) async {
    var attempt = 0;
    Duration backoff = _initialBackoff;

    while (true) {
      attempt++;
      try {
        final response = await _httpClient.get(uri);
        if (!_shouldRetryStatus(response.statusCode) ||
            attempt >= _maxFetchAttempts) {
          return response;
        }
      } catch (_) {
        if (attempt >= _maxFetchAttempts) rethrow;
      }

      await Future.delayed(backoff);
      backoff *= 2;
    }
  }

  bool _shouldRetryStatus(int statusCode) {
    return statusCode == 429 || statusCode >= 500;
  }

  double? _readCachedValue(String key) {
    final cached = _elevationCache[key];
    if (cached == null) return null;
    if (DateTime.now().isAfter(cached.expiresAt)) {
      _elevationCache.remove(key);
      return null;
    }
    return cached.value;
  }

  String _cacheKey(LatLng point) {
    return '${point.latitude.toStringAsFixed(5)},${point.longitude.toStringAsFixed(5)}';
  }

  void dispose() {
    if (_ownsHttpClient) {
      _httpClient.close();
    }
  }
}

class _CachedElevation {
  final double value;
  final DateTime expiresAt;

  const _CachedElevation({required this.value, required this.expiresAt});
}
