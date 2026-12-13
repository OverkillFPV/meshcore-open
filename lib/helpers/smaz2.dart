import 'dart:convert';
import 'dart:typed_data';

class Smaz2 {
  static const String _prefix = 's2:';
  static const List<int> _ascii85Powers = [52200625, 614125, 7225, 85, 1];

  static final List<String> _words = List.unmodifiable(<String>[
    'that',
    'this',
    'with',
    'from',
    'your',
    'have',
    'more',
    'will',
    'home',
    'about',
    'page',
    'search',
    'free',
    'other',
    'information',
    'time',
    'they',
    'what',
    'which',
    'their',
    'news',
    'there',
    'only',
    'when',
    'contact',
    'here',
    'business',
    'also',
    'help',
    'view',
    'online',
    'first',
    'been',
    'would',
    'were',
    'some',
    'these',
    'click',
    'like',
    'service',
    'than',
    'find',
    'date',
    'back',
    'people',
    'list',
    'name',
    'just',
    'over',
    'year',
    'into',
    'email',
    'health',
    'world',
    'next',
    'used',
    'work',
    'last',
    'most',
    'music',
    'data',
    'make',
    'them',
    'should',
    'product',
    'post',
    'city',
    'policy',
    'number',
    'such',
    'please',
    'available',
    'copyright',
    'support',
    'message',
    'after',
    'best',
    'software',
    'then',
    'good',
    'video',
    'well',
    'where',
    'info',
    'right',
    'public',
    'high',
    'school',
    'through',
    'each',
    'order',
    'very',
    'privacy',
    'book',
    'item',
    'company',
    'read',
    'group',
    'need',
    'many',
    'user',
    'said',
    'does',
    'under',
    'general',
    'research',
    'university',
    'january',
    'mail',
    'full',
    'review',
    'program',
    'life',
    'know',
    'days',
    'management',
    'part',
    'could',
    'great',
    'united',
    'real',
    'international',
    'center',
    'ebay',
    'must',
    'store',
    'travel',
    'comment',
    'made',
    'development',
    'report',
    'detail',
    'line',
    'term',
    'before',
    'hotel',
    'send',
    'type',
    'because',
    'local',
    'those',
    'using',
    'result',
    'office',
    'education',
    'national',
    'design',
    'take',
    'posted',
    'internet',
    'address',
    'community',
    'within',
    'state',
    'area',
    'want',
    'phone',
    'shipping',
    'reserved',
    'subject',
    'between',
    'forum',
    'family',
    'long',
    'based',
    'code',
    'show',
    'even',
    'black',
    'check',
    'special',
    'price',
    'website',
    'index',
    'being',
    'women',
    'much',
    'sign',
    'file',
    'link',
    'open',
    'today',
    'technology',
    'south',
    'case',
    'project',
    'same',
    'version',
    'section',
    'found',
    'sport',
    'house',
    'related',
    'security',
    'both',
    'county',
    'american',
    'game',
    'member',
    'power',
    'while',
    'care',
    'network',
    'down',
    'computer',
    'system',
    'three',
    'total',
    'place',
    'following',
    'download',
    'without',
    'access',
    'think',
    'north',
    'resource',
    'current',
    'media',
    'control',
    'water',
    'history',
    'picture',
    'size',
    'personal',
    'since',
    'including',
    'guide',
    'shop',
    'directory',
    'board',
    'location',
    'change',
    'white',
    'text',
    'small',
    'rating',
    'rate',
    'government',
    'child',
    'during',
    'return',
    'student',
    'shopping',
    'account',
    'site',
    'level',
    'digital',
    'profile',
    'previous',
    'form',
    'event',
    'love',
    'main',
    'another',
    'class',
  ]);

  static const String _bigramsString =
      'intherreheanonesorteattistenntartondalitseediseangoulecomeneriroderaioicliofasetvetasihamaecomceelllcaurlachhidihofonsotacnarssoprrtsassusnoiltsemctgeloeebetrnipeiepancpooldaadviunamutwimoshyoaiewowosfiepttmiopiaweagsuiddoooirspplscaywaigeirylytuulivimabty';

