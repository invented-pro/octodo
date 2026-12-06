// Cross-platform keyboard shortcuts.
//
// Three binding scopes, three widget-tree levels (App > Workspace >
// Terminal). The activator builders in this file pick the right primary
// modifier (Cmd on macOS, Ctrl on Windows/Linux) so the same call site
// produces platform-correct bindings without `if (Platform.isMacOS)`
// sprinkled through the UI.
//
// Dispatch pipeline:
//
//   1. `_AppShellState` builds a merged map of every scope's bindings
//      in its `build` and stores it on `_mergedShortcuts`.
//   2. The state registers a `FocusManager.addEarlyKeyEventHandler`
//      in `initState` (removed in `dispose`).
//   3. The early handler walks the merged map and invokes the
//      first matching callback; on a match it returns
//      `KeyEventResult.handled` so the rest of the focus tree
//      walk — including `flutter_alacritty`'s `_onKeyFallback`
//      — is skipped entirely.
//
// Why early-key-event and not `CallbackShortcuts` or
// `HardwareKeyboard.addHandler`? Because:
//   * `CallbackShortcuts` widgets participate in the focus tree
//     walk, which is bottom-up — `flutter_alacritty`'s
//     `Focus.onKeyEvent` (inside `TerminalView`) is deeper in the
//     tree, so it fires first, consumes every key event (either
//     matching its own default shortcuts or encoding the chord
//     into PTY bytes), and propagation stops before our
//     `CallbackShortcuts` ancestors ever get the event.
//   * `HardwareKeyboard.addHandler` runs **in parallel** with the
//     focus tree dispatch (`_HardwareKeyboardState._dispatchKeyEvent`
//     iterates all handlers and OR-s their results, never breaking
//     early; `RawKeyboard.handleRawKeyEvent` always invokes both
//     `handleKeyEvent` and `_dispatchKeyMessage`). So returning
//     `true` from a `HardwareKeyboard` handler does NOT prevent
//     `flutter_alacritty`'s `_onKeyFallback` from encoding the
//     chord into PTY bytes — that was the ^B / ^N leak we hit when
//     first switching to `HardwareKeyboard`.
//   * `FocusManager.addEarlyKeyEventHandler` is the only API that
//     runs **before** the focus tree walk in
//     `FocusManager.handleKeyMessage`. Returning `handled` from
//     there returns `true` from `handleKeyMessage`, which makes
//     the binding layer skip the rest of the dispatch chain
//     (including `_onKeyFallback`).
//
// Clipboard passthrough: when an `EditableText` has focus (the
// workspace rename `TextField`, or any future inline editor), the
// handler skips clipboard activators (Ctrl+V, Ctrl+Shift+C,
// Ctrl+Insert, Shift+Insert) so the standard text-editing shortcuts
// still work in the field.
//
// Design constraints (audited against common terminal / shell usage):
//
// * NEVER bind a bare Ctrl-letter without Shift or Alt — readline /
//   emacs / vim / bash all live on those keys. Ctrl-W (delete-word) and
//   Ctrl-T (transpose) are pressed constantly inside shells; stealing
//   them breaks every readline-using app.
// * NEVER bind Ctrl-Q/Ctrl-S — they are XON/XOFF terminal flow control,
//   still bound by some TUIs and shells.
// * NEVER bind Ctrl-C / Ctrl-D / Ctrl-Z / Ctrl-\ — universal shell
//   interrupt / EOF / suspend / SIGQUIT. (We already don't.)
// * NEVER bind Ctrl-Alt-arrow on Windows or Linux — Intel HD Graphics
//   uses it to rotate the screen, and GNOME / KDE use it to switch
//   desktops. We use Alt-Shift-arrow for pane focus instead.
// * Use Ctrl-Shift-letter for app-level shortcuts (workspace nav,
//   tabs, splits) — this is the Windows Terminal / GNOME Terminal /
//   Konsole convention. None of these collide with readline / vim /
//   tmux / btop / htop keybindings.
// * Reserved shortcuts (search, vi mode) consume the keystroke and
//   show a transient snackbar so the user knows the binding is real.

import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../log.dart';

final Logger _log = moduleLogger('shortcuts');

/// Returns the platform's "primary" modifier for app shortcuts — `meta`
/// (the macOS Command key) on macOS, `control` everywhere else.
///
/// Tested with [SingleActivator.control] and [SingleActivator.meta]:
/// setting both to false produces a no-modifier binding; setting one
/// to true matches only that side of the keyboard.
bool get _useMetaAsPrimary => Platform.isMacOS;

