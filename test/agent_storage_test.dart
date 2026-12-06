// Tests for where the on-device AI keeps what it downloads
// (docs/ai-integration-plan.md, section 2.5): one folder of Octodo's
// own, the storage service the framework is given for its models, and
// the one-time move of models out of the framework's folder.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:octodo/src/agent/agent_file_system.dart';
import 'package:octodo/src/agent/agent_paths.dart';
import 'package:octodo/src/agent/agent_runtime.dart';
import 'package:octodo/src/settings/paths.dart';
import 'package:path/path.dart' as p;

void main() {
  group('AgentPaths', () {
    test('keeps everything of the agent beside the settings file', () {
      const home = r'C:\Users\me';
      final settings = SettingsPaths.resolve(userHome: home).file.path;
      final paths = AgentPaths.resolve(userHome: home);

      expect(paths.root.path, p.join(p.dirname(settings), 'ai'));
      expect(paths.models.path, p.join(paths.root.path, 'models'));
      expect(paths.engine.path, p.join(paths.root.path, 'engine'));
    });

    test('follows the home the settings follow', () {
      final settings = SettingsPaths.resolve(userHome: '/home/me').file.path;
      final paths = AgentPaths.resolve(userHome: '/home/me');

      expect(
        paths.root.path,
        p.join(p.dirname(settings), 'ai'),
      );
    });
  });

  group('AgentFileSystemService', () {
    late Directory root;
    late Directory models;
    late AgentFileSystemService service;

    setUp(() {
      root = Directory.systemTemp.createTempSync('octodo_agent_fs_test');
      models = Directory(p.join(root.path, 'ai', 'models'));
      service = AgentFileSystemService(models: models);
    });

    tearDown(() => root.deleteSync(recursive: true));

    test('a model is found by its name in Octodo\'s folder', () async {
      final where = await service.getWriteTargetPath('gemma.litertlm');

      expect(where, p.join(models.path, 'gemma.litertlm'));
      expect(await service.getReadTargetPath('gemma.litertlm'), where);
      expect(await service.getModelStorageDirectory(), models.path);
      // The folder is made when the first model is written.
      expect(models.existsSync(), isTrue);
    });

    test('writes, reads, sizes and deletes a file', () async {
      final path = await service.getWriteTargetPath('m.bin');
      final bytes = Uint8List.fromList([1, 2, 3]);

      await service.writeFile(path, bytes);
      expect(await service.fileExists(path), isTrue);
      expect(await service.getFileSize(path), 3);
      expect(await service.readFile(path), bytes);

      await service.deleteFile(path);
      expect(await service.fileExists(path), isFalse);
      expect(await service.getFileSize(path), 0);
      await expectLater(
        service.readFile(path),
        throwsA(isA<FileSystemException>()),
      );
      // Deleting what is not there is not an error.
      await service.deleteFile(path);
    });

    test('no model comes bundled with the app', () async {
      await expectLater(
        service.getBundledResourcePath('m.bin'),
        throwsA(isA<UnsupportedError>()),
      );
    });

    test('renames a file of the framework\'s own within the folder',
        () async {
      await service.writeFile(
        await service.getWriteTargetPath('old.bin'),
        Uint8List(2),
      );

      expect(await service.adoptLegacyFile('old.bin', 'new.bin'), isTrue);
      expect(
        await service.fileExists(await service.getReadTargetPath('new.bin')),
        isTrue,
      );
      expect(
        await service.fileExists(await service.getReadTargetPath('old.bin')),
        isFalse,
      );
      // Nothing to adopt: the same name, or the new file is there.
      expect(await service.adoptLegacyFile('a', 'a'), isFalse);
      expect(await service.adoptLegacyFile('old.bin', 'new.bin'), isFalse);
    });
  });

  group('adoptLegacyModels', () {
    late Directory root;
    late Directory legacy;
    late Directory target;

    setUp(() {
      root = Directory.systemTemp.createTempSync('octodo_agent_adopt_test');
      legacy = Directory(p.join(root.path, 'framework'))..createSync();
      target = Directory(p.join(root.path, 'ai', 'models'));
    });

    tearDown(() => root.deleteSync(recursive: true));

    File inLegacy(String name) => File(p.join(legacy.path, name));

    test('moves the models named, and only those', () async {
      inLegacy('a.litertlm').writeAsStringSync('a');
      inLegacy('b.litertlm').writeAsStringSync('b');
      inLegacy('not-a-model.bin').writeAsStringSync('x');

      final moved = await adoptLegacyModels(
        legacy: legacy,
        target: target,
        fileNames: ['a.litertlm', 'b.litertlm'],
      );

      expect(moved, 2);
      expect(File('${target.path}/a.litertlm').readAsStringSync(), 'a');
      expect(File('${target.path}/b.litertlm').readAsStringSync(), 'b');
      expect(inLegacy('a.litertlm').existsSync(), isFalse);
      expect(inLegacy('not-a-model.bin').existsSync(), isTrue);
    });

    test('leaves a model that is in Octodo\'s folder already', () async {
      target.createSync(recursive: true);
      File('${target.path}/a.litertlm').writeAsStringSync('new');
      inLegacy('a.litertlm').writeAsStringSync('old');

      final moved = await adoptLegacyModels(
        legacy: legacy,
        target: target,
        fileNames: ['a.litertlm'],
      );

      expect(moved, 0);
      expect(File('${target.path}/a.litertlm').readAsStringSync(), 'new');
    });

    test('has nothing to do for a model the framework\'s folder lacks',
        () async {
      final moved = await adoptLegacyModels(
        legacy: legacy,
        target: target,
        fileNames: ['elsewhere.litertlm'],
      );

      expect(moved, 0);
      expect(target.existsSync(), isTrue);
    });

    test('follows no path out of either folder', () async {
      final outside = File(p.join(root.path, 'outside.litertlm'))
        ..writeAsStringSync('keep');
      final moved = await adoptLegacyModels(
        legacy: legacy,
        target: target,
        fileNames: [p.join('..', 'outside.litertlm'), ''],
      );

      expect(moved, 0);
      expect(outside.readAsLinesSync(), ['keep']);
    });

    test('is nothing to do when the framework has no folder', () async {
      legacy.deleteSync();

      final moved = await adoptLegacyModels(
        legacy: legacy,
        target: target,
        fileNames: ['a.litertlm'],
      );

      expect(moved, 0);
      expect(target.existsSync(), isFalse);
    });
  });
}
