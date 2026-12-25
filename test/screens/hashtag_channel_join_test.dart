import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:provider/single_child_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:meshcore_open/connector/meshcore_connector.dart';
import 'package:meshcore_open/helpers/hashtag_channel.dart';
import 'package:meshcore_open/helpers/utf8_length_limiter.dart';
import 'package:meshcore_open/l10n/app_localizations.dart';
import 'package:meshcore_open/models/channel.dart';
import 'package:meshcore_open/models/community.dart';
import 'package:meshcore_open/review_mode/review_frames.dart';
import 'package:meshcore_open/review_mode/review_radio.dart';
import 'package:meshcore_open/screens/channel_chat_screen.dart';
import 'package:meshcore_open/services/app_debug_log_service.dart';
import 'package:meshcore_open/services/app_settings_service.dart';
import 'package:meshcore_open/services/ble_debug_log_service.dart';
import 'package:meshcore_open/services/chat_text_scale_service.dart';
import 'package:meshcore_open/services/image_codec_service.dart';
import 'package:meshcore_open/services/map_tile_cache_service.dart';
import 'package:meshcore_open/services/message_retry_service.dart';
import 'package:meshcore_open/services/path_history_service.dart';
import 'package:meshcore_open/services/received_image_store.dart';
import 'package:meshcore_open/services/storage_service.dart';
import 'package:meshcore_open/services/timeout_prediction_service.dart';
import 'package:meshcore_open/services/translation_service.dart';
import 'package:meshcore_open/services/ui_view_state_service.dart';
import 'package:meshcore_open/storage/community_store.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:meshcore_open/theme/mesh_theme.dart';
import 'package:meshcore_open/utils/platform_info.dart';

final _l10n = lookupAppLocalizations(const Locale('en'));

(MeshCoreConnector, List<SingleChildWidget>, List<ChangeNotifier>)? _shared;

/// Review connector whose link can be reported down without tearing the
/// session down. A real [MeshCoreConnector.disconnect] waits on notification
/// and history cleanup that does not complete under the widget-test clock.
class _TestConnector extends MeshCoreConnector {
  bool linkUp = true;

