// Tests for the agent's dock (`lib/ui/agent/agent_dock.dart`): the keys
// it owns, the space it takes, how it resizes and how its reply reads,
// over a real `AgentSession` with a scripted chat and a fake pane.
// Enter, Esc and Tab are read on the field's own focus node, so they are
// sent as the platform would send them.

import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart'
    show kDoubleTapMinTime, kDoubleTapTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart'
    show CancelToken, FunctionCallResponse, ModelResponse, TextResponse, Tool;
import 'package:flutter_test/flutter_test.dart';
import 'package:octodo/src/agent/agent_models.dart';
import 'package:octodo/src/agent/agent_session.dart';
import 'package:octodo/src/agent/agent_tools.dart';
import 'package:octodo/src/agent/model_manager.dart';
import 'package:octodo/src/agent/terminal_bridge.dart';
import 'package:octodo/src/theme/app_theme.dart';
import 'package:octodo/src/theme/palettes.dart';
import 'package:octodo/ui/agent/agent_dock.dart';

/// How tall the workspace is that every dock in these tests sits in.
const kWorkspaceHeight = 800.0;

/// The reply area's height in it before the divider is dragged.
final kReplyHeight = AgentDock.defaultReplyHeight(kWorkspaceHeight);

/// The gap the dock leaves above the reply area and the palette bar.
const kDockGap = 6.0;

final _mocha = AppPalettes.byId('catppuccin-mocha');

class _Host implements AgentTerminalHost {
  String? selection;

  final writes = <String>[];

  /// The scheduler phase each read of the selection came in. Asking
  /// the terminal which view is focused looks through its element
  /// tree, which Flutter does not allow while widgets are being built
  /// or laid out.
  final selectionReads = <SchedulerPhase>[];

  void Function(String surfaceId, AgentCommandResult result)? _sink;

  @override
  List<String>? visibleScreenLines() => [r'$ cargo test', 'ok'];

  @override
  String? selectionText() {
    selectionReads.add(SchedulerBinding.instance.schedulerPhase);
    return selection;
  }

  @override
  String? get focusedCwd => '/repo';

  @override
  bool inAltScreen() => false;

  @override
  String? get focusedSurfaceId => 'pane-1';

  @override
  void writeLine(String line) => writes.add(line);

  @override
  bool focusPane(AgentPaneDirection direction) => true;

  @override
  void watchCommandFinished(
    void Function(String surfaceId, AgentCommandResult result) sink,
  ) => _sink = sink;
}

class _Text {
  const _Text(this.token);
  final String token;
}

class _Call {
  const _Call(this.name, this.args);
  final String name;
  final Map<String, dynamic> args;
}

class _Gate {
  final completer = Completer<void>();
}

/// A scripted chat: one question takes rounds until one makes no call.
class _Chat implements AgentChat {
  _Chat(this.rounds);

  final List<List<Object>> rounds;
  final queries = <String>[];
  var stopped = false;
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
            called = true;
            await onToolCall(
              FunctionCallResponse(name: name, args: Map.of(args)),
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

  @override
  Future<void> close() async {}
}

class _Factory implements AgentChatFactory {
  _Factory(this.chat);

  final _Chat chat;

  @override
  String? get modelKey => 'gemma-4-e2b-it';

  @override
  Future<AgentChat> open({
    required String systemInstruction,
    required List<Tool> tools,
    required int maxOutputTokens,
  }) async => chat;
}

/// The smallest [AgentModelStore] the manager needs to list and
/// activate models.
class _Store implements AgentModelStore {
  final installed = <String>{};
  String? active;

  @override
  Future<Set<String>> installedFileNames() async => installed;

  @override
  String? activeFileName() => active;

  @override
  Future<void> download(
    AgentModel model, {
    required Uri site,
    required void Function(int percent) onProgress,
    CancelToken? cancelToken,
  }) => throw UnsupportedError('no downloads in this test');

  @override
  Future<void> registerFile(AgentModel model, String path) async {
    active = model.fileName;
  }

  @override
  Future<String> filePath(String fileName) async => '/models/$fileName';

