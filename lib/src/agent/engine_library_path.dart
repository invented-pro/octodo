// Makes a folder of the app's choosing the one Windows looks in for a
// library that is asked for by name alone.
//
// The engine's packages open theirs that way: `LiteRtLm.dll` and the
// rest, with no folder in the name, and Windows looks beside the program
// first. A release build of Octodo on Windows leaves them out of the
// package (docs/ai-integration-plan.md, section 2.5) and the app
// downloads them into its own folder, so this is what has the engine's
// opens find that copy. It has to come before the first of them.

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _CSetDllDirectory = Int32 Function(Pointer<Utf16>);
typedef _DartSetDllDirectory = int Function(Pointer<Utf16>);

/// Puts [directory] on the path Windows searches for a library that is
/// opened by name alone. It takes the place of the current directory in
/// that search, which no app of Octodo's should be relying on, and
/// leaves the rest of the order as it was. It holds for the whole
/// process, for every library opened from now on.
void addWindowsLibraryDirectory(String directory) {
  if (!Platform.isWindows) return;
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final setDllDirectory = kernel32.lookupFunction<
      _CSetDllDirectory, _DartSetDllDirectory>('SetDllDirectoryW');
  final name = directory.toNativeUtf16();
  try {
    if (setDllDirectory(name) == 0) {
      throw StateError(
        'Windows would not put $directory on its library search path.',
      );
    }
  } finally {
    calloc.free(name);
  }
}
