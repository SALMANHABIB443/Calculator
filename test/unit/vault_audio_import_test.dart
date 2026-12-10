/// Picking files and importing them into the audio vault (FEAT-SEC-010).
///
/// This is the exact path that broke in the browser: pick → SHA-256 →
/// encrypt → store → metadata, with the hash and the cipher both running on
/// the background isolate now (see `off_ui_runner_test` for the seam that
/// picks that isolate). A plain `test`, never `testWidgets`, so the hops are
/// real rather than under the fake-async clock.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:calculator/features/secret/audio/data/shared_preferences_vault_audio_repository.dart';
import 'package:calculator/features/secret/audio/data/vault_audio_picker.dart';
import 'package:calculator/features/secret/audio/presentation/vault_audio_controller.dart';
import 'package:calculator/features/secret/audio/presentation/vault_audio_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/vault_audio.dart';

/// A picker that hands back exactly [files] — the chooser's whole contract
/// from the controller's side, without a dialog.
class _FakePicker implements VaultAudioPicker {
  _FakePicker(this.files);

  final List<PickedAudio> files;

  @override
  Future<List<PickedAudio>> pickAudios() async => files;
}

/// The plaintext the first test imports, named once so its three mentions —
/// the pick, the at-rest check, and the read-back check — cannot drift.
const String _plain = 'the bytes the user chose';

PickedAudio _pick(String name, String text) => PickedAudio(
  name: name,
  bytes: Uint8List.fromList(utf8.encode(text)),
  mimeType: 'audio/mpeg',
);

void main() {
  late InMemoryVaultAudioStore store;
  late InMemoryVaultAudioRepository repository;

  /// A container whose picker returns [files] on the next `pickAudios`.
  ProviderContainer containerWith(List<PickedAudio> files) {
    final container = ProviderContainer(
      overrides: <Override>[
        ...vaultAudioOverrides(store: store, repository: repository),
        vaultAudioPickerProvider.overrideWithValue(_FakePicker(files)),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  setUp(() {
    store = InMemoryVaultAudioStore(harnessVaultCipher());
    // One repository across containers = one vault across sessions, so a
    // second container still knows what the first one imported.
    repository = InMemoryVaultAudioRepository();
  });

  test('picked bytes land encrypted and read back byte-for-byte', () async {
    final container = containerWith(<PickedAudio>[
      _pick('Night Drive.mp3', _plain),
    ]);

    final result = await container
        .read(vaultAudiosProvider.notifier)
        .importAudios();

    expect(result.imported, 1);
    expect(result.failed, 0);
    expect(result.duplicates, isEmpty);

    final state = await container.read(vaultAudiosProvider.future);
    expect(state.audios, hasLength(1));
    final audio = state.audios.single;
    expect(audio.fileName, 'Night Drive.mp3');
    expect(audio.contentHash, isNotNull);

    // At rest it is ciphertext, not the file the user handed over...
    expect(store.ciphertextOf(audio.vaultFileName), isNotNull);
    expect(
      store.ciphertextOf(audio.vaultFileName),
      isNot(equals(Uint8List.fromList(utf8.encode(_plain)))),
    );
    // ...and reading it back through the store, the cipher, and the isolate
    // returns exactly what went in.
    final readBack = await container
        .read(vaultAudiosProvider.notifier)
        .readAudio(audio);
    expect(readBack, Uint8List.fromList(utf8.encode(_plain)));
  });

  test('re-importing the same bytes is reported as a duplicate', () async {
    final files = <PickedAudio>[_pick('Song.mp3', 'same bytes')];
    final first = containerWith(files);
    await first.read(vaultAudiosProvider.notifier).importAudios();

    final second = containerWith(files);
    final result = await second
        .read(vaultAudiosProvider.notifier)
        .importAudios();

    expect(result.imported, 0);
    expect(result.duplicates, hasLength(1));
    final state = await second.read(vaultAudiosProvider.future);
    expect(state.audios, hasLength(1), reason: 'nothing was stored twice');
  });

  test('dismissing the chooser is a cancel, not a failure', () async {
    final container = containerWith(const <PickedAudio>[]);
    final result = await container
        .read(vaultAudiosProvider.notifier)
        .importAudios();
    expect(result.cancelled, isTrue);
    expect(result.failed, 0);
  });

  test('an unreadable pick counts as failed without dropping the rest',
      () async {
    final container = containerWith(<PickedAudio>[
      PickedAudio(name: 'empty.mp3', bytes: Uint8List(0)),
      _pick('good.mp3', 'readable bytes'),
    ]);

    final result = await container
        .read(vaultAudiosProvider.notifier)
        .importAudios();

    expect(result.failed, 1);
    expect(result.imported, 1);
  });
}
