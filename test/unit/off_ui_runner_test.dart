/// The seam that decides where synchronous crypto runs (FEAT-SEC-009/010).
///
/// Two directions are pinned, because a conditional export reads its *first*
/// URI as the fallback — the browser, since `dart.library.io` is exactly what
/// the VM, Android, and iOS have — and this seam shipped backwards once. The
/// browser got `Isolate.run` (a dart2js stub that throws, so every import
/// counted as a failed file) while every real platform got the inline path,
/// which turned the freeze fix off on the devices it exists for. Each
/// direction now has a test that fails if the order flips back.
library;

import 'dart:isolate';

import 'package:calculator/core/utils/off_ui_runner.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('runOffUi round-trips a plain value', () async {
    expect(await runOffUi(() => 42), 42);
  });

  test('the VM path really spawns an isolate', () async {
    // If the export is inverted, the VM loads the web file and the task runs
    // right here on the calling isolate — so "same debug name in, same debug
    // name out" is the failure, and any *other* worker name is the proof a
    // spawn happened. (On flutter's test host the caller is `main` and the
    // worker is the SDK's `_RemoteRunner._remoteExecute`; the assertion only
    // leans on them differing, not on either spelling.)
    final caller = Isolate.current.debugName;
    final worker = await runOffUi(() => Isolate.current.debugName);
    expect(
      worker,
      isNot(equals(caller)),
      reason: 'the task ran inline on the VM — off_ui_runner\'s conditional '
          'export has the browser fallback and the io branch swapped.',
    );
  }, skip: kIsWeb);

  test('the browser path never reaches Isolate.run', () async {
    // On the web this is the whole guarantee: `Isolate.run` compiles there
    // as a stub that throws `UnsupportedError`, and it must never be
    // called — so a round-trip that completes is the pass, and a throw is
    // the inversion that made every file import fail.
    expect(await runOffUi(() => 'ok'), 'ok');
  }, skip: !kIsWeb);
}
