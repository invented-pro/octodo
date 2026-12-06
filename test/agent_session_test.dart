// Tests for `lib/src/agent/agent_session.dart`: conversations over a
// scripted chat and a fake pane, with no engine and no terminal.
//
// What matters most here is that only one line ever reaches a pane —
// at once, or after Enter, as the setting says — and that Esc always
// ends the turn.

import 'dart:async';

import 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show
        ContextLimitException,
        FunctionCallResponse,
        ModelResponse,
        TextResponse,
        Tool;
import 'package:flutter_test/flutter_test.dart';
import 'package:octodo/src/agent/agent_session.dart';
import 'package:octodo/src/agent/agent_tools.dart';
import 'package:octodo/src/agent/terminal_bridge.dart';

/// The focused pane, as the agent sees it.
class _Host implements AgentTerminalHost {
  List<String>? screen = [r'$ cargo test', 'running 3 tests', 'ok', '', ''];
  String? selection;
  bool altScreen = false;
  String? surfaceId = 'pane-1';
  String? cwd = '/repo';

  final writes = <String>[];
  final moves = <AgentPaneDirection>[];
  void Function(String surfaceId, AgentCommandResult result)? _sink;

  @override
  List<String>? visibleScreenLines() => screen;

  @override
  String? selectionText() => selection;

  @override
  String? get focusedCwd => cwd;

  @override
  bool inAltScreen() => altScreen;

  @override
  String? get focusedSurfaceId => surfaceId;

  @override
  void writeLine(String line) => writes.add(line);

  @override
  bool focusPane(AgentPaneDirection direction) {
    moves.add(direction);
    return true;
  }

  @override
  void watchCommandFinished(
    void Function(String surfaceId, AgentCommandResult result) sink,
  ) => _sink = sink;

  /// The shell reports that the command in `pane-1` ended.
  void reportEnd({int? exitCode, Duration? duration}) => _sink!(
    'pane-1',
    AgentCommandResult(exitCode: exitCode, duration: duration),
  );
}

/// A pane that notes, as each line arrives, what its session says is
/// running.
class _NotingHost extends _Host {
  AgentSession? session;
  String? runningAtWrite;

  @override
  void writeLine(String line) {
    runningAtWrite = session?.runningCommand;
    super.writeLine(line);
  }
}

/// One step of the scripted model.
class _Text {
  const _Text(this.token);
  final String token;
}

class _Call {
  const _Call(this.name, [this.args = const {}]);
  final String name;
  final Map<String, dynamic> args;
}

/// The model pauses here until [completer] completes.
class _Gate {
  final completer = Completer<void>();
}

/// A scripted chat. Each round is what the model does between tool
/// calls: text is streamed, a call goes to the session's `onToolCall`.
class _Chat implements AgentChat {
  _Chat(this.rounds);

  final List<List<Object>> rounds;
  final queries = <String>[];
  final toolResults = <Map<String, dynamic>>[];
  var stopped = false;
  var closed = false;

  /// The round the next question starts at. A question ends with the
  /// first round that makes no tool call, as the real loop does.
  var _nextRound = 0;

  @override
  Future<void> addQuery(String text) async => queries.add(text);

  @override
  Stream<ModelResponse> generateWithTools({
    required FutureOr<Map<String, dynamic>> Function(FunctionCallResponse call)
    onToolCall,
    required bool Function() isCancelled,
  }) async* {
    var index = _nextRound;
    while (index < rounds.length) {
      if (isCancelled()) {
        _nextRound = rounds.length;
        return;
      }
      var called = false;
      final round = rounds[index++];
      for (final step in round) {
        switch (step) {
          case _Text(:final token):
            yield TextResponse(token);
          case _Call(:final name, :final args):
            if (isCancelled()) {
              _nextRound = rounds.length;
              return;
            }
            called = true;
            toolResults.add(
              await onToolCall(
                FunctionCallResponse(name: name, args: Map.of(args)),
              ),
            );
          case _Gate(:final completer):
            await completer.future;
        }
      }
      if (!called) break;
    }
    _nextRound = index;
  }

  @override
  Future<void> stopGeneration() async => stopped = true;

