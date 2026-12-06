import 'dart:async';
import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

import '../models/rssi_triangulation.dart';
import 'building_awareness_service.dart';
import 'line_of_sight_service.dart';

/// Radio assumptions for the RSSI likelihood grid. Defaults follow the
/// location lab: 915 MHz, 22 dBm repeater TX, 5 m antennas, 4/3 Earth.
class TriangulationSettings {
  final double frequencyMHz;
  final double txPowerDbm;
  final double sigmaDb;
  final double antennaHeightMeters;
  final bool useTerrain;
  final bool useBuildings;
  final double terrainResolutionMeters;
  final double pathStepMeters;
  final double buildingLossPerMeterDb;

  const TriangulationSettings({
    this.frequencyMHz = 915.0,
    this.txPowerDbm = 22.0,
    this.sigmaDb = 6.0,
    this.antennaHeightMeters = 5.0,
    this.useTerrain = true,
    this.useBuildings = true,
    this.terrainResolutionMeters = 25.0,
    this.pathStepMeters = 40.0,
    this.buildingLossPerMeterDb = 0.4,
  });
}

/// A ranked credible region outline: rank 1 = 50% mass core (yellow),
/// rank 2 = 90% mass area (blue). Summaries of likelihood overlap, not
/// calibrated probability bounds (same wording as the location lab).
class TriangulationRegion {
  final int rank;
  final List<LatLng> outline;
  final double massFraction;
  final double areaKm2;

  const TriangulationRegion({
    required this.rank,
    required this.outline,
    required this.massFraction,
    required this.areaKm2,
  });
}

/// Axis-aligned grid bounds in degrees.
class TriangulationGridBounds {
  final double south;
  final double west;
  final double north;
  final double east;

  const TriangulationGridBounds({
    required this.south,
    required this.west,
    required this.north,
    required this.east,
  });
}

class TriangulationResult {
  final LatLng? peak;
  final double peakLogLikelihood;
  final TriangulationGridBounds bounds;
  final int gridSize;
  final List<double> logLikelihood;
  final List<TriangulationRegion> regions;
  final double validFraction;
  final double peakConcentration;
  final int measuredPointCount;
  final bool usedTerrain;
  final bool usedBuildings;
  final int buildingFootprintCount;

  const TriangulationResult({
    required this.peak,
    required this.peakLogLikelihood,
    required this.bounds,
    required this.gridSize,
    required this.logLikelihood,
    required this.regions,
    required this.validFraction,
    required this.peakConcentration,
    required this.measuredPointCount,
    required this.usedTerrain,
    required this.usedBuildings,
    required this.buildingFootprintCount,
  });
}

/// RSSI triangulation by likelihood grid, following the location lab's
/// terrain-diffraction coverage model.
///
/// Each saved test point carries averaged ping RSSI from the target. For
/// every candidate target position the service predicts the RSSI that point
/// would measure, using free-space loss + Bullington terrain diffraction
/// (4/3 effective Earth) + building-clutter attenuation, and scores the
/// cell by the Gaussian-in-dB likelihood of all measurements. The peak and
/// 50%/90% mass regions are returned as map overlays.
class RssiTriangulationService {
  static const double earthRadiusMeters = 6371000.0;
  static const double kFactor = 4.0 / 3.0;
  static const double speedOfLight = 299792458.0;
  static const double maxBuildingLossDb = 60.0;
  static const int maxRasterCells = 240;

  static const Distance _distance = Distance();

  final LineOfSightService _lineOfSight;
  final BuildingAwarenessService? _buildings;

  RssiTriangulationService({
    LineOfSightService? lineOfSight,
    BuildingAwarenessService? buildingService,
  }) : _lineOfSight = lineOfSight ?? LineOfSightService(),
       _buildings = buildingService;

  /// Free-space RSSI at [distanceMeters] for the calibrated transmitter.
  static double freeSpaceRssiDbm({
    required double distanceMeters,
    required double txPowerDbm,
    required double frequencyMHz,
  }) {
    return txPowerDbm -
        fsplDb(distanceMeters, speedOfLight / (frequencyMHz * 1e6));
  }

  /// Free-space distance for an RSSI reading, used for the context circles.
  static double freeSpaceDistanceMeters({
    required double rssiDbm,
    required double txPowerDbm,
    required double frequencyMHz,
    double exponent = 2.7,
  }) {
    final wavelength = speedOfLight / (frequencyMHz * 1e6);
    final referenceLoss = fsplDb(1.0, wavelength);
    final meters = math
        .pow(10.0, (txPowerDbm - referenceLoss - rssiDbm) / (10.0 * exponent))
        .toDouble();
    return meters.clamp(1.0, 1000000.0).toDouble();
  }

