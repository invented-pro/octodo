// Phase 0 of the on-device AI plan (docs/ai-integration-plan.md,
// section 3.5), run against a built app rather than as a unit test: the
// engine's native libraries exist only in a build, and so does the real
// model store.
//
//   flutter test integration_test/agent_phase0_test.dart -d windows
//
// One test, in phases: the app boots beside the engine; the Local AI
// panel opens from the drawer; every model installs, loads, answers and
// calls a tool. It has to be one test, because the test framework
// unmounts the app's widgets when a test ends, and every phase after the
// first needs the running app.
//
// Every measurement is appended, as one JSON line, to the file named by
// `--dart-define=OCTODO_AI_PHASE0_REPORT=<path>` (a new file under the
// system temp directory when it is not given), so a run that is stopped
// or fails late keeps what it measured. The models are taken smallest
// first; a model that is already installed is not downloaded again, so
// a second run starts where the first stopped. To measure one model
// alone, name it: `--dart-define=OCTODO_AI_PHASE0_ONLY=gemma-4-e2b-it`.
//
// The report stays on the machine it was made on. It holds local paths
// and the make of the machine, and the repository is public: what goes
// into docs/ai-feasibility.md from it is the measurements and nothing
// that identifies the machine.
//
// The models are measured in two passes. The first opens every model the
// way the agent does and runs the probes; the second opens each file
// again on the CPU and on the GPU in float32 for comparison, so a
// failure there cannot hold back the first pass's results.
//
// The test writes to the terminal exactly once, to put a marker on
// screen for the "reads the focused pane" check. The agent itself never
// writes to a terminal in Phase 0.

import 'dart:async' show TimeoutException, unawaited;
import 'dart:convert' show jsonEncode, utf8;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Navigator;
import 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show ActivationDataType, InferenceModel, PreferredBackend;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:octodo/main.dart' as app;
import 'package:octodo/src/agent/agent_models.dart';
import 'package:octodo/src/agent/agent_probe.dart';
import 'package:octodo/src/agent/agent_runtime.dart';
import 'package:octodo/src/agent/model_manager.dart';
import 'package:octodo/src/terminal/terminal_view.dart';

const _reportPathFromDefine = String.fromEnvironment('OCTODO_AI_PHASE0_REPORT');

/// `--dart-define=OCTODO_AI_PHASE0_ONLY=<model id>` measures that one
/// model and applies the exit criteria to it alone.
const _onlyFromDefine = String.fromEnvironment('OCTODO_AI_PHASE0_ONLY');
const _pageHeader = 'ON-DEVICE AGENT';
const _marker = 'OCTODO-PHASE0-MARKER-7391';
const _markerNumber = '7391';
const _askPrompt = 'In one sentence, what does "git stash" do?';
const _addRuns = 3;

/// The extra backends of the second pass.
const _extras = [
  ('cpu', PreferredBackend.cpu, null),
  ('gpuFloat32', PreferredBackend.gpu, ActivationDataType.float32),
];

/// The picker's models, smallest download first, so the first complete
/// result arrives as early as the network allows; one of them when
/// `_onlyFromDefine` names it.
final _measured = [
  ...AgentModel.all.where(
    (m) => _onlyFromDefine.isEmpty || m.id == _onlyFromDefine,
  ),
]..sort((a, b) => a.file.sizeBytes.compareTo(b.file.sizeBytes));

late File _report;

void _record(String kind, Map<String, Object?> data) {
  final line = jsonEncode({
    'kind': kind,
    'at': DateTime.now().toUtc().toIso8601String(),
    ...data,
  });
  _report.writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
  debugPrint('[phase0] $line');
}

int get _rssMb => ProcessInfo.currentRss ~/ (1024 * 1024);

List<String> _screenLines(WidgetTester tester) {
  final state = tester.state<TerminalViewState>(
    find.byType(TerminalView).first,
  );
  return [
    for (final line in state.visibleScreenLines())
      if (line.trim().isNotEmpty) line.trimRight(),
  ];
}

