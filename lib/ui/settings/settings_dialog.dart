// The settings dialog:
//   * NavigationDrawer on the left (General / Terminal / Shortcuts
//     / Settings files, plus the agent's developer page in a debug
//     build — `agentDebugUiEnabled`).
//   * Detail pane on the right: a single eager (non-lazy)
//     SingleChildScrollView with all sections upfront, so any
//     row can be scrolled to via GlobalKey.
//   * Top-right toggle: "Show JSON paths" (debug).
//   * Bottom bar: "Open settings.json" (reveals the file) and
//     "Reset all to defaults".

import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../src/agent/agent_runtime.dart' show agentDebugUiEnabled;
import '../../src/app_info.dart';
import '../../src/log.dart';
import '../../src/notifications/desktop_notifications.dart';
import '../../src/settings/setting.dart';
import '../../src/settings/settings_catalog.dart';
import '../../src/settings/json_settings_store.dart';
import '../../src/settings/settings_runtime.dart';
import '../../src/shortcuts/app_shortcuts.dart';
import '../../src/terminal/font_family_options.dart';
import '../../src/terminal/shell_profiles.dart';
import '../../src/theme/palette_context.dart';
import '../agent/agent_debug_panel.dart';
import 'chrome/settings_card.dart';
import 'chrome/settings_row.dart';
import 'widgets/trailing_widgets.dart';

class SettingsDialog extends StatefulWidget {
  /// Detected shell profiles, threaded down to the `terminal.defaultShell`
  /// row so it can offer a dropdown of real options instead of a free-text
  /// field. Passed in (rather than re-detected here) because detection
  /// spawns `wsl.exe` — the app shell already has the list.
  final List<ShellProfile> availableShells;

  const SettingsDialog({
    super.key,
    this.availableShells = const <ShellProfile>[],
  });
  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  bool _showJsonPaths = false;
  String _section = 'general';

  /// Timestamp of the most recent write, used to drive the
  /// "Saved" indicator in the footer. null = no writes yet.
  DateTime? _lastWrite;

  /// Set briefly after a write to drive a pulse animation.
  bool _pulse = false;

  StreamSubscription<void>? _writeSub;

  /// Owned by the dialog for its lifetime. Constructed here so the
  /// scan is kicked off exactly once when the panel opens and
  /// disposed automatically when the panel closes. Descendants
  /// read the result via [FontFamilyCacheScope.of].
  late final FontFamilyCache _fontCache = FontFamilyCache()..load();

  @override
  void initState() {
    super.initState();
    _writeSub = SettingsRuntime.instance.store.watchWrites().listen(
      (_) => _onWrite(),
    );
  }

  @override
  void dispose() {
    _writeSub?.cancel();
    _fontCache.dispose();
    super.dispose();
  }

  void _onWrite() {
    if (!mounted) return;
    setState(() {
      _lastWrite = DateTime.now();
      _pulse = true;
    });
    Future.delayed(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _pulse = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final runtime = SettingsRuntime.instance;
    final catalog = runtime.catalog;
    final palette = context.palette;
    return FontFamilyCacheScope(
      notifier: _fontCache,
      child: Dialog(
        child: SizedBox(
          width: 900,
          height: 640,
          child: Column(
            children: [
              _Header(
                showJsonPaths: _showJsonPaths,
                onToggleJsonPaths: (v) => setState(() => _showJsonPaths = v),
              ),
              Expanded(
                child: Row(
                  children: [
                    SizedBox(
                      width: 200,
                      child: _Sidebar(
                        selected: _section,
                        onSelect: (s) => setState(() => _section = s),
                      ),
                    ),
                    Container(width: 1, color: palette.rowSurface),
                    Expanded(
                      child: _Detail(
                        section: _section,
                        catalog: catalog,
                        showJsonPaths: _showJsonPaths,
                        availableShells: widget.availableShells,
                      ),
                    ),
                  ],
                ),
              ),
              _Footer(runtime: runtime, lastWrite: _lastWrite, pulse: _pulse),
            ],
          ),
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  final bool showJsonPaths;
  final ValueChanged<bool> onToggleJsonPaths;
  const _Header({required this.showJsonPaths, required this.onToggleJsonPaths});
  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Container(
      height: 52,
      padding: const EdgeInsets.symmetric(horizontal: 18),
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
            child: Icon(Icons.settings, size: 16, color: palette.accentBlue),
          ),
          const SizedBox(width: 10),
          Text(
            'Settings',
            style: TextStyle(
              color: palette.textPrimary,
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: palette.rowSurface,
              borderRadius: BorderRadius.circular(3),
            ),
            child: Text(
              kAppName,
              style: TextStyle(
                color: palette.textSecondary,
                fontSize: 10,
                fontFamily: 'monospace',
              ),
            ),
          ),
          const Spacer(),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Show JSON paths',
                style: TextStyle(color: palette.textSecondary, fontSize: 11),
              ),
              const SizedBox(width: 6),
              Switch(value: showJsonPaths, onChanged: onToggleJsonPaths),
            ],
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 18),
            color: palette.textSecondary,
            visualDensity: VisualDensity.compact,
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  final String selected;
  final ValueChanged<String> onSelect;
  const _Sidebar({required this.selected, required this.onSelect});

  static const _items = [
    ('general', 'General', Icons.tune),
    ('terminal', 'Terminal', Icons.terminal),
    ('shortcuts', 'Shortcuts', Icons.keyboard),
    ('paths', 'Settings files', Icons.folder),
    // The agent's developer page (docs/ai-integration-plan.md 3.4).
    if (agentDebugUiEnabled)
      ('agent', 'Agent (debug)', Icons.psychology_outlined),
  ];

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Container(
      color: palette.drawerSurface,
      child: ListView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        children: [
          for (final (id, label, icon) in _items)
            _SidebarItem(
              label: label,
              icon: icon,
              selected: id == selected,
              onTap: () => onSelect(id),
            ),
        ],
      ),
    );
  }
}