  /// Thrown by `close` instead of closing, when set: a chat whose model
  /// was already taken away under it.
  Object? closeError;

  @override
  Future<void> close() async {
    if (closeError != null) throw closeError!;
    closed = true;
  }
}

class _Factory implements AgentChatFactory {
  _Factory(this.chats);

  /// One chat per `open`.
  final List<_Chat> chats;

  /// The active model's id; tests change it to switch models.
  String? key = 'gemma-4-e2b-it';

  /// Thrown by `open` instead of a chat when set.
  Object? error;
  var opens = 0;

  @override
  String? get modelKey => key;

  @override
  Future<AgentChat> open({
    required String systemInstruction,
    required List<Tool> tools,
    required int maxOutputTokens,
  }) async {
    opens++;
    if (error != null) throw error!;
    return chats[(opens - 1).clamp(0, chats.length - 1)];
  }
}

void main() {
  late _Host host;
  final sessions = <AgentSession>[];

  /// A session over a fresh factory whose model is scripted with
  /// [rounds].
  AgentSession sessionWith(
    List<List<Object>> rounds, {
    Duration commandTimeout = kAgentCommandTimeout,
  }) {
    final session = AgentSession(
      terminalHost: host,
      chatFactory: _Factory([_Chat(rounds)]),
      commandTimeout: commandTimeout,
    );
    sessions.add(session);
    return session;
  }

  /// Lets the turn run until it waits on something or ends.
  Future<void> settle() => pumpEventQueue();

  setUp(() => host = _Host());
  tearDown(() {
    for (final session in sessions) {
      session.dispose();
    }
    sessions.clear();
  });

  group('AgentSession.ask', () {
    test('streams the reply and leaves the pane untouched', () async {
      final session = sessionWith([
        [_Text('cargo '), _Text('stash')],
      ]);
      await session.ask('what does git stash do?');

      expect(session.reply, 'cargo stash');
      expect(session.busy, isFalse);
      expect(session.notice, isNull);
      expect(host.writes, isEmpty);
      expect(host.moves, isEmpty);
    });

    test('the question carries the working directory', () async {
      final chat = _Chat([
        [_Text('ok')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);
      host.cwd = '/home/me/proj';
      await session.ask('how big is this repo?');

      expect(
        chat.queries.single,
        'Working directory: /home/me/proj\n\nhow big is this repo?',
      );
    });

    test('with context, the last 80 rows go in, without the blank end',
        () async {
      final chat = _Chat([
        [_Text('ok')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);
      host.screen = ['first', for (var i = 1; i <= 100; i++) 'line $i', ''];

      await session.ask('summarise', attachContext: true);

      final query = chat.queries.single;
      expect(query, endsWith('summarise'));
      final context = query
          .split('The terminal shows:\n<context>\n')[1]
          .split('\n</context>')[0];
      final rows = context.split('\n');
      expect(rows, hasLength(80));
      expect(rows.first, 'line 21');
      expect(context, isNot(contains('line 20\n')));
    });

    test('a selection goes in instead of the screen', () async {
      final chat = _Chat([
        [_Text('ok')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);
      host.selection = '  cargo build --release  ';

      expect(session.hasSelection, isTrue);
      await session.ask('what does this do?', attachContext: true);

      final query = chat.queries.single;
      expect(query, contains('The user selected this in the terminal:'));
      expect(query, contains('cargo build --release'));
      expect(query, isNot(contains('running 3 tests')));
    });

    test('without context the screen is not read into the question',
        () async {
      final chat = _Chat([
        [_Text('ok')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);
      await session.ask('hello');

      expect(chat.queries.single, isNot(contains('<context>')));
    });

    test('an empty question and a second question while busy do nothing',
        () async {
      final gate = _Gate();
      final chat = _Chat([
        [_Text('one'), gate],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);

      await session.ask('   ');
      expect(chat.queries, isEmpty);

      final turn = session.ask('first');
      await settle();
      await session.ask('second');
      expect(chat.queries, ['Working directory: /repo\n\nfirst']);

      gate.completer.complete();
      await turn;
    });
  });

  group('AgentSession run_command', () {
    test('runs the moment the model proposes it, and says so while it runs',
        () async {
      final session = sessionWith([
        [_Call(kAgentRunCommandToolName, {'command': 'cargo test'})],
        [_Text('all passed')],
      ]);

      final turn = session.ask('run the tests');
      await settle();

      // No key was pressed and the line is already in the pane. The
      // dock learns what is running from the session.
      expect(host.writes, ['cargo test']);
      expect(session.runningCommand, 'cargo test');
      expect(session.phase, AgentPhase.answering);

      host.reportEnd(exitCode: 0);
      await turn;

      expect(session.runningCommand, isNull);
      expect(session.reply, 'all passed');
    });

    test('the dock hears of the command before the pane does', () async {
      final noting = _NotingHost();
      host = noting;
      final session = sessionWith([
        [_Call(kAgentRunCommandToolName, {'command': 'make'})],
        [_Text('built')],
      ]);
      noting.session = session;

      final turn = session.ask('build');
      await settle();

      // Read at the moment the line went out: the row never lags behind
      // what the pane is already doing.
      expect(noting.runningAtWrite, 'make');

      host.reportEnd(exitCode: 0);
      await turn;
    });

    test('Esc while a command runs ends the turn without waiting', () async {
      final chat = _Chat([
        [_Call(kAgentRunCommandToolName, {'command': 'sleep 1000'})],
        [_Text('this text must never appear')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
        commandTimeout: const Duration(minutes: 5),
      );
      sessions.add(session);

      final turn = session.ask('sleep');
      await settle();
      expect(host.writes, ['sleep 1000']);

      await session.stop();
      // Ends now rather than after the timeout.
      await turn;

      expect(session.busy, isFalse);
      expect(session.runningCommand, isNull);
      expect(session.reply, isEmpty);
      expect(chat.toolResults.single['status'], 'ran');

      // The command's own report, arriving late, changes nothing.
      host.reportEnd(exitCode: 0);
      expect(session.busy, isFalse);
    });

    test('the model is told the exit code and the running time', () async {
      final chat = _Chat([
        [_Call(kAgentRunCommandToolName, {'command': 'ls'})],
        [_Text('listed')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);

      final turn = session.ask('list the files');
      await settle();
      host.reportEnd(exitCode: 1, duration: const Duration(milliseconds: 2500));
      await turn;

      expect(chat.toolResults.single, {
        'status': 'ran',
        'exitCode': 1,
        'durationSeconds': 2,
      });
    });

    test('a command with no end report comes back as still running',
        () async {
      final chat = _Chat([
        [_Call(kAgentRunCommandToolName, {'command': 'sleep 1000'})],
        [_Text('it is running')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
        commandTimeout: const Duration(milliseconds: 30),
      );
      sessions.add(session);

      final turn = session.ask('sleep');
      await turn;

      expect(host.writes, ['sleep 1000']);
      final result = chat.toolResults.single;
      expect(result['status'], 'ran');
      expect(result['note'], startsWith('The shell did not report'));
      expect(result['note'], contains('Read the screen'));
    });

    test('a report from another pane does not end the command', () async {
      final chat = _Chat([
        [_Call(kAgentRunCommandToolName, {'command': 'sleep 1000'})],
        [_Text('still going')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
        commandTimeout: const Duration(milliseconds: 60),
      );
      sessions.add(session);

      final turn = session.ask('sleep');
      await settle();
      host._sink!('pane-9', const AgentCommandResult(exitCode: 0));
      await turn;

      // The other pane's report did not count; the timeout did.
      expect(chat.toolResults.single['note'], isNotNull);
    });

    test('is refused over a full-screen program', () async {
      final chat = _Chat([
        [_Call(kAgentRunCommandToolName, {'command': 'ls'})],
        [_Text('cannot')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);
      host.altScreen = true;

      await session.ask('list');

      expect(session.runningCommand, isNull);
      expect(host.writes, isEmpty);
      expect(chat.toolResults.single['status'], 'refused');
      expect(session.reply, 'cannot');
    });

    test('is refused for more than one line', () async {
      final chat = _Chat([
        [_Call(kAgentRunCommandToolName, {'command': 'echo a\necho b'})],
        [_Text('no')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);

      await session.ask('two lines');

      expect(host.writes, isEmpty);
      expect(chat.toolResults.single['status'], 'refused');
    });

    test('is refused when the command is missing', () async {
      final chat = _Chat([
        [_Call(kAgentRunCommandToolName)],
        [_Text('no')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);

      await session.ask('anything');

      expect(host.writes, isEmpty);
      expect(chat.toolResults.single['status'], 'refused');
    });
  });

  group('AgentSession other tools', () {
    test('read_terminal_buffer returns the screen and writes nothing',
        () async {
      final chat = _Chat([
        [_Call(kAgentReadScreenToolName)],
        [_Text('a test run')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);

      final turn = session.ask('what is on screen?', attachContext: false);
      await turn;

      expect(session.runningCommand, isNull);
      expect(
        chat.toolResults.single['screen'],
        r'$ cargo test' '\nrunning 3 tests\nok\n\n',
      );
    });

    test('focus_pane moves the focus at once', () async {
      final session = sessionWith([
        [_Call(kAgentFocusPaneToolName, {'direction': 'left'})],
        [_Text('moved')],
      ]);

      await session.ask('the other pane');

      expect(host.moves, [AgentPaneDirection.left]);
      expect(session.runningCommand, isNull);
      expect(session.reply, 'moved');
    });

    test('focus_pane with an unknown direction is an error, not a move',
        () async {
      final chat = _Chat([
        [_Call(kAgentFocusPaneToolName, {'direction': 'sideways'})],
        [_Text('no')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);

      await session.ask('go sideways');

      expect(host.moves, isEmpty);
      expect(chat.toolResults.single['error'], contains('sideways'));
    });

    test('a tool the session does not know is an error the model reads',
        () async {
      final chat = _Chat([
        [_Call('delete_files')],
        [_Text('cannot')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);

      await session.ask('delete');

      expect(chat.toolResults.single['error'], contains('delete_files'));
    });
  });

  group('AgentSession stop and dismiss', () {
    test('Esc while the model writes stops the reply where it stands',
        () async {
      final gate = _Gate();
      final chat = _Chat([
        [_Text('partial'), gate, _Text(' and more')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);

      final turn = session.ask('go on');
      await settle();
      expect(session.reply, 'partial');

      await session.stop();
      expect(chat.stopped, isTrue);

      gate.completer.complete();
      await turn;

      expect(session.reply, 'partial');
      expect(session.busy, isFalse);
      expect(session.notice, isNull);
    });

    test('dismiss clears the reply and the notice', () async {
      final session = sessionWith([
        [_Text('a reply')],
      ]);
      await session.ask('hello');
      expect(session.reply, 'a reply');

      await session.dismiss();

      expect(session.reply, isEmpty);
      expect(session.notice, isNull);
    });

    test('stop with nothing running does nothing', () async {
      final chat = _Chat([
        [_Text('ok')],
      ]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: _Factory([chat]),
      );
      sessions.add(session);

      await session.stop();

      expect(chat.stopped, isFalse);
    });
  });

  group('AgentSession conversation', () {
    test('one chat serves every question, so the history carries over',
        () async {
      final chat = _Chat([
        [_Text('first')],
        [_Text('second')],
      ]);
      final factory = _Factory([chat]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: factory,
      );
      sessions.add(session);

      await session.ask('one');
      await session.ask('two');

      expect(factory.opens, 1);
      expect(chat.queries, hasLength(2));
      expect(session.reply, 'second');
    });

    test('/new closes the chat; the next question opens another', () async {
      final first = _Chat([
        [_Text('from the first')],
      ]);
      final second = _Chat([
        [_Text('from the second')],
      ]);
      final factory = _Factory([first, second]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: factory,
      );
      sessions.add(session);
      await session.ask('one');
      expect(session.reply, 'from the first');

      await session.ask('/new');

      expect(first.closed, isTrue);
      expect(session.reply, isEmpty);

      await session.ask('two');
      expect(factory.opens, 2);
      expect(second.queries, hasLength(1));
      expect(session.reply, 'from the second');
    });

    test('a different active model starts a new conversation', () async {
      final first = _Chat([
        [_Text('e2b')],
      ]);
      final second = _Chat([
        [_Text('e4b')],
      ]);
      final factory = _Factory([first, second]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: factory,
      );
      sessions.add(session);
      await session.ask('one');

      factory.key = 'gemma-4-e4b-it';
      await session.ask('two');

      expect(first.closed, isTrue);
      expect(factory.opens, 2);
      expect(second.queries, hasLength(1));
      expect(session.reply, 'e4b');
    });

    test('a chat that no longer closes is still replaced', () async {
      // Another workspace switched the model first. That rebuilds the
      // one model every chat sits on, and the chats on the old one are
      // closed under their sessions.
      final first = _Chat([
        [_Text('e2b')],
      ])..closeError = StateError('The session was closed.');
      final second = _Chat([
        [_Text('e4b')],
      ]);
      final factory = _Factory([first, second]);
      final session = AgentSession(terminalHost: host, chatFactory: factory);
      sessions.add(session);
      await session.ask('one');

      factory.key = 'gemma-4-e4b-it';
      await session.ask('two');

      expect(session.notice, isNull);
      expect(factory.opens, 2);
      expect(second.queries, hasLength(1));
      expect(session.reply, 'e4b');
    });

    test('two sessions on one model keep their own history and panes',
        () async {
      // One session per workspace: each opens its own chat on the same
      // model, and a command only goes to the panes it was made for.
      final other = _Host();
      final here = _Chat([
        [_Call(kAgentRunCommandToolName, {'command': 'ls'})],
        [_Text('listed')],
      ]);
      final there = _Chat([
        [_Text('elsewhere')],
      ]);
      final factory = _Factory([here, there]);
      final mine = AgentSession(terminalHost: host, chatFactory: factory);
      final theirs = AgentSession(terminalHost: other, chatFactory: factory);
      sessions.addAll([mine, theirs]);

      final turn = mine.ask('list');
      await theirs.ask('what is here?');
      await settle();

      expect(host.writes, ['ls']);
      expect(other.writes, isEmpty);
      expect(here.queries, hasLength(1));
      expect(there.queries, hasLength(1));
      expect(theirs.reply, 'elsewhere');

      host.reportEnd(exitCode: 0);
      await turn;
      expect(mine.reply, 'listed');
    });

    test('close ends the conversation', () async {
      final chat = _Chat([
        [_Text('a reply')],
      ]);
      final factory = _Factory([chat]);
      final session = AgentSession(
        terminalHost: host,
        chatFactory: factory,
      );
      sessions.add(session);
      await session.ask('one');

      await session.close();

      expect(chat.closed, isTrue);
      expect(session.reply, isEmpty);
    });
  });

  group('AgentSession failures', () {
    test('no model: says so and stays idle', () async {
      final factory = _Factory([_Chat([])])
        ..error = const AgentNoModelException();
      final session = AgentSession(
        terminalHost: host,
        chatFactory: factory,
      );
      sessions.add(session);

      await session.ask('hello');

      expect(session.busy, isFalse);
      expect(session.notice, contains('No model is installed'));
      expect(session.contextFull, isFalse);
    });

    test('a full conversation: says so and asks for /new', () async {
      final factory = _Factory([_Chat([])])
        ..error = const ContextLimitException('too long');
      final session = AgentSession(
        terminalHost: host,
        chatFactory: factory,
      );
      sessions.add(session);

      await session.ask('hello');

      expect(session.busy, isFalse);
      expect(session.contextFull, isTrue);
      expect(session.notice, contains('/new'));
    });

    test('any other failure is shown, and the next question goes on',
        () async {
      final chat = _Chat([
        [_Text('fine')],
      ]);
      final factory = _Factory([chat])
        ..error = StateError('engine down');
      final session = AgentSession(
        terminalHost: host,
        chatFactory: factory,
      );
      sessions.add(session);

      await session.ask('one');
      expect(session.notice, contains('engine down'));

      factory.error = null;
      await session.ask('two');
      expect(session.notice, isNull);
      expect(session.reply, 'fine');
    });

    test('a model that writes nothing is reported', () async {
      final session = sessionWith([
        <Object>[],
      ]);

      await session.ask('hello');

      expect(session.reply, isEmpty);
      expect(session.notice, 'The model wrote nothing.');
    });
  });
}
