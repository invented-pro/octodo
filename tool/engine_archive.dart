// Brings the engine's archive to a folder, checked against the app's
// own pin, for Octodo's host.
//
// The app tries Octodo's host before GitHub for the engine's libraries
// (lib/src/agent/engine_bundle.dart): on a network that reaches GitHub
// slowly or not at all, Octodo's host is the one that answers. This
// fetches the archive from GitHub, where the engine publishes it, with
// the app's own download code and against the app's own pin, so what
// goes on Octodo's host is what the app expects.
//
// Usage:
//   dart run tool/engine_archive.dart pin
//   dart run tool/engine_archive.dart fetch <folder>
//
// `pin` prints the release tag and then the archive's name. `fetch`
// puts the archive in the folder, and beside it `upload-key.txt`: what
// the archive goes on Octodo's host under,
// octodo/ai-engine/<release tag>/<archive name>. The release workflow
// reads the key from that file rather than from this script's output,
// since `dart run` prints lines of its own first.

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:octodo/src/agent/engine_bundle.dart';
import 'package:octodo/src/agent/engine_fetcher.dart';

/// Where the engine publishes the archive.
final _github = Uri.https(
  'github.com',
  '/DenisovAV/flutter_edge_ai/releases/download/',
);

Future<void> main(List<String> args) async {
  final bundle = kAgentEngineWindows;
  switch (args) {
    case ['pin']:
      stdout
        ..writeln(bundle.releaseTag)
        ..writeln(bundle.archiveName);
    case ['fetch', final folder]:
      final file = File('$folder/${bundle.archiveName}');
      await file.parent.create(recursive: true);
      var shown = -1;
      await const HttpEngineFetcher().fetch(
        bundle.uriAt(_github),
        file,
        onProgress: (received, total) {
          // Whole percents are enough to show.
          final step = total == null
              ? received
              : (100 * received / total).floor();
          if (step == shown) return;
          shown = step;
          final said = total == null ? '$received bytes' : '$step %';
          stdout.write('\r$said');
        },
      );
      stdout.writeln();
      final digest = (await sha256.bind(file.openRead()).first).toString();
      if (digest != bundle.sha256) {
        await file.delete();
        stderr.writeln(
          'The archive GitHub serves is not the one the engine is pinned '
          'to: its SHA-256 is $digest, the pin says ${bundle.sha256}.\n'
          'Do not put it on Octodo\'s host, and do not change the pin to '
          'match: the build hook pins the same value.',
        );
        exit(1);
      }
      stdout.writeln(
        '${file.path}: ${await file.length()} bytes, '
        'SHA-256 ${digest.substring(0, 12)}… as pinned.',
      );
      // What the archive goes on Octodo's host under, for the workflow
      // to read from the file: `dart run` says things of its own on the
      // way out, so its output is no place to read a value from.
      final key =
          'octodo/ai-engine/${kAgentEngineWindows.releaseTag}/'
          '${kAgentEngineWindows.archiveName}';
      File('$folder/upload-key.txt').writeAsStringSync('$key\n');
      stdout.writeln('Upload key: $key');
    default:
      stderr.writeln(
        'Usage: dart run tool/engine_archive.dart pin '
        '| fetch <folder>',
      );
      exit(2);
  }
}