/// Build a [ShortcutActivator] that uses the platform's primary
/// modifier. Optional [shift] / [alt] flags stack on top.
///
/// Examples (Win/Linux):
///   primary(LogicalKeyboardKey.keyB, shift: true)   // Ctrl+Shift+B
///   primary(LogicalKeyboardKey.keyT, alt: true)     // Ctrl+Alt+T
///
/// Examples (macOS):
///   primary(LogicalKeyboardKey.keyB, shift: true)   // Cmd+Shift+B
///   primary(LogicalKeyboardKey.keyT, alt: true)     // Cmd+Option+T
ShortcutActivator primary(
  LogicalKeyboardKey key, {
  bool shift = false,
  bool alt = false,
}) {
  return SingleActivator(
    key,
    control: !_useMetaAsPrimary,
    meta: _useMetaAsPrimary,
    shift: shift,
    alt: alt,
  );
}

/// Build a [ShortcutActivator] that uses ONLY the Alt / Option modifier
/// with no primary modifier attached.
///
/// No longer used by `WorkspaceBindings.build()` (pane focus now
/// uses the platform-primary `Ctrl/Cmd+Shift+arrow` form). Kept
/// for any future binding that genuinely wants Alt-only — e.g.,
/// a developer-mode shortcut that shouldn't collide with the
/// system primary modifier on any platform.
ShortcutActivator altOnly(LogicalKeyboardKey key, {bool shift = false}) {
  return SingleActivator(key, alt: true, shift: shift);
}

/// Build a [ShortcutActivator] with no modifier.
///
/// Kept for bindings that genuinely want a bare key. Nothing in the app uses
/// it today: `PageUp` / `PageDown` — its last caller — are PTY input rather
/// than app shortcuts (GitHub issue #14), and `Shift+Insert` paste is bound
/// as an explicit `SingleActivator(insert, shift: true)`.
ShortcutActivator plain(LogicalKeyboardKey key) => SingleActivator(key);

/// Human-readable label of the platform's primary modifier, suitable for
/// tooltips and docs.
///
/// Returns `"⌘"` on macOS (concise, matches Apple HIG) and `"Ctrl"` on
/// Windows / Linux (matches Material tooltip convention).
String get primaryLabel => _useMetaAsPrimary ? '⌘' : 'Ctrl';

/// Render a shortcut like `Ctrl+Shift+B` (Win/Linux) or `⌘⇧B` (macOS)
/// for use in tooltips and the README. Modifier order is always
/// Ctrl/Cmd → Alt → Shift → key, matching every other doc we ship.
String describe(
  LogicalKeyboardKey key, {
  bool shift = false,
  bool alt = false,
}) {
  final mac = _useMetaAsPrimary;
  final parts = <String>[];
  if (mac) {
    if (alt) parts.add('⌥');
    if (shift) parts.add('⇧');
    parts.add(primaryLabel);
  } else {
    parts.add('Ctrl');
    if (alt) parts.add('Alt');
    if (shift) parts.add('Shift');
  }
  parts.add(_keyLabel(key));
  return parts.join(mac ? '' : '+');
}

/// Render an arbitrary [ShortcutActivator] as a human label. Mirrors
/// [describe] for the common `primary(...)` / `plain(...)` cases and
/// additionally handles the macOS-only `Cmd+Ctrl+letter` form used
/// by the fullscreen binding (`Ctrl+Cmd+F` on Mac vs `F11` on
/// Windows / Linux). Returns [activator.toString] for non-
/// [SingleActivator] inputs as a safe fallback.
String formatActivator(ShortcutActivator activator) {
  if (activator is! SingleActivator) return activator.toString();
  final s = activator;
  final mac = _useMetaAsPrimary;
  final parts = <String>[];
  if (mac) {
    if (s.alt) parts.add('⌥');
    if (s.shift) parts.add('⇧');
    if (s.control && s.meta) {
      // Cmd+Ctrl+letter — macOS fullscreen convention. Render as a
      // single glyph pair so it stays compact in the chip.
      parts.add('⌃⌘');
    } else if (s.meta) {
      parts.add(primaryLabel);
    } else if (s.control) {
      parts.add('⌃');
    }
  } else {
    if (s.control) parts.add('Ctrl');
    if (s.alt) parts.add('Alt');
    if (s.shift) parts.add('Shift');
  }
  parts.add(_keyLabel(s.trigger));
  return parts.join(mac ? '' : '+');
}

