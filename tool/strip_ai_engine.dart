// Leaves the engine's native libraries out of a Windows build.
//
// The engine package's build hook has Flutter put its libraries beside
// the program. A release package of Octodo does not carry them: the app
// downloads them the first time the agent is enabled
// (docs/ai-integration-plan.md, section 2.5), so a user who never
// enables the agent never carries 255 MB. Such a build is made with
// `--dart-define=OCTODO_AI_ENGINE_DOWNLOAD=true`, which has the app
// expect the libraries in its own folder, and this script takes them out
// of the build's output.
//
// The libraries are found through the build's own
// NativeAssetsManifest.json, which lists every one the hook registered,
// so nothing here names a library and a new release of the engine needs
// no change here. Running it twice is harmless.
//
// Usage:
//   dart run tool/strip_ai_engine.dart [<build output folder>]
//
// The folder is build/windows/x64/runner/Release unless one is given.
// CI runs this after `flutter build windows --release`
// (.github/workflows/release.yml and msstore-publish.yml). It fails
// when the manifest lists no engine library while one is still beside
// the program, a layout it does not know: better a failed build than a
// package that quietly carries the 255 MB.

import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:io';

import 'package:octodo/src/agent/engine_bundle.dart' show kAgentEngineWindows;
import 'package:path/path.dart' as p;

/// The native assets of the engine's package, as the manifest names
/// them.
const _engineAssets = 'package:litertlm_dart/';

/// What went, and how much.
typedef Stripped = ({int files, int bytes});

void main(List<String> args) {
  final folder = args.isNotEmpty
      ? Directory(args.first)
      : Directory('build/windows/x64/runner/Release');
  try {
    final result = stripEngineLibraries(folder);
    if (result.files == 0) {
      stdout.writeln(
        'No engine libraries to take out of ${p.normalize(folder.path)}: '
        'they are out already.',
      );
    } else {
      stdout.writeln(
        'Took ${result.files} engine libraries '
        '(${(result.bytes / 1000000).toStringAsFixed(1)} MB) out of '
        '${p.normalize(folder.path)}.',
      );
    }
  } catch (e) {
    stderr.writeln('Could not take the engine out of ${folder.path}: $e');
    exit(1);
  }
}

/// Takes the engine's libraries out of [buildDir], a Windows build's
/// output, and out of the manifests that list them. Returns how many
/// files went and how many bytes they were.
///
/// An output that had them taken out already is left as it is. What is
/// refused is an output whose manifest lists no engine library while
/// one is still beside the program: then this is not a layout this
/// script knows, and a package made from it must not go out unexamined.
Stripped stripEngineLibraries(Directory buildDir) {
  var listed = 0;
  var files = 0;
  var bytes = 0;
  for (final name in [
    'data/flutter_assets/NativeAssetsManifest.json',
    // `flutter test` writes this one beside the program. A release
    // build may not have it; when it does, it is kept in step.
    'native_assets.json',
  ]) {
    final manifest = File(p.join(buildDir.path, name));
    if (!manifest.existsSync()) continue;
    final document = jsonDecode(manifest.readAsStringSync());
    if (document is! Map<String, Object?>) continue;
    final targets = document['native-assets'];
    if (targets is! Map<String, Object?>) continue;
    var changed = false;
    for (final target in targets.values.toList()) {
      if (target is! Map<String, Object?>) continue;
      for (final id in target.keys.toList()) {
        if (!id.startsWith(_engineAssets)) continue;
        final entry = target[id];
        listed++;
        target.remove(id);
        changed = true;
        // `["absolute", "LiteRtLm.dll"]`: where Flutter put the file.
        // It is beside the program, so only its name is used.
        if (entry is! List<Object?> || entry.length != 2) continue;
        final file = File(p.join(buildDir.path, p.basename('${entry[1]}')));
        if (!file.existsSync()) continue;
        bytes += file.lengthSync();
        file.deleteSync();
        files++;
      }
    }
    if (changed) manifest.writeAsStringSync(jsonEncode(document), flush: true);
  }
  if (listed == 0) {
    // Nothing listed: either they were taken out already, or this is
    // an output the script does not know. The one library that is in
    // every release of the engine tells the two apart.
    final main = File(p.join(buildDir.path, kAgentEngineWindows.mainLibrary));
    if (!main.existsSync()) return (files: 0, bytes: 0);
    throw StateError(
      'the build lists no engine libraries, yet ${main.path} is beside '
      'the program.',
    );
  }
  return (files: files, bytes: bytes);
}
