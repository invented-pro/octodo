// Tests for the agent's settings: the catalog's switch, and the Local AI
// panel that shows it (the Settings dialog does not).

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_edge_ai/flutter_edge_ai.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:octodo/src/agent/agent_models.dart';
import 'package:octodo/src/agent/agent_runtime.dart';
import 'package:octodo/src/agent/engine_bundle.dart';
import 'package:octodo/src/agent/engine_installer.dart';
import 'package:octodo/src/agent/model_manager.dart';
import 'package:octodo/src/settings/setting.dart';
import 'package:octodo/src/settings/settings_catalog.dart';
import 'package:octodo/src/settings/settings_runtime.dart';
import 'package:octodo/src/settings/settings_store.dart';
import 'package:octodo/src/theme/app_theme.dart';
import 'package:octodo/src/theme/palettes.dart';
import 'package:octodo/ui/agent/agent_icon_button.dart';
import 'package:octodo/ui/agent/agent_panel.dart';
import 'package:octodo/ui/settings/chrome/settings_row.dart';
import 'package:path/path.dart' as p;

import 'agent_engine_fakes.dart';

/// In-memory [SettingsStore], as the other settings widget tests use.
class _InMemoryStore implements SettingsStore {
  final Map<String, Object?> _values = {};
  final Map<String, StreamController<dynamic>> _controllers = {};
  final StreamController<void> _writesCtrl =
      StreamController<void>.broadcast();
  final StreamController<Object> _loadErrorsCtrl =
      StreamController<Object>.broadcast();

  StreamController<dynamic> _ctrl(String key) => _controllers.putIfAbsent(
    key,
    () => StreamController<dynamic>.broadcast(),
  );

  @override
  T get<T>(Setting<T> key) => _values.containsKey(key.key)
      ? key.codec.fromJson(_values[key.key])
      : key.defaultValue;

  @override
  Future<void> set<T>(Setting<T> key, T value) async {
    _values[key.key] = key.codec.toJson(value);
    _ctrl(key.key).add(_values[key.key]);
    _writesCtrl.add(null);
  }

  @override
  Future<void> reset<T>(Setting<T> key) async {
    _values.remove(key.key);
    _ctrl(key.key).add(key.defaultValue);
    _writesCtrl.add(null);
  }

  @override
  Future<void> resetAll() async {
    _values.clear();
    for (final c in _controllers.values) {
      c.add(null);
    }
    _writesCtrl.add(null);
  }

  @override
  bool isExplicitlySet<T>(Setting<T> key) => _values.containsKey(key.key);

  @override
  Stream<T> watch<T>(Setting<T> key) =>
      _ctrl(key.key).stream.cast<T>().distinct().asBroadcastStream();

  @override
  Stream<void> watchWrites() => _writesCtrl.stream;

  @override
  Stream<Object> watchLoadErrors() => _loadErrorsCtrl.stream;
}

/// The smallest [AgentModelStore] the manager needs to list models.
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
  Future<void> uninstall(String fileName) async {
    installed.remove(fileName);
    if (active == fileName) active = null;
  }
}

const _e2bFile = 'gemma-4-E2B-it.litertlm';
const _e4bFile = 'gemma-4-E4B-it.litertlm';

/// A runtime that notes what the panel asks of its engine and does
/// nothing: for the wiring of the engine row's buttons.
class _SpyRuntime extends AgentRuntime {
  _SpyRuntime({required super.installer, required super.register})
    : super.forTest();

  int downloads = 0;

  @override
  Future<void> downloadEngine() async {
    downloads++;
  }
}

Widget _wrap(Widget child) => MaterialApp(
  theme: buildAppTheme(palette: AppPalettes.byId('catppuccin-mocha')),
  home: Scaffold(body: Center(child: child)),
);