  static double fsplDb(double distanceMeters, double wavelengthMeters) {
    if (distanceMeters <= 0) return 0;
    return 20.0 *
        math.log(4.0 * math.pi * distanceMeters / wavelengthMeters) /
        math.ln10;
  }

  /// Bullington diffraction loss (ITU-R P.1812 §4.3.1, terrain-only,
  /// expanded form), ported from the location lab kernel. [terrainMeters]
  /// are intermediate path samples AMSL; endpoints excluded. Distances and
  /// wavelengths in the kernel's km/m units.
  static double bullingtonDiffractionDb({
    required List<double> terrainMeters,
    required List<double> fractions,
    required double distanceMeters,
    required double txAntennaMeters,
    required double rxAntennaMeters,
    required double wavelengthMeters,
  }) {
    if (terrainMeters.isEmpty || distanceMeters <= 0) return 0;
    final d = distanceMeters / 1000.0;
    final ce = 1.0 / (kFactor * earthRadiusMeters / 1000.0);

    var sTim = double.negativeInfinity;
    var sRim = double.negativeInfinity;
    var vMax = double.negativeInfinity;

    for (int i = 0; i < terrainMeters.length; i++) {
      final t = fractions[i];
      final di = d * t;
      final dr = d - di;
      if (di <= 0 || dr <= 0) continue;
      final curve = 500.0 * ce * di * dr;
      final g = terrainMeters[i] + curve;
      final sTimSample = (g - txAntennaMeters) / di;
      if (sTimSample > sTim) sTim = sTimSample;
      final sRimSample = (g - rxAntennaMeters) / dr;
      if (sRimSample > sRim) sRim = sRimSample;
      final losHeight = (txAntennaMeters * (d - di) + rxAntennaMeters * di) / d;
      final v =
          (g - losHeight) * math.sqrt(0.002 * d / (wavelengthMeters * di * dr));
      if (v > vMax) vMax = v;
    }

    final sTr = (rxAntennaMeters - txAntennaMeters) / d;
    final double luc;
    if (sTim < sTr) {
      luc = knifeEdgeDb(vMax);
    } else {
      if (!sTim.isFinite || !sRim.isFinite) return 0;
      final denom = sTim + sRim;
      if (denom <= 0) return 0;
      final eps = math.max(1e-6, d * 1e-6);
      final dbp = ((rxAntennaMeters - txAntennaMeters + sRim * d) / denom)
          .clamp(eps, d - eps);
      final hBull = txAntennaMeters + sTim * dbp;
      final hLos = (txAntennaMeters * (d - dbp) + rxAntennaMeters * dbp) / d;
      final vb =
          (hBull - hLos) *
          math.sqrt(0.002 * d / (wavelengthMeters * dbp * (d - dbp)));
      luc = knifeEdgeDb(vb);
    }

    return luc + (1.0 - math.exp(-luc / 6.0)) * (10.0 + 0.02 * d);
  }

  static double knifeEdgeDb(double v) {
    if (!v.isFinite || v <= -0.78) return 0;
    return 6.9 +
        20.0 *
            math.log(math.sqrt((v - 0.1) * (v - 0.1) + 1.0) + v - 0.1) /
            math.ln10;
  }

