// The agent's conversation (docs/ai-integration-plan.md, section 4.3):
// one open chat with the full history, so each question sees the ones
// before it, with the three tools of `agent_tools.dart` answered through
// a `TerminalBridge`. UI-free: the dock (`lib/ui/agent/agent_dock.dart`)
// reads its state and calls its methods.
//
// The app shell makes one session per workspace, each over that
// workspace's panes, so workspaces do not share a conversation. The
// chats all sit on the one model the runtime keeps, and the engine
// answers them one at a time.
//
// A command the model proposes runs at once; [runningCommand] tells the
// dock what is going to the pane while it does. Only one line runs, and
// never over a full-screen program.
//
// The chat comes from an [AgentChatFactory] so the session can be tested
// without the engine. `AgentRuntime` has no seam of its own, and
// `InferenceModel.openChat` cannot be overridden.

import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier;
import 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show
        ContextLimitException,
        FunctionCallResponse,
        InferenceChat,
        InferenceModel,
        Message,
        ModelResponse,
        TextResponse,
        Tool;

import 'agent_runtime.dart';
import 'agent_tools.dart';
import 'terminal_bridge.dart';

/// No model is installed for the agent to answer with.
class AgentNoModelException implements Exception {
  const AgentNoModelException();

  @override
  String toString() => 'No agent model is installed.';
}

/// What the session needs from an open chat.
abstract class AgentChat {
  /// Stages the user's message, on top of the conversation so far.
  Future<void> addQuery(String text);

  /// Streams the model's reply. A tool call goes to [onToolCall], which
  /// may take as long as the user needs, and its result goes back to the
  /// model. The stream ends at the model's final answer, or as soon as
  /// [isCancelled] says so.
  Stream<ModelResponse> generateWithTools({
    required FutureOr<Map<String, dynamic>> Function(FunctionCallResponse call)
    onToolCall,
    required bool Function() isCancelled,
  });

  /// Ends the reply in progress.
  Future<void> stopGeneration();

  /// Closes the chat. The conversation is gone with it.
  Future<void> close();
}

/// Opens a chat on the agent's model.
abstract class AgentChatFactory {
  /// Which model the next chat answers with, when one is installed.
  /// The session starts a new conversation when this changes.
  String? get modelKey;

  Future<AgentChat> open({
    required String systemInstruction,
    required List<Tool> tools,
    required int maxOutputTokens,
  });
}

class _EdgeAiChat implements AgentChat {
  _EdgeAiChat(this._chat);

  final InferenceChat _chat;

  @override
  Future<void> addQuery(String text) =>
      _chat.addQueryChunk(Message(text: text, isUser: true));

  @override
  Stream<ModelResponse> generateWithTools({
    required FutureOr<Map<String, dynamic>> Function(FunctionCallResponse call)
    onToolCall,
    required bool Function() isCancelled,
  }) => _chat.generateChatResponseWithTools(
    onToolCall: onToolCall,
    isCancelled: isCancelled,
    maxToolTurns: kAgentMaxToolTurns,
  );

  @override
  Future<void> stopGeneration() => _chat.stopGeneration();

  @override
  Future<void> close() => _chat.close();
}

/// Opens chats on the model the agent has active, through the one model
/// instance the runtime keeps.
class EdgeAiChatFactory implements AgentChatFactory {
  const EdgeAiChatFactory();

  @override
  String? get modelKey {
    try {
      return AgentRuntime.instance.models.activeModel?.id;
    } on StateError {
      // The engine is not registered yet; `open` waits for it.
      return null;
    }
  }

  @override
  Future<AgentChat> open({
    required String systemInstruction,
    required List<Tool> tools,
    required int maxOutputTokens,
  }) async {
    final runtime = AgentRuntime.instance;
    await runtime.ready;
    if (runtime.models.activeModel == null) {
      throw const AgentNoModelException();
    }
    final InferenceModel model = await runtime.loadActiveModel();
    final chat = await model.openChat(
      systemInstruction: systemInstruction,
      tools: tools,
      supportsFunctionCalls: true,
      maxOutputTokens: maxOutputTokens,
    );
    return _EdgeAiChat(chat);
  }
}

/// Where a question stands.
enum AgentPhase {
  /// Nothing is running.
  idle,