/// Show a transient floating snackbar for shortcuts whose feature
/// isn't built yet (search, vi mode, …). The snackbar auto-dismisses
/// after 2 seconds and floats above the bottom edge so it doesn't
/// push other widgets around.
///
/// [messenger] is the [ScaffoldMessengerState] captured at build time
/// (avoid `ScaffoldMessenger.of(context)` from inside a closure that
/// may outlive the [BuildContext] — that's the `_shellContext` pattern
/// from `_AppShellState`).
void showReservedHint(ScaffoldMessengerState? messenger, String message) {
  if (messenger == null) {
    _log.warning('showReservedHint called without a messenger');
    return;
  }
  messenger
    ..clearSnackBars()
    ..showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      ),
    );
}

/// Compact label for a [LogicalKeyboardKey] used by [describe]. Falls
/// back to `key.<enumName>` so unknown keys still render something
/// readable (e.g. `key.f12` rather than `<unknown>`).
String _keyLabel(LogicalKeyboardKey key) {
  // Common letters.
  // Note: not `const` because [LogicalKeyboardKey] overrides `==` /
  // `hashCode`, which makes it ineligible as a const map key (Dart
  // analyzer: `const_map_key_not_primitive_equality`).
  final letterMap = <LogicalKeyboardKey, String>{
    LogicalKeyboardKey.keyA: 'A',
    LogicalKeyboardKey.keyB: 'B',
    LogicalKeyboardKey.keyC: 'C',
    LogicalKeyboardKey.keyD: 'D',
    LogicalKeyboardKey.keyE: 'E',
    LogicalKeyboardKey.keyF: 'F',
    LogicalKeyboardKey.keyG: 'G',
    LogicalKeyboardKey.keyH: 'H',
    LogicalKeyboardKey.keyI: 'I',
    LogicalKeyboardKey.keyJ: 'J',
    LogicalKeyboardKey.keyK: 'K',
    LogicalKeyboardKey.keyL: 'L',
    LogicalKeyboardKey.keyM: 'M',
    LogicalKeyboardKey.keyN: 'N',
    LogicalKeyboardKey.keyO: 'O',
    LogicalKeyboardKey.keyP: 'P',
    LogicalKeyboardKey.keyQ: 'Q',
    LogicalKeyboardKey.keyR: 'R',
    LogicalKeyboardKey.keyS: 'S',
    LogicalKeyboardKey.keyT: 'T',
    LogicalKeyboardKey.keyU: 'U',
    LogicalKeyboardKey.keyV: 'V',
    LogicalKeyboardKey.keyW: 'W',
    LogicalKeyboardKey.keyX: 'X',
    LogicalKeyboardKey.keyY: 'Y',
    LogicalKeyboardKey.keyZ: 'Z',
  };
  final letter = letterMap[key];
  if (letter != null) return letter;
  if (key == LogicalKeyboardKey.tab) return 'Tab';
  if (key == LogicalKeyboardKey.comma) return ',';
  if (key == LogicalKeyboardKey.period) return '.';
  if (key == LogicalKeyboardKey.slash) return '/';
  if (key == LogicalKeyboardKey.backspace) return 'Backspace';
  if (key == LogicalKeyboardKey.enter) return 'Enter';
  if (key == LogicalKeyboardKey.space) return 'Space';
  if (key == LogicalKeyboardKey.escape) return 'Esc';
  if (key == LogicalKeyboardKey.bracketLeft) return '[';
  if (key == LogicalKeyboardKey.bracketRight) return ']';
  if (key == LogicalKeyboardKey.backquote) return '`';
  if (key == LogicalKeyboardKey.pageUp) return 'PageUp';
  if (key == LogicalKeyboardKey.pageDown) return 'PageDown';
  if (key == LogicalKeyboardKey.insert) return 'Ins';
  if (key == LogicalKeyboardKey.f11) return 'F11';
  if (key == LogicalKeyboardKey.arrowUp) return '↑';
  if (key == LogicalKeyboardKey.arrowDown) return '↓';
  if (key == LogicalKeyboardKey.arrowLeft) return '←';
  if (key == LogicalKeyboardKey.arrowRight) return '→';
  return key.keyLabel;
}

// ─────────────────────────────────────────────────────────────────────
// Binding factories — one per scope.
//
// Each factory takes plain callbacks (instance methods bound from the
// caller) and returns a Map<ShortcutActivator, VoidCallback> ready to
// hand to `CallbackShortcuts(bindings: ...)`. Closures capture the
// passed-in callbacks by reference, so the map can be rebuilt on
// every build without leaking (the closure lifetime is tied to the
// owning widget, which is exactly what we want).
// ─────────────────────────────────────────────────────────────────────