  Future<TriangulationResult> solve({
    required List<RssiTestPoint> points,
    required LatLng center,
    required double halfWidthMeters,
    required int gridSize,
    required TriangulationSettings settings,
  }) async {
    final measured = points.where((p) => p.hasMeasurement).toList();
    final bounds = _gridBounds(center, halfWidthMeters);
    if (measured.isEmpty) {
      return TriangulationResult(
        peak: null,
        peakLogLikelihood: double.nan,
        bounds: bounds,
        gridSize: gridSize,
        logLikelihood: const [],
        regions: const [],
        validFraction: 0,
        peakConcentration: 0,
        measuredPointCount: 0,
        usedTerrain: false,
        usedBuildings: false,
        buildingFootprintCount: 0,
      );
    }

    final margin = math.min(
      halfWidthMeters * 0.5 + 1000.0,
      halfWidthMeters + 2000.0,
    );
    final raster = settings.useTerrain
        ? await _fetchRaster(bounds, margin, settings.terrainResolutionMeters)
        : null;
    final footprints = settings.useBuildings && _buildings != null
        ? await _buildings.buildingsIn(
            LatLng(
              bounds.south - margin / 111320.0,
              bounds.west -
                  margin /
                      (111320.0 * math.cos(center.latitude * math.pi / 180)),
            ),
            LatLng(
              bounds.north + margin / 111320.0,
              bounds.east +
                  margin /
                      (111320.0 * math.cos(center.latitude * math.pi / 180)),
            ),
          )
        : const <BuildingFootprint>[];

    final wavelength = speedOfLight / (settings.frequencyMHz * 1e6);
    final stepMeters = 2 * halfWidthMeters / gridSize;
    final logLikelihood = List<double>.filled(gridSize * gridSize, double.nan);

    double? sampleElevation(double lat, double lon) {
      if (raster == null) return 0;
      final fx = (lon - raster.west) / raster.dLon;
      final fy = (lat - raster.south) / raster.dLat;
      if (fx < 0 || fy < 0 || fx > raster.cols - 1 || fy > raster.rows - 1) {
        return null;
      }
      final x0 = fx.floor(), y0 = fy.floor();
      final x1 = math.min(x0 + 1, raster.cols - 1);
      final y1 = math.min(y0 + 1, raster.rows - 1);
      final tx = fx - x0, ty = fy - y0;
      final a = raster.values[y0][x0], b = raster.values[y0][x1];
      final c = raster.values[y1][x0], d = raster.values[y1][x1];
      if (a == null || b == null || c == null || d == null) return null;
      return (a * (1 - tx) + b * tx) * (1 - ty) + (c * (1 - tx) + d * tx) * ty;
    }

    final receiverElevations = <double?>[];
    for (final p in measured) {
      receiverElevations.add(sampleElevation(p.latitude, p.longitude));
    }

    for (int row = 0; row < gridSize; row++) {
      final lat =
          bounds.north - (row + 0.5) * (bounds.north - bounds.south) / gridSize;
      for (int col = 0; col < gridSize; col++) {
        final lon =
            bounds.west + (col + 0.5) * (bounds.east - bounds.west) / gridSize;
        final cellPoint = LatLng(lat, lon);
        final txElev = sampleElevation(lat, lon);
        var logLik = 0.0;
        var complete = true;
        for (int m = 0; m < measured.length; m++) {
          final testPoint = measured[m];
          final rxElev = receiverElevations[m];
          final distance = _distance.as(
            LengthUnit.Meter,
            cellPoint,
            testPoint.latLng,
          );
          if (distance < stepMeters) {
            logLik -=
                0.5 *
                math.pow(
                  (testPoint.avgRssiDbm! -
                          freeSpaceRssiDbm(
                            distanceMeters: 50,
                            txPowerDbm: settings.txPowerDbm,
                            frequencyMHz: settings.frequencyMHz,
                          )) /
                      math.max(settings.sigmaDb, 1),
                  2,
                );
            continue;
          }
          double loss;
          if (settings.useTerrain) {
            if (txElev == null || rxElev == null) {
              complete = false;
              break;
            }
            final samples = math.min(
              64,
              math.max(3, (distance / settings.pathStepMeters).ceil() + 1),
            );
            final terrain = <double>[];
            final fractions = <double>[];
            for (int i = 1; i < samples; i++) {
              final t = i / samples;
              final e = sampleElevation(
                lat + (testPoint.latitude - lat) * t,
                lon + (testPoint.longitude - lon) * t,
              );
              if (e == null) {
                complete = false;
                break;
              }
              terrain.add(e);
              fractions.add(t);
            }
            if (!complete) break;
            final diffraction = bullingtonDiffractionDb(
              terrainMeters: terrain,
              fractions: fractions,
              distanceMeters: distance,
              txAntennaMeters: txElev + settings.antennaHeightMeters,
              rxAntennaMeters: rxElev + settings.antennaHeightMeters,
              wavelengthMeters: wavelength,
            );
            loss = fsplDb(distance, wavelength) + diffraction;
          } else {
            loss = fsplDb(distance, wavelength);
          }
          if (settings.useBuildings && footprints.isNotEmpty) {
            final fraction = _buildings!.segmentObstructionFraction(
              cellPoint,
              testPoint.latLng,
              footprints,
            );
            loss += math.min(
              maxBuildingLossDb,
              fraction * distance * settings.buildingLossPerMeterDb,
            );
          }
          final predicted = settings.txPowerDbm - loss;
          final measuredRssi = testPoint.avgRssiDbm!;
          final spread = testPoint.spreadDb ?? 0;
          final sigma = math.max(settings.sigmaDb, 1) + spread * 0.5;
          logLik -= 0.5 * math.pow((measuredRssi - predicted) / sigma, 2);
        }
        if (!complete) continue;
        logLikelihood[row * gridSize + col] = logLik;
      }
    }

    final regions = <TriangulationRegion>[];
    LatLng? peak;
    var peakLog = double.negativeInfinity;
    var validCount = 0;
    for (int i = 0; i < logLikelihood.length; i++) {
      if (logLikelihood[i].isFinite) validCount++;
      if (logLikelihood[i] > peakLog) {
        peakLog = logLikelihood[i];
        peak = _cellCenter(i, gridSize, bounds);
      }
    }

    double concentration = 0;
    if (validCount > 0 && peak != null) {
      final mass = List<double>.filled(gridSize * gridSize, 0);
      for (int i = 0; i < logLikelihood.length; i++) {
        if (logLikelihood[i].isFinite) {
          mass[i] = math.exp(logLikelihood[i] - peakLog);
        }
      }
      final totalMass = mass.reduce((a, b) => a + b);
      if (totalMass > 0) {
        for (final (rank, share) in const [(2, 0.9), (1, 0.5)]) {
          final selected = _topMassCells(mass, share);
          final outline = _regionOutline(selected, gridSize, bounds);
          final areaKm2 =
              selected.length *
              stepMeters *
              stepMeters *
              math.pow(math.cos(center.latitude * math.pi / 180), 2) /
              1e6;
          final selectedMass = selected
              .map((i) => mass[i])
              .fold(0.0, (a, b) => a + b);
          regions.add(
            TriangulationRegion(
              rank: rank,
              outline: outline,
              massFraction: selectedMass / totalMass,
              areaKm2: areaKm2,
            ),
          );
          if (rank == 1) concentration = selectedMass / totalMass;
        }
      }
    }

    return TriangulationResult(
      peak: peak,
      peakLogLikelihood: peakLog.isFinite ? peakLog : double.nan,
      bounds: bounds,
      gridSize: gridSize,
      logLikelihood: logLikelihood,
      regions: regions,
      validFraction: validCount / logLikelihood.length,
      peakConcentration: concentration,
      measuredPointCount: measured.length,
      usedTerrain: settings.useTerrain,
      usedBuildings: settings.useBuildings && footprints.isNotEmpty,
      buildingFootprintCount: footprints.length,
    );
  }

