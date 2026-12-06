// The models Octodo's on-device agent offers.
//
// Exactly five, decided in docs/ai-integration-plan.md (section 2.2).
// Each is one build of the engine's own catalog
// (`LiteRtLmModels` in flutter_edge_ai_litertlm), which pins it to a
// Hugging Face commit with its size. Octodo keeps no metadata of its
// own: the display name, the file, the size, the model type and the
// runtime defaults are read from the catalog, so a package upgrade
// moves them with it. `test/agent_models_test.dart` fails when a
// catalog update drops or renames one of the five.

import 'package:flutter_edge_ai/flutter_edge_ai.dart';
import 'package:flutter_edge_ai_litertlm/flutter_edge_ai_litertlm.dart';

/// How a model emits a tool call (docs/ai-integration-plan.md, 2.2).
enum AgentToolCallMode {
  /// The runtime's own tool path: the call is a typed token sequence.
  native,

  /// The tool declarations go into the prompt, and the call is parsed
  /// back out of the reply text.
  prompt,
}

/// The catalog's own address of the model files.
final kModelCatalogSite = Uri.https('huggingface.co');

/// A mirror of the same repositories. On a network that reaches
/// huggingface.co only through a proxy, it often answers directly.
final kModelMirrorSite = Uri.https('hf-mirror.com');

/// One picker entry: a catalog variant, by id.
class AgentModel {
  const AgentModel._({
    required this.id,
    required this.variantId,
    required this.toolCalls,
  });

  /// The catalog's model id, e.g. `gemma-4-e2b-it`.
  final String id;

  /// The catalog's variant id, `<model id>/<slug>`.
  final String variantId;

  /// How this build calls a tool.
  final AgentToolCallMode toolCalls;

  /// The model a fresh install uses.
  static const defaultId = 'gemma-4-e2b-it';

  /// Every model the agent offers, in picker order.
  static const List<AgentModel> all = [
    AgentModel._(
      id: 'gemma-4-e2b-it',
      variantId: 'gemma-4-e2b-it/generic',
      toolCalls: AgentToolCallMode.native,
    ),
    AgentModel._(
      id: 'gemma-4-e4b-it',
      variantId: 'gemma-4-e4b-it/generic',
      toolCalls: AgentToolCallMode.native,
    ),
    AgentModel._(
      id: 'qwen2.5-1.5b-instruct',
      variantId: 'qwen2.5-1.5b-instruct/q8-ekv4096',
      toolCalls: AgentToolCallMode.prompt,
    ),
    AgentModel._(
      id: 'qwen3-0.6b',
      variantId: 'qwen3-0.6b/dynamic-int4',
      toolCalls: AgentToolCallMode.prompt,
    ),
    AgentModel._(
      id: 'phi-4-mini-instruct',
      variantId: 'phi-4-mini-instruct/q8-ekv4096',
      toolCalls: AgentToolCallMode.prompt,
    ),
  ];

  static AgentModel? byId(String? id) {
    for (final model in all) {
      if (model.id == id) return model;
    }
    return null;
  }

  /// The model installed under [fileName], or null for any other file.
  static AgentModel? byFileName(String? fileName) {
    for (final model in all) {
      if (model.fileName == fileName) return model;
    }
    return null;
  }

  static AgentModel get defaultModel => byId(defaultId)!;

  bool get isDefault => id == defaultId;

  CatalogModel get _catalogModel =>
      LiteRtLmModels.byId(id) ??
      (throw StateError('Agent model "$id" is not in the engine catalog'));

  /// The catalog variant this picker entry installs.
  InferenceVariant get variant =>
      LiteRtLmModels.catalog.variantById(variantId) as InferenceVariant? ??
      (throw StateError(
        'Agent model "$id" has no variant "$variantId" in the engine catalog',
      ));

  /// The name to show, as the catalog spells it.
  String get displayName => _catalogModel.displayName;

  /// The file the variant installs.
  ModelArtifact get file => variant.file!;

  /// The name the file is installed under — its identity on the device.
  String get fileName => file.installFilename;

  /// What to open the model with (`getActiveModel(defaults:)`): the
  /// catalog's context window and backend.
  ModelRuntimeDefaults get runtimeDefaults => variant.runtimeDefaults;

  /// The file's address at [site]: the catalog's URL under another host,
  /// so a mirror serves the same pinned revision.
  Uri downloadUri(Uri site) {
    final base = site.toString().replaceAll(RegExp(r'/+$'), '');
    return Uri.parse(
      file.url.replaceFirst(kModelCatalogSite.toString(), base),
    );
  }
}

/// `2.59 GB`, `345 MB` — the form the catalog's documentation uses.
String formatAgentModelSize(int bytes) {
  if (bytes >= 1000 * 1000 * 1000) {
    return '${(bytes / (1000 * 1000 * 1000)).toStringAsFixed(2)} GB';
  }
  return '${(bytes / (1000 * 1000)).round()} MB';
}
