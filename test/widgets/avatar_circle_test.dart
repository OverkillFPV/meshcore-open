import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/widgets/mesh_ui.dart';

void main() {
  Future<void> pumpAvatar(WidgetTester tester, String name) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AvatarCircle(name: name, size: 40)),
      ),
    );
  }

  testWidgets('emoji is skipped when the name has words', (tester) async {
    await pumpAvatar(tester, '\u{1F431}Node');
    expect(find.text('NO'), findsOneWidget);
  });

  testWidgets('shows the emoji alone when the name has no letters', (
    tester,
  ) async {
    await pumpAvatar(tester, '\u{1F431}');
    expect(find.text('\u{1F431}'), findsOneWidget);
  });

  testWidgets('one-word names show the first two characters', (tester) async {
    await pumpAvatar(tester, 'vk2');
    expect(find.text('VK'), findsOneWidget);
  });

  testWidgets('multi-word names use the first letter of the first two words', (
    tester,
  ) async {
    await pumpAvatar(tester, 'Zed Alpha');
    expect(find.text('ZA'), findsOneWidget);
  });

  testWidgets('names with nothing usable fall back to the person icon', (
    tester,
  ) async {
    await pumpAvatar(tester, '   ');
    expect(find.byIcon(Icons.person_outline), findsOneWidget);
  });
}
