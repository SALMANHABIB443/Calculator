/// The media session behind the audio notification (FEAT-SEC-010).
///
/// These cover the two things the handler exists to get right: mirroring the
/// one playback session onto the state the system notification draws from, and
/// forwarding the notification's transport buttons back. The regression that
/// prompted them is named in place — a `systemActions` set holding only `seek`
/// is why the popup showed no pause or skip buttons on Android 13 and up.
library;

import 'package:audio_service/audio_service.dart';
import 'package:calculator/features/secret/audio/data/shared_preferences_vault_audio_repository.dart';
import 'package:calculator/features/secret/audio/domain/vault_audio.dart';
import 'package:calculator/features/secret/audio/player/audio_engine.dart';
import 'package:calculator/features/secret/audio/player/vault_audio_handler.dart';
import 'package:calculator/features/secret/audio/player/vault_audio_playback.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/vault_audio.dart';

void main() {
  late FakeVaultAudioEngine engine;
  late ProviderContainer container;
  late VaultAudioHandler handler;
  late InMemoryVaultAudioRepository repository;

  /// Two tracks, both with real bytes behind them so `_load` can decrypt.
  Future<void> setUpSession() async {
    final store = InMemoryVaultAudioStore(harnessVaultCipher());
    await seedAudioBytes(store, 'a.bin', 'first track bytes');
    await seedAudioBytes(store, 'b.bin', 'second track bytes');
    repository = InMemoryVaultAudioRepository(
      audios: <VaultAudio>[
        seededAudio(id: 'a', fileName: 'First.mp3'),
        seededAudio(id: 'b', fileName: 'Second.mp3'),
      ],
    );
    container = ProviderContainer(
      overrides: vaultAudioOverrides(
        repository: repository,
        store: store,
        engineFactory: () => engine,
      ),
    );
    // The handler subscribes in its constructor, so it must exist before the
    // session is seeded — the same order `AudioService.init` uses on a phone.
    handler = VaultAudioHandler(container);
  }

  setUp(() {
    engine = FakeVaultAudioEngine();
  });

  tearDown(() {
    handler.dispose();
    container.dispose();
  });

  test('a playing session reaches the system as queue, item, and ready state',
      () async {
    await setUpSession();
    final tracks = await repository.loadAudios();
    await container
        .read(vaultAudioPlaybackProvider.notifier)
        .playFromList(tracks, 0);

    expect(handler.queue.value.map((e) => e.id), <String>['a', 'b']);
    expect(handler.mediaItem.value?.id, 'a');
    expect(handler.mediaItem.value?.title, 'First.mp3');

    final state = handler.playbackState.value;
    expect(state.playing, isTrue);
    expect(state.processingState, AudioProcessingState.ready);
    expect(state.queueIndex, 0);
  });

  test('an empty session reads as idle, not as an error', () async {
    await setUpSession();
    final state = handler.playbackState.value;
    expect(state.processingState, AudioProcessingState.idle);
    expect(state.playing, isFalse);
    expect(handler.mediaItem.value, isNull);
    expect(handler.queue.value, isEmpty);
  });

  test('the popup advertises the full transport, not just a seek', () async {
    await setUpSession();
    final tracks = await repository.loadAudios();
    await container
        .read(vaultAudioPlaybackProvider.notifier)
        .playFromList(tracks, 0);

    // Android 13 and up derives the media player's own buttons from
    // systemActions. A set holding only `seek` is why the popup used to show
    // no pause and no skip at all.
    final systemActions = handler.playbackState.value.systemActions;
    expect(systemActions, contains(MediaAction.play));
    expect(systemActions, contains(MediaAction.pause));
    expect(systemActions, contains(MediaAction.skipToNext));
    expect(systemActions, contains(MediaAction.skipToPrevious));
    expect(systemActions, contains(MediaAction.seek));
    expect(systemActions, contains(MediaAction.stop));

    // Below Android 13 the buttons come from the controls and their compact
    // indices, so both must line up: previous, the play/pause pair, next.
    final controls = handler.playbackState.value.controls;
    expect(controls.map((c) => c.action).toList(), <MediaAction>[
      MediaAction.skipToPrevious,
      MediaAction.pause,
      MediaAction.skipToNext,
      MediaAction.stop,
    ]);
    expect(handler.playbackState.value.androidCompactActionIndices,
        <int>[0, 1, 2]);
  });

  test('paused, the control swaps to play and the state stops', () async {
    await setUpSession();
    final tracks = await repository.loadAudios();
    final playback = container.read(vaultAudioPlaybackProvider.notifier);
    await playback.playFromList(tracks, 0);
    await playback.pause();

    final state = handler.playbackState.value;
    expect(state.playing, isFalse);
    expect(state.controls.map((c) => c.action), contains(MediaAction.play));
    expect(state.controls.map((c) => c.action), isNot(contains(MediaAction.pause)));
    // Paused is a resting state, not a teardown: the session stays ready so
    // the notification can still offer a resume.
    expect(state.processingState, AudioProcessingState.ready);
    expect(handler.mediaItem.value?.id, 'a',
        reason: 'a pause keeps the track, it does not clear it');
  });

  test('stop clears the session so the notification can be dismissed', () async {
    await setUpSession();
    final tracks = await repository.loadAudios();
    final playback = container.read(vaultAudioPlaybackProvider.notifier);
    await playback.playFromList(tracks, 0);

    await handler.stop();

    final state = handler.playbackState.value;
    expect(state.processingState, AudioProcessingState.idle,
        reason: 'idle is what makes audio_service cancel the notification');
    expect(state.playing, isFalse);
    expect(handler.mediaItem.value, isNull);
    expect(handler.queue.value, isEmpty);
    expect(container.read(vaultAudioPlaybackProvider).hasQueue, isFalse,
        reason: 'a cleared session leaves nothing half-playing behind the popup');
  });

  test('stop is safe before anything is queued', () async {
    await setUpSession();
    await handler.stop();
    expect(handler.playbackState.value.processingState,
        AudioProcessingState.idle);
  });

  test('the queue is not re-sent on every position tick', () async {
    await setUpSession();
    final tracks = await repository.loadAudios();
    final playback = container.read(vaultAudioPlaybackProvider.notifier);
    await playback.playFromList(tracks, 0);

    var queueEmissions = 0;
    final sub = handler.queue.listen((_) => queueEmissions++);
    await Future<void>.delayed(Duration.zero);
    final baseline = queueEmissions;

    // A position tick changes the playback state, so _sync runs — but the
    // queue it describes is the same one, so it must not cross again.
    await playback.seekTo(const Duration(seconds: 5));
    await playback.seekTo(const Duration(seconds: 10));
    await Future<void>.delayed(Duration.zero);
    expect(queueEmissions, baseline,
        reason: 'the queue did not change, so it was not re-sent');

    // Changing the queue is what pushes it.
    await playback.addToQueue(<VaultAudio>[seededAudio(id: 'c', fileName: 'Third.mp3')]);
    await Future<void>.delayed(Duration.zero);
    expect(handler.queue.value.map((e) => e.id), <String>['a', 'b', 'c']);
    await sub.cancel();
  });
}
