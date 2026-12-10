import 'dart:typed_data';

import 'package:calculator/features/secret/images/data/vault_image_store.dart';
import 'package:calculator/features/secret/images/data/vault_thumbnail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;

class _MemoryStore extends VaultImageStore {
  final Uint8List bytes;

  _MemoryStore(this.bytes);

  @override
  Future<Uint8List?> readBytes(String vaultFileName, {bool trashed = false}) =>
      Future<Uint8List?>.value(bytes);

  @override
  Future<void> importBytes(Uint8List bytes, String vaultFileName) async {}

  @override
  Future<void> moveToTrash(String vaultFileName) async {}

  @override
  Future<void> restoreFromTrash(String vaultFileName) async {}

  @override
  Future<void> deletePermanently(String vaultFileName) async {}

  @override
  Future<bool> get isEmpty async => false;
}

Uint8List _photo(int width, int height) {
  final picture = image.Image(width: width, height: height);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      picture.setPixelRgba(x, y, x % 256, y % 256, 128, 255);
    }
  }
  return image.encodeJpg(picture, quality: 95);
}

void main() {
  test('buildVaultThumbnail shrinks a heavy photo into a small JPEG', () {
    final original = _photo(1200, 900);
    final preview = buildVaultThumbnail(original);

    expect(preview, isNotNull);
    expect(preview!.length, lessThan(original.length ~/ 4));
    final decoded = image.decodeImage(preview);
    expect(decoded, isNotNull);
    expect(decoded!.width, vaultThumbnailWidth);
    expect(decoded.height, lessThan(decoded.width));
  });

  test('buildVaultThumbnail degrades safely on invalid bytes', () {
    expect(buildVaultThumbnail(Uint8List.fromList(<int>[1, 2, 3, 4])), isNull);
  });

  test('stores without a preview area read the original as fallback', () async {
    final original = _photo(40, 30);
    final store = _MemoryStore(original);

    expect(await store.readThumbnail('a.jpg'), same(original));
    expect(await store.readThumbnail('a.jpg', trashed: true), same(original));
  });
}
