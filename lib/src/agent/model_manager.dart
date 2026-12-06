// The agent's model manager (docs/ai-integration-plan.md, section 3.4).
//
// A thin, UI-free layer over flutter_edge_ai's model store: it resolves
// the picker's entries against what is installed, downloads a
// missing one and checks it, runs one install at a time and reports
// progress. The framework calls sit behind [AgentModelStore], so the
// logic is tested against a fake (`test/agent_model_manager_test.dart`)
// and the real store is only the adapter at the bottom of this file.

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:path/path.dart' as p;

import '../log.dart';
import 'agent_models.dart';

final Logger _log = moduleLogger('agent.model_manager');

/// Where a download is tried, first to last: the catalog's own site,
/// then its mirror. A network that reaches huggingface.co only through a
/// proxy often gets the mirror directly, so the second site is what
/// makes a download succeed there.
final kAgentDownloadSites = [kModelCatalogSite, kModelMirrorSite];

/// How long a download may report no progress before it is given up on.
/// One percent of even the largest picker model is seconds on a slow
/// link, so this only fires on a download that has stopped.
const kAgentDownloadStallTimeout = Duration(minutes: 5);

/// How long a stalled download has to return after being cancelled before
/// its attempt is abandoned.
const kAgentDownloadStallGrace = Duration(seconds: 30);

/// Cancels a download that stops reporting progress.
///
/// The timer is restarted by every [progress]; when it runs out, [tripped]
/// completes and [onStall] is called once. The framework's downloader
/// has no timeout of its own: on a network that goes away it has been
/// seen waiting forever.
class _StallWatch {
  _StallWatch(Duration timeout, {required this.onStall})
      : _timeout = timeout {
    _arm();
  }

  final Duration _timeout;
  final void Function() onStall;
  Timer? _timer;
  final _tripped = Completer<void>();

  /// Whether the watchdog has fired.
  bool get tripped => _tripped.isCompleted;

  /// Completes when the watchdog fires.
  Future<void> get trippedFuture => _tripped.future;

  void progress() {
    if (tripped) return;
    _arm();
  }

  void _arm() {
    _timer?.cancel();
    _timer = Timer(_timeout, () {
      _tripped.complete();
      onStall();
    });
  }

  /// Disarms the watchdog; a download that ended no longer needs it.
  void stop() => _timer?.cancel();
}

/// A stalled download that ignored its cancel and never returned.
class _DownloaderStuck implements Exception {
  const _DownloaderStuck();
}

/// What the manager needs from the model store. Implemented by
/// [FlutterEdgeAiModelStore] in production and by a fake in tests.
abstract class AgentModelStore {
  /// The file names that are installed.
  Future<Set<String>> installedFileNames();

  /// The file name of the active model, or null when none is active.
  String? activeFileName();

  /// Downloads [model]'s file from [site] — the catalog's file under its
  /// pinned revision, installed under the catalog's name and checked
  /// against the catalog's size — then makes it the active model.
  Future<void> download(
    AgentModel model, {
    required Uri site,
    required void Function(int percent) onProgress,
    CancelToken? cancelToken,
  });

  /// Registers the model file already at [path] and makes it the active
  /// model. Nothing is downloaded and nothing is copied.
  Future<void> registerFile(AgentModel model, String path);

  /// Where [fileName] is read from once installed.
  Future<String> filePath(String fileName);

  /// Removes [fileName] and its install record.
  Future<void> uninstall(String fileName);
}

/// A request the manager refused, with a message fit to show.
class AgentModelException implements Exception {
  const AgentModelException(this.message);

  final String message;

  @override
  String toString() => 'AgentModelException: $message';
}

enum AgentModelState {
  /// Not installed.
  missing,

  /// Downloading; [AgentModelStatus.progress] is the file's percent.
  downloading,

  /// Installed, but another model is the active one.
  installed,

  /// Installed, and the model `getActiveModel` loads.
  active,
}

/// One picker entry, as the device has it.
@immutable
class AgentModelStatus {
  const AgentModelStatus({
    required this.model,
    required this.state,
    this.progress,
    this.busy = false,
  });

  final AgentModel model;
  final AgentModelState state;

  /// The file's percent while [state] is [AgentModelState.downloading].
  final int? progress;

  /// An install, an activation or a removal is running for this model.
  final bool busy;

  bool get isInstalled =>
      state == AgentModelState.installed || state == AgentModelState.active;
}

