// Puts the engine's native libraries on this machine
// (docs/ai-integration-plan.md, section 2.5): downloads the archive,
// checks it against the pin and unpacks it where the runtime loads it
// from.

import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../log.dart';
import 'engine_bundle.dart';
import 'engine_fetcher.dart';

final Logger _log = moduleLogger('agent.engine');

/// The download was ended by [EngineInstaller.cancel].
class EngineDownloadCancelled implements Exception {
  const EngineDownloadCancelled(this.reason);

  final String reason;

  @override
  String toString() => 'Cancelled: $reason';
}

/// The libraries could not be put on this machine. [causes] says what
/// each site did when the download is what failed.
class EngineInstallException implements Exception {
  const EngineInstallException(this.message, [this.causes = const []]);

  final String message;

  final List<String> causes;

  @override
  String toString() => causes.isEmpty
      ? message
      : '$message\n${causes.map((cause) => '  $cause').join('\n')}';
}

class EngineInstaller {
  EngineInstaller({
    required this.directory,
    required this.bundle,
    required this.fetcher,
    List<Uri>? sites,
  }) : sites = sites ?? kAgentEngineSites;

  /// Where the libraries are unpacked to, and loaded from. The folder
  /// is put in place whole, by a rename, so its being there means the
  /// libraries in it are complete.
  final Directory directory;

  final EngineBundle bundle;

  final EngineFetcher fetcher;

  /// Where the archive is tried, first to last.
  final List<Uri> sites;

  Future<void>? _running;
  String? _cancelled;

  /// Whether the libraries are on this machine.
  bool get isInstalled =>
      File(p.join(directory.path, bundle.mainLibrary)).existsSync();

  /// Downloads, checks and unpacks the libraries into [directory],
  /// reporting [received] bytes so far and the [fraction] of the archive
  /// they are, when the server named its length. There is nothing to do
  /// once they are there, and a second call while one is running shares
  /// it.
  ///
  /// Throws [EngineDownloadCancelled] when cancelled, and
  /// [EngineInstallException] for every other failure. Neither leaves a
  /// half of anything behind.
  Future<void> install({
    required void Function(int received, double? fraction) onProgress,
  }) {
    final running = _running;
    if (running != null) return running;
    final started = _install(onProgress).whenComplete(() => _running = null);
    _running = started;
    return started;
  }

  /// Ends the download in flight, if any.
  void cancel([String reason = 'Operation cancelled']) {
    if (_running != null) _cancelled = reason;
  }

  void _throwIfCancelled() {
    final reason = _cancelled;
    if (reason != null) throw EngineDownloadCancelled(reason);
  }

  Future<void> _install(
    void Function(int received, double? fraction) onProgress,
  ) async {
    if (isInstalled) return;
    _cancelled = null;
    final parent = directory.parent;
    await parent.create(recursive: true);
    await _removeStaleStaging(parent);
    final archive = File(p.join(parent.path, '.${bundle.archiveName}.part'));
    final staging = Directory(p.join(parent.path, '.unpack-$pid'));
    try {
      await _download(archive, onProgress);
      await _unpack(archive, staging);
      if (!File(p.join(staging.path, bundle.mainLibrary)).existsSync()) {
        throw EngineInstallException(
          '${bundle.archiveName} holds no ${bundle.mainLibrary}.',
        );
      }
      // A folder of this release that is there already is not whole:
      // the libraries would have been found in it.
      if (directory.existsSync()) await directory.delete(recursive: true);
      await staging.rename(directory.path);
    } finally {
      if (staging.existsSync()) staging.deleteSync(recursive: true);
      if (archive.existsSync()) archive.deleteSync();
    }
    await _removeOtherReleases();
    _log.info('Engine ${bundle.releaseTag} is in ${directory.path}');
  }

  /// Tries the sites in order and keeps what the first of them to serve
  /// the pinned archive delivered.
  Future<void> _download(
    File archive,
    void Function(int received, double? fraction) onProgress,
  ) async {
    final causes = <String>[];
    for (final site in sites) {
      final uri = bundle.uriAt(site);
      _log.info('Downloading the engine from ${uri.host}');
      try {
        await fetcher.fetch(
          uri,
          archive,
          onProgress: (received, total) {
            _throwIfCancelled();
            if (total != null && total != bundle.archiveBytes) {
              throw EngineInstallException(
                '${uri.host} offers an archive of $total bytes; the '
                'engine is pinned to one of ${bundle.archiveBytes}.',
              );
            }
            onProgress(
              received,
              total == null || total == 0
                  ? null
                  : (received / total).clamp(0.0, 1.0).toDouble(),
            );
          },
        );
        final digest = await _sha256(archive);
        if (digest != bundle.sha256) {
          throw EngineInstallException(
            '${uri.host} did not serve the archive the engine is pinned '
            'to: its SHA-256 is $digest.',
          );
        }
        return;
      } on EngineDownloadCancelled {
        rethrow;
      } catch (e) {
        causes.add('${uri.host}: $e');
        _log.warning('The engine could not be fetched from ${uri.host}', e);
      }
    }
    throw EngineInstallException(
      "The engine's libraries could not be downloaded.",
      causes,
    );
  }

  /// Unpacks the archive into [staging]. It holds the libraries and
  /// nothing else, side by side: the way the build hook registers them
  /// from its own copy.
  Future<void> _unpack(File archive, Directory staging) async {
    final Archive tar;
    try {
      final packed = await archive.readAsBytes();
      tar = TarDecoder().decodeBytes(GZipDecoder().decodeBytes(packed));
    } catch (e) {
      throw EngineInstallException(
        '${bundle.archiveName} could not be unpacked: $e',
      );
    }
    await staging.create(recursive: true);
    for (final entry in tar) {
      if (entry.isSymbolicLink || !entry.isFile) continue;
      // `./LiteRtLm.dll` is how the archive spells a library's name.
      final name = p.posix.normalize(entry.name);
      if (p.posix.split(name).length != 1 || name.startsWith('.')) {
        throw EngineInstallException(
          '${bundle.archiveName} holds "${entry.name}", which is not a '
          'library beside the others.',
        );
      }
      await File(
        p.join(staging.path, name),
      ).writeAsBytes(entry.content as List<int>, flush: true);
    }
  }

  /// A staging folder left by a run that died is nobody's now.
  Future<void> _removeStaleStaging(Directory parent) async {
    if (!await parent.exists()) return;
    await for (final entry in parent.list(followLinks: false)) {
      if (entry is Directory && p.basename(entry.path).startsWith('.unpack-')) {
        try {
          await entry.delete(recursive: true);
        } on FileSystemException catch (e) {
          _log.warning('Could not remove ${entry.path}', e);
        }
      }
    }
  }

  /// A folder of another release, from an earlier version of the app,
  /// is of no use now that this one's is in place.
  Future<void> _removeOtherReleases() async {
    await for (final entry in directory.parent.list(followLinks: false)) {
      if (entry is! Directory) continue;
      final name = p.basename(entry.path);
      if (name.startsWith('.') || p.equals(entry.path, directory.path)) {
        continue;
      }
      _log.info('Removing the libraries of another release: ${entry.path}');
      try {
        await entry.delete(recursive: true);
      } on FileSystemException catch (e) {
        // In use, or not Octodo's to remove: the next install tries again.
        _log.warning('Could not remove ${entry.path}', e);
      }
    }
  }

  Future<String> _sha256(File file) async =>
      (await sha256.bind(file.openRead()).first).toString();
}
