// The Local AI panel — a standalone dialog opened from the drawer's
// "Local AI" entry, below "Mobile App". Everything about the on-device
// agent is decided here and nowhere else: the switch that enables it,
// the model picker (a row is clicked to choose its model, and install
// and delete are its buttons), and the developer
// page of docs/ai-integration-plan.md, section 3.4: the engine's row,
// which says where the engine's libraries are and downloads them when
// the build leaves them out; the probes of `agent_probe.dart`;
// install-from-file; and the output log. Its buttons are icons, and
// their words are in their tooltips (`AgentIconButton`).
//
// Phase 0 uses it to install the picker's models, to switch between
// them and to run the probes by hand; "Copy JSON" puts the
// measurements on the clipboard as one JSON object per probe run,
// holding the fields the Phase 0 integration test records
// (`ProbeReport.toJson`) plus which probe ran, the backend target, the
// load time and the process size.

import 'dart:convert' show jsonEncode;
import 'dart:io' show ProcessInfo;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show
        ActivationDataType,
        CancelToken,
        DownloadCancelledException,
        InferenceModel,
        PreferredBackend;
import 'package:path/path.dart' as p;

import '../../src/agent/agent_models.dart';
import '../../src/agent/agent_probe.dart';
import '../../src/agent/agent_runtime.dart';
import '../../src/agent/engine_installer.dart' show EngineInstallException;
import '../../src/agent/model_manager.dart';
import '../../src/settings/settings_runtime.dart';
import '../../src/theme/palette_context.dart';
import '../settings/chrome/settings_card.dart';
import '../settings/chrome/settings_row.dart';
import '../settings/widgets/trailing_widgets.dart' show BoolToggleTrailing;
import 'agent_icon_button.dart';

/// Where a probe runs the active model.
enum ProbeTarget {
  /// As the agent loads it: the catalog's backend, GPU then CPU.
  agentDefault('Agent default (GPU, then CPU)'),

  cpu('CPU'),

  gpu('GPU'),

  gpuFloat32('GPU, float32');

  const ProbeTarget(this.label);

  final String label;

  PreferredBackend get backend =>
      this == cpu ? PreferredBackend.cpu : PreferredBackend.gpu;

  /// What to ask the GPU for; null leaves it to the model file.
  ActivationDataType? get activationDataType =>
      this == gpuFloat32 ? ActivationDataType.float32 : null;
}

class AgentPanel extends StatefulWidget {
  const AgentPanel({
    super.key,
    this.modelsWhenReady = _engineModels,
    this.runtime,
  });

  /// Where the panel gets the model manager once the engine is
  /// registered: the engine's own, unless a test brings another.
  final Future<ModelManager> Function() modelsWhenReady;

  /// The runtime the engine's row is about. The app's, unless a test
  /// brings one whose engine it can download without a network.
  final AgentRuntime? runtime;

  static Future<ModelManager> _engineModels() =>
      AgentRuntime.instance.modelsWhenReady;

  @override
  State<AgentPanel> createState() => _AgentPanelState();
}

class _AgentPanelState extends State<AgentPanel> {
  static const _probe = AgentProbe();

  AgentRuntime get _runtime => widget.runtime ?? AgentRuntime.instance;

  ModelManager? _models;

  /// A read of the models is under way, so the runtime's next word
  /// does not start another.
  bool _attaching = false;

  Object? _engineError;
  String? _activePath;
  ProbeTarget _target = ProbeTarget.agentDefault;
  bool _running = false;

  /// Cancels the download in flight, if any. The only way to stop one:
  /// the manager's watchdog waits for five minutes without progress.
  CancelToken? _downloadToken;

  /// The model whose row the pointer is on. A row is tinted under the
  /// pointer when a click would choose it, lighter than the active
  /// model's row.
  String? _hoveredModel;

  final _promptController = TextEditingController(
    text: 'In one sentence, what does "git stash" do?',
  );
  final _fileController = TextEditingController();
  final _log = StringBuffer();
  final List<Map<String, Object?>> _reports = [];

  @override
  void initState() {
    super.initState();
    _runtime.addListener(_onEngineChanged);
    _attach();
  }

