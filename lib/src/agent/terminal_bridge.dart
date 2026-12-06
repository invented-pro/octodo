// What the on-device agent may do to a terminal
// (docs/ai-integration-plan.md, section 4.3): read the focused pane,
// write one line to it, know whether a full-screen program is running,
// and learn when a command ended.
//
// Pure Dart over an [AgentTerminalHost]. The app shell implements the
// host in `lib/main.dart` with the same calls the Feishu remote control
// uses, so nothing here needs a widget or a `BuildContext`.
//
// The bridge never writes more than one line, and never over a
// full-screen program. A command goes out the moment the model proposes
// it; the session (`AgentSession`) sees to the rest.

import 'dart:async';

/// A neighbouring pane the agent can ask to focus.
enum AgentPaneDirection { up, down, left, right }

/// How a command the agent ran ended.
class AgentCommandResult {
  const AgentCommandResult({
    this.exitCode,
    this.duration,
    this.timedOut = false,
  });

  /// The shell's exit status, when it reported one.
  final int? exitCode;

  /// How long the command ran, when the shell measured it.
  final Duration? duration;

  /// True when the shell did not report the end in time: the command
  /// may still be running, or the shell does not report command ends
  /// at all.
  final bool timedOut;
}

/// The app shell's view of one workspace's focused pane. Each member
/// resolves the pane at the moment it is called, so a question always
/// concerns the pane that is focused in the conversation's own
/// workspace, whichever workspace is on screen.
abstract class AgentTerminalHost {
  /// The focused pane's visible rows, or null when there is no terminal.
  List<String>? visibleScreenLines();

  /// The focused pane's selection, or null when nothing is selected.
  String? selectionText();

  /// The focused pane's working directory, when known.
  String? get focusedCwd;

  /// True while a full-screen program owns the pane.
  bool inAltScreen();

  /// The focused pane's id, for matching command-end reports.
  String? get focusedSurfaceId;

  /// Writes one line to the focused pane's shell and submits it.
  void writeLine(String line);

  /// Moves the pane focus; false when there is no workspace to move it
  /// in.
  bool focusPane(AgentPaneDirection direction);

  /// Calls [sink] with the pane's id whenever a command ends in a pane.
  void watchCommandFinished(
    void Function(String surfaceId, AgentCommandResult result) sink,
  );
}

/// How much of the pane goes to the model when nothing is selected.
const kAgentContextLines = 80;

/// How long a command may run before the agent is told that it is
/// still going.
const kAgentCommandTimeout = Duration(seconds: 120);

/// The agent's side of the terminal: builds the text the model sees and
/// runs the one command the session let through.
class TerminalBridge {
  TerminalBridge({
    required this._host,
    this._commandTimeout = kAgentCommandTimeout,
  }) {
    _host.watchCommandFinished(_onCommandFinished);
  }

  final AgentTerminalHost _host;
  final Duration _commandTimeout;

  /// How long a command may run before the agent is told that it is
  /// still going.
  Duration get commandTimeout => _commandTimeout;

  /// Commands written and not yet reported ended, by pane id.
  final Map<String, Completer<AgentCommandResult>> _pending = {};

  /// The focused pane's visible rows, or null when there is no terminal.
  List<String>? get screenLines => _host.visibleScreenLines();

  /// The focused pane's selection, without its surrounding blanks;
  /// null when nothing is selected.
  String? get selectionText {
    final text = _host.selectionText()?.trim();
    return (text == null || text.isEmpty) ? null : text;
  }

  /// The focused pane's working directory, when known.
  String? get cwd => _host.focusedCwd;

  /// True while a full-screen program owns the focused pane.
  bool get inAltScreen => _host.inAltScreen();

  /// The focused pane as text for the model: its selection when it has
  /// one, otherwise its last [lines] rows without the blank ones at the
  /// end. Null when there is no terminal.
  String? screenContext({int lines = kAgentContextLines}) {
    final selection = selectionText;
    if (selection != null) return selection;
    final rows = _host.visibleScreenLines();
    if (rows == null) return null;
    var end = rows.length;
    while (end > 0 && rows[end - 1].trim().isEmpty) {
      end--;
    }
    final start = end > lines ? end - lines : 0;
    return rows.sublist(start, end).join('\n');
  }

  /// Why [command] cannot run, or null when it can. Only one line, and
  /// never over a full-screen program.
  static String? refusalFor(String? command, {required bool inAltScreen}) {
    if (command == null || command.trim().isEmpty) {
      return 'The command is empty.';
    }
    if (command.contains('\n') || command.contains('\r')) {
      return 'Only a single-line command can run.';
    }
    if (inAltScreen) {
      return 'A full-screen program is running in the terminal.';
    }
    return null;
  }

  /// Writes [line] to the focused pane, as if the user typed it and
  /// pressed Enter, and completes when that pane's shell reports the
  /// command ended. A shell that does not report, or a command still
  /// running after the timeout, completes with [AgentCommandResult.timedOut].
  Future<AgentCommandResult> run(String line) {
    final surfaceId = _host.focusedSurfaceId;
    if (surfaceId == null) {
      return Future.value(const AgentCommandResult(timedOut: true));
    }
    final completer = Completer<AgentCommandResult>();
    _pending[surfaceId] = completer;
    _host.writeLine(line);
    return completer.future.timeout(_commandTimeout, onTimeout: () {
      _pending.remove(surfaceId);
      return const AgentCommandResult(timedOut: true);
    });
  }

  /// Asks the shell to move the pane focus.
  bool focusPane(AgentPaneDirection direction) => _host.focusPane(direction);

  /// Stops waiting for commands already written: each one completes as
  /// "not reported". The commands themselves go on running in their
  /// panes; this only ends the wait, when the user stops the agent.
  void forgetPending() {
    final pending = _pending.values.toList();
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) {
        completer.complete(const AgentCommandResult(timedOut: true));
      }
    }
  }

  void _onCommandFinished(String surfaceId, AgentCommandResult result) {
    _pending.remove(surfaceId)?.complete(result);
  }
}
