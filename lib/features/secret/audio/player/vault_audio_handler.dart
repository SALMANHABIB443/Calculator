import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/vault_audio.dart';
import 'audio_engine.dart' show RepeatMode;
import 'vault_audio_playback.dart';

/// Bridges the app's one playback session to Android's media session.
///
/// The session itself lives in [VaultAudioPlaybackController], which owns the
/// engine and the queue; this class only mirrors that state onto
/// [playbackState], [mediaItem], and [queue] so the system notification and
/// lock screen can draw it, and forwards their transport commands back. The
/// separation is deliberate: playback works identically when this handler is
/// never built (web, tests), and the handler holds no sound of its own.
class VaultAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler {
  VaultAudioHandler(this._container) {
    _subscription = _container.listen<VaultAudioPlaybackState>(
      vaultAudioPlaybackProvider,
      (previous, next) => _sync(next),
      fireImmediately: true,
    );
  }

  final ProviderContainer _container;
  ProviderSubscription<VaultAudioPlaybackState>? _subscription;

  /// The queue's ids as last sent, and the current item as last sent.
  ///
  /// Both are held so the position tick — which fires several times a second —
  /// cannot re-send an unchanged queue across the platform channel. audio_service
  /// builds the whole notification's action list from [PlaybackState.controls],
  /// so a control added here shows up as a button; a queue re-sent here shows up
  /// as pointless work.
  List<String>? _queueIds;
  MediaItem? _lastMediaItem;

  VaultAudioPlaybackController get _playback =>
      _container.read(vaultAudioPlaybackProvider.notifier);

  void dispose() {
    _subscription?.close();
    _subscription = null;
  }

  void _sync(VaultAudioPlaybackState state) {
    _syncQueue(state);

    final current = state.current;
    final item = current == null ? null : _mediaItem(current, state.duration);
    if (item != _lastMediaItem) {
      _lastMediaItem = item;
      mediaItem.add(item);
    }

    playbackState.add(
      PlaybackState(
        controls: <MediaControl>[
          MediaControl.skipToPrevious,
          if (state.playing) MediaControl.pause else MediaControl.play,
          MediaControl.skipToNext,
          // The way out. An `androidNotificationOngoing` notification is
          // pinned and cannot be swiped away, so without a stop control the
          // popup has no button that dismisses it.
          MediaControl.stop,
        ],
        // Declared actions, not just controls: on Android 13 and up the system
        // media player derives its own buttons from this set rather than from
        // the notification's compact row, and a set holding only `seek` is why
        // the popup used to show no pause or skip buttons at all.
        systemActions: const <MediaAction>{
          MediaAction.play,
          MediaAction.pause,
          MediaAction.seek,
          MediaAction.skipToNext,
          MediaAction.skipToPrevious,
          MediaAction.stop,
        },
        androidCompactActionIndices: const <int>[0, 1, 2],
        processingState: state.error != null
            ? AudioProcessingState.error
            : state.loading
            ? AudioProcessingState.buffering
            : state.hasQueue
            ? AudioProcessingState.ready
            : AudioProcessingState.idle,
        playing: state.playing,
        updatePosition: state.position,
        bufferedPosition: state.duration ?? state.position,
        queueIndex: state.hasQueue ? _playback.currentIndex : null,
        repeatMode: _repeatMode(state.repeat),
        shuffleMode: state.shuffled
            ? AudioServiceShuffleMode.all
            : AudioServiceShuffleMode.none,
        errorMessage: state.error,
      ),
    );
  }

  /// Mirrors the queue only when it actually changed.
  ///
  /// [playbackState] moves with every position tick; pushing the whole queue
  /// each time would push every track's metadata across the channel several
  /// times a second for a list the system already holds.
  void _syncQueue(VaultAudioPlaybackState state) {
    final ids = <String>[for (final audio in state.playOrder) audio.id];
    final previous = _queueIds;
    if (previous != null && previous.length == ids.length) {
      var same = true;
      for (var i = 0; i < ids.length; i++) {
        if (previous[i] != ids[i]) {
          same = false;
          break;
        }
      }
      if (same) return;
    }
    _queueIds = ids;
    queue.add(<MediaItem>[
      for (final audio in state.playOrder)
        _mediaItem(
          audio,
          audio.id == state.currentId ? state.duration : null,
        ),
    ]);
  }