  /// Reads the models once the engine is registered.
  Future<void> _attach() async {
    if (_attaching) return;
    _attaching = true;
    try {
      final models = await widget.modelsWhenReady();
      if (!mounted) return;
      models.addListener(_onModelsChanged);
      setState(() {
        _models = models;
        _engineError = null;
      });
      await models.refresh();
      await _readActivePath();
    } catch (e) {
      if (mounted) setState(() => _engineError = e);
    } finally {
      _attaching = false;
    }
  }

  void _onModelsChanged() {
    if (mounted) setState(() {});
  }

  /// The engine's row follows the runtime. So does everything else
  /// that needs the engine: once it is registered, the models are read.
  void _onEngineChanged() {
    if (!mounted) return;
    setState(() {});
    if (_runtime.engineState == AgentEngineState.present &&
        _models == null) {
      _attach();
    }
  }

  /// Reads where the active model is and shows it. Rebuilds: the last
  /// notification the manager sent came before the path was known.
  Future<void> _readActivePath() async {
    final models = _models;
    final model = models?.activeModel;
    if (model == null) {
      if (mounted && _activePath != null) setState(() => _activePath = null);
      return;
    }
    String? path;
    try {
      path = await models!.pathOf(model);
    } catch (_) {
      path = null;
    }
    if (!mounted || path == _activePath) return;
    setState(() => _activePath = path);
  }