class _SidebarItem extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  const _SidebarItem({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            color: selected
                ? palette.accentBlue.withValues(alpha: 0.20)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: selected
                  ? palette.accentBlue.withValues(alpha: 0.6)
                  : Colors.transparent,
              width: 1,
            ),
          ),
          child: Row(
            children: [
              Icon(
                icon,
                size: 15,
                color: selected ? palette.accentBlue : palette.textMuted,
              ),
              const SizedBox(width: 10),
              Text(
                label,
                style: TextStyle(
                  color: selected ? palette.textPrimary : palette.textSecondary,
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Detail extends StatelessWidget {
  final String section;
  final SettingsCatalog catalog;
  final bool showJsonPaths;
  final List<ShellProfile> availableShells;
  const _Detail({
    required this.section,
    required this.catalog,
    required this.showJsonPaths,
    this.availableShells = const <ShellProfile>[],
  });

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Container(
      color: palette.dialogSurface,
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(vertical: 4),
        // Eager (non-lazy) — every row is built upfront so any can
        // be scrolled to via GlobalKey.
        child: switch (section) {
          'general' => _buildGeneral(),
          'terminal' => _buildTerminal(),
          'shortcuts' => _buildShortcuts(),
          'paths' => _buildPaths(context),
          'agent' => const AgentDebugPanel(),
          _ => const SizedBox.shrink(),
        },
      ),
    );
  }

  Widget _buildTerminal() {
    final store = SettingsRuntime.instance.store;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SettingsSectionHeader('TERMINAL'),
        SettingsCard(
          children: [
            _rowFor(catalog.terminal.defaultShell, showJsonPaths, store),
            _rowFor(catalog.terminal.fontFamily, showJsonPaths, store),
            _rowFor(catalog.terminal.fontSize, showJsonPaths, store),
            _rowFor(catalog.terminal.cursorStyle, showJsonPaths, store),
            _rowFor(catalog.terminal.cursorColor, showJsonPaths, store),
            _rowFor(catalog.terminal.cursorBlink, showJsonPaths, store),
            _rowFor(catalog.terminal.scrollbackLines, showJsonPaths, store),
            _rowFor(catalog.terminal.copyOnSelect, showJsonPaths, store),
            _rowFor(catalog.terminal.bellMode, showJsonPaths, store),
            _rowFor(catalog.terminal.linkClickModifier, showJsonPaths, store),
          ],
        ),
      ],
    );
  }

  Widget _buildShortcuts() {
    final store = SettingsRuntime.instance.store;
    // Group by category, preserving the manifest's iteration order
    // (App → Workspace → Terminal — see [allShortcuts] in
    // `app_shortcuts.dart`). We use a `LinkedHashMap` (the default)
    // to keep insertion order stable across rebuilds, and we fold
    // over the manifest rather than building three separate lists
    // by hand so adding a new category to the manifest is a
    // one-line change.
    final grouped = <String, List<ShortcutInfo>>{};
    for (final s in allShortcuts) {
      grouped.putIfAbsent(s.category, () => []).add(s);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // ── Master toggle ──────────────────────────────────
        const SettingsSectionHeader('SHORTCUTS'),
        SettingsCard(
          children: [_rowFor(catalog.shortcuts.enabled, showJsonPaths, store)],
        ),
        // ── Per-scope reference list ───────────────────────
        for (final entry in grouped.entries) ...[
          SettingsSectionHeader('${entry.key.toUpperCase()} SHORTCUTS'),
          SettingsCard(
            children: [
              for (final info in entry.value) _ShortcutRow(info: info),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildGeneral() {
    final store = SettingsRuntime.instance.store;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SettingsSectionHeader('GENERAL'),
        SettingsCard(
          children: [
            // Iterate `catalog.general.all` so the row order is owned
            // by the catalog (single source of truth) — keeps the UI
            // and the catalog tests in sync without duplicating the
            // declaration in two places. `_visibleRows` hides
            // dependent sub-items (e.g. the notification threshold)
            // while their master toggle is off.
            ..._visibleRows(catalog.general.all, showJsonPaths, store),
          ],
        ),
        if (store.get<bool>(catalog.general.desktopNotifications)) ...[
          const SizedBox(height: 8),
          SettingsCard(
            children: [
              _ActionRow(
                icon: Icons.notifications_active_outlined,
                title: 'Open system notification settings',
                subtitle: Platform.isMacOS
                    ? 'Switch Octodo to "Alerts" so banners stay on screen '
                          'until dismissed.'
                    : Platform.isLinux
                    ? 'Adjust how your desktop shows Octodo notifications '
                          '(GNOME Settings or KDE System Settings).'
                    : 'Adjust how Windows shows Octodo toasts.',
                onTap: () => DesktopNotifications().openSystemSettings(),
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildPaths(BuildContext context) {
    final runtime = SettingsRuntime.instance;
    final store = runtime.store;
    final path = (store as JsonSettingsStore).path;
    final palette = context.palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SettingsSectionHeader('SETTINGS FILE'),
        SettingsCard(children: [_PathRow(store: store, isPrimary: true)]),
        const SettingsSectionHeader('ACTIONS'),
        SettingsCard(
          children: [
            _ActionRow(
              icon: Icons.folder_open,
              title: 'Reveal settings file in file manager',
              subtitle: 'Open the location of the settings file.',
              onTap: () => runtime.hostActions.revealInFileManager(path),
            ),
            _ActionRow(
              icon: Icons.edit,
              title: 'Open settings file in text editor',
              subtitle: 'Edit the JSONC file directly. Changes hot-reload.',
              onTap: () => runtime.hostActions.openInExternalEditor(path),
            ),
            _ActionRow(
              icon: Icons.restart_alt,
              title: 'Reset all to defaults',
              subtitle: 'Clear every setting in the settings file.',
              destructive: true,
              onTap: () async {
                final confirm = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: const Text('Reset all settings?'),
                    content: const Text(
                      'This clears every value in the settings file. Defaults will be used.',
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.of(ctx).pop(false),
                        child: const Text('Cancel'),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: palette.accentPink,
                        ),
                        onPressed: () => Navigator.of(ctx).pop(true),
                        child: const Text('Reset'),
                      ),
                    ],
                  ),
                );
                if (confirm == true) {
                  await runtime.store.resetAll();
                }
              },
            ),
          ],
        ),
      ],
    );
  }

  Widget _rowFor(Setting<dynamic> setting, bool showJsonPaths, store) {
    final trailing = _trailingFor(setting, store);
    return SettingsCardRow(
      jsonKey: setting.key,
      title: setting.title,
      subtitle: setting.subtitle,
      leadingIcon: setting.icon,
      indent: setting.dependsOn != null,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          trailing,
          const SizedBox(width: 6),
          ResetButtonTrailing(
            setting: setting,
            store: store,
            isAtDefault: !store.isExplicitlySet(setting),
          ),
        ],
      ),
      showJsonPaths: showJsonPaths,
    );
  }

  /// Settings rows for one section, with dependent sub-items hidden
  /// while their master toggle is off. The dialog rebuilds on every
  /// store write (`_onWrite`), so flipping the toggle re-evaluates
  /// the visibility immediately.
  List<Widget> _visibleRows(
    Iterable<Setting<dynamic>> settings,
    bool showJsonPaths,
    store,
  ) {
    return [
      for (final s in settings)
        if (s.dependsOn == null || store.get<bool>(s.dependsOn!))
          _rowFor(s, showJsonPaths, store),
    ];
  }

  Widget _trailingFor(Setting<dynamic> setting, store) {
    if (setting is BoolSetting) {
      return BoolToggleTrailing(setting: setting, store: store);
    } else if (setting is IntSetting) {
      return IntInputTrailing(setting: setting, store: store);
    } else if (setting is DoubleSetting) {
      // Background opacity & frost level read better as a live slider
      // than a numeric stepper — dragging retints the app immediately.
      if (setting.key == 'appearance.backgroundOpacity' ||
          setting.key == 'appearance.frostLevel') {
        return DoubleSliderTrailing(setting: setting, store: store);
      }
      return DoubleInputTrailing(setting: setting, store: store);
    } else if (setting is StringSetting) {
      // Shell picker: a free-text field would let the user type a
      // `shortName` that matches nothing and silently falls back to the
      // first profile at startup. Offer the detected profiles instead.
      if (setting.key == 'terminal.defaultShell') {
        return DefaultShellDropdownTrailing(
          setting: setting,
          store: store,
          shells: availableShells,
        );
      }
      // Special-case the terminal font: a free-text field lets the
      // user type typos that silently fall back to monospace, which
      // they then can't debug. Show a dropdown of the monospace
      // faces commonly installed on Windows (plus the user's current
      // value if it's a custom face not in the known list).
      if (setting.key == 'terminal.fontFamily') {
        return FontFamilyDropdownTrailing(setting: setting, store: store);
      }
      // Theme picker: dropdown of the registered palette ids, with
      // each palette's display name shown plus a sun/moon icon for
      // brightness. Driving the dropdown off [AppPalettes.all] means
      // new palettes automatically show up in the UI.
      if (setting.key == 'appearance.themeName') {
        return ThemeDropdownTrailing(setting: setting, store: store);
      }
      return StringTextFieldTrailing(setting: setting, store: store);
    } else if (setting is EnumSetting) {
      return EnumDropdownTrailing(setting: setting, store: store);
    } else if (setting is ColorSetting) {
      return ColorHexFieldTrailing(setting: setting, store: store);
    }
    return const SizedBox.shrink();
  }
}

/// One row in the Shortcuts reference list. Description on the
/// left, key-combo chip on the right. Non-interactive — the
/// master toggle above owns the disable state; individual rows
/// are documentation, not controls.
class _ShortcutRow extends StatelessWidget {
  final ShortcutInfo info;
  const _ShortcutRow({required this.info});

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return SettingsCardRow(
      title: info.description,
      leadingIcon: _iconForCategory(info.category),
      trailing: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: palette.rowSurface,
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: palette.outline, width: 1),
        ),
        child: Text(
          info.label,
          style: TextStyle(
            color: palette.textPrimary,
            fontSize: 11,
            fontFamily: 'monospace',
            fontWeight: FontWeight.w500,
            height: 1.1,
          ),
        ),
      ),
    );
  }

  IconData _iconForCategory(String category) {
    switch (category) {
      case 'App':
        return Icons.apps;
      case 'Workspace':
        return Icons.dashboard;
      case 'Terminal':
        return Icons.terminal;
    }
    return Icons.keyboard;
  }
}

