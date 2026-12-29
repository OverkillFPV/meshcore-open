import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/connector/meshcore_protocol.dart';
import 'package:meshcore_open/l10n/app_localizations.dart';
import 'package:meshcore_open/models/contact.dart';
import 'package:meshcore_open/models/path_selection.dart';
import 'package:meshcore_open/screens/neighbors_screen.dart';
import 'package:meshcore_open/services/neighbors_parser.dart';

final _l10n = lookupAppLocalizations(const Locale('en'));

class _Connector extends MeshCoreConnector {
  final _frames = StreamController<Uint8List>.broadcast(sync: true);
  final requests = <Uint8List>[];
  int estimateMs = 1000;

  @override
  Stream<Uint8List> get receivedFrames => _frames.stream;

  @override
  Future<PathSelection> preparePathForContactSend(Contact contact) async =>
      const PathSelection(pathBytes: [], hopCount: 0, useFlood: false);

  @override
  void recordRepeaterPathResult(
    Contact contact,
    PathSelection selection,
    bool success,
    int? tripTimeMs,
  ) {}

  /// Acknowledges each request the way the radio does, tagged 1, 2, 3...
  @override
  Future<void> sendFrame(
    Uint8List data, {
    String? channelSendQueueId,
    bool expectsGenericAck = false,
    bool waitForGenericAck = false,
  }) async {
    requests.add(data);
    final sent = ByteData(10)
      ..setUint8(0, respCodeSent)
      ..setUint32(2, requests.length, Endian.little)
      ..setUint32(6, estimateMs, Endian.little);
    _frames.add(sent.buffer.asUint8List());
  }

  List<Contact> known = [];

  @override
  List<Contact> get allContactsUnfiltered => known;

  /// One neighbor for each of [keys], answering request number 1.
  void replyWith(List<int> keys) {
    final frame = ByteData(10 + 9 * keys.length)
      ..setUint8(0, pushCodeBinaryResponse)
      ..setUint32(2, 1, Endian.little)
      ..setUint16(6, keys.length, Endian.little)
      ..setUint16(8, keys.length, Endian.little);
    for (final (i, key) in keys.indexed) {
      frame.setUint32(10 + 9 * i, key);
    }
    _frames.add(frame.buffer.asUint8List());
  }

  /// One neighbor, heard 46 seconds ago, answering request number [tag].
  void reply(int tag) {
    final frame = ByteData(19)
      ..setUint8(0, pushCodeBinaryResponse)
      ..setUint32(2, tag, Endian.little)
      ..setUint16(6, 1, Endian.little)
      ..setUint16(8, 1, Endian.little)
      ..setUint32(10, 0xABCDEF12)
      ..setUint32(14, 46, Endian.little)
      ..setInt8(18, -1);
    _frames.add(frame.buffer.asUint8List());
  }
}

Uint8List _neighborsPayload({
  required int neighborCount,
  required List<({List<int> key, int lastHeard, int snrQuarterDb})> results,
}) {
  final data = BytesBuilder();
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
  late _Connector connector;

  Future<void> open(WidgetTester tester) async {
    connector = _Connector();
    addTearDown(connector.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<MeshCoreConnector>.value(
        value: connector,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: NeighborsScreen(
            repeater: Contact(
              publicKey: Uint8List(32),
              name: 'Hill',
              type: advTypeRepeater,
              pathLength: 0,
              path: Uint8List(0),
              lastSeen: DateTime(2026),
            ),
            password: '',
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> waitForRequest(WidgetTester tester, int number) async {
    for (var i = 0; i < 600 && connector.requests.length < number; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(connector.requests, hasLength(number));
  }

  final row = find.textContaining('abcdef12');

  testWidgets('a reply to an earlier attempt fills the list', (tester) async {
    await open(tester);
    await waitForRequest(tester, 2);
    connector.reply(1);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(row, findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pump(const Duration(minutes: 5));
    expect(connector.requests, hasLength(2));
  });

  testWidgets('gives up after three attempts, but still takes a late reply', (
    tester,
  ) async {
    await open(tester);
    await waitForRequest(tester, 3);
    final timedOut = find.text(_l10n.neighbors_requestTimedOut);
    for (var i = 0; i < 600 && timedOut.evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(timedOut, findsOneWidget);
    expect(connector.requests, hasLength(3));
    expect(find.byType(CircularProgressIndicator), findsNothing);

    connector.reply(3);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(row, findsOneWidget);
  });

  testWidgets('waits as long as the radio estimates', (tester) async {
    await open(tester);
    connector.estimateMs = 20000;
    await waitForRequest(tester, 2);
    await tester.pump(const Duration(seconds: 21));
    expect(connector.requests, hasLength(2));
    await tester.pump(const Duration(seconds: 2));
    expect(connector.requests, hasLength(3));
    connector.reply(3);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(row, findsOneWidget);
  });

  testWidgets('search finds neighbors by name and by key', (tester) async {
    Contact repeater(int key, String name) => Contact(
      publicKey: (ByteData(32)..setUint32(0, key)).buffer.asUint8List(),
      name: name,
      type: advTypeRepeater,
      pathLength: 0,
      path: Uint8List(0),
      lastSeen: DateTime(2026),
    );
    await open(tester);
    expect(find.byType(TextField), findsNothing);
    connector.known = [
      repeater(0x11111111, 'East Z-Repeater'),
      repeater(0x22222222, 'Z-Repeater'),
    ];
    connector.replyWith([0x11111111, 0x22222222, 0xABCDEF12]);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final east = find.text('East Z-Repeater');
    final exact = find.text('Z-Repeater');
    double top(Finder finder) => tester.getTopLeft(finder).dy;
    expect(row, findsOneWidget);
    expect(top(east), lessThan(top(exact)));

    Future<void> search(String query) async {
      await tester.enterText(find.byType(TextField), query);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    await search('zrepeater');
    expect(top(exact), lessThan(top(east)));
    expect(row, findsNothing);

    await search('abcd');
    expect(row, findsOneWidget);
    expect(exact, findsNothing);

    await search('nowhere');
    expect(find.text(_l10n.map_noResults), findsOneWidget);

    await tester.tap(find.byTooltip(_l10n.common_clearSearch));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(row, findsOneWidget);
    expect(top(east), lessThan(top(exact)));
  });

  group('parseNeighborsPayload', () {
    test('parses the companion-stripped firmware header', () {
      final payload = _neighborsPayload(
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
      final parsed = parseNeighborsPayload(Uint8List(3));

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