  /// The model is being loaded, or the chat opened.
  loading,

  /// The model is writing, or a tool is running.
  answering,
}

/// One conversation with the agent, over one workspace's panes. One is
/// made for each workspace by the app shell; it holds no model until
/// the first question.
class AgentSession extends ChangeNotifier {
  AgentSession({
    required AgentTerminalHost terminalHost,
    required AgentChatFactory chatFactory,
    Duration commandTimeout = kAgentCommandTimeout,
  }) : _bridge = TerminalBridge(
         host: terminalHost,
         commandTimeout: commandTimeout,
       ),
       _chats = chatFactory;

  final TerminalBridge _bridge;
  final AgentChatFactory _chats;

  AgentChat? _chat;

  /// The model the open chat answers with, so a different one starts a
  /// new conversation: history does not carry across models.
  String? _chatModelKey;

  AgentPhase _phase = AgentPhase.idle;
  String _reply = '';
  String? _notice;
  bool _contextFull = false;

  /// The line going to the pane while a `run_command` call waits for
  /// the shell to report that it ended.
  String? _running;
  bool _stopAsked = false;
  bool _disposed = false;

  AgentPhase get phase => _phase;

  /// True from the moment a question is sent until its turn ends.
  bool get busy => _phase != AgentPhase.idle;

  /// The reply so far, streamed token by token. It stays until the next
  /// question or [dismiss].
  String get reply => _reply;

  /// A line for the user: why nothing was answered, what to do next.
  String? get notice => _notice;

  /// True after the conversation would not hold another question.
  bool get contextFull => _contextFull;

  /// The command running in the pane for the agent, while it runs. Null
  /// when there is none.
  String? get runningCommand => _running;

  /// Whether the focused pane has a selection to attach as context.
  ///
  /// This asks the terminal host, which may have to look through its
  /// widget tree to answer: never call it while widgets are being
  /// built or laid out. `AgentDock` reads it in its key handler.
  bool get hasSelection => _bridge.selectionText != null;

  /// The focused pane's working directory, when known.
  String? get cwd => _bridge.cwd;

  /// Asks the question. With [attachContext], the focused pane's
  /// selection, or its last rows, goes in with it. `/new` starts another
  /// conversation. A second call while one runs does nothing.
  Future<void> ask(String question, {bool attachContext = false}) async {
    final text = question.trim();
    if (busy || _disposed) return;
    if (text.isEmpty) return;
    if (text == '/new') return newConversation();

    _stopAsked = false;
    _reply = '';
    _notice = null;
    _contextFull = false;
    _phase = AgentPhase.loading;
    _notify();
    try {
      final chat = await _openChat();
      await chat.addQuery(_compose(text, attachContext: attachContext));
      _phase = AgentPhase.answering;
      _notify();
      await for (final response in chat.generateWithTools(
        onToolCall: _onToolCall,
        isCancelled: () => _stopAsked,
      )) {
        if (response is TextResponse && !_stopAsked) {
          _reply += response.token;
          _notify();
        }
      }
      if (!_stopAsked && _reply.trim().isEmpty && _notice == null) {
        _notice = 'The model wrote nothing.';
      }
    } on AgentNoModelException {
      _notice = 'No model is installed. Install one, then ask again.';
    } on ContextLimitException {
      _contextFull = true;
      _notice = 'This conversation is full. Type /new to start another.';
    } catch (e) {
      _notice = 'The agent failed: $e';
    } finally {
      _running = null;
      _phase = AgentPhase.idle;
      _notify();
    }
  }

  /// Esc while the agent works: the reply stops and nothing further
  /// runs in this turn. A command already running in the pane cannot be
  /// taken back, but the turn does not wait for it.
  Future<void> stop() async {
    if (!busy) return;
    _stopAsked = true;
    _hideRunning();
    _bridge.forgetPending();
    try {
      await _chat?.stopGeneration();
    } catch (_) {
      // The turn is ending either way; its own error, if any, is shown.
    }
  }

  /// Esc on the palette: stops what is running and clears the reply.
  Future<void> dismiss() async {
    await stop();
    _reply = '';
    _notice = null;
    _notify();
  }