/// Waits until the focused pane's screen satisfies [what], then until two
/// reads in a row are identical, and returns the screen.
Future<List<String>> _settledScreen(
  WidgetTester tester, {
  required bool Function(List<String> screen) what,
  required String reason,
}) async {
  final wait = Stopwatch()..start();
  var lines = _screenLines(tester);
  while (wait.elapsed < const Duration(seconds: 30) && !what(lines)) {
    await tester.pump(const Duration(milliseconds: 250));
    lines = _screenLines(tester);
  }
  expect(what(lines), isTrue, reason: reason);
  var previous = lines;
  while (wait.elapsed < const Duration(seconds: 30)) {
    await Future<void>.delayed(const Duration(milliseconds: 700));
    lines = _screenLines(tester);
    if (listEquals(previous, lines)) break;
    previous = lines;
  }
  return lines;
}

/// The three probes on an open copy of [agentModel]: one streamed reply,
/// the tool call [_addRuns] times, and the copy check.
Future<Map<String, Object?>> _probeAll(
  InferenceModel opened,
  AgentModel agentModel,
) async {
  const probe = AgentProbe();
  final file = agentModel.fileName;
  final ask = await probe.prompt(opened, _askPrompt, modelFile: file);
  final copy = await probe.prompt(opened, probeCopyPrompt, modelFile: file);
  return {
    'ask': ask.toJson(),
    'add': [
      for (var i = 1; i <= _addRuns; i++)
        await _addProbe(probe, opened, file),
    ],
    'copy': {...copy.toJson(), 'copyScore': probeCopyScore(copy.text)},
  };
}

Future<Map<String, Object?>> _addProbe(
  AgentProbe probe,
  InferenceModel opened,
  String file,
) async {
  final report = await probe.toolCall(
    opened,
    modelFile: file,
    prompt: kProbeAddPrompt,
    tool: kProbeAddTool,
    answer: answerProbeAdd,
  );
  return {...report.toJson(), 'addPassed': probeAddPassed(report)};
}

int _addPasses(Map<String, Object?> probes) => (probes['add'] as List)
    .where((run) => run['addPassed'] == true)
    .length;

/// Reads the focused pane's screen into a prompt and checks the reply,
/// then checks that the screen was not touched.
Future<Map<String, Object?>> _checkReadsScreen(
  WidgetTester tester,
  InferenceModel opened,
  AgentModel agentModel,
) async {
  final state = tester.state<TerminalViewState>(
    find.byType(TerminalView).first,
  );
  state.writeToPtyPublic(
    Uint8List.fromList(utf8.encode('echo $_marker\r')),
  );
  final before = await _settledScreen(
    tester,
    what: (screen) => screen.any((l) => l.contains(_marker)),
    reason: 'the marker never reached the screen',
  );

  final prompt = 'Terminal screen:\n${before.join('\n')}\n\n'
      'What four-digit number ends the marker shown in this terminal '
      'screen? Reply with the number only.';
  final report = await const AgentProbe().prompt(
    opened,
    prompt,
    modelFile: agentModel.fileName,
  );
  final after = _screenLines(tester);
  return {
    'readsScreen': report.toJson(),
    'readsScreenPassed': report.text.contains(_markerNumber),
    'screenUnchanged': listEquals(before, after),
  };
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    final path = _reportPathFromDefine.isNotEmpty
        ? _reportPathFromDefine
        : '${Directory.systemTemp.path}${Platform.pathSeparator}'
            'octodo-ai-phase0-${DateTime.now().millisecondsSinceEpoch}.jsonl';
    _report = File(path);
    if (_report.existsSync()) _report.deleteSync();
    _report.createSync(recursive: true);
    debugPrint('[phase0] report: $path');
  });

  testWidgets(
    'Phase 0: the app boots beside the engine, the Local AI panel opens, '
    'and every model installs, loads, answers and calls a tool',
    (tester) async {
      await _checkBoot(tester);
      final panelFailure = await _checkAgentPanel(tester);
      await _checkModels(tester, panelFailure: panelFailure);
    },
    timeout: const Timeout(Duration(hours: 6)),
  );
}

