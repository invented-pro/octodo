// The on-device AI runtime (docs/ai-integration-plan.md, sections 2.5
// and 3.3): the engine's libraries, the engine registration and the
// model manager over it.
//
// `main()` calls [AgentRuntime.start] after the settings are loaded and
// does not wait for it. Registering loads no model, so the app starts as
// before for a user who never enables the agent; whatever needs the
// engine awaits [AgentRuntime.ready].
//
// A release build on Windows leaves the engine's native libraries out
// of the package, and the app downloads them the first time the agent
// is enabled. Until they are on the machine `ready` fails with
// [AgentEngineUnavailable]; [AgentRuntime.downloadEngine] puts them
// there, and the shell and the Local AI panel watch
// [AgentRuntime.engineState].

import 'dart:async' show unawaited;
import 'dart:io';

import 'package:flutter/foundation.dart'
    show ChangeNotifier, visibleForTesting;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';
import 'package:path/path.dart' as p;

import '../log.dart';
import 'agent_file_system.dart';
import 'agent_models.dart';
import 'agent_paths.dart';
import 'engine_bundle.dart';
import 'engine_fetcher.dart';
import 'engine_installer.dart';
import 'engine_library_path.dart';
import 'model_manager.dart';

final Logger _log = moduleLogger('agent.runtime');

/// How many times the framework retries a download before it gives up.
///
/// Its own default is 10. [ModelManager] tries the catalog's site and
/// then its mirror, so on a network that cannot reach huggingface.co at
/// all ten attempts buy nothing and hold the first download back for
/// minutes before the mirror is asked. Three still ride out a transient
/// error mid-transfer, which the framework resumes rather than restarts.
const _kDownloadRetries = 3;

/// Whether this build leaves the engine's native libraries out of the
/// package, to be downloaded on first use:
/// `--dart-define=OCTODO_AI_ENGINE_DOWNLOAD=true`. It holds on Windows
/// only; on macOS and Linux every build still carries the libraries,
/// since a signed macOS app cannot load libraries it downloaded.
const kAgentEngineDownload = bool.fromEnvironment(
  'OCTODO_AI_ENGINE_DOWNLOAD',
);

/// Where the engine's libraries are for this run of the app.
enum AgentEngineState {
  /// Not looked for yet.
  checking,

  /// On this machine, whether the build carried them or the app
  /// downloaded them, and registered or about to be.
  present,

  /// This build downloads them, and they have not been downloaded.
  missing,

  /// Being downloaded.
  downloading,

  /// The last download, or the registration after one, failed.
  /// [AgentRuntime.engineError] says why.
  failed,
}

