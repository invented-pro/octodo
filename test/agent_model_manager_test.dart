import 'dart:async';
import 'dart:io';

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:octodo/src/agent/agent_models.dart';
import 'package:octodo/src/agent/model_manager.dart';

/// In-memory [AgentModelStore]. Records what the manager asked for so a
/// test can assert on the calls, not only on the resulting state. A
/// download is named by its site and file: `huggingface.co/<file>`.
class FakeStore implements AgentModelStore {
  final installed = <String>{};

  String? active;

  /// Where each installed file reads from; a downloaded model gets a
  /// path in the engine's own directory.
  final paths = <String, String>{};

  /// Every download asked for, oldest first.
  final downloads = <String>[];
  final registrations = <String>[];
  final removals = <String>[];

  /// Downloads of these `host/file` keys fail with a network error.
  final unreachable = <String>{};

  /// Downloads of these `host/file` keys deliver a file that is not the
  /// one the catalog pins.
  final corrupt = <String>{};

  /// Every download fails with this, as a cancel does.
  DownloadCancelledException? cancelledWith;

  /// Downloads of these `host/file` keys report their start and then go
  /// quiet until their token is cancelled, as a stalled download does.
  final stalled = <String>{};

  /// Downloads of these `host/file` keys report progress every few
  /// milliseconds for a while: slow, but alive.
  final crawling = <String>{};

  /// Downloads of these `host/file` keys never return, whatever happens
  /// to their token.
  final ignoreCancel = <String>{};

  /// The downloads that ended because their token was cancelled.
  final cancelledDownloads = <String>[];

  /// Downloads wait for this gate when it is set; a test uses it to look
  /// at the manager mid-download and to queue a second operation.
  Completer<void>? downloadGate;

  static String key(Uri site, AgentModel model) =>
      '${site.host}/${model.fileName}';

  String enginePath(AgentModel model, {bool bad = false}) =>
      '/engine/models/${bad ? 'corrupt-' : ''}${model.fileName}';

  @override
  String? activeFileName() => active;

  @override
  Future<Set<String>> installedFileNames() async => {...installed};

  @override
  Future<void> download(
    AgentModel model, {
    required Uri site,
    required void Function(int percent) onProgress,
    CancelToken? cancelToken,
  }) async {
    final name = key(site, model);
    downloads.add(name);
    onProgress(0);
    if (stalled.contains(name)) {
      final token = cancelToken ?? (throw StateError('no token to cancel'));
      await token.whenCancelled;
      cancelledDownloads.add(name);
      throw DownloadCancelledException(
        token.cancelReason ?? 'cancelled',
        StackTrace.current,
      );
    }
    if (ignoreCancel.contains(name)) await Completer<void>().future;
    if (crawling.contains(name)) {
      for (var percent = 1; percent <= 6; percent++) {
        await Future<void>.delayed(const Duration(milliseconds: 8));
        onProgress(percent * 15);
      }
    }
    onProgress(37);
    final gate = downloadGate;
    if (gate != null) await gate.future;
    if (cancelledWith case final cancel?) {
      cancelledDownloads.add(name);
      throw cancel;
    }
    if (unreachable.contains(name)) throw StateError('network down');
    onProgress(99);
    final bad = corrupt.contains(name);
    installed.add(model.fileName);
    paths[model.fileName] = enginePath(model, bad: bad);
    active = model.fileName;
    onProgress(100);
  }

  @override
  Future<void> registerFile(AgentModel model, String path) async {
    registrations.add('${model.fileName}@$path');
    installed.add(model.fileName);
    paths[model.fileName] = path;
    active = model.fileName;
  }

  @override
  Future<String> filePath(String fileName) async =>
      paths[fileName] ?? (throw StateError('no path for $fileName'));

  @override
  Future<void> uninstall(String fileName) async {
    removals.add(fileName);
    installed.remove(fileName);
    paths.remove(fileName);
    if (active == fileName) active = null;
  }
}

/// A store whose `download` throws on the catalog's site before it
/// returns a future, the way an implementation that is not `async`
/// would. The manager must still try the next site.
class _ThrowsSyncStore implements AgentModelStore {
  _ThrowsSyncStore(this.inner, {this.everywhere = false});

  final FakeStore inner;
  final bool everywhere;

  /// Every site the manager asked, in order.
  final asked = <Uri>[];

