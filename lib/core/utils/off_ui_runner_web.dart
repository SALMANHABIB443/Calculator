import 'dart:async';

/// Awaits [task] on the current isolate, which is the honest thing to do on
/// the web: its crypto (WebCrypto's `SubtleCrypto`) is asynchronous and never
/// blocks, so there is no synchronous work here to move off-thread, and
/// `dart:isolate` has no `run` to move it with anyway.
Future<T> runOffUi<T>(FutureOr<T> Function() task) async => task();
