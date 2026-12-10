import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'vault_image_store.dart';
import 'vault_thumbnail.dart';

/// On-device implementation of [VaultImageStore]: bytes live as private files
/// under the app documents directory (D-116).
///
/// Everything lives under the app-private documents directory, which Android
/// never scans into the public gallery. Private originals sit in one folder,
/// recently deleted in another, with a `.nomedia` marker at the vault root.
/// No vault file is ever written to DCIM/Pictures/Downloads. A small byte
/// cache means the 3-column grid never re-reads a file from disk twice in the
/// same session; paths are never shown in UI — callers get bytes.
class VaultImageIoStore extends VaultImageStore {
  VaultImageIoStore()
    : _cache = <String, Uint8List>{},
      _thumbCache = <String, Uint8List>{};

  final Map<String, Uint8List> _cache;
  static const int _cacheLimit = 96;

  /// Previews are a handful of KB each, so a larger in-memory window is cheap
  /// and lets the grid paint four neighbours without touching the disk.
  final Map<String, Uint8List> _thumbCache;
  static const int _thumbCacheLimit = 192;

  /// One in-flight generation per photo. Two callers (grid + viewer, or two
  /// open screens) asking for the same legacy preview share one job instead of
  /// decoding the same original twice.
  final Map<String, Future<Uint8List?>> _thumbFutures =
      <String, Future<Uint8List?>>{};

  /// Thumbnail decode chain. Each job runs only after the previous one has
  /// finished. A full-size photo expands to tens of MB once decoded, so
  /// spawning a fresh isolate per visible tile made a gallery with many
  /// un-previewed photos exhaust memory and crash on open.
  static Future<void> _thumbnailQueue = Future<void>.value();

  Future<T> _serializedThumbnailJob<T>(Future<T> Function() job) {
    final previous = _thumbnailQueue;
    final done = Completer<void>();
    _thumbnailQueue = done.future;
    return previous.then((_) async {
      try {
        return await job();
      } finally {
        if (!done.isCompleted) done.complete();
      }
    });
  }

  /// Root of the vault, created on first use.
  Future<Directory> vaultRoot() async {
    final docs = await getApplicationDocumentsDirectory();
    final root = Directory('${docs.path}/vault/images');
    if (!await root.exists()) await root.create(recursive: true);
    await _ensureNoMedia(docs);
    return root;
  }

  Future<Directory> trashRoot() async {
    final docs = await getApplicationDocumentsDirectory();
    final root = Directory('${docs.path}/vault/trash');
    if (!await root.exists()) await root.create(recursive: true);
    await _ensureNoMedia(docs);
    return root;
  }

  /// Previews live in their own app-private folder and are *not* moved with
  /// the original into Trash: a tiny JPEG is harmless in either grid, and
  /// keeping one copy avoids a rename on every trash/restore.
  Future<Directory> _thumbnailRoot() async {
    final docs = await getApplicationDocumentsDirectory();
    final root = Directory('${docs.path}/vault/thumbs');
    if (!await root.exists()) await root.create(recursive: true);
    await _ensureNoMedia(docs);
    return root;
  }

  Future<void> _ensureNoMedia(Directory docs) async {
    try {
      final vault = Directory('${docs.path}/vault');
      if (!await vault.exists()) await vault.create(recursive: true);
      final marker = File('${vault.path}/.nomedia');
      if (!await marker.exists()) await marker.writeAsString('');
    } catch (_) {
      // Best-effort privacy marker; a failure here must not block imports.
    }
  }

  String _cacheKey(String vaultFileName, bool trashed) =>
      '${trashed ? 'trash' : 'vault'}/$vaultFileName';

  void _remember(String vaultFileName, bool trashed, Uint8List bytes) {
    _cache[_cacheKey(vaultFileName, trashed)] = bytes;
    if (_cache.length > _cacheLimit) _cache.remove(_cache.keys.first);
  }

  void _forget(String vaultFileName) {
    _cache.remove(_cacheKey(vaultFileName, false));
    _cache.remove(_cacheKey(vaultFileName, true));
  }

  void _rememberThumbnail(String vaultFileName, Uint8List bytes) {
    _thumbCache[vaultFileName] = bytes;
    if (_thumbCache.length > _thumbCacheLimit) {
      _thumbCache.remove(_thumbCache.keys.first);
    }
  }

  Future<void> _writeThumbnail(String vaultFileName, Uint8List bytes) async {
    final file = File('${(await _thumbnailRoot()).path}/$vaultFileName');
    await file.writeAsBytes(bytes);
    _rememberThumbnail(vaultFileName, bytes);
  }

  Future<File> _fileFor(String vaultFileName, {required bool trashed}) async {
    final root = trashed ? await trashRoot() : await vaultRoot();
    return File('${root.path}/$vaultFileName');
  }