  @override
  Future<void> download(
    AgentModel model, {
    required Uri site,
    required void Function(int percent) onProgress,
    CancelToken? cancelToken,
  }) {
    asked.add(site);
    if (everywhere || site == kModelCatalogSite) {
      throw StateError('threw before returning');
    }
    return inner.download(
      model,
      site: site,
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
  }

  @override
  Future<Set<String>> installedFileNames() => inner.installedFileNames();

  @override
  String? activeFileName() => inner.activeFileName();

  @override
  Future<void> registerFile(AgentModel model, String path) =>
      inner.registerFile(model, path);

  @override
  Future<String> filePath(String fileName) => inner.filePath(fileName);

  @override
  Future<void> uninstall(String fileName) => inner.uninstall(fileName);
}

void main() {
  late FakeStore store;
  late ModelManager manager;

  final e2b = AgentModel.defaultModel;
  final e4b = AgentModel.byId('gemma-4-e4b-it')!;
  final qwen3 = AgentModel.byId('qwen3-0.6b')!;

  /// The catalog's hash for every file but a corrupt download.
  Future<String?> shaOf(String path) async => path.contains('corrupt')
      ? 'deadbeef'
      : AgentModel.byFileName(
          path.split(RegExp(r'[/\\]')).last,
        )?.file.sha256;

  ModelManager newManager({
    List<Uri>? sites,
    Duration stallTimeout = kAgentDownloadStallTimeout,
    Duration stallGrace = kAgentDownloadStallGrace,
    Future<int> Function(String path)? fileSizeOf,
    Future<String?> Function(String path)? sha256Of,
    AgentModelStore? storeOverride,
  }) =>
      ModelManager(
        store: storeOverride ?? store,
        sites: sites,
        stallTimeout: stallTimeout,
        stallGrace: stallGrace,
        fileSizeOf: fileSizeOf,
        sha256Of: sha256Of ?? shaOf,
      );

  AgentModelStatus statusOf(AgentModel model) =>
      manager.statuses.singleWhere((s) => s.model == model);

  setUp(() {
    store = FakeStore();
    manager = newManager();
  });

  group('ModelManager.refresh', () {
    test('says nothing until the store has been read', () {
      expect(manager.statuses, isEmpty);
      expect(manager.activeModel, isNull);
    });

    test('reports missing, installed and active', () async {
      store.installed.addAll([e4b.fileName, e2b.fileName]);
      store.active = e2b.fileName;
      await manager.refresh();
      expect(statusOf(e2b).state, AgentModelState.active);
      expect(statusOf(e4b).state, AgentModelState.installed);
      expect(statusOf(qwen3).state, AgentModelState.missing);
      expect(manager.activeModel, e2b);
      expect(manager.statuses.map((s) => s.model), AgentModel.all);
    });

    test('an active model outside the picker is no agent model', () async {
      store.active = 'some-other-model.litertlm';
      await manager.refresh();
      expect(manager.activeModel, isNull);
      expect(statusOf(e2b).state, AgentModelState.missing);
    });
  });

  group('ModelManager.install', () {
    test("downloads a missing model from the catalog's site", () async {
      await manager.refresh();
      await manager.install(e2b);
      expect(store.downloads, ['huggingface.co/${e2b.fileName}']);
      expect(store.registrations, isEmpty);
      expect(statusOf(e2b).state, AgentModelState.active);
      expect(statusOf(e2b).busy, isFalse);
      expect(manager.activeModel, e2b);
      expect(manager.downloadSiteOf[e2b.fileName], kModelCatalogSite);
    });

    test('reports progress and the download while it runs', () async {
      await manager.refresh();
      store.downloadGate = Completer<void>();
      final states = <(AgentModelState, int?)>[];
      void record() {
        final s = statusOf(e2b);
        states.add((s.state, s.progress));
      }

      manager.addListener(record);
      final installing = manager.install(e2b);
      await Future<void>.delayed(Duration.zero);
      final mid = statusOf(e2b);
      expect(mid.state, AgentModelState.downloading);
      expect(mid.progress, 37);
      expect(mid.busy, isTrue);
      expect(statusOf(e4b).busy, isFalse);

      store.downloadGate!.complete();
      await installing;
      manager.removeListener(record);
      expect(states.first, (AgentModelState.downloading, 0));
      expect(states.last, (AgentModelState.active, null));
    });

    test('an installed model is activated, not downloaded again', () async {
      store.installed.add(e2b.fileName);
      store.paths[e2b.fileName] = store.enginePath(e2b);
      store.active = e4b.fileName;
      store.installed.add(e4b.fileName);
      await manager.refresh();

      await manager.install(e2b);
      expect(store.downloads, isEmpty);
      expect(store.registrations, ['${e2b.fileName}@${store.enginePath(e2b)}']);
      expect(manager.activeModel, e2b);
    });

    test('a store that throws before returning a future is tried on the '
        'next site', () async {
      final throwing = _ThrowsSyncStore(store);
      manager = newManager(storeOverride: throwing);
      await manager.refresh();

      await manager.install(e2b);

      expect(throwing.asked.map((site) => site.host), [
        'huggingface.co',
        'hf-mirror.com',
      ]);
      expect(statusOf(e2b).state, AgentModelState.active);
    });

    test('when every site throws before returning, the install says so',
        () async {
      manager = newManager(
        storeOverride: _ThrowsSyncStore(store, everywhere: true),
      );
      await manager.refresh();

      await expectLater(
        manager.install(e2b),
        throwsA(
          isA<AgentModelException>().having(
            (e) => e.message,
            'message',
            allOf(contains('huggingface.co'), contains('threw before returning')),
          ),
        ),
      );
      expect(statusOf(e2b).state, AgentModelState.missing);
      expect(statusOf(e2b).busy, isFalse);
    });

    test('a failed download leaves the model missing and surfaces', () async {
      await manager.refresh();
      store.unreachable.addAll([
        FakeStore.key(kModelCatalogSite, e2b),
        FakeStore.key(kModelMirrorSite, e2b),
      ]);
      await expectLater(
        manager.install(e2b),
        throwsA(
          isA<AgentModelException>().having(
            (e) => e.message,
            'message',
            allOf(contains('huggingface.co'), contains('network down')),
          ),
        ),
      );
      final status = statusOf(e2b);
      expect(status.state, AgentModelState.missing);
      expect(status.progress, isNull);
      expect(status.busy, isFalse);
    });
  });

  group('ModelManager download sites', () {
    test('falls back to the mirror when the catalog site does not answer',
        () async {
      await manager.refresh();
      store.unreachable.add(FakeStore.key(kModelCatalogSite, qwen3));

      await manager.install(qwen3);
      expect(store.downloads, [
        'huggingface.co/${qwen3.fileName}',
        'hf-mirror.com/${qwen3.fileName}',
      ]);
      expect(manager.activeModel, qwen3);
      expect(manager.downloadSiteOf[qwen3.fileName], kModelMirrorSite);
    });

    test('the site that delivered goes first from then on', () async {
      await manager.refresh();
      for (final model in AgentModel.all) {
        store.unreachable.add(FakeStore.key(kModelCatalogSite, model));
      }

      await manager.install(qwen3);
      expect(store.downloads, [
        'huggingface.co/${qwen3.fileName}',
        'hf-mirror.com/${qwen3.fileName}',
      ]);
      store.downloads.clear();

      await manager.install(e2b);
      expect(store.downloads, ['hf-mirror.com/${e2b.fileName}']);
    });

    test('configured for the mirror alone, it never asks huggingface.co',
        () async {
      manager = newManager(sites: [kModelMirrorSite]);
      await manager.refresh();
      await manager.install(e2b);
      expect(store.downloads, ['hf-mirror.com/${e2b.fileName}']);
    });

    test('a cancelled download is not retried on the next site', () async {
      await manager.refresh();
      store.unreachable.add(FakeStore.key(kModelCatalogSite, e2b));
      final cancel = DownloadCancelledException(
        'user cancelled',
        StackTrace.current,
      );
      store.cancelledWith = cancel;

      await expectLater(manager.install(e2b), throwsA(same(cancel)));
      expect(store.downloads, ['huggingface.co/${e2b.fileName}']);
      expect(statusOf(e2b).state, AgentModelState.missing);
    });

    test('a file that is not the pinned one is dropped, then the next site',
        () async {
      await manager.refresh();
      store.corrupt.add(FakeStore.key(kModelCatalogSite, e2b));

      await manager.install(e2b);
      expect(store.downloads, [
        'huggingface.co/${e2b.fileName}',
        'hf-mirror.com/${e2b.fileName}',
      ]);
      // The wrong file did not stay behind as an installed model.
      expect(store.removals, [e2b.fileName]);
      expect(manager.activeModel, e2b);
      expect(store.paths[e2b.fileName], store.enginePath(e2b));
    });

    test('no site delivering the pinned file leaves the model missing',
        () async {
      await manager.refresh();
      store.corrupt.addAll([
        FakeStore.key(kModelCatalogSite, e2b),
        FakeStore.key(kModelMirrorSite, e2b),
      ]);

      await expectLater(
        manager.install(e2b),
        throwsA(
          isA<AgentModelException>().having(
            (e) => e.message,
            'message',
            contains('SHA-256'),
          ),
        ),
      );
      expect(store.installed, isEmpty);
      expect(statusOf(e2b).state, AgentModelState.missing);
    });
  });

  group('ModelManager stall watchdog', () {
    // A watchdog that fires in milliseconds; the real one waits minutes.
    ModelManager quickToStall({List<Uri>? sites}) => newManager(
          sites: sites,
          stallTimeout: const Duration(milliseconds: 20),
          stallGrace: const Duration(milliseconds: 40),
        );

    test('a download that stops reporting progress is cancelled, and the '
        'next site is tried', () async {
      manager = quickToStall();
      await manager.refresh();
      final catalog = FakeStore.key(kModelCatalogSite, qwen3);
      store.stalled.add(catalog);

      await manager.install(qwen3);
      expect(store.downloads, [catalog, 'hf-mirror.com/${qwen3.fileName}']);
      expect(store.cancelledDownloads, [catalog]);
      expect(manager.activeModel, qwen3);
      expect(manager.downloadSiteOf[qwen3.fileName], kModelMirrorSite);
    });

    test('when every site stalls, the download fails and says so', () async {
      manager = quickToStall();
      await manager.refresh();
      store.stalled.addAll([
        FakeStore.key(kModelCatalogSite, e2b),
        FakeStore.key(kModelMirrorSite, e2b),
      ]);

      await expectLater(
        manager.install(e2b),
        throwsA(
          isA<AgentModelException>().having(
            (e) => e.message,
            'message',
            contains('no progress'),
          ),
        ),
      );
      expect(store.downloads, [
        'huggingface.co/${e2b.fileName}',
        'hf-mirror.com/${e2b.fileName}',
      ]);
      expect(statusOf(e2b).state, AgentModelState.missing);
      expect(statusOf(e2b).busy, isFalse);
    });

    test('a download that keeps moving is not cancelled', () async {
      // A watchdog far slower than the fake's ticks: the point is that
      // progress keeps arriving, and one 8 ms tick a busy machine
      // stretches past 20 ms would read as a stall.
      manager = newManager(stallTimeout: const Duration(milliseconds: 200));
      await manager.refresh();
      final catalog = FakeStore.key(kModelCatalogSite, e2b);
      store.crawling.add(catalog);

      await manager.install(e2b);
      expect(store.downloads, [catalog]);
      expect(store.cancelledDownloads, isEmpty);
      expect(manager.activeModel, e2b);
      expect(manager.downloadSiteOf[e2b.fileName], kModelCatalogSite);
    });

    test('a stalled download that ignores its cancel is reported, not '
        'waited for', () async {
      manager = quickToStall();
      await manager.refresh();
      final catalog = FakeStore.key(kModelCatalogSite, e2b);
      store.ignoreCancel.add(catalog);

      await expectLater(
        manager.install(e2b),
        throwsA(
          isA<AgentModelException>().having(
            (e) => e.message,
            'message',
            contains('did not stop'),
          ),
        ),
      );
      // No second site beside a download that may still be running.
      expect(store.downloads, [catalog]);
      expect(statusOf(e2b).state, AgentModelState.missing);
      expect(statusOf(e2b).busy, isFalse);
    });
  });

  group('ModelManager.activate', () {
    test('refuses a model that is not installed', () async {
      store.installed.add(e4b.fileName);
      await manager.refresh();
      await expectLater(
        manager.activate(e2b),
        throwsA(isA<AgentModelException>()),
      );
      expect(store.registrations, isEmpty);
    });

    test('re-registers the installed file where it is', () async {
      store.installed.add(qwen3.fileName);
      store.paths[qwen3.fileName] = '/usb/models/${qwen3.fileName}';
      await manager.refresh();

      await manager.activate(qwen3);
      expect(store.downloads, isEmpty);
      expect(store.registrations, [
        '${qwen3.fileName}@/usb/models/${qwen3.fileName}',
      ]);
      expect(manager.activeModel, qwen3);
      expect(statusOf(qwen3).state, AgentModelState.active);
    });
  });

  group('ModelManager.uninstall', () {
    test('removes the model and its active state', () async {
      store.installed.add(e2b.fileName);
      store.paths[e2b.fileName] = store.enginePath(e2b);
      store.active = e2b.fileName;
      await manager.refresh();

      await manager.uninstall(e2b);
      expect(store.removals, [e2b.fileName]);
      expect(statusOf(e2b).state, AgentModelState.missing);
      expect(manager.activeModel, isNull);
    });

    test('refuses a model that is not installed', () async {
      await manager.refresh();
      await expectLater(
        manager.uninstall(e2b),
        throwsA(isA<AgentModelException>()),
      );
      expect(store.removals, isEmpty);
    });
  });

  group('ModelManager.installFromFile', () {
    late Directory dir;
    late File right;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('octodo_agent_test');
      right = await File(
        '${dir.path}${Platform.pathSeparator}${qwen3.fileName}',
      ).writeAsString('x');
    });

    tearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    test('refuses a file that is not there', () async {
      await manager.refresh();
      await expectLater(
        manager.installFromFile(e2b, '${dir.path}/nowhere.litertlm'),
        throwsA(isA<AgentModelException>()),
      );
      expect(store.registrations, isEmpty);
    });

    test("refuses a file that is not the catalog's size", () async {
      await manager.refresh();
      await expectLater(
        manager.installFromFile(qwen3, right.path),
        throwsA(
          isA<AgentModelException>().having(
            (e) => e.message,
            'message',
            contains('${qwen3.file.sizeBytes} bytes'),
          ),
        ),
      );
      expect(store.registrations, isEmpty);
    });

    test("refuses a file of the catalog's size but not its hash", () async {
      manager = newManager(
        fileSizeOf: (_) async => qwen3.file.sizeBytes,
        sha256Of: (_) async => 'deadbeef',
      );
      await manager.refresh();
      await expectLater(
        manager.installFromFile(qwen3, right.path),
        throwsA(
          isA<AgentModelException>().having(
            (e) => e.message,
            'message',
            contains('SHA-256'),
          ),
        ),
      );
      expect(store.registrations, isEmpty);
    });

    test("registers a file of the catalog's size and hash", () async {
      manager = newManager(
        fileSizeOf: (_) async => qwen3.file.sizeBytes,
      );
      await manager.refresh();
      await manager.installFromFile(qwen3, right.path);
      final absolute = File(right.path).absolute.path;
      expect(store.registrations, ['${qwen3.fileName}@$absolute']);
      expect(manager.activeModel, qwen3);
      expect(await manager.pathOf(qwen3), absolute);
    });
  });

  group('ModelManager ordering', () {
    test('a second operation waits for the first', () async {
      await manager.refresh();
      store.downloadGate = Completer<void>();
      final first = manager.install(qwen3);
      await Future<void>.delayed(Duration.zero);
      var secondDone = false;
      final second = manager.install(e2b).then((_) => secondDone = true);

      // Let the queued operation run: it must still be waiting.
      await Future<void>.delayed(Duration.zero);
      expect(store.downloads, ['huggingface.co/${qwen3.fileName}']);
      expect(secondDone, isFalse);

      store.downloadGate!.complete();
      await first;
      await second;
      expect(store.downloads, [
        'huggingface.co/${qwen3.fileName}',
        'huggingface.co/${e2b.fileName}',
      ]);
      expect(manager.activeModel, e2b);
    });

    test("one operation's failure does not stop the next", () async {
      await manager.refresh();
      for (final site in kAgentDownloadSites) {
        store.unreachable.add(FakeStore.key(site, qwen3));
      }
      final first = manager.install(qwen3);
      final second = manager.install(e2b);
      await expectLater(first, throwsA(isA<AgentModelException>()));
      await second;
      expect(manager.activeModel, e2b);
      expect(statusOf(qwen3).state, AgentModelState.missing);
      expect(statusOf(e2b).state, AgentModelState.active);
    });
  });
}