  @override
  bool get isConnected => linkUp && super.isConnected;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final tempDir = Directory.systemTemp.createTempSync('hashtag_channel_join');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async => tempDir.path,
      );

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
  });

  setUp(() {
    PlatformInfo.debugIsDesktopOverride = false;
  });

  tearDown(() {
    PlatformInfo.debugIsDesktopOverride = null;
  });

  tearDownAll(() async {
    // Closing the shared connector releases the SQLite handles that lock the
    // temp directory on Windows.
    for (final service in _shared?.$3 ?? const <ChangeNotifier>[]) {
      service.dispose();
    }
    _shared?.$1.dispose();
    _shared = null;
    await Future<void>.delayed(const Duration(milliseconds: 250));
    // On Windows the SQLite handle can outlive dispose by a moment.
    for (var i = 0; i < 20; i++) {
      try {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
        return;
      } on FileSystemException {
        sleep(const Duration(milliseconds: 100));
      }
    }
    // Windows keeps a handle on the tile-cache SQLite file after dispose;
    // clean what can be cleaned and leave the handle's file to the OS temp.
    if (tempDir.existsSync()) {
      for (final entity in tempDir.listSync(recursive: true)) {
        try {
          entity.deleteSync(recursive: true);
        } on FileSystemException {
          // Still locked; leave it for the OS to reclaim.
        }
      }
      try {
        tempDir.deleteSync();
      } on FileSystemException {
        // Non-empty while the handle is open.
      }
    }
  });

  testWidgets('tapping #testing in a public channel joins that hashtag', (
    tester,
  ) async {
    final (connector, providers, _) = await _session(tester);
    final channel = connector.channels.firstWhere((c) => c.name == 'Public');
    await _showMessage(
      tester,
      connector,
      providers,
      channel,
      'Anyone around for #testing tonight?',
    );

    await tester.tapAt(findSpanOffset(tester, '#testing'));
    await _settle(tester);
    expect(find.text(_l10n.chat_joinHashtagTitle('testing')), findsOneWidget);
    expect(find.text(_l10n.chat_joinHashtagPublicBody), findsOneWidget);

    await tester.tap(find.text(_l10n.chat_joinHashtagAction));
    await _flushUntil(
      tester,
      () => connector.channels.any((c) => c.name == '#testing'),
    );
    // The name lands in the channel list while the radio is still answering
    // the rest of the refresh. The chat for it opens after that refresh.
    await _flushUntil(
      tester,
      () => find.text('#testing').evaluate().isNotEmpty,
    );
    await _settle(tester);

    expect(
      connector.channels.map((c) => c.name),
      contains('#testing'),
      reason: 'channel sync did not publish #testing',
    );
    final created = connector.channels.firstWhere((c) => c.name == '#testing');
    expect(created.psk, Channel.derivePskFromHashtag('testing'));
    expect(find.text('#testing'), findsWidgets);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text(_l10n.channels_channelAdded('#testing')), findsOneWidget);
    await _tearDown(tester);
  });

  testWidgets('a hashtag in a community channel joins that community', (
    tester,
  ) async {
    final (connector, providers, _) = await _session(tester);
    final community = Community.create(id: 'trail-club', name: 'Trail Club');
    final store = CommunityStore()..setPublicKeyHex = connector.storageKeyHex;
    await tester.runAsync(() async {
      await store.addCommunity(community);
      await connector.setChannel(
        _freeSlot(connector),
        fitRadioName(community.name, _l10n.channels_public),
        community.deriveCommunityPublicPsk(),
      );
    });
    final source = connector.channels.firstWhere(
      (c) =>
          c.pskHex ==
          Channel.formatPskHex(community.deriveCommunityPublicPsk()),
    );
    await _showMessage(
      tester,
      connector,
      providers,
      source,
      'The hike chat is #testing',
      waitForHistory: false,
    );

    await tester.tapAt(findSpanOffset(tester, '#testing'));
    await _settle(tester);
    expect(find.text(_l10n.chat_joinHashtagTitle('testing')), findsOneWidget);
    expect(
      find.text(_l10n.chat_joinHashtagCommunityBody('Trail Club')),
      findsOneWidget,
    );
    expect(find.text(_l10n.chat_joinHashtagPublicBody), findsNothing);

    await tester.tap(find.text(_l10n.chat_joinHashtagAction));
    await _flushUntil(
      tester,
      () => connector.channels.any((c) => c.name == 'Trail Club #testing'),
    );
    await _flushUntil(
      tester,
      () => find.text('Trail Club #testing').evaluate().isNotEmpty,
    );
    await _settle(tester);
    expect(
      connector.channels.map((c) => c.name),
      contains('Trail Club #testing'),
      reason: 'channel sync did not publish the community hashtag',
    );

    final created = connector.channels.firstWhere(
      (c) => c.name == 'Trail Club #testing',
    );
    expect(created.psk, community.deriveCommunityHashtagPsk('testing'));
    expect(created.psk, isNot(Channel.derivePskFromHashtag('testing')));
    await _flushUntil(
      tester,
      () => find.text('Trail Club #testing').evaluate().isNotEmpty,
    );
    expect(find.text('Trail Club #testing'), findsWidgets);
    await _tearDown(tester);
  });

  testWidgets('an existing hashtag channel opens without asking', (
    tester,
  ) async {
    final (connector, providers, _) = await _session(tester);
    final spec = HashtagChannelSpec.fromTag('ridge')!;
    final before = connector.channels.length;
    await tester.runAsync(
      () => connector.setChannel(_freeSlot(connector), spec.name, spec.psk),
    );
    expect(connector.channels.where((c) => c.name == '#ridge'), hasLength(1));
    final channel = connector.channels.firstWhere((c) => c.name == 'Public');
    await _showMessage(
      tester,
      connector,
      providers,
      channel,
      'Already on #ridge',
    );
    final ridge = connector.channels.firstWhere((c) => c.name == '#ridge');
    connector.handleFrameForTest(
      ReviewFrames.channelMessage(
        channelIndex: ridge.index,
        sender: 'Maya',
        message: 'Unread on the ridge',
        timestampSecs: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      ),
    );
    await _waitUntil(
      tester,
      () => connector
          .getChannelMessages(ridge)
          .any((m) => m.text == 'Unread on the ridge'),
    );
    expect(connector.getUnreadCountForChannelIndex(ridge.index), 1);

    await tester.tapAt(findSpanOffset(tester, '#ridge'));
    await _pumpUntil(tester, () => find.text('#ridge').evaluate().isNotEmpty);

    expect(find.text(_l10n.chat_joinHashtagTitle('ridge')), findsNothing);
    expect(connector.channels.where((c) => c.name == '#ridge'), hasLength(1));
    expect(connector.channels.length, before + 1);
    expect(find.text('#ridge'), findsWidgets);
    final opened = tester
        .widgetList<ChannelChatScreen>(find.byType(ChannelChatScreen))
        .lastWhere((screen) => screen.channel.name == '#ridge');
    expect(opened.initialUnreadCount, 1);
    expect(connector.getUnreadCountForChannelIndex(ridge.index), 0);
    await _tearDown(tester);
  });

  testWidgets('a hashtag tap while disconnected explains and does not join', (
    tester,
  ) async {
    final (connector, providers, _) = await _session(tester);
    final channel = connector.channels.firstWhere((c) => c.name == 'Public');
    await _showMessage(
      tester,
      connector,
      providers,
      channel,
      'See you on #lantern',
    );
    (connector as _TestConnector).linkUp = false;
    await _settle(tester);
    expect(connector.isConnected, isFalse);
    expect(find.textContaining('#lantern', findRichText: true), findsWidgets);

    await tester.tapAt(findSpanOffset(tester, '#lantern'));
    await _settle(tester);

    expect(find.text(_l10n.settings_notConnectedError), findsOneWidget);
    expect(find.text(_l10n.chat_joinHashtagTitle('lantern')), findsNothing);
    expect(connector.channels.any((c) => c.name == '#lantern'), isFalse);
    await _tearDown(tester);
  });
}

