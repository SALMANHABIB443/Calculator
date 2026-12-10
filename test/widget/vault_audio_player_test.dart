/// The in-app full player over the one playback session (FEAT-SEC-010).
///
/// The screen owns no engine and no queue, so these tests drive it through the
/// real session with a [FakeVaultAudioEngine] — a tap must move the session,
/// and the session must redraw the transport. The decrypt that plays a track
/// still round-trips byte-for-byte, but through the suite's fake-async-safe
/// cipher: the real one reports from a background isolate the fake clock
/// never flushes (the real isolate hop is exercised by the unit suites).
library;

import 'package:calculator/features/secret/audio/data/shared_preferences_vault_audio_repository.dart';
import 'package:calculator/features/secret/audio/domain/vault_audio.dart';
import 'package:calculator/features/secret/audio/player/audio_engine.dart';
import 'package:calculator/features/secret/audio/player/vault_audio_player_screen.dart';
import 'package:calculator/features/secret/audio/player/vault_audio_playback.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/vault_audio.dart';
import '../support/vault_documents.dart' show NoopVaultDocumentCipher;

void main() {
  late FakeVaultAudioEngine engine;
  late ProviderContainer container;

  /// Pumps the player pushed over a placeholder host, so it can be popped.
  ///
  /// The session is built the same way `VaultAudioPlayerScreen.open` builds it
  /// — `playFromList` at index 0 — so the test starts on the first track with
  /// the fake engine playing.
  Future<void> pumpPlayer(WidgetTester tester, {bool push = false}) async {
    engine = FakeVaultAudioEngine()..fakeDuration = const Duration(minutes: 3);
    final store = InMemoryVaultAudioStore(NoopVaultDocumentCipher());
    await seedAudioBytes(store, 'a.bin', 'first track bytes');
    await seedAudioBytes(store, 'b.bin', 'second track bytes');
    final repository = InMemoryVaultAudioRepository(
      audios: <VaultAudio>[
        seededAudio(id: 'a', fileName: 'First.mp3', durationMs: 180000),
        seededAudio(id: 'b', fileName: 'Second.mp3', durationMs: 180000),
      ],
    );
    container = ProviderContainer(
      overrides: vaultAudioOverrides(
        repository: repository,
        store: store,
        engineFactory: () => engine,
        cipher: NoopVaultDocumentCipher(),
      ),
    );
    addTearDown(container.dispose);
    await container
        .read(vaultAudioPlaybackProvider.notifier)
        .playFromList(await repository.loadAudios(), 0);

    final Widget home = push
        ? Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const VaultAudioPlayerScreen(),
                  ),
                ),
                child: const Text('open-player'),
              ),
            ),
          )
        : const VaultAudioPlayerScreen();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: home),
      ),
    );
    if (push) {
      await tester.tap(find.text('open-player'));
      await tester.pumpAndSettle();
    } else {
      await tester.pumpAndSettle();
    }
  }

  testWidgets('the player shows the session: current track, duration, queue',
      (tester) async {
    await pumpPlayer(tester);

    expect(find.byKey(const Key('vault-audio-player')), findsOneWidget);
    expect(find.text('First.mp3'), findsWidgets);
    // The seek bar reads the duration the engine reported.
    final seek = tester.widget<Slider>(
      find.byKey(const Key('vault-audio-seek')),
    );
    expect(seek.max, const Duration(minutes: 3).inMilliseconds.toDouble());
    // Playing, so the play button offers a pause.
    expect(
      _iconOf(tester, const Key('vault-audio-play-pause')),
      Icons.pause,
    );
    // The current track is titled up top. The scrolling title draws two
    // copies while it loops, so scope the check to that widget; Up Next
    // excludes the current track, so no row carries this name.
    expect(
      find.descendant(
        of: find.byKey(const Key('vault-audio-title')),
        matching: find.text('First.mp3'),
      ),
      findsWidgets,
    );
    await tester.scrollUntilVisible(find.text('Second.mp3'), 200,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('Second.mp3'), findsOneWidget);
  });

  testWidgets('play/pause toggles the session, and the button follows it',
      (tester) async {
    await pumpPlayer(tester);

    await tester.tap(find.byKey(const Key('vault-audio-play-pause')));
    await tester.pumpAndSettle();
    expect(container.read(vaultAudioPlaybackProvider).playing, isFalse);
    expect(
      _iconOf(tester, const Key('vault-audio-play-pause')),
      Icons.play_arrow,
      reason: 'paused, the button must offer a play',
    );

    await tester.tap(find.byKey(const Key('vault-audio-play-pause')));
    await tester.pumpAndSettle();
    expect(container.read(vaultAudioPlaybackProvider).playing, isTrue);
    expect(_iconOf(tester, const Key('vault-audio-play-pause')), Icons.pause);
  });

  testWidgets('next and previous move the cursor through the queue',
      (tester) async {
    await pumpPlayer(tester);
    expect(container.read(vaultAudioPlaybackProvider).currentId, 'a');

    await tester.tap(find.byKey(const Key('vault-audio-next')));
    await tester.pumpAndSettle();
    expect(container.read(vaultAudioPlaybackProvider).currentId, 'b');

    await tester.tap(find.byKey(const Key('vault-audio-next')));
    await tester.pumpAndSettle();
    // Off the end with repeat off: the session parks rather than wrapping.
    expect(container.read(vaultAudioPlaybackProvider).playing, isFalse);
    expect(container.read(vaultAudioPlaybackProvider).currentId, 'b');

    await tester.tap(find.byKey(const Key('vault-audio-prev')));
    await tester.pumpAndSettle();
    expect(container.read(vaultAudioPlaybackProvider).currentId, 'a');
  });

  testWidgets('the session outlives the page: popping does not stop playback',
      (tester) async {
    await pumpPlayer(tester, push: true);
    expect(container.read(vaultAudioPlaybackProvider).playing, isTrue);

    // Pop the player. The sound must keep going: the session, not the page,
    // owns the engine, so leaving the player is not a stop.
    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('vault-audio-player')), findsNothing);
    expect(find.text('open-player'), findsOneWidget,
        reason: 'the host is back underneath');
    expect(container.read(vaultAudioPlaybackProvider).playing, isTrue,
        reason: 'popping the player must not stop playback');
    expect(container.read(vaultAudioPlaybackProvider).currentId, 'a');
  });
}

/// The icon inside the [IconButton] at [key], as drawn.
IconData? _iconOf(WidgetTester tester, Key key) {
  final button = tester.widget<IconButton>(find.byKey(key));
  final icon = button.icon;
  return icon is Icon ? icon.icon : null;
}