/// USB-HID logical keys for digit 1..9 used by Ctrl+Shift+N workspace
/// jump and Ctrl+N tab jump. Defined here (not in terminal_view.dart)
/// because both the App and Workspace factories need them.
const _digitKeys = <LogicalKeyboardKey>[
  LogicalKeyboardKey.digit1,
  LogicalKeyboardKey.digit2,
  LogicalKeyboardKey.digit3,
  LogicalKeyboardKey.digit4,
  LogicalKeyboardKey.digit5,
  LogicalKeyboardKey.digit6,
  LogicalKeyboardKey.digit7,
  LogicalKeyboardKey.digit8,
  LogicalKeyboardKey.digit9,
];

/// App-level bindings, installed at `AppShell.build`. These win over
/// every other binding in the tree because the `CallbackShortcuts`
/// widget sits at the top of the shell subtree.
///
/// All bindings use `Ctrl/Cmd+Shift+letter` (Windows Terminal / GNOME
/// Terminal / Konsole convention) — none of them collide with
/// readline, vim, tmux, btop, or shell line-editing.
class AppShellBindings {
  static Map<ShortcutActivator, VoidCallback> build({
    required VoidCallback toggleDrawer,
    required VoidCallback newWorkspace,
    required VoidCallback closeCurrentWorkspace,
    required VoidCallback nextWorkspace,
    required VoidCallback previousWorkspace,
    required void Function(int index) jumpToWorkspace,
    required VoidCallback toggleFullscreen,
    required VoidCallback quit,
    required void Function(String feature) showReservedHint,
  }) {
    final bindings = <ShortcutActivator, VoidCallback>{};

    bindings[primary(LogicalKeyboardKey.keyB, shift: true)] = toggleDrawer;
    bindings[primary(LogicalKeyboardKey.keyN, shift: true)] = newWorkspace;
    bindings[primary(LogicalKeyboardKey.keyW, shift: true)] =
        closeCurrentWorkspace;
    bindings[primary(LogicalKeyboardKey.bracketRight, shift: true)] =
        nextWorkspace;
    bindings[primary(LogicalKeyboardKey.bracketLeft, shift: true)] =
        previousWorkspace;

    // macOS + Linux alias for the two workspace-cycle bindings above.
    //
    // Root cause (verified against the engine source): both embedders
    // derive a key event's logical key from a *shifted* source, so
    // Ctrl+Shift+[ / ] never report `bracketLeft` / `bracketRight`.
    //
    // - macOS: `FlutterEmbedderKeyResponder.handleDownEvent` prefers
    //   the layout map, which only populates letters/digits; symbol
    //   keys fall back to `charactersIgnoringModifiers`, which per
    //   Apple's contract ignores all modifiers EXCEPT Shift: ⌘⇧[
    //   reports `{` → logical `braceLeft` (0x7b), ⌘⇧] reports `}` →
    //   `braceRight` (0x7d).
    // - Linux: `fl_key_event_get_keyval` returns GDK's keyval for
    //   the event, and GDK translates the hardware key with the
    //   current XKB modifier state — Shift+[ on a US layout is keyval
    //   `braceleft` (0x7b) → logical `braceLeft` via the embedder's
    //   unicode path (keyval < 256). The GTK embedder's layout-goal
    //   system (`fl_keyboard_manager.cc` guarantee_layout) overrides
    //   this with a keycode→logical US map, but only for *mandatory*
    //   goals — letters and digits — which is why Ctrl+Shift+N
    //   reports `keyN` and Ctrl+Shift+1..9 report `digit1..9` on
    //   Linux. Bracket goals are non-mandatory, and any ASCII clue
    //   (< 256, `is_eascii`) disqualifies the US fallback, so
    //   brackets take the keyval path.
    //
    // The fix: bind the brace variants too, on macOS and Linux.
    // Windows is untouched — its embedder derives the logical key
    // from the virtual key code (VK_OEM_4/VK_OEM_6), which Windows
    // keeps at the unshifted base level, so Ctrl+Shift+[ / ] report
    // `bracketLeft`/`bracketRight` and the aliases stay unbound there.
    // The aliases describe the same physical chord (Ctrl/⌘+Shift+[ /
    // ]), so the Settings → Shortcuts manifest intentionally does not
    // list them separately.
    //
    // Passthrough note: before these aliases existed, the brace chords
    // fell through the early-key handler and were encoded into PTY
    // bytes by `flutter_alacritty`'s `_onKeyFallback`. They are now
    // intentionally consumed by the app. If a future "key passthrough"
    // / user keymap feature surfaces, remember that these chords are
    // no longer reachable from the shell on macOS/Linux.
    if (Platform.isMacOS || Platform.isLinux) {
      bindings[primary(LogicalKeyboardKey.braceRight, shift: true)] =
          nextWorkspace;
      bindings[primary(LogicalKeyboardKey.braceLeft, shift: true)] =
          previousWorkspace;
    }
    // No `Ctrl+,` / `Cmd+,` settings binding — per user request we
    // gave up trying to make it work; settings are reachable via
    // the drawer's Settings button instead.
    bindings[primary(LogicalKeyboardKey.keyQ, shift: true)] = quit;

    for (var i = 0; i < _digitKeys.length; i++) {
      final idx = i;
      bindings[primary(_digitKeys[i], shift: true)] = () =>
          jumpToWorkspace(idx);
    }

    // Fullscreen: F11 on Windows / Linux (universal binding,
    // conflicts with nothing because F-keys are not bound by any
    // shell / terminal app). On macOS, the system reserves F11 for
    // "Show Desktop" (Expose), so we use Ctrl+Cmd+F instead — the
    // conventional macOS fullscreen toggle (matches Chrome, VSCode,
    // iTerm2).
    if (Platform.isMacOS) {
      bindings[const SingleActivator(
            LogicalKeyboardKey.keyF,
            control: true,
            meta: true,
          )] =
          toggleFullscreen;
    } else {
      bindings[const SingleActivator(LogicalKeyboardKey.f11)] =
          toggleFullscreen;
    }

    // Reserved — search.
    bindings[primary(LogicalKeyboardKey.keyF, shift: true)] = () =>
        showReservedHint('Search is coming soon');

    // Reserved — vi mode.
    bindings[primary(LogicalKeyboardKey.space, shift: true)] = () =>
        showReservedHint('Vi mode is coming soon');

    return bindings;
  }
}

