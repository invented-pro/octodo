import 'dart:async';
import 'dart:collection' show UnmodifiableMapView;
import 'dart:convert' show utf8;
import 'dart:io' show Platform;
import 'dart:typed_data' show BytesBuilder, Uint8List;
import 'dart:ui' as ui show ImageByteFormat;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart' show kPrimaryButton, PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart';
import 'package:flutter_alacritty/flutter_alacritty.dart' as fa;
// `defaultTerminalShortcuts` is exported from the package barrel; we
// also need the zoom Intents so we can register shift variants of the
// zoom keys (which alacritty's stock shortcuts map omits).
import 'package:flutter_alacritty/flutter_alacritty.dart'
    show
        defaultTerminalShortcuts,
        DecreaseFontSizeIntent,
        IncreaseFontSizeIntent,
        ResetFontSizeIntent;
import 'package:signals/signals_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import '../settings/settings_catalog.dart';
import '../settings/settings_runtime.dart';
import '../log.dart';
import '../notifications/notification_hub.dart'
    show AttentionKind, TerminalAttention;
import '../notifications/osc133_scanner.dart';
import '../shortcuts/app_shortcuts.dart';
import '../theme/palette_context.dart';
import '../window/window_effects.dart'
    show effectiveBackgroundAlpha;
import 'pane_tree.dart' show Surface;
import 'csi_mode_scanner.dart';
import 'osc7_scanner.dart';
import 'osc99_scanner.dart';
import 'link_gate.dart';
import 'shell_cwd.dart';
import 'font_family_options.dart';
import 'terminal_settings_scope.dart';

final Logger _log = moduleLogger('terminal.terminal_view');

/// Immutable snapshot of every user-facing setting that affects the terminal
/// engine (font, background, cursor, scrollback, bell, copy-on-select, and the
/// active palette's terminal color set).
///
/// `TerminalWorkspace` publishes each new snapshot via the
/// [TerminalSettingsScope] inherited notifier. `TerminalView` reads it in
/// `didChangeDependencies`, compares against its cached value, and calls
/// `engine.reconfigure(_buildConfig())` so changes apply live without
/// re-spawning the shell — no widget rebuild, no layout, no paint cascade.
///
/// Value-equality (==/hashCode) drives the change detection;
/// no need for the parent to wrap it in a manual `Key`.
class TerminalSettings {
  const TerminalSettings({
    required this.fontFamily,
    required this.fontSize,
    required this.backgroundColor,
    required this.cursorStyle,
    required this.cursorColor,
    required this.cursorBlink,
    required this.scrollbackLines,
    required this.copyOnSelect,
    required this.bellMode,
    required this.linkClickModifier,
    required this.notifyOnOsc9,
    required this.terminalForeground,
    required this.terminalSelection,
    required this.terminalAnsiColors,
  });

  final String fontFamily;
  final double fontSize;
  final Color backgroundColor;
  final CursorStyle cursorStyle;
  final Color cursorColor;
  final bool cursorBlink;
  final int scrollbackLines;
  final bool copyOnSelect;
  final BellMode bellMode;
  final LinkClickModifier linkClickModifier;

  /// Whether OSC 9 / OSC 777 desktop notifications emitted by the
  /// terminal should be surfaced as a snackbar. See
  /// `settings_catalog.notifyOnOsc9` for the rationale (off by
  /// default because the iTerm2 state form is noisy).
  final bool notifyOnOsc9;

  /// Default foreground color the alacritty renderer applies to cells
  /// with no explicit SGR foreground. Sourced from the active palette's
  /// [ThemePalette.terminalForeground] so picking a light theme also
  /// retints the terminal text — otherwise light themes render light
  /// text on light backgrounds (unreadable). See `palettes.dart`.
  final Color terminalForeground;

  /// Selection highlight color (translucent by convention). Sourced
  /// from the active palette's [ThemePalette.terminalSelection].
  final Color terminalSelection;

  /// 16 ANSI colors in alacritty's canonical order (black, red,
  /// green, yellow, blue, magenta, cyan, white, bright variants).
  /// Sourced from [ThemePalette.terminalAnsiColors] so light-mode
  /// palettes ship lighter ANSI tones that read against the light
  /// surface0 instead of the dark stock defaults.
  final List<Color> terminalAnsiColors;

  TerminalSettings copyWith({
    String? fontFamily,
    double? fontSize,
    Color? backgroundColor,
    CursorStyle? cursorStyle,
    Color? cursorColor,
    bool? cursorBlink,
    int? scrollbackLines,
    bool? copyOnSelect,
    BellMode? bellMode,
    LinkClickModifier? linkClickModifier,
    bool? notifyOnOsc9,
    Color? terminalForeground,
    Color? terminalSelection,
    List<Color>? terminalAnsiColors,
  }) => TerminalSettings(
    fontFamily: fontFamily ?? this.fontFamily,
    fontSize: fontSize ?? this.fontSize,
    backgroundColor: backgroundColor ?? this.backgroundColor,
    cursorStyle: cursorStyle ?? this.cursorStyle,
    cursorColor: cursorColor ?? this.cursorColor,
    cursorBlink: cursorBlink ?? this.cursorBlink,
    scrollbackLines: scrollbackLines ?? this.scrollbackLines,
    copyOnSelect: copyOnSelect ?? this.copyOnSelect,
    bellMode: bellMode ?? this.bellMode,
    linkClickModifier: linkClickModifier ?? this.linkClickModifier,
    notifyOnOsc9: notifyOnOsc9 ?? this.notifyOnOsc9,
    terminalForeground: terminalForeground ?? this.terminalForeground,
    terminalSelection: terminalSelection ?? this.terminalSelection,
    terminalAnsiColors: terminalAnsiColors ?? this.terminalAnsiColors,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is TerminalSettings &&
          other.fontFamily == fontFamily &&
          other.fontSize == fontSize &&
          other.backgroundColor == backgroundColor &&
          other.cursorStyle == cursorStyle &&
          other.cursorColor == cursorColor &&
          other.cursorBlink == cursorBlink &&
          other.scrollbackLines == scrollbackLines &&
          other.copyOnSelect == copyOnSelect &&
          other.bellMode == bellMode &&
          other.linkClickModifier == linkClickModifier &&
          other.notifyOnOsc9 == notifyOnOsc9 &&
          other.terminalForeground == terminalForeground &&
          other.terminalSelection == terminalSelection &&
          _listEq(other.terminalAnsiColors, terminalAnsiColors));

  @override
  int get hashCode => Object.hash(
    fontFamily,
    fontSize,
    backgroundColor,
    cursorStyle,
    cursorColor,
    cursorBlink,
    scrollbackLines,
    copyOnSelect,
    bellMode,
    linkClickModifier,
    notifyOnOsc9,
    terminalForeground,
    terminalSelection,
    Object.hashAll(terminalAnsiColors),
  );

