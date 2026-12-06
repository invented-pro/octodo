// Tests for the on-device AI runtime's care of the engine's libraries
// (docs/ai-integration-plan.md, section 2.5): when it says they are
// missing, how a download is reported, and what a cancellation, a
// failure and a retry each leave behind. The installer is the real one,
// fed by a fake fetcher, so the tests cover the whole way from "not on
// this machine" to "registered".

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:octodo/src/agent/agent_models.dart';
import 'package:octodo/src/agent/agent_runtime.dart';
import 'package:octodo/src/agent/engine_bundle.dart';
import 'package:octodo/src/agent/engine_installer.dart';
import 'package:octodo/src/agent/model_manager.dart';
import 'package:path/path.dart' as p;

import 'agent_engine_fakes.dart';

/// The smallest [AgentModelStore] a manager can be made over.
class _Store implements AgentModelStore {
  @override
  Future<Set<String>> installedFileNames() async => {};

  @override
  String? activeFileName() => null;

  @override
  Future<void> download(
    AgentModel model, {
    required Uri site,
    required void Function(int percent) onProgress,
    CancelToken? cancelToken,
  }) => throw UnsupportedError('no downloads in this test');

  @override
  Future<void> registerFile(AgentModel model, String path) async {}

  @override
  Future<String> filePath(String fileName) async => '/models/$fileName';

  @override
  Future<void> uninstall(String fileName) async {}
}