Offset findSpanOffset(WidgetTester tester, String target) {
  for (final render in tester.renderObjectList<RenderParagraph>(
    find.byType(RichText),
  )) {
    final plain = render.text.toPlainText();
    final idx = plain.indexOf(target);
    if (idx < 0) continue;
    final boxes = render.getBoxesForSelection(
      TextSelection(baseOffset: idx, extentOffset: idx + target.length),
    );
    if (boxes.isEmpty) continue;
    return render.localToGlobal(boxes.first.toRect().center);
  }
  for (final state in tester.stateList<EditableTextState>(
    find.byType(EditableText),
  )) {
    final editable = state.renderEditable;
    final plain = editable.plainText;
    final idx = plain.indexOf(target);
    if (idx < 0) continue;
    final boxes = editable.getEndpointsForSelection(
      TextSelection(baseOffset: idx, extentOffset: idx + target.length),
    );
    if (boxes.isEmpty) continue;
    final first = boxes.first.point;
    final last = boxes.last.point;
    return editable.localToGlobal(
      Offset((first.dx + last.dx) / 2, first.dy - 6),
    );
  }
  fail('Could not locate "$target"');
}

int _freeSlot(MeshCoreConnector connector) {
  final used = connector.channels.map((channel) => channel.index).toSet();
  for (var i = 0; i < connector.maxChannels; i++) {
    if (!used.contains(i)) return i;
  }
  fail('No free channel slot');
}

Future<void> _showMessage(
  WidgetTester tester,
  MeshCoreConnector connector,
  List<SingleChildWidget> providers,
  Channel channel,
  String message, {
  bool waitForHistory = true,
}) async {
  if (waitForHistory) {
    await _waitUntil(
      tester,
      () => connector.getChannelMessages(channel).isNotEmpty,
    );
  }
  connector.handleFrameForTest(
    ReviewFrames.channelMessage(
      channelIndex: channel.index,
      sender: 'Maya',
      message: message,
      timestampSecs: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    ),
  );
  await _waitUntil(
    tester,
    () => connector.getChannelMessages(channel).any((m) => m.text == message),
  );
  await _pump(tester, providers, ChannelChatScreen(channel: channel));
  expect(find.textContaining(message, findRichText: true), findsWidgets);
}

