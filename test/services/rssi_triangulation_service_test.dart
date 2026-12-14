import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';

import 'package:meshcore_open/models/rssi_triangulation.dart';
import 'package:meshcore_open/services/building_awareness_service.dart';
import 'package:meshcore_open/services/line_of_sight_service.dart';
import 'package:meshcore_open/services/rssi_triangulation_service.dart';

void main() {
  group('RssiTestPoint averaging', () {
    test('averages and spreads ping samples', () {
      final point = RssiTestPoint(
        id: '1',
        label: 'P1',
        latitude: 1,
        longitude: 2,
        rssiSamples: [-90, -92, -94, -96],
      );
      expect(point.avgRssiDbm, -93);
      expect(point.medianRssiDbm, -93);
      expect(point.spreadDb, closeTo(2.236, 0.001));
    });

    test('round-trips JSON', () {
      final point = RssiTestPoint(
        id: '2',
        label: 'P2',
        latitude: -33.88,
        longitude: 150.09,
        rssiSamples: [-101],
        manual: true,
      );
      final json = point.toJson();
      final restored = RssiTestPoint.fromJson(json);
      expect(restored.id, point.id);
      expect(restored.latitude, point.latitude);
      expect(restored.longitude, point.longitude);
      expect(restored.rssiSamples, [-101]);
      expect(restored.manual, isTrue);
      expect(restored.measuredAt, point.measuredAt);
    });

    test('session JSON keeps its points', () {
      final session = RssiTriangulationSession(
        id: 's1',
        targetKeyHex: 'aabb',
        targetName: 'Node',
        points: [
          RssiTestPoint(
            id: 'p1',
            label: 'P1',
            latitude: 1,
            longitude: 1,
            rssiSamples: [-80, -82],
          ),
        ],
      );
      final restored = RssiTriangulationSession.fromJson(session.toJson());
      expect(restored.targetKeyHex, 'aabb');
      expect(restored.measuredPointCount, 1);
      expect(restored.points.single.avgRssiDbm, -81);
    });
  });

  group('path loss maths', () {
    test('free-space loss matches the analytic value', () {
      const wavelength = 299792458.0 / 915e6;
      expect(
        RssiTriangulationService.fsplDb(1.0, wavelength),
        closeTo(31.64, 0.05),
      );
      expect(
        RssiTriangulationService.fsplDb(1000.0, wavelength),
        closeTo(91.64, 0.05),
      );
    });

    test('free-space RSSI decodes to the input distance', () {
      const settings = TriangulationSettings(txPowerDbm: 22, frequencyMHz: 915);
      final rssi = RssiTriangulationService.freeSpaceRssiDbm(
        distanceMeters: 1500,
        txPowerDbm: settings.txPowerDbm,
        frequencyMHz: settings.frequencyMHz,
      );
      final decoded = RssiTriangulationService.freeSpaceDistanceMeters(
        rssiDbm: rssi,
        txPowerDbm: settings.txPowerDbm,
        frequencyMHz: settings.frequencyMHz,
        exponent: 2.0,
      );
      expect(decoded, closeTo(1500, 1));
    });
    test('Bullington adds loss for an obstructing ridge', () {
      const wavelength = 299792458.0 / 915e6;
      // 8 km with 10 m antennas: the 4/3-Earth bulge stays under the
      // antenna line, so the flat profile is a clear path.
      List<double> profile(double ridge) => [
        for (int i = 1; i < 10; i++) i == 5 ? ridge : 0.0,
      ];
      final clear = RssiTriangulationService.bullingtonDiffractionDb(
        terrainMeters: profile(0),
        fractions: [for (int i = 1; i < 10; i++) i / 10],
        distanceMeters: 8000,
        txAntennaMeters: 10,
        rxAntennaMeters: 10,
        wavelengthMeters: wavelength,
      );
      final blocked = RssiTriangulationService.bullingtonDiffractionDb(
        terrainMeters: profile(60),
        fractions: [for (int i = 1; i < 10; i++) i / 10],
        distanceMeters: 8000,
        txAntennaMeters: 10,
        rxAntennaMeters: 10,
        wavelengthMeters: wavelength,
      );
      // The expanded-Bullington form keeps a small smoothing loss on
      // marginal LoS paths, so the clear profile must stay well below the
      // ridge, not exactly zero.
      expect(clear, lessThan(6));
      expect(blocked, greaterThan(10));
      expect(blocked, lessThan(120));
    });
  });

  group('building awareness', () {
    test('segment fraction counts building crossings', () async {
      final service = BuildingAwarenessService(
        buildingDataSource: (sw, ne) async => [
          BuildingFootprint([
            const LatLng(0.0, 0.001),
            const LatLng(0.01, 0.001),
            const LatLng(0.01, 0.004),
            const LatLng(0.0, 0.004),
          ]),
        ],
      );
      final footprints = await service.buildingsIn(
        const LatLng(-1, -1),
        const LatLng(1, 1),
      );
      final crossing = service.segmentObstructionFraction(
        const LatLng(0.005, 0.0),
        const LatLng(0.005, 0.01),
        footprints,
      );
      expect(crossing, greaterThan(0.1));
      expect(
        service.segmentObstructionFraction(
          const LatLng(0.005, 0.0),
          const LatLng(0.005, 0.0009),
          footprints,
        ),
        closeTo(0, 0.001),
      );
      service.dispose();
    });
  });

  group('triangulation solve', () {
    List<RssiTestPoint> syntheticPoints(LatLng target) {
      const tx = 22.0, freq = 915.0;
      RssiTestPoint point(String id, LatLng at) => RssiTestPoint(
        id: id,
        label: id,
        latitude: at.latitude,
        longitude: at.longitude,
        rssiSamples: [
          RssiTriangulationService.freeSpaceRssiDbm(
            distanceMeters: Distance().as(LengthUnit.Meter, at, target),
            txPowerDbm: tx,
            frequencyMHz: freq,
          ).round(),
        ],
      );
      return [
        point('a', LatLng(target.latitude + 0.020, target.longitude)),
        point('b', LatLng(target.latitude - 0.020, target.longitude)),
        point('c', LatLng(target.latitude, target.longitude + 0.020)),
        point('d', LatLng(target.latitude, target.longitude - 0.020)),
      ];
    }

    test('peak lands near the synthetic target on flat terrain', () async {
      final service = RssiTriangulationService(
        lineOfSight: LineOfSightService(
          elevationDataSource: (points) async =>
              List<double?>.filled(points.length, 0.0),
        ),
      );
      final target = LatLng(-33.880, 150.097);
      final result = await service.solve(
        points: syntheticPoints(target),
        center: target,
        halfWidthMeters: 2500,
        gridSize: 41,
        settings: const TriangulationSettings(
          useTerrain: true,
          useBuildings: false,
        ),
      );
      expect(result.peak, isNotNull);
      expect(result.validFraction, 1.0);
      expect(
        Distance().as(LengthUnit.Meter, result.peak!, target),
        lessThan(300),
      );
      expect(result.regions.length, 2);
      expect(
        result.regions.firstWhere((r) => r.rank == 1).massFraction,
        greaterThanOrEqualTo(0.5),
      );
      service.dispose();
    });

    test('terrain obstruction biases the peak toward the test side', () async {
      // A ridge between the target and the south test points makes a peak
      // north of the ridge a worse fit than the synthetic free-space truth.
      double elevation(LatLng p) =>
          p.longitude > 150.099 && p.longitude < 150.101 && p.latitude < -33.882
          ? 80.0
          : 0.0;
      final service = RssiTriangulationService(
        lineOfSight: LineOfSightService(
          elevationDataSource: (points) async =>
              points.map(elevation).map<double?>((e) => e).toList(),
        ),
      );
      final target = LatLng(-33.880, 150.100);
      final points = syntheticPoints(target);
      final flat =
          await RssiTriangulationService(
            lineOfSight: LineOfSightService(
              elevationDataSource: (p) async =>
                  List<double?>.filled(p.length, 0.0),
            ),
          ).solve(
            points: points,
            center: target,
            halfWidthMeters: 2500,
            gridSize: 41,
            settings: const TriangulationSettings(useBuildings: false),
          );
      final withRidge = await service.solve(
        points: points,
        center: target,
        halfWidthMeters: 2500,
        gridSize: 41,
        settings: const TriangulationSettings(useBuildings: false),
      );
      expect(withRidge.peak, isNotNull);
      // The ridge blocks the southern test points, so the best-fitting
      // candidate moves toward that side instead of the free-space truth.
      expect(withRidge.peak!.latitude, lessThan(flat.peak!.latitude));
      service.dispose();
    });

    test('buildings suppress likelihood behind footprints', () async {
      final service = RssiTriangulationService(
        lineOfSight: LineOfSightService(
          elevationDataSource: (p) async => List<double?>.filled(p.length, 0.0),
        ),
        buildingService: BuildingAwarenessService(
          buildingDataSource: (sw, ne) async => [
            BuildingFootprint([
              const LatLng(-33.875, 150.097),
              const LatLng(-33.872, 150.097),
              const LatLng(-33.872, 150.100),
              const LatLng(-33.875, 150.100),
            ]),
          ],
        ),
      );
      final target = LatLng(-33.877, 150.0985);
      final withoutBuildings = await service.solve(
        points: syntheticPoints(target),
        center: target,
        halfWidthMeters: 2000,
        gridSize: 21,
        settings: const TriangulationSettings(
          useTerrain: false,
          useBuildings: false,
        ),
      );
      final withBuildings = await service.solve(
        points: syntheticPoints(target),
        center: target,
        halfWidthMeters: 2000,
        gridSize: 21,
        settings: const TriangulationSettings(
          useTerrain: false,
          useBuildings: true,
        ),
      );
      expect(withoutBuildings.usedBuildings, isFalse);
      expect(withBuildings.usedBuildings, isTrue);
      expect(
        withBuildings.peakLogLikelihood,
        lessThan(withoutBuildings.peakLogLikelihood),
      );
      service.dispose();
    });

    test('needs measured points and reports missing terrain', () async {
      final service = RssiTriangulationService(
        lineOfSight: LineOfSightService(
          elevationDataSource: (p) async =>
              List<double?>.filled(p.length, null),
        ),
      );
      final empty = await service.solve(
        points: const [],
        center: const LatLng(0, 0),
        halfWidthMeters: 1000,
        gridSize: 5,
        settings: const TriangulationSettings(),
      );
      expect(empty.peak, isNull);
      expect(empty.measuredPointCount, 0);

      final noTerrain = await service.solve(
        points: [
          RssiTestPoint(
            id: 'a',
            label: 'a',
            latitude: 0.01,
            longitude: 0,
            rssiSamples: [-100],
          ),
        ],
        center: const LatLng(0, 0),
        halfWidthMeters: 1000,
        gridSize: 5,
        settings: const TriangulationSettings(),
      );
      // Missing terrain invalidates every cell that needs a path sample;
      // only cells within one grid step of a test point stay computable.
      expect(noTerrain.validFraction, lessThan(0.5));
      service.dispose();
    });
  });
}