  /// `/new`: the next question starts a conversation without the ones
  /// before it. Ignored while a turn runs.
  Future<void> newConversation() async {
    if (busy || _disposed) return;
    final chat = _chat;
    _chat = null;
    _chatModelKey = null;
    _reply = '';
    _notice = null;
    _contextFull = false;
    _notify();
    await chat?.close();
  }

  /// The agent was switched off: ends the turn, closes the chat and
  /// forgets the conversation.
  Future<void> close() async {
    await stop();
    final chat = _chat;
    _chat = null;
    _chatModelKey = null;
    _reply = '';
    _notice = null;
    _contextFull = false;
    _notify();
    await chat?.close();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_chat?.close());
    super.dispose();
  }

  /// The open chat, opened on the first question and reopened whenever
  /// the active model is not the one it was opened on.
  Future<AgentChat> _openChat() async {
    final key = _chats.modelKey;
    final chat = _chat;
    if (chat != null && key == _chatModelKey) return chat;
    // The old chat may already be closed: switching the active model
    // rebuilds the one model every workspace's chat sits on, and that
    // closes the chats under it. Nothing is left to close then, and the
    // new chat must still open.
    try {
      await chat?.close();
    } catch (_) {
      // Already gone with its model.
    }
    _chat = null;
    final opened = await _chats.open(
      systemInstruction: kAgentSystemInstruction,
      tools: kAgentTools,
      maxOutputTokens: kAgentMaxOutputTokens,
    );
    if (_disposed) {
      await opened.close();
      throw StateError('The agent session was disposed.');
    }
    _chat = opened;
    _chatModelKey = _chats.modelKey;
    return opened;
  }

  /// The question as the model receives it: the working directory, the
  /// pane when it is attached, then the question itself.
  String _compose(String question, {required bool attachContext}) {
    if (!attachContext) {
      final cwd = _bridge.cwd;
      return cwd == null ? question : 'Working directory: $cwd\n\n$question';
    }
    final context = _bridge.screenContext();
    final cwd = _bridge.cwd;
    final attached = _bridge.selectionText != null
        ? 'The user selected this in the terminal:'
        : 'The terminal shows:';
    return [
      if (cwd != null) 'Working directory: $cwd',
      if (context != null) '$attached\n<context>\n$context\n</context>',
      question,
    ].join('\n\n');
  }

  Future<Map<String, dynamic>> _onToolCall(FunctionCallResponse call) async {
    switch (call.name) {
      case kAgentReadScreenToolName:
        final lines = _bridge.screenLines;
        if (lines == null) return {'error': 'There is no terminal to read.'};
        return {'screen': lines.join('\n')};
      case kAgentRunCommandToolName:
        final command = call.args['command'];
        final refusal = TerminalBridge.refusalFor(
          command is String ? command : null,
          inAltScreen: _bridge.inAltScreen,
        );
        if (refusal != null) return {'status': 'refused', 'reason': refusal};
        // Shown before the line goes out, so the dock never lags behind
        // what the pane is already doing.
        _showRunning(command as String);
        final result = await _bridge.run(command);
        _hideRunning();
        if (result.timedOut) {
          final seconds = _bridge.commandTimeout.inSeconds;
          return {
            'status': 'ran',
            'note': 'The shell did not report that the command ended '
                'within $seconds seconds; it may still be running. Read '
                'the screen for its output.',
          };
        }
        return {
          'status': 'ran',
          'exitCode': ?result.exitCode,
          'durationSeconds': ?result.duration?.inSeconds,
        };
      case kAgentFocusPaneToolName:
        final name = call.args['direction'];
        final direction = AgentPaneDirection.values.where(
          (d) => d.name == name,
        ).firstOrNull;
        if (direction == null) return {'error': 'Unknown direction: $name'};
        // Over at once, so there is nothing to show.
        final moved = _bridge.focusPane(direction);
        return {'status': moved ? 'done' : 'failed'};
      default:
        return {'error': 'Unknown tool: ${call.name}'};
    }
  }

  /// The line is on its way to the pane: the dock shows it until the
  /// call is over.
  void _showRunning(String command) {
    _running = command;
    _notify();
  }

  /// The call is over or the turn is ending: the row goes.
  void _hideRunning() {
    _running = null;
    _notify();
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }
}