void main() {
  late Directory root;
  late Uint8List bytes;
  late EngineBundle bundle;
  late FakeFetcher fetcher;
  late EngineInstaller installer;

  /// The library folders each registration was handed.
  final registered = <Directory?>[];

  /// The only site the tests serve from.
  final site = kAgentEngineSites.last;

  setUp(() {
    root = Directory.systemTemp.createTempSync('octodo_agent_runtime_test');
    bytes = engineArchive({'LiteRtLm.dll': libraryBytes(3000000, 1)});
    bundle = EngineBundle(
      releaseTag: 'native-v-test',
      platform: 'windows_x86_64',
      archiveBytes: bytes.length,
      sha256: sha256.convert(bytes).toString(),
      mainLibrary: 'LiteRtLm.dll',
    );
    fetcher = FakeFetcher();
    installer = EngineInstaller(
      directory: Directory(
        p.join(root.path, 'engine', 'windows_x86_64', 'native-v-test'),
      ),
      bundle: bundle,
      fetcher: fetcher,
      sites: [site],
    );
    registered.clear();
  });

  tearDown(() => root.deleteSync(recursive: true));

  /// A runtime over the test's parts. Without [installer] it is a
  /// build that carries the engine; [register] stands in for the
  /// framework's registration.
  AgentRuntime runtimeWith({
    EngineInstaller? installer,
    Future<ModelManager> Function(Directory? libraries)? register,
  }) => AgentRuntime.forTest(
    installer: installer,
    register:
        register ??
        (libraries) async {
          registered.add(libraries);
          return ModelManager(store: _Store());
        },
  );

  /// Has the one site serve the pinned archive.
  void serve() => fetcher.serving[FakeFetcher.key(site, bundle)] = bytes;

  /// Runs [body] until [runtime] is in [state].
  Future<void> settleIn(AgentRuntime runtime, AgentEngineState state) async {
    for (var i = 0; i < 200 && runtime.engineState != state; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(runtime.engineState, state);
  }

  group('AgentRuntime', () {
    test('a build that carries the engine registers it at start', () async {
      final runtime = runtimeWith();
      final states = <AgentEngineState>[];
      runtime.addListener(() => states.add(runtime.engineState));

      expect(runtime.engineState, AgentEngineState.present);
      expect(runtime.engineDownloads, isFalse);

      runtime.start();
      await runtime.ready;
      await runtime.ready;

      expect(registered, [null]);
      expect(runtime.engineState, AgentEngineState.present);
      expect(runtime.models, isA<ModelManager>());
    });

    test('a build that downloads it says so until it is', () async {
      final runtime = runtimeWith(installer: installer);
      final states = <AgentEngineState>[];
      runtime.addListener(() => states.add(runtime.engineState));

      expect(runtime.engineState, AgentEngineState.checking);
      expect(runtime.engineDownloads, isTrue);
      expect(runtime.engineArchiveBytes, bytes.length);
      await expectLater(
        runtime.ready,
        throwsA(isA<AgentEngineUnavailable>()),
      );

      expect(states.last, AgentEngineState.missing);
      expect(registered, isEmpty);
    });

    test('downloading puts the engine on the machine and registers it',
        () async {
      serve();
      final runtime = runtimeWith(installer: installer);
      final states = <AgentEngineState>[];
      runtime.addListener(() => states.add(runtime.engineState));
      await expectLater(runtime.ready, throwsA(anything));
      states.clear();

      await runtime.downloadEngine();

      expect(states.first, AgentEngineState.downloading);
      expect(states.last, AgentEngineState.present);
      expect(registered.single?.path, installer.directory.path);
      expect(installer.isInstalled, isTrue);
      expect(runtime.models, isA<ModelManager>());
    });

    test('a question during the download is told the engine is on its way',
        () async {
      fetcher.gate = Completer<void>();
      serve();
      final runtime = runtimeWith(installer: installer);
      final download = runtime.downloadEngine();
      await settleIn(runtime, AgentEngineState.downloading);

      await expectLater(
        runtime.ready,
        throwsA(
          isA<AgentEngineUnavailable>().having(
            (e) => e.message,
            'message',
            contains('being downloaded'),
          ),
        ),
      );

      fetcher.gate!.complete();
      await download;
      expect(runtime.engineState, AgentEngineState.present);
    });

    test('a cancelled download leaves the engine to be downloaded again',
        () async {
      fetcher.gate = Completer<void>();
      serve();
      final runtime = runtimeWith(installer: installer);
      final download = runtime.downloadEngine();
      await settleIn(runtime, AgentEngineState.downloading);

      runtime.cancelEngineDownload();
      fetcher.gate!.complete();
      await download;

      expect(runtime.engineState, AgentEngineState.missing);
      expect(installer.isInstalled, isFalse);
      // Not the archive's part, nor a staging folder.
      expect(installer.directory.parent.listSync(), isEmpty);
    });

    test('a failed download says why, and stays said', () async {
      final runtime = runtimeWith(installer: installer);

      await runtime.downloadEngine();

      expect(runtime.engineState, AgentEngineState.failed);
      expect(runtime.engineError, isA<EngineInstallException>());
      // Asking for the engine again does not turn the failure back into
      // "missing", which the shell would answer with another download.
      await expectLater(
        runtime.ready,
        throwsA(same(runtime.engineError)),
      );
      expect(runtime.engineState, AgentEngineState.failed);

      serve();
      await runtime.downloadEngine();
      expect(runtime.engineState, AgentEngineState.present);
    });

    test('a registration that fails after the download is a failure too',
        () async {
      serve();
      var attempts = 0;
      final runtime = runtimeWith(
        installer: installer,
        register: (libraries) async {
          if (++attempts == 1) throw StateError('no engine today');
          return ModelManager(store: _Store());
        },
      );

      await runtime.downloadEngine();
      expect(runtime.engineState, AgentEngineState.failed);
      expect(runtime.engineError, isA<StateError>());
      expect(installer.isInstalled, isTrue);

      // Trying again registers what is on the machine already.
      final asked = fetcher.asked.length;
      await runtime.downloadEngine();
      expect(runtime.engineState, AgentEngineState.present);
      expect(fetcher.asked.length, asked);
      expect(attempts, 2);
    });

    test('a second download call shares the one in flight', () async {
      fetcher.gate = Completer<void>();
      serve();
      final runtime = runtimeWith(installer: installer);
      final first = runtime.downloadEngine();
      await settleIn(runtime, AgentEngineState.downloading);

      final second = runtime.downloadEngine();
      fetcher.gate!.complete();
      await Future.wait([first, second]);

      expect(fetcher.asked, hasLength(1));
      expect(runtime.engineState, AgentEngineState.present);
    });

    test('tells the download by the megabyte', () async {
      // An archive that does not compress, three megabytes of it, so
      // that what was received is about what was sent. The fetcher
      // reports at half, and at the end.
      final noisy = engineArchive({
        'LiteRtLm.dll': noisyBytes(3000000, 1),
      });
      final noisyBundle = EngineBundle(
        releaseTag: 'native-v-test',
        platform: 'windows_x86_64',
        archiveBytes: noisy.length,
        sha256: sha256.convert(noisy).toString(),
        mainLibrary: 'LiteRtLm.dll',
      );
      installer = EngineInstaller(
        directory: installer.directory,
        bundle: noisyBundle,
        fetcher: fetcher,
        sites: [site],
      );
      fetcher.serving[FakeFetcher.key(site, noisyBundle)] = noisy;
      final runtime = runtimeWith(installer: installer);
      final told = <(AgentEngineState, int)>[];
      runtime.addListener(
        () => told.add((runtime.engineState, runtime.engineReceived)),
      );

      await runtime.downloadEngine();

      // Told when it starts, at the half (1.5 MB in) and at the end;
      // then that the engine is in place.
      expect(
        told
            .where((t) => t.$1 == AgentEngineState.downloading)
            .map((t) => t.$2),
        [0, noisy.length ~/ 2, noisy.length],
      );
      expect(told.last.$1, AgentEngineState.present);
    });
  });
}
