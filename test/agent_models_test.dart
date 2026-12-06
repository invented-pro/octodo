import 'package:flutter_test/flutter_test.dart';

import 'package:octodo/src/agent/agent_models.dart';

/// The picker is only as good as its source: every entry must still be
/// a variant of the engine's catalog. A flutter_edge_ai_litertlm upgrade
/// that drops or renames one of the five fails here, not at a user's
/// first download (docs/ai-integration-plan.md, section 2.2).
void main() {
  group('AgentModel', () {
    test('offers the five models of the plan, E2B first and default', () {
      expect(AgentModel.all.map((m) => m.id), [
        'gemma-4-e2b-it',
        'gemma-4-e4b-it',
        'qwen2.5-1.5b-instruct',
        'qwen3-0.6b',
        'phi-4-mini-instruct',
      ]);
      expect(AgentModel.defaultModel.id, 'gemma-4-e2b-it');
      expect(
        AgentModel.all.where((m) => m.isDefault).single.id,
        'gemma-4-e2b-it',
      );
      expect(AgentModel.defaultModel, same(AgentModel.all.first));
    });

    test('every entry resolves to a catalog variant that calls tools', () {
      for (final model in AgentModel.all) {
        final variant = model.variant;
        expect(variant.id, model.variantId, reason: model.id);
        expect(variant.modelId, model.id, reason: model.id);
        expect(variant.supportsFunctionCalls, isTrue, reason: model.id);
        expect(variant.backendsHere, isNotEmpty, reason: model.id);
        expect(variant.file, isNotNull, reason: model.id);
        expect(variant.runtimeDefaults.maxTokens, isNotNull);
      }
    });

    test('reads name, file and size from the catalog', () {
      final e2b = AgentModel.defaultModel;
      expect(e2b.displayName, 'Gemma 4 E2B');
      expect(e2b.fileName, 'gemma-4-E2B-it.litertlm');
      expect(e2b.file.sizeBytes, 2588147712);
      expect(e2b.toolCalls, AgentToolCallMode.native);

      final e4b = AgentModel.byId('gemma-4-e4b-it')!;
      expect(e4b.displayName, 'Gemma 4 E4B');
      expect(e4b.fileName, 'gemma-4-E4B-it.litertlm');
      expect(e4b.file.sizeBytes, 3659530240);
      expect(e4b.toolCalls, AgentToolCallMode.native);

      final qwen25 = AgentModel.byId('qwen2.5-1.5b-instruct')!;
      expect(qwen25.fileName,
          'Qwen2.5-1.5B-Instruct_multi-prefill-seq_q8_ekv4096.litertlm');
      expect(qwen25.file.sizeBytes, 1597922856);
      expect(qwen25.toolCalls, AgentToolCallMode.prompt);

      final qwen3 = AgentModel.byId('qwen3-0.6b')!;
      expect(qwen3.displayName, 'Qwen3 0.6B');
      expect(qwen3.fileName, 'Qwen3-0.6B_dynamic_wi4b32_afp32.litertlm');
      expect(qwen3.file.sizeBytes, 344671744);
      expect(qwen3.toolCalls, AgentToolCallMode.prompt);

      final phi = AgentModel.byId('phi-4-mini-instruct')!;
      expect(phi.displayName, 'Phi-4 Mini Instruct');
      expect(phi.fileName,
          'Phi-4-mini-instruct_multi-prefill-seq_q8_ekv4096.litertlm');
      expect(phi.file.sizeBytes, 3910090752);
      expect(phi.toolCalls, AgentToolCallMode.prompt);
    });

    test('every entry downloads without a Hugging Face token', () {
      for (final model in AgentModel.all) {
        expect(model.file.gated, isFalse, reason: model.id);
      }
    });

    test('a download address is the catalog URL under another host', () {
      final e2b = AgentModel.defaultModel;
      const path = 'litert-community/gemma-4-E2B-it-litert-lm/resolve/'
          'b3ca0d2f076785a8f4b2219ddbd2bdb99954eae1/gemma-4-E2B-it.litertlm';
      expect(e2b.file.url, 'https://huggingface.co/$path');
      // The same pinned revision, so the mirror serves the same file.
      expect(
        e2b.downloadUri(kModelMirrorSite).toString(),
        'https://hf-mirror.com/$path',
      );
      expect(e2b.downloadUri(kModelCatalogSite), Uri.parse(e2b.file.url));
      // A mirror hosted under a path, and a trailing slash.
      expect(
        e2b.downloadUri(Uri.https('example.com', '/hf/')).toString(),
        'https://example.com/hf/$path',
      );
    });

    test('the five install under five different file names', () {
      final names = AgentModel.all.map((m) => m.fileName).toSet();
      expect(names, hasLength(AgentModel.all.length));
    });

    test('finds a model by id or by installed file name', () {
      expect(AgentModel.byId('qwen3-0.6b')?.displayName, 'Qwen3 0.6B');
      expect(AgentModel.byId('gemma-3-1b-it'), isNull);
      expect(AgentModel.byFileName('gemma-4-E4B-it.litertlm')?.id,
          'gemma-4-e4b-it');
      expect(AgentModel.byFileName('some-other-model.litertlm'), isNull);
      expect(AgentModel.byFileName(null), isNull);
    });
  });

  group('formatAgentModelSize', () {
    test('matches the sizes the catalog documentation prints', () {
      expect(formatAgentModelSize(2588147712), '2.59 GB');
      expect(formatAgentModelSize(3659530240), '3.66 GB');
      expect(formatAgentModelSize(1597922856), '1.60 GB');
      expect(formatAgentModelSize(344671744), '345 MB');
      expect(formatAgentModelSize(3910090752), '3.91 GB');
    });
  });
}
