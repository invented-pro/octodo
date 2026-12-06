import 'dart:convert' show jsonDecode;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:octodo/src/agent/engine_bundle.dart';
import 'package:path/path.dart' as p;

/// The folder pub put [package] in, read from the package configuration
/// found up from the working directory, which `flutter test` makes the
/// project's.
Directory? packageOf(String package) {
  var dir = Directory.current;
  while (true) {
    final config = File(p.join(dir.path, '.dart_tool', 'package_config.json'));
    if (config.existsSync()) {
      final document =
          jsonDecode(config.readAsStringSync()) as Map<String, Object?>;
      for (final entry in document['packages'] as List<Object?>) {
        final resolved = entry as Map<String, Object?>;
        if (resolved['name'] != package) continue;
        return Directory.fromUri(config.uri.resolve('${resolved['rootUri']}'));
      }
      return null;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) return null;
    dir = parent;
  }
}

void main() {
  group('the engine pin', () {
    test('is the one the engine package builds against', () {
      // The package's own files, from where pub put them.
      final package = packageOf('litertlm_dart');
      expect(package, isNotNull, reason: 'litertlm_dart is not resolved.');

      // The release is the package's own constant, and the hook's
      // prefix: `native-v` and the version.
      final folder = package!;
      final release = File(
        '${folder.path}/lib/src/runtime/native_release.dart',
      ).readAsStringSync();
      final version = RegExp(
        r"liteRtLmNativeVersion = '([^']+)'",
      ).firstMatch(release)?.group(1);

      // The checksum is the build hook's, as are the names.
      final hook = File('${folder.path}/hook/build.dart').readAsStringSync();
      final prefix = RegExp(
        r"releaseTagPrefix: '([^']+)'",
      ).firstMatch(hook)?.group(1);
      expect(kAgentEngineWindows.releaseTag, '$prefix$version');
      final checksum = RegExp(
        r"'litertlm-windows_x86_64\.tar\.gz':\s*'\s*([0-9a-f]{64})'",
      ).firstMatch(hook)?.group(1);
      expect(kAgentEngineWindows.sha256, checksum);
      expect(hook, contains("archivePrefix: 'litertlm'"));
      expect(hook, contains("mainLibName: 'LiteRtLm'"));
    });

    test('names the archive as the hook does', () {
      expect(
        kAgentEngineWindows.archiveName,
        'litertlm-windows_x86_64.tar.gz',
      );
      expect(kAgentEngineWindows.mainLibrary, 'LiteRtLm.dll');
    });

    test('finds the archive under a site', () {
      const key = 'native-v0.19.1-c/litertlm-windows_x86_64.tar.gz';
      expect(
        kAgentEngineWindows.uriAt(kAgentEngineSites.first).toString(),
        'https://s3.primorial.net/octodo/ai-engine/$key',
      );
      expect(
        kAgentEngineWindows.uriAt(kAgentEngineSites.last).toString(),
        'https://github.com/DenisovAV/flutter_edge_ai/releases/download/'
        '$key',
      );
    });

    test("tries Octodo's own host before GitHub", () {
      expect(kAgentEngineSites.first.host, isNot(contains('github')));
      expect(kAgentEngineSites.last.host, 'github.com');
      // A site is a folder: the tag and the archive go under it.
      for (final site in kAgentEngineSites) {
        expect(site.path, endsWith('/'));
      }
    });
  });
}
