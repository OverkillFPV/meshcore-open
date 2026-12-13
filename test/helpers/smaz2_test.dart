import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/helpers/smaz2.dart';

int _utf8Len(String s) => utf8.encode(s).length;

void _expectEncodeDecodeRoundTrip(String text) {
  final encoded = Smaz2.encodeIfSmaller(text);
  if (encoded == text) {
    final bytes = Uint8List.fromList(utf8.encode(text));
    expect(Smaz2.decompressBytes(Smaz2.compressBytes(bytes)), bytes);
    return;
  }

  expect(encoded, startsWith('s2:'), reason: text);
  expect(_utf8Len(encoded), lessThan(_utf8Len(text)), reason: text);
  expect(Smaz2.tryDecodePrefixed(encoded), text, reason: text);
}

void main() {
  group('SMAZ2 round trips', () {
    test('compresses common English text', () {
      const text = 'hello there, how are you doing today?';
      final encoded = Smaz2.encodeIfSmaller(text);
      expect(encoded, startsWith('s2:'));
      expect(_utf8Len(encoded), lessThan(_utf8Len(text)));
      expect(Smaz2.tryDecodePrefixed(encoded), text);
    });

    test('preserves case, punctuation and numbers', () {
      for (final text in [
        'Meeting at Headquarters on Monday afternoon',
        'The repeater sent a 99% RSSI packet from Node 17 today.',
        'The information and technology are available online.',
      ]) {
        _expectEncodeDecodeRoundTrip(text);
      }
    });

    test('short uncompressible text is sent as plain text', () {
      for (final text in [
        'hi',
        'ok',
        'Hello',
        'HELLO THERE, HOW ARE YOU DOING TODAY?',
        '12345 67890',
      ]) {
        expect(Smaz2.encodeIfSmaller(text), text, reason: text);
      }
    });

    test('non-ASCII UTF-8 round trips when encoded', () {
      const text =
          'see you soon 😀 the best of luck with the new house and the garden';
      _expectEncodeDecodeRoundTrip(text);
    });

    test('control bytes and high bytes are escaped losslessly', () {
      final bytes = Uint8List.fromList([
        0x01,
        0x06,
        0x07,
        0x08,
        0xff,
        0x7f,
        0x20,
        0x21,
      ]);
      final compressed = Smaz2.compressBytes(bytes);
      expect(Smaz2.decompressBytes(compressed), bytes);
    });

    test('prefix-guarded payloads never re-encode', () {
      const text = 's2:hello there, how are you doing today?';
      expect(Smaz2.encodeIfSmaller(text), text);
    });

    test('plain text is not mistaken for a compressed payload', () {
      expect(Smaz2.tryDecodePrefixed('hello there'), isNull);
      expect(Smaz2.tryDecodePrefixed('s2:'), isNull);
      expect(Smaz2.tryDecodePrefixed('s2:!!!!'), isNull);
      expect(Smaz2.tryDecodePrefixed('s2:AAAA'), isNull);
    });

    test(
      'valid short compressed payloads decode even when longer than the wire',
      () {
        expect(Smaz2.tryDecodePrefixed('s2:test'), 'chag-');
      },
    );

    test('matches Remote-Terminal-for-MeshCore wire vectors', () {
      expect(Smaz2.encodeIfSmaller('that this  your that'), 's2:BwAHAQgECAA=');
      expect(
        Smaz2.tryDecodePrefixed('s2:BwAHAQgECAA='),
        'that this  your that',
      );
      expect(Smaz2.tryDecodePrefixed('s2:gWUgZQ=='), 'the e');
    });

    test('truncated compressed streams return null', () {
      const text = 'hello there, how are you doing today?';
      final encoded = Smaz2.encodeIfSmaller(text);
      expect(encoded.length, greaterThan(4));
      expect(
        Smaz2.tryDecodePrefixed(encoded.substring(0, encoded.length - 1)),
        isNull,
      );
    });
  });
}