  /// List equality helper — Dart's `List` lacks a built-in `==`, so
  /// `terminalAnsiColors` would compare by identity and miss any
  /// palette change. Length+element compare is enough since the
  /// palette always returns the same 16-tuple.
  static bool _listEq(List<Color> a, List<Color> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// Map our `CursorStyle` enum (block / underline / bar) to alacritty's
/// `defaultShape` int: 0=Block, 1=Underline, 2=Beam, 3=HollowBlock, 4=Hidden.
/// Our enum's name order matches the alacritty wire format so we can map by
/// index — using the name explicitly here keeps it robust to future enum
/// reordering.
int _cursorShapeFromEnum(CursorStyle s) => switch (s) {
  CursorStyle.block => 0,
  CursorStyle.underline => 1,
  CursorStyle.bar => 2,
};

/// Stock 16-color ANSI palette mirroring `fa.TerminalConfig.defaults()`
/// (the canonical alacritty Tango-ish default). Used as the fallback
/// when a [TerminalView] is constructed outside a
/// [TerminalSettingsScope] (the test path); production code always
/// feeds a palette-derived snapshot via [TerminalSettingsScope]. Kept
/// top-level so it's `const`-constructible.
const List<Color> _defaultAnsiColors = [
  Color(0xFF000000),
  Color(0xFFCC0000),
  Color(0xFF4E9A06),
  Color(0xFFC4A000),
  Color(0xFF3465A4),
  Color(0xFF75507B),
  Color(0xFF06989A),
  Color(0xFFD3D7CF),
  Color(0xFF555753),
  Color(0xFFEF2929),
  Color(0xFF8AE234),
  Color(0xFFFCE94F),
  Color(0xFF729FCF),
  Color(0xFFAD7FA8),
  Color(0xFF34E2E2),
  Color(0xFFEEEEEC),
];

/// Fallback [TerminalSettings] used by [TerminalView] only when no
/// [TerminalSettingsScope] is present in the tree (the test path).
/// Matches `fa.TerminalConfig.defaults()` so a bare `TerminalView`
/// looks like a stock alacritty without any caller-supplied settings.
final TerminalSettings _defaultTerminalSettings = TerminalSettings(
  // The bundled monospace font — the universal default on every
  // platform. It resolves in-engine, so a bare TerminalView never
  // depends on a platform face that could be missing or silently
  // substituted.
  fontFamily: kBundledMonoFamily,
  fontSize: 14.0,
  backgroundColor: Color(0xFF181818),
  cursorStyle: CursorStyle.block,
  cursorColor: kAutoCursorColor,
  cursorBlink: true,
  scrollbackLines: 10000,
  copyOnSelect: false,
  bellMode: BellMode.visual,
  linkClickModifier: LinkClickModifier.ctrl,
  notifyOnOsc9: false,
  terminalForeground: Color(0xFFD8D8D8),
  terminalSelection: Color(0xFF3A6EA5),
  terminalAnsiColors: _defaultAnsiColors,
);

/// Element-wise equality for the 16 ANSI color lists. Used in
/// `didChangeDependencies` to detect a palette-driven reconfigure
/// without falling back to identity comparison (two lists built from
/// the same palette compare equal but are different instances).
bool _ansiListEq(List<Color> a, List<Color> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Convert a Flutter [Color] (RGBA, 0xAARRGGBB) to the packed
/// `0x00RRGGBB` int that `flutter_alacritty`'s [fa.TerminalColors]
/// expects. Alpha is dropped — alacritty's grid is always opaque.
int _toAlacrittyColor(Color c) {
  final r = (c.r * 255.0).round() & 0xFF;
  final g = (c.g * 255.0).round() & 0xFF;
  final b = (c.b * 255.0).round() & 0xFF;
  return (r << 16) | (g << 8) | b;
}

/// Visual flash length for `fa.TerminalView`'s bell animation when the
/// bell mode is `visual`. Matches alacritty's default 100ms.
const Duration _kVisualBellDuration = Duration(milliseconds: 100);

/// Default colors palette from [fa.TerminalConfig.defaults]. Cached so
/// `_buildConfig` doesn't allocate a fresh TerminalColors + 16-ANSI
/// array on every call (called from initState, every settings change,
/// every zoom step).
final fa.TerminalColors _defaultColors = fa.TerminalConfig.defaults().colors;

/// Pages scrolled per Shift+PageUp/PageDown press — see [_ScrollFastIntent].
const int _kFastScrollPages = 5;

/// Intent: scroll the scrollback by [_kFastScrollPages] pages
/// (Shift+PageUp/Down) — the only page keys the emulator claims.
///
/// Bare PageUp/PageDown are PTY input and are intentionally absent from
/// [_alacrittyShortcutsWithShiftVariants] (GitHub issue #14). The Shift
/// forms need their own intent type because the bundled
/// `ScrollPageIntent` has no multiplier field and `defaultTerminalActions`
/// keys actions by `Type`, so one `ScrollPageIntent` can't carry the
/// 1-page and 5-page behaviors at once.
class _ScrollFastIntent extends Intent {
  const _ScrollFastIntent(this.up);
  final bool up;
}

/// A self-contained terminal emulator widget backed by `flutter_alacritty`
/// (Alacritty Rust core via flutter_rust_bridge + `flutter_pty` for ConPTY).
///
/// Each [TerminalView] owns:
///   * a [fa.TerminalEngine] — the Alacritty VT/screen renderer,
///   * a [fa.TerminalController] — selection/search/zoom state,
///   * a [fa.PtyBackend] — wraps `flutter_pty::Pty.start` for ConPTY I/O.
///
/// The widget renders `flutter_alacritty`'s [fa.TerminalView] for cell
/// painting and built-in keyboard/mouse/IME handling.
/// overlay above clicks, and re-binds `onTitleChanged` / `onPwdChanged` /
/// `onExited` callbacks into the [Surface] model used by the tab bar.
///
/// Used by the tab shell in `lib/main.dart` — one [TerminalView] per tab.
/// Each instance manages an independent shell process. Only the instance
/// whose [FocusNode] has focus processes global key events; all others
/// silently ignore them.
class TerminalView extends StatefulWidget {
  /// Owning Surface. Provides the FocusNode the view binds to and the
  /// shell command string. The Surface is the source of truth for
  /// tab identity; this widget is a pure renderer.
  final Surface surface;

  /// Initial working directory for the spawned shell.
  final String? workingDirectory;

  /// Called whenever the terminal title (set via OSC 0/2 escape sequences)
  /// changes.
  final ValueChanged<String>? onTitleChanged;

  /// Called whenever the working directory (reported via OSC 7) changes.
  /// The string is the decoded path, e.g. `C:\Users\x\proj`. Never empty —
  /// malformed/blank reports are suppressed by `_pushPwd` so a stray
  /// `ESC ] 7 ; ST` can't clobber the last known cwd.
  final ValueChanged<String>? onPwdChanged;

  /// Called when the underlying shell process exits.
  final VoidCallback? onExited;

  /// Terminal "attention" events for the desktop-notification
  /// pipeline: OSC 9/777/99 notifications, BEL, and OSC 133
  /// command-finish marks. Forwarded by the workspace up to the app
  /// shell's NotificationHub with the surface id attached; see
  /// lib/src/notifications/ for the routing design.
  final void Function(TerminalAttention attention)? onAttention;

  /// Live app-window focus, shared by every surface. Combined with
  /// this view's pane focus it drives the terminal focus-reporting
  /// protocol (DECSET 1004): TUIs like opencode enable the mode and
  /// expect `CSI I` / `CSI O` whenever their terminal gains or loses
  /// focus — without those reports their notification systems stay
  /// in an "unknown" focus state and drop every notification. Null
  /// (tests) treats the window as always focused.
  final ValueListenable<bool>? windowFocus;

  const TerminalView({
    super.key,
    required this.surface,
    this.workingDirectory,
    this.onTitleChanged,
    this.onPwdChanged,
    this.onExited,
    this.onAttention,
    this.windowFocus,
  });

  @override
  State<TerminalView> createState() => TerminalViewState();
}

class TerminalViewState extends State<TerminalView> {
  late final fa.TerminalEngine _engine;
  late final fa.TerminalController _controller;

  /// Borrowed from `widget.surface.focusNode`. The Surface owns it
  /// (and disposes it in `Surface.dispose()`); this state MUST NOT
  /// dispose it from its own `dispose()`. Borrowing rather than
  /// owning lets the workspace request focus via
  /// `surface.focusNode.requestFocus()` without needing a GlobalKey
  /// into this State (which collided with focus scopes when the
  /// parent rebuilt — see v6.0.4 fix).
  late final FocusNode _focus = widget.surface.focusNode;

  fa.PtyBackend? _pty;
  StreamSubscription<Uint8List>? _outputSub;
  StreamSubscription<Uint8List>? _engineOutputSub;
  StreamSubscription<String>? _clipSub;
  StreamSubscription<void>? _clipLoadSub;
  StreamSubscription<void>? _bellSub;
  StreamSubscription<String>? _notifySub;

  /// Subscriptions to the backdrop settings. The effective background
  /// alpha (frost level while frosted, opacity otherwise) is a
  /// paint-level concern — it tells the alacritty grid to leave its
  /// default-background cells transparent below 1.0 — so unlike the
  /// engine settings we *do* rebuild the widget to hand the new value
  /// to `fa.TerminalView`.
  StreamSubscription<double>? _opacitySub;
  StreamSubscription<bool>? _frostedSub;
  StreamSubscription<double>? _frostLevelSub;
  double _bgAlpha = 1.0;

  // PTY output is coalesced into [_outputBuffer] and flushed once per
  // [_flushInterval] so a `cat` of a large file or a verbose build log
  // doesn't flood the UI isolate with one FFI call per ConPTY read.
  // Without this, kHz-rate chunk arrival saturates the FFI bridge into
  // the Rust alacritty core even though the parser itself is idle.
  // 8 ms is well under one 60 Hz frame and invisible to interactive use.
  final BytesBuilder _outputBuffer = BytesBuilder(copy: false);
  Timer? _flushTimer;
  static const Duration _flushInterval = Duration(milliseconds: 8);

  /// Broadcast mirror of every PTY output batch (the same bytes
  /// `_engine.feedWithKitty` receives), for integrations that relay
  /// terminal output elsewhere — the Feishu remote control. Lazily
  /// created on first access; a broadcast controller with no
  /// listeners costs one `add` per flush.
  StreamController<Uint8List>? _outputTap;
  Stream<Uint8List>? _outputTapView;
  Stream<Uint8List> get outputTap => _outputTapView ??=
      (_outputTap = StreamController<Uint8List>.broadcast()).stream;

  /// Remote-command entry point (Feishu remote control): write
  /// [bytes] into the PTY as if typed at the keyboard — raw bytes,
  /// no paste-mode translation. Public mirror for AppShell's
  /// FeishuHostBridge; nothing else should use this.
  void writeToPtyPublic(Uint8List bytes) => _engine.write(bytes);

  String _lastTitle = '';
  String _lastPwd = '';

  /// Dart-side OSC 7 pre-scanner over the PTY byte stream; supplements the
  /// engine's (lossy — see [Osc7Scanner]) extraction. See [_flushOutput].
  final Osc7Scanner _osc7Scanner = Osc7Scanner();

  /// Dart-side OSC 133 shell-integration scanner (command started /
  /// finished marks). The engine's pre-parser drops every OSC it
  /// doesn't know, so — like OSC 7 — the marks are extracted from the
  /// raw stream here. See [Osc133Scanner] and the state machine fields
  /// below.
  final Osc133Scanner _osc133Scanner = Osc133Scanner();

  /// Timestamp of the most recent OSC 133 `C` ("command started")
  /// mark, null while the shell is at a prompt. On the matching `D`
  /// mark the elapsed time becomes the reported task duration; a `D`
  /// without a preceding `C` (partial shell integration, e.g. macOS's
  /// bash 3.2 which has no PS0) is dropped by the hub — no measurable
  /// duration means no long-task signal.
  DateTime? _cmdStartedAt;

  /// Dart-side kitty-notification scanner (OSC 99). opencode's
  /// "attention" notifications arrive via the kitty protocol, which
  /// the engine's OSC pre-parser doesn't extract — same seam as
  /// [_osc7Scanner]. See [Osc99Scanner].
  final Osc99Scanner _osc99Scanner = Osc99Scanner();

  /// In-flight OSC 99 chunked notifications: identifier → accumulated
  /// (title, body). Kitty lets apps send title with `d=0` then body
  /// with `d=1`; the flush happens on the done payload.
  final Map<String, (String title, String body)> _osc99Pending = {};

  /// Cap on [_osc99Pending] entries. A misbehaving app that opens
  /// `d=0` streams under ever-fresh identifiers without finishing
  /// them would otherwise grow the map for the life of the surface.
  /// Insertion-ordered: overflow evicts the oldest.
  static const int _osc99PendingMax = 32;

  /// Dart-side DECSET/DECRST scanner for focus reporting
  /// (`CSI ? 1004 h` / `l`). See [CsiModeScanner].
  final CsiModeScanner _csiModeScanner = CsiModeScanner();

  /// Whether the running app asked for focus reporting. While false,
  /// no `CSI I`/`CSI O` are ever sent (a shell never enables 1004 —
  /// this only flips on for TUIs like opencode / Neovim).
  bool _focusReportEnabled = false;

  /// Last focus value reported to the app via `CSI I`/`CSI O`, null
  /// before the first report.
  bool? _lastFocusSent;

  // ── Settings propagation ────────────────────────────────────────
  //
  // The workspace publishes its [TerminalSettings] via
  // [TerminalSettingsScope]; we cache the latest snapshot here and
  // apply non-font changes through `_engine.reconfigure(...)` on
  // every `didChangeDependencies`. The font size is tracked
  // separately so `Ctrl+0` (zoom-reset) always returns to the
  // user's chosen baseline, not whatever the engine was last
  // reconfigured to.
  TerminalSettings? _settings;

  // ── Reactive state (signals) ──────────────────────────────────────
  //
  // UI-relevant booleans live as signals so the overlay widgets can
  // rebuild surgically via `SignalBuilder` without re-running the
  // outer build (which would re-instantiate `fa.TerminalView` and
  // drop its paint subscription).
  final Signal<bool> _exited = signal(false);
  final Signal<bool> _hasReceivedOutput = signal(false);
  final Signal<bool> _showSlowHint = signal(false);

  // After this many ms without any output, show an extra hint in the
  // placeholder so the user knows WSL cold-start can take 10-30 s.
  static const Duration _slowHintAfter = Duration(seconds: 8);
  Timer? _slowHintTimer;

  // Font fallback chain: a known-good monospace Latin font (the
  // platform default) plus a CJK face. The primary is always the
  // user's pick; the platform default goes into the fallback list so
  // cell metrics have a known baseline. The CJK face covers glyphs
  // the user's pick doesn't carry. See _buildConfig for why.
  static String get _cjkFontFamily => defaultPlatformCjkFont;

  static const _lineHeight = 1.2;

  // Pinned-Latin fallback used when the user's pick lacks Latin glyphs
  // (so the Rust renderer's `CellMetrics.measure` doesn't blow up on a
  // script-only face). Same on every platform: the bundled
  // JetBrainsMono NFM subset, which resolves in-engine and is
  // pre-validated as monospace by test/bundled_font_test.dart.
  @visibleForTesting
  static const String safeFontFamilyFallback = kBundledMonoFamily;

  /// Bitmask of every DECSET mode that asks the terminal to capture
  /// mouse input on behalf of the child application. Mirrors
  /// `input/term_mode.dart::kModeMouseAny` from flutter_alacritty, which
  /// is kept package-internal — we duplicate the literal here. If
  /// alacritty's `TermMode` bit assignments change in the Rust engine,
  /// change both sides together.
  ///
  ///   kModeMouseClick   = 1 << 3  = 0x0008   (DECSET 1000 — left-click reports)
  ///   kModeMouseMotion  = 1 << 6  = 0x0040   (DECSET 1002 — click+drag reports)
  ///   kModeMouseDrag    = 1 << 13 = 0x2000   (DECSET 1003 — any motion reports)
  ///                                            ─────────────────
  ///                                            sum      = 0x2048 (= 8264)
  @visibleForTesting
  static const int terminalAnyMouseModeFlag = 0x2048;

  /// Bracketed-paste mode bit read from `grid.modeFlags`. Mirrors
  /// `kModeBracketedPaste = 1 << 4` (DECSET 2004) in flutter_alacritty's
  /// package-internal `input/term_mode.dart`, which in turn mirrors the Rust
  /// `TermMode`. Pinned as a `@visibleForTesting` literal so a regression
  /// test can guard the exact bit — see test/paste_bytes_test.dart.
  @visibleForTesting
  static const int bracketedPasteModeFlag = 1 << 4;

  /// Alt-screen mode bit read from `grid.modeFlags`. Mirrors
  /// `kModeAltScreen = 1 << 12` (DECSET 1049/47/1047 — the alternate
  /// screen buffer vim/less switch to) in flutter_alacritty's
  /// package-internal `input/term_mode.dart`, pinned as a literal for the
  /// same regression-guard reason as [bracketedPasteModeFlag]. The
  /// drag-select edge auto-scroll disables itself when this bit is set —
  /// the alt screen has no scrollback, so scrolling during a selection
  /// drag is meaningless there.
  @visibleForTesting
  static const int terminalAltScreenModeFlag = 1 << 12;

  /// Wide-spacer cell flag read from `grid.flagsAt`. Mirrors
  /// `kFlagWideSpacer = 1 << 5` in flutter_alacritty's package-
  /// internal `render/cell_flags.dart`: the second cell of a
  /// double-width (CJK, emoji) glyph, which the painter skips
  /// because the glyph at col-1 covers it. Pinned as a literal for
  /// the same regression-guard reason as the flags above.
  @visibleForTesting
  static const int terminalWideSpacerFlag = 1 << 5;

  /// Whether the terminal is currently displaying a full-screen
  /// app (alternate screen buffer — vim, less, the opencode TUI …).
  /// The Feishu remote-control bridge reads this to mirror the
  /// rendered screen instead of capturing redraw bytes: they are
  /// absolute-cursor layout painting, not line output.
  bool get inAltScreen =>
      _engine.grid.modeFlags & terminalAltScreenModeFlag != 0;

  /// The terminal's visible screen as text, top row first — the
  /// full-screen TUI's rendered content when one owns the screen
  /// (vim, opencode …), or the shell's latest lines otherwise.
  /// Trailing blanks are trimmed; wide glyphs are joined through
  /// their leading cell with spacers skipped, mirroring the
  /// painter (`kFlagWideSpacer`).
  List<String> visibleScreenLines() => gridToLines(_engine.grid);

  /// The visible engine's grid geometry — the PTY's size on the
  /// normal path. The Feishu bridge uses it to size captures.
  ({int rows, int columns}) get gridSize =>
      (rows: _engine.grid.rows, columns: _engine.grid.columns);

  /// A terminal grid's content as text lines, top row first —
  /// trailing blanks trimmed; wide glyphs are joined through their
  /// leading cell with spacers skipped, mirroring the painter
  /// (`kFlagWideSpacer`). Shared by [visibleScreenLines] and the
  /// off-screen clone capture.
  static List<String> gridToLines(fa.TerminalGridView grid) {
    final lines = <String>[];
    for (var row = 0; row < grid.rows; row++) {
      final buf = StringBuffer();
      for (var col = 0; col < grid.columns; col++) {
        if (grid.flagsAt(row, col) & terminalWideSpacerFlag != 0) {
          continue; // covered by the wide glyph at col-1
        }
        buf.write(String.fromCharCode(grid.codepointAt(row, col)));
      }
      lines.add(buf.toString().trimRight());
    }
    return lines;
  }

  // ── Off-screen TUI capture ("resize to read") ────────────────────

  /// While true, PTY output batches still reach the output tap (the
  /// clone capture listens there) but skip the visible engine — the
  /// view freezes instead of parsing the oversized frames the
  /// capture's PTY resize produces. See [captureTuiCloneText].
  bool _captureFreeze = false;

  /// A clone capture is in flight — it owns the PTY size;
  /// [_onViewportResize] stands down until it restores.
  bool _captureActive = false;

  /// Rows the capture grows the PTY to — room for a full-screen
  /// TUI to re-render its whole conversation.
  static const int _kCaptureRowsDefault = 400;

  /// Off-screen full-content capture of a full-screen TUI — the
  /// Feishu remote control's reply path when the TUI's opencode
  /// server is not reachable (the classic case: the TUI runs on a
  /// remote host over SSH, any number of hops, any auth).
  ///
  /// The TUI only renders what fits its PTY, so a long conversation
  /// is NOT in the stream at the visible size. This briefly grows
  /// the PTY to [rows] rows while the visible engine is frozen (it
  /// skips feed — the user's view never sees a frame of it), lets a
  /// private clone engine parse the oversized repaint from the same
  /// byte stream, reads the clone's grid, then restores the PTY
  /// size and resets the visible engine. ConPTY (and the remote TUI
  /// over SSH) re-emit the whole buffer on every size change, so a
  /// final 1-row wiggle forces a full repaint that re-converges the
  /// visible engine at the unchanged size — invisible to the eye.
  ///
  /// TUI-agnostic: any full-screen app that repaints on SIGWINCH
  /// works, and nothing is typed into it. Returns the clone grid's
  /// lines, or null when capture is impossible (no PTY, not in alt
  /// screen, another capture in flight).
  Future<List<String>?> captureTuiCloneText({
    int rows = _kCaptureRowsDefault,
    Duration settle = const Duration(milliseconds: 400),
    Duration maxWait = const Duration(seconds: 4),
  }) async {
    final pty = _pty;
    if (pty == null || !inAltScreen || _captureActive) return null;
    if (rows < 24) rows = 24;
    _captureActive = true;
    fa.TerminalEngine? clone;
    StreamSubscription<Uint8List>? sub;
    var restored = false;
    final origRows = _engine.grid.rows;
    final origCols = _engine.grid.columns;
    try {
      clone = fa.TerminalEngine(config: _buildConfig());
      clone.resize(columns: origCols, rows: rows);
      final c = clone;
      // The clone sees the exact batches the visible engine would
      // have parsed; its `output` (capability answers) is dropped.
      // The guard matters: a throw inside a broadcast listener
      // propagates out of `_outputTap.add` in [_flushOutput] and
      // would abort the visible engine's feed for good.
      sub = outputTap.listen(
        (batch) {
          try {
            c.feed(batch);
          } catch (e) {
            _log.warning('captureTuiCloneText: clone feed threw: $e');
          }
        },
        onError: (Object e) {
          _log.warning('captureTuiCloneText: tap error: $e');
        },
      );
      _captureFreeze = true;
      if (_log.isLoggable(Level.FINE)) {
        _log.fine('captureTuiCloneText: start ($origCols×$rows)');
      }
      pty.resize(rows, origCols);
      // Wait for the TUI's repaint burst to settle, bounded.
      final deadline = DateTime.now().add(maxWait);
      var lastGen = -1;
      var lastChange = DateTime.now();
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        final gen = clone.grid.generation;
        if (gen != lastGen) {
          lastGen = gen;
          lastChange = DateTime.now();
        } else if (DateTime.now().difference(lastChange) >= settle) {
          break;
        }
      }
      final lines = gridToLines(clone.grid);
      pty.resize(origRows, origCols);
      restored = true;
      // The restore repaint frames land while still frozen; give
      // them a moment, then hand the stream back.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await sub.cancel();
      sub = null;
      _captureFreeze = false;
      // Reset the visible engine: it missed every frame of the
      // capture window. RIS clears any drift; the wiggle below makes
      // the TUI repaint fully at the restored size.
      //
      // RIS also drops the engine out of the alternate screen — and
      // a running TUI never re-emits `?1049h` (it believes it never
      // left), so the mode MUST be re-asserted here. Without this,
      // `inAltScreen` reads false after the first capture and the
      // Feishu router misroutes the next message into the plain
      // byte-capture path, relaying layout painting as text; the
      // next clone capture also refuses to run (`!inAltScreen`).
      // The hidden cursor is re-asserted for the same reason — TUIs
      // only hide it once at startup.
      _engine.feed(utf8.encode('\x1bc\x1b[?1049h\x1b[?25l'));
      var wiggleRows = origRows - 1;
      if (wiggleRows < 1) wiggleRows = 1;
      pty.resize(wiggleRows, origCols);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      pty.resize(origRows, origCols);
      if (_log.isLoggable(Level.FINE)) {
        _log.fine('captureTuiCloneText: ${lines.length} lines at '
            '$origCols×$rows');
      }
      return lines;
    } catch (e, st) {
      _log.warning('captureTuiCloneText failed: $e\n$st');
      return null;
    } finally {
      // Unblock the pipeline FIRST — viewport resizes and the Feishu
      // queue must never wait on clone teardown, which crosses back
      // into Rust and could stall on an in-flight drain.
      _captureFreeze = false;
      _captureActive = false;
      if (!restored) {
        try {
          pty.resize(origRows, origCols);
        } catch (_) {}
        try {
          // Same re-assertion as the happy path — see there.
          _engine.feed(utf8.encode('\x1bc\x1b[?1049h\x1b[?25l'));
        } catch (_) {}
      }
      await sub?.cancel();
      if (clone != null) {
        try {
          clone.dispose();
          if (_log.isLoggable(Level.FINE)) {
            _log.fine('captureTuiCloneText: clone disposed');
          }
        } catch (e) {
          _log.warning('captureTuiCloneText: clone dispose threw: $e');
        }
      }
    }
  }

  /// The terminal rendered to PNG — what the Feishu `/history`
  /// command sends to the phone. Encodes the nearest enclosing
  /// repaint boundary (the pane), not a text reconstruction, so
  /// TUI layout arrives pixel-perfect. Null when the view isn't
  /// laid out yet.
  Future<Uint8List?> capturePng({double pixelRatio = 1.5}) async {
    if (!mounted) return null;
    final ro = context.findRenderObject();
    if (ro == null || !ro.attached) return null;
    // Walk up to the nearest repaint boundary — TerminalView's own
    // root is the grid painter's box, the pane boundary encloses it.
    RenderObject? node = ro;
    RenderRepaintBoundary? boundary;
    while (node != null) {
      if (node is RenderRepaintBoundary) {
        boundary = node;
        break;
      }
      node = node.parent;
    }
    if (boundary == null) return null;
    if (boundary.debugNeedsPaint) {
      // Let the pending frame land before rasterizing.
      WidgetsBinding.instance.scheduleFrame();
      await WidgetsBinding.instance.endOfFrame;
      if (boundary.debugNeedsPaint) return null;
    }
    final image = await boundary.toImage(pixelRatio: pixelRatio);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    if (data == null) return null;
    return data.buffer.asUint8List();
  }

  /// Test seam for the file-private [_pasteBytes], so tests can pin the
  /// bracketed-wrap contract and the non-bracketed raw-passthrough contract
  /// (ConPTY handles line endings; we deliberately do NOT normalize). Not for
  /// production use.
  @visibleForTesting
  static Uint8List pasteBytesForTest(String text, {required int modeFlags}) =>
      _pasteBytes(text, modeFlags: modeFlags);

  /// Test seam for [_imagePasteTriggerBytes], so tests can pin the
  /// image-clipboard fallback emitted when a paste finds no text — see
  /// test/paste_bytes_test.dart and GitHub issue #2. Not for production use.
  @visibleForTesting
  static Uint8List imagePasteTriggerBytesForTest() => _imagePasteTriggerBytes();

  /// Pixel distance the pointer must travel from the down position
  /// before [_TerminalDragSelector] treats it as a drag. Below this
  /// threshold the inner `fa.TerminalView` owns the gesture
  /// (single-click focus, link activation, double/triple-click
  /// word/line selection). Alacritty itself uses a similar
  /// gesture-recognizer threshold; 4px is wide enough to never trigger
  /// on a stationary click but tight enough not to fight deliberate
  /// drags.
  @visibleForTesting
  static const double terminalDragSelectThresholdPx = 4.0;

  /// Vertical edge zone, in cell heights, at the top/bottom of the
  /// terminal viewport where an armed drag-select auto-scrolls. Scroll
  /// speed ramps linearly with penetration depth: 0 at the zone boundary,
  /// [terminalAutoscrollMaxSpeedCellsPerSec] at (and past) the edge
  /// itself. Cell-height units make the zone scale with the user's font
  /// size instead of a fixed pixel count.
  @visibleForTesting
  static const double terminalAutoscrollEdgeZoneCells = 2.5;

  /// Peak drag-select auto-scroll speed in cell heights per second,
  /// reached when the pointer sits at (or beyond) the viewport edge.
  @visibleForTesting
  static const double terminalAutoscrollMaxSpeedCellsPerSec = 20.0;

  /// Signed auto-scroll speed for a drag-select pointer at vertical
  /// position [dy] (Listener-local px) inside a viewport [viewportHeight]
  /// px tall with an edge zone of [zonePx] px. Returns cells/sec:
  /// positive = scroll up into history (pointer near the top edge),
  /// negative = scroll down toward the live edge (pointer near the
  /// bottom), 0 = pointer outside both zones. Penetration past an edge
  /// clamps to full speed. Pure function, extracted `@visibleForTesting`
  /// so the ramp/clamp curve is unit-testable without a live engine.
  @visibleForTesting
  static double terminalAutoscrollSpeedCellsPerSec(
    double dy,
    double viewportHeight,
    double zonePx,
  ) {
    if (zonePx <= 0) return 0;
    final top = (zonePx - dy) / zonePx;
    final bottom = (dy - (viewportHeight - zonePx)) / zonePx;
    if (top <= 0 && bottom <= 0) return 0;
    if (top > bottom) {
      return (top > 1.0 ? 1.0 : top) * terminalAutoscrollMaxSpeedCellsPerSec;
    }
    final down = bottom > 1.0 ? 1.0 : bottom;
    return -down * terminalAutoscrollMaxSpeedCellsPerSec;
  }

  /// Module-level cache: does [family] have a usable Latin 'W'
  /// advance? Keyed by the raw family string. The result is a
  /// property of the OS font set + the family name, not of any
  /// widget instance, so the cache lives outside the State.
  ///
  /// The OS font set is bounded (typically <1000 faces on a
  /// Windows install), so a plain map doesn't grow without limit
  /// over a session. If the user later installs a new font and
  /// the cache misses, the validation just runs once on the next
  /// rebuild and gets cached.
  static final Map<String, bool> _latinAdvanceCache = <String, bool>{};

  /// Returns `true` if [family] can render the ASCII characters
  /// used by [CellMetrics.measure] ("W"*20). `false` for
  /// script-specific faces (e.g. "Adobe Devanagari", "MS Mincho"),
  /// for non-existent family names, AND for broken faces whose
  /// 'W' glyph exists in the cmap but renders as 0-width — all
  /// three cases would otherwise let `CellMetrics.measure`
  /// return 0 and crash flutter_alacritty's `LayoutBuilder`
  /// with `Infinity or NaN toInt`.
  ///
  /// Detection: lay out "W"*20 in the test family and compare to
  /// the platform default. We use the same probe as the
  /// production measurement (a 20-W string) so the result
  /// predicts the production behavior. Three conditions must
  /// all hold for a family to be "Latin":
  ///
  ///   1. `testTp.width` is positive — a 0-width 'W' (broken
  ///      cmap entry, font still loading, etc.) is treated as
  ///      non-Latin and pinned to the safe fallback.
  ///   2. `testTp.width` is finite — `NaN` / `Infinity` from
  ///      a malformed font are treated as non-Latin.
  ///   3. `testTp.width` differs from the default by more than
  ///      0.1 logical pixels — a missing or non-Latin family
  ///      falls back to the default and produces the same
  ///      width; a real match produces a different width
  ///      (every installed face has at least slightly
  ///      different 'W' metrics from every other one).
  ///
  /// Threshold 0.1px is enough to separate "different face"
  /// from "same face" — the smallest reasonable advance delta
  /// between two distinct installed fonts is well above this
  /// at any default size.
  @visibleForTesting
  static bool hasLatinAdvance(String family) {
    if (family.isEmpty) return false;
    if (family == safeFontFamilyFallback) return true;
    final cached = _latinAdvanceCache[family];
    if (cached != null) return cached;

    const sample = 20;
    const probe = 'W';
    final probeText = probe * sample;
    final defaultTp = TextPainter(
      text: TextSpan(text: probeText, style: const TextStyle()),
      textDirection: TextDirection.ltr,
    )..layout();
    final testTp = TextPainter(
      text: TextSpan(
        text: probeText,
        style: TextStyle(fontFamily: family),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final testWidth = testTp.width;
    final result =
        testWidth > 0 &&
        testWidth.isFinite &&
        (testWidth - defaultTp.width).abs() > 0.1;
    _latinAdvanceCache[family] = result;
    return result;
  }

  /// The family to use as the primary in the engine's [FontConfig]
  /// and in `fa.TerminalView`'s [TerminalStyle]. Returns [family]
  /// if it has Latin 'W' advance; otherwise returns
  /// [safeFontFamilyFallback]. The original [family] (when
  /// non-Latin) should still be added to the fallback list so it
  /// covers the script it actually has glyphs for.
  @visibleForTesting
  static String effectiveLatinPrimary(String family) {
    if (family.isEmpty) return safeFontFamilyFallback;
    if (hasLatinAdvance(family)) return family;
    return safeFontFamilyFallback;
  }

  /// Clears the process-lifetime [hasLatinAdvance] memo. Called when
  /// the installed-font registry refreshes: a family probed before it
  /// was installed (0-width 'W' → cached `false`) must not stay dead
  /// for the rest of the session.
  static void invalidateLatinAdvanceCache() => _latinAdvanceCache.clear();

  /// The single source of truth for what the renderer may be handed:
  /// resolves the user's [pick] into a primary family plus the full
  /// fallback chain, used identically by `_buildConfig` (engine) and
  /// `fa.TerminalView`'s [TerminalStyle] (metrics + glyphs) so the
  /// two can never drift.
  ///
  /// A pick that is not installed on this host (checked against
  /// [InstalledFontRegistry]) never reaches the renderer: on Linux a
  /// request for a missing family is silently substituted by
  /// fontconfig with a *proportional* face, whose advance widths do
  /// not match the measured cell — the uniform wide-spacing
  /// corruption of GH #11. Dead picks pin to the bundled font
  /// [kBundledMonoFamily] instead; until the first scan lands the
  /// registry is optimistic (see
  /// [InstalledFontRegistry.isAvailable]), so a fresh install with a
  /// valid pick renders immediately.
  ///
  /// The primary additionally passes [effectiveLatinPrimary]: a
  /// script-only installed pick (e.g. "Adobe Devanagari") would
  /// otherwise measure cells from a fallback face while rendering
  /// Latin from that fallback too — pinning the primary to the safe
  /// mono default and keeping the pick first in the fallback chain
  /// gives clean Latin cells *and* the pick's native script.
  @visibleForTesting
  static ({String primary, List<String> fallback}) resolveTerminalFonts(
    String pick,
  ) {
    final usable =
        InstalledFontRegistry.instance.isAvailable(pick)
        ? pick
        : kBundledMonoFamily;
    final primary = effectiveLatinPrimary(usable);
    return (
      primary: primary,
      fallback: <String>[
        if (usable != primary) usable,
        _cjkFontFamily,
        // The platform chain terminates in the bundled font; skip
        // it when it is already the primary — the renderer tries
        // the primary before walking the chain, so a duplicate
        // entry is pure noise (and breaks list-equality consumers).
        for (final f in defaultPlatformFontFallback)
          if (f != primary) f,
      ],
    );
  }

  /// Baseline font size (drives zoom-reset). Tracked across settings
  /// changes via `didUpdateWidget` so `Ctrl+0` always returns to the
  /// value the user picked, not the one at first launch.
  double _defaultFontSize = 14.0;
  double _fontSize = 14.0;

  // Cached copy of `widget.settings.copyOnSelect` — re-read on every
  // selection-end event from `_controller` so the snapshot value at the
  // moment of the click wins (the user can toggle the setting mid-drag).
  bool _copyOnSelect = false;

  // Cached bell mode — drives both fa.TerminalView.bellDuration (visual)
  // and the SystemSound playback (audible). `none` zeroes both.
  BellMode _bellMode = BellMode.visual;

  // Cached link-click modifier — re-read on every primary-click via
  // the package's `onTapDown` callback. `ctrl` is handled by the
  // package itself (it calls `widget.onLinkActivate` on Ctrl/Cmd +
  // left-click over a hyperlink cell); the other options are
  // implemented locally in [_onTapDown].
  LinkClickModifier _linkClickModifier = LinkClickModifier.ctrl;

  // Cached OSC 9/777 notification toggle — read by [_onNotify] on
  // every event so a user can flip the setting at runtime without
  // restarting the terminal. Default off; some shells/frameworks
  // emit a high rate of iTerm2 state-form payloads that produce
  // snackbar spam.
  bool _notifyOnOsc9 = false;

  // The last selection text we saw committed to the engine's primary
  // buffer. Used to detect "selection ended AND new text was captured"
  // without having to diff against the entire selection history.
  String _lastPrimary = '';

  @override
  void initState() {
    super.initState();
    // Pull the initial settings from the surrounding
    // TerminalSettingsScope WITHOUT registering a dependency —
    // `dependOnInheritedWidgetOfExactType` isn't safe in initState
    // (the framework hasn't wired up dependencies yet). The first
    // `didChangeDependencies` call picks up the dependency and
    // re-applies if anything raced. Production code always mounts
    // us inside a scope (TerminalWorkspace), but the
    // `?? _defaultTerminalSettings` fallback keeps a stray test
    // harness from crashing if it builds a bare TerminalView.
    _settings =
        context
            .getInheritedWidgetOfExactType<TerminalSettingsScope>()
            ?.notifier
            ?.value ??
        _defaultTerminalSettings;
    _defaultFontSize = _settings!.fontSize;
    _fontSize = _defaultFontSize;
    _copyOnSelect = _settings!.copyOnSelect;
    _bellMode = _settings!.bellMode;
    _linkClickModifier = _settings!.linkClickModifier;
    _notifyOnOsc9 = _settings!.notifyOnOsc9;
    // Background alpha is a General (appearance) concern, not part of
    // TerminalSettings, so read it straight from the store and subscribe
    // for live slider/toggle changes. The effective value is the frost
    // level while frosted acrylic is on — except on Linux, where the
    // frosted backdrop is unavailable and the toggle degrades to the
    // plain opacity — and the plain opacity otherwise.
    final runtime = SettingsRuntime.instance;
    double effectiveAlpha() {
      final frosted = runtime.store.get<bool>(
        runtime.catalog.general.frostedBackground,
      );
      return effectiveBackgroundAlpha(
        frosted: frosted,
        frostLevel: runtime.store.get<double>(
          runtime.catalog.general.frostLevel,
        ),
        opacity: runtime.store.get<double>(
          runtime.catalog.general.backgroundOpacity,
        ),
      );
    }

    void onAlphaChanged(_) {
      final a = effectiveAlpha();
      if (mounted && a != _bgAlpha) setState(() => _bgAlpha = a);
    }

    _bgAlpha = effectiveAlpha();
    _opacitySub = runtime.store
        .watch<double>(runtime.catalog.general.backgroundOpacity)
        .listen(onAlphaChanged);
    _frostedSub = runtime.store
        .watch<bool>(runtime.catalog.general.frostedBackground)
        .listen(onAlphaChanged);
    _frostLevelSub = runtime.store
        .watch<double>(runtime.catalog.general.frostLevel)
        .listen(onAlphaChanged);
    if (_log.isLoggable(Level.FINE)) {
      _log.fine(
        'initState: creating engine (program="${widget.surface.program}", cwd=${widget.workingDirectory})',
      );
    }

    _engine = fa.TerminalEngine(config: _buildConfig());
    // Seed the resolved-font tracker with whatever initState's config
    // used, then follow the installed-font registry: when a scan
    // lands (Windows/macOS background, ~300 ms after boot) and the
    // resolution of the current pick changes (e.g. a dead family that
    // rendered optimistically gets pinned to the safe default), we
    // rebuild + reconfigure exactly like a font-family settings
    // change would (GH #11).
    _lastResolvedPrimary = _fontSetup.primary;
    _lastResolvedFallback = _fontSetup.fallback;
    InstalledFontRegistry.instance.addListener(_handleFontRegistryRefresh);
    // Gate the FFI getter calls — `engine.grid.rows/columns/generation`
    // each cross the FFI boundary. Once-per-tab today, but the gate
    // also future-proofs against a per-frame caller.
    if (_log.isLoggable(Level.FINE)) {
      _log.fine(
        'initState: engine created, grid rows=${_engine.grid.rows} cols=${_engine.grid.columns} gen=${_engine.grid.generation}',
      );
    }
    _controller = fa.TerminalController()..attach(_engine);
    _engine.title.addListener(_syncTitle);
    _engine.workingDir.addListener(_syncPwd);

    _clipSub = _engine.clipboardStore.listen((t) {
      Clipboard.setData(ClipboardData(text: t));
    });
    _clipLoadSub = _engine.clipboardLoad.listen((_) async {
      final data = await Clipboard.getData('text/plain');
      _engine.respondClipboardLoad(data?.text ?? '');
    });
    _bellSub = _engine.bell.listen((_) {
      // The underlying fa.TerminalView paints its own visual flash when
      // its bellDuration > zero (driven by settings.bellMode == visual).
      // Here we additionally play the system alert sound for `sound` mode
      // so the user gets audible feedback even with visual flash disabled.
      if (_bellMode == BellMode.sound) {
        SystemSound.play(SystemSoundType.alert);
      }
      // Desktop-notification source: the hub re-checks bellMode (a
      // `none` mode drops it — defense in depth, the engine already
      // skips emitting bell events when the bell duration is 0).
      widget.onAttention?.call(
        const TerminalAttention(kind: AttentionKind.bell),
      );
    });
    // OSC 9 (iTerm2) / OSC 777 (urxvt) desktop notifications. The
    // engine surfaces both as a single `notify` event whose payload
    // is either the body (OSC 9) or "title\0body" (OSC 777); we
    // decompose and surface as a SnackBar. Without this listener,
    // every `printf '\e]9;build done\a'` was silently dropped.
    _notifySub = _engine.notify.listen(_onNotify);
    // copyOnSelect: listen to the controller so we can copy to the system
    // clipboard whenever a drag-selection ends with new text. The
    // controller's primary buffer is the engine's captured selection text;
    // capturePrimary() (called on drag-end in flutter_alacritty) updates
    // it and fires notifyListeners(). We diff against `_lastPrimary` to
    // ignore redundant capture events with no new text.
    _controller.addListener(_onControllerChanged);

    // Focus-reporting inputs: pane focus (this view's FocusNode) and
    // app-window focus (shared listenable) both feed
    // [_syncFocusReport].
    _focus.addListener(_syncFocusReport);
    widget.windowFocus?.addListener(_syncFocusReport);

    _start();

    _slowHintTimer = Timer(_slowHintAfter, () {
      if (!mounted || _hasReceivedOutput.value) return;
      _showSlowHint.value = true;
    });

    // Eagerly initialize the engine's grid so the TerminalPainter has
    // something to draw on the very first paint. flutter_alacritty's
    // LayoutBuilder schedules its own `_engine.resize(...)` via a
    // post-frame callback — but that callback fires AFTER the first
    // paint, leaving `grid.rows == 0` and `painter.paint()` returning
    // early. Pre-sizing with safe defaults here ensures the first
    // frame already shows an empty (default-bg) grid; the
    // LayoutBuilder's resize on the next frame just refines it to the
    // real viewport. Without this the pane stays black until some
    // unrelated rebuild (e.g. toggling the workspace drawer) flushes
    // it.
    try {
      _log.fine('initState: calling _engine.resize(80, 24)');
      _engine.resize(columns: 80, rows: 24);
      _log.fine(
        'initState: AFTER resize, grid rows=${_engine.grid.rows} cols=${_engine.grid.columns} gen=${_engine.grid.generation}',
      );
    } catch (e, st) {
      _log.severe('initState: engine.resize threw: $e\n$st');
    }

    // Force one rebuild after the first frame so flutter_alacritty's
    // TerminalPainter actually paints the freshly-sized grid. Without
    // this, the first paint happens before the engine grid is populated
    // (the LayoutBuilder schedules engine.resize via a post-frame
    // callback, which races with the CustomPaint's first paint) and the
    // pane stays black until some unrelated rebuild (e.g. toggling the
    // workspace drawer) flushes it. A `Timer(Duration.zero)` defers past
    // the post-frame callbacks and forces a real repaint cycle.
    Timer(Duration.zero, () {
      if (mounted) {
        _log.fine(
          'Timer(zero) firing setState; grid rows=${_engine.grid.rows} cols=${_engine.grid.columns} gen=${_engine.grid.generation}',
        );
        setState(() {});
      }
    });
  }

  /// Resolved (primary, fallback-chain) for the current settings
  /// snapshot — see [resolveTerminalFonts]. Both the engine config
  /// and the widget-side TerminalStyle read this, so metrics and
  /// glyphs always agree.
  ({String primary, List<String> fallback}) get _fontSetup =>
      resolveTerminalFonts((_settings ?? _defaultTerminalSettings).fontFamily);

  // Last (primary, fallback) pair handed to the engine/painter —
  // tracked so an installed-font-registry refresh only rebuilds when
  // the resolution actually changed (see _handleFontRegistryRefresh).
  String _lastResolvedPrimary = '';
  List<String> _lastResolvedFallback = const [];

  /// Registry pulse handler: the installed-font scan turned
  /// authoritative (or a later dialog-open rescan updated it). If the
  /// resolved fonts for the current pick changed — the GH #11 case:
  /// an uninstalled family that passed the optimistic gate now pins
  /// to a guaranteed monospace default — apply the new pair the same
  /// way a font-family settings change does: a rebuild so
  /// fa.TerminalView's didUpdateWidget re-measures with the new
  /// TerminalStyle, and an engine reconfigure so the stored config
  /// (and thus future tabs) match.
  void _handleFontRegistryRefresh() {
    if (!mounted) return;
    final setup = _fontSetup;
    final primaryChanged = setup.primary != _lastResolvedPrimary;
    final fallbackChanged = !_stringListEq(setup.fallback, _lastResolvedFallback);
    if (!primaryChanged && !fallbackChanged) return;
    _lastResolvedPrimary = setup.primary;
    _lastResolvedFallback = setup.fallback;
    setState(() {});
    _engine.reconfigure(_buildConfig());
    // Same painter quirk as the font-family settings path above:
    // refreshView() bumps grid.generation so shouldRepaint fires even
    // when the old and new fonts share identical cell metrics.
    _engine.refreshView();
  }

  static bool _stringListEq(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  fa.TerminalConfig _buildConfig() {
    final s = _settings ?? _defaultTerminalSettings;
    // Bell duration: `none` disables both visual flash AND audible feedback
    // (the engine skips emitting bell events when duration is 0; the host
    // skips SystemSound.play for `none`). `visual`/`sound` both enable the
    // animation — `sound` additionally plays the system alert in the bell
    // listener above.
    final bellDurationMs = s.bellMode == BellMode.none ? 0 : 100;
    // Cache the default colors palette so we only build it once per
    // process — `defaults()` allocates a full TerminalColors + 16-ANSI
    // array, and we previously called it twice in the same expression.
    final defaultColors = _defaultColors;
    // Pack the palette's 16 ANSI colors into alacritty's wire format.
    // The TerminalSettings snapshot guarantees length == 16 (asserted
    // by the workspace when it builds the snapshot from a palette);
    // we still check defensively before copyWith so a malformed
    // extension of TerminalSettings can't crash every TerminalView.
    assert(
      s.terminalAnsiColors.length == 16,
      'terminalAnsiColors must be exactly 16 entries',
    );
    final ansiPacked = s.terminalAnsiColors
        .map(_toAlacrittyColor)
        .toList(growable: false);
    return fa.TerminalConfig.defaults().copyWith(
      // Override the full color set: background / foreground / selection
      // / ANSI all come from the active palette's [ThemePalette]
      // terminal palette (resolved in `TerminalWorkspace._initSettings`).
      //
      // The Flutter window + scaffold background (see main.dart) read
      // the same `palette.surface0` so the chrome never flashes a
      // different shade around the terminal grid; the foreground/ANSI
      // swap is what makes picking a light theme actually retint the
      // grid (the previous dark stock defaults produced light text on
      // light backgrounds).
      //
      // alpha is dropped for background/foreground — alacritty's
      // grid is always opaque. The selection overlay keeps its
      // alpha so it tints the cell underneath instead of replacing
      // it (the conventional alacritty behavior).
      colors: defaultColors.copyWith(
        background: _toAlacrittyColor(s.backgroundColor),
        foreground: _toAlacrittyColor(s.terminalForeground),
        selection: _toAlacrittyColor(s.terminalSelection),
        ansi: ansiPacked,
      ),
      font: fa.FontConfig(
        // Single source of truth: `resolveTerminalFonts` — the same
        // (primary, fallback) pair is passed to `fa.TerminalView`'s
        // TerminalStyle below, so the engine config and the paint
        // path can never drift. The pick is checked against the
        // installed-font registry first: an uninstalled family never
        // reaches the renderer (fontconfig would substitute a
        // proportional face — GH #11); the primary is additionally
        // Latin-validated so a script-only installed pick keeps a
        // clean monospace Latin baseline (see `hasLatinAdvance`).
        family: _fontSetup.primary,
        fallback: _fontSetup.fallback,
        size: _fontSize,
        lineHeight: _lineHeight,
      ),
      cursor: fa.CursorConfig(
        blinkInterval: 530,
        defaultShape: _cursorShapeFromEnum(s.cursorStyle),
        defaultBlinking: s.cursorBlink,
        blinkTimeout: 5,
      ),
      scrolling: fa.ScrollConfig(history: s.scrollbackLines, multiplier: 3),
      bell: fa.BellConfig(
        color: 0xFFFFFF,
        duration: bellDurationMs,
        animation: 'linear',
      ),
      // OSC 52 passthrough — let TUIs (opencode, tmux, neovim, zsh)
      // copy / paste via the standard escape sequence. The engine
      // raises clipboardStore / clipboardLoad events; our _clipSub /
      // _clipLoadSub bridge those to Flutter's system Clipboard, so
      // the host still owns the actual I/O end-to-end. Setting this
      // to `disabled` breaks the bridge — the engine silently drops
      // the OSC 52 bytes and the host listeners never fire, which is
      // why opencode's "copied to clipboard" toast used to lie.
      terminal: const fa.TerminalBehaviorConfig(osc52: fa.Osc52Mode.copyPaste),
    );
  }

  /// Bell duration passed to `fa.TerminalView`. Zero disables the visual
  /// flash; > zero tells fa.TerminalView to animate the bell overlay.
  Duration get _bellDurationForView =>
      _bellMode == BellMode.none ? Duration.zero : _kVisualBellDuration;

  /// Cursor tint passed to `fa.TerminalView`, packed as `0xRRGGBB`. `null`
  /// means "Auto" (the sentinel) → the painter keeps the inverse-video
  /// cursor. A program-set OSC 12 color always wins over this at paint time.
  int? get _cursorColorForView {
    final c = (_settings ?? _defaultTerminalSettings).cursorColor;
    return c == kAutoCursorColor ? null : _toAlacrittyColor(c);
  }

  /// Copy-on-select host-side hook: when the user releases a drag-selection
  /// with non-empty new text in the engine's primary buffer, copy it to
  /// the system clipboard. `_controller.primary` is updated inside
  /// `capturePrimary()` (called from flutter_alacritty's pointer code on
  /// drag-end), which fires `notifyListeners()` — that's how we get here.
  void _onControllerChanged() {
    if (!_copyOnSelect) {
      // Still remember the latest primary so flipping the toggle on later
      // doesn't trigger a stale copy.
      _lastPrimary = _controller.primary;
      return;
    }
    final primary = _controller.primary;
    if (primary.isEmpty || primary == _lastPrimary) return;
    _lastPrimary = primary;
    Clipboard.setData(ClipboardData(text: primary));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Re-applies the latest [TerminalSettings] from the surrounding
    // [TerminalSettingsScope] to the alacritty engine. Called once
    // after initState (with the same value we already cached) and
    // then every time the workspace publishes a new snapshot via
    // the notifier. No widget rebuild, no layout, no paint — just
    // an FFI `_engine.reconfigure(...)` when non-font fields
    // actually changed.
    final s = TerminalSettingsScope.of(context);
    final old = _settings;
    if (identical(old, s)) return;
    if (old != null && s == old) return;

    _settings = s;

    // Cursor color is a fa.TerminalView widget param (the painter consumes it
    // directly, not via engine config), so unlike the reconfigure-driven fields
    // below it needs a build() pass to propagate. Only rebuild when it actually
    // changed, to keep the no-rebuild design for every other setting.
    if (old == null || old.cursorColor != s.cursorColor) {
      setState(() {});
    }

    // Cache values the host-side hooks depend on so the next bell event
    // or selection-end uses the latest snapshot.
    _copyOnSelect = s.copyOnSelect;
    _bellMode = s.bellMode;
    _linkClickModifier = s.linkClickModifier;
    _notifyOnOsc9 = s.notifyOnOsc9;

    // Sync font size + baseline (zoom-reset target) so subsequent
    // builds pass the right `textStyle.size` to fa.TerminalView.
    // Note: we deliberately do NOT call _engine.reconfigure here for a
    // font-only change — fa.TerminalView updates its own metrics from
    // the new textStyle (see flutter_alacritty's didUpdateWidget) and
    // LayoutBuilder will recompute cols/rows, which would trigger a
    // cascading _pty.resize that some shells clear-on-resize (cmd.exe,
    // certain WSL bash configs). Reconfigure is reserved for non-font
    // changes (cursor, scrollback, bell).
    final fontChanged = old == null || _fontSize != s.fontSize;
    if (fontChanged) {
      _fontSize = s.fontSize;
      _defaultFontSize = s.fontSize;
    }

    // Non-font settings need to flow into the engine's live state via
    // _engine.reconfigure (scrollback limit, cursor shape/blink, bell
    // duration, font family, AND the palette-driven terminal colors).
    // Re-apply unconditionally when any of those change — it's a cheap
    // FFI call. The terminal-color fields drive the light/dark retint
    // when the user picks a new palette from the settings dropdown:
    // a switch from Mocha to Latte swaps foreground + the 16 ANSI
    // swatches, so shell apps that emit no SGR color (e.g. `cat`,
    // `ls`) instantly read on the new surface0.
    //
    // Skip reconfigure for font-size-only changes — fa.TerminalView
    // updates its own metrics from the new textStyle and LayoutBuilder
    // recomputes cols/rows. Calling reconfigure AND triggering a resize
    // cascade can wipe scrollback on some shells (cmd.exe + several
    // WSL bash configs clear-on-resize via TIOCSWINSZ). For font-family
    // changes we DO reconfigure so the engine's stored config stays in
    // sync — otherwise new tabs use the old family until restart.
    final colorsChanged =
        old == null ||
        s.backgroundColor != old.backgroundColor ||
        s.terminalForeground != old.terminalForeground ||
        s.terminalSelection != old.terminalSelection ||
        !_ansiListEq(s.terminalAnsiColors, old.terminalAnsiColors);
    final engineSideChange =
        old == null ||
        s.cursorStyle != old.cursorStyle ||
        s.cursorBlink != old.cursorBlink ||
        s.scrollbackLines != old.scrollbackLines ||
        s.bellMode != old.bellMode ||
        s.fontFamily != old.fontFamily ||
        colorsChanged;
    if (engineSideChange) {
      _engine.reconfigure(_buildConfig());
    }
    // Font-family-only changes have a render-quirk in flutter_alacritty:
    // fa.TerminalView's didUpdateWidget rebuilds the GlyphCache with the
    // new family, but TerminalPainter.shouldRepaint returns false when
    // cellWidth/cellHeight don't change (Cascadia Code → Consolas at the
    // same font size have identical metrics). The new painter is set on
    // RenderCustomPaint but `markNeedsPaint` is never called, so the
    // screen stays on the OLD glyphs until the next grid/blink update
    // arrives. `_engine.reconfigure()` already calls `refreshView()`
    // which bumps grid.generation — that bumps _paintGeneration on
    // the next painter construction, so shouldRepaint fires.
    // Explicitly call refreshView() again here as a belt-and-suspenders
    // for the case where fontFamily was the only field that changed
    // AND the painter construction runs after the first refreshView.
    if (old != null && s.fontFamily != old.fontFamily) {
      _engine.refreshView();
    }
  }

  @override
  void didUpdateWidget(covariant TerminalView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Re-attach the focus-report listener if the host swapped the
    // window-focus listenable, otherwise the old listenable would
    // keep _syncFocusReport attached and the new one would never
    // fire. Harmless when the listenable is identical (AppShell
    // passes one long-lived ValueNotifier).
    if (widget.windowFocus != oldWidget.windowFocus) {
      oldWidget.windowFocus?.removeListener(_syncFocusReport);
      widget.windowFocus?.addListener(_syncFocusReport);
      _syncFocusReport();
    }
  }

  /// Re-quote [s] so it survives `cmd.exe`'s `/c` parser as a single token.
  ///
  /// We launch every shell as `cmd.exe /c "<exe>" <args...>` (see
  /// [_buildPtyLaunchArgs] for why). flutter_pty's Windows `build_command`
  /// joins `program` and each arg with a bare space — no quoting — so any
  /// token containing a space (e.g. `C:\Program Files\…`) must be wrapped
  /// here, or cmd/CreateProcessW would split it into `C:\Program` +
  /// `Files\…` and the shell would fail to find its own executable (the
  /// historical "C: Program" first-click crash).
  ///
  /// Backslashes are left alone — paths like `C:\Program Files\pwsh\pwsh.exe`
  /// round-trip cleanly because no backslash immediately precedes a quote in
  /// our token set (we only emit exec paths and readline-style flag args,
  /// never arbitrary user input). This is intentionally simpler than
  /// CommandLineToArgvW's full CRLF/backslash-pairing rules.
  static String _quoteForCmd(String s) {
    if (!s.contains(RegExp(r'[\s"]'))) return s;
    return '"${s.replaceAll('"', r'\"')}"';
  }

  /// Build the `(program, args)` pair to hand to [fa.FlutterPtyBackend].
  ///
  /// **Windows only** — workaround for a flutter_pty 0.4.2 spawn quirk: the
  /// native `build_command` (flutter_pty/src/flutter_pty_win.c) emits
  /// `<executable> <executable> <args...>` because the Dart binding sets
  /// `argv[0] = executable` AND `build_command` also iterates `arguments`
  /// starting at index 0. CreateProcessW with a NULL lpApplicationName
  /// takes the first token as the child's argv[0] and passes the rest as
  /// argv[1..n]. cmd.exe and Windows PowerShell tolerate the stray extra
  /// positional; pwsh, wsl.exe, and bash do not:
  ///   pwsh → `Processing -File '<own path>' failed: no .ps1 extension`
  ///   wsl  → `runs the path as a Linux command` → "command not found"
  ///   bash → `<own path>: cannot execute binary file`
  ///
  /// We therefore launch every Windows shell wrapped in
  /// `cmd.exe /c "<real> <args>"`. The doubled token becomes a harmless
  /// extra `cmd.exe` before `/c` (cmd ignores positionals before `/c`),
  /// and the real invocation rides untouched in the /c payload. Verified:
  /// `cmd.exe cmd.exe /c "<exe> <args>"` launches pwsh / bash / wsl
  /// correctly.
  ///
  /// **macOS and Linux** launch the shell directly — no ConPTY, no
  /// doubled-token bug — so the program and args pass through untouched
  /// (no `cmd.exe` wrapper, no [_quoteForCmd] quoting). The
  /// `Platform.isWindows` guard below is the single decision point; the
  /// POSIX branch is a plain passthrough.
  ///
  /// We deliberately do NOT pass `-NoProfile` to PowerShell: that flag
  /// suppresses the user's `$PROFILE` (Microsoft.PowerShell_profile.ps1),
  /// which is where prompt customizers — oh-my-posh, oh-my-pwsh, starship,
  /// imported modules — load. Suppressing it was issue #1: the user's
  /// oh-my-pwsh prompt never appeared. Windows Terminal loads `$PROFILE`
  /// by default; we match that. A profile containing errors will now
  /// surface its error text on startup, which is the correct behavior.
  static (String, List<String>) _buildPtyLaunchArgs(
    String program,
    List<String> args,
  ) {
    if (program.isEmpty) {
      // No profile — let flutter_alacritty fall back to $SHELL/cmd.
      return ('', const <String>[]);
    }
    // Windows-only ConPTY workaround (see the dartdoc above). macOS and
    // Linux have no spawn quirk to paper over, so the program and args
    // are returned exactly as the profile declared them.
    if (!Platform.isWindows) {
      return (program, args);
    }
    return (
      'cmd.exe',
      <String>['/c', _quoteForCmd(program), ...args.map(_quoteForCmd)],
    );
  }

  /// Test seam for [_buildPtyLaunchArgs], so tests can pin that PowerShell
  /// launches load `$PROFILE` (no `-NoProfile`) while non-PowerShell shells
  /// are unaffected. Not for production use.
  @visibleForTesting
  static (String, List<String>) ptyLaunchArgsForTest(
    String program,
    List<String> args,
  ) => _buildPtyLaunchArgs(program, args);

  /// Spawn the configured shell via [fa.FlutterPtyBackend].
  void _start() {
    final (ptyProgram, ptyArgs) = _buildPtyLaunchArgs(
      widget.surface.program,
      widget.surface.args,
    );
    final cwd = widget.surface.spawnCwd ?? widget.workingDirectory;

    _log.fine(
      '_start: ptyProgram=$ptyProgram ptyArgs=$ptyArgs (program="${widget.surface.program}") cwd=$cwd',
    );
    final pty = fa.FlutterPtyBackend(
      rows: 24,
      columns: 80,
      shell: fa.ShellConfig(
        program: ptyProgram.isEmpty ? null : ptyProgram,
        args: ptyArgs,
        workingDirectory: cwd,
        env: widget.surface.env,
      ),
    );
    _pty = pty;
    _log.fine('_start: PTY backend created');

    _engineOutputSub = _engine.output.listen(pty.write);
    _outputSub = pty.output.listen(
      (bytes) {
        if (!_hasReceivedOutput.value) {
          _hasReceivedOutput.value = true;
          _slowHintTimer?.cancel();
          // Gate the `DateTime.now()` + arithmetic in the message —
          // the framework would skip the emit at OFF level, but
          // argument evaluation still runs otherwise.
          if (_log.isLoggable(Level.INFO)) {
            _log.info(
              'FIRST PTY OUTPUT: ${bytes.length} bytes (after ${DateTime.now().millisecondsSinceEpoch - _startTimeMs}ms)',
            );
          }
        }
        // Accumulate into [_outputBuffer] and (re)start a one-shot flush
        // timer. The first chunk arms the timer; subsequent chunks within
        // the window are folded into the same batch. The result is one
        // FFI call to `feedWithKitty` per [_flushInterval] instead of one
        // per ConPTY read — see [_flushOutput] and the field doc above.
        _outputBuffer.add(bytes);
        _flushTimer ??= Timer(_flushInterval, _flushOutput);
      },
      onDone: () {
        _log.info('PTY output stream done; calling _markExited');
        // Drain any pending bytes synchronously before signaling exit so
        // the trailing bytes from the dying shell aren't lost or held
        // until the next tick.
        _flushOutput();
        _markExited();
      },
    );
    pty.exitCode.then((code) {
      _log.info('PTY exitCode=$code');
      _markExited();
    });
  }

  late final int _startTimeMs = DateTime.now().millisecondsSinceEpoch;

  /// Drain [_outputBuffer] into one [_engine.feedWithKitty] call.
  ///
  /// `feedWithKitty` answers Kitty keyboard-protocol capability queries
  /// (`CSI ? u`) and applies flag pushes (`CSI > ... u`), writing
  /// responses back via `engine.write` (= PTY input). Apps like opencode
  /// / Claude Code / Codex CLI enable flag 1 ("disambiguate escape
  /// codes") in response, which makes Shift+Enter arrive as `CSI 13 ; 2 u`
  /// instead of legacy `\r` — matching how real alacritty behaves and
  /// giving those TUIs a way to bind multiline entry to Shift+Enter.
  ///
  /// Coalescing the per-chunk FFI calls into one per [_flushInterval]
  /// collapses thousands of micro-FFI calls/sec (under `cat` of a large
  /// file or a build log) into one per frame budget, while keeping
  /// end-to-end latency under one 60 Hz frame.
  void _flushOutput() {
    _flushTimer = null;
    if (_outputBuffer.isEmpty) return;
    final batch = _outputBuffer.takeBytes();
    _outputBuffer.clear();
    // Remote-control tap (Feishu): mirror every PTY output batch to
    // broadcast listeners. Zero listeners in the common case; see
    // [outputTap].
    _outputTap?.add(batch);
    // OSC 7 pre-scan (Dart-side): the Rust engine's own OSC 7 pre-parser
    // stops scanning a batch at the first OSC it doesn't know (title
    // OSC 2 / OSC 1 — emitted around every oh-my-zsh prompt), silently
    // dropping any OSC 7 later in the batch. See Osc7Scanner's dartdoc.
    // The scanner sees the exact bytes the engine sees, handles sequences
    // split across batches, and reports payloads in the engine's format
    // (raw `file://host/path`).
    final osc7Payloads = _osc7Scanner.scan(batch);
    for (final payload in osc7Payloads) {
      _pushPwd(stripFileUri(payload));
    }
    // OSC 133 shell-integration marks (command started / finished).
    // Same rationale as the OSC 7 pre-scan: the engine's pre-parser
    // drops non-7/9/777 OSCs, so the Dart side extracts them from the
    // same bytes the engine is about to parse.
    for (final mark in _osc133Scanner.scan(batch)) {
      _onOsc133Mark(mark);
    }
    // Kitty OSC 99 notifications (opencode "attention") — same
    // rationale: the engine doesn't extract OSC 99 at all.
    for (final event in _osc99Scanner.scan(batch)) {
      _onOsc99Event(event);
    }
    // Focus-reporting mode requests (CSI ? 1004 h/l) — the engine
    // parses the mode but the host owns the actual reports.
    final focusMode = _csiModeScanner.scan(batch);
    if (focusMode != null) {
      _onFocusReportMode(focusMode);
    }
    // Off-screen clone capture in flight: the clone (listening on
    // the tap above) parses this batch; the visible engine skips it
    // — the frames belong to the capture's oversized PTY and would
    // corrupt the frozen view. See [captureTuiCloneText].
    if (_captureFreeze) return;
    _engine.feedWithKitty(batch);
  }

  /// Handle one parsed OSC 99 event: answer capability probes, and
  /// accumulate/flush notification payloads into the attention
  /// pipeline.
  void _onOsc99Event(Osc99Event event) {
    switch (event) {
      case Osc99Probe():
        // Advertise support so OpenTUI keeps delivering
        // notifications instead of falling back to silence.
        _engine.write(
          Uint8List.fromList(Osc99ProbeReply.reply(event.identifier)),
        );
      case Osc99Close():
        // Close requests target updates of previously-shown OS
        // notifications; Octodo's banners are transient and cleared
        // on read, so there is nothing to withdraw. Per the kitty
        // protocol the id is finished — drop any never-completed
        // chunked payload for it so a crashed/abandoned chunk stream
        // can't linger (and re-attach to a future re-use of the id).
        _osc99Pending.remove(event.identifier);
        break;
      case Osc99Payload():
        final id = event.identifier;
        final pending = id.isEmpty ? null : _osc99Pending[id];
        var title = pending?.$1 ?? '';
        var body = pending?.$2 ?? '';
        if (event.isTitle) {
          title = title.isEmpty ? event.text : '$title${event.text}';
        } else {
          body = '$body${event.text}';
        }
        if (!event.done) {
          if (id.isNotEmpty) {
            // Insertion-order eviction: see [_osc99PendingMax].
            while (_osc99Pending.length >= _osc99PendingMax) {
              _osc99Pending.remove(_osc99Pending.keys.first);
            }
            _osc99Pending[id] = (title, body);
          }
          return;
        }
        _osc99Pending.remove(id);
        if (title.isEmpty && body.isEmpty) return;
        _log.fine('OSC99 notify (title=${title.isEmpty ? "-" : title}'
            ' body=${body.isEmpty ? "-" : body})');
        widget.onAttention?.call(
          TerminalAttention(
            kind: AttentionKind.oscNotify,
            title: title.isEmpty ? null : title,
            body: body,
          ),
        );
    }
  }

  /// The app enabled/disabled focus reporting (DECSET 1004). On
  /// enable, immediately report the current focus so TUIs don't sit
  /// in their "unknown" focus state waiting for the first transition.
  void _onFocusReportMode(bool enabled) {
    _focusReportEnabled = enabled;
    _lastFocusSent = null;
    _log.fine('focus reporting ${enabled ? 'enabled' : 'disabled'}');
    if (enabled) _syncFocusReport();
  }

  /// Reconcile the app's view of terminal focus with reality:
  /// focused = this pane has keyboard focus AND the app window is
  /// focused. Sends `CSI I` / `CSI O` on transitions only.
  void _syncFocusReport() {
    if (!_focusReportEnabled || _pty == null) return;
    final desired = _focus.hasFocus && (widget.windowFocus?.value ?? true);
    if (_lastFocusSent == desired) return;
    _lastFocusSent = desired;
    _engine.write(Uint8List.fromList([0x1b, 0x5b, desired ? 0x49 : 0x4f]));
    _log.fine('focus report: ${desired ? 'CSI I' : 'CSI O'}');
  }

  /// OSC 133 mark handler. `C` timestamps the command start (restarted
  /// if a previous `C` never saw its `D` — nested/aborted cases);
  /// `D;\<rc\>` computes the duration and emits the attention event.
  /// `A` / `B` (prompt/input marks) are currently ignored.
  void _onOsc133Mark(String mark) {
    if (mark.startsWith('C')) {
      // `C;<epoch-ms>` (pwsh integration): the command's real start
      // time from the shell's own history timestamps — exact even
      // though the mark arrives at prompt time. Bare `C` (bash PS0 /
      // VS Code / WezTerm integrations) fires pre-execution, so
      // wall-clock now() is right there.
      final epochMs = int.tryParse(mark.length > 2 ? mark.substring(2) : '');
      _cmdStartedAt = epochMs == null
          ? DateTime.now()
          : DateTime.fromMillisecondsSinceEpoch(epochMs);
      return;
    }
    if (mark.startsWith('D')) {
      final startedAt = _cmdStartedAt;
      _cmdStartedAt = null;
      if (startedAt == null) return;
      final rcPart = mark.length > 2 ? mark.substring(2) : '';
      final rc = int.tryParse(rcPart) ?? 0;
      widget.onAttention?.call(
        TerminalAttention(
          kind: AttentionKind.commandFinished,
          exitCode: rc,
          duration: DateTime.now().difference(startedAt),
        ),
      );
    }
  }

  void _markExited() {
    if (_exited.value || !mounted) return;
    _log.fine('_markExited fired');
    _exited.value = true;
    widget.onExited?.call();
  }

  // ── Engine → host signal forwarding ──────────────────────────────

  void _syncTitle() {
    final title = _engine.title.value;
    if (title == _lastTitle) return;
    _lastTitle = title;
    widget.onTitleChanged?.call(title);

    final profile = widget.surface.profile;
    if (profile == null) return;

    // Nushell on Windows: ConPTY eats OSC 7, so we can't get cwd from
    // the engine's workingDir. Instead, parse it from the OSC 2 title,
    // which Nushell sets to the cwd (abbreviated with ~ for home).
    // Format: "~/src/octodo" or "C:\Users\qisha\src\octodo" or
    //         "~/src/octodo> cd" (after running a command).
    if (profile.isNushell) {
      final cwd = _extractCwdFromNuTitle(title);
      if (cwd != null) {
        _lastPwd = cwd;
        widget.onPwdChanged?.call(cwd);
      }
      return;
    }

    // PowerShell: the injected `prompt` override (see
    // `TerminalWorkspace._writePwshInitScript`) emits
    // "PowerShell - <cwd>" as the OSC 2 title after each prompt. ConPTY
    // eats OSC 7 from PowerShell, so this title-based path is the only
    // cwd channel we have.
    if (profile.isPowerShell) {
      final cwd = _extractCwdFromPwshTitle(title);
      if (cwd != null) {
        _lastPwd = cwd;
        widget.onPwdChanged?.call(cwd);
      }
      return;
    }
  }

  /// Extract the working directory from a PowerShell OSC 2 title string.
  ///
  /// The init script injected at PowerShell spawn (see
  /// `TerminalWorkspace._writePwshInitScript`) overrides `prompt` to
  /// emit `PowerShell - <cwd>` as the OSC 2 title *after* each prompt
  /// (so it wins over any title set by oh-my-posh / starship).
  /// Parsing is the inverse of that emission.
  ///
  /// Format: `PowerShell - C:\Users\qisha\src\octodo`
  ///
  /// Returns null when the title doesn't match the expected shape —
  /// e.g. the user manually redefined `prompt` mid-session and the
  /// title is now something custom. In that case we leave [_lastPwd]
  /// alone rather than clobbering it with garbage.
  String? _extractCwdFromPwshTitle(String title) {
    const prefix = 'PowerShell - ';
    if (!title.startsWith(prefix)) return null;
    final path = title.substring(prefix.length);
    if (path.isEmpty) return null;
    // Accept Windows drive paths (C:\…, D:/…) and UNC paths (\\server\share).
    // Reject anything else so we don't feed malformed titles to the
    // workspace-level cwd memory.
    final isDrive = RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path);
    final isUnc = path.startsWith(r'\\');
    if (!isDrive && !isUnc) return null;
    return path;
  }

  /// Extract the working directory from a Nushell OSC 2 title string.
  ///
  /// Nushell's default title format (when `shell_integration.osc2` is
  /// on, which is the default) is the cwd path, optionally abbreviated
  /// with `~` for the home directory, optionally followed by `> cmd`
  /// after a command is run.
  ///
  /// Returns null if the title doesn't look like a path.
  String? _extractCwdFromNuTitle(String title) {
    var path = title;
    // Strip command suffix ("path> cmd").
    final gtIdx = path.indexOf('> ');
    if (gtIdx > 0) {
      path = path.substring(0, gtIdx);
    }
    if (path.isEmpty || path == '~') {
      // Bare "~" → use homePath if available.
      final home = widget.surface.homePath;
      return home;
    }
    // Expand leading ~ to home directory.
    if (path.startsWith('~')) {
      final home = widget.surface.homePath;
      if (home != null) {
        path = '$home${path.substring(1)}';
      } else {
        return null;
      }
    }
    // Validate: must be a Windows drive path.
    if (!RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path)) return null;
    return path;
  }

  void _syncPwd() {
    _pushPwd(stripFileUri(_engine.workingDir.value));
  }

  /// Record [pwd] as this terminal's current working directory and forward
  /// it to the host via `onPwdChanged` — the single sink shared by the
  /// engine's OSC 7 channel ([_syncPwd]) and the Dart-side pre-scan in
  /// [_flushOutput]. Duplicate reports (both channels firing for the same
  /// emission, e.g. at shell spawn) collapse on the [_lastPwd] check.
  void _pushPwd(String pwd) {
    if (pwd.isEmpty || pwd == _lastPwd) return;
    _lastPwd = pwd;
    widget.onPwdChanged?.call(pwd);
  }

  // ── Focus ────────────────────────────────────────────────────────

  /// Request input focus for this terminal.
  void requestFocus() => _focus.requestFocus();

  /// Whether this terminal currently has input focus.
  bool get hasFocus => _focus.hasFocus;

  // ── Font zoom ────────────────────────────────────────────────────
  //
  // Font-size state lives in alacritty's engine (the engine holds the
  // configured font size and re-emits it on `reconfigure(...)`). Our
  // job is to mirror it locally so the `fa.TerminalStyle` we pass to
  // `fa.TerminalView` matches the engine's view of the world. The
  // `Ctrl+=` / `Ctrl+-` / `Ctrl+0` shortcuts are wired directly into
  // alacritty's `defaultTerminalActions` via the extended
  // `shortcuts:` map we hand `fa.TerminalView` in `build()` — see
  // `_alacrittyShortcutsWithShiftVariants` below.

  void _onViewportResize(int cols, int rows) {
    // A clone capture owns the PTY size right now; the next real
    // viewport change re-syncs after it restores.
    if (_captureActive) return;
    // Gate the three FFI getters — this fires on every drag-resize
    // tick (LayoutBuilder.postFrame → onViewportResize) and the
    // grid property reads cross the FFI boundary.
    if (_log.isLoggable(Level.FINE)) {
      _log.fine(
        '_onViewportResize: cols=$cols rows=$rows (engine grid=${_engine.grid.rows}x${_engine.grid.columns} gen=${_engine.grid.generation})',
      );
    }
    _pty?.resize(rows, cols);
  }

  // ── Mouse: right-click = copy/paste, left-click = focus ────────────

  Future<void> _onSecondaryTapUp(
    TapUpDetails details,
    fa.CellOffset cell,
  ) async {
    // Alacritty's right-click convention: copy if there's a selection,
    // otherwise paste from the system clipboard.
    final text = _engine.selectionText();
    if (text != null && text.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: text));
    } else {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final t = data?.text;
      final modeFlags = _engine.grid.modeFlags;
      _controller.onTerminalInputStart();
      _engine.write(
        (t != null && t.isNotEmpty)
            ? _pasteBytes(t, modeFlags: modeFlags)
            : _imagePasteTriggerBytes(),
      );
    }
  }

  Future<void> _onLinkActivate(String uri) async {
    final target = Uri.tryParse(uri);
    if (target == null) return;
    // Scheme gate (GH issue #5): OSC 8 display text is decoupled from
    // the underlying URI, so a Ctrl+click signals "open a link", not
    // "launch whatever handler owns this scheme". Web links and plain
    // local files go straight through; everything else stops at a
    // confirm-and-reveal dialog first.
    if (classifyLinkUri(target) == LinkGateDecision.confirmFirst) {
      final approved = await _confirmOpenLink(target);
      if (!approved) {
        _log.info('user declined to open link: $target');
        return;
      }
    }
    final ok = await launchUrl(target, mode: LaunchMode.externalApplication);
    if (!ok && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Could not open $target')));
    }
  }

  /// Confirm-and-reveal dialog for links outside the open-directly
  /// set (non-web schemes, executables, UNC shares). The point is not
  /// the yes/no — it's showing the user the exact URI, scheme
  /// included, before the OS dispatches it. Cancel is autofocus so
  /// Enter dismisses safely, matching `_confirmClose` in main.dart.
  Future<bool> _confirmOpenLink(Uri target) async {
    final palette = context.palette;
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => AlertDialog(
        title: const Text('Open this link?'),
        // Scrollable so a hostile multi-kilobyte URI can't blow up the
        // dialog height; selectable so the user can copy it out and
        // inspect it elsewhere.
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(linkConfirmReason(target)),
              const SizedBox(height: 12),
              SelectableText(
                target.toString(),
                style: TextStyle(
                  // The bundled monospace font — resolves in-engine,
                  // so the link text can never fall through to a
                  // substituted proportional face.
                  fontFamily: kBundledMonoFamily,
                  fontSize: 12,
                  color: palette.textPrimary,
                ),
              ),
            ],
          ),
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
            child: const Text('Open anyway'),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  /// Secondary link-open path for non-Ctrl link modifiers.
  ///
  /// The package's built-in handler fires on Ctrl/Cmd + left-click and
  /// calls `widget.onLinkActivate` (which we wire to [_onLinkActivate]
  /// unconditionally — so Ctrl+click always works as a fallback). When
  /// the user picks Alt / Shift / None we additionally intercept here,
  /// look up the hyperlink at the tapped cell, and open it ourselves.
  ///
  /// Caveat: the package's selection path runs after `onTapDown`, so a
  /// single-cell empty selection may briefly anchor at the click site
  /// for the Alt/Shift/None cases. Visually invisible — selection only
  /// paints when non-empty — and the trade-off for letting the user
  /// pick a modifier that doesn't collide with shell bindings.
  void _onTapDown(TapDownDetails details, fa.CellOffset cell) {
    if (_linkClickModifier == LinkClickModifier.ctrl) return;
    final hw = HardwareKeyboard.instance;
    final modifierSatisfied = switch (_linkClickModifier) {
      LinkClickModifier.ctrl => false, // unreachable — package handles
      LinkClickModifier.alt => hw.isAltPressed,
      LinkClickModifier.shift => hw.isShiftPressed,
      LinkClickModifier.none => true,
    };
    if (!modifierSatisfied) return;
    final uri = _engine.hyperlinkAt(cell.row, cell.column);
    if (uri != null) _onLinkActivate(uri);
  }

  /// OSC 9 / OSC 777 desktop notification handler.
  ///
  /// The engine collapses both protocols into a single string payload:
  /// OSC 9 (iTerm2: `ESC ] 9 ; <body> ST`) sends just the body, while
  /// OSC 777 (urxvt: `ESC ] 777 ; notify ; <title> ; <body> ST`) sends
  /// `"title\0body"`. We split on the NUL and default the title when
  /// absent. The event fans out to BOTH consumers:
  ///
  ///   1. the legacy snackbar path — gated by `terminal.notifyOnOsc9`
  ///      (default off), shown via [ScaffoldMessenger]; and
  ///   2. the desktop-notification pipeline — forwarded unfiltered to
  ///      [TerminalView.onAttention]; the hub applies its own noise
  ///      filter (drops the iTerm2 state form `4;\<s\>;\<p\>`) and
  ///      suppression. Keeping this path unfiltered here means the
  ///      snackbar's default-off rationale (noise) is solved at the
  ///      hub, not by dropping events at the source.
  ///
  /// flutter_alacritty surfaces the OSC 9 plain-text form and the OSC 9
  /// state form as the same `notify` event, so we cannot tell them
  /// apart from the body — the hub's regex is the discriminator.
  void _onNotify(String payload) {
    if (!mounted) return;
    String title;
    String body;
    final zeroIdx = payload.indexOf('\x00');
    if (zeroIdx >= 0) {
      title = payload.substring(0, zeroIdx);
      body = payload.substring(zeroIdx + 1);
    } else {
      title = '';
      body = payload;
    }

    // Desktop-notification pipeline (unfiltered — see the doc above).
    widget.onAttention?.call(
      TerminalAttention(
        kind: AttentionKind.oscNotify,
        title: title,
        body: body,
      ),
    );

    // Legacy snackbar path (opt-in, unchanged).
    if (!_notifyOnOsc9) {
      if (_log.isLoggable(Level.FINE)) {
        _log.fine(
          'OSC 9/777 notification suppressed (setting off): "$payload"',
        );
      }
      return;
    }
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.showSnackBar(
      SnackBar(
        content: Text(title.isEmpty ? body : '$title: $body'),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  // ── Clipboard / readline shortcuts ────────────────────────────────

  void _sendCtrlU() => _engine.write(Uint8List.fromList([0x15]));
  void _sendCtrlK() => _engine.write(Uint8List.fromList([0x0b]));
  void _sendCtrlL() => _engine.write(Uint8List.fromList([0x0c]));
  void _sendCtrlA() => _engine.write(Uint8List.fromList([0x01]));
  void _sendCtrlE() => _engine.write(Uint8List.fromList([0x05]));

  void _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final t = data?.text;
    final modeFlags = _engine.grid.modeFlags;
    _controller.onTerminalInputStart();
    _engine.write(
      (t != null && t.isNotEmpty)
          ? _pasteBytes(t, modeFlags: modeFlags)
          : _imagePasteTriggerBytes(),
    );
  }

  void _copySelectionToClipboard() {
    final text = _engine.selectionText();
    if (text == null || text.isEmpty) return;
    Clipboard.setData(ClipboardData(text: text));
  }

  void _scrollPage(int direction) {
    final rows = _engine.grid.rows;
    if (rows <= 0) return;
    _engine.scrollLines(rows * direction);
  }

  /// Fast scroll — used by `Shift+PageUp/Down`. Steps [_kFastScrollPages]
  /// pages at a time so users can blow through long scrollback without
  /// mashing the key.
  void _scrollPageFast(int direction) =>
      _scrollPage(direction * _kFastScrollPages);

  /// Signed page count for a Shift+PageUp/PageDown press: `+5` for PageUp,
  /// `-5` for PageDown, `null` for every other key.
  ///
  /// Bare PageUp/PageDown return `null` on purpose — they are PTY input
  /// (`ESC [ 5 ~` / `ESC [ 6 ~`), not scrollback scrolling, so nothing in
  /// the emulator may consume them (GitHub issue #14). Only the Shift
  /// forms are the emulator's. The primary path is the [_ScrollFastIntent]
  /// binding in [_alacrittyShortcutsWithShiftVariants]; this predicate is
  /// the same policy expressed for [_handleKeyFallback] and for tests, so
  /// the two layers can't drift apart.
  @visibleForTesting
  static int? shiftPageScrollPages(
    LogicalKeyboardKey key, {
    required bool shiftPressed,
  }) {
    if (!shiftPressed) return null;
    if (key == LogicalKeyboardKey.pageUp) return _kFastScrollPages;
    if (key == LogicalKeyboardKey.pageDown) return -_kFastScrollPages;
    return null;
  }

  // ── Alacritty shortcut map (zoom extensions) ────────────────────
  //
  // Alacritty owns font-size state — re-emitting it through
  // `_engine.reconfigure(_buildConfig())` requires engine-level access
  // we don't (and shouldn't) duplicate. Instead, we hand
  // `fa.TerminalView` a shortcuts map that bundles alacritty's
  // stock `defaultTerminalShortcuts` with our `Ctrl+Shift+…` variants
  // — the upstream alacritty project only configures the unshifted
  // forms (`Ctrl+=` / `Ctrl+-` / `Ctrl+0`), so without the shift
  // extensions a `Ctrl+Shift+=` press would fall through to
  // `encodeKey` and write `+` into the PTY instead of zooming.
  //
  // `fa.TerminalView`'s `_onKeyFallback` consults
  // `widget.shortcuts ?? defaultTerminalShortcuts`, so by passing a
  // non-null map we fully replace the stock bindings with this
  // extended set. We must therefore explicitly re-include every
  // binding alacritty ships in `defaultTerminalShortcuts` (Copy,
  // Paste, ToggleSearch, plus the unshifted zoom forms).
  //
  // PageUp/PageDown are deliberately ABSENT from this map (GitHub issue
  // #14). Bare page keys are ordinary PTY input: xterm, alacritty, kitty,
  // iTerm2 and Windows Terminal all hand `ESC [ 5 ~` / `ESC [ 6 ~` to the
  // running program so full-screen apps (less, vim, opencode) page
  // themselves. Because this map replaces the stock one wholesale,
  // omitting the keys is exactly what lets `fa.TerminalView._onKeyFallback`
  // fall through to `encodeKeyWithKitty` and write those bytes. Only the
  // Shift forms belong to the emulator (local scrollback,
  // [_kFastScrollPages] pages per press) — and they are deliberately not
  // gated on screen mode: Shift+PageUp/Down means "scroll my history" in
  // every mode (Windows Terminal / iTerm2 behavior), and in the alternate
  // screen there is no history, so `engine.scrollLines` is a silent no-op.
  static final Map<ShortcutActivator, Intent>
  _alacrittyShortcutsWithShiftVariants = <ShortcutActivator, Intent>{
    ...defaultTerminalShortcuts,
    // ── Platform-aware re-binds (the ⌘V-doesn't-paste bug) ──────────
    //
    // `defaultTerminalShortcuts` (spread above) and every explicit
    // `control: true` entry below hardcode Ctrl as the modifier. On
    // macOS the primary modifier is Cmd, and `SingleActivator.accepts`
    // requires an EXACT modifier match — so ⌘V / ⌘⇧V / ⌘⇧C / ⌘= / ⌘- /
    // ⌘0 all missed this map, fell through `_onKeyFallback` into
    // `encodeKeyWithKitty`, and wrote kitty `super+v`-style bytes into
    // the PTY instead of pasting / zooming. `primary(...)` builds the
    // Cmd+… form on macOS and the identical Ctrl+… form on
    // Windows/Linux. Note: `SingleActivator` uses IDENTITY equality as
    // a map key (flutter_alacritty's own `key_bindings.dart` documents
    // the same gotcha), so on Windows/Linux these entries COEXIST with
    // the equivalent stock ones from the spread above rather than
    // replacing them — harmless, because identical chords dispatch
    // identical intents and `_onKeyFallback` picks the first match in
    // insertion order.
    //
    // Passthrough note: on macOS these ⌘-chords are now consumed by
    // the app and never reach the PTY as kitty `super+…` sequences.
    primary(LogicalKeyboardKey.keyV): const fa.PasteIntent(),
    primary(LogicalKeyboardKey.keyV, shift: true): const fa.PasteIntent(),
    primary(LogicalKeyboardKey.keyC, shift: true): const fa.CopyIntent(),
    primary(LogicalKeyboardKey.equal): const IncreaseFontSizeIntent(),
    primary(LogicalKeyboardKey.numpadAdd): const IncreaseFontSizeIntent(),
    primary(LogicalKeyboardKey.minus): const DecreaseFontSizeIntent(),
    primary(LogicalKeyboardKey.numpadSubtract): const DecreaseFontSizeIntent(),
    primary(LogicalKeyboardKey.digit0): const ResetFontSizeIntent(),
    primary(LogicalKeyboardKey.numpad0): const ResetFontSizeIntent(),
    // Shift variants of the zoom bindings. The unshifted forms are
    // covered by the `primary(...)` re-binds above; alacritty's stock
    // map ships neither the shift variants nor their Cmd forms.
    primary(LogicalKeyboardKey.equal, shift: true):
        const IncreaseFontSizeIntent(),
    primary(LogicalKeyboardKey.add, shift: true):
        const IncreaseFontSizeIntent(),
    primary(LogicalKeyboardKey.minus, shift: true):
        const DecreaseFontSizeIntent(),
    primary(LogicalKeyboardKey.numpadSubtract, shift: true):
        const DecreaseFontSizeIntent(),
    primary(LogicalKeyboardKey.digit0, shift: true):
        const ResetFontSizeIntent(),
    primary(LogicalKeyboardKey.numpad0, shift: true):
        const ResetFontSizeIntent(),
    // Bare Ctrl+V and Shift+Insert → PasteIntent. FA's stock
    // `defaultTerminalShortcuts` only ships Ctrl+Shift+V; without these the
    // bare forms would fall through to `_onKeyFallback`'s `encodeKey` and
    // write a raw 0x16 (Ctrl+V control byte) — wrong for text paste and with
    // no image-clipboard handling. Routing through PasteIntent hits our
    // image-aware [_pasteFromClipboard] override in [_alacrittyActions]
    // (text → bracketed paste bytes; image-only clipboard → 0x16 so the
    // foreground app — opencode/MimoCode — can read the image itself).
    // The Ctrl+V form is kept on macOS alongside the ⌘V re-bind above so
    // existing muscle memory (and Ctrl+V-pasting TUI hosts) keep working.
    // These are deliberately NOT bound at the app level (TerminalBindings):
    // that delegation path through _AppShellState didn't deliver the image
    // trigger reliably, while this path calls _pasteFromClipboard directly
    // on this TerminalViewState. See GitHub issue #2.
    SingleActivator(LogicalKeyboardKey.keyV, control: true):
        const fa.PasteIntent(),
    SingleActivator(LogicalKeyboardKey.insert, shift: true):
        const fa.PasteIntent(),
    // Shift+PageUp/PageDown → [_kFastScrollPages]-page scrollback scroll.
    // The only page-key bindings in this map; see the passthrough note above.
    SingleActivator(LogicalKeyboardKey.pageUp, shift: true):
        const _ScrollFastIntent(true),
    SingleActivator(LogicalKeyboardKey.pageDown, shift: true):
        const _ScrollFastIntent(false),
  };

  /// Test-only view of the FA shortcut map handed to `fa.TerminalView`.
  /// Pins the platform-aware paste / zoom activators so the
  /// ⌘V-doesn't-paste regression (hardcoded `control: true`) can't
  /// silently return. Read-only — a mutating test would pollute the
  /// shared static map. See [_alacrittyShortcutsWithShiftVariants].
  @visibleForTesting
  static Map<ShortcutActivator, Intent> get alacrittyShortcutsForTest =>
      UnmodifiableMapView(_alacrittyShortcutsWithShiftVariants);

  /// Custom intents dispatched by [_alacrittyShortcutsWithShiftVariants]
  /// whose action handlers don't come from `defaultTerminalActions`.
  ///
  /// Kept as a getter (not a `static final`) so the closure can
  /// capture `this` and call instance methods like `_scrollPageFast`.
  Map<Type, Action<Intent>> get _alacrittyActions => <Type, Action<Intent>>{
    _ScrollFastIntent: CallbackAction<_ScrollFastIntent>(
      onInvoke: (i) {
        _scrollPageFast(i.up ? 1 : -1);
        return null;
      },
    ),
    // Ctrl+Shift+V is NOT bound in the app-level early key handler (see
    // TerminalBindings in app_shortcuts.dart), so it falls through to fa's
    // own `defaultTerminalShortcuts` and fires a `PasteIntent`. fa's stock
    // `defaultPasteAction` reads `text/plain` only and no-ops when the
    // clipboard holds an image, which silently broke image paste on
    // Ctrl+Shift+V (GitHub issue #2). Route it through the same image-aware
    // [_pasteFromClipboard] used by bare Ctrl+V / Shift+Insert / right-click
    // so every paste entry point behaves identically.
    fa.PasteIntent: CallbackAction<fa.PasteIntent>(
      onInvoke: (_) {
        _pasteFromClipboard();
        return null;
      },
    ),
  };

  // ── Public action API ────────────────────────────────────────────
  //
  // These public mirrors of the private methods above are the
  // dispatch targets for the app-level `HardwareKeyboard` handler
  // installed by `_AppShellState` (see lib/main.dart). We need a
  // level above `CallbackShortcuts` because `flutter_alacritty`'s
  // `TerminalView` registers a `Focus.onKeyEvent` callback that
  // **consumes every key event** before it can bubble up to ancestor
  // `CallbackShortcuts` widgets. The hardware handler fires before
  // any widget's `onKeyEvent`, so it wins. See the file header in
  // `lib/src/shortcuts/app_shortcuts.dart` for the full reasoning.

  void copySelectionToClipboardPublic() => _copySelectionToClipboard();

  /// The pane's selection as plain text, or null when nothing is
  /// selected. The agent's palette offers it as context.
  String? selectionTextPublic() => _engine.selectionText();
  void pasteFromClipboardPublic() => _pasteFromClipboard();
  // Font zoom (`Ctrl+=` / `Ctrl++` / `Ctrl+-` / `Ctrl+0` and the
  // `Ctrl+Shift+…` variants) is owned by alacritty itself — we
  // extend `fa.TerminalView`'s stock `defaultTerminalShortcuts` with
  // the shift variants in `_alacrittyShortcutsWithShiftVariants`,
  // and alacritty's default action handlers dispatch the bundled
  // `IncreaseFontSizeIntent` / `DecreaseFontSizeIntent` /
  // `ResetFontSizeIntent`. No public mirror here — `main.dart`'s
  // early-key handler doesn't reach us for zoom.

  // ── Build ────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        ...TerminalBindings.build(copySelection: _copySelectionToClipboard),
        // Readline-style Ctrl+U/K/L/A/E — write raw control bytes
        // through the PTY so the shell receives them. These are the
        // bare Ctrl-letter shortcuts that the audit explicitly says
        // we MUST leave alone for readline compatibility; the factory
        // doesn't include them because their payload is a byte, not
        // a VoidCallback.
        primary(LogicalKeyboardKey.keyU): _sendCtrlU,
        primary(LogicalKeyboardKey.keyK): _sendCtrlK,
        primary(LogicalKeyboardKey.keyL): _sendCtrlL,
        primary(LogicalKeyboardKey.keyA): _sendCtrlA,
        primary(LogicalKeyboardKey.keyE): _sendCtrlE,
      },
      // Safety-net Focus wrapping the terminal tree. Two roles:
      //
      // 1. Shift+PageUp/PageDown scrollback fallback. The PRIMARY path is
      //    `fa.TerminalView._onKeyFallback`, which finds our
      //    `_ScrollFastIntent` binding in
      //    `_alacrittyShortcutsWithShiftVariants` and calls
      //    `_scrollPageFast`. If that action lookup ever returns null (an
      //    FA Actions-tree quirk), the event propagates up to THIS Focus;
      //    `shiftPageScrollPages` then scrolls the Shift forms and reports
      //    `handled` so the ancestor `CallbackShortcuts` can't double-fire.
      //    Bare PageUp/PageDown are never consumed here — they are PTY
      //    input (GitHub issue #14). Ctrl/Alt/Meta combinations are
      //    intentionally ignored — those belong to other parts of the
      //    shortcut system.
      //
      // 2. Letter-key auto-repeat fix for macOS. On macOS,
      //    `fa.TerminalView._onKeyFallback` defers bare letter keys
      //    (a-z, 0-9, punctuation, Space) to `TextInput`, expecting
      //    `NSTextInputContext.handleEvent:` → `insertText:` →
      //    `ImeSession.updateEditingValue` → `_writeCommittedText` to
      //    feed the PTY per event. Backspace et al. aren't affected
      //    because they're in `ImeKeyRouting.terminalKeys` and take
      //    the direct `encodeKey → _writeToEngine` path per repeat.
      //    The bug: Flutter's macOS embedder only fires `insertText:`
      //    for the *first* keyDown of a held letter key in English
      //    (non-composing) input mode — repeated `NSEvent`s with
      //    `isARepeat == YES` go through `NSTextInputContext` but
      //    don't generate `insertText:` because the IME has no
      //    composing range to update. So the PTY only ever sees one
      //    letter, no matter how long the user holds the key.
      //    xterm, iTerm2, and the macOS native Terminal all
      //    auto-repeat letters; restoring that parity is the whole
      //    point of this Focus. We intercept `KeyRepeatEvent` for
      //    printable characters here, write the UTF-8 bytes straight
      //    to the engine, and return `handled`. Because the focus
      //    tree reports handled before the `dispatchTextEvent:`
      //    branch in `FlutterKeyboardManager` (engine source:
      //    `FlutterKeyboardManager.mm:262`, gates text-input on
      //    `!anyHandled`), the IME never sees the repeat — no
      //    double-write risk on platforms where it does fire.
      //    KeyDownEvent (first press) is left alone so CJK IME
      //    composition still receives its preedit anchor.
      //    Ctrl/Alt/Meta are gated out so Cmd+letter / Option+letter
      //    still hit the normal `encodeKey` path (produces ESC + letter
      //    or Cmd-arrow shortcuts).
      child: Focus(
        onKeyEvent: _handleKeyFallback,
        child: Stack(
          fit: StackFit.expand,
          children: [
            // fa.TerminalView directly (no outer GestureDetector /
            // Listener / MouseRegion wrapper). Reasoning:
            //   * The original v6.0.0 tree wrapped fa.TerminalView in a
            //     GestureDetector whose internal `RenderPointerListener`
            //     silently swallowed `PointerHoverEvent` (no matching
            //     callback → no `super.handleEvent` forwarding), so the
            //     I-beam cursor never appeared at the pane edges.
            //   * The pane-edge cursor + selection bug was traced (v6.0.1
            //     investigation) to the always-present translucent `MetaData`
            //     of `_PaneDropOverlay`'s four `_EdgeSplitZone` DragTargets
            //     — fixed by rendering them only while a tab drag is in
            //     flight (see pane_tree.dart).
            //   * fa.TerminalView calls `_focus.requestFocus()` inside its
            //     own `__pointerOnDown`, and carries its own `MouseRegion`
            //     that dynamically resolves to text / click based on cell
            //     content (link detection).
            //
            // `padding: EdgeInsets.symmetric(horizontal: cellWidthHalf)` —
            // ~half a letter width. fa.TerminalView uses `widget.padding`
            // to shrink the available area before computing cols/rows (so the
            // PTY grid sizes to the padded area, not the full pane — last
            // column wouldn't be clipped), then wraps the tree in a Padding.
            // Cascadia Code is roughly `fontSize * 0.6` wide per glyph at
            // the default lineHeight, so half-letter ≈ `fontSize * 0.3`.
            //
            // The outer `_TerminalDragSelector` wraps the view to restore
            // Windows-Terminal-style "plain left-drag always selects" for
            // child apps that have enabled VT mouse reporting (opencode,
            // lazygit, vim-style TUIs). See the class doc on
            // `_TerminalDragSelector` for the full rationale and the
            // trade-off around stray mouse reports during the drag.
            Positioned.fill(
              child: _TerminalDragSelector(
                engine: _engine,
                controller: _controller,
                fontFamily: _fontSetup.primary,
                fontSize: _fontSize,
                lineHeight: _lineHeight,
                cellPadding: _fontSize * 0.3,
                child: fa.TerminalView(
                  _engine,
                  controller: _controller,
                  focusNode: _focus,
                  autofocus: true,
                  padding: EdgeInsets.symmetric(horizontal: _fontSize * 0.3),
                  // Pass the actual font size/family to fa.TerminalView so its
                  // internal cell metrics match ours. Without this, fa.TerminalView
                  // uses `TerminalStyle.defaults()` (size: 14) regardless of our
                  // settings, which causes LayoutBuilder to compute a wrong grid
                  // size and triggers a cascading `_engine.resize` + `_pty.resize`
                  // on every settings change → some shells clear their screen on
                  // TIOCSWINSZ (cmd.exe, WSL bash with certain configs), wiping
                  // the visible content.
                  textStyle: fa.TerminalStyle(
                    // Mirror `_buildConfig` via the shared
                    // `_fontSetup` resolution — the identical
                    // (primary, fallback) pair, so fa.TerminalView's
                    // CellMetrics probe and the glyph cache resolve
                    // exactly what the engine was configured with.
                    family: _fontSetup.primary,
                    fallback: _fontSetup.fallback,
                    size: _fontSize,
                    lineHeight: _lineHeight,
                  ),
                  // Background opacity: scales the alpha of the
                  // terminal grid's background quads (see the
                  // flutter_alacritty TerminalPainter) so the desktop
                  // shows through while glyphs stay opaque. Defaults
                  // to 1.0 (opaque).
                  backgroundOpacity: _bgAlpha,
                  // Cursor tint (null = Auto/inverse video). A widget param
                  // (not engine config) because the painter consumes it
                  // directly; we setState in didChangeDependencies when it
                  // changes so this arg updates live.
                  cursorColor: _cursorColorForView,
                  // Font zoom — let alacritty own it. We pass `defaultTerminalShortcuts`
                  // plus our shift variants so users who hold Shift while pressing
                  // `=` / `-` / `0` (yielding `+` / `_` / `)` on US layouts) get
                  // zoom too. Alacritty's stock `defaultTerminalShortcuts` only
                  // ships the unshifted forms (`Ctrl+=`, `Ctrl+-`, `Ctrl+0`), so
                  // without this merge a `Ctrl+Shift+=` press would fall through
                  // to `encodeKey` and write `+` into the PTY.
                  shortcuts: _alacrittyShortcutsWithShiftVariants,
                  // Custom action handlers for intents whose behavior isn't
                  // covered by `defaultTerminalActions` (see
                  // [_alacrittyActions]). The `defaultTerminalActions`
                  // merge happens inside fa.TerminalView's build, with
                  // our overrides layered on top — the ScrollPageIntent
                  // bundled handler keeps its 1-page behavior, and our
                  // _ScrollFastIntent handler takes over for 5-page
                  // scrolling.
                  actions: _alacrittyActions,
                  // Visual bell: fa.TerminalView paints its own overlay when
                  // bellDuration > zero (driven by settings.bellMode == visual).
                  bellDuration: _bellDurationForView,
                  onViewportResize: _onViewportResize,
                  onSecondaryTapUp: _onSecondaryTapUp,
                  onLinkActivate: _onLinkActivate,
                  onTapDown: _onTapDown,
                ),
              ),
            ),
            SignalBuilder(
              builder: (_) => _exited.value
                  ? const Positioned.fill(
                      child: ColoredBox(
                        color: Colors.black54,
                        child: Center(
                          child: Text(
                            '[process exited]',
                            style: TextStyle(
                              color: Color(0xFFBDBDBD),
                              fontSize: 16,
                            ),
                          ),
                        ),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            SignalBuilder(
              builder: (_) {
                if (_hasReceivedOutput.value || _exited.value) {
                  return const SizedBox.shrink();
                }
                return Positioned.fill(
                  child: IgnorePointer(
                    child: ColoredBox(
                      color: Colors.black,
                      child: Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                valueColor: AlwaysStoppedAnimation<Color>(
                                  Color(0xFF89B4FA),
                                ),
                              ),
                            ),
                            const SizedBox(height: 12),
                            const Text(
                              'Starting shell…',
                              style: TextStyle(
                                color: Color(0xFFBDBDBD),
                                fontSize: 13,
                              ),
                            ),
                            SignalBuilder(
                              builder: (_) => _showSlowHint.value
                                  ? const Padding(
                                      padding: EdgeInsets.only(top: 6),
                                      child: Text(
                                        'WSL cold start can take 10-30 s on first launch.',
                                        style: TextStyle(
                                          color: Color(0xFF7F7F7F),
                                          fontSize: 11,
                                        ),
                                      ),
                                    )
                                  : const SizedBox.shrink(),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  /// Second-line key handler for the terminal. Three responsibilities,
  /// all rooted in the fact that `fa.TerminalView`'s inner Focus
  /// (`_onKeyFallback`) returns `ignored` for some events we still
  /// want to act on — the event then propagates up the focus tree
  /// and reaches this widget.
  ///
  /// 1. Shift+PageUp/PageDown scrollback fallback. The PRIMARY path
  ///    lives inside `fa.TerminalView` (`_onKeyFallback` → our
  ///    `_ScrollFastIntent` shortcut → `_scrollPageFast`). This handler
  ///    is the safety net: if that path returns `ignored` for any reason
  ///    (e.g. an action-lookup miss), `shiftPageScrollPages` decides and
  ///    we scroll directly, returning `handled` so the ancestor
  ///    `CallbackShortcuts` doesn't double-fire. Bare PageUp/PageDown are
  ///    NOT touched here — they must stay PTY input (GitHub issue #14),
  ///    so they return `ignored` and continue down the encode path.
  ///    Ctrl/Alt/Meta combinations are intentionally ignored — those
  ///    belong to other parts of the shortcut system.
  ///
  /// 2. Letter-key auto-repeat on macOS. `fa.TerminalView` defers
  ///    bare printable keys (a-z, 0-9, punctuation, Space) to IME on
  ///    macOS, but Flutter's `NSTextInputContext` only fires
  ///    `insertText:` for the *first* keyDown of a held key in
  ///    English input mode — repeated `NSEvent`s reach us unhandled.
  ///    We write the UTF-8 bytes straight to the engine for any
  ///    `KeyRepeatEvent` whose `character` is printable, restoring
  ///    xterm-style auto-repeat. Gated by `Platform.isMacOS` because
  ///    on Linux/Windows `fa.TerminalView` does NOT defer printables
  ///    to IME, so a repeat is already on the wire by the time it
  ///    reaches this handler and writing here would double-fire.
  ///
  /// 3. IME candidate navigation (GH #13). While an IME composition
  ///    is active, `fa.TerminalView._onKeyFallback` returns `ignored`
  ///    for EVERY key (alacritty parity: keys stay with the OS IME,
  ///    not the PTY), so bare arrow keys bubble past us and reach the
  ///    root `Shortcuts`/`Actions` installed by `MaterialApp` —
  ///    `WidgetsApp.defaultActions` maps them to `DirectionalFocusAction`,
  ///    which (a) moves focus out of the terminal (↑ lands on the tab
  ///    bar's New Tab button) and (b) reports the event as handled to
  ///    the embedder, so macOS never routes the `NSEvent` to
  ///    `NSTextInputContext` and the candidate bar can't move. We
  ///    return `skipRemainingHandlers`: propagation stops (no
  ///    traversal) but `FocusManager.handleKeyMessage` records the
  ///    event as UNhandled, so the embedder still hands it to the IME.
  ///    Unconditional (no `Platform.isMacOS` gate): in non-composing
  ///    mode `fa.TerminalView` handles bare arrows itself via
  ///    `encodeKey`, so this branch only fires when the inner handler
  ///    bailed — an active composition or `readOnly` — and in both,
  ///    arrows should never navigate app focus.
  ///    Windows shares the same chain; on Linux GTK's IM filter
  ///    consumes composing keys before Dart sees them, making this a
  ///    harmless no-op. Must run BEFORE the KeyRepeat branch below so
  ///    a held arrow during composition can't be misread as printable
  ///    (macOS reports the `U+F700`-range function-key glyphs, which
  ///    pass the C0-only `_isPrintableForRepeat` check) and written
  ///    to the PTY.
  ///
  /// Modifier policy (shared by all paths): only intercept when no
  /// Ctrl / Alt / Meta is pressed. Shift is allowed (and just
  /// changes the character that gets written — `event.character`
  /// already reflects the shift). Any chord involving Ctrl / Alt /
  /// Meta falls through to the rest of the shortcut system.
  KeyEventResult _handleKeyFallback(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final hw = HardwareKeyboard.instance;
    if (hw.isControlPressed || hw.isAltPressed || hw.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    // ── IME candidate navigation (GH #13 — see dartdoc item 3). Runs
    // before the repeat branch for the U+F700 glyph reason above, and
    // requires the event to still be in flight: skipRemainingHandlers
    // stops the focus-tree walk while leaving `handled == false`, the
    // only combination that both blocks DirectionalFocusAction and
    // lets the embedder deliver the key to the IME.
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowUp:
      case LogicalKeyboardKey.arrowDown:
      case LogicalKeyboardKey.arrowLeft:
      case LogicalKeyboardKey.arrowRight:
        return KeyEventResult.skipRemainingHandlers;
      default:
        break;
    }
    // ── Letter-key auto-repeat (macOS only — see Focus wrapper dartdoc).
    // We only intercept `KeyRepeatEvent` so the first `KeyDownEvent`
    // keeps going through `fa.TerminalView` → IME (CJK preedit
    // anchoring on macOS still works). The `Platform.isMacOS` gate is
    // load-bearing: on Linux/Windows `fa.TerminalView._onKeyFallback`
    // does NOT defer printables to IME (`deferUncomposedPrintableOn`
    // returns `false` there — `ime_key_routing.dart:82-86`), so a
    // repeat already reaches `encodeKey` → `_writeToEngine` and writes
    // a byte to the PTY. Without the gate we'd double-fire. On
    // macOS `fa.TerminalView` returns `ignored` for the printable, so
    // the repeat reaches us unhandled — writing here is the only path
    // that puts the byte on the wire.
    if (event is KeyRepeatEvent &&
        Platform.isMacOS &&
        _isPrintableForRepeat(event.character)) {
      _engine.write(Uint8List.fromList(utf8.encode(event.character!)));
      return KeyEventResult.handled;
    }
    // Shift+PageUp/PageDown is the only page-key chord the emulator owns;
    // bare page keys return null here and stay PTY input (issue #14).
    final pages = shiftPageScrollPages(
      event.logicalKey,
      shiftPressed: hw.isShiftPressed,
    );
    if (pages == null) return KeyEventResult.ignored;
    _scrollPage(pages);
    return KeyEventResult.handled;
  }

  /// True when [ch] is a non-empty string of bytes that should bypass IME
  /// routing on macOS and go straight to the PTY. Mirrors the printability
  /// check inside `ImeKeyRouting.isDeferrablePrintableKeyEvent`
  /// (flutter_alacritty `lib/input/ime_key_routing.dart:54-58`) so we
  /// never intercept a control code that `fa.TerminalView` would
  /// otherwise route through `encodeKey` itself.
  static bool _isPrintableForRepeat(String? ch) {
    if (ch == null || ch.isEmpty) return false;
    for (final unit in ch.codeUnits) {
      if (unit < 0x20 || unit == 0x7f) return false;
    }
    return true;
  }

  @override
  void dispose() {
    InstalledFontRegistry.instance.removeListener(_handleFontRegistryRefresh);
    _slowHintTimer?.cancel();
    _flushTimer?.cancel();
    _flushTimer = null;
    _flushOutput();
    _outputSub?.cancel();
    _engineOutputSub?.cancel();
    _clipSub?.cancel();
    _clipLoadSub?.cancel();
    _bellSub?.cancel();
    _notifySub?.cancel();
    _opacitySub?.cancel();
    _frostedSub?.cancel();
    _frostLevelSub?.cancel();
    _controller.removeListener(_onControllerChanged);
    _engine.title.removeListener(_syncTitle);
    _engine.workingDir.removeListener(_syncPwd);
    _focus.removeListener(_syncFocusReport);
    widget.windowFocus?.removeListener(_syncFocusReport);
    _pty?.kill();
    _outputTap?.close();
    _controller.dispose();
    _engine.dispose();
    // _focus is BORROWED from widget.surface.focusNode — Surface owns
    // it and disposes in its own dispose(). Do NOT call _focus.dispose()
    // here or you'll dispose a node that the workspace may still hold
    // (and Flutter will assert on the double-free).
    super.dispose();
  }
}

/// Wraps `fa.TerminalView` with a host-side drag-select overlay that
/// restores Windows-Terminal-style "plain left-drag always selects"
/// behavior when the child application has enabled VT mouse reporting
/// (DECSET 1000 / 1002 / 1003). Without this overlay, drag-selecting
/// in `opencode`, `lazygit`, `vim`-style TUIs, or any other app that
/// has captured the mouse silently fails — `fa.TerminalView` converts
/// every pointer event into a CSI mouse report and sends it through
/// the PTY. The user releases the mouse and nothing is on the
/// clipboard; they have to remember to Shift-drag (the only override
/// flutter_alacritty ships out of the box).
///
/// We match Windows Terminal's policy, not alacritty's:
///   * Plain left-drag → always starts a local selection.
///   * Shift+left-drag → also selects (flutter_alacritty handles this;
///     we leave it to the inner).
///   * The child's mouse-reporting bit is honored for everything else
///     (right-click menu actions, single-click focus, double/triple-
///     click word/line selection, scroll reports on the alt-screen) —
///     we don't change those.
///
/// Working within a package that owns the pointer pipeline means we
/// can't suppress the inner `fa.TerminalView`'s Listener mid-gesture.
/// While our synthetic selection is active, the inner still fires and
/// continues forwarding stray mouse-move reports to the PTY. That's
/// the acceptable cost — the TUI sees a noisy click+dragstream during
/// the selection, but most TUI click handlers are idempotent and the
/// user's intent (copy text) wins on release.
class _TerminalDragSelector extends StatefulWidget {
  const _TerminalDragSelector({
    required this.engine,
    required this.controller,
    required this.fontFamily,
    required this.fontSize,
    required this.lineHeight,
    required this.cellPadding,
    required this.child,
  });

  final fa.TerminalEngine engine;
  final fa.TerminalController controller;
  final String fontFamily;
  final double fontSize;
  final double lineHeight;

  /// Horizontal padding the wrapped `fa.TerminalView` applies via its
  /// own `widget.padding` (which octodo passes as
  /// `EdgeInsets.symmetric(horizontal: _fontSize * 0.3)`). Our outer
  /// `Listener` sits OUTSIDE that `Padding` in the render tree, so the
  /// `localPosition` we receive is measured from the outer-box origin
  /// — pre-padding. We must subtract this before dividing by cell
  /// width, or every column we compute is shifted ~half a cell to the
  /// right of the cell the inner widget would report for the same
  /// physical pixel.
  final double cellPadding;

  final Widget child;

  @override
  State<_TerminalDragSelector> createState() => _TerminalDragSelectorState();
}

class _TerminalDragSelectorState extends State<_TerminalDragSelector>
    with SingleTickerProviderStateMixin {
  Offset? _downAt;
  bool _dragging = false;
  double _cellWidth = 0;
  double _cellHeight = 0;

  /// Last pointer position in Listener-local coordinates, refreshed on
  /// every move. The auto-scroll ticker reads it to re-extend the
  /// selection head while the pointer is stationary inside an edge zone
  /// (Flutter delivers no PointerMoveEvents for a still pointer, so
  /// without this the highlight would freeze at the edge while content
  /// scrolls underneath it).
  Offset _lastLocal = Offset.zero;

  /// Set once the drag has traveled [TerminalViewState.terminalDragSelectThresholdPx]
  /// from the down point; sticky for the rest of the gesture. Autoscroll
  /// only runs for armed drags so a stationary click-and-hold near an
  /// edge never scrolls. Unlike [_dragging], this also arms for gestures
  /// the inner `fa.TerminalView` owns (mouse reporting off / Shift held)
  /// — the inner starts its own selection, and our ticker extends it via
  /// the shared controller.
  bool _dragArmed = false;

  /// Frame-aligned ticker driving edge auto-scroll while armed + in-zone.
  /// Matches the engine client's per-frame scroll coalescing: one tick
  /// per frame, one `scrollByPixels` per frame.
  Ticker? _autoscrollTicker;
  Duration _lastTickElapsed = Duration.zero;
  double _autoscrollSpeedCellsPerSec = 0;

  @override
  void didUpdateWidget(covariant _TerminalDragSelector oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Cache invalidation: when the host rebuilds us with a new font
    // size/family/line-height (settings change), the cached metrics are
    // stale. The inner `fa.TerminalView` re-measures its own CellMetrics
    // on the same change, and if we don't follow, our `_pixelToCell`
    // math drifts proportionally to the size delta — every column we
    // report is increasingly wrong as the user zooms or switches fonts.
    //
    // Note: in-package zoom (Ctrl+= / Ctrl+- inside fa.TerminalView) does
    // NOT rebuild us — `_fontSize` stays at the pre-zoom value — so this
    // path can't fix that case. That's a known limitation; fixing it
    // would require either exposing the live font-size back out of the
    // package or moving the host to own zoom entirely.
    if (oldWidget.fontSize != widget.fontSize ||
        oldWidget.lineHeight != widget.lineHeight ||
        oldWidget.fontFamily != widget.fontFamily) {
      _cellWidth = 0;
      _cellHeight = 0;
    }
    // A swapped engine/controller means our cached grid/selection state
    // belongs to a dead terminal — drop the gesture entirely.
    if (oldWidget.engine != widget.engine ||
        oldWidget.controller != widget.controller) {
      _dragArmed = false;
      _dragging = false;
      _downAt = null;
      _stopAutoscroll();
    }
  }

  @override
  void dispose() {
    _autoscrollTicker?.dispose();
    _autoscrollTicker = null;
    super.dispose();
  }

  /// Lazily measure the cell dimensions used to convert hit-test pixels
  /// to grid (row, col). Mirrors flutter_alacritty's
  /// `render/cell_metrics.dart::CellMetrics.measure` (which is
  /// package-internal — `render/cell_metrics.dart` isn't exported from
  /// the public API, so we duplicate the seven-line TextPainter dance
  /// locally). `sample = 20` matches the package's default — wide enough
  /// to average out kerning noise, cheap enough to do once per terminal.
  void _ensureMetrics() {
    if (_cellWidth > 0) return;
    // Match the inner widget's TextStyle construction EXACTLY:
    // `config/terminal_config.dart::TerminalStyle.textStyle` does
    // `TextStyle(height: font.lineHeight)` — the multiplier (1.2),
    // NOT the absolute pixel height. An earlier version of this code
    // passed `lineHeight / fontSize`, which produced ~0.086 and made
    // every cell measure 1.0 pixels tall — every drag landed on the
    // bottom row and `selectionText` returned the same string each
    // time, so `copyOnSelect` saw `primary == _lastPrimary` and skipped
    // every clipboard write after the first.
    final style = TextStyle(
      fontFamily: widget.fontFamily,
      fontSize: widget.fontSize,
      height: widget.lineHeight,
    );
    const sample = 20;
    final tp = TextPainter(
      text: TextSpan(text: 'W' * sample, style: style),
      textDirection: TextDirection.ltr,
    )..layout();
    _cellWidth = tp.width / sample;
    _cellHeight = tp.height;
  }

  /// Convert a Listener-local pixel position into (row, col,
  /// rightHalf) hit-test coordinates, mirroring the inner
  /// `fa.TerminalView`'s `_cellAt` in
  /// `flutter_alacritty/lib/ui/terminal_view.dart`.
  ///
  /// Coordinate-space caveat (review-driven): our outer `Listener`
  /// sits OUTSIDE the inner `fa.TerminalView`'s `Padding` widget in
  /// the render tree. Flutter's `RenderPadding` translates its
  /// child's coordinate space for both paint and hit-test, so the
  /// `localPosition` we receive in our `onPointerDown/Move/Up` is
  /// measured from the OUTER box's top-left, NOT from where cells
  /// actually start painting. The inner `_cellAt` doesn't need to
  /// subtract anything because its `e.localPosition` is already in
  /// the post-padding (inner) coordinate space.
  ///
  /// We must therefore subtract `widget.cellPadding` (= `_fontSize *
  /// 0.3`) before dividing by cell width, otherwise we report cell
  /// `floor(outer.dx / cellWidth)` when the real cell is
  /// `floor((outer.dx - cellPadding) / cellWidth)` — about half a
  /// cell off at default settings.
  ///
  /// Other adjustments mirror the package's hit-test exactly:
  ///   * subtract `_grid.scrollFraction` vertically — sub-cell scroll
  ///     shifts content down by `scrollFraction * cellHeight`, so
  ///     hit-testing must undo that to land on the row the user sees.
  ///   * clamp to the live grid size so off-grid drags don't bleed.
  ///   * early-return `(0, 0, false)` when grid isn't yet sized
  ///     (engine feed before first resize) — `clamp(0, -1)` would
  ///     throw an `ArgumentError` and silently disable the Listener chain.
  (int, int, bool) _pixelToCell(Offset local) {
    final cols = widget.engine.grid.columns;
    final rows = widget.engine.grid.rows;
    if (cols <= 0 || rows <= 0 || _cellWidth <= 0 || _cellHeight <= 0) {
      return (0, 0, false);
    }
    final x = local.dx - widget.cellPadding;
    final scrollFraction = widget.engine.grid.scrollFraction;
    final yRows = (local.dy / _cellHeight) - scrollFraction;
    final col = (x / _cellWidth).floor().clamp(0, cols - 1);
    final row = yRows.floor().clamp(0, rows - 1);
    final rightHalf = (x / _cellWidth) - col > 0.5;
    return (row, col, rightHalf);
  }

  void _onPointerDown(PointerDownEvent e) {
    if (e.kind != PointerDeviceKind.mouse) return;
    if ((e.buttons & kPrimaryButton) == 0) return;
    // We don't start a selection here on purpose: we don't yet know
    // whether the gesture will become a click (inner handles) or a
    // drag (we take over). We only record the press position so a
    // subsequent move can compute distance-from-down and the origin
    // cell for the eventual selection start.
    _ensureMetrics();
    _downAt = e.localPosition;
    _lastLocal = e.localPosition;
    _dragArmed = false;
  }

  void _onPointerMove(PointerMoveEvent e) {
    if (e.kind != PointerDeviceKind.mouse) return;
    final downAt = _downAt;
    if (downAt == null) return;
    if ((e.buttons & kPrimaryButton) == 0) return;

    final delta = (e.localPosition - downAt).distance;
    _lastLocal = e.localPosition;
    // Arm (stickily) once the gesture qualifies as a drag, and keep the
    // auto-scroll zone evaluation fresh on every move — including moves
    // below the threshold after the drag already armed. This runs before
    // the mouse-reporting bail below on purpose: the inner view owns the
    // selection when reporting is off, but OUR ticker still drives the
    // edge auto-scroll for it (both layers share the controller).
    if (delta >= TerminalViewState.terminalDragSelectThresholdPx) {
      _dragArmed = true;
    }
    _updateAutoscroll();
    if (delta < TerminalViewState.terminalDragSelectThresholdPx) return;

    // Skip intervention if the inner `fa.TerminalView` is already happy:
    //   * no VT mouse reporting — plain drag is already a local
    //     selection, our overlay would just duplicate the engine
    //     work on the same cell.
    //   * Shift held — the inner's `localSelect` predicate includes
    //     Shift, so the inner already handles this case; overriding
    //     would fight the engine's click-count state.
    final modeFlags = widget.engine.grid.modeFlags;
    final mouseEnabled =
        (modeFlags & TerminalViewState.terminalAnyMouseModeFlag) != 0;
    if (!mouseEnabled) {
      return;
    }
    if (HardwareKeyboard.instance.isShiftPressed) return;

    // If this drag is already ours (we've called selectionStart and
    // are mid-selection), the only work is updating the cell to the
    // current cursor. We deliberately don't use
    // `controller.selectionActive` to gate this — our own call to
    // selectionStart flips that flag true, and the prior
    // `if (selectionActive) return;` short-circuited every move past
    // the first, painting the selection at the down cell but never
    // extending it. Tracking ownership with the local `_dragging`
    // flag alone keeps consecutive moves flowing to selectionUpdate.
    if (_dragging) {
      final cur = _pixelToCell(e.localPosition);
      widget.controller.selectionUpdate(cur.$1, cur.$2, cur.$3);
      return;
    }

    // First qualifying move of this drag. Clear any pinned prior
    // selection before starting ours: `controller.selectionActive`
    // stays true across drags (neither capturePrimary nor selectionStart
    // resets it; only clearSelection does). Without this, the Rust
    // side appends/range-merges instead of replacing, and the user
    // sees a stale highlight composited with the new drag.
    if (widget.controller.selectionActive) {
      widget.controller.clearSelection();
    }

    // Start a fresh selection: anchor at the down cell, then immediately
    // extend to the current cell so the user sees a one-character
    // selection on the first qualifying move (rather than a single
    // pixel highlighting the down cell until the next move).
    final start = _pixelToCell(downAt);
    widget.controller.selectionStart(start.$1, start.$2, start.$3, 0);
    _dragging = true;
    final cur = _pixelToCell(e.localPosition);
    widget.controller.selectionUpdate(cur.$1, cur.$2, cur.$3);
  }

  void _onPointerUp(PointerUpEvent e) {
    if (e.kind != PointerDeviceKind.mouse) return;
    if (_downAt == null) return;
    if (_dragging) {
      _dragging = false;
      // Mirror what the inner `fa.TerminalView` does on a real local
      // selection end (its `_onPointerUp` calls `capturePrimary()`
      // when `_selecting` is true). That commits the captured text
      // to the controller's primary buffer, fires `notifyListeners`,
      // and — because octodo's `TerminalView._onControllerChanged`
      // listens for that — writes the selection to the system
      // clipboard when `copyOnSelect` is on.
      widget.controller.capturePrimary();
      // Clear the engine selection immediately after capture. Without
      // this, the visual highlight persists after release AND
      // `_engine.selectionText()` keeps returning the captured text —
      // which routes octodo's right-click handler
      // (`_onSecondaryTapUp`, alacritty's "copy if selection, else
      // paste" convention) into the COPY branch on every subsequent
      // right-click, breaking right-click paste.
      //
      // In mouse-reporting-OFF mode the user can left-click to clear
      // the lingering selection before right-clicking; in
      // mouse-reporting-ON mode (the only path this overlay runs in)
      // left-click goes to the TUI as a VT mouse report and doesn't
      // touch our local selection, so the user has no way out. Clearing
      // here is the targeted fix. The captured text is already in
      // `_controller.primary` and the system clipboard (when
      // `copyOnSelect` is on), so the visible highlight has done its
      // job. Ctrl+Shift+V paste keeps working because it reads the
      // clipboard, not the engine selection.
      widget.controller.clearSelection();
    }
    _downAt = null;
    _dragArmed = false;
    _stopAutoscroll();
  }

  void _onPointerCancel(PointerCancelEvent e) {
    // Window blur, OS-level gesture cancellation, or the platform
    // taking the pointer away (e.g. another app demands capture).
    // Drop our drag state without firing `capturePrimary` — the
    // selection is incomplete and the user can re-select from
    // scratch. Also clear the engine so we don't leave a dangling
    // highlight pinned to mid-drag cells.
    if (_dragging) {
      _dragging = false;
      widget.controller.clearSelection();
    }
    _downAt = null;
    _dragArmed = false;
    _stopAutoscroll();
  }

  /// Re-evaluate edge auto-scroll for the current pointer position.
  /// Starts the ticker when the (armed, primary-button) pointer sits in
  /// the top/bottom edge zone of a scrollable viewport, updates the ramp
  /// speed as it moves, and stops it everywhere else. Cheap enough to
  /// call on every pointer move.
  void _updateAutoscroll() {
    if (!_dragArmed || _downAt == null) {
      _stopAutoscroll();
      return;
    }
    _ensureMetrics();
    final height = context.size?.height ?? 0;
    if (height <= 0 || _cellHeight <= 0) {
      _stopAutoscroll();
      return;
    }
    final grid = widget.engine.grid;
    // Alt screen (vim/less): no scrollback, nothing to auto-scroll.
    if (grid.modeFlags & TerminalViewState.terminalAltScreenModeFlag != 0) {
      _stopAutoscroll();
      return;
    }
    final speed = TerminalViewState.terminalAutoscrollSpeedCellsPerSec(
      _lastLocal.dy,
      height,
      TerminalViewState.terminalAutoscrollEdgeZoneCells * _cellHeight,
    );
    if (speed == 0) {
      _stopAutoscroll();
      return;
    }
    // Bottom-directed scroll is a no-op when we're already pinned at the
    // live edge (displayOffset/scrollFraction both 0) — never start for
    // it. The stationary-pointer mid-gesture case (edge reached while the
    // pointer holds still in the zone) is re-checked inside
    // `_onAutoscrollTick`. The top-directed case can't be cheaply bounded
    // in Dart (history depth isn't mirrored), so it relies on the
    // engine's clamp.
    if (speed < 0 && grid.displayOffset == 0 && grid.scrollFraction == 0) {
      _stopAutoscroll();
      return;
    }
    _autoscrollSpeedCellsPerSec = speed;
    final ticker = _autoscrollTicker;
    if (ticker == null || !ticker.isActive) {
      _lastTickElapsed = Duration.zero;
      _startAutoscroll();
    }
  }

  void _startAutoscroll() {
    _autoscrollTicker ??= createTicker(_onAutoscrollTick);
    _autoscrollTicker!.start();
  }

  void _stopAutoscroll() {
    _autoscrollSpeedCellsPerSec = 0;
    _autoscrollTicker?.stop();
  }

  /// One frame of edge auto-scroll: scroll by speed*dt (the engine
  /// client coalesces this with any wheel/trackpad scroll of the same
  /// frame; the Rust core clamps at the scrollback bounds), then
  /// re-extend the selection head to the stationary pointer's cell.
  ///
  /// The head is computed from the grid mirror as of the last applied
  /// snapshot, which lags the just-scheduled scroll by ~1 frame — at max
  /// speed that's ≤ ~0.33 cell of highlight lag, self-correcting on the
  /// next tick. The wheel path has the same visual lag.
  void _onAutoscrollTick(Duration elapsed) {
    // Bottom-directed scroll re-check: the pointer can be stationary when
    // the viewport reaches the live edge (displayOffset/scrollFraction
    // both 0), so `_updateAutoscroll`'s stop condition may never re-fire.
    // Without this, the ticker would keep spinning clamped-away FFI
    // calls for the rest of the gesture. The mirror lags ~1 frame, so
    // stopping here is one frame conservative — harmless.
    final grid = widget.engine.grid;
    if (_autoscrollSpeedCellsPerSec < 0 &&
        grid.displayOffset == 0 &&
        grid.scrollFraction == 0) {
      _stopAutoscroll();
      return;
    }
    final dt = (elapsed - _lastTickElapsed).inMicroseconds / 1e6;
    _lastTickElapsed = elapsed;
    if (dt <= 0 || _cellHeight <= 0) return;
    // Clamp long gaps (window drag-resize stalls, debugger pauses) so a
    // single tick can't jump the viewport by pages.
    final clampedDt = dt > 0.05 ? 0.05 : dt;
    widget.engine.scrollByPixels(
      _autoscrollSpeedCellsPerSec * _cellHeight * clampedDt,
    );
    if (widget.controller.selectionActive) {
      final cur = _pixelToCell(_lastLocal);
      widget.controller.selectionUpdate(cur.$1, cur.$2, cur.$3);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: _onPointerDown,
      onPointerMove: _onPointerMove,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      child: widget.child,
    );
  }
}

/// Encode [text] for PTY paste.
///
/// In bracketed-paste mode (DECSET 2004) the payload is wrapped in
/// ESC[200~ … ESC[201~ with ESC/Ctrl+C stripped to keep the bracket intact,
/// and line endings collapsed to LF. The Windows clipboard holds CRLF, and
/// sending `\r\n` inside the bracket makes bash/readline insert two line
/// breaks per line (one for CR, one for LF), producing a blank line between
/// each pasted command; apps that opt into bracketed paste
/// (bash/zsh/fish/vim) expect LF as the separator in pasted data. (Upstream
/// alacritty sends raw here too, but its Linux/macOS clipboards are already
/// LF; octodo runs on Windows where the clipboard is CRLF.)
///
/// In non-bracketed mode the bytes are sent RAW — line endings are NOT
/// normalized. ConPTY (the flutter_pty backend) already handles `\r\n` and
/// `\n`, and collapsing them to a bare `\r` (the classic Unix-PTY rule) is
/// actively wrong here: ConPTY plus the WSL Linux PTY's ICRNL double-process
/// a lone CR and insert an extra blank line per pasted command (verified
/// empirically). flutter_alacritty's `input/paste.dart::pasteBytes` sends
/// raw for the same reason and leaves normalization to callers whose
/// PTY-side reader actually expects CR. Kept local so we don't depend on an
/// implementation import.
Uint8List _pasteBytes(String text, {required int modeFlags}) {
  if (modeFlags & TerminalViewState.bracketedPasteModeFlag != 0) {
    final safe = text
        .replaceAll(RegExp(r'\r\n|\r'), '\n')
        .replaceAll(RegExp(r'[\x1b\x03]'), '');
    return Uint8List.fromList([
      ...'\x1b[200~'.codeUnits,
      ...utf8.encode(safe),
      ...'\x1b[201~'.codeUnits,
    ]);
  }
  return Uint8List.fromList(utf8.encode(text));
}

/// Bytes written to the PTY when the user triggers a paste (Ctrl+V /
/// Shift+Insert / right-click) but the system clipboard holds an image (or
/// any non-text content) instead of plain text.
///
/// Modern TUI apps that accept pasted images — opencode, MimoCode, and other
/// AI-coding CLIs — do NOT expect the terminal to deliver image bytes. They
/// bind Ctrl+V to a command that reads the OS clipboard themselves (on
/// Windows, shelling out to `powershell.exe` for
/// `[System.Windows.Forms.Clipboard]::GetImage()`; see opencode's
/// `packages/tui/src/clipboard.ts`). For that keybind to fire, the app must
/// receive the Ctrl+V *keystroke* — the standard control byte `0x16`, which
/// opentui's `parseKeypress` decodes as `{name:"v", ctrl:true}` (Ctrl+A..Z ⇒
/// 0x01..0x1a). Octodo used to swallow Ctrl+V when the clipboard had no text,
/// so the keystroke never reached the app and image pasting silently failed
/// (GitHub issue #2).
///
/// This is the *primary* mechanism — opencode's `input_paste` binding
/// ("ctrl+v", described "Paste from clipboard") — and is what makes image
/// paste work in Windows Terminal 1.25+. (An earlier attempt emitted an empty
/// bracketed paste to hit opencode's `onPaste` empty-payload fallback, but
/// that path proved unreliable across opencode/opentui versions.)
///
/// NB: in a readline shell `0x16` is quoted-insert — but that's standard
/// behavior for any terminal that passes Ctrl+V through, and this branch only
/// runs when the clipboard has no text, so a normal text paste is unaffected.
Uint8List _imagePasteTriggerBytes() {
  return Uint8List.fromList([0x16]);
}
