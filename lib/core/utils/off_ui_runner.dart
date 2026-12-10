/// Where synchronous block-shaped work runs when the app has somewhere else
/// to put it.
///
/// The `package:cryptography` implementations this vault leans on —
/// AES-256-GCM and SHA-256 — are pure Dart and fully synchronous: one call
/// over a file-sized blob spins the isolate it lands on until the last byte
/// is done. On the UI isolate that reads as a freeze, and a vault file is
/// often tens of megabytes, so playing one track used to stall the whole app
/// for the length of its decrypt. [runOffUi] moves that work to a background
/// isolate where the platform has isolates, and no-ops into a plain future
/// where it does not (the browser's WebCrypto never blocked in the first
/// place).
///
/// Anything captured by the closure must be plain data — the isolate
/// boundary copies it — and anything it returns must be too.
///
/// **The conditional export below reads the way every platform seam in Dart
/// reads: the first URI is the fallback** — the file used when no `if`
/// matches, which is the browser, because `dart.library.io` is exactly what
/// the VM, Android, and iOS have and exactly what the browser lacks. Getting
/// that order backwards sends the browser the `dart:isolate` file (whose
/// `Isolate.run` dart2js compiles as a stub that throws `UnsupportedError`
/// on the first call — every import would count as a failed file) and sends
/// every real platform the inline one, quietly turning this seam off where
/// it exists to be on. The regression test in
/// `test/unit/off_ui_runner_test.dart` pins both directions.
library;

export 'off_ui_runner_web.dart' if (dart.library.io) 'off_ui_runner_io.dart';
