import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:meshcore_open/services/building_awareness_service.dart';

void main() {
  Map<String, dynamic> way(List<LatLng> ring, Map<String, dynamic> tags) => {
    'type': 'way',
    'id': 1,
    'tags': tags,
    'geometry': [
      for (final p in ring) {'lat': p.latitude, 'lon': p.longitude},
    ],
  };

  List<LatLng> square(double lat, double lon, double span) => [
    LatLng(lat, lon),
    LatLng(lat + span, lon),
    LatLng(lat + span, lon + span),
    LatLng(lat, lon + span),
  ];

  BuildingAwarenessService serviceWith(List<Map<String, dynamic>> elements) {
    final client = MockClient((request) async {
      return http.Response(
        jsonEncode({'elements': elements}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    return BuildingAwarenessService(httpClient: client);
  }

  const sw = LatLng(-1, -1);
  const ne = LatLng(1, 1);

  test('height tag is used for the building roof height', () async {
    final service = serviceWith([
      way(square(0.0, 0.0, 0.01), {'building': 'yes', 'height': '25'}),
    ]);
    final footprints = await service.buildingsIn(sw, ne);

    expect(footprints.single.heightMeters, 25);
    service.dispose();
  });

  test('levels are converted to meters when no height is tagged', () async {
    final service = serviceWith([
      way(square(0.0, 0.0, 0.01), {'building': 'yes', 'building:levels': '4'}),
    ]);
    final footprints = await service.buildingsIn(sw, ne);

    expect(footprints.single.heightMeters, 12.0);
    service.dispose();
  });

  test('untagged buildings fall back to the default height', () async {
    final service = serviceWith([
      way(square(0.0, 0.0, 0.01), {'building': 'yes'}),
    ]);
    final footprints = await service.buildingsIn(sw, ne);

    expect(
      footprints.single.heightMeters,
      BuildingFootprint.defaultHeightMeters,
    );
    service.dispose();
  });

  test('heightAt reports the tallest building over a point', () async {
    final service = BuildingAwarenessService(
      buildingDataSource: (southWest, northEast) async => [
        BuildingFootprint(square(0.0, 0.0, 0.01), heightMeters: 8),
        BuildingFootprint(square(0.005, 0.005, 0.01), heightMeters: 30),
      ],
    );
    final footprints = await service.buildingsIn(sw, ne);

    expect(
      BuildingAwarenessService.heightAt(const LatLng(0.002, 0.002), footprints),
      8,
    );
    expect(
      BuildingAwarenessService.heightAt(const LatLng(0.006, 0.006), footprints),
      30,
    );
    expect(
      BuildingAwarenessService.heightAt(const LatLng(0.5, 0.5), footprints),
      0,
    );
    service.dispose();
  });
}
