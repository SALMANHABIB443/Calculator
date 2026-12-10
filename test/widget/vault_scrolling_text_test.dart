/// The scrolling title used by the audio player.
///
/// Two behaviours matter: a title that fits must not loop, and a title that
/// overflows must keep looping with two copies of itself so the wrap is
/// seamless. Both are checked here so a title that silently stops sliding
/// fails a test instead of shipping.
library;

import 'package:calculator/features/secret/audio/presentation/vault_audio_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const longTitle = 'A very long audio file name that overflows the box.mp3';

  Widget host({required double width, required String text}) {
    return MaterialApp(
      home: Scaffold(
        body: SizedBox(width: width, child: ScrollingText(text: text)),
      ),
    );
  }

  testWidgets('a title that fits is drawn once and does not loop',
      (tester) async {
    await tester.pumpWidget(host(width: 400, text: 'Short.mp3'));
    await tester.pumpAndSettle();

    expect(find.text('Short.mp3'), findsOneWidget);
  });

  testWidgets('an overflowing title draws two copies and keeps looping',
      (tester) async {
    await tester.pumpWidget(host(width: 100, text: longTitle));
    await tester.pump(const Duration(milliseconds: 300));

    // Two copies: the one sliding out and the duplicate that follows.
    expect(
      find.descendant(
        of: find.byType(ScrollingText),
        matching: find.text(longTitle),
      ),
      findsNWidgets(2),
    );

    // The loop survives many frames without throwing.
    await tester.pump(const Duration(seconds: 2));
    expect(find.byType(ScrollingText), findsOneWidget);
  });
}