class _PathRow extends StatelessWidget {
  final dynamic store;
  final bool isPrimary;
  const _PathRow({required this.store, required this.isPrimary});

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return SettingsCardRow(
      title: isPrimary ? '★ Settings file' : 'Layer',
      subtitle: store.path,
      leadingIcon: Icons.edit_note,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            icon: const Icon(Icons.folder_open, size: 14),
            color: palette.accentBlue,
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 26, height: 26),
            tooltip: 'Reveal',
            onPressed: () => SettingsRuntime.instance.hostActions
                .revealInFileManager(store.path),
          ),
          IconButton(
            icon: const Icon(Icons.copy, size: 14),
            color: palette.accentBlue,
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints.tightFor(width: 26, height: 26),
            tooltip: 'Copy path',
            onPressed: () {
              Clipboard.setData(ClipboardData(text: store.path));
            },
          ),
        ],
      ),
    );
  }
}

class _ActionRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback onTap;
  final bool destructive;
  const _ActionRow({
    required this.icon,
    required this.title,
    this.subtitle,
    required this.onTap,
    this.destructive = false,
  });

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return SettingsCardRow(
      title: title,
      subtitle: subtitle,
      leadingIcon: icon,
      trailing: Icon(
        Icons.chevron_right,
        size: 16,
        color: destructive ? palette.accentPink : palette.textOverlay,
      ),
      onTap: onTap,
    );
  }
}