/// Workspace-level bindings, installed at `TerminalWorkspace.build`.
/// These fire when no `AppShell` ancestor binding matched.
class WorkspaceBindings {
  static Map<ShortcutActivator, VoidCallback> build({
    required VoidCallback newTab,
    required VoidCallback closeTab,
    required VoidCallback nextTab,
    required VoidCallback previousTab,
    required void Function(int index) jumpToTab,
    required VoidCallback splitRight,
    required VoidCallback splitDown,
    required void Function(PaneDirection direction) focusPaneInDirection,
    required VoidCallback toggleMaximizePane,
  }) {
    final bindings = <ShortcutActivator, VoidCallback>{};

    // Tab operations. `Ctrl+Shift+T` opens a new tab in the focused
    // pane — the `Ctrl+Alt+T` triple-modifier we previously used was
    // awkward on AZERTY / Dvorak and on Windows with Ctrl-Shift
    // already mapped to "switch input language" by some IMEs. The
    // reopen-last-closed-tab feature has been removed per user
    // request (it was rarely useful and conflicted with the
    // `Ctrl+Shift+T` shortcut we now use for new tab).
    bindings[primary(LogicalKeyboardKey.keyT, shift: true)] = newTab;
    bindings[primary(LogicalKeyboardKey.keyK, shift: true)] = closeTab;
    bindings[SingleActivator(LogicalKeyboardKey.tab, control: true)] = nextTab;
    bindings[SingleActivator(
          LogicalKeyboardKey.tab,
          control: true,
          shift: true,
        )] =
        previousTab;
    // macOS tab-cycle aliases — README documents `Cmd+Option+→` /
    // `Cmd+Option+←` for tab cycling on macOS. The Ctrl+Tab forms above
    // keep working (external keyboards, existing muscle memory), but
    // Tab-chords are awkward on Mac laptop keyboards; the ⌘⌥arrow
    // aliases follow the same platform-conditional pattern as the
    // braceLeft / braceRight workspace-cycle aliases in
    // [AppShellBindings.build] — the Settings → Shortcuts manifest
    // intentionally does not list them separately. Passthrough note:
    // like the brace aliases, these chords are consumed by the app on
    // macOS and never reach the PTY.
    if (Platform.isMacOS) {
      bindings[primary(LogicalKeyboardKey.arrowRight, alt: true)] = nextTab;
      bindings[primary(LogicalKeyboardKey.arrowLeft, alt: true)] =
          previousTab;
    }

    for (var i = 0; i < _digitKeys.length; i++) {
      final idx = i;
      bindings[SingleActivator(_digitKeys[i], control: true)] = () =>
          jumpToTab(idx);
      // macOS alias — README documents `Cmd+1` … `9` for tab jump on
      // macOS (`Ctrl+1` … `9` everywhere else). Distinct from the
      // app-scope `Cmd+Shift+1` … `9` workspace jump (Shift differs).
      if (Platform.isMacOS) {
        bindings[primary(_digitKeys[i])] = () => jumpToTab(idx);
      }
    }

    // Split operations.
    bindings[primary(LogicalKeyboardKey.keyD, shift: true)] = splitRight;
    bindings[primary(LogicalKeyboardKey.keyE, shift: true)] = splitDown;

    // Pane focus — Ctrl+Shift+arrows. Mirrors i3 / sway / vimium
    // convention (with the primary modifier instead of Alt). The
    // early-key handler runs *before* `flutter_alacritty`'s
    // `_onKeyFallback`, so even if some shell binding consumed the
    // chord (none does by default — `Ctrl+Shift+arrows` is free in
    // bash, zsh, fish, vim normal mode, tmux default prefix), our
    // dispatch wins and the chord never leaks to the PTY.
    bindings[primary(LogicalKeyboardKey.arrowUp, shift: true)] = () =>
        focusPaneInDirection(PaneDirection.up);
    bindings[primary(LogicalKeyboardKey.arrowDown, shift: true)] = () =>
        focusPaneInDirection(PaneDirection.down);
    bindings[primary(LogicalKeyboardKey.arrowLeft, shift: true)] = () =>
        focusPaneInDirection(PaneDirection.left);
    bindings[primary(LogicalKeyboardKey.arrowRight, shift: true)] = () =>
        focusPaneInDirection(PaneDirection.right);

    // Maximize / restore.
    bindings[primary(LogicalKeyboardKey.keyM, shift: true)] =
        toggleMaximizePane;

    return bindings;
  }
}

