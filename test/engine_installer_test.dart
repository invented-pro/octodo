import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:octodo/src/agent/engine_bundle.dart';
import 'package:octodo/src/agent/engine_installer.dart';
import 'package:path/path.dart' as p;

import 'agent_engine_fakes.dart';

/// For an install that is expected to fail: what it failed with.
EngineInstallException? nothing(void _) => null;

EngineInstallException engineFailure(Object error) =>
    error as EngineInstallException;

void main() {
  late Directory root;
  late Directory platform;
  late Directory target;
  late FakeFetcher fetcher;

  final first = kAgentEngineSites[0];
  final second = kAgentEngineSites[1];

  final libraries = {
    'LiteRtLm.dll': libraryBytes(5000, 1),
    'LiteRt.dll': libraryBytes(3000, 2),
  };

  setUp(() {
    root = Directory.systemTemp.createTempSync('octodo_engine_test');
    // `ai/engine/windows_x86_64/native-v-test`, as the runtime lays it
    // out: a folder per platform, and beneath that one per release.
    platform = Directory('${root.path}/engine/windows_x86_64')
      ..createSync(recursive: true);
    target = Directory('${platform.path}/native-v-test');
    fetcher = FakeFetcher();
  });

  tearDown(() => root.deleteSync(recursive: true));

  /// An installer for an archive [bytes] long, pinned to [bytes].
  EngineInstaller installerFor(Uint8List bytes) => EngineInstaller(
    directory: target,
    bundle: EngineBundle(
      releaseTag: 'native-v-test',
      platform: 'windows_x86_64',
      archiveBytes: bytes.length,
      sha256: sha256.convert(bytes).toString(),
      mainLibrary: 'LiteRtLm.dll',
    ),
    fetcher: fetcher,
  );

  /// Serves [bytes] from [site], and nothing from anywhere else.
  void serve(Uint8List bytes, Uri site) =>
      fetcher.serving[FakeFetcher.key(site, installerFor(bytes).bundle)] =
          bytes;

  /// What is in the platform's folder besides the release's own.
  List<String> leftovers() => [
    for (final entry in platform.listSync())
      if (p.basename(entry.path) != p.basename(target.path))
        p.relative(entry.path, from: platform.path),
  ];

  test('puts the libraries where the runtime loads them from', () async {
    final bytes = engineArchive(libraries);
    serve(bytes, second);
    final progress = <(int, double?)>[];
    final installer = installerFor(bytes);

    expect(installer.isInstalled, isFalse);
    await installer.install(
      onProgress: (received, fraction) => progress.add((received, fraction)),
    );

    expect(installer.isInstalled, isTrue);
    expect(
      File('${target.path}/LiteRtLm.dll').readAsBytesSync(),
      libraries['LiteRtLm.dll'],
    );
    expect(
      File('${target.path}/LiteRt.dll').readAsBytesSync(),
      libraries['LiteRt.dll'],
    );
    expect(progress.last, (bytes.length, 1.0));
    // Not the archive, nor the folder it was unpacked into.
    expect(leftovers(), isEmpty);
  });

  test('there is nothing to do once the libraries are there', () async {
    final bytes = engineArchive(libraries);
    serve(bytes, second);
    await installerFor(bytes).install(onProgress: (_, _) {});

    fetcher.failing[FakeFetcher.key(second, installerFor(bytes).bundle)] =
        const SocketException('offline');
    final before = fetcher.asked.length;
    await installerFor(bytes).install(onProgress: (_, _) {});

    expect(fetcher.asked.length, before);
    expect(installerFor(bytes).isInstalled, isTrue);
  });

  test(
    'tries the sites in order and keeps what the first to serve the pin '
    'delivered',
    () async {
      final bytes = engineArchive(libraries);
      final bundle = installerFor(bytes).bundle;
      serve(bytes, second);

      await installerFor(bytes).install(onProgress: (_, _) {});

      expect(
        fetcher.asked.map((uri) => uri.host),
        [first.host, second.host],
      );
      expect(fetcher.asked.first, bundle.uriAt(first));
      expect(installerFor(bytes).isInstalled, isTrue);
    },
  );

  test(
    'an archive that is not the pinned one is refused on that site',
    () async {
      final bytes = engineArchive(libraries);
      serve(engineArchive({'LiteRtLm.dll': libraryBytes(5000, 9)}), first);
      serve(bytes, second);

      await installerFor(bytes).install(onProgress: (_, _) {});

      expect(
        File('${target.path}/LiteRtLm.dll').readAsBytesSync(),
        libraries['LiteRtLm.dll'],
      );
      expect(fetcher.asked, hasLength(2));
    },
  );

  test("lists every site's failure when none delivered", () async {
    final bytes = engineArchive(libraries);
    fetcher.failing[FakeFetcher.key(first, installerFor(bytes).bundle)] =
        const SocketException('offline');
    serve(engineArchive({'LiteRtLm.dll': libraryBytes(9, 9)}), second);

    final failure = await installerFor(bytes)
        .install(onProgress: (_, _) {})
        .then<EngineInstallException?>(nothing, onError: engineFailure);

    expect(failure, isA<EngineInstallException>());
    expect(failure!.causes, hasLength(2));
    expect(failure.causes.first, contains(first.host));
    expect(failure.causes.last, contains(second.host));
    expect(installerFor(bytes).isInstalled, isFalse);
    expect(leftovers(), isEmpty);
  });

  test(
    'an archive of another length than the pin is refused before it is '
    'checked',
    () async {
      final bytes = engineArchive(libraries);
      serve(bytes, second);
      fetcher.lengthInstead = bytes.length + 1;

      final failure = await installerFor(bytes)
          .install(onProgress: (_, _) {})
          .then<EngineInstallException?>(nothing, onError: engineFailure);

      expect(failure, isA<EngineInstallException>());
      expect(failure!.toString(), contains('pinned to one of'));
      expect(installerFor(bytes).isInstalled, isFalse);
      expect(leftovers(), isEmpty);
    },
  );

  test('goes by the bytes when the server names no length', () async {
    final bytes = engineArchive(libraries);
    serve(bytes, second);
    fetcher.namesLength = false;
    final fractions = <double?>[];

    await installerFor(bytes).install(
      onProgress: (_, fraction) => fractions.add(fraction),
    );

    expect(fractions, [null, null]);
    expect(installerFor(bytes).isInstalled, isTrue);
  });

  test('a cancel ends the download and leaves nothing behind', () async {
    final bytes = engineArchive(libraries);
    serve(bytes, second);
    fetcher.gate = Completer<void>();
    final installer = installerFor(bytes);
    final stopped = installer.install(onProgress: (_, _) {});
    // The first half is in when the fetcher waits at its gate.
    await Future<void>.delayed(Duration.zero);
    installer.cancel('Cancelled from the Local AI panel');
    fetcher.gate!.complete();

    await expectLater(stopped, throwsA(isA<EngineDownloadCancelled>()));

    expect(installer.isInstalled, isFalse);
    expect(target.existsSync(), isFalse);
    expect(leftovers(), isEmpty);
  });

  test('a second install while one runs shares it', () async {
    final bytes = engineArchive(libraries);
    serve(bytes, second);
    fetcher.gate = Completer<void>();
    final installer = installerFor(bytes);
    final running = installer.install(onProgress: (_, _) {});
    await Future<void>.delayed(Duration.zero);

    final again = installer.install(onProgress: (_, _) {});
    expect(identical(again, running), isTrue);
    fetcher.gate!.complete();
    await running;

    // The first site was asked once and had nothing; the second was
    // asked once, by both calls.
    expect(fetcher.asked.map((uri) => uri.host), [first.host, second.host]);
    expect(installer.isInstalled, isTrue);
  });

  test(
    'an archive that holds more than libraries side by side is refused',
    () async {
      final archive = Archive()
        ..addFile(
          ArchiveFile('./lib/nested.dll', 3, Uint8List.fromList([1, 2, 3])),
        );
      final bytes = Uint8List.fromList(
        GZipEncoder().encode(TarEncoder().encode(archive))!,
      );
      serve(bytes, second);

      final failure = await installerFor(bytes)
          .install(onProgress: (_, _) {})
          .then<EngineInstallException?>(nothing, onError: engineFailure);

      expect(failure, isA<EngineInstallException>());
      expect(failure!.message, contains('nested.dll'));
      expect(target.existsSync(), isFalse);
      expect(leftovers(), isEmpty);
    },
  );

  test('an archive without the main library is refused', () async {
    final bytes = engineArchive({'other.dll': libraryBytes(10, 3)});
    serve(bytes, second);

    final failure = await installerFor(bytes)
        .install(onProgress: (_, _) {})
        .then<EngineInstallException?>(nothing, onError: engineFailure);

    expect(failure, isA<EngineInstallException>());
    expect(failure!.message, contains('LiteRtLm.dll'));
    expect(target.existsSync(), isFalse);
    expect(leftovers(), isEmpty);
  });

  test(
    "an older release's folder goes once the new one is in place, and a "
    'staging folder of a run that died goes at the start',
    () async {
      final older = Directory('${platform.path}/native-v0.18.0')
        ..createSync();
      File('${older.path}/LiteRtLm.dll').writeAsStringSync('old');
      final staging = Directory('${platform.path}/.unpack-999')
        ..createSync();
      final bytes = engineArchive(libraries);
      serve(bytes, second);

      await installerFor(bytes).install(onProgress: (_, _) {});

      expect(older.existsSync(), isFalse);
      expect(staging.existsSync(), isFalse);
      expect(leftovers(), isEmpty);
      expect(installerFor(bytes).isInstalled, isTrue);
    },
  );
}