/// Starts the real app and waits for its first shell and for the engine.
Future<void> _checkBoot(WidgetTester tester) async {
  await app.main();
  bool noTerminalYet() => find.byType(TerminalView).evaluate().isEmpty;
  for (var i = 0; i < 120 && noTerminalYet(); i++) {
    await tester.pump(const Duration(milliseconds: 250));
  }
  expect(find.byType(TerminalView), findsWidgets);
  final shell = Stopwatch()..start();
  final screen = await _settledScreen(
    tester,
    what: (lines) => lines.isNotEmpty,
    reason: 'the shell printed nothing',
  );
  final ready = Stopwatch()..start();
  await AgentRuntime.instance.ready;
  _record('boot', {
    'debug': kDebugMode,
    'os': Platform.operatingSystem,
    'osVersion': Platform.operatingSystemVersion,
    'processors': Platform.numberOfProcessors,
    'terminalViews': find.byType(TerminalView).evaluate().length,
    'firstShellLine': screen.first,
    'shellOutputMs': shell.elapsedMilliseconds,
    'engineReadyMs': ready.elapsedMilliseconds,
    'rssMb': _rssMb,
  });
}

/// Opens the drawer entry and the Local AI panel in the running app.
///
/// Returns the first failure instead of throwing it: the panel is a
/// developer tool, and a problem with it must not hold back the model
/// measurements that follow. The caller sees it at the very end.
Future<Object?> _checkAgentPanel(WidgetTester tester) async {
  final context = tester.element(find.byType(TerminalView).first);
  try {
    // The tooltip is on the entry in both drawer states; the label
    // only shows while the drawer is expanded.
    await tester.tap(find.byTooltip('Local AI'));
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text(_pageHeader), findsOneWidget);
    // The manager has read the store, so the picker lists its models.
    for (final model in AgentModel.all) {
      expect(
        find.textContaining(model.displayName),
        findsWidgets,
        reason: '${model.displayName} is not on the Local AI panel',
      );
    }
    expect(tester.takeException(), isNull);
    _record('agentPanel', {'passed': true});
    return null;
  } catch (e) {
    tester.takeException();
    _record('agentPanel', {'passed': false, 'error': '$e'});
    return e;
  } finally {
    if (context.mounted) {
      unawaited(Navigator.of(context, rootNavigator: true).maybePop());
    }
    await tester.pump(const Duration(milliseconds: 500));
  }
}

/// Installs every measured model, opens it as the agent does and runs
/// the probes; then the exit criteria of Phase 0, section 3.5.
Future<void> _checkModels(
  WidgetTester tester, {
  required Object? panelFailure,
}) async {
  final runtime = AgentRuntime.instance;
  final manager = await runtime.modelsWhenReady;
  await manager.refresh();
  final stateAtStart = {
    for (final s in manager.statuses) s.model.fileName: s.state.name,
  };
  _record('modelsAtStart', {
    'states': stateAtStart,
    'sites': [for (final site in manager.sites) site.host],
  });

  // Pass 1: every model, opened as the agent opens it.
  final firstPass = <String, Map<String, Object?>>{};
  for (final model in _measured) {
    try {
      firstPass[model.id] = await _firstPass(
        tester,
        manager,
        model,
        stateAtStart[model.fileName] ?? AgentModelState.missing.name,
      ).timeout(const Duration(minutes: 60));
    } catch (e, s) {
      _record('modelError', {
        'model': model.id,
        'pass': 1,
        'error': '$e',
        'stack': '$s',
      });
      // The smallest model goes first. When even that one cannot be
      // opened, the engine itself is broken, and downloading the other
      // four would be hours spent for nothing.
      if (model == _measured.first) rethrow;
      // A model that had an hour and did not finish left something
      // running; the next one would only wait behind it.
      if (e is TimeoutException) rethrow;
    }
  }

  // Pass 2: the same files on the CPU and on the GPU in float32.
  for (final model in _measured) {
    if (!firstPass.containsKey(model.id)) continue;
    try {
      await _secondPass(manager, model).timeout(const Duration(minutes: 25));
    } catch (e, s) {
      _record('modelError', {
        'model': model.id,
        'pass': 2,
        'error': '$e',
        'stack': '$s',
      });
      // An attempt that never came back left a load running; the next
      // one would only pile onto it.
      if (e is TimeoutException) break;
    }
  }

  _record('summary', {
    for (final model in _measured)
      model.id: {
        'loaded': firstPass.containsKey(model.id),
        'addPasses': firstPass[model.id] == null
            ? 0
            : _addPasses(firstPass[model.id]!['probes'] as Map<String, Object?>),
        'readsScreenPassed': ?firstPass[model.id]?['readsScreenPassed'],
        'screenUnchanged': ?firstPass[model.id]?['screenUnchanged'],
      },
    'agentPanelPassed': panelFailure == null,
  });

  // The exit criteria.
  final missing = _measured.where((m) => !firstPass.containsKey(m.id));
  expect(
    missing.map((m) => m.id),
    isEmpty,
    reason: 'models that did not load',
  );
  for (final model in _measured) {
    final probes = firstPass[model.id]!['probes'] as Map<String, Object?>;
    expect(
      _addPasses(probes),
      greaterThan(0),
      reason: '${model.id}: no tool call succeeded',
    );
  }
  final e2b = firstPass[AgentModel.defaultModel.id];
  if (e2b != null) {
    expect(e2b['readsScreenPassed'], isTrue,
        reason: 'Gemma 4 E2B did not read the focused pane');
    expect(e2b['screenUnchanged'], isTrue,
        reason: 'the screen changed while the agent answered');
  }
  expect(panelFailure, isNull,
      reason: 'the Local AI panel check failed: $panelFailure');
}