  static final List<Uint8List> _wordsBytes = _words
      .map((s) => Uint8List.fromList(utf8.encode(s)))
      .toList(growable: false);

  static final List<Uint8List> _bigramBytes = List.generate(
    128,
    (i) => Uint8List.fromList(
      utf8.encode(_bigramsString.substring(i * 2, i * 2 + 2)),
    ),
    growable: false,
  );

  static String encodeIfSmaller(String text) {
    if (text.isEmpty || text.startsWith(_prefix)) return text;
    final originalBytes = Uint8List.fromList(utf8.encode(text));
    final compressed = compressBytes(originalBytes);
    if (compressed.isEmpty) return text;
    final encoded = base64.encode(compressed);
    final candidate = '$_prefix$encoded';
    if (utf8.encode(candidate).length < originalBytes.length) {
      return candidate;
    }
    return text;
  }

  static String? tryDecodePrefixed(String text) {
    final trimmed = text.trimLeft();
    if (!trimmed.startsWith(_prefix)) return null;
    final afterPrefix = trimmed.substring(_prefix.length);
    final colon = afterPrefix.indexOf(':');
    final declaredLength = colon > 0
        ? int.tryParse(afterPrefix.substring(0, colon))
        : null;
    final encoded = declaredLength == null
        ? afterPrefix.trim()
        : afterPrefix.substring(colon + 1).trim();
    try {
      final Uint8List compressed;
      final String canonical;
      if (declaredLength == null) {
        if (encoded.length % 4 != 0) return null;
        compressed = base64.decode(encoded);
        canonical = base64.encode(compressed);
      } else {
        compressed = _decodeAscii85(encoded);
        canonical = _ascii85Encode(compressed);
        if (compressed.length != declaredLength) return null;
      }
      if (canonical != encoded) return null;
      final decompressed = decompressBytes(compressed);
      if (decompressed.isEmpty || decompressed.any((byte) => byte == 0)) {
        return null;
      }
      final decoded = utf8.decode(decompressed);
      final recompressed = compressBytes(decompressed);
      if (!_bytesEqual(recompressed, compressed)) return null;
      return decoded;
    } catch (_) {
      return null;
    }
  }

  static Uint8List compressBytes(Uint8List input) {
    final out = <int>[];
    final verbatim = <int>[];
    int cursor = 0;

    void flushVerbatim() {
      if (verbatim.isEmpty) return;
      out.add(verbatim.length);
      out.addAll(verbatim);
      verbatim.clear();
    }

    while (cursor < input.length) {
      final remaining = input.length - cursor;
      var matched = false;

      if (remaining >= 4) {
        final leadingSpace = input[cursor] == 0x20;
        final start = leadingSpace ? cursor + 1 : cursor;
        for (int i = 0; i < _wordsBytes.length; i++) {
          final word = _wordsBytes[i];
          final need = word.length + (leadingSpace ? 1 : 0);
          if (remaining < need) continue;
          if (!_startsWith(input, start, word)) continue;

          flushVerbatim();
          if (leadingSpace) {
            out.add(8);
            out.add(i);
            cursor += need;
          } else if (remaining > word.length &&
              input[cursor + word.length] == 0x20) {
            out.add(7);
            out.add(i);
            cursor += word.length + 1;
          } else {
            out.add(6);
            out.add(i);
            cursor += word.length;
          }
          matched = true;
          break;
        }
      }
      if (matched) continue;

      if (remaining >= 2) {
        for (int i = 0; i < _bigramBytes.length; i++) {
          final bigram = _bigramBytes[i];
          if (input[cursor] == bigram[0] && input[cursor + 1] == bigram[1]) {
            flushVerbatim();
            out.add(0x80 | i);
            cursor += 2;
            matched = true;
            break;
          }
        }
      }
      if (matched) continue;

      final byte = input[cursor];
      cursor++;
      if (!(byte > 0 && byte < 9) && byte < 128) {
        flushVerbatim();
        out.add(byte);
      } else {
        verbatim.add(byte);
        if (verbatim.length == 5) {
          flushVerbatim();
        }
      }
    }

    flushVerbatim();
    return Uint8List.fromList(out);
  }

