import 'dart:typed_data';

import 'package:image/image.dart' as image;

/// Smallest side budget for a gallery preview (D-116, perf).
///
/// A 320px-wide JPEG is a few kilobytes and decodes in a fraction of the time
/// a 12MP original needs. The tile is ~130dp wide on a phone, so at 3x DPR it
/// needs ~390px; [vaultThumbnailWidth] is deliberately close to that rather
/// than larger, because the preview is allowed to be soft — the full original
/// is still used by the viewer and the share sheet.
const int vaultThumbnailWidth = 320;

/// JPEG quality for previews. Deliberately low: this byte array is never
/// shared, printed, or shown outside a small tile.
const int vaultThumbnailQuality = 68;

/// Builds a low-resolution preview from full-size [original] bytes.
///
/// Returns `null` for formats the pure-Dart decoder cannot read (notably HEIC
/// on some platforms) and for damaged files. Callers then fall back to the
/// original bytes — a slightly slower preview is better than a broken tile.
///
/// This is a top-level function so the IO store can run it on a background
/// isolate with `compute`; no Flutter binding or widget context is touched.
Uint8List? buildVaultThumbnail(
  Uint8List original, {
  int width = vaultThumbnailWidth,
}) {
  try {
    final decoded = image.decodeImage(original);
    if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
      return null;
    }
    if (decoded.width <= width) {
      return image.encodeJpg(decoded, quality: vaultThumbnailQuality);
    }
    final resized = image.copyResize(
      decoded,
      width: width,
      interpolation: image.Interpolation.linear,
    );
    return image.encodeJpg(resized, quality: vaultThumbnailQuality);
  } catch (_) {
    return null;
  }
}
