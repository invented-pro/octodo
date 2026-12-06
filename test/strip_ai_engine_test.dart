// Tests for tool/strip_ai_engine.dart, which takes the engine's
// libraries out of a Windows build's output. The build output here is a
// small fake of the real layout: the program beside its Flutter library,
// the engine's libraries beside those, and the manifest that lists them.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../tool/strip_ai_engine.dart';

void main() {
  late Directory build;

  const manifest = 'data/flutter_assets/NativeAssetsManifest.json';

  // The engine's two libraries as the build's manifest lists them, and
  // a library of the app's own, which must stay.
  const liteRtLm =
      '"package:litertlm_dart/src/native/LiteRtLm":'
      '["absolute","LiteRtLm.dll"]';
  const liteRt =
      '"package:litertlm_dart/src/native/LiteRt":'
      '["absolute","LiteRt.dll"]';
  const own =
      '"package:flutter_pty/src/flutter_pty":["absolute","flutter_pty.dll"]';

  String manifestOf(String assets) =>
      '{"format-version":[1,0,0],"native-assets":{"windows_x64":{$assets}}}';

  setUp(() {
    build = Directory.systemTemp.createTempSync('octodo_strip_test');
    File(p.join(build.path, 'octodo.exe')).writeAsStringSync('app');
    File(p.join(build.path, 'flutter_pty.dll')).writeAsStringSync('app');
    File(p.join(build.path, 'LiteRtLm.dll')).writeAsStringSync('engine');
    File(p.join(build.path, 'LiteRt.dll')).writeAsStringSync('engine');
    Directory(p.join(build.path, 'data', 'flutter_assets'))
        .createSync(recursive: true);
    File(p.join(build.path, manifest))
        .writeAsStringSync(manifestOf('$liteRtLm,$liteRt,$own'));
  });

  tearDown(() => build.deleteSync(recursive: true));

  Iterable<String> output() => build
      .listSync()
      .whereType<File>()
      .map((file) => p.basename(file.path));

  test('takes the engine out and leaves the rest', () {
    final result = stripEngineLibraries(build);

    expect(result.files, 2);
    expect(result.bytes, 'engine'.length * 2);
    expect(output(), unorderedEquals(['octodo.exe', 'flutter_pty.dll']));
    final left = File(p.join(build.path, manifest)).readAsStringSync();
    expect(left, isNot(contains('litertlm_dart')));
    expect(left, contains('package:flutter_pty/src/flutter_pty'));
  });

  test('running it twice is harmless', () {
    stripEngineLibraries(build);

    final again = stripEngineLibraries(build);

    expect(again.files, 0);
    expect(again.bytes, 0);
    expect(output(), unorderedEquals(['octodo.exe', 'flutter_pty.dll']));
  });

  test('fails when the build lists no engine library', () {
    File(p.join(build.path, manifest)).writeAsStringSync(manifestOf(own));

    expect(() => stripEngineLibraries(build), throwsA(isA<StateError>()));
    // Nothing was taken out on the way to finding that out.
    expect(output(), contains('LiteRtLm.dll'));
  });

  test('fails when the build has no manifest', () {
    File(p.join(build.path, manifest)).deleteSync();

    expect(() => stripEngineLibraries(build), throwsA(isA<StateError>()));
    expect(output(), contains('LiteRtLm.dll'));
  });

  test('keeps the manifest beside the program in step, and what it names',
      () {
    // `flutter test` writes this one; it points into the build's own
    // native assets, which are not the package's to take from.
    final elsewhere = Directory(p.join(build.path, 'native_assets'));
    elsewhere.createSync();
    File(p.join(elsewhere.path, 'LiteRtLm.dll')).writeAsStringSync('kept');
    File(
      p.join(build.path, 'native_assets.json'),
    ).writeAsStringSync(manifestOf('$liteRtLm,$liteRt'));

    stripEngineLibraries(build);

    final left = File(p.join(build.path, 'native_assets.json'))
        .readAsStringSync();
    expect(left, isNot(contains('litertlm_dart')));
    expect(
      File(p.join(elsewhere.path, 'LiteRtLm.dll')).readAsStringSync(),
      'kept',
    );
    // The program's own files are where they were, the engine's are
    // not, and the second manifest stays beside the program.
    expect(output(), containsAll(['octodo.exe', 'flutter_pty.dll']));
    expect(output(), isNot(contains('LiteRtLm.dll')));
    expect(output(), isNot(contains('LiteRt.dll')));
  });
}