/// Installs, activates and removes the agent's models.
///
/// Operations run one at a time, in the order they were requested. Every
/// change is reported through [notifyListeners]; [statuses] is the state
/// to render. Call [refresh] once the engine is registered, and again
/// whenever the app starts (another process, or the user, may have
/// touched the files).
class ModelManager extends ChangeNotifier {
  ModelManager({
    required this._store,
    List<Uri>? sites,
    this.stallTimeout = kAgentDownloadStallTimeout,
    this.stallGrace = kAgentDownloadStallGrace,
    Future<int> Function(String path)? fileSizeOf,
    Future<String?> Function(String path)? sha256Of,
  })  : _fileSizeOf = fileSizeOf ?? _defaultFileSizeOf,
        _sha256Of = sha256Of ?? _defaultSha256Of,
        sites = List.of(sites ?? kAgentDownloadSites);

  final AgentModelStore _store;
  final Future<int> Function(String path) _fileSizeOf;

  /// The SHA-256 of a file, or null when it cannot be read.
  final Future<String?> Function(String path) _sha256Of;

  /// How long a download may report no progress before it is cancelled.
  final Duration stallTimeout;

  /// How long a cancelled download has to return before its attempt is
  /// abandoned.
  final Duration stallGrace;

  /// Where a download is tried, first to last. [kAgentDownloadSites] by
  /// default: the catalog's site, then its mirror.
  List<Uri> sites;

  Set<String> _installed = const {};
  String? _activeFileName;

  /// Whether the store has been read at least once. Until then nothing
  /// is known, and [statuses] is empty rather than "missing" for every
  /// model.
  bool _read = false;

  /// The site each model was last downloaded from, in this session.
  final downloadSiteOf = <String, Uri>{};

  /// The site that delivered the last file. It goes first from then on,
  /// so on a network where only the mirror answers, one download pays
  /// for a failed attempt and the rest go straight to the mirror.
  Uri? _workingSite;

  List<Uri> get _siteOrder {
    final working = _workingSite;
    if (working == null || !sites.contains(working)) return sites;
    return [working, ...sites.where((s) => s != working)];
  }

  /// The operation in flight; the next one waits for it.
  Future<void> _tail = Future<void>.value();

  List<AgentModelStatus> get statuses {
    if (!_read) return const [];
    return [
      for (final model in AgentModel.all)
        AgentModelStatus(
          model: model,
          state: _stateOf(model.fileName),
          progress: _progress[model.fileName],
          busy: _busy.contains(model.fileName),
        ),
    ];
  }

  /// The active entry, or null when no picker model is active.
  AgentModel? get activeModel => AgentModel.byFileName(_activeFileName);

  /// Where [model]'s file is read from. The engine's own directory for a
  /// download; the user's own path for a model installed from a file.
  Future<String> pathOf(AgentModel model) => _store.filePath(model.fileName);

  final Map<String, int> _progress = {};
  final Set<String> _busy = {};

  AgentModelState _stateOf(String fileName) {
    if (_progress.containsKey(fileName)) return AgentModelState.downloading;
    if (fileName == _activeFileName) return AgentModelState.active;
    if (_installed.contains(fileName)) return AgentModelState.installed;
    return AgentModelState.missing;
  }

  /// Reads what is installed and what is active.
  Future<void> refresh() => _enqueue(_readStore);

  Future<void> _readStore() async {
    final installed = await _store.installedFileNames();
    final active = _store.activeFileName();
    _installed = installed;
    _activeFileName = active;
    _read = true;
    _notify();
  }

  /// Installs [model] if it is missing, then makes it the active model.
  ///
  /// A missing model is downloaded from the first of [sites] that
  /// answers, and kept only if it is the file the catalog pins. An
  /// installed model is only activated; nothing is downloaded.
  Future<void> install(AgentModel model, {CancelToken? cancelToken}) {
    return _enqueue(() async {
      if (_installed.contains(model.fileName)) {
        await _activate(model);
        return;
      }
      await _guarded(
        model: model,
        download: true,
        action: () async {
          try {
            await _download(model, cancelToken);
          } finally {
            // Also on a failure or a cancel: the state must say what the
            // store really holds now.
            await _readStore();
          }
        },
      );
    });
  }

