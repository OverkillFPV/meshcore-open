import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/helpers/link_handler.dart';
import 'package:meshcore_open/models/custom_theme.dart';
import 'package:meshcore_open/theme/mesh_theme.dart';
import 'package:meshcore_open/utils/platform_info.dart';
import 'package:meshcore_open/widgets/mesh_ui.dart';
import 'package:meshcore_open/widgets/message_bubble_frame.dart';
import 'package:meshcore_open/widgets/translated_message_content.dart';

Iterable<InlineSpan> _spans(WidgetTester tester) {
  if (PlatformInfo.isDesktop) {
    return tester
        .widgetList<SelectableText>(find.byType(SelectableText))
        .map((w) => w.textSpan!);
  }
  return tester.widgetList<Text>(find.byType(Text)).map((w) => w.textSpan!);
}

List<double> _renderedScaleFactors(WidgetTester tester) {
  final editables = tester
      .stateList<EditableTextState>(find.byType(EditableText))
      .map((s) => s.renderEditable.textScaler.scale(16) / 16)
      .toList();
  if (editables.isNotEmpty) return editables;
  return tester
      .renderObjectList<RenderParagraph>(find.byType(RichText))
      .map((p) => p.textScaler.scale(16) / 16)
      .toList();
}

List<String> _plainTexts(WidgetTester tester) =>
    _spans(tester).map((s) => s.toPlainText()).toList();

Future<void> _pump(WidgetTester tester, TextScaler scaler) {
  return tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(textScaler: scaler),
        child: const Scaffold(
          body: TranslatedMessageContent(
            displayText: 'hello https://example.com at 37.7749, -122.4194',
            originalText: 'bonjour',
            style: TextStyle(fontSize: 16),
          ),
        ),
      ),
    ),
  );
}

Future<void> _pumpText(WidgetTester tester, String text) {
  return tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: TranslatedMessageContent(
          displayText: text,
          style: const TextStyle(fontSize: 16),
        ),
      ),
    ),
  );
}

Color? _mentionBackground(WidgetTester tester, String name) {
  final span = _spans(tester).first as TextSpan;
  return span.children!
      .whereType<TextSpan>()
      .where((s) => s.text == name)
      .first
      .style!
      .backgroundColor;
}

