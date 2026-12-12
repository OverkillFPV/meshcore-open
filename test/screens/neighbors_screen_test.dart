import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/services/neighbors_parser.dart';

Uint8List _neighborsPayload({
  required int senderTag,
  required int neighborCount,
  required List<({List<int> key, int lastHeard, int snrQuarterDb})> results,
}) {
  final data = BytesBuilder();
  final tag = ByteData(4)..setUint32(0, senderTag, Endian.little);
  data.add(tag.buffer.asUint8List());

  final counts = ByteData(4)
    ..setUint16(0, neighborCount, Endian.little)
    ..setUint16(2, results.length, Endian.little);
  data.add(counts.buffer.asUint8List());

  for (final result in results) {
    final entry = ByteData(9)
      ..setUint32(0, result.lastHeard, Endian.little)
      ..setInt8(4, result.snrQuarterDb);
    data.add(result.key);
    data.add(entry.buffer.asUint8List().sublist(0, 5));
  }

  return data.toBytes();
}

void main() {
  group('parseNeighborsPayload', () {
    test('skips the sender timestamp/tag prefix', () {
      final payload = _neighborsPayload(
        senderTag: 0x11223344,
        neighborCount: 2,
        results: const [
          (key: [0xAA, 0xBB, 0xCC, 0xDD], lastHeard: 1234, snrQuarterDb: -12),
        ],
      );

      final parsed = parseNeighborsPayload(payload);

      expect(parsed.neighborCount, 2);
      expect(parsed.page, hasLength(1));
      expect(
        parsed.page.single['publicKey'] as Uint8List,
        equals(const [0xAA, 0xBB, 0xCC, 0xDD]),
      );
      expect(parsed.page.single['lastHeard'], 1234);
      expect(parsed.page.single['snr'], -3.0);
    });

    test('rejects frames without the firmware header', () {
      final parsed = parseNeighborsPayload(Uint8List(7));

      expect(parsed.neighborCount, 0);
      expect(parsed.page, isEmpty);
    });
  });

  group('parseNeighborsCliText', () {
    test('parses repeater CLI neighbor lines', () {
      final parsed = parseNeighborsCliText('11223344:5:12\nAABBCCDD:1:-4');

      expect(parsed, hasLength(2));
      expect(
        parsed[0]['publicKey'] as Uint8List,
        equals(const [0x11, 0x22, 0x33, 0x44]),
      );
      expect(parsed[0]['lastHeard'], 5);
      expect(parsed[0]['snr'], 3.0);
      expect(
        parsed[1]['publicKey'] as Uint8List,
        equals(const [0xAA, 0xBB, 0xCC, 0xDD]),
      );
      expect(parsed[1]['lastHeard'], 1);
      expect(parsed[1]['snr'], -1.0);
    });

    test('treats -none- as an empty list', () {
      expect(parseNeighborsCliText('-none-'), isEmpty);
    });
  });
}