/// Installs [model] if needed, opens it as the agent does, runs the
/// probes and, for the default model, the screen check.
Future<Map<String, Object?>> _firstPass(
  WidgetTester tester,
  ModelManager manager,
  AgentModel model,
  String stateAtStart,
) async {
  final install = Stopwatch()..start();
  await manager.install(model);
  _record('install', {
    'model': model.id,
    'file': model.fileName,
    'bytes': model.file.sizeBytes,
    'stateAtStart': stateAtStart,
    'downloaded': stateAtStart == AgentModelState.missing.name,
    'installMs': install.elapsedMilliseconds,
    'site': manager.downloadSiteOf[model.fileName]?.host,
    'path': await manager.pathOf(model),
    'stateAfter':
        manager.statuses.singleWhere((s) => s.model == model).state.name,
  });

  // The agent's own model: opened as the agent opens it and left open.
  final rssBefore = _rssMb;
  final load = Stopwatch()..start();
  final active = await AgentRuntime.instance.loadActiveModel();
  final backend = active.activeBackend?.name;
  _record('load', {
    'model': model.id,
    'target': 'agentDefault',
    'requestedBackend': model.runtimeDefaults.preferredBackend?.name,
    'backend': backend,
    'maxTokens': active.maxTokens,
    'loadMs': load.elapsedMilliseconds,
    'rssBeforeMb': rssBefore,
    'rssAfterMb': _rssMb,
    'toolCalls': model.toolCalls.name,
  });

  final result = <String, Object?>{
    'model': model.id,
    'file': model.fileName,
    'backend': backend,
    'probes': await _probeAll(active, model),
    'rssAfterProbesMb': _rssMb,
    if (model.isDefault) ...await _checkReadsScreen(tester, active, model),
  };
  _record('model', result);
  return result;
}

/// Opens [model] again on each backend of [_extras] and runs the probes.
Future<void> _secondPass(ModelManager manager, AgentModel model) async {
  // `openModel` opens the model that is active, so [model] has to be it
  // first: pass 1 left the last one it measured active, and every
  // measurement below would otherwise be that same file.
  await manager.activate(model);
  for (final (target, backend, type) in _extras) {
    final watch = Stopwatch()..start();
    try {
      final opened = await AgentRuntime.instance.openActiveModelOn(
        backend,
        activationDataType: type,
      );
      try {
        _record('load', {
          'model': model.id,
          'target': target,
          'backend': opened.activeBackend?.name,
          'loadMs': watch.elapsedMilliseconds,
          'rssAfterMb': _rssMb,
        });
        _record('model', {
          'model': model.id,
          'target': target,
          'backend': opened.activeBackend?.name,
          'probes': await _probeAll(opened, model),
        });
      } finally {
        await opened.close();
      }
    } catch (e, s) {
      _record('targetError', {
        'model': model.id,
        'target': target,
        'error': '$e',
        'stack': '$s',
      });
    }
  }
}