void main() {
  group('SettingsCatalog.agent', () {
    final catalog = SettingsCatalog();

    test('the switch is off by default', () {
      final enabled = catalog.agent.enabled;
      expect(enabled.key, 'agent.enabled');
      expect(enabled.defaultValue, isFalse);
    });

    test('the switch is the section\'s only setting', () {
      expect(catalog.agent.all.toList(), [catalog.agent.enabled]);
    });

    test('its key is in the catalog exactly once', () {
      final keys = catalog.all.map((s) => s.key).toList();
      expect(keys.where((key) => key == 'agent.enabled'), hasLength(1));
      expect(keys.toSet(), hasLength(keys.length));
    });
  });

  group('AgentPanel', () {
    late _InMemoryStore store;
    final catalog = SettingsCatalog();

    setUp(() {
      store = _InMemoryStore();
      SettingsRuntime.instance = SettingsRuntime.create(
        store: store,
        catalog: catalog,
        hostActions: SettingsHostActions(
          revealInFileManager: (_) {},
          openInExternalEditor: (_) {},
          restartApp: () {},
        ),
      );
    });

    tearDown(() => SettingsRuntime.instance = null);

    /// A manager with E2B active and E4B installed too, unless
    /// [e4bInstalled] is false: then E4B is the one model not installed.
    Future<ModelManager> manager({bool e4bInstalled = true}) async {
      final models = ModelManager(
        store: _Store()
          ..installed.addAll([_e2bFile, if (e4bInstalled) _e4bFile])
          ..active = _e2bFile,
      );
      await models.refresh();
      return models;
    }

    /// Puts the panel on a surface large enough for its fixed size.
    Future<void> showPanel(WidgetTester tester, ModelManager models) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        _wrap(AgentPanel(modelsWhenReady: () async => models)),
      );
      await tester.pumpAndSettle();
    }

    /// The card row titled [title].
    Finder rowOf(String title) => find.byWidgetPredicate(
      (w) => w is SettingsCardRow && w.title == title,
    );

    /// What sits at the start of the card row titled [title].
    Finder startOf(String title) =>
        find.descendant(of: rowOf(title), matching: find.byType(Icon)).first;

    /// The icon at the start of the card row titled [title].
    Icon iconAtStartOf(WidgetTester tester, String title) =>
        tester.widget<Icon>(startOf(title));

    /// The switch of the row titled [title].
    Finder switchOf(String title) =>
        find.descendant(of: rowOf(title), matching: find.byType(Switch));

    /// The dialog's Delete button, the one that confirms.
    final confirmDelete = find.widgetWithText(TextButton, 'Delete');

    /// The tint under a row that the pointer is over and a click would
    /// choose: half of the active model's own.
    final hoverColor = AppPalettes.byId('catppuccin-mocha').accentBlue
        .withValues(alpha: 0.10);
    final hoverTint = find.byWidgetPredicate(
      (w) => w is Container && w.color == hoverColor,
    );

    /// How the device has the model installed under [fileName].
    AgentModelState stateOf(ModelManager models, String fileName) =>
        models.statuses.firstWhere((s) => s.model.fileName == fileName).state;

    testWidgets('the agent is switched on here, and off again',
        (tester) async {
      await showPanel(tester, await manager());

      expect(find.text('ON-DEVICE AGENT'), findsOneWidget);
      expect(find.byType(Switch), findsOneWidget);
      expect(store.get(catalog.agent.enabled), isFalse);

      await tester.tap(switchOf('Enable the local AI agent'));
      await tester.pumpAndSettle();
      expect(store.get(catalog.agent.enabled), isTrue);

      await tester.tap(switchOf('Enable the local AI agent'));
      await tester.pumpAndSettle();
      expect(store.get(catalog.agent.enabled), isFalse);
    });

    testWidgets('a change made elsewhere reaches the panel', (tester) async {
      await showPanel(tester, await manager());
      final toggle = switchOf('Enable the local AI agent');

      await store.set(catalog.agent.enabled, true);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(toggle).value, isTrue);

      await store.set(catalog.agent.enabled, false);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(toggle).value, isFalse);
    });

    testWidgets('the models are listed here', (tester) async {
      // E4B is left out, so that one row is of a model not installed.
      final models = await manager(e4bInstalled: false);
      await showPanel(tester, models);

      expect(find.textContaining('Gemma 4 E2B'), findsWidgets);
      expect(find.textContaining('Gemma 4 E4B'), findsWidgets);

      // A model that is not installed is installed from its row's end.
      // Its row cannot be chosen: installing makes it the active model.
      expect(find.byIcon(Icons.download_outlined), findsNWidgets(1));
      final missing = models.statuses.singleWhere(
        (s) => s.state == AgentModelState.missing,
      );
      expect(missing.model.displayName, 'Gemma 4 E4B');
      expect(
        tester.widget<SettingsCardRow>(rowOf(missing.model.displayName)).onTap,
        isNull,
      );
      expect(
        iconAtStartOf(tester, missing.model.displayName).icon,
        Icons.memory_outlined,
      );

      // Nor is it under the pointer: no tint on that row.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(5, 5));
      await tester.pump();
      await mouse.moveTo(tester.getCenter(rowOf(missing.model.displayName)));
      await tester.pump();
      expect(hoverTint, findsNothing);
      await mouse.removePointer();
    });

    testWidgets('a model is chosen at the start of its row', (tester) async {
      final models = await manager();
      await showPanel(tester, models);
      const e2b = 'Gemma 4 E2B (default)';
      const e4b = 'Gemma 4 E4B';

      // Every installed model has a radio button at the start of its
      // row: filled for the active model, empty for one to choose. No
      // button at the end of a row offers the choice.
      expect(iconAtStartOf(tester, e2b).icon, Icons.radio_button_checked);
      expect(iconAtStartOf(tester, e4b).icon, Icons.radio_button_unchecked);
      expect(find.byTooltip(RegExp('^Activate ')), findsNothing);

      // Clicking the radio button chooses the model.
      await tester.tap(startOf(e4b));
      await tester.pumpAndSettle();
      expect(models.activeModel?.fileName, _e4bFile);
      expect(iconAtStartOf(tester, e4b).icon, Icons.radio_button_checked);
      expect(iconAtStartOf(tester, e2b).icon, Icons.radio_button_unchecked);

      // So does clicking the row anywhere before its last button.
      await tester.tap(
        find.descendant(of: rowOf(e2b), matching: find.text(e2b)),
      );
      await tester.pumpAndSettle();
      expect(models.activeModel?.fileName, _e2bFile);

      // The active model is chosen already: its row is not clickable.
      expect(tester.widget<SettingsCardRow>(rowOf(e2b)).onTap, isNull);
      expect(tester.widget<SettingsCardRow>(rowOf(e4b)).onTap, isNotNull);
    });

    testWidgets("the active model's row is tinted, and only that one", (
      tester,
    ) async {
      final models = await manager();
      await showPanel(tester, models);
      const e2b = 'Gemma 4 E2B (default)';
      const e4b = 'Gemma 4 E4B';

      // The tint is the one the Settings dialog puts under the sidebar
      // entry it is on.
      final palette = AppPalettes.byId('catppuccin-mocha');
      final tint = find.byWidgetPredicate(
        (w) =>
            w is Container &&
            w.color == palette.accentBlue.withValues(alpha: 0.20),
      );
      Finder isTinted(String title) =>
          find.descendant(of: tint, matching: rowOf(title));
      expect(tint, findsOneWidget);
      expect(isTinted(e2b), findsOneWidget);
      expect(isTinted(e4b), findsNothing);

      // It follows the choice.
      await tester.tap(startOf(e4b));
      await tester.pumpAndSettle();
      expect(tint, findsOneWidget);
      expect(isTinted(e4b), findsOneWidget);
      expect(isTinted(e2b), findsNothing);
    });

    testWidgets('deleting sits alone at the end of a row', (tester) async {
      final models = await manager();
      await showPanel(tester, models);
      const e4b = 'Gemma 4 E4B';

      // Deleting is the only button at the end of an installed model's
      // row, and the choice is at the other end of it.
      final end = find.descendant(
        of: rowOf(e4b),
        matching: find.byType(AgentIconButton),
      );
      expect(end, findsOneWidget);
      expect(tester.widget<AgentIconButton>(end).tooltip, 'Delete $e4b');
      expect(
        tester.getCenter(startOf(e4b)).dx,
        lessThan(tester.getCenter(end).dx),
      );

      // It asks first, then deletes the model without choosing it on
      // the way: the output says what ran.
      await tester.tap(end);
      await tester.pumpAndSettle();
      expect(find.text('Delete model?'), findsOneWidget);
      await tester.tap(confirmDelete);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Removing Gemma 4 E4B: done'),
        findsOneWidget,
      );
      expect(find.textContaining('Activating'), findsNothing);
      expect(models.activeModel?.fileName, _e2bFile);
      expect(stateOf(models, _e4bFile), AgentModelState.missing);
      expect(find.byTooltip('Install $e4b'), findsOneWidget);
    });

    testWidgets('deleting asks first', (tester) async {
      final models = await manager();
      await showPanel(tester, models);
      const e4b = 'Gemma 4 E4B';
      final delete = find.byTooltip('Delete $e4b');
      final cancel = find.widgetWithText(TextButton, 'Cancel');

      // The dialog names the model and what getting it back takes.
      await tester.tap(delete);
      await tester.pumpAndSettle();
      expect(find.text('Delete model?'), findsOneWidget);
      expect(
        find.text(
          "Delete 'Gemma 4 E4B'? Getting it back may mean "
          'downloading it again.',
        ),
        findsOneWidget,
      );
      // Cancel has the keyboard, so Enter keeps the model.
      expect(tester.widget<TextButton>(cancel).autofocus, isTrue);

      // Cancel keeps it, and so does Esc.
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      expect(find.text('Delete model?'), findsNothing);

      await tester.tap(delete);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Delete model?'), findsNothing);

      expect(stateOf(models, _e4bFile), AgentModelState.installed);
      expect(find.textContaining('Removing'), findsNothing);
    });

    testWidgets('deleting the active model says what that costs', (
      tester,
    ) async {
      await showPanel(tester, await manager());
      final cancel = find.widgetWithText(TextButton, 'Cancel');

      // Another model: only what getting it back takes.
      await tester.tap(find.byTooltip('Delete Gemma 4 E4B'));
      await tester.pumpAndSettle();
      expect(find.textContaining('no model will be active'), findsNothing);
      await tester.tap(cancel);
      await tester.pumpAndSettle();

      // The active one: that none will be active afterwards.
      await tester.tap(find.byTooltip('Delete Gemma 4 E2B'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining(
          'It is the active model, so no model will be active afterwards.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('a row a click would choose is tinted under the pointer', (
      tester,
    ) async {
      final models = await manager();
      await showPanel(tester, models);
      const e2b = 'Gemma 4 E2B (default)';
      const e4b = 'Gemma 4 E4B';
      Finder isHovered(String title) =>
          find.descendant(of: hoverTint, matching: rowOf(title));

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(5, 5));
      await tester.pump();
      expect(hoverTint, findsNothing);

      // Over a row a click would choose.
      await mouse.moveTo(tester.getCenter(rowOf(e4b)));
      await tester.pump();
      expect(isHovered(e4b), findsOneWidget);
      expect(isHovered(e2b), findsNothing);

      // Over the active model's row, which has its own tint.
      await mouse.moveTo(tester.getCenter(rowOf(e2b)));
      await tester.pump();
      expect(hoverTint, findsNothing);

      // Back over a row, then off them all.
      await mouse.moveTo(tester.getCenter(rowOf(e4b)));
      await tester.pump();
      expect(isHovered(e4b), findsOneWidget);
      await mouse.moveTo(const Offset(5, 5));
      await tester.pump();
      expect(hoverTint, findsNothing);
      await mouse.removePointer();
    });
  });

  group('the engine row', () {
    late _InMemoryStore store;
    late Directory root;

    /// An archive that does not compress, so its size is something to
    /// show: 4 MB. Built once: no test changes it.
    late final Uint8List bytes = engineArchive({
      'LiteRtLm.dll': noisyBytes(4000000, 1),
    });

    /// The archive's length as the models' sizes are written: `4 MB`.
    late final String size = formatAgentModelSize(bytes.length);

    late EngineBundle bundle;
    late FakeFetcher fetcher;
    late EngineInstaller installer;
    late _Store modelStore;

    final site = kAgentEngineSites.last;

    setUp(() {
      store = _InMemoryStore();
      SettingsRuntime.instance = SettingsRuntime.create(
        store: store,
        catalog: SettingsCatalog(),
        hostActions: SettingsHostActions(
          revealInFileManager: (_) {},
          openInExternalEditor: (_) {},
          restartApp: () {},
        ),
      );
      root = Directory.systemTemp.createTempSync('octodo_agent_panel_test');
      fetcher = FakeFetcher();
      bundle = EngineBundle(
        releaseTag: 'native-v-test',
        platform: 'windows_x86_64',
        archiveBytes: bytes.length,
        sha256: sha256.convert(bytes).toString(),
        mainLibrary: 'LiteRtLm.dll',
      );
      installer = EngineInstaller(
        directory: Directory(p.join(root.path, 'engine', 'native-v-test')),
        bundle: bundle,
        fetcher: fetcher,
        sites: [site],
      );
      modelStore = _Store();
    });

    tearDown(() {
      SettingsRuntime.instance = null;
      root.deleteSync(recursive: true);
    });

    /// A runtime whose engine is this test's to download.
    AgentRuntime runtime() => AgentRuntime.forTest(
      installer: installer,
      register: (_) async => ModelManager(store: modelStore),
    );

    /// Has the one site serve the pinned archive.
    void serve() => fetcher.serving[FakeFetcher.key(site, bundle)] = bytes;

    /// Shows the panel over a runtime whose engine is this test's to
    /// download ([of], or one made for the test), and hands it back.
    Future<AgentRuntime> showEnginePanel(
      WidgetTester tester, {
      AgentRuntime? of,
    }) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final rt = of ?? runtime();
      await tester.pumpWidget(
        _wrap(
          AgentPanel(
            modelsWhenReady: () => rt.modelsWhenReady,
            runtime: rt,
          ),
        ),
      );
      await tester.pumpAndSettle();
      return rt;
    }

    /// Waits, by real time, until [done]; the download changes real
    /// files, which the test's clock does not move.
    Future<void> until(FutureOr<bool> Function() done) async {
      for (var i = 0; i < 1000; i++) {
        if (await done()) return;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    Finder engineRow() => find.byWidgetPredicate(
      (w) =>
          w is SettingsCardRow &&
          w.title == 'flutter_edge_ai with the LiteRT-LM engine',
    );

    String engineSubtitle(WidgetTester tester) =>
        tester.widget<SettingsCardRow>(engineRow()).subtitle!;

    testWidgets('offers the engine when it is not on the machine',
        (tester) async {
      await showEnginePanel(tester);

      expect(
        engineSubtitle(tester),
        'Not on this machine yet. A $size download, made when the agent '
        'is switched on.',
      );
      expect(find.byTooltip('Download the engine ($size)'), findsOneWidget);
      // The models need the engine: none are listed yet.
      expect(find.text('MODELS'), findsNothing);
    });

    testWidgets('the download button asks the runtime for the engine',
        (tester) async {
      final spy = _SpyRuntime(
        installer: installer,
        register: (_) async => ModelManager(store: modelStore),
      );
      await showEnginePanel(tester, of: spy);

      await tester.tap(find.byTooltip('Download the engine ($size)'));
      await tester.pump();

      expect(spy.downloads, 1);
    });

    testWidgets(
        'a download puts the engine on the machine, and the models follow',
        (tester) async {
      serve();
      final rt = await showEnginePanel(tester);

      // The download changes real files, so it runs on real time. A
      // button's press would keep it on the test's clock.
      await tester.runAsync(rt.downloadEngine);
      await tester.pumpAndSettle();

      expect(installer.isInstalled, isTrue);
      expect(find.text('MODELS'), findsOneWidget);
      expect(engineSubtitle(tester), startsWith('Registered.'));
      expect(find.byTooltip('Download the engine ($size)'), findsNothing);
    });

    testWidgets('shows the download, and its button stops it',
        (tester) async {
      fetcher.gate = Completer<void>();
      serve();
      final rt = await showEnginePanel(tester);

      await tester.runAsync(() async {
        // Half way in, where the fetcher waits.
        unawaited(rt.downloadEngine());
        await until(() async => (rt.engineProgress ?? 0) >= 0.5);
      });
      await tester.pumpAndSettle();
      expect(engineSubtitle(tester), 'Downloading… 50 %');
      final stop = find.byTooltip('Cancel the download of the engine');
      expect(stop, findsOneWidget);

      // The press is plain code; the download then ends on real time.
      await tester.tap(stop);
      await tester.runAsync(() async {
        fetcher.gate!.complete();
        await until(() async => rt.engineState == AgentEngineState.missing);
      });
      await tester.pumpAndSettle();

      expect(installer.isInstalled, isFalse);
      expect(engineSubtitle(tester), contains('Not on this machine yet'));
    });

    testWidgets('a failed download says why, and offers to try again',
        (tester) async {
      // Nothing is served: every site fails.
      final rt = await showEnginePanel(tester);

      await tester.runAsync(rt.downloadEngine);
      await tester.pumpAndSettle();

      expect(rt.engineState, AgentEngineState.failed);
      expect(engineSubtitle(tester), startsWith('The engine could not be'));
      expect(engineSubtitle(tester), contains('HTTP 404'));
      expect(
        find.byTooltip('Try the engine again ($size)'),
        findsOneWidget,
      );
    });
  });
}