/// Terminal-engine bindings, installed at `TerminalView.build`. These
/// are the deepest layer — `flutter_alacritty`'s internal `Shortcuts`
/// widget consumes everything that doesn't match here.
///
/// We deliberately do NOT bind bare Ctrl+letter without Shift / Alt —
/// those are owned by readline / vim / bash and we just pass them
/// through to the PTY. The `Ctrl+U/K/L/A/E` cluster writes raw bytes
/// directly through `_engine.write(...)`, bypassing the Shortcuts
/// activator entirely so the shell always sees the bytes.
///
/// **PageUp / PageDown are deliberately NOT bound anywhere in the app.**
/// Bare page keys are PTY input: the running program must receive
/// `ESC [ 5 ~` / `ESC [ 6 ~` so full-screen apps (less, vim, opencode) can
/// page themselves. An earlier revision bound them here for app-level
/// scrollback dispatch; that both swallowed the keys (GitHub issue #14) and
/// was structurally wrong, because this handler returns `handled` after the
/// first match and would keep `flutter_alacritty`'s `_onKeyFallback` from
/// ever reaching `encodeKey`.
///
/// **Shift+PageUp / Shift+PageDown** are owned by the emulator: they scroll
/// the local scrollback 5 pages per press, bound in
/// `TerminalView._alacrittyShortcutsWithShiftVariants` with a
/// `Focus`-level safety net in `_handleKeyFallback`. See
/// `terminal_view.dart` for the full reasoning.
///
/// Font zoom (`Ctrl+=` / `Ctrl++` / `Ctrl+-` / `Ctrl+0` and the
/// `Ctrl+Shift+…` variants) is **not** bound here. Alacritty owns
/// font-size state — the engine re-emits the configured font size
/// on `reconfigure(...)`, and the TerminalView's default action
/// handlers in `defaultTerminalActions` already wire the bundled
/// `defaultTerminalShortcuts` map to `IncreaseFontSizeIntent` /
/// `DecreaseFontSizeIntent` / `ResetFontSizeIntent`. Reimplementing
/// zoom on our side would duplicate that logic, drift from
/// alacritty's source of truth, and miss out on any future zoom
/// behavior alacritty adds. Instead, `TerminalView` injects an
/// extended `shortcuts:` map into `fa.TerminalView` — alacritty's
/// defaults plus our `Ctrl+Shift+…` variants (which alacritty's
/// stock bindings don't ship, since the upstream alacritty project
/// only configures the unshifted forms).
class TerminalBindings {
  static Map<ShortcutActivator, VoidCallback> build({
    required VoidCallback copySelection,
  }) {
    final bindings = <ShortcutActivator, VoidCallback>{};

    // Clipboard COPY. We bind:
    //   - `Ctrl+Shift+C` → copy selection (matches FA's default but we keep
    //     our own for consistency — works in all paths including right-click
    //     menu / accessibility tools that prefer us over FA).
    //   - `Ctrl+Insert`  → copy selection (alt).
    //
    // PASTE (Ctrl+V / Ctrl+Shift+V / Shift+Insert) is NOT bound here. It is
    // owned entirely by flutter_alacritty's `Shortcuts` map — see
    // `TerminalViewState._alacrittyShortcutsWithShiftVariants` (maps all
    // three forms to `PasteIntent`) and `_alacrittyActions` (routes
    // `PasteIntent` to the image-aware `_pasteFromClipboard`). Binding paste
    // at this app level — delegating through `_AppShellState` — proved
    // unreliable for the image-clipboard trigger; the PasteIntent path
    // calls `_pasteFromClipboard` directly on the focused TerminalViewState.
    // See GitHub issue #2.
    bindings[primary(LogicalKeyboardKey.keyC, shift: true)] = copySelection;
    bindings[const SingleActivator(LogicalKeyboardKey.insert, control: true)] =
        copySelection;

    // Readline passthrough (Ctrl+U/K/L/A/E) is NOT in this map — the
    // terminal view wires those directly to `_engine.write(...)` with
    // the appropriate control byte, bypassing the activator system so
    // the shell always receives the bytes regardless of Flutter's
    // shortcut state. See `TerminalView._sendCtrlU/K/L/A/E`.

    return bindings;
  }
}