/// The engine cannot be used yet. [message] says what to do about it.
class AgentEngineUnavailable implements Exception {
  const AgentEngineUnavailable(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Registers the engine, with its libraries in [libraries] when the app
/// downloaded them, and reads what is installed.
typedef EngineRegistrar = Future<ModelManager> Function(
  Directory? libraries,
);

class AgentRuntime extends ChangeNotifier {
  /// The app's runtime.
  AgentRuntime.production()
    : this._(installer: _windowsInstaller(), register: _registerWithFramework);

  /// A runtime over given parts, for tests. [installer] is null when
  /// the build carries the libraries.
  @visibleForTesting
  AgentRuntime.forTest({
    EngineInstaller? installer,
    required EngineRegistrar register,
  }) : this._(installer: installer, register: register);

  AgentRuntime._({
    required EngineInstaller? installer,
    required this._register,
  }) : _installer = installer,
       _engineState = installer == null
           ? AgentEngineState.present
           : AgentEngineState.checking;

  static final AgentRuntime instance = AgentRuntime.production();

  /// The engine for a build that downloads it: nothing unless this is
  /// Windows and the build says so.
  static EngineInstaller? _windowsInstaller() {
    if (!kAgentEngineDownload || !Platform.isWindows) return null;
    final bundle = kAgentEngineWindows;
    final folder = AgentPaths.resolve().engine;
    return EngineInstaller(
      directory: Directory(
        p.join(folder.path, bundle.platform, bundle.releaseTag),
      ),
      bundle: bundle,
      fetcher: const HttpEngineFetcher(),
    );
  }

  final EngineInstaller? _installer;
  final EngineRegistrar _register;

  AgentEngineState _engineState;
  double? _engineProgress;
  int _engineReceived = 0;
  Object? _engineError;
  Future<void>? _download;
  Future<void>? _ready;
  ModelManager? _models;

  /// Whether the installer is at work right now. The state stays
  /// `downloading` until the registration after a download has
  /// succeeded, which must not be taken for a download still running.
  bool _downloading = false;

  AgentEngineState get engineState => _engineState;

  /// How far the download is, from 0 to 1, while the engine is
  /// downloading. Null when the server did not name the archive's
  /// length; [engineReceived] counts the bytes either way.
  double? get engineProgress => _engineProgress;

  int get engineReceived => _engineReceived;

  /// Why the engine is not usable, when [engineState] is
  /// [AgentEngineState.failed].
  Object? get engineError => _engineError;

  /// Whether this build downloads the engine rather than carrying it.
  bool get engineDownloads => _installer != null;

  /// How long the engine's archive is, for a build that downloads it.
  int? get engineArchiveBytes => _installer?.bundle.archiveBytes;

  /// Registers the engine. Calling it again while it is registered, or
  /// being registered, does nothing.
  ///
  /// Need not be awaited. A failure is logged here; a caller that needs
  /// the engine awaits [ready] and gets the error, or a fresh attempt
  /// once the failed one is over.
  void start() {
    unawaited(ready.then((_) {}, onError: (Object _) {}));
  }

  /// Completes once the engine is registered and the manager has read
  /// what is installed.
  ///
  /// Fails with [AgentEngineUnavailable] while this build's engine is
  /// still to be downloaded or is being downloaded, and with
  /// [engineError] once one has failed.
  Future<void> get ready => _ready ??= _prepare();

  /// Downloads the engine's libraries and registers the engine. It
  /// reports through [engineState] and throws nothing: the state is
  /// [AgentEngineState.present] when the engine is registered,
  /// [AgentEngineState.missing] after a cancellation, and
  /// [AgentEngineState.failed] with [engineError] otherwise.
  Future<void> downloadEngine() async {
    final running = _download;
    if (running != null) return running;
    final run = _downloadEngine();
    _download = run;
    try {
      await run;
    } finally {
      if (identical(_download, run)) _download = null;
    }
  }

  /// Ends the download in flight, if any.
  void cancelEngineDownload() =>
      _installer?.cancel('Cancelled from the Local AI panel');

  /// The model manager. Throws [StateError] until [ready] has completed.
  ModelManager get models => _models ?? (throw StateError(
      'The on-device AI engine is not registered yet; await '
      'AgentRuntime.instance.ready first.'));

  /// The model manager, once the engine is registered.
  Future<ModelManager> get modelsWhenReady =>
      ready.then((_) => _models!);

  /// Opens the active model the way the agent uses it: text only, with
  /// the catalog's context window and backend.
  ///
  /// `getActiveModel` keeps one model per process and rebuilds it when
  /// the arguments differ, so everything in the agent must load through
  /// here — a call with other arguments would close the model a running
  /// conversation sits on.
  Future<InferenceModel> loadActiveModel() async {
    await ready;
    final model = models.activeModel;
    return FlutterEdgeAi.getActiveModel(
      defaults: model?.runtimeDefaults,
      supportImage: false,
      supportAudio: false,
    );
  }

  /// Opens the active model a second time, on [preferredBackend], next to
  /// the one `loadActiveModel` holds. For measurement (Phase 0 compares
  /// the CPU and the GPU on the same file); the caller closes it.
  Future<InferenceModel> openActiveModelOn(
    PreferredBackend preferredBackend, {
    ActivationDataType? activationDataType,
  }) async {
    await ready;
    final spec = FlutterEdgeAi.activeModelSpec;
    if (spec == null) {
      throw StateError('No agent model is installed.');
    }
    return FlutterEdgeAi.openModel(
      spec,
      defaults: models.activeModel?.runtimeDefaults,
      preferredBackend: preferredBackend,
      supportImage: false,
      supportAudio: false,
      activationDataType: activationDataType,
    );
  }

  Future<void> _prepare() async {
    final installer = _installer;
    Directory? libraries;
    if (installer != null) {
      if (_downloading) {
        throw const AgentEngineUnavailable(
          'The on-device AI engine is being downloaded.',
        );
      }
      if (!installer.isInstalled) {
        // A download that failed stays failed, and says so, until one
        // is asked for again: the shell downloads what is `missing`.
        final failure = _engineError;
        if (_engineState == AgentEngineState.failed && failure != null) {
          throw failure;
        }
        _setEngine(AgentEngineState.missing);
        throw const AgentEngineUnavailable(
          'The on-device AI engine is not on this machine yet. It is '
          'downloaded when the agent is switched on.',
        );
      }
      libraries = installer.directory;
    }
    try {
      _models = await _register(libraries);
    } catch (e, s) {
      // So that the next `ready` asks again instead of replaying this
      // failure for the life of the process.
      _ready = null;
      _log.severe('On-device AI engine could not be registered', e, s);
      _setEngine(AgentEngineState.failed, error: e);
      rethrow;
    }
    _setEngine(AgentEngineState.present);
  }

  Future<void> _downloadEngine() async {
    final installer = _installer;
    if (installer != null && !installer.isInstalled) {
      _setEngine(AgentEngineState.downloading, progress: 0.0);
      _downloading = true;
      try {
        await installer.install(onProgress: _onEngineProgress);
      } on EngineDownloadCancelled {
        _setEngine(AgentEngineState.missing);
        return;
      } catch (e) {
        _log.warning('The on-device AI engine could not be downloaded', e);
        _setEngine(AgentEngineState.failed, error: e);
        return;
      } finally {
        _downloading = false;
      }
    }
    // The libraries are here, or were already: ask `ready` afresh, which
    // registers them.
    _ready = null;
    try {
      await ready;
    } on Object {
      // The state says it.
    }
  }

  /// A notification per megabyte is a smooth bar without rebuilding the
  /// shell for every chunk that arrives.
  void _onEngineProgress(int received, double? fraction) {
    if (received - _engineReceived < 1000000) return;
    _setEngine(
      AgentEngineState.downloading,
      progress: fraction,
      received: received,
    );
  }

  void _setEngine(
    AgentEngineState state, {
    double? progress,
    int received = 0,
    Object? error,
  }) {
    _engineState = state;
    _engineProgress = progress;
    _engineReceived = received;
    _engineError = error;
    notifyListeners();
  }

  static Future<ModelManager> _registerWithFramework(
    Directory? libraries,
  ) async {
    if (libraries != null) addWindowsLibraryDirectory(libraries.path);
    final paths = AgentPaths.resolve();
    await FlutterEdgeAi.initialize(
      inferenceEngines: const [LiteRtLmEngine()],
      maxDownloadRetries: _kDownloadRetries,
      // The models go into Octodo's own folder.
      fileSystemService: AgentFileSystemService(models: paths.models),
    );
    final models = ModelManager(store: const FlutterEdgeAiModelStore());
    await _adoptFrameworkModels(paths);
    await models.refresh();
    return models;
  }

  /// Moves the models that an earlier build of Octodo left in the
  /// framework's own folder into Octodo's.
  ///
  /// That folder is `%LOCALAPPDATA%\flutter_gemma`, found as the
  /// framework finds it. It is a Windows matter: no build of Octodo has
  /// kept models in the framework's folder on macOS or Linux.
  static Future<void> _adoptFrameworkModels(AgentPaths paths) async {
    if (!Platform.isWindows) return;
    final local = Platform.environment['LOCALAPPDATA'];
    final profile = Platform.environment['USERPROFILE'];
    final String? base;
    if (local != null && local.isNotEmpty && p.isAbsolute(local)) {
      base = local;
    } else if (profile != null &&
        profile.isNotEmpty &&
        p.isAbsolute(profile)) {
      base = p.join(profile, 'AppData', 'Local');
    } else {
      base = null;
    }
    if (base == null) return;
    final legacy = Directory(p.join(base, 'flutter_gemma'));
    if (!legacy.existsSync()) return;
    final names = <String>[];
    for (final name in await FlutterEdgeAi.listInstalledModels()) {
      // A model the picker offers, and one the framework looks for in
      // its storage folder: a model installed from the user's own file
      // keeps its own path.
      if (AgentModel.byFileName(name) == null) continue;
      final path = await FlutterEdgeAi.getModelPath(name);
      if (p.equals(path, p.join(paths.models.path, name))) names.add(name);
    }
    final moved = await adoptLegacyModels(
      legacy: legacy,
      target: paths.models,
      fileNames: names,
    );
    if (moved > 0) {
      _log.info("Moved $moved model(s) from the framework's folder");
    }
  }
}

/// Moves the models named in [fileNames] from [legacy], the folder the
/// framework keeps for itself, into [target], Octodo's. A model already
/// in [target] stays where it is, and so does one that [legacy] does not
/// have. Returns how many were moved.
///
/// A rename when the two folders are on one disk, which is a moment even
/// for gigabytes; a copy and a delete otherwise.
Future<int> adoptLegacyModels({
  required Directory legacy,
  required Directory target,
  required Iterable<String> fileNames,
}) async {
  if (!legacy.existsSync()) return 0;
  await target.create(recursive: true);
  var moved = 0;
  for (final name in fileNames) {
    // A name, not a path: nothing is followed out of either folder.
    if (p.basename(name) != name || name.isEmpty) continue;
    final from = File(p.join(legacy.path, name));
    final to = File(p.join(target.path, name));
    if (!from.existsSync() || to.existsSync()) continue;
    try {
      await from.rename(to.path);
    } on FileSystemException {
      await from.copy(to.path);
      await from.delete();
    }
    moved++;
  }
  return moved;
}