Future<(MeshCoreConnector, List<SingleChildWidget>, List<ChangeNotifier>)>
_session(WidgetTester tester) async {
  return _shared ??= await _connect(tester);
}

Future<void> _waitUntil(WidgetTester tester, bool Function() done) async {
  await tester.runAsync(() async {
    final end = DateTime.now().add(const Duration(seconds: 8));
    while (!done() && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
  });
}

/// Advances both the test clock and real async. Review-radio replies are
/// zero-delay timers, and the channel-sync timeout lives on the test clock,
/// so neither a pump loop nor [WidgetTester.runAsync] alone finishes a sync
/// that a button tap started.
Future<void> _flushUntil(WidgetTester tester, bool Function() done) async {
  final end = DateTime.now().add(const Duration(seconds: 20));
  while (!done() && DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
  }
}

Future<void> _pumpUntil(WidgetTester tester, bool Function() done) async {
  final end = DateTime.now().add(const Duration(seconds: 15));
  while (!done() && DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  await _settle(tester);
}

Future<void> _pump(
  WidgetTester tester,
  List<SingleChildWidget> providers,
  Widget home,
) async {
  await tester.pumpWidget(
    MultiProvider(
      providers: providers,
      child: MaterialApp(
        theme: MeshTheme.light(),
        locale: const Locale('en'),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: home,
      ),
    ),
  );
  await _settle(tester);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _tearDown(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 200));
}

Future<(MeshCoreConnector, List<SingleChildWidget>, List<ChangeNotifier>)>
_connect(WidgetTester tester) async {
  final storage = StorageService();
  final connector = _TestConnector();
  final retry = MessageRetryService();
  final settings = AppSettingsService();
  final translation = TranslationService(settings);
  await tester.runAsync(() async {
    await settings.loadSettings();
    connector.initialize(
      retryService: retry,
      pathHistoryService: PathHistoryService(storage),
      appSettingsService: settings,
      translationService: translation,
    );
    connector.reviewRadioFactoryForTest = () => ReviewRadio(
      scheduledMessageInterval: const Duration(hours: 1),
      ackDelay: const Duration(hours: 1),
      replyDelay: const Duration(hours: 1),
    );
    connector.channelSyncTimeoutMs = 100;
    await connector.connectReview();
    final end = DateTime.now().add(const Duration(seconds: 8));
    while ((connector.contacts.isEmpty || connector.channels.isEmpty) &&
        DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });
  expect(connector.channels, isNotEmpty);

  final paths = PathHistoryService(storage);
  final bleDebug = BleDebugLogService();
  final appDebug = AppDebugLogService();
  final textScale = ChatTextScaleService();
  final viewState = UiViewStateService();
  final tiles = MapTileCacheService(appSettingsService: settings);
  final timeouts = TimeoutPredictionService(storage);
  final codec = ImageCodecService(settings);
  final imageStore = ReceivedImageStore();

  return (
    connector,
    <SingleChildWidget>[
      ChangeNotifierProvider<MeshCoreConnector>.value(value: connector),
      ChangeNotifierProvider.value(value: retry),
      ChangeNotifierProvider.value(value: paths),
      ChangeNotifierProvider.value(value: settings),
      ChangeNotifierProvider.value(value: bleDebug),
      ChangeNotifierProvider.value(value: appDebug),
      ChangeNotifierProvider.value(value: textScale),
      ChangeNotifierProvider.value(value: translation),
      ChangeNotifierProvider.value(value: viewState),
      Provider.value(value: storage),
      ChangeNotifierProvider.value(value: tiles),
      ChangeNotifierProvider.value(value: timeouts),
      ChangeNotifierProvider.value(value: codec),
      ChangeNotifierProvider.value(value: imageStore),
    ],
    [
      paths,
      bleDebug,
      appDebug,
      textScale,
      viewState,
      tiles,
      timeouts,
      codec,
      imageStore,
      settings,
      retry,
    ],
  );
}