  @override
  Future<Uint8List?> readBytes(
    String vaultFileName, {
    bool trashed = false,
  }) async {
    final cached = _cache[_cacheKey(vaultFileName, trashed)];
    if (cached != null) return cached;
    final file = await _fileFor(vaultFileName, trashed: trashed);
    if (!await file.exists()) return null;
    final bytes = await file.readAsBytes();
    _remember(vaultFileName, trashed, bytes);
    return bytes;
  }

  @override
  Future<Uint8List?> readThumbnail(
    String vaultFileName, {
    bool trashed = false,
  }) async {
    final cached = _thumbCache[vaultFileName];
    if (cached != null) return cached;

    // Another caller may already be making this exact preview. Sharing that
    // future avoids a second isolate, a second full-size read, and a second
    // decode of the same photo.
    final pending = _thumbFutures[vaultFileName];
    if (pending != null) return pending;

    final job = _readOrBuildThumbnail(vaultFileName, trashed: trashed);
    _thumbFutures[vaultFileName] = job;
    return job.whenComplete(() => _thumbFutures.remove(vaultFileName));
  }

  Future<Uint8List?> _readOrBuildThumbnail(
    String vaultFileName, {
    required bool trashed,
  }) async {
    final file = File('${(await _thumbnailRoot()).path}/$vaultFileName');
    if (await file.exists()) {
      final bytes = await file.readAsBytes();
      _rememberThumbnail(vaultFileName, bytes);
      return bytes;
    }

    // Decode on the serialized queue, and read the original *inside* the job:
    // queuing a dozen full-size byte arrays while other jobs run would trade
    // one memory spike for another. The original is also deliberately not put
    // in `_cache` — it is only needed long enough to make the small JPEG.
    return _serializedThumbnailJob(() async {
      final originalFile = await _fileFor(vaultFileName, trashed: trashed);
      if (!await originalFile.exists()) return null;
      final original = await originalFile.readAsBytes();
      final thumb = await compute(buildVaultThumbnail, original);
      if (thumb == null) return original;
      await _writeThumbnail(vaultFileName, thumb);
      return thumb;
    });
  }

  @override
  Future<void> saveThumbnail(Uint8List fullBytes, String vaultFileName) async {
    // Same single-file queue as the legacy fallback: imports of a multi-select
    // batch must not fan out into parallel decodes either.
    final thumb = await _serializedThumbnailJob(
      () => compute(buildVaultThumbnail, fullBytes),
    );
    if (thumb == null) return;
    await _writeThumbnail(vaultFileName, thumb);
  }

  @override
  Future<void> deleteThumbnail(String vaultFileName) async {
    _thumbCache.remove(vaultFileName);
    try {
      final file = File('${(await _thumbnailRoot()).path}/$vaultFileName');
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  @override
  Future<void> importBytes(Uint8List bytes, String vaultFileName) async {
    final dest = await _fileFor(vaultFileName, trashed: false);
    await dest.writeAsBytes(bytes, flush: true);
    _remember(vaultFileName, false, bytes);
    try {
      await saveThumbnail(bytes, vaultFileName);
    } catch (_) {
      // A failed preview must never turn a successful import into a failure.
    }
  }

  @override
  Future<void> moveToTrash(String vaultFileName) async {
    final src = await _fileFor(vaultFileName, trashed: false);
    if (!await src.exists()) return;
    final dest = await _fileFor(vaultFileName, trashed: true);
    try {
      await src.rename(dest.path);
    } catch (_) {
      await src.copy(dest.path);
      try {
        await src.delete();
      } catch (_) {}
    }
    _forget(vaultFileName);
  }

  @override
  Future<void> restoreFromTrash(String vaultFileName) async {
    final src = await _fileFor(vaultFileName, trashed: true);
    if (!await src.exists()) return;
    final dest = await _fileFor(vaultFileName, trashed: false);
    try {
      await src.rename(dest.path);
    } catch (_) {
      await src.copy(dest.path);
      try {
        await src.delete();
      } catch (_) {}
    }
    _forget(vaultFileName);
  }

  @override
  Future<void> deletePermanently(String vaultFileName) async {
    for (final trashed in <bool>[false, true]) {
      try {
        final file = await _fileFor(vaultFileName, trashed: trashed);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    _forget(vaultFileName);
    await deleteThumbnail(vaultFileName);
  }

  @override
  Future<bool> get isEmpty async {
    try {
      for (final trashed in <bool>[false, true]) {
        final root = trashed ? await trashRoot() : await vaultRoot();
        if (await root.exists()) {
          await for (final _ in root.list()) {
            return false;
          }
        }
      }
    } catch (_) {}
    return true;
  }
}

VaultImageStore createVaultImageStore() => VaultImageIoStore();