  /// Tries each site in turn until one delivers the catalog's file.
  ///
  /// A download the caller cancelled is not retried. Every other failure
  /// moves on to the next site, dropping whatever that attempt left
  /// installed, and the last failure is what the caller sees.
  ///
  /// A watchdog cancels an attempt that reports no progress for
  /// [stallTimeout]: the framework's downloader can otherwise wait
  /// forever once a network has gone away. If it does not return within
  /// [stallGrace] of being cancelled, the attempt is abandoned and the
  /// caller is told, rather than the next site being tried beside a
  /// download that may still be running.
  Future<void> _download(AgentModel model, CancelToken? cancelToken) async {
    Object? lastError;
    StackTrace? lastStack;
    for (final site in _siteOrder) {
      // One token serves the caller and the watchdog alike.
      final token = cancelToken ?? CancelToken();
      final stall = _StallWatch(
        stallTimeout,
        onStall: () => token.cancel(
          '${model.displayName}: no progress for a while',
        ),
      );
      try {
        // Inside the try: a store that throws before it returns a
        // future must still disarm the watchdog and let the next site
        // be tried.
        final download = _store.download(
          model,
          site: site,
          onProgress: (percent) {
            stall.progress();
            _setProgress(model, percent);
          },
          cancelToken: token,
        );
        // An attempt abandoned below may still end, well or badly; that
        // must not surface as an error nobody is waiting for.
        unawaited(download.then((_) {}, onError: (Object _) {}));
        await Future.any([
          download,
          stall.trippedFuture.then(
            (_) => Future<void>.delayed(stallGrace).then((_) {
              throw const _DownloaderStuck();
            }),
          ),
        ]);
        stall.stop();
        await _verify(model, await _store.filePath(model.fileName));
        downloadSiteOf[model.fileName] = site;
        _workingSite = site;
        return;
      } on DownloadCancelledException {
        stall.stop();
        // The watchdog's cancel is this site's failure; the caller's
        // ends the whole download.
        if (!stall.tripped) rethrow;
        lastError = 'no progress for ${stallTimeout.inSeconds} s';
        lastStack = StackTrace.current;
        _log.warning(
          'Downloading ${model.displayName} from ${site.host} stalled',
        );
        await _dropIfInstalled(model);
      } on _DownloaderStuck {
        throw AgentModelException(
          '${model.displayName}: the download from ${site.host} made no '
          'progress and did not stop when cancelled. Try again.',
        );
      } catch (e, s) {
        stall.stop();
        lastError = e;
        lastStack = s;
        _log.warning(
          'Downloading ${model.displayName} from ${site.host} failed: $e',
        );
        await _dropIfInstalled(model);
      }
    }
    Error.throwWithStackTrace(
      AgentModelException(
        '${model.displayName} could not be downloaded from '
        '${sites.map((s) => s.host).join(' or ')}: $lastError',
      ),
      lastStack ?? StackTrace.current,
    );
  }

  /// A file that arrived but is not the catalog's must not stay behind
  /// as an installed model.
  Future<void> _dropIfInstalled(AgentModel model) async {
    try {
      if ((await _store.installedFileNames()).contains(model.fileName)) {
        await _store.uninstall(model.fileName);
      }
    } catch (e) {
      _log.warning('Could not drop a bad download of ${model.fileName}: $e');
    }
  }

  /// Makes an installed [model] the active model. Nothing is downloaded.
  Future<void> activate(AgentModel model) {
    return _enqueue(() async {
      _requireInstalled(model);
      await _activate(model);
    });
  }

  // Re-registers the file the install already reads. For a downloaded
  // model that is core's own copy and the install rule treats the call as
  // the same install (flutter_edge_ai, install_rule.dart: "a restored
  // spec carries its path, and so does getModelPath"); for a model that
  // was installed from a file it is that file again. Running the catalog
  // install instead would download a from-file model a second time.
  Future<void> _activate(AgentModel model) async {
    await _guarded(
      model: model,
      download: false,
      action: () async {
        final path = await _store.filePath(model.fileName);
        await _store.registerFile(model, path);
        await _readStore();
      },
    );
  }

  /// Registers a model file already on this machine, for a machine that
  /// cannot download.
  ///
  /// The file must be the catalog's build of [model]: its size and its
  /// SHA-256 are checked before anything is registered. It is used where
  /// it is, so it must stay there, and it becomes the active model.
  Future<void> installFromFile(AgentModel model, String path) {
    return _enqueue(() async {
      final absolute = File(path).absolute.path;
      if (!await File(absolute).exists()) {
        throw AgentModelException('File not found: $absolute');
      }
      final size = await _fileSizeOf(absolute);
      if (size != model.file.sizeBytes) {
        throw AgentModelException(
          '${p.basename(absolute)} is not ${model.displayName} as the '
          'catalog ships it: expected ${model.file.sizeBytes} bytes, '
          'got $size.',
        );
      }
      await _verify(model, absolute);
      await _guarded(
        model: model,
        download: false,
        action: () async {
          await _store.registerFile(model, absolute);
          await _readStore();
        },
      );
    });
  }