  @override
  void dispose() {
    _runtime.removeListener(_onEngineChanged);
    _models?.removeListener(_onModelsChanged);
    _promptController.dispose();
    _fileController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      child: SizedBox(
        width: 720,
        height: 640,
        child: Column(
          children: [
            _Header(onClose: () => Navigator.of(context).pop()),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: _body(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    final models = _models;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SettingsSectionHeader('ON-DEVICE AGENT'),
        SettingsCard(children: [_agentSwitchRow(), _engineRow()]),
        if (models != null) ...[
          const SettingsSectionHeader('MODELS'),
          SettingsCard(children: _modelRows(models)),
          const SettingsSectionHeader('PROBES'),
          SettingsCard(children: [_promptRow(), _targetRow()]),
          const SettingsSectionHeader('INSTALL FROM FILE'),
          SettingsCard(children: [_fileRow()]),
        ],
        const SettingsSectionHeader('OUTPUT'),
        SettingsCard(children: [_logActions(), _logView(context)]),
      ],
    );
  }

  /// The agent's switch, which the Settings dialog does not show.
  Widget _agentSwitchRow() {
    final runtime = SettingsRuntime.instance;
    final setting = runtime.catalog.agent.enabled;
    return SettingsCardRow(
      jsonKey: setting.key,
      title: setting.title,
      subtitle: setting.subtitle,
      leadingIcon: setting.icon,
      trailing: BoolToggleTrailing(setting: setting, store: runtime.store),
    );
  }

  /// The engine's row. A build that carries its libraries registers
  /// them as the app starts. One that leaves them out (the Windows
  /// release package) has the row say so until they are downloaded:
  /// from its button, or by the shell when the agent is switched on.
  Widget _engineRow() {
    final palette = context.palette;
    final runtime = _runtime;
    final models = _models;
    final error = _engineError;
    Widget trailing = const SizedBox.shrink();
    final String subtitle;
    switch (runtime.engineState) {
      case AgentEngineState.missing:
        subtitle =
            'Not on this machine yet. A ${_engineSize()} download, made '
            'when the agent is switched on.';
        trailing = AgentIconButton(
          icon: Icons.download_outlined,
          tooltip: 'Download the engine (${_engineSize()})',
          color: palette.accentBlue,
          onPressed: _downloadEngine,
        );
      case AgentEngineState.downloading:
        subtitle = 'Downloading… ${_engineProgress(runtime)}';
        trailing = AgentIconButton(
          icon: Icons.close,
          tooltip: 'Cancel the download of the engine',
          color: palette.textSecondary,
          onPressed: runtime.cancelEngineDownload,
        );
      case AgentEngineState.failed:
        final failure = runtime.engineError;
        subtitle = failure is EngineInstallException
            ? 'The engine could not be downloaded. $failure'
            : 'The engine could not be registered: $failure';
        if (runtime.engineDownloads) {
          trailing = AgentIconButton(
            icon: Icons.download_outlined,
            tooltip: 'Try the engine again (${_engineSize()})',
            color: palette.accentBlue,
            onPressed: _downloadEngine,
          );
        }
      case AgentEngineState.checking:
        subtitle = 'Looking for the engine…';
      case AgentEngineState.present:
        final active = models?.activeModel;
        if (error != null) {
          subtitle = 'The engine could not be registered: $error';
        } else if (models == null) {
          subtitle = 'Registering the engine…';
        } else if (active == null) {
          subtitle = 'Registered. No agent model is active.';
        } else {
          final path = _activePath;
          subtitle = 'Registered. Active model: ${active.displayName}'
              '${path == null ? '' : '\n$path'}';
        }
    }
    return SettingsCardRow(
      leadingIcon: Icons.memory_outlined,
      title: 'flutter_edge_ai with the LiteRT-LM engine',
      subtitle: subtitle,
      trailing: trailing,
    );
  }

  /// The engine's archive, written as the models' sizes are.
  String _engineSize() {
    final bytes = _runtime.engineArchiveBytes;
    return bytes == null ? '' : formatAgentModelSize(bytes);
  }

  String _engineProgress(AgentRuntime runtime) {
    final fraction = runtime.engineProgress;
    return fraction != null
        ? '${(fraction * 100).round()} %'
        : '${formatAgentModelSize(runtime.engineReceived)} '
              'of ${_engineSize()}';
  }

  /// Downloads the engine and says in the output how that went.
  Future<void> _downloadEngine() async {
    final runtime = _runtime;
    _append('Downloading the engine');
    await runtime.downloadEngine();
    if (!mounted) return;
    switch (runtime.engineState) {
      case AgentEngineState.present:
        _append('Downloading the engine: done');
      case AgentEngineState.missing:
        _append('Downloading the engine: cancelled');
      case AgentEngineState.failed:
        _append(
          'Downloading the engine failed: ${runtime.engineError}',
        );
      case AgentEngineState.checking:
      case AgentEngineState.downloading:
        break;
    }
  }

  /// The MODELS card's rows. Each row is told whether it sits at an
  /// end of the card, where its tint takes the card's corner.
  List<Widget> _modelRows(ModelManager models) {
    final statuses = models.statuses;
    return [
      for (final (index, status) in statuses.indexed)
        _modelRow(
          status,
          first: index == 0,
          last: index == statuses.length - 1,
        ),
    ];
  }

  /// One row per model. A model is chosen at the start of its row: by
  /// the radio button there, or by the row itself. Deleting is the one
  /// button at the row's end, as far from the choice as the row is
  /// wide, since it takes the model away, and asks first. The active
  /// model's row is tinted, and so is a row under the pointer when a
  /// click would choose it.
  Widget _modelRow(
    AgentModelStatus status, {
    required bool first,
    required bool last,
  }) {
    final palette = context.palette;
    final models = _models!;
    final model = status.model;
    final state = status.state;
    final active = state == AgentModelState.active;
    final idle = !_running && !status.busy;
    // A click on the row chooses an installed model that is not the
    // active one: the active one is chosen already, and a missing one
    // is installed first.
    final clickable = state == AgentModelState.installed && idle;
    final toolCalls = model.toolCalls == AgentToolCallMode.native
        ? 'native tool calls'
        : 'tool calls parsed from text';
    final row = SettingsCardRow(
      // A radio button for a model that is chosen, or can be.
      leadingIcon: switch (state) {
        AgentModelState.active => Icons.radio_button_checked,
        AgentModelState.installed => Icons.radio_button_unchecked,
        _ => Icons.memory_outlined,
      },
      title: '${model.displayName}${model.isDefault ? ' (default)' : ''}',
      subtitle: '${formatAgentModelSize(model.file.sizeBytes)} · '
          '$toolCalls · ${_stateLabel(status)}',
      onTap: clickable
          ? () => _run(
              'Activating ${model.displayName}',
              () => models.activate(model),
            )
          : null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: switch (state) {
          AgentModelState.downloading => [
            Text(
              '${status.progress ?? 0} %',
              style: TextStyle(color: palette.textSecondary, fontSize: 12),
            ),
            const SizedBox(width: 4),
            AgentIconButton(
              icon: Icons.close,
              tooltip: 'Cancel the download of ${model.displayName}',
              color: palette.textSecondary,
              onPressed: _cancelDownload,
            ),
          ],
          AgentModelState.missing => [
            AgentIconButton(
              icon: Icons.download_outlined,
              tooltip: 'Install ${model.displayName}',
              color: palette.accentBlue,
              onPressed: idle
                  ? () => _run(
                        'Installing ${model.displayName}',
                        () {
                          final token = CancelToken();
                          _downloadToken = token;
                          return models.install(model, cancelToken: token);
                        },
                      )
                  : null,
            ),
          ],
          // Installed and active alike: only deleting.
          _ => [
            AgentIconButton(
              icon: Icons.delete_outline,
              tooltip: 'Delete ${model.displayName}',
              color: palette.accentPink,
              onPressed: idle ? () => _delete(model) : null,
            ),
          ],
        },
      ),
    );
    // The active model's row is tinted as the Settings dialog tints
    // the sidebar entry it is on; a row that a click would choose is
    // tinted half as much while the pointer is over it.
    final Color? tint = active
        ? palette.accentBlue.withValues(alpha: 0.20)
        : clickable && _hoveredModel == model.fileName
            ? palette.accentBlue.withValues(alpha: 0.10)
            : null;
    return MouseRegion(
      onEnter: (_) => _setHovered(model.fileName),
      onExit: (_) => _setHovered(null),
      child: tint == null
          ? row
          : _tinted(row, tint, first: first, last: last),
    );
  }

  void _setHovered(String? fileName) {
    // A row reports the pointer as gone while the panel goes away.
    if (!mounted || _hoveredModel == fileName) return;
    setState(() => _hoveredModel = fileName);
  }

  /// [row] on a background of [tint]. The tint runs to the card's
  /// edges, so at either end of the card it is cut to the card's
  /// rounded corner: the card's radius (8) less its border (1).
  Widget _tinted(
    Widget row,
    Color tint, {
    required bool first,
    required bool last,
  }) {
    const corner = Radius.circular(7);
    return ClipRRect(
      borderRadius: BorderRadius.vertical(
        top: first ? corner : Radius.zero,
        bottom: last ? corner : Radius.zero,
      ),
      child: Container(color: tint, child: row),
    );
  }

  /// Asks before a model is taken away, as the app asks before a
  /// workspace is closed: Cancel has the keyboard, so Enter keeps the
  /// model, and so does Esc. It asks because getting a model back can
  /// mean downloading it again, and because deleting the active one
  /// leaves none active.
  Future<void> _delete(AgentModel model) async {
    final palette = context.palette;
    final models = _models;
    final active = models?.activeModel?.fileName == model.fileName;
    final note = active
        ? 'It is the active model, so no model will be active afterwards. '
        : '';
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete model?'),
        content: Text(
          "Delete '${model.displayName}'? $note"
          'Getting it back may mean downloading it again.',
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: palette.accentPink),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || models == null) return;
    await _run(
      'Removing ${model.displayName}',
      () => models.uninstall(model),
    );
  }

