import 'dart:typed_data';

import '../connector/meshcore_protocol.dart';
import '../utils/app_logger.dart';

({int neighborCount, List<Map<String, dynamic>> page}) parseNeighborsPayload(
  Uint8List payload,
) {
  final buffer = BufferReader(payload);
  if (payload.length < 4) {
    return (neighborCount: 0, page: const []);
  }
  try {
    // PUSH_CODE_BINARY_RESPONSE already strips the repeater's 4-byte reply tag.
    final neighborCount = buffer.readUInt16LE();
    final resultsCount = buffer.readUInt16LE();
    return (
      neighborCount: neighborCount,
      page: parseNeighborsData(buffer, resultsCount),
    );
  } catch (e) {
    appLogger.error(
      'Error parsing neighbors payload: $e',
      tag: 'NeighborsScreen',
    );
    return (neighborCount: 0, page: const []);
  }
}

Uint8List? parseCliNeighborKey(String hex) {
  if (hex.length != 8) return null;
  final key = Uint8List(4);
  for (var i = 0; i < 4; i++) {
    final high = int.tryParse(hex[i * 2], radix: 16);
    final low = int.tryParse(hex[i * 2 + 1], radix: 16);
    if (high == null || low == null) return null;
    key[i] = (high << 4) | low;
  }
  return key;
}

List<Map<String, dynamic>> parseNeighborsCliText(String text) {
  final neighbors = <Map<String, dynamic>>[];
  final seen = <String>{};
  for (final line in text.trim().split(RegExp(r'\r?\n'))) {
    final entry = line.trim();
    if (entry.isEmpty || entry == '-none-') continue;
    final parts = entry.split(':');
    if (parts.length < 3) continue;
    final publicKey = parseCliNeighborKey(parts[0].trim());
    final lastHeard = int.tryParse(parts[1].trim());
    final snrQuarterDb = int.tryParse(parts[2].trim());
    if (publicKey == null || lastHeard == null || snrQuarterDb == null) {
      continue;
    }
    if (!seen.add(publicKey.join(','))) continue;
    neighbors.add({
      'contact': null,
      'publicKey': publicKey,
      'lastHeard': lastHeard,
      'snr': snrQuarterDb / 4.0,
    });
  }
  return neighbors;
}

List<Map<String, dynamic>> parseNeighborsData(
  BufferReader buffer,
  int resultsCount,
) {
  final Map<int, Map<String, dynamic>> neighbors = {};
  try {
    for (var i = 0; i < resultsCount; i++) {
      final neighborData = neighbors.putIfAbsent(
        i,
        () => {
          'contact': null,
          'publicKey': <Uint8List>{},
          'lastHeard': <int>{},
          'snr': <double>{},
        },
      );
      neighborData['publicKey'] = buffer.readBytes(4);
      neighborData['lastHeard'] = buffer.readUInt32LE();
      neighborData['snr'] = buffer.readInt8() / 4.0;
    }

    return neighbors.values.toList();
  } catch (e) {
    appLogger.error('Error parsing neighbors data: $e', tag: 'NeighborsScreen');
    return [];
  }
}