/// The local AI agent's two keys (docs/ai-integration-plan.md, 4.1).
///
/// The app shell merges these only while `agent.enabled` is on, so a
/// user who leaves the agent off never sees them. `Ctrl+Shift+I` is "I"
/// for inline reply; today terminal programs receive it as their own
/// key, and with the agent on Octodo keeps it. `Ctrl+Shift+Space` is
/// not touched.
class AgentBindings {
  static Map<ShortcutActivator, VoidCallback> build({
    required VoidCallback togglePalette,
    required VoidCallback copyLastReply,
  }) {
    return {
      primary(LogicalKeyboardKey.keyI, shift: true): togglePalette,
      primary(LogicalKeyboardKey.keyA, shift: true): copyLastReply,
    };
  }
}

/// Cardinal direction for `Ctrl/Cmd+Shift+arrow` pane focus.
enum PaneDirection { up, down, left, right }

// ─────────────────────────────────────────────────────────────────────
// Manifest — enumeration of every shortcut the app exposes, for the
// Settings → Shortcuts tab.
//
// Kept separate from the [AppShellBindings.build] /
// [WorkspaceBindings.build] / [TerminalBindings.build] factories so
// the UI can iterate a `(description, activator)` list without
// constructing callback closures. The factories remain the source
// of truth for *behavior*; this list is the source of truth for
// *display*.
//
// Drift between the two is a real risk: if a new binding is added
// to a factory without a matching entry here, the user will see
// fewer rows in the Shortcuts tab than the app actually responds
// to. The trade-off is acceptable for a docs-only feature, and
// `test/app_shortcuts_test.dart` locks down the manifest's shape
// (every entry has a non-empty description, a valid activator, a
// known category) so unintentional breakage is caught by CI.
// ─────────────────────────────────────────────────────────────────────

/// Display metadata for a single shortcut. Rendered as a row in
/// the Shortcuts settings tab: description on the left, [label] on
/// the right.
class ShortcutInfo {
  /// One of `'App'`, `'Workspace'`, `'Terminal'`. The Settings UI
  /// groups rows by this value and renders a section header per
  /// group (preserving the order returned by [allShortcuts]).
  final String category;

  /// Human-readable description, e.g. `'Toggle sidebar drawer'`.
  /// Rendered as the row's title.
  final String description;

  /// The [ShortcutActivator] that triggers the binding. The row's
  /// trailing chip is rendered from this via [formatActivator].
  final ShortcutActivator activator;

  const ShortcutInfo({
    required this.category,
    required this.description,
    required this.activator,
  });

  String get label => formatActivator(activator);
}

