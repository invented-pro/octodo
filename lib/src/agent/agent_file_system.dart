// Octodo's storage for the framework's models. The framework resolves
// every model file through a `FileSystemService`, so Octodo gives it one
// that keeps them in its own directory (docs/ai-integration-plan.md,
// section 2.5) instead of the folder the framework picks for itself.
//
// The framework does not export its own implementation, so this is the
// whole interface. What it does with a model is simple: a model it
// downloads is looked up by file name in this folder, and a model
// installed from the user's own file keeps that file where it is, which
// the framework's own registry records.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_edge_ai/flutter_edge_ai.dart' show FileSystemService;
import 'package:path/path.dart' as p;

/// Keeps the framework's models in one folder of Octodo's.
class AgentFileSystemService implements FileSystemService {
  AgentFileSystemService({required this.models});

  /// Where the models are: `AgentPaths.models`.
  final Directory models;

  @override
  Future<String> getModelStorageDirectory() async => models.path;

  @override
  Future<String> getWriteTargetPath(String filename) async {
    await models.create(recursive: true);
    return _inModels(filename);
  }

  @override
  Future<String> getReadTargetPath(String filename) async =>
      _inModels(filename);

  String _inModels(String filename) => p.join(models.path, filename);

  @override
  Future<void> writeFile(String path, Uint8List data) async {
    final file = File(path);
    if (!await file.parent.exists()) {
      await file.parent.create(recursive: true);
    }
    await file.writeAsBytes(data);
  }

  @override
  Future<Uint8List> readFile(String path) async {
    final file = File(path);
    if (!await file.exists()) {
      throw FileSystemException('File not found', path);
    }
    return file.readAsBytes();
  }

  @override
  Future<void> deleteFile(String path) async {
    final file = File(path);
    if (await file.exists()) await file.delete();
  }

  @override
  Future<bool> fileExists(String path) => File(path).exists();

  @override
  Future<int> getFileSize(String path) async {
    final file = File(path);
    if (!await file.exists()) return 0;
    return (await file.stat()).size;
  }

  @override
  Future<String> getBundledResourcePath(String resourceName) async {
    // Octodo ships no model inside the app: they are downloaded.
    throw UnsupportedError('Octodo bundles no models.');
  }

  @override
  Future<void> registerExternalFile(
    String filename,
    String externalPath,
  ) async {
    // The framework's own registry keeps the path of a file the user
    // installed from; the folder does not.
  }

  @override
  Future<bool> adoptLegacyFile(String oldFilename, String newFilename) async {
    if (oldFilename == newFilename) return false;
    final old = File(await getReadTargetPath(oldFilename));
    final next = File(await getWriteTargetPath(newFilename));
    if (!await old.exists() || await next.exists()) return false;
    await old.rename(next.path);
    return true;
  }
}