  static List<int> _topMassCells(List<double> mass, double share) {
    final total = mass.reduce((a, b) => a + b);
    if (total <= 0) return const [];
    final indices = List<int>.generate(mass.length, (i) => i)
      ..sort((a, b) => mass[b].compareTo(mass[a]));
    var cumulative = 0.0;
    double? threshold;
    for (final i in indices) {
      cumulative += mass[i];
      threshold = mass[i];
      if (cumulative / total >= share) break;
    }
    // Include equal-mass ties at the threshold so a flat likelihood does not
    // look concentrated in one corner of the grid.
    final selected = <int>[];
    for (final i in indices) {
      if (mass[i] > (threshold ?? 0) ||
          (mass[i] - (threshold ?? 0)).abs() < 1e-12) {
        selected.add(i);
      }
    }
    return selected;
  }

  static List<LatLng> _regionOutline(
    List<int> cells,
    int gridSize,
    TriangulationGridBounds bounds,
  ) {
    if (cells.isEmpty) return const [];
    final cellSet = cells.toSet();
    final latSpan = (bounds.north - bounds.south) / gridSize;
    final lonSpan = (bounds.east - bounds.west) / gridSize;
    final edges = <List<LatLng>>[];
    for (final idx in cellSet) {
      final row = idx ~/ gridSize, col = idx % gridSize;
      final top = bounds.north - row * latSpan;
      final bottom = top - latSpan;
      final left = bounds.west + col * lonSpan;
      final right = left + lonSpan;
      void addEdge(int r, int c, LatLng a, LatLng b) {
        if (!cellSet.contains(r * gridSize + c)) edges.add([a, b]);
      }

      addEdge(row - 1, col, LatLng(top, left), LatLng(top, right));
      addEdge(row + 1, col, LatLng(bottom, left), LatLng(bottom, right));
      addEdge(row, col - 1, LatLng(top, left), LatLng(bottom, left));
      addEdge(row, col + 1, LatLng(top, right), LatLng(bottom, right));
    }
    return _mergeRings(edges);
  }

