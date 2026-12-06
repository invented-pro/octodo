// The local AI agent's dock: the strip at the bottom of one workspace
// (docs/ai-integration-plan.md, section 4.2). From its top edge down:
// a divider the user can drag, the reply area, the model list on first
// use, and the palette.
//
// It is laid out under the terminals, never over them: opening it moves
// the terminals up and they get a smaller area, so nothing on screen is
// covered. Dragging the divider moves that boundary, as with a split
// between panes, and double-clicking it puts the boundary back where it
// was. The reply area keeps its height while a reply streams in, so the
// terminals never shift as tokens arrive. The dock never outgrows the
// workspace: it stops at what the terminals can spare, and what does
// not fit under the divider scrolls.
//
// The app shell mounts one dock per workspace, each over its own
// `AgentSession`, so every workspace keeps its own conversation and its
// own open or closed state.
//
// The dock has a tone of its own: the theme's green, laid over its
// surfaces and used for its text, so the agent's area reads apart from
// the terminals above it and from the rest of the chrome.
//
// Its buttons are icons, and their words are in their tooltips
// (`AgentIconButton`): send, stop, attach the pane, install and use a
// model.
//
// Keys, while the palette has the keyboard: Enter sends; Esc closes the
// palette or stops the agent; Tab says whether the focused pane goes in
// as context. Nothing reaches the shell meanwhile, because the terminal
// is not the focused widget.
//
// A command the model proposes runs at once; its row shows the command
// while it runs, and Esc there ends the turn rather than the command.
//
// The reply can be selected, and letting go of a selection copies it,
// as in a terminal.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../src/agent/agent_models.dart';
import '../../src/agent/agent_session.dart';
import '../../src/agent/model_manager.dart';
import '../../src/theme/palette_context.dart';
import '../../src/theme/palettes.dart';
import 'agent_icon_button.dart';

/// The reply area's default: this share of the workspace's height, so
/// the terminals keep the rest.
const kAgentReplyShare = 0.25;

/// The reply area is never shorter than this: room for a line of
/// reply and, while a command runs, its row underneath.
const kAgentReplyMinHeight = 88.0;

/// ...nor taller by default, so a large window stays mostly terminal.
const kAgentReplyDefaultMaxHeight = 320.0;

/// The terminals keep at least this much of the workspace, however far
/// the divider is dragged up.
const kAgentMinTerminalHeight = 160.0;

/// How tall the divider's hit area is: the line itself is one pixel.
const kAgentDividerHitSize = 6.0;

/// What the dock needs around the reply area, as laid out: the divider
/// (6), the gaps above and below (20) and the palette bar (50, with a
/// few pixels over). The reply area is never dragged taller than the
/// dock's height less this, so the palette stays in view.
const kAgentDockChrome = 84.0;

class AgentDock extends StatefulWidget {
  const AgentDock({
    super.key,
    required this.session,
    required this.open,
    required this.onClose,
    required this.workspaceHeight,
    this.models,
    this.engineNotice,
    this.copyOnSelect = true,
  });

  final AgentSession session;

  /// Whether the dock shows. Closed, it takes no space.
  final bool open;

  /// Esc with nothing to stop: the shell closes the dock and gives the
  /// keyboard back to the terminal.
  final VoidCallback onClose;

  /// How tall the workspace area is. It decides how tall the reply area
  /// is by default and how far the divider can be dragged.
  final double workspaceHeight;

  /// The model manager, once the engine is registered. With no model
  /// active it lists the models to install.
  final ModelManager? models;

  /// What the shell says of the engine while it cannot be used: being
  /// downloaded, still to be, or failed. It shows in the reply area in
  /// place of the hint, since nothing can be asked until the engine is
  /// on this machine.
  final String? engineNotice;

  /// Whether letting go of a selection in the reply puts it on the
  /// clipboard, as a terminal does. The shell feeds it the terminal's
  /// own "Copy on select" setting, so text copies the same way
  /// everywhere in the app. `Ctrl+C` copies either way.
  final bool copyOnSelect;

  /// The reply area's height before the divider is dragged:
  /// [kAgentReplyShare] of a workspace [workspaceHeight] tall, between
  /// [kAgentReplyMinHeight] and [kAgentReplyDefaultMaxHeight].
  static double defaultReplyHeight(double workspaceHeight) {
    return (workspaceHeight * kAgentReplyShare)
        .clamp(kAgentReplyMinHeight, kAgentReplyDefaultMaxHeight)
        .toDouble();
  }

