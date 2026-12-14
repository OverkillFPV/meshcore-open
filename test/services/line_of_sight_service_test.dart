import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:meshcore_open/services/building_awareness_service.dart';
import 'package:meshcore_open/services/line_of_sight_service.dart';

void main() {
  List<LatLng> makePoints(int count) {
    return List<LatLng>.generate(count, (i) => LatLng(0, i * 0.00001));
  }

  test('computeFromElevations reports clear LOS on flat terrain', () {
    final points = makePoints(21);
    final elevations = List<double>.filled(points.length, 100);

    final result = LineOfSightService.computeFromElevations(
      points: points,
      elevations: elevations,
      startAntennaHeightMeters: 2,
      endAntennaHeightMeters: 2,
      kFactor: 4.0 / 3.0,
    );

    expect(result.hasData, isTrue);
    expect(result.isClear, isTrue);
    expect(result.maxObstructionMeters, equals(0));
    expect(result.firstObstructionDistanceMeters, isNull);
    expect(result.obstructions, isEmpty);
  });

  test(
    'computeFromElevations reports blocked LOS with central obstruction',
    () {
      final points = makePoints(21);
      final elevations = List<double>.filled(points.length, 100);
      elevations[10] = 300;

      final result = LineOfSightService.computeFromElevations(
        points: points,
        elevations: elevations,
        startAntennaHeightMeters: 1.5,
        endAntennaHeightMeters: 1.5,
        kFactor: 4.0 / 3.0,
      );

      expect(result.hasData, isTrue);
      expect(result.isClear, isFalse);
      expect(result.maxObstructionMeters, greaterThan(0));
      expect(result.firstObstructionDistanceMeters, isNotNull);
      expect(result.obstructions, hasLength(1));
      expect(result.obstructions.single.sampleIndex, equals(10));
      expect(result.obstructions.single.point, equals(points[10]));
    },
  );

  test('computeFromElevations groups contiguous blocked samples', () {
    final points = makePoints(21);
    final elevations = List<double>.filled(points.length, 100);
    elevations[9] = 220;
    elevations[10] = 320;
    elevations[11] = 240;

    final result = LineOfSightService.computeFromElevations(
      points: points,
      elevations: elevations,
      startAntennaHeightMeters: 1.5,
      endAntennaHeightMeters: 1.5,
      kFactor: 4.0 / 3.0,
    );

    expect(result.obstructions, hasLength(1));
    expect(result.obstructions.single.sampleIndex, equals(10));
    expect(result.obstructions.single.obstructionMeters, greaterThan(0));
  });

  test('analyzePath summarizes clear and blocked segments', () async {
    final service = LineOfSightService(
      elevationDataSource: (points) async {
        final elevations = List<double?>.filled(points.length, 100);
        if (points.first.longitude > 0.00005) {
          elevations[elevations.length ~/ 2] = 300;
        }
        return elevations;
      },
    );

    final path = [
      const LatLng(0, 0),
      const LatLng(0, 0.0001),
      const LatLng(0, 0.0002),
    ];

    final result = await service.analyzePath(path);

    expect(result.segments.length, 2);
    expect(result.clearSegments, 1);
    expect(result.blockedSegments, 1);
    expect(result.unknownSegments, 0);
  });

  test('fetchElevations batches requests into chunks of 100 points', () async {
    final requestCounts = <int>[];
    final client = MockClient((request) async {
      final latCsv = request.url.queryParameters['latitude']!;
      final count = latCsv.split(',').length;
      requestCounts.add(count);
      return http.Response(
        jsonEncode({'elevation': List.filled(count, 100)}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final service = LineOfSightService(httpClient: client);

    final elevations = await service.fetchElevations(makePoints(250));

    expect(requestCounts, [100, 100, 50]);
    expect(elevations, everyElement(100.0));
    client.close();
  });

  test('sample points are spaced ~100 m along a great circle', () async {
    List<LatLng>? captured;
    final service = LineOfSightService(
      elevationDataSource: (points) async {
        captured = points;
        return List<double?>.filled(points.length, 0);
      },
    );

    await service.analyzeLink(
      const LatLng(60.0, 0.0),
      const LatLng(60.0, 1.0),
      kFactor: 4.0 / 3.0,
    );

    final points = captured!;
    expect(points.length, greaterThan(100));
    // A great circle between two points on a parallel bows toward the pole.
    final mid = points[points.length ~/ 2];
    expect(mid.latitude, greaterThan(60.0));
  });

  test('computeFromElevations treats buildings as obstacles', () {
    final points = makePoints(21);
    final elevations = List<double>.filled(points.length, 100);
    final heights = List<double>.filled(points.length, 0);
    heights[10] = 40;

    final plain = LineOfSightService.computeFromElevations(
      points: points,
      elevations: elevations,
      startAntennaHeightMeters: 10,
      endAntennaHeightMeters: 10,
      kFactor: 4.0 / 3.0,
    );
    final withBuilding = LineOfSightService.computeFromElevations(
      points: points,
      elevations: elevations,
      obstructionHeightsMeters: heights,
      startAntennaHeightMeters: 10,
      endAntennaHeightMeters: 10,
      kFactor: 4.0 / 3.0,
    );

    expect(plain.isClear, isTrue);
    expect(withBuilding.isClear, isFalse);
    expect(withBuilding.obstructions.single.buildingMeters, 40);
    expect(
      withBuilding.samples[10].terrainMeters -
          withBuilding.samples[10].groundMeters,
      closeTo(40, 0.001),
    );
  });

  test('computeFromElevations rejects mismatched obstruction heights', () {
    final points = makePoints(21);
    final result = LineOfSightService.computeFromElevations(
      points: points,
      elevations: List<double>.filled(points.length, 100),
      obstructionHeightsMeters: List<double>.filled(3, 10),
      kFactor: 4.0 / 3.0,
    );

    expect(result.hasData, isFalse);
    expect(result.errorMessage, LineOfSightService.errorInvalidInput);
  });

  test('a grazing path is geometrically clear but fails Fresnel', () {
    final points = List<LatLng>.generate(21, (i) => LatLng(0, i * 0.0009));
    final result = LineOfSightService.computeFromElevations(
      points: points,
      elevations: List<double>.filled(points.length, 0),
      startAntennaHeightMeters: 1,
      endAntennaHeightMeters: 1,
      kFactor: 4.0 / 3.0,
      frequencyMHz: 915,
    );

    expect(result.hasData, isTrue);
    expect(result.isClear, isTrue);
    expect(result.meetsFresnel, isFalse);
    expect(result.minFresnelClearanceMeters, lessThan(0));
  });

  test('a high antenna path meets the Fresnel requirement', () {
    final points = List<LatLng>.generate(21, (i) => LatLng(0, i * 0.0009));
    final result = LineOfSightService.computeFromElevations(
      points: points,
      elevations: List<double>.filled(points.length, 0),
      startAntennaHeightMeters: 40,
      endAntennaHeightMeters: 40,
      kFactor: 4.0 / 3.0,
      frequencyMHz: 915,
    );

    expect(result.isClear, isTrue);
    expect(result.meetsFresnel, isTrue);
    expect(result.minFresnelClearanceMeters, greaterThan(0));
  });

  test(
    'analyzeLink blocks the path on a tall building in the corridor',
    () async {
      final service = LineOfSightService(
        elevationDataSource: (points) async =>
            List<double?>.filled(points.length, 0),
      );
      final buildings = [
        BuildingFootprint([
          const LatLng(-0.0005, 0.00045),
          const LatLng(0.0005, 0.00045),
          const LatLng(0.0005, 0.00060),
          const LatLng(-0.0005, 0.00060),
        ], heightMeters: 40),
      ];

      final clear = await service.analyzeLink(
        const LatLng(0, 0),
        const LatLng(0, 0.001),
        kFactor: 4.0 / 3.0,
        startAntennaHeightMeters: 10,
        endAntennaHeightMeters: 10,
      );
      final blocked = await service.analyzeLink(
        const LatLng(0, 0),
        const LatLng(0, 0.001),
        kFactor: 4.0 / 3.0,
        startAntennaHeightMeters: 10,
        endAntennaHeightMeters: 10,
        buildings: buildings,
      );

      expect(clear.isClear, isTrue);
      expect(clear.obstructions, isEmpty);
      expect(blocked.isClear, isFalse);
      expect(blocked.obstructions.single.buildingMeters, 40);
    },
  );
}