/// Every shortcut the app exposes, in dispatch order
/// (App → Workspace → Terminal, matching the merge order in
/// `_AppShellState._buildMergedShortcuts`). Re-evaluated on each
/// call so the platform-conditional fullscreen entry picks the
/// right activator (F11 on Win/Linux, Cmd+Ctrl+F on macOS).
///
/// Categories are preserved in the order `App`, `Workspace`,
/// `Terminal`. The Settings UI relies on this order to decide
/// which section header to render first.
List<ShortcutInfo> get allShortcuts => [
  // ── App scope ────────────────────────────────────────
  ShortcutInfo(
    category: 'App',
    description: 'Toggle sidebar drawer',
    activator: primary(LogicalKeyboardKey.keyB, shift: true),
  ),
  ShortcutInfo(
    category: 'App',
    description: 'New workspace',
    activator: primary(LogicalKeyboardKey.keyN, shift: true),
  ),
  ShortcutInfo(
    category: 'App',
    description: 'Close current workspace',
    activator: primary(LogicalKeyboardKey.keyW, shift: true),
  ),
  ShortcutInfo(
    category: 'App',
    description: 'Next workspace',
    activator: primary(LogicalKeyboardKey.bracketRight, shift: true),
  ),
  ShortcutInfo(
    category: 'App',
    description: 'Previous workspace',
    activator: primary(LogicalKeyboardKey.bracketLeft, shift: true),
  ),
  ShortcutInfo(
    category: 'App',
    description: 'Jump to workspace 1–9',
    activator: primary(LogicalKeyboardKey.digit1, shift: true),
  ),
  ShortcutInfo(
    category: 'App',
    description: 'Toggle fullscreen',
    activator: Platform.isMacOS
        ? const SingleActivator(
            LogicalKeyboardKey.keyF,
            control: true,
            meta: true,
          )
        : const SingleActivator(LogicalKeyboardKey.f11),
  ),
  ShortcutInfo(
    category: 'App',
    description: 'Quit',
    activator: primary(LogicalKeyboardKey.keyQ, shift: true),
  ),
  ShortcutInfo(
    category: 'App',
    description: 'Search (reserved — coming soon)',
    activator: primary(LogicalKeyboardKey.keyF, shift: true),
  ),
  ShortcutInfo(
    category: 'App',
    description: 'Vi mode (reserved — coming soon)',
    activator: primary(LogicalKeyboardKey.space, shift: true),
  ),
  ShortcutInfo(
    category: 'App',
    description: 'Local AI palette (while the agent is enabled)',
    activator: primary(LogicalKeyboardKey.keyI, shift: true),
  ),
  ShortcutInfo(
    category: 'App',
    description: 'Copy last local AI reply (while the agent is enabled)',
    activator: primary(LogicalKeyboardKey.keyA, shift: true),
  ),

  // ── Workspace scope ──────────────────────────────────
  ShortcutInfo(
    category: 'Workspace',
    description: 'New tab',
    activator: primary(LogicalKeyboardKey.keyT, shift: true),
  ),
  ShortcutInfo(
    category: 'Workspace',
    description: 'Close tab',
    activator: primary(LogicalKeyboardKey.keyK, shift: true),
  ),
  ShortcutInfo(
    category: 'Workspace',
    description: 'Next tab',
    activator: const SingleActivator(LogicalKeyboardKey.tab, control: true),
  ),
  ShortcutInfo(
    category: 'Workspace',
    description: 'Previous tab',
    activator: const SingleActivator(
      LogicalKeyboardKey.tab,
      control: true,
      shift: true,
    ),
  ),
  ShortcutInfo(
    category: 'Workspace',
    description: 'Jump to tab 1–9',
    activator: const SingleActivator(LogicalKeyboardKey.digit1, control: true),
  ),
  ShortcutInfo(
    category: 'Workspace',
    description: 'Split right',
    activator: primary(LogicalKeyboardKey.keyD, shift: true),
  ),
  ShortcutInfo(
    category: 'Workspace',
    description: 'Split down',
    activator: primary(LogicalKeyboardKey.keyE, shift: true),
  ),
  ShortcutInfo(
    category: 'Workspace',
    description: 'Focus pane up',
    activator: primary(LogicalKeyboardKey.arrowUp, shift: true),
  ),
  ShortcutInfo(
    category: 'Workspace',
    description: 'Focus pane down',
    activator: primary(LogicalKeyboardKey.arrowDown, shift: true),
  ),
  ShortcutInfo(
    category: 'Workspace',
    description: 'Focus pane left',
    activator: primary(LogicalKeyboardKey.arrowLeft, shift: true),
  ),
  ShortcutInfo(
    category: 'Workspace',
    description: 'Focus pane right',
    activator: primary(LogicalKeyboardKey.arrowRight, shift: true),
  ),
  ShortcutInfo(
    category: 'Workspace',
    description: 'Maximize / restore pane',
    activator: primary(LogicalKeyboardKey.keyM, shift: true),
  ),

  // ── Terminal scope ───────────────────────────────────
  ShortcutInfo(
    category: 'Terminal',
    description: 'Copy selection',
    activator: primary(LogicalKeyboardKey.keyC, shift: true),
  ),
  ShortcutInfo(
    category: 'Terminal',
    description: 'Copy selection (alt)',
    activator: const SingleActivator(LogicalKeyboardKey.insert, control: true),
  ),
  ShortcutInfo(
    category: 'Terminal',
    description: 'Paste',
    activator: primary(LogicalKeyboardKey.keyV),
  ),
  ShortcutInfo(
    category: 'Terminal',
    description: 'Paste (alt)',
    activator: const SingleActivator(LogicalKeyboardKey.insert, shift: true),
  ),
];