class _Footer extends StatelessWidget {
  final SettingsRuntime runtime;
  final DateTime? lastWrite;
  final bool pulse;
  const _Footer({
    required this.runtime,
    required this.lastWrite,
    required this.pulse,
  });

  String _ago(DateTime? t) {
    if (t == null) return 'never';
    final dt = DateTime.now().difference(t);
    if (dt.inSeconds < 1) return 'just now';
    if (dt.inSeconds < 60) return '${dt.inSeconds}s ago';
    if (dt.inMinutes < 60) return '${dt.inMinutes}m ago';
    return '${dt.inHours}h ago';
  }

  @override
  Widget build(BuildContext context) {
    final path = (runtime.store as JsonSettingsStore).path;
    final palette = context.palette;
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 18),
      decoration: BoxDecoration(
        color: palette.popupSurface,
        borderRadius: const BorderRadius.only(
          bottomLeft: Radius.circular(12),
          bottomRight: Radius.circular(12),
        ),
        border: Border(top: BorderSide(color: palette.outline, width: 1)),
      ),
      child: Row(
        children: [
          // ── Saved indicator ────────────────────────────────────
          AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: pulse
                  ? palette.accentGreen.withValues(alpha: 0.20)
                  : palette.rowSurface,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                color: pulse ? palette.accentGreen : palette.outline,
                width: 1,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  pulse ? Icons.check_circle : Icons.save_outlined,
                  size: 12,
                  color: pulse ? palette.accentGreen : palette.textMuted,
                ),
                const SizedBox(width: 5),
                Text(
                  pulse ? 'Saved' : 'Last saved: ${_ago(lastWrite)}',
                  style: TextStyle(
                    color: pulse ? palette.accentGreen : palette.textSecondary,
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),

          // ── Write target path (clickable) ──────────────────────
          Icon(Icons.edit_note, size: 14, color: palette.textMuted),
          const SizedBox(width: 4),
          Expanded(
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: () => runtime.hostActions.revealInFileManager(path),
                child: Text(
                  path,
                  style: TextStyle(
                    color: palette.textSecondary,
                    fontSize: 11,
                    fontFamily: 'monospace',
                    decoration: TextDecoration.underline,
                    decorationColor: palette.outline,
                  ),
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ── Show the dialog ────────────────────────────────────────────────

Future<void> showSettingsDialog(
  BuildContext context, {
  List<ShellProfile> shells = const <ShellProfile>[],
}) {
  return showDialog<void>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.5),
    builder: (_) => SettingsDialog(availableShells: shells),
  );
}

// ── OS helpers (used by host actions) ─────────────────────────────

final Logger _osLog = moduleLogger('settings.os');

void revealInExplorer(String path) {
  // `explorer /select,<path>` highlights the file in Explorer.
  if (Platform.isWindows) {
    _startOrLog('explorer', ['/select,', path], action: 'reveal in Explorer');
  } else if (Platform.isMacOS) {
    _startOrLog('open', ['-R', path], action: 'reveal in Finder');
  } else {
    _startOrLog('xdg-open', [
      File(path).parent.path,
    ], action: 'reveal in file manager');
  }
}

void openInTextEditor(String path) {
  if (Platform.isWindows) {
    _startOrLog('notepad.exe', [path], action: 'open in notepad');
  } else if (Platform.isMacOS) {
    _startOrLog('open', ['-e', path], action: 'open in TextEdit');
  } else {
    _startOrLog('xdg-open', [path], action: 'open in default editor');
  }
}

/// Wrap [Process.start] so a launch failure (missing executable,
/// permission denied, path not found) is logged at WARNING instead of
/// silently dropped. The user gets no UI feedback either way — these
/// helpers are best-effort — but the log line is the only signal we'd
/// have when a settings dialog button appears to do nothing.
Future<void> _startOrLog(
  String executable,
  List<String> args, {
  required String action,
}) async {
  try {
    await Process.start(executable, args);
  } catch (e, st) {
    _osLog.log(
      Level.WARNING,
      '$action failed ($executable ${args.join(' ')}): $e',
      e,
      st,
    );
  }
}