  /// Merge boundary segments into closed rings by joining shared endpoints.
  static List<LatLng> _mergeRings(List<List<LatLng>> edges) {
    if (edges.isEmpty) return const [];
    final adjacency = <String, List<int>>{};
    for (int i = 0; i < edges.length; i++) {
      for (final endpoint in edges[i]) {
        final key = _pointKey(endpoint);
        adjacency.putIfAbsent(key, () => []).add(i);
      }
    }
    final used = List<bool>.filled(edges.length, false);
    final rings = <List<LatLng>>[];
    for (int start = 0; start < edges.length; start++) {
      if (used[start]) continue;
      final ring = <LatLng>[...edges[start]];
      used[start] = true;
      var guard = 0;
      while (guard++ < edges.length + 2) {
        final tailKey = _pointKey(ring.last);
        var advanced = false;
        for (final edgeIndex in adjacency[tailKey] ?? const <int>[]) {
          if (used[edgeIndex]) continue;
          used[edgeIndex] = true;
          final edge = edges[edgeIndex];
          final next = _pointKey(edge.first) == tailKey ? edge[1] : edge[0];
          if (_pointKey(next) == _pointKey(ring.first)) {
            ring.add(next);
            advanced = true;
            break;
          }
          ring.add(next);
          advanced = true;
          break;
        }
        if (!advanced) break;
        if (_pointKey(ring.last) == _pointKey(ring.first)) break;
      }
      rings.add(ring);
    }
    rings.sort((a, b) => b.length.compareTo(a.length));
    return rings.first;
  }

  static String _pointKey(LatLng p) =>
      '${p.latitude.toStringAsFixed(6)},${p.longitude.toStringAsFixed(6)}';

  static LatLng _cellCenter(
    int index,
    int gridSize,
    TriangulationGridBounds bounds,
  ) {
    final row = index ~/ gridSize, col = index % gridSize;
    return LatLng(
      bounds.north - (row + 0.5) * (bounds.north - bounds.south) / gridSize,
      bounds.west + (col + 0.5) * (bounds.east - bounds.west) / gridSize,
    );
  }

  static TriangulationGridBounds _gridBounds(
    LatLng center,
    double halfWidthMeters,
  ) {
    final latDelta = halfWidthMeters / 110540.0;
    final lonDelta =
        halfWidthMeters /
        (111320.0 * math.cos(center.latitude * math.pi / 180));
    return TriangulationGridBounds(
      south: center.latitude - latDelta,
      west: center.longitude - lonDelta,
      north: center.latitude + latDelta,
      east: center.longitude + lonDelta,
    );
  }

  Future<_Raster> _fetchRaster(
    TriangulationGridBounds bounds,
    double marginMeters,
    double targetResolutionMeters,
  ) async {
    final centerLat = (bounds.north + bounds.south) / 2;
    final marginLonDeg =
        marginMeters / (111320.0 * math.cos(centerLat * math.pi / 180));
    final marginLatDeg = marginMeters / 110540.0;
    final west = bounds.west - marginLonDeg;
    final south = bounds.south - marginLatDeg;
    final lonSpan = (bounds.east - bounds.west) + 2 * marginLonDeg;
    final latSpan = (bounds.north - bounds.south) + 2 * marginLatDeg;
    final widthMeters =
        lonSpan * 111320.0 * math.cos(centerLat * math.pi / 180);
    final heightMeters = latSpan * 110540.0;

    final resolution = math.max(
      targetResolutionMeters,
      math.max(widthMeters, heightMeters) / maxRasterCells,
    );
    final int cols = math.min(
      maxRasterCells,
      math.max(4, (widthMeters / resolution).ceil()),
    );
    final int rows = math.min(
      maxRasterCells,
      math.max(4, (heightMeters / resolution).ceil()),
    );
    final dLon = lonSpan / (cols - 1);
    final dLat = latSpan / (rows - 1);

    final points = <LatLng>[];
    for (int r = 0; r < rows; r++) {
      for (int c = 0; c < cols; c++) {
        points.add(LatLng(south + r * dLat, west + c * dLon));
      }
    }
    final elevations = await _lineOfSight.fetchElevations(points);
    final values = List<List<double?>>.generate(
      rows,
      (r) => List<double?>.generate(cols, (c) => elevations[r * cols + c]),
    );
    return _Raster(
      rows: rows,
      cols: cols,
      values: values,
      west: west,
      south: south,
      dLon: dLon,
      dLat: dLat,
    );
  }

  void dispose() {
    _lineOfSight.dispose();
  }
}

class _Raster {
  final int rows;
  final int cols;
  final List<List<double?>> values;
  final double west;
  final double south;
  final double dLon;
  final double dLat;

  const _Raster({
    required this.rows,
    required this.cols,
    required this.values,
    required this.west,
    required this.south,
    required this.dLon,
    required this.dLat,
  });
}
