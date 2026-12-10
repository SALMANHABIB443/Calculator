/// Shared fixtures for the private audio vault's tests (FEAT-SEC-010).
///
/// The audio feature reaches a platform the test host does not have at four
/// seams, and this file doubles all of them: a *real* AES-256-GCM cipher over a
/// fixed in-process key (audio shares the document vault's key on purpose), an
/// in-memory store that still encrypts, an in-memory metadata repository, and
/// the plugin-free [FakeVaultAudioEngine] from `audio_engine.dart`. Nothing here
/// is a no-op, because the point of these tests is that the bytes are actually
/// decrypted and the session actually moves.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:calculator/features/secret/audio/data/shared_preferences_vault_audio_repository.dart';
import 'package:calculator/features/secret/audio/data/vault_audio_repository.dart';
import 'package:calculator/features/secret/audio/data/vault_audio_store.dart';
import 'package:calculator/features/secret/audio/domain/vault_audio.dart';
import 'package:calculator/features/secret/audio/player/audio_engine.dart';
import 'package:calculator/features/secret/audio/presentation/vault_audio_providers.dart';
import 'package:calculator/features/secret/audio/player/vault_audio_playback.dart';
import 'package:calculator/features/secret/documents/data/vault_document_cipher.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'vault_documents.dart' show harnessVaultCipher;

export 'vault_documents.dart' show harnessVaultCipher, harnessVaultKey;

/// An audio record with sensible defaults, for seeding a repository.
VaultAudio seededAudio({
  required String id,
  required String fileName,
  int fileSize = 100,
  int? durationMs,
  DateTime? dateAdded,
  bool isFavorite = false,
  DateTime? trashedAt,
}) {
  final date = dateAdded ?? DateTime(2026, 1, 2);
  return VaultAudio(
    id: id,
    fileName: fileName,
    vaultFileName: '$id.bin',
    mimeType: 'audio/mpeg',
    fileSize: fileSize,
    dateAdded: date,
    dateModified: date,
    durationMs: durationMs,
    isFavorite: isFavorite,
    trashedAt: trashedAt,
  );
}

/// An in-memory [VaultAudioStore]: the web store's contract without a platform
/// channel, and still encrypted through [cipher].
class InMemoryVaultAudioStore extends VaultAudioStore {
  InMemoryVaultAudioStore(this._cipher);

  final VaultDocumentCipher _cipher;
  final Map<String, Uint8List> _live = <String, Uint8List>{};
  final Map<String, Uint8List> _trash = <String, Uint8List>{};

  Map<String, Uint8List> _bucket(bool trashed) => trashed ? _trash : _live;

  /// The ciphertext stored for a live audio — for "not plaintext" checks.
  Uint8List? ciphertextOf(String vaultFileName) => _live[vaultFileName];

  /// The ciphertext currently in the recycle bin, for the same reason.
  Uint8List? trashedCiphertextOf(String vaultFileName) => _trash[vaultFileName];

  @override
  Future<Uint8List?> readBytes(
    String vaultFileName, {
    bool trashed = false,
  }) async {
    final stored = _bucket(trashed)[vaultFileName];
    return stored == null ? null : _cipher.decrypt(stored);
  }

  @override
  Future<void> importBytes(Uint8List bytes, String vaultFileName) async {
    _live[vaultFileName] = await _cipher.encrypt(bytes);
  }

  @override
  Future<void> moveToTrash(String vaultFileName) async {
    final bytes = _live.remove(vaultFileName);
    if (bytes != null) _trash[vaultFileName] = bytes;
  }

  @override
  Future<void> restoreFromTrash(String vaultFileName) async {
    final bytes = _trash.remove(vaultFileName);
    if (bytes != null) _live[vaultFileName] = bytes;
  }

  @override
  Future<void> deletePermanently(String vaultFileName) async {
    _live.remove(vaultFileName);
    _trash.remove(vaultFileName);
  }

  @override
  Future<bool> get isEmpty async => _live.isEmpty && _trash.isEmpty;
}

/// Writes [plaintext] under [vaultFileName] so a read has something to decrypt.
Future<void> seedAudioBytes(
  VaultAudioStore store,
  String vaultFileName,
  String plaintext,
) => store.importBytes(Uint8List.fromList(utf8.encode(plaintext)), vaultFileName);

/// The overrides every audio test needs, over the doubles above.
///
/// The store and the cipher come from the same fixed key, and the store passed
/// in is the one the caller can interrogate afterwards, so an assertion about
/// what landed on "disk" is about the bytes the controller actually wrote.
List<Override> vaultAudioOverrides({
  VaultAudioRepository? repository,
  InMemoryVaultAudioStore? store,
  VaultAudioEngine Function()? engineFactory,
  VaultDocumentCipher? cipher,
}) {
  final effectiveCipher = cipher ?? harnessVaultCipher();
  return <Override>[
    vaultAudioCipherProvider.overrideWithValue(effectiveCipher),
    vaultAudioStoreProvider.overrideWithValue(
      store ?? InMemoryVaultAudioStore(effectiveCipher),
    ),
    vaultAudioRepositoryProvider.overrideWith(
      (ref) async => repository ?? InMemoryVaultAudioRepository(),
    ),
    if (engineFactory != null)
      vaultAudioEngineFactoryProvider.overrideWithValue(engineFactory),
  ];
}