  static Uint8List decompressBytes(Uint8List input) {
    final out = <int>[];
    int i = 0;

    while (i < input.length) {
      final byte = input[i];
      if ((byte & 128) != 0) {
        final idx = byte & 127;
        out.addAll(_bigramBytes[idx]);
        i++;
      } else if (byte > 0 && byte < 6) {
        final len = byte;
        i++;
        final end = i + len;
        if (end > input.length) {
          throw const FormatException(
            'Invalid SMAZ2 stream: truncated verbatim run.',
          );
        }
        out.addAll(input.sublist(i, end));
        i = end;
      } else if (byte > 5 && byte < 9) {
        final escape = byte;
        i++;
        if (i >= input.length) {
          throw const FormatException(
            'Invalid SMAZ2 stream: truncated word id.',
          );
        }
        final idx = input[i];
        i++;
        if (idx >= _wordsBytes.length) {
          throw const FormatException(
            'Invalid SMAZ2 stream: word id out of range.',
          );
        }
        if (escape == 8) out.add(0x20);
        out.addAll(_wordsBytes[idx]);
        if (escape == 7) out.add(0x20);
      } else {
        out.add(byte);
        i++;
      }
    }

    return Uint8List.fromList(out);
  }

  static bool _startsWith(Uint8List input, int offset, Uint8List needle) {
    if (offset + needle.length > input.length) return false;
    for (int i = 0; i < needle.length; i++) {
      if (input[offset + i] != needle[i]) return false;
    }
    return true;
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static String _ascii85Encode(Uint8List data) {
    final out = StringBuffer();
    for (int i = 0; i < data.length; i += 4) {
      final groupLen = (data.length - i) > 4 ? 4 : data.length - i;
      int n = 0;
      for (int j = 0; j < 4; j++) {
        n = (n << 8) | (j < groupLen ? data[i + j] : 0);
      }
      if (n == 0 && groupLen == 4) {
        out.write('z');
        continue;
      }
      for (int j = 0; j <= groupLen; j++) {
        out.writeCharCode(33 + (n ~/ _ascii85Powers[j]) % 85);
      }
    }
    return out.toString();
  }

  static Uint8List _decodeAscii85(String encoded) {
    final out = BytesBuilder(copy: false);
    int i = 0;
    while (i < encoded.length) {
      final code = encoded.codeUnitAt(i);
      if (code == 0x20 || (code >= 0x09 && code <= 0x0d)) {
        i++;
        continue;
      }
      if (code == 0x7a) {
        out.add(const [0, 0, 0, 0]);
        i++;
        continue;
      }
      int n = 0;
      int chars = 0;
      while (i < encoded.length && chars < 5) {
        final c = encoded.codeUnitAt(i);
        if (c == 0x20 || (c >= 0x09 && c <= 0x0d)) {
          i++;
          continue;
        }
        if (c < 33 || c > 117 || c == 0x7a) {
          throw const FormatException('Invalid Ascii85 character.');
        }
        n += (c - 33) * _ascii85Powers[chars];
        i++;
        chars++;
      }
      if (chars < 2) {
        throw const FormatException('Invalid Ascii85 stream.');
      }
      if (chars < 5) {
        for (int j = chars; j < 5; j++) {
          n += 84 * _ascii85Powers[j];
        }
      }
      for (int j = 0; j < chars - 1; j++) {
        out.addByte((n >> (8 * (3 - j))) & 0xff);
      }
    }
    return out.toBytes();
  }
}