Future<void> _pumpSelfMention(
  WidgetTester tester,
  String text, {
  String? selfName = 'Bob',
  bool attention = false,
  bool disableAnimations = false,
}) {
  return tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: disableAnimations),
        child: Scaffold(
          body: TranslatedMessageContent(
            displayText: text,
            style: const TextStyle(fontSize: 16),
            selfMentionName: selfName,
            mentionAttention: attention,
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('message body follows the system text scale', (tester) async {
    await _pump(tester, TextScaler.noScaling);
    expect(_renderedScaleFactors(tester), everyElement(1.0));

    await _pump(tester, const TextScaler.linear(2));
    expect(_renderedScaleFactors(tester), everyElement(2.0));
  });

  testWidgets('original and translated text both scale', (tester) async {
    await _pump(tester, const TextScaler.linear(1.5));
    final factors = _renderedScaleFactors(tester);
    expect(factors, hasLength(2));
    expect(factors, everyElement(1.5));
  });

  testWidgets('original and translated text both render', (tester) async {
    await _pump(tester, TextScaler.noScaling);
    expect(_plainTexts(tester), [
      'bonjour',
      'hello https://example.com at 37.7749, -122.4194',
    ]);
  });

  testWidgets('leading mention drops the @ and brackets', (tester) async {
    await _pumpText(tester, '@[⚡ - Overkill™️] hello there');
    expect(_plainTexts(tester), ['⚡ - Overkill™️ hello there']);
  });

  testWidgets('inline mentions drop the @ and brackets', (tester) async {
    await _pumpText(tester, 'ping @[Bob] and @[Alice Mary] please');
    expect(_plainTexts(tester), ['ping Bob and Alice Mary please']);
  });

  testWidgets('mentions render in the mention style', (tester) async {
    await _pumpText(tester, 'hi @[Bob]!');
    final context = tester.element(find.byType(Scaffold));
    final primary = Theme.of(context).colorScheme.primary;
    final span = _spans(tester).first as TextSpan;
    final mention = span.children!
        .whereType<TextSpan>()
        .where((s) => s.text == 'Bob')
        .first;
    expect(mention.style?.fontWeight, FontWeight.bold);
    expect(mention.style?.color, primary);
    expect(
      mention.style?.backgroundColor,
      LinkHandler.mentionBackground(context),
      reason: 'mention should have a coloured surround',
    );
  });

  testWidgets('plain text without mentions is untouched', (tester) async {
    await _pumpText(tester, 'no mentions here');
    expect(_plainTexts(tester), ['no mentions here']);
  });

  testWidgets('own-name mention pulses its background', (tester) async {
    await _pumpSelfMention(tester, 'hi @[Bob]!');
    final start = _mentionBackground(tester, 'Bob')!;
    expect(start.a, closeTo(0.42, 0.01));
    await tester.pump(const Duration(milliseconds: 650));
    expect(_mentionBackground(tester, 'Bob')!.a, isNot(start.a));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('attention flashes the mention then settles', (tester) async {
    await _pumpSelfMention(tester, 'hey @[Bob]', attention: true);
    final flash = _mentionBackground(tester, 'Bob')!;
    expect(flash.a, greaterThan(0.8));
    await tester.pump(const Duration(milliseconds: 1800));
    await tester.pump();
    final settled = _mentionBackground(tester, 'Bob')!;
    expect(settled.a, lessThan(0.7));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('other mentions do not animate', (tester) async {
    await _pumpSelfMention(tester, 'ping @[Bob]', selfName: 'Alice');
    final start = _mentionBackground(tester, 'Bob')!;
    await tester.pump(const Duration(milliseconds: 650));
    expect(_mentionBackground(tester, 'Bob')!.a, start.a);
  });

  testWidgets('reduced motion keeps own-name mentions static', (tester) async {
    await _pumpSelfMention(tester, 'hi @[Bob]!', disableAnimations: true);
    final start = _mentionBackground(tester, 'Bob')!;
    await tester.pump(const Duration(milliseconds: 650));
    expect(_mentionBackground(tester, 'Bob')!.a, start.a);
  });

  testWidgets(
    'Escape closes the message sheet opened by a right-click on the text',
    (tester) async {
      PlatformInfo.debugIsDesktopOverride = true;
      addTearDown(() => PlatformInfo.debugIsDesktopOverride = null);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TranslatedMessageContent(
                displayText: 'The ridge trail is washed out',
                style: const TextStyle(fontSize: 16),
                onSecondaryTap: () => showMeshSheet<void>(
                  context,
                  builder: (_) => const Text('Message menu'),
                ),
              ),
            ),
          ),
        ),
      );

      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(SelectableText)),
        buttons: kSecondaryMouseButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
    },
    variant: TargetPlatformVariant.desktop(),
  );

  testWidgets(
    'coordinate style meets WCAG AA contrast across light, dark, and custom themes',
    (tester) async {
      final customForest = CustomTheme(
        id: 'forest',
        name: 'Forest',
        background: const Color(0xFF0E1A13),
        accent: const Color(0xFF4ADE80),
      );
      final themes = [
        MeshTheme.light(),
        MeshTheme.dark(),
        MeshTheme.fromCustom(customForest),
      ];

      for (final theme in themes) {
        for (final isOutgoing in [false, true]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              home: Builder(
                builder: (context) {
                  final colors = MessageBubbleColors.of(
                    context,
                    isOutgoing: isOutgoing,
                  );
                  final coordStyle = LinkHandler.defaultCoordinateStyle(
                    context,
                    TextStyle(color: colors.text, fontSize: 14),
                    backgroundColor: colors.background,
                  );
                  expect(coordStyle.decoration, TextDecoration.underline);
                  expect(
                    meshContrastRatio(coordStyle.color!, colors.background),
                    greaterThanOrEqualTo(4.5),
                  );
                  return const SizedBox.shrink();
                },
              ),
            ),
          );
        }
      }
    },
  );
}
