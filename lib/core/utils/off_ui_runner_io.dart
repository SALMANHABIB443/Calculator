import 'dart:async';
import 'dart:isolate';

/// Awaits [task] on a fresh background isolate.
///
/// One isolate per call, not a pool: the callers here are a decrypt, an
/// encrypt, or a hash, each a single self-contained burst, and `Isolate.run`
/// already hides the spawn. The closure's captures cross by message, so only
/// sendable data (bytes, ints, strings) may be captured — a `ReceivePort`
/// inside a captured object would make this throw at runtime, which is the
/// reason the call sites keep their closures tiny.
Future<T> runOffUi<T>(FutureOr<T> Function() task) => Isolate.run<T>(task);