  /// Removes [model]. Its file goes with it unless it was installed from
  /// a file of the user's own, which is left in place.
  Future<void> uninstall(AgentModel model) {
    return _enqueue(() async {
      _requireInstalled(model);
      await _guarded(
        model: model,
        download: false,
        action: () async {
          await _store.uninstall(model.fileName);
          await _readStore();
        },
      );
    });
  }

  void _requireInstalled(AgentModel model) {
    if (!_installed.contains(model.fileName)) {
      throw AgentModelException('${model.displayName} is not installed.');
    }
  }

  /// Refuses a file that is not the one the catalog pins. The framework
  /// checks a download's size only, and a mirror is a third party.
  Future<void> _verify(AgentModel model, String path) async {
    final expected = model.file.sha256.toLowerCase();
    final actual = (await _sha256Of(path))?.toLowerCase();
    if (actual != expected) {
      throw AgentModelException(
        '${p.basename(path)} is not ${model.displayName} as the catalog '
        'pins it: SHA-256 ${actual ?? 'unreadable'}, expected $expected.',
      );
    }
  }

  /// Marks [model] busy around [action], and idle again once it has ended,
  /// however it ended.
  Future<void> _guarded({
    required AgentModel model,
    required bool download,
    required Future<void> Function() action,
  }) async {
    final fileName = model.fileName;
    _busy.add(fileName);
    if (download) _setProgress(model, 0);
    try {
      await action();
    } finally {
      _busy.remove(fileName);
      _progress.remove(fileName);
      _notify();
    }
  }

  void _setProgress(AgentModel model, int percent) {
    _progress[model.fileName] = percent;
    _notify();
  }

  /// Runs [action] after every operation requested before it, and hands
  /// its result (or its error) to the caller. A failure of an earlier
  /// operation does not stop the next one.
  Future<T> _enqueue<T>(Future<T> Function() action) {
    final run = _tail.then((_) => action());
    _tail = run.then((_) {}, onError: (_) {});
    return run;
  }

  void _notify() {
    if (hasListeners) notifyListeners();
  }

  static Future<int> _defaultFileSizeOf(String path) => File(path).length();

  static Future<String?> _defaultSha256Of(String path) async {
    try {
      return (await sha256.bind(File(path).openRead()).first).toString();
    } on FileSystemException {
      return null;
    }
  }
}

/// [AgentModelStore] over `FlutterEdgeAi`.
class FlutterEdgeAiModelStore implements AgentModelStore {
  /// Creates the store. The engine must already be registered
  /// (`FlutterEdgeAi.initialize`), or every call throws.
  const FlutterEdgeAiModelStore();

  @override
  Future<Set<String>> installedFileNames() async =>
      (await FlutterEdgeAi.listInstalledModels()).toSet();

  @override
  String? activeFileName() {
    final files = FlutterEdgeAi.activeModelSpec?.files;
    if (files == null || files.isEmpty) return null;
    return files.first.filename;
  }

  // What `installModelFromCatalog` does, with the file's address under
  // [site] instead of the catalog's own: the catalog's model type and
  // file type, its install name, and its size checked before the model
  // becomes active.
  @override
  Future<void> download(
    AgentModel model, {
    required Uri site,
    required void Function(int percent) onProgress,
    CancelToken? cancelToken,
  }) async {
    final variant = model.variant;
    if (variant.backendsHere.isEmpty) {
      throw UnsupportedError(
        '${variant.id} does not run here: the engine runs it on no '
        'backend in this runtime.',
      );
    }
    var builder = FlutterEdgeAi.installModel(
      modelType: variant.modelType,
      fileType: variant.fileType,
    )
        .fromNetwork(
          model.downloadUri(site).toString(),
          filename: model.file.installFilename,
          expectedSize: model.file.sizeBytes,
        )
        .withProgress(onProgress);
    if (cancelToken != null) builder = builder.withCancelToken(cancelToken);
    _log.info('Downloading ${model.displayName} from ${site.host}');
    await builder.install();
  }

  @override
  Future<void> registerFile(AgentModel model, String path) {
    return FlutterEdgeAi.installModel(
      modelType: model.variant.modelType,
      fileType: model.variant.fileType,
    ).fromFile(path).install();
  }

  @override
  Future<String> filePath(String fileName) =>
      FlutterEdgeAi.getModelPath(fileName);

  @override
  Future<void> uninstall(String fileName) =>
      FlutterEdgeAi.uninstallModel(fileName);
}
