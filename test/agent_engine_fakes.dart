// Fakes shared by the tests of the engine's download: a small archive
// laid out as the engine's is, and a fetcher that serves such archives
// by address. Not a test file: nothing here runs on its own.

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:octodo/src/agent/engine_bundle.dart';
import 'package:octodo/src/agent/engine_fetcher.dart';

/// Bytes that do not compress, so an archive of them is about as long
/// as they are: for a test that goes by how much was received.
List<int> noisyBytes(int length, int seed) {
  final random = Random(seed);
  return List.generate(length, (_) => random.nextInt(256));
}

/// A tar.gz laid out as the engine's is: a folder entry, then the files,
/// each spelled `./name`.
Uint8List engineArchive(
  Map<String, List<int>> files, {
  bool folderEntry = true,
}) {
  final archive = Archive();
  if (folderEntry) {
    archive.addFile(ArchiveFile('./', 0, Uint8List(0))..isFile = false);
  }
  for (final entry in files.entries) {
    final bytes = Uint8List.fromList(entry.value);
    archive.addFile(ArchiveFile('./${entry.key}', bytes.length, bytes));
  }
  final tar = TarEncoder().encode(archive);
  return Uint8List.fromList(GZipEncoder().encode(tar)!);
}

/// Bytes that are not all zero, so a file can be told from another.
List<int> libraryBytes(int length, int seed) =>
    List.generate(length, (i) => (i + seed * 37) % 251);

/// Serves archives by `host/path`, as the real one would by address.
class FakeFetcher implements EngineFetcher {
  /// What each `host/path` serves.
  final serving = <String, Uint8List>{};

  /// What each `host/path` fails with.
  final failing = <String, Object>{};

  /// Every address asked for, oldest first.
  final asked = <Uri>[];

  /// Whether to name the archive's length. A server need not.
  bool namesLength = true;

  /// A length to name instead of the archive's own.
  int? lengthInstead;

  /// Downloads stop at [gate] half way through, when it is set.
  Completer<void>? gate;

  static String key(Uri site, EngineBundle bundle) {
    final uri = bundle.uriAt(site);
    return '${uri.host}${uri.path}';
  }

  @override
  Future<void> fetch(
    Uri uri,
    File destination, {
    required void Function(int received, int? total) onProgress,
  }) async {
    asked.add(uri);
    final key = '${uri.host}${uri.path}';
    final failure = failing[key];
    if (failure != null) throw failure;
    final bytes = serving[key];
    if (bytes == null) throw HttpException('HTTP 404', uri: uri);
    final total = lengthInstead ?? (namesLength ? bytes.length : null);
    final half = bytes.length ~/ 2;
    await destination.writeAsBytes(bytes.sublist(0, half));
    onProgress(half, total);
    if (gate != null) await gate!.future;
    await destination.writeAsBytes(
      bytes.sublist(half),
      mode: FileMode.append,
    );
    onProgress(bytes.length, total);
  }
}