  @override
  Future<void> uninstall(String fileName) async {}
}

/// The divider's hit area: the one six-pixel-high box that holds the
/// line, as the gap before a command row does not.
final _divider = find.byWidgetPredicate(
  (w) => w is SizedBox && w.height == kAgentDividerHitSize && w.child is Center,
);

/// The reply area: the one container with the reply's own padding.
final _replyPane = find.byWidgetPredicate(
  (w) => w is Container && w.padding == const EdgeInsets.fromLTRB(12, 6, 8, 4),
);

/// The palette's buttons are icons, and their words are in their
/// tooltips: send, stop, and the one that ends a turn whose command is
/// running.
final _send = find.byTooltip('Send (Enter)');
final _stop = find.byTooltip('Stop (Esc)');
final _rowStop = find.byTooltip('Stop the turn (Esc)');

/// The attachment button: a paperclip while the pane's screen goes in,
/// quotation marks while its selection does.
final _screenAttached = find.byIcon(Icons.attach_file);
final _selectionAttached = find.byIcon(Icons.format_quote);

void main() {
  late _Host host;
  final sessions = <AgentSession>[];

  setUp(() => host = _Host());
  tearDown(() {
    for (final session in sessions) {
      session.dispose();
    }
    sessions.clear();
  });

  ({AgentSession session, _Chat chat}) make(List<List<Object>> rounds) {
    final chat = _Chat(rounds);
    final session = AgentSession(
      terminalHost: host,
      chatFactory: _Factory(chat),
    );
    sessions.add(session);
    return (session: session, chat: chat);
  }

  Widget wrap(
    AgentSession session, {
    bool open = true,
    VoidCallback? onClose,
    ModelManager? models,
    String? engineNotice,
    bool copyOnSelect = true,
  }) {
    return MaterialApp(
      theme: buildAppTheme(palette: _mocha),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: AgentDock(
            session: session,
            open: open,
            onClose: onClose ?? () {},
            models: models,
            engineNotice: engineNotice,
            workspaceHeight: kWorkspaceHeight,
            copyOnSelect: copyOnSelect,
          ),
        ),
      ),
    );
  }

  /// Records what the test puts on the clipboard. The test binding has
  /// no clipboard of its own: the platform channel is answered here.
  List<String> recordClipboard(WidgetTester tester) {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add(
            (call.arguments as Map<Object?, Object?>)['text'] as String,
          );
        }
        return null;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
    });
    return copied;
  }

  /// Runs [body] by the desktop's rules. The test binding takes itself
  /// for a phone unless told otherwise, and a phone selects on tap-up,
  /// where a desktop selects as the mouse drags.
  Future<void> asDesktop(Future<void> Function() body) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      await body();
    } finally {
      // Before the test ends: it checks that no debug variable is left
      // changed.
      debugDefaultTargetPlatformOverride = null;
    }
  }

  /// The palette bar's border, which says whether it has the keyboard.
  Border paletteBarBorder(WidgetTester tester) {
    final bar = find.ancestor(
      of: find.byType(TextField),
      matching: find.byWidgetPredicate(
        (w) =>
            w is Container &&
            w.margin == const EdgeInsets.only(top: kDockGap) &&
            w.decoration is BoxDecoration,
      ),
    );
    return (tester.widget<Container>(bar.first).decoration as BoxDecoration)
        .border
        as Border;
  }

  /// The dock's whole height, divider to palette bar.
  double dockHeight(WidgetTester tester) =>
      tester.getSize(find.byType(AgentDock)).height;

  /// The reply area's own height, which is the same however tall the
  /// dock is allowed to be. The box of the container that holds it
  /// includes the gap above it.
  double replyHeight(WidgetTester tester) =>
      tester.getSize(_replyPane).height - kDockGap;

  /// Drags the divider [dy] pixels, the way a pointer does: the first
  /// few pixels of a drag are the gesture's slop and move nothing, so
  /// the drag starts with them and then travels exactly [dy].
  Future<void> dragDivider(WidgetTester tester, double dy) async {
    final gesture = await tester.startGesture(tester.getCenter(_divider));
    await gesture.moveBy(Offset(0, dy.sign * kDragSlopDefault));
    await tester.pump();
    await gesture.moveBy(Offset(0, dy));
    await gesture.up();
    // The divider also takes a double-tap, and every tap on it starts a
    // countdown that has to run out before a test ends.
    await tester.pump(kDoubleTapMinTime);
  }

  /// The divider's line, as painted.
  Color dividerLine(WidgetTester tester) =>
      tester
          .widget<Container>(
            find.descendant(of: _divider, matching: find.byType(Container)),
          )
          .color!;

  /// Puts the keyboard in the palette.
  Future<void> focusField(WidgetTester tester) async {
    await tester.tap(find.byType(TextField));
    await tester.pump();
  }

  /// Lets the session's turn run until it waits or ends, then draws
  /// what it changed.
  Future<void> settle(WidgetTester tester) async {
    await tester.idle();
    await tester.pump();
  }

  testWidgets('shows nothing while closed', (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await made.session.ask('hello');

    await tester.pumpWidget(wrap(made.session, open: false));

    expect(find.byType(TextField), findsNothing);
    expect(find.textContaining('a reply', findRichText: true), findsNothing);
    expect(dockHeight(tester), 0);
  });

  testWidgets('Enter sends the question and clears the field', (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);
    await tester.enterText(find.byType(TextField), 'what is this?');
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await settle(tester);

    expect(made.chat.queries.single, endsWith('what is this?'));
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, isEmpty);
    expect(find.textContaining('a reply', findRichText: true), findsOneWidget);
  });

  testWidgets('the buttons are icons, and their words are tooltips',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();

    // No button carries a word: each says what it does in its tooltip,
    // and does it.
    expect(find.byType(TextButton), findsNothing);
    expect(_send, findsOneWidget);

    await tester.enterText(find.byType(TextField), 'what is this?');
    await tester.tap(_send);
    await settle(tester);

    expect(made.chat.queries.single, endsWith('what is this?'));
  });

  testWidgets('the attachment button takes the pane off again',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_screenAttached, findsOneWidget);

    await tester.tap(_screenAttached);
    await tester.pump();

    expect(_screenAttached, findsNothing);
  });

  testWidgets('letting go of a selection in the reply copies it',
      (tester) async {
    // The app runs on the desktop, which selects as the mouse drags.
    await asDesktop(() async {
      final made = make([
        [_Text('a reply to copy')],
      ]);
      await made.session.ask('hello');
      await tester.pumpWidget(wrap(made.session));
      await tester.pump();
      final copied = recordClipboard(tester);

      // A mouse drag over the reply. Selecting copies nothing while the
      // button is held, as in a terminal...
      final reply = find.byType(SelectableText);
      String selected() => tester
          .widget<EditableText>(
            find.descendant(of: reply, matching: find.byType(EditableText)),
          )
          .controller
          .selection
          .textInside('a reply to copy');

      final mouse = await tester.startGesture(
        tester.getTopLeft(reply) + const Offset(2, 4),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveBy(const Offset(90, 0));
      await tester.pump();
      expect(selected(), isNotEmpty);
      expect(copied, isEmpty);

      // ...and copies the selection when the mouse is let go.
      await mouse.up();
      await tester.pump();
      expect(copied, [selected()]);

      // A click that selects nothing copies nothing.
      final click = await tester.startGesture(
        tester.getTopLeft(reply) + const Offset(2, 4),
        kind: PointerDeviceKind.mouse,
      );
      await click.up();
      await tester.pump();
      expect(copied, hasLength(1));
    });
  });

  testWidgets('with copy on select off, Ctrl+C still copies the selection',
      (tester) async {
    await asDesktop(() async {
      final made = make([
        [_Text('a reply to copy')],
      ]);
      await made.session.ask('hello');
      await tester.pumpWidget(wrap(made.session, copyOnSelect: false));
      await tester.pump();
      final copied = recordClipboard(tester);

      // The same drag copies nothing by itself...
      final reply = find.byType(SelectableText);
      final mouse = await tester.startGesture(
        tester.getTopLeft(reply) + const Offset(2, 4),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveBy(const Offset(90, 0));
      await mouse.up();
      await tester.pump();
      final selected = tester
          .widget<EditableText>(
            find.descendant(of: reply, matching: find.byType(EditableText)),
          )
          .controller
          .selection
          .textInside('a reply to copy');
      expect(selected, isNotEmpty);
      expect(copied, isEmpty);

      // ...and Ctrl+C copies it: selecting moves the keyboard to the
      // reply, where the framework's own copy finds the selection.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(copied, [selected]);
    });
  });

  testWidgets('Tab attaches the pane, and the question carries it',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);
    expect(_screenAttached, findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_screenAttached, findsOneWidget);

    await tester.enterText(find.byType(TextField), 'summarise');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await settle(tester);

    expect(made.chat.queries.single, contains('<context>'));
    expect(made.chat.queries.single, contains(r'cargo test'));
    expect(_screenAttached, findsNothing);
  });

  testWidgets('Tab again takes the pane off', (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'hello');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await settle(tester);

    expect(_screenAttached, findsNothing);
    expect(made.chat.queries.single, isNot(contains('<context>')));
  });

  testWidgets('a held Tab does not flip the attachment back', (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_screenAttached, findsOneWidget);

    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_screenAttached, findsOneWidget);

    await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
  });

  testWidgets('a selection is attached as such', (tester) async {
    host.selection = 'cargo build';
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    expect(_selectionAttached, findsOneWidget);
  });

  testWidgets('Esc closes the palette when nothing runs', (tester) async {
    var closed = 0;
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session, onClose: () => closed++));
    await focusField(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();

    expect(closed, 1);
  });

  testWidgets('a command runs at once, and the row shows it running',
      (tester) async {
    final made = make([
      [_Call(kAgentRunCommandToolName, {'command': 'cargo test'})],
      [_Text('all passed')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);

    final turn = made.session.ask('run the tests');
    await settle(tester);

    // No key was pressed: the line is in the pane, and the row says so.
    expect(host.writes, ['cargo test']);
    expect(find.text(r'$ cargo test'), findsOneWidget);
    expect(find.text('running'), findsOneWidget);
    expect(_rowStop, findsOneWidget);

    // Enter does not start a second question while it runs.
    await tester.enterText(find.byType(TextField), 'again');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(made.chat.queries, hasLength(1));

    host._sink!('pane-1', const AgentCommandResult(exitCode: 0));
    await turn;
    await tester.pump();

    expect(find.text(r'$ cargo test'), findsNothing);
    expect(find.textContaining('all passed', findRichText: true),
        findsOneWidget);
  });

  testWidgets('the row\'s button ends the turn, not the command',
      (tester) async {
    final made = make([
      [_Call(kAgentRunCommandToolName, {'command': 'make'})],
      [_Text('this text must never appear')],
    ]);
    await tester.pumpWidget(wrap(made.session));

    final turn = made.session.ask('build');
    await settle(tester);
    expect(host.writes, ['make']);

    await tester.tap(_rowStop);
    await settle(tester);
    await turn;

    // The line already went out; only the wait for it was dropped.
    expect(host.writes, ['make']);
    expect(find.text(r'$ make'), findsNothing);
    expect(
      find.textContaining('never appear', findRichText: true),
      findsNothing,
    );
    expect(find.byType(TextField), findsOneWidget);
  });

  testWidgets('Esc while a command runs stops waiting for it', (tester) async {
    final made = make([
      [_Call(kAgentRunCommandToolName, {'command': 'sleep 1000'})],
      [_Text('this text must never appear')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);

    final turn = made.session.ask('sleep');
    await settle(tester);
    expect(host.writes, ['sleep 1000']);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await turn;

    // The palette stays open, and nothing of the turn's text shows.
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text(r'$ sleep 1000'), findsNothing);
    expect(
      find.textContaining('never appear', findRichText: true),
      findsNothing,
    );
  });

  testWidgets('Esc while the model writes stops the reply', (tester) async {
    final gate = _Gate();
    final made = make([
      [_Text('partial'), gate, _Text(' and more')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);

    final turn = made.session.ask('go on');
    await settle(tester);
    expect(find.textContaining('partial', findRichText: true), findsOneWidget);
    expect(_stop, findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await settle(tester);

    expect(made.chat.stopped, isTrue);
    expect(find.byType(TextField), findsOneWidget);

    gate.completer.complete();
    await turn;
    await tester.pump();

    expect(find.textContaining('partial', findRichText: true), findsOneWidget);
    expect(find.textContaining('and more', findRichText: true), findsNothing);
  });

  testWidgets('/new clears the reply', (tester) async {
    final made = make([
      [_Text('first answer')],
      [_Text('second answer')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);
    await tester.enterText(find.byType(TextField), 'one');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await settle(tester);
    expect(find.textContaining('first answer', findRichText: true),
        findsOneWidget);

    await tester.enterText(find.byType(TextField), '/new');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await settle(tester);

    expect(find.textContaining('first answer', findRichText: true),
        findsNothing);
    expect(made.chat.queries, hasLength(1));
  });

  testWidgets('with no active model, the palette lists the models to use',
      (tester) async {
    final modelStore = _Store()..installed.add('gemma-4-E4B-it.litertlm');
    final models = ModelManager(store: modelStore);
    await models.refresh();
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session, models: models));
    await tester.pump();

    expect(find.text('No model is active. Install one:'), findsOneWidget);
    expect(
      find.byIcon(Icons.download_outlined),
      findsNWidgets(AgentModel.all.length - 1),
    );
    // The icons look alike, so each names its model in the tooltip.
    final use = find.byTooltip(RegExp('^Use Gemma 4 E4B'));
    expect(use, findsOneWidget);

    await tester.tap(use);
    await tester.pumpAndSettle();

    expect(models.activeModel?.id, 'gemma-4-e4b-it');
    expect(find.text('No model is active. Install one:'), findsNothing);
    expect(find.byType(TextField), findsOneWidget);
  });

  testWidgets('an install that fails says why', (tester) async {
    final models = ModelManager(store: _Store());
    await models.refresh();
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session, models: models));
    await tester.pump();

    await tester.tap(find.byIcon(Icons.download_outlined).first);
    await tester.pumpAndSettle();

    expect(find.textContaining('no downloads in this test'), findsOneWidget);
  });

  testWidgets('the dock never outgrows a short workspace', (tester) async {
    final models = ModelManager(store: _Store());
    await models.refresh();
    final made = make([
      [_Text('a reply')],
    ]);
    const above = ValueKey('above');
    await tester.pumpWidget(MaterialApp(
      theme: buildAppTheme(palette: _mocha),
      home: Scaffold(
        body: SizedBox(
          height: 400,
          child: Column(
            children: [
              const Expanded(child: SizedBox(key: above)),
              AgentDock(
                session: made.session,
                open: true,
                onClose: () {},
                models: models,
                workspaceHeight: 400,
              ),
            ],
          ),
        ),
      ),
    ));
    await tester.pump();

    // The model list is there, under the reply area, and the dock stops
    // where the terminals' share of the workspace begins.
    expect(find.text('No model is active. Install one:'), findsOneWidget);
    expect(dockHeight(tester), AgentDock.maxDockHeight(400));
    expect(
      tester.getSize(find.byKey(above)).height,
      greaterThanOrEqualTo(kAgentMinTerminalHeight),
    );
    expect(tester.takeException(), isNull);

    // What does not fit is reached by scrolling under the divider.
    final barTop = tester.getTopLeft(find.byType(TextField)).dy;
    await tester.dragFrom(
      tester.getCenter(find.text('No model is active. Install one:')),
      const Offset(0, -40),
    );
    await tester.pump();
    expect(tester.getTopLeft(find.byType(TextField)).dy, lessThan(barTop));
  });

  testWidgets('a notice is shown in the reply area, as a warning',
      (tester) async {
    final made = make([
      <Object>[],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);
    await tester.enterText(find.byType(TextField), 'hello');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await settle(tester);

    final notice = tester.widget<SelectableText>(find.byType(SelectableText));
    expect(notice.data, 'The model wrote nothing.');
    expect(notice.style!.color, _mocha.accentYellow);
    expect(notice.style!.fontStyle, isNot(FontStyle.italic));
  });

  testWidgets('the reply is upright and in the dock\'s green',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await made.session.ask('hello');
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();

    final reply = tester.widget<SelectableText>(find.byType(SelectableText));
    expect(reply.style!.fontStyle, isNot(FontStyle.italic));
    expect(reply.style!.color, _mocha.accentGreen);
  });

  testWidgets('the dock keeps a tone of its own, apart from the chrome',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();

    // The strip under the line is the theme's green over its surface,
    // not the surface itself.
    final strip = tester.widget<Container>(
      find
          .descendant(
            of: find.byType(AgentDock),
            matching: find.byType(Container),
          )
          .first,
    );
    expect(strip.color, isNot(_mocha.surface1));
    expect(
      strip.color,
      Color.alphaBlend(
        _mocha.accentGreen.withValues(alpha: 0.10),
        _mocha.surface1,
      ),
    );

    // The palette's own colour is the same green.
    final icon = tester.widget<Icon>(
      find
          .descendant(
            of: find.byType(AgentDock),
            matching: find.byIcon(Icons.auto_awesome),
          ),
    );
    expect(icon.color, _mocha.accentGreen);
  });

  testWidgets('before anything is asked, the area says what it is for',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();

    expect(find.textContaining('replies show here'), findsOneWidget);

    await made.session.ask('hello');
    await settle(tester);

    expect(find.textContaining('replies show here'), findsNothing);
    expect(find.textContaining('a reply', findRichText: true), findsOneWidget);
  });

  testWidgets('while the engine cannot be used, the area says that instead',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(
      wrap(
        made.session,
        engineNotice: 'Downloading the on-device AI engine: 40 %',
      ),
    );
    await tester.pump();

    expect(
      find.textContaining('Downloading the on-device AI engine: 40 %'),
      findsOneWidget,
    );
    expect(find.textContaining('replies show here'), findsNothing);

    // A reply is still shown over it.
    await made.session.ask('hello');
    await settle(tester);
    expect(find.textContaining('a reply', findRichText: true), findsOneWidget);
  });

  testWidgets('the reply area is as tall as the default, whatever is in it',
      (tester) async {
    final short = make([
      [_Text('ok')],
    ]);
    await short.session.ask('one');
    await tester.pumpWidget(wrap(short.session));
    await tester.pump();
    final withReply = dockHeight(tester);

    final long = make([
      [_Text('line\n' * 120)],
    ]);
    await long.session.ask('one');
    await tester.pumpWidget(wrap(long.session));
    await tester.pump();
    expect(dockHeight(tester), withReply);

    // The reply gone makes no difference either: the area is the
    // dock's, not the reply's.
    await long.session.newConversation();
    await tester.pump();
    expect(dockHeight(tester), withReply);
  });

  testWidgets('a command\'s row sits inside the reply area', (tester) async {
    final made = make([
      [_Call(kAgentRunCommandToolName, {'command': 'cargo test'})],
      [_Text('all passed')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();
    final before = dockHeight(tester);

    final turn = made.session.ask('run the tests');
    await settle(tester);

    expect(find.text(r'$ cargo test'), findsOneWidget);
    // No taller: the row took the reply's room, not the terminals'.
    expect(dockHeight(tester), before);

    host._sink!('pane-1', const AgentCommandResult(exitCode: 0));
    await turn;
    await tester.pump();
    expect(dockHeight(tester), before);
  });

  testWidgets('the row fits the reply area at its shortest', (tester) async {
    final made = make([
      [_Call(kAgentRunCommandToolName, {'command': 'cargo test'})],
      [_Text('all passed')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();

    // Down, far past the bottom: the area is as short as it gets.
    await dragDivider(tester, 2000);
    expect(replyHeight(tester), kAgentReplyMinHeight);

    final turn = made.session.ask('run the tests');
    await settle(tester);

    // The row is there and the area is as short as before: a command
    // never pushes the terminals up, and nothing overflows.
    expect(find.text(r'$ cargo test'), findsOneWidget);
    expect(replyHeight(tester), kAgentReplyMinHeight);
    expect(tester.takeException(), isNull);

    host._sink!('pane-1', const AgentCommandResult(exitCode: 0));
    await turn;
    await tester.pump();
  });

  testWidgets('the pane is never asked anything while the dock builds',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);

    // Tab is a key press, so the pane may be asked what the attachment
    // button shows.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_screenAttached, findsOneWidget);
    expect(host.selectionReads, isNotEmpty);

    // A rebuild, such as the reply arriving, must not ask: the terminal
    // answers by looking through its element tree, which is not allowed
    // while widgets are being built or laid out.
    host.selectionReads.clear();
    await made.session.ask('hello');
    await settle(tester);
    await tester.pump();
    expect(
      host.selectionReads.where(
        (phase) => phase == SchedulerPhase.persistentCallbacks,
      ),
      isEmpty,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the button shows what the pane had when it was attached',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await focusField(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(_screenAttached, findsOneWidget);

    // The user selects text in the pane; the button shows what the pane
    // had when it was attached, so it stays as it is. The question
    // itself reads the pane again when it is sent.
    host.selection = 'cargo build';
    await tester.pump();
    await tester.pump();
    expect(_screenAttached, findsOneWidget);
  });

  testWidgets('dragging the divider moves the boundary', (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();
    final initial = dockHeight(tester);

    // Up: the reply area grows by exactly what the line moved.
    await dragDivider(tester, -60);
    expect(dockHeight(tester), initial + 60);

    // Down: it gives the room back to the terminals.
    await dragDivider(tester, 100);
    expect(dockHeight(tester), initial - 40);
  });

  testWidgets('the divider neither starves the terminals nor the reply',
      (tester) async {
    // Tall enough for the dock at its tallest, so what is measured is
    // the dock's own cap and not the window's.
    await tester.binding.setSurfaceSize(const Size(800, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();
    expect(replyHeight(tester), kReplyHeight);
    // What the dock needs around the reply area: the divider, the gaps
    // and the palette bar.
    final chrome = dockHeight(tester) - kReplyHeight;

    await dragDivider(tester, -2000);

    // Up, far past the top: the reply area stops short of the dock's cap
    // by that much, so the palette bar is still in view...
    expect(replyHeight(tester), AgentDock.maxReplyHeight(kWorkspaceHeight));
    expect(
      AgentDock.maxReplyHeight(kWorkspaceHeight) + chrome,
      lessThanOrEqualTo(AgentDock.maxDockHeight(kWorkspaceHeight)),
    );
    expect(
      tester.getRect(find.byType(TextField)).bottom,
      lessThanOrEqualTo(tester.getRect(find.byType(AgentDock)).bottom),
    );
    // ...and the dock stops where the terminals' share begins.
    final tallest = dockHeight(tester);
    expect(
      tallest,
      lessThanOrEqualTo(AgentDock.maxDockHeight(kWorkspaceHeight)),
    );
    expect(
      kWorkspaceHeight - tallest,
      greaterThanOrEqualTo(kAgentMinTerminalHeight),
    );

    // Down, far past the bottom: a line of reply still reads.
    await dragDivider(tester, 2000);
    expect(replyHeight(tester), kAgentReplyMinHeight);
  });

  testWidgets('a double-click on the divider puts the boundary back',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();
    final initial = dockHeight(tester);

    await dragDivider(tester, -90);
    expect(dockHeight(tester), initial + 90);

    await tester.tap(_divider);
    await tester.pump(kDoubleTapMinTime);
    await tester.tap(_divider);
    await tester.pump(kDoubleTapTimeout);

    expect(dockHeight(tester), initial);
  });

  testWidgets('the dragged height survives closing and reopening the dock',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();
    final initial = dockHeight(tester);
    await dragDivider(tester, -70);

    await tester.pumpWidget(wrap(made.session, open: false));
    expect(dockHeight(tester), 0);
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();

    expect(dockHeight(tester), initial + 70);
  });

  testWidgets('the divider says it can be dragged', (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();

    final cursor = find.descendant(
      of: find.byType(AgentDock),
      matching: find.byWidgetPredicate(
        (w) => w is MouseRegion && w.cursor == SystemMouseCursors.resizeRow,
      ),
    );
    expect(cursor, findsOneWidget);

    // The line is quiet until the pointer is on it.
    expect(dividerLine(tester), isNot(_mocha.accentGreen));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(_divider));
    await tester.pump();
    expect(dividerLine(tester), _mocha.accentGreen);
    await mouse.moveTo(tester.getCenter(find.byType(TextField)));
    await tester.pump();
    expect(dividerLine(tester), isNot(_mocha.accentGreen));
    await mouse.removePointer();
  });

  testWidgets('the dock takes its own space under what is above it',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    const above = ValueKey('above');
    Future<void> show({required bool open}) async {
      await tester.pumpWidget(MaterialApp(
        theme: buildAppTheme(palette: _mocha),
        home: Scaffold(
          body: Column(
            children: [
              const Expanded(child: SizedBox(key: above)),
              AgentDock(
                session: made.session,
                open: open,
                onClose: () {},
                workspaceHeight: kWorkspaceHeight,
              ),
            ],
          ),
        ),
      ));
      await tester.pump();
    }

    await show(open: false);
    final full = tester.getSize(find.byKey(above)).height;
    expect(dockHeight(tester), 0);

    await show(open: true);
    await made.session.ask('hello');
    await settle(tester);

    // Laid out after the area above, not over it: its top edge is that
    // area's bottom edge, and it reaches the bottom of the window.
    final dock = tester.getRect(find.byType(AgentDock));
    expect(dock.top, tester.getRect(find.byKey(above)).bottom);
    expect(dock.bottom, full);
    expect(full - tester.getSize(find.byKey(above)).height, dock.height);

    // And dragging the divider moves that boundary, not the palette.
    await dragDivider(tester, -50);
    expect(tester.getSize(find.byKey(above)).height, full - dock.height - 50);
  });

  testWidgets('the shell can hand the palette its keyboard back',
      (tester) async {
    final made = make([
      [_Text('a reply')],
    ]);
    final key = GlobalKey<AgentDockState>();
    final elsewhere = FocusNode();
    addTearDown(elsewhere.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: buildAppTheme(palette: _mocha),
      home: Scaffold(
        body: Column(
          children: [
            Focus(focusNode: elsewhere, child: const Text('elsewhere')),
            AgentDock(
              key: key,
              session: made.session,
              open: true,
              onClose: () {},
              workspaceHeight: kWorkspaceHeight,
            ),
          ],
        ),
      ),
    ));
    // Opened: the palette takes the keyboard after the first frame,
    // and the bar says so.
    await tester.pump();
    await tester.pump();
    expect(key.currentState!.hasKeyboard, isTrue);
    expect(paletteBarBorder(tester).top.color, _mocha.accentGreen);

    elsewhere.requestFocus();
    await tester.pump();
    expect(key.currentState!.hasKeyboard, isFalse);
    expect(paletteBarBorder(tester).top.color, isNot(_mocha.accentGreen));

    key.currentState!.takeKeyboard();
    await tester.pump();
    expect(key.currentState!.hasKeyboard, isTrue);
    expect(paletteBarBorder(tester).top.color, _mocha.accentGreen);
  });

  testWidgets('the busy dots animate only while the agent works',
      (tester) async {
    final gate = _Gate();
    final made = make([
      [gate, _Text('late')],
    ]);
    await tester.pumpWidget(wrap(made.session));
    await tester.pump();
    // Let what opening the palette started (its field taking the
    // keyboard) finish, so that what is left ticking is the dock's own.
    await tester.pump(const Duration(milliseconds: 500));
    final idle = tester.binding.transientCallbackCount;

    final turn = made.session.ask('go on');
    await settle(tester);

    // At work: the dots tick, and the status line is upright.
    expect(tester.binding.transientCallbackCount, greaterThan(idle));
    expect(
      tester.widget<Text>(find.text('Working')).style!.fontStyle,
      isNot(FontStyle.italic),
    );

    gate.completer.complete();
    await turn;
    await tester.pump();

    // Idle again: nothing keeps the app redrawing.
    expect(tester.binding.transientCallbackCount, idle);
  });

  test('the reply area\'s default follows the workspace\'s height', () {
    expect(AgentDock.defaultReplyHeight(800), 200);
    // A quarter, but never so little that a line stops reading...
    expect(AgentDock.defaultReplyHeight(100), kAgentReplyMinHeight);
    // ... nor, by default, so much that a tall window stops being
    // mostly terminal.
    expect(AgentDock.defaultReplyHeight(3000), kAgentReplyDefaultMaxHeight);
  });

  test('the divider leaves the terminals their room', () {
    // The dock takes all but the terminals' 160 px...
    expect(AgentDock.maxDockHeight(1000), 840);
    // ...and the reply area stops short of that, so that the divider
    // and the palette bar stay in view.
    expect(AgentDock.maxReplyHeight(1000), 840 - kAgentDockChrome);
    expect(
      AgentDock.maxReplyHeight(1000) + kAgentDockChrome,
      AgentDock.maxDockHeight(1000),
    );
    // A workspace too short to spare it still gives the reply a line,
    // and the dock its divider and palette bar.
    expect(AgentDock.maxReplyHeight(100), kAgentReplyMinHeight);
    expect(AgentDock.maxDockHeight(100), kAgentDockChrome);
  });
}
