import 'dart:typed_data';

/// Where vault picture bytes live (D-116).
///
/// The old implementation was shaped around `dart:io File` handles and
/// `path_provider` paths, which the browser cannot reach. This contract is
/// byte-shaped instead, and each platform supplies its own store through
/// [createVaultImageStore] (on-device files for Android/iOS, an in-memory map
/// for the web so the gallery can be exercised in Chrome).
abstract class VaultImageStore {
  const VaultImageStore();

  /// The picture's raw bytes, or `null` when the entry has no data behind it.
  Future<Uint8List?> readBytes(String vaultFileName, {bool trashed = false});

  /// A small, low-resolution preview of the picture.
  ///
  /// The gallery and the viewer's first frame use this instead of [readBytes],
  /// so a heavy original is never decoded merely to draw a grid tile. Stores
  /// without a thumbnail area inherit the fallback below: it reads the original
  /// (still correct, just slower) and keeps test fakes simple.
  Future<Uint8List?> readThumbnail(
    String vaultFileName, {
    bool trashed = false,
  }) => readBytes(vaultFileName, trashed: trashed);

  /// Persists a preview generated from [fullBytes] alongside the original.
  ///
  /// Default is a no-op for stores that have no separate thumbnail storage.
  /// Implementations must swallow decode failures — an unsupported format
  /// still imports and still shows through [readThumbnail]'s fallback.
  Future<void> saveThumbnail(Uint8List fullBytes, String vaultFileName) async {}

  /// Drops the preview when its original is deleted for good.
  ///
  /// Moving to Trash deliberately keeps the preview: the same small byte array
  /// serves both the Pictures and Trash grids.
  Future<void> deleteThumbnail(String vaultFileName) async {}

  Future<void> importBytes(Uint8List bytes, String vaultFileName);

  Future<void> moveToTrash(String vaultFileName);

  Future<void> restoreFromTrash(String vaultFileName);

  Future<void> deletePermanently(String vaultFileName);

  /// True when no bytes remain anywhere in the vault.
  Future<bool> get isEmpty;
}