  /// The most the dock may be in a workspace [workspaceHeight] tall:
  /// all but [kAgentMinTerminalHeight], which the terminals keep. A
  /// workspace too short to spare that still gets [kAgentDockChrome]:
  /// the divider and the palette bar.
  ///
  /// The dock caps itself at this. It is a non-flex child of the
  /// workspace's column, which measures such a child with unbounded
  /// height, so nothing above it would stop it from outgrowing the
  /// workspace.
  static double maxDockHeight(double workspaceHeight) {
    final room = workspaceHeight - kAgentMinTerminalHeight;
    return room < kAgentDockChrome ? kAgentDockChrome : room;
  }

  /// The most the reply area may take in a workspace [workspaceHeight]
  /// tall: what the dock can be less [kAgentDockChrome], which the
  /// divider and the palette bar need. Never less than
  /// [kAgentReplyMinHeight].
  static double maxReplyHeight(double workspaceHeight) {
    final room = maxDockHeight(workspaceHeight) - kAgentDockChrome;
    return room < kAgentReplyMinHeight ? kAgentReplyMinHeight : room;
  }

  @override
  AgentDockState createState() => AgentDockState();
}

/// Public for the app shell, which hands the dock the keyboard when its
/// workspace is shown again ([takeKeyboard]) and asks whether it has it
/// ([hasKeyboard]).
class AgentDockState extends State<AgentDock>
    with SingleTickerProviderStateMixin {
  final _controller = TextEditingController();

  /// The field's own focus node. Its `onKeyEvent` runs before any
  /// ancestor sees a key, which matters because a focused `TextField`
  /// consumes Enter on every platform, and Esc and Tab on macOS; an
  /// ancestor handler would never see them.
  late final _focus = FocusNode(
    debugLabel: 'agent-palette',
    onKeyEvent: _onKey,
  );

  /// The busy dots. It animates only while the agent works
  /// ([_syncDots]): a ticker that ran all the time would keep the app
  /// redrawing every frame for nothing.
  late final _dots = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  );

  /// Whether the next question carries the focused pane as context.
  bool _attach = false;

  /// Whether the focused pane had a selection when it was attached,
  /// which decides which icon the attachment button shows. It is read in
  /// the key handler only: asking the terminal which view is focused
  /// looks through its element tree, which Flutter does not allow while
  /// building, and the dock is built inside a `LayoutBuilder` of the
  /// app shell.
  bool _paneHasSelection = false;

  /// Why the last install from the model list failed.
  String? _installError;

  /// The selection the reply last reported, and the text it was made
  /// in. `SelectableText` keeps its selection in a controller of its
  /// own, which it does not hand out, so the dock remembers what it
  /// reports; see [_copyReplySelection].
  TextSelection? _replySelection;
  String _replySelectionText = '';

  /// Whether the pointer is down on the reply, and whether its
  /// selection changed under it. Only a selection the press itself made
  /// or changed is copied when the pointer is let go: a click on text
  /// that is already selected copies nothing.
  bool _replyPressed = false;
  bool _replySelectionMoved = false;

  /// The reply area's height as the user dragged it to; null follows
  /// [AgentDock.defaultReplyHeight].
  double? _draggedReplyHeight;
  bool _overDivider = false;
  bool _dragging = false;

  /// Whether the palette's field has the keyboard.
  bool get hasKeyboard => _focus.hasFocus;

  /// Gives the palette's field the keyboard, for when the shell brings
  /// the keyboard back to the dock. Not from a build: ask for the frame
  /// after it instead.
  void takeKeyboard() {
    if (mounted) _focus.requestFocus();
  }

  /// The reply area's height now: what the user dragged to, or the
  /// default, kept between a line and what the terminals can spare.
  double get _replyHeight {
    final wanted =
        _draggedReplyHeight ??
        AgentDock.defaultReplyHeight(widget.workspaceHeight);
    return wanted
        .clamp(
          kAgentReplyMinHeight,
          AgentDock.maxReplyHeight(widget.workspaceHeight),
        )
        .toDouble();
  }

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_syncDots);
    _syncDots();
    // The bar's border says whether the palette has the keyboard.
    _focus.addListener(_onFocusChanged);
    if (widget.open) _requestFocus();
  }

  @override
  void didUpdateWidget(AgentDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.session, widget.session)) {
      oldWidget.session.removeListener(_syncDots);
      widget.session.addListener(_syncDots);
      _syncDots();
    }
    if (widget.open && !oldWidget.open) {
      _installError = null;
      _requestFocus();
    }
  }

  /// Asks for the keyboard once the field is on screen: the shell flips
  /// `open` during its build, so the request waits for the frame.
  void _requestFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  void _syncDots() {
    if (widget.session.busy) {
      if (!_dots.isAnimating) _dots.repeat();
    } else if (_dots.isAnimating) {
      _dots.stop();
    }
  }

  @override
  void dispose() {
    widget.session.removeListener(_syncDots);
    _focus.removeListener(_onFocusChanged);
    _dots.dispose();
    _focus.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final models = widget.models;
    return ListenableBuilder(
      listenable: Listenable.merge([widget.session, ?models]),
      builder: (context, _) {
        if (!widget.open) return const SizedBox.shrink();
        final session = widget.session;
        final palette = context.palette;
        return ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: AgentDock.maxDockHeight(widget.workspaceHeight),
          ),
          child: Container(
            color: _green(palette, palette.surface1, amount: 0.10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _divider(palette),
                // Everything under the divider scrolls, but only when
                // it does not fit: the first-run model list under the
                // reply area can be taller than a short workspace. The
                // divider stays where it is, and what fits is laid out
                // as before.
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _replyPane(context, session),
                        if (models != null && models.activeModel == null)
                          _modelList(context, models),
                        _paletteBar(context, session),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// The theme's green laid over [base]: the dock's own tone.
  Color _green(ThemePalette palette, Color base, {double amount = 0.08}) {
    return Color.alphaBlend(
      palette.accentGreen.withValues(alpha: amount),
      base,
    );
  }

  /// The line between the terminals and the dock. Dragging it moves the
  /// boundary; a double-click puts it back.
  Widget _divider(ThemePalette palette) {
    final line = _overDivider || _dragging
        ? palette.accentGreen
        : _green(palette, palette.outline, amount: 0.45);
    return MouseRegion(
      cursor: SystemMouseCursors.resizeRow,
      onEnter: (_) => setState(() => _overDivider = true),
      onExit: (_) => setState(() => _overDivider = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragStart: (_) => setState(() => _dragging = true),
        onVerticalDragUpdate: (details) => _dragDivider(details.delta.dy),
        onVerticalDragEnd: (_) => setState(() => _dragging = false),
        onVerticalDragCancel: () => setState(() => _dragging = false),
        onDoubleTap: () => setState(() => _draggedReplyHeight = null),
        child: SizedBox(
          height: kAgentDividerHitSize,
          child: Center(child: Container(height: 1, color: line)),
        ),
      ),
    );
  }

  /// The divider moved [dy] pixels down the screen, which takes that
  /// much off the reply area.
  void _dragDivider(double dy) {
    setState(() {
      _draggedReplyHeight = (_replyHeight - dy)
          .clamp(
            kAgentReplyMinHeight,
            AgentDock.maxReplyHeight(widget.workspaceHeight),
          )
          .toDouble();
    });
  }

  /// What the reply area shows: the reply, or why there is none.
  String _shownText(AgentSession session) {
    final notice = session.notice;
    return session.reply.isNotEmpty ? session.reply : notice ?? '';
  }

  /// Puts the reply's selection on the clipboard when the user lets go
  /// of it, as a terminal does, while [AgentDock.copyOnSelect] is on.
  /// `Ctrl+C` copies through the framework's own path either way.
  void _copyReplySelection(AgentSession session) {
    final selection = _replySelection;
    if (!widget.copyOnSelect ||
        selection == null ||
        !selection.isValid ||
        selection.isCollapsed ||
        // The reply was replaced under a selection that went with it.
        _replySelectionText != _shownText(session)) {
      return;
    }
    final selected = selection.textInside(_replySelectionText);
    if (selected.isEmpty) return;
    Clipboard.setData(ClipboardData(text: selected));
  }

  /// The reply, in an area of its own between the divider and the
  /// palette. The row for a command on its way to the pane sits at the
  /// bottom of it, so a proposed command moves nothing: the reply gives
  /// it room.
  Widget _replyPane(BuildContext context, AgentSession session) {
    final palette = context.palette;
    final notice = session.notice;
    final text = _shownText(session);
    final Widget body;
    if (text.isNotEmpty) {
      body = Listener(
        // Letting go of a selection copies it, as in a terminal. The
        // listener only watches the pointer: selecting goes on as it
        // did, and it sees the pointer before the gesture recognizers
        // settle, so it knows which press changed the selection.
        onPointerDown: (_) {
          _replyPressed = true;
          _replySelectionMoved = false;
        },
        onPointerUp: (_) {
          _replyPressed = false;
          if (_replySelectionMoved) _copyReplySelection(session);
        },
        onPointerCancel: (_) => _replyPressed = false,
        child: SelectableText(
          text,
          onSelectionChanged: (selection, _) {
            _replySelection = selection;
            _replySelectionText = text;
            if (_replyPressed) _replySelectionMoved = true;
          },
          style: TextStyle(
            // A notice, such as why nothing was answered, stays a warning.
            color: notice != null && session.reply.isEmpty
                ? palette.accentYellow
                : palette.accentGreen,
            fontSize: 12.5,
            fontFamily: 'monospace',
            height: 1.35,
          ),
        ),
      );
    } else if (session.busy) {
      body = Row(
        children: [
          Text(
            session.phase == AgentPhase.loading
                ? 'Loading the model'
                : 'Working',
            style: TextStyle(
              color: _green(palette, palette.textMuted, amount: 0.45),
              fontSize: 12,
            ),
          ),
          const SizedBox(width: 4),
          _BusyDots(controller: _dots),
        ],
      );
    } else {
      // What the shell says of the engine comes before the hint:
      // nothing can be asked until the engine is on this machine.
      body = Text(
        widget.engineNotice ??
            'The agent\'s replies show here.\n'
                'Drag the line above to resize the area; double-click it '
                'to reset.',
        style: TextStyle(
          color: _green(palette, palette.textMuted, amount: 0.45),
          fontSize: 12,
          height: 1.45,
        ),
      );
    }
    final running = session.runningCommand;
    return Container(
      height: _replyHeight,
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.fromLTRB(12, 6, 8, 4),
      decoration: BoxDecoration(
        color: _green(palette, palette.surface0, amount: 0.07),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: _green(palette, palette.outline, amount: 0.35),
          width: 1,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                // Reversed, so a reply longer than the area stays
                // scrolled to its end as it streams. The child is at
                // least as tall as the area, which puts a short reply at
                // the top instead of letting it climb up from the
                // bottom line by line.
                reverse: true,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: constraints.maxHeight),
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: body,
                  ),
                ),
              ),
            ),
          ),
          if (running != null) ...[
            const SizedBox(height: 6),
            _commandRow(context, running),
          ],
        ],
      ),
    );
  }

  /// The command on its way to the pane, while it runs. Esc ends the
  /// turn rather than the command, which cannot be taken back.
  Widget _commandRow(BuildContext context, String command) {
    final palette = context.palette;
    return Container(
      padding: const EdgeInsets.only(left: 12, right: 4),
      decoration: BoxDecoration(
        color: _green(palette, palette.surface1, amount: 0.10),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: _green(palette, palette.outline, amount: 0.35),
          width: 1,
        ),
      ),
      child: Row(
        children: [
          Icon(Icons.play_arrow, size: 14, color: palette.accentYellow),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              r'$ ' + command,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: palette.textBody,
                fontSize: 12,
                fontFamily: 'monospace',
              ),
            ),
          ),
          const SizedBox(width: 8),
          _BusyDots(controller: _dots),
          Text(
            'running',
            style: TextStyle(
              color: _green(palette, palette.textMuted, amount: 0.45),
              fontSize: 12,
            ),
          ),
          const SizedBox(width: 4),
          AgentIconButton(
            icon: Icons.stop_rounded,
            tooltip: 'Stop the turn (Esc)',
            color: _green(palette, palette.textMuted, amount: 0.45),
            onPressed: widget.session.stop,
          ),
        ],
      ),
    );
  }

  /// The models to install when none is active.
  Widget _modelList(BuildContext context, ModelManager models) {
    final palette = context.palette;
    final error = _installError;
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
      decoration: BoxDecoration(
        color: _green(palette, palette.surface0, amount: 0.07),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: _green(palette, palette.outline, amount: 0.35),
          width: 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'No model is active. Install one:',
            style: TextStyle(color: palette.textSecondary, fontSize: 12),
          ),
          for (final status in models.statuses)
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${status.model.displayName} · '
                    '${formatAgentModelSize(status.model.file.sizeBytes)} · '
                    '${_stateLabel(status)}',
                    style: TextStyle(
                      color: palette.textBody,
                      fontSize: 12,
                      fontFamily: 'monospace',
                    ),
                  ),
                ),
                if (status.state == AgentModelState.missing)
                  AgentIconButton(
                    icon: Icons.download_outlined,
                    tooltip: 'Install ${status.model.displayName}',
                    color: palette.accentGreen,
                    onPressed: status.busy
                        ? null
                        : () => _install(status.model),
                  )
                else if (status.state == AgentModelState.installed)
                  AgentIconButton(
                    icon: Icons.check_circle_outline,
                    tooltip: 'Use ${status.model.displayName}',
                    color: palette.accentGreen,
                    onPressed: status.busy
                        ? null
                        : () => models.activate(status.model),
                  ),
              ],
            ),
          if (error != null)
            Text(
              error,
              style: TextStyle(color: palette.accentPink, fontSize: 12),
            ),
        ],
      ),
    );
  }

  Widget _paletteBar(BuildContext context, AgentSession session) {
    final palette = context.palette;
    final focused = _focus.hasFocus;
    final muted = _green(palette, palette.textMuted, amount: 0.45);
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.fromLTRB(12, 4, 6, 4),
      decoration: BoxDecoration(
        color: _green(palette, palette.surface0, amount: 0.07),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: focused
              ? palette.accentGreen
              : _green(palette, palette.outline, amount: 0.35),
          width: 1,
        ),
      ),
      child: Row(
        children: [
          Icon(Icons.auto_awesome, size: 16, color: palette.accentGreen),
          const SizedBox(width: 10),
          Expanded(
            child: TextField(
              controller: _controller,
              focusNode: _focus,
              cursorColor: palette.accentGreen,
              style: TextStyle(
                color: palette.textPrimary,
                fontSize: 13,
                fontFamily: 'monospace',
              ),
              decoration: InputDecoration.collapsed(
                hintText:
                    'Ask about this terminal · Enter send · Tab attach '
                    'screen · /new conversation · Esc close',
                hintStyle: TextStyle(color: muted, fontSize: 12),
              ),
            ),
          ),
          if (session.busy)
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _BusyDots(controller: _dots),
                  const SizedBox(width: 4),
                  AgentIconButton(
                    icon: Icons.stop_rounded,
                    tooltip: 'Stop (Esc)',
                    color: palette.textSecondary,
                    onPressed: session.stop,
                  ),
                ],
              ),
            )
          else ...[
            if (_attach)
              AgentIconButton(
                icon: _paneHasSelection
                    ? Icons.format_quote
                    : Icons.attach_file,
                tooltip: _paneHasSelection
                    ? 'The pane\'s selection goes in with the question. '
                          'Tab takes it off.'
                    : 'The pane\'s screen goes in with the question. '
                          'Tab takes it off.',
                color: palette.accentGreen,
                onPressed: () => setState(() => _attach = false),
              ),
            AgentIconButton(
              icon: Icons.send,
              tooltip: 'Send (Enter)',
              color: palette.accentGreen,
              onPressed: _submit,
            ),
          ],
        ],
      ),
    );
  }

  String _stateLabel(AgentModelStatus status) => switch (status.state) {
    AgentModelState.missing => 'not installed',
    AgentModelState.downloading => 'downloading ${status.progress ?? 0} %',
    AgentModelState.installed => 'installed',
    AgentModelState.active => 'active',
  };

  Future<void> _install(AgentModel model) async {
    final models = widget.models;
    if (models == null) return;
    setState(() => _installError = null);
    try {
      await models.install(model);
    } catch (e) {
      if (mounted) setState(() => _installError = '$e');
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    // Key-down only: a held Tab must not keep flipping the attachment.
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final session = widget.session;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      if (session.busy) {
        session.stop();
      } else {
        widget.onClose();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      // Never a second question while the agent works.
      if (!session.busy) _submit();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.tab) {
      if (!session.busy) {
        // A key press, not a build: the pane may be asked here.
        setState(() {
          _attach = !_attach;
          _paneHasSelection = _attach && session.hasSelection;
        });
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _submit() async {
    final text = _controller.text.trim();
    if (text.isEmpty) return;
    final attach = _attach;
    _controller.clear();
    setState(() => _attach = false);
    await widget.session.ask(text, attachContext: attach);
  }
}

/// Three dots that come and go while the agent works.
class _BusyDots extends StatelessWidget {
  const _BusyDots({required this.controller});

  final AnimationController controller;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final count = 1 + (controller.value * 3).floor() % 3;
        return Text(
          '•' * count,
          style: TextStyle(
            color: context.palette.accentGreen,
            fontSize: 13,
            letterSpacing: 2,
          ),
        );
      },
    );
  }
}
