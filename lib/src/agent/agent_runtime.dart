// The on-device AI runtime (docs/ai-integration-plan.md, section 3.3):
// the engine registration and the model manager over it.
//
// `main()` calls [AgentRuntime.instance.start] after the settings are
// loaded and does not wait for it. Registering loads no model and holds
// no native library, so the app starts as before for a user who never
// enables the agent; whatever needs the engine awaits
// [AgentRuntime.ready].

import 'dart:async' show unawaited;

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';

import '../log.dart';
import 'model_manager.dart';

final Logger _log = moduleLogger('agent.runtime');

/// Whether the developer page for the agent is offered in Settings.
///
/// Always in a debug build; in a profile or release build only with
/// `--dart-define=OCTODO_AI_DEBUG=true`, which is how Phase 0 measures a
/// release build.
const agentDebugUiEnabled =
    kDebugMode || bool.fromEnvironment('OCTODO_AI_DEBUG');

/// How many times the framework retries a download before it gives up.
///
/// Its own default is 10. [ModelManager] tries the catalog's site and
/// then its mirror, so on a network that cannot reach huggingface.co at
/// all ten attempts buy nothing and hold the first download back for
/// minutes before the mirror is asked. Three still ride out a transient
/// error mid-transfer, which the framework resumes rather than restarts.
const _kDownloadRetries = 3;

class AgentRuntime {
  AgentRuntime._();

  static final AgentRuntime instance = AgentRuntime._();

  Future<void>? _ready;
  ModelManager? _models;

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
  Future<void> get ready => _ready ??= _initialize();

  Future<void> _initialize() async {
    final ModelManager models;
    try {
      await FlutterEdgeAi.initialize(
        inferenceEngines: const [LiteRtLmEngine()],
        maxDownloadRetries: _kDownloadRetries,
      );
      models = ModelManager(store: const FlutterEdgeAiModelStore());
      await models.refresh();
    } catch (e, s) {
      // So that the next `ready` asks again instead of replaying this
      // failure for the life of the process.
      _ready = null;
      _log.severe('On-device AI engine could not be registered', e, s);
      rethrow;
    }
    _models = models;
    _log.info('On-device AI engine registered');
  }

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
}