  MediaItem _mediaItem(VaultAudio audio, [Duration? liveDuration]) {
    // Prefer the live measured duration over the stored guess: the stored
    // value is null until the first play measures it, and the system UI
    // shows "unknown length" until this reports back.
    final Duration? duration = (liveDuration ??
        (audio.durationMs == null
            ? null
            : Duration(milliseconds: audio.durationMs!)));
    return MediaItem(
      id: audio.id,
      title: audio.fileName,
      album: 'Private audio vault',
      artist: audio.effectiveType.label,
      duration: duration,
      extras: <String, dynamic>{'extension': audio.extensionLabel},
    );
  }

  static AudioServiceRepeatMode _repeatMode(RepeatMode mode) {
    return switch (mode) {
      RepeatMode.off => AudioServiceRepeatMode.none,
      RepeatMode.all => AudioServiceRepeatMode.all,
      RepeatMode.one => AudioServiceRepeatMode.one,
    };
  }

  @override
  Future<void> play() => _playback.play();

  @override
  Future<void> pause() => _playback.pause();

  /// Stops playback and tears the media notification down.
  ///
  /// This is what the notification's stop button and its close (X) action
  /// reach. Unlike a swipe on an ongoing notification — which Android
  /// ignores while the service is in the foreground — clearing the session
  /// drops the processing state to idle, which is audio_service's signal to
  /// stop the service and cancel the notification. The queue is emptied too,
  /// so nothing is left half-playing behind a popup the user already closed.
  @override
  Future<void> stop() async {
    await _playback.stopPlayback(clearSession: true);
    await super.stop();
  }

  @override
  Future<void> seek(Duration position) => _playback.seekTo(position);

  @override
  Future<void> skipToNext() => _playback.skipForward();

  @override
  Future<void> skipToPrevious() => _playback.skipBack();

  @override
  Future<void> skipToQueueItem(int index) async {
    final state = _container.read(vaultAudioPlaybackProvider);
    if (index < 0 || index >= state.playOrder.length) return;
    await _playback.jumpTo(state.playOrder[index].id);
    await super.skipToQueueItem(index);
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    _playback.setRepeat(switch (repeatMode) {
      AudioServiceRepeatMode.one => RepeatMode.one,
      AudioServiceRepeatMode.all ||
      AudioServiceRepeatMode.group => RepeatMode.all,
      AudioServiceRepeatMode.none => RepeatMode.off,
    });
    await super.setRepeatMode(repeatMode);
  }

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    _playback.setShuffled(shuffleMode != AudioServiceShuffleMode.none);
    await super.setShuffleMode(shuffleMode);
  }
}

/// Starts the Android foreground service and returns its handler, or `null`
/// where audio_service has no platform support (web, desktop) or fails to
/// initialise.
///
/// Call once, after the root [ProviderContainer] exists and before `runApp`.
/// The handler is returned so the caller can keep it alive; it also wires the
/// container's playback session into the media session, so nothing else needs
/// to hold it.
Future<VaultAudioHandler?> initVaultAudioService(
  ProviderContainer container,
) async {
  if (kIsWeb) return null;
  try {
    return await AudioService.init(
      builder: () => VaultAudioHandler(container),
      config: const AudioServiceConfig(
        androidNotificationChannelId:
            'com.hasanmahadi.calculator.audio.channel',
        androidNotificationChannelName: 'Audio playback',
        androidNotificationChannelDescription:
            'Playback controls for the private audio vault',
        androidNotificationOngoing: true,
        androidStopForegroundOnPause: true,
      ),
    );
  } catch (_) {
    // Desktop and any platform without audio_service: the in-app session
    // still plays, just without a media session behind it.
    return null;
  }
}