  String _stateLabel(AgentModelStatus status) => switch (status.state) {
        AgentModelState.missing => 'not installed',
        AgentModelState.downloading => 'downloading',
        AgentModelState.installed => 'installed',
        AgentModelState.active => 'active',
      };

  Widget _promptRow() {
    final palette = context.palette;
    final idle = !_running;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _promptController,
              cursorColor: palette.accentBlue,
              decoration: const InputDecoration(
                hintText: 'A question for the active model',
                isDense: true,
              ),
            ),
          ),
          const SizedBox(width: 8),
          AgentIconButton(
            icon: Icons.chat_outlined,
            tooltip: 'Ask the active model',
            color: palette.textSecondary,
            onPressed: idle
                ? () => _runProbe(
                      'ask',
                      (model, file) => _probe.prompt(
                        model,
                        _promptController.text,
                        modelFile: file,
                      ),
                    )
                : null,
          ),
          AgentIconButton(
            icon: Icons.build_outlined,
            tooltip: 'Run the tool-call probe',
            color: palette.textSecondary,
            onPressed: idle
                ? () => _runProbe(
                      'add',
                      (model, file) => _probe.toolCall(
                        model,
                        modelFile: file,
                        prompt: kProbeAddPrompt,
                        tool: kProbeAddTool,
                        answer: answerProbeAdd,
                      ),
                    )
                : null,
          ),
          AgentIconButton(
            icon: Icons.fact_check_outlined,
            tooltip: 'Run the copy-check probe',
            color: palette.textSecondary,
            onPressed: idle
                ? () => _runProbe(
                      'copy',
                      (model, file) => _probe.prompt(
                        model,
                        probeCopyPrompt,
                        modelFile: file,
                      ),
                    )
                : null,
          ),
        ],
      ),
    );
  }

  Widget _targetRow() {
    final palette = context.palette;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 12, 8),
      child: Row(
        children: [
          Text(
            'Run on',
            style: TextStyle(color: palette.textSecondary, fontSize: 12),
          ),
          const SizedBox(width: 8),
          DropdownButton<ProbeTarget>(
            value: _target,
            isDense: true,
            items: [
              for (final target in ProbeTarget.values)
                DropdownMenuItem(value: target, child: Text(target.label)),
            ],
            onChanged: _running
                ? null
                : (target) => setState(() => _target = target!),
          ),
        ],
      ),
    );
  }

  Widget _fileRow() {
    final palette = context.palette;
    final idle = !_running;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _fileController,
              cursorColor: palette.accentBlue,
              decoration: const InputDecoration(
                hintText: 'Path to a model file the catalog names, '
                    'e.g. gemma-4-E2B-it.litertlm',
                isDense: true,
              ),
            ),
          ),
          const SizedBox(width: 8),
          AgentIconButton(
            icon: Icons.file_download_outlined,
            tooltip: 'Install the model from this file',
            color: palette.accentBlue,
            onPressed: idle ? _installFromFile : null,
          ),
        ],
      ),
    );
  }

  Future<void> _installFromFile() async {
    final models = _models;
    final path = _fileController.text.trim();
    if (models == null || path.isEmpty) return;
    final model = AgentModel.byFileName(p.basename(path));
    if (model == null) {
      _append(
        '"${p.basename(path)}" is not one of the agent\'s model files. '
        'Expected one of: '
        '${AgentModel.all.map((m) => m.fileName).join(', ')}.',
      );
      return;
    }
    await _run(
      'Installing ${model.displayName} from $path',
      () => models.installFromFile(model, path),
    );
  }

  Widget _logActions() {
    final palette = context.palette;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          AgentIconButton(
            icon: Icons.data_object,
            tooltip: 'Copy the probe reports as JSON',
            color: palette.textSecondary,
            onPressed: _reports.isEmpty ? null : _copyJson,
          ),
          AgentIconButton(
            icon: Icons.clear_all,
            tooltip: 'Clear the output',
            color: palette.textSecondary,
            onPressed: _log.isEmpty ? null : _clear,
          ),
        ],
      ),
    );
  }

  Widget _logView(BuildContext context) {
    final palette = context.palette;
    return Container(
      height: 260,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: palette.surface0,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: palette.outline),
      ),
      child: SingleChildScrollView(
        child: SelectableText(
          _log.toString(),
          style: TextStyle(
            color: palette.textBody,
            fontSize: 12,
            fontFamily: 'monospace',
          ),
        ),
      ),
    );
  }

  /// Runs one manager operation and reports how it ended.
  Future<void> _run(String doing, Future<void> Function() action) async {
    setState(() => _running = true);
    try {
      await action();
      await _readActivePath();
      _append('$doing: done');
    } on DownloadCancelledException {
      _append('$doing: cancelled');
    } catch (e) {
      _append('$doing failed: $e');
    } finally {
      _downloadToken = null;
      if (mounted) setState(() => _running = false);
    }
  }

  /// Stops the download in flight. The manager drops the attempt and
  /// says what the store really holds; a download the watchdog cancelled
  /// is not affected.
  void _cancelDownload() =>
      _downloadToken?.cancel('Cancelled from the Local AI panel');

  /// Opens the active model on the chosen backend, runs [probe] on it and
  /// records what it measured. [probeName] says which of the probes it
  /// was, and goes into the report.
  ///
  /// A model opened for a backend other than the agent's is this probe's
  /// to close; the agent's own model stays open.
  Future<void> _runProbe(
    String probeName,
    Future<ProbeReport> Function(InferenceModel model, String modelFile) probe,
  ) async {
    final models = _models;
    final model = models?.activeModel;
    if (models == null) return;
    if (model == null) {
      _append('No agent model is active. Install or activate one first.');
      return;
    }
    setState(() => _running = true);
    final runtime = _runtime;
    final target = _target;
    final watch = Stopwatch()..start();
    try {
      final InferenceModel handle;
      var opened = false;
      if (target == ProbeTarget.agentDefault) {
        handle = await runtime.loadActiveModel();
      } else {
        handle = await runtime.openActiveModelOn(
          target.backend,
          activationDataType: target.activationDataType,
        );
        opened = true;
      }
      try {
        final report = await probe(handle, model.fileName);
        _appendReport(
          report,
          probe: probeName,
          target: target,
          loadMs: watch.elapsedMilliseconds,
        );
      } finally {
        if (opened) await handle.close();
      }
    } catch (e) {
      _append('Probe failed: $e');
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  void _appendReport(
    ProbeReport report, {
    required String probe,
    required ProbeTarget target,
    required int loadMs,
  }) {
    final rssMb = ProcessInfo.currentRss ~/ (1024 * 1024);
    _reports.add({
      'kind': 'probe',
      'at': DateTime.now().toUtc().toIso8601String(),
      'probe': probe,
      ...report.toJson(),
      'target': target.name,
      'loadMs': loadMs,
      'rssMb': rssMb,
    });
    _append(
      [
        '${report.modelFile} · ${report.backend ?? 'unknown'} backend · '
            'context ${report.maxTokens} · load $loadMs ms · '
            'process $rssMb MB',
        'first text ${report.firstTextMs} ms · '
            'total ${report.generateMs} ms · '
            '${report.textChars} chars · '
            '${report.charsPerSecond.toStringAsFixed(1)} chars/s · '
            'thinking ${report.thinkingChars} chars',
        if (report.toolCalls.isNotEmpty)
          'tool calls: ${report.toolCalls.join(', ')}',
        // Only the probe a check belongs to can pass or fail it.
        if (probe == 'add')
          'add check: ${probeAddPassed(report) ? 'PASS' : 'FAIL'}',
        if (probe == 'copy')
          'copy score: ${probeCopyScore(report.text)}/${kProbeCopyFacts.length}',
        'reply: ${report.text.trim()}',
      ].join('\n'),
    );
  }

  void _append(String line) {
    if (!mounted) return;
    setState(() => _log.writeln(line));
  }

  void _clear() => setState(_log.clear);

  void _copyJson() {
    Clipboard.setData(
      ClipboardData(text: _reports.map(jsonEncode).join('\n')),
    );
  }
}

class _Header extends StatelessWidget {
  final VoidCallback onClose;
  const _Header({required this.onClose});

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Container(
      height: 48,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: palette.popupSurface,
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(12),
          topRight: Radius.circular(12),
        ),
        border: Border(bottom: BorderSide(color: palette.outline, width: 1)),
      ),
      child: Row(
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: palette.accentBlue.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Center(
              child: Icon(
                Icons.auto_awesome,
                size: 16,
                color: palette.accentBlue,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Text(
            'Local AI',
            style: TextStyle(
              color: palette.textPrimary,
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: onClose,
              child: Icon(Icons.close, size: 16, color: palette.textMuted),
            ),
          ),
        ],
      ),
    );
  }
}

// ── Show the panel ─────────────────────────────────────────────────

Future<void> showAgentPanel(BuildContext context) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.5),
    builder: (_) => const AgentPanel(),
  );
}
