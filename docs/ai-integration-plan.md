# Local AI integration plan (Octodo × flutter_edge_ai)

Status: approved 2026-11-24. Phases 0 and 1 are built on branch `ai`.
Phase 0's checks 1 to 3 pass on Windows (`docs/ai-feasibility.md`);
the macOS and Linux runs are still outstanding (section 3.5).

The decisions are recorded in section 2. Upstream facts below were
checked against the flutter_edge_ai documentation on 2026-11-24
(sources at the end); upstream releases often, so re-check them before
relying on a version or a model status.

## 1. Goal

Bring a local, on-device AI agent into Octodo. The user asks a
question in a palette inside the terminal window. The model reads the
focused pane, runs the command it proposes, and answers inline. A
command runs at once; its row shows it while it runs.

Everything runs on the user's machine through
[flutter_edge_ai](https://flutteredge.ai). No request leaves the
machine.

The work is split into phases. Phase 0 installs the framework and the
models and proves they work. Phase 1 builds the UI. Later phases
follow the original design document.

## 2. Decisions

### 2.1 Engine: LiteRT-LM

Octodo ships Windows x64, macOS arm64, Linux x64 and Linux arm64, and
the agent needs function calling (structured tool calls) on every one
of them. `flutter_edge_ai_litertlm` is the only engine in the
framework that satisfies both.

| Engine | Octodo's targets | Function calling |
|---|---|---|
| LiteRT-LM (`flutter_edge_ai_litertlm`) | all four | native tool-call tokens (Gemma 4); prompt-based on other models |
| llama.cpp (`flutter_edge_ai_llama`) | desktop | depends on each model file's chat template |
| ONNX Runtime (`flutter_edge_ai_onnx`) | no Linux arm64 build | not supported |
| Built-in AI (OS models) | hardware-gated, none on Linux | prompt-based only |
| MediaPipe | no desktop engine | n/a |

One engine per binary. Upstream lets the LiteRT-LM and llama.cpp
native libraries load in one app but states that "running both
engines' models in one app is not qualified". Octodo ships LiteRT-LM
only; llama.cpp would replace it, never run next to it.

### 2.2 Models

Two models are offered in the picker, both on the `.litertlm` engine
and both installable without a Hugging Face token.

| Model | Download | Upstream desktop status | Tool calls |
|---|---|---|---|
| Gemma 4 E2B (default) | 2.59 GB | verified on macOS, Windows x64, Linux x64 | native tool-call tokens |
| Gemma 4 E4B | 3.66 GB | GPU documented, CPU never run | native tool-call tokens |

On Linux arm64 only Gemma 4 E2B has any record (documented, GPU and
CPU); E4B has never been run there.

E2B is the default because it is the only model with recorded runs on
all three desktop platforms and the only one verified on CPU.

Left out of v1:

- **Qwen3 0.6B** (345 MB): offered until 2026-12-06, and out since as
  too weak. The Phase 0 run on Windows had already found it the least
  steady of the five: it gave one value as another in a copy check
  and, on the CPU, called `git stash` a feature of GitHub
  (`docs/ai-feasibility.md`, section 5).
- **Phi-4 Mini Instruct** (3.91 GB) and **Qwen 2.5 1.5B Instruct**
  (1.60 GB): in the plan until 2026-12-06, and obsolete since. The
  Phase 0 run on Windows had also shown Phi-4 Mini altering figures in
  every copy check, and Qwen 2.5 1.5B opening with a context of 1024
  tokens (`docs/ai-feasibility.md`, section 5).
- **DeepSeek R1 Distill Qwen 1.5B** (1.83 GB): function calling, but
  never run on any desktop platform upstream.
- **Gemma 3n E4B** (4.92 GB): gated, so it needs a token and license
  acceptance, and Gemma 4 E4B is smaller.
- **FunctionGemma 270M**: loses its conversation history after every
  reply, so it cannot hold one timeline.
- Everything else in the registry: no function calling.

The picker list is generated from the framework's catalog and
filtered to these two.

### 2.3 Package versions

| Package | Version | Why |
|---|---|---|
| `flutter_edge_ai` | 2.7.2 | core: models, chat, function calling |
| `flutter_edge_ai_litertlm` | 1.21.2 | the engine |

Both packages need Flutter 3.44 or later; Octodo builds with 3.47.9.

Adding the core package brings five plugins that Octodo did not have:
`path_provider`, `shared_preferences`, `background_downloader`,
`connectivity_plus` and `large_file_handler`. Native code the build
gains on each platform:

- **Windows:** the framework's own plugin, `connectivity_plus`, and
  `jni` — a Java bridge that `path_provider` and `shared_preferences`
  pull in through their Android implementations; it is built whenever
  the build machine has a JDK. Besides these, the engine's 23 DLLs,
  which a Windows release package leaves out (section 2.5).
- **macOS:** the framework's own plugin, `connectivity_plus`,
  `large_file_handler`, `shared_preferences_foundation` and
  `path_provider_foundation`.
- **Linux:** the framework's own plugin and `jni`.

The rest of the new packages are Dart only.

### 2.4 Review decisions

| # | Topic | Decision |
|---|---|---|
| 1 | Inline replies | A Flutter area under the pane, not text written into the terminal buffer. |
| 2 | Agent package | No `flutter_edge_ai_agent`. The session is built on the core package's function calling. |
| 3 | `Ctrl+Shift+Space` | Unchanged. It stays the "Vi mode (reserved — coming soon)" placeholder. The AI palette opens with `Ctrl+Shift+I`. |
| 4 | macOS minimum | Raised from 12.0 to 14.0, as the engine package requires. |
| 5 | Updater on macOS 12 / 13 | Breakage accepted. The updater is not changed. |

Why:

1. **Replies as an area of their own.** The design document wanted
   replies inside the buffer history. The buffer mirrors the shell's own
   output, so injected rows would desynchronise the shell's cursor and
   its next redraw would garble the reply. A Flutter area keeps
   shell copy-paste clean. It is laid out under the terminals rather
   than floated over them, so it covers no output either (section 4.6).
   Acceptance criterion 4 therefore reads "never leaves the terminal
   window" instead of "never leaves the terminal buffer".
2. **No agent package.** `flutter_edge_ai_agent` depends on a webview
   plugin, a notifications plugin and a calendar plugin, and is built
   around SKILL.md skills. The core package's function calling covers
   what Octodo needs.
3. **Palette key.** `Ctrl+Shift+I` (`Cmd+Shift+I` on macOS) is bound
   only while the agent is enabled, so nothing changes for users who
   leave it off. No Octodo shortcut layer and no terminal-engine
   default uses it. One side effect is known: today `Ctrl+Shift+I`
   reaches programs in the terminal as their own key
   (`docs/kitty-protocol-compliance.md`); with the agent on, Octodo
   keeps it. `Ctrl+I` alone is not affected.
4. **macOS 14.0.** LiteRT-LM's companion libraries are built for macOS
   14. Users on macOS 12 and 13 can no longer run new builds.
5. **Updater.** Octodo's updater picks a build by platform only and
   has no macOS-version check. A macOS 12 or 13 user who takes the
   update gets an app that macOS refuses to start, and installed
   versions cannot be fixed remotely. This breakage is accepted; the
   updater is not changed.

### 2.5 Storage and the engine's libraries

Decided 2026-12-06, after the Phase 0 run on Windows
(`docs/ai-feasibility.md`, section 4.5): the engine's 23 libraries are
255 MB on disk against an app of 36 MB, and the feature is off by
default.

- **One folder.** Everything the agent downloads is kept in
  `~/.config/Octodo/ai/`, beside the settings file and the logs:
  `models/` holds the models and `engine/` the engine's libraries. The
  framework is given a storage service of Octodo's
  (`AgentFileSystemService`), so it stores models there rather than in
  a folder of its own. Models that an earlier build of Octodo left in
  the framework's folder are moved into Octodo's once.
- **The engine is downloaded on first use** where the package would
  otherwise carry it. A build made with
  `--dart-define=OCTODO_AI_ENGINE_DOWNLOAD=true` expects the libraries
  in `ai/engine/<platform>/<release>/`, and
  `tool/strip_ai_engine.dart` takes them out of the build's output. The
  app downloads the archive the first time the agent is enabled on a
  machine, or from the engine's row in the Local AI panel, and says how
  far it has got. The archive is the one the engine package's build
  hook pins, checked against the same SHA-256
  (`lib/src/agent/engine_bundle.dart`; a test reads the hook's own
  source, so the two cannot drift apart unnoticed).
- **Octodo's own host serves the archive first**, and the framework's
  release on GitHub is the fallback, since GitHub is slow to reach on
  some networks.
- **Windows only, for now.** There the engine's packages open their
  libraries by name alone, and one call puts Octodo's folder on the
  path Windows searches for those (`engine_library_path.dart`), before
  the engine is registered. Linux could do the same once a Linux build
  proves the step. macOS cannot: a notarized app's Hardened Runtime
  refuses libraries that were signed neither by Apple nor by the same
  team, and a downloaded library is neither. Every macOS build carries
  the libraries, as every build did before.

## 3. Phase 0: install the framework and models locally

### 3.1 Dependencies

Add the two pinned packages to `pubspec.yaml`.

### 3.2 Platform setup

The build downloads the engine's native libraries from a GitHub
release, verifies their SHA-256 and bundles them with the app through
Native Assets.

- **Windows:** no project change. The engine ships its own DLLs and
  needs no VC++ redistributable. The MSIX config already declares
  `internetClient`, which covers model downloads.
- **macOS:**
  - `macos/Runner.xcodeproj/project.pbxproj`:
    `MACOSX_DEPLOYMENT_TARGET` is 14.0 in the three configurations.
  - `macos/Podfile`: `platform :osx` is `'14.0'`, and the
    `post_install` clamp that raises pods to the platform follows.
  - Octodo uses Swift Package Manager, and upstream says no Podfile
    block is needed in that case: the package brings the two companion
    libraries itself.
  - Upstream lists entitlements for sandboxed apps, and one more for
    apps with Swift Package Manager off. Octodo has the sandbox off, so
    no entitlement change is expected.
- **Linux:**
  - The CI runners use Ubuntu 22.04, which meets the engine's
    requirement (glibc 2.34 or later, libstdc++ 6.0.30 or later).
  - Upstream's install list includes `lld`; the workflow does not
    install it. A Linux build shows whether it is needed.
  - The workflow copies the whole build output into the AppImage
    (`.github/workflows/release.yml`), so the engine's libraries
    should come along with no packaging change.

### 3.3 Startup

The engine is registered in `main()` after settings load. No model is
loaded at startup, so nothing changes for users who never enable the
agent. In a build that downloads the engine's libraries (section 2.5),
nothing is registered until they are on the machine: the shell has them
downloaded when the agent is on, and until then the dock says why a
question cannot be asked. Registration passes `maxDownloadRetries: 3`
instead of the framework's default 10: a download is tried on the
catalog's site and then on its mirror, and on a network that cannot
reach huggingface.co at all the extra attempts only delay the mirror.

### 3.4 Model manager

`lib/src/agent/model_manager.dart` wraps the framework's catalog:

- installs from the catalog; each build is pinned to a commit and
  size-checked after download;
- install, query, delete, and install from a file for offline
  machines;
- model files live in `~/.config/Octodo/ai/models/` (section 2.5), so
  they survive app updates.

In Phase 0 the manager is reachable only from the drawer's "Local AI"
panel, a standalone dialog. Since Phase 1 it is also where everything
else about the agent is decided: the switch that enables it, the models
and the developer page.

### 3.5 Proof that it works

Windows first, then a macOS build and a Linux build.

1. The app builds and starts, terminals still spawn shells next to the
   new native code, and all new plugin code builds.
2. E2B downloads, loads and streams an answer, and is still installed
   after a restart.
3. A tool call succeeds on each of the picker's models, using a
   throwaway in-memory tool that never touches the terminal.
4. On a machine without GPU acceleration the engine falls back to CPU.
   The fallback is automatic.
5. The focused pane's screen text goes into a prompt and comes back as
   a correct summary. Nothing is written to a terminal in Phase 0.
6. Measurements go into `docs/ai-feasibility.md`: download time, first
   load (upstream says 2–10 s), tokens per second, memory, package
   size increase.

Exit: checks 1–3 pass on Windows, macOS and Linux and load E2B, and
the feasibility document is committed. If E2B does not load on a
platform, Phase 0 stops there and the result is reported before any UI
work.

The Windows run of 2026-12-06 is recorded in `docs/ai-feasibility.md`.

## 4. Phase 1: the UI

Everything is scoped to a workspace. The app shell gives each workspace
its own session and its own dock (`lib/ui/agent/agent_dock.dart`),
laid out under the workspace's terminals, so each workspace keeps its
own conversation and its own open or closed state.

### 4.1 Palette key

`Ctrl+Shift+I` (`Cmd+Shift+I` on macOS), "I" for inline reply.

- Bound in `AppShellBindings` only while the agent is enabled.
- Every pane's tab bar shows a Local AI button, next to new tab / split
  / maximize, that does what the key does. It is there only while the
  agent is enabled, and lit while the workspace's dock is open.
- Listed in Settings → Shortcuts (`allShortcuts` in
  `lib/src/shortcuts/app_shortcuts.dart`), in the README shortcut table
  and in `test/app_shortcuts_test.dart`.
- `Ctrl+Shift+Space` is not touched.

### 4.2 UI

- **Dock:** a strip under the terminals of the workspace, part of its
  layout. Opening it moves the terminals up and they get a smaller
  area; nothing on screen is covered. It holds the palette, the reply
  area and, on first use, the model list, and it has a tone of its own:
  the theme's green over its surfaces and for its text.
- **Divider:** the line between the terminals and the dock. Drag it to
  move the boundary, as with a split between panes; a double-click puts
  it back. The dock stops at the terminals' 160 px and never outgrows
  the workspace: what does not fit under the divider scrolls (the model
  list of a first run can be taller than a short workspace). The reply
  area stops short of the dock's height by what the divider, the gaps
  and the palette bar need, so the palette stays in view.
- **Command palette:** a single-line input at the bottom of the dock.
  - `Enter` sends.
  - `Esc` closes the dock and returns focus to the terminal.
  - `Tab` attaches the selection or the last N lines of the focused
    pane as context.
  - Keys go to the input, never to the shell.
  - On first use with no model, it shows the models with size and
    status, then download progress.
- **Reply area:** above the palette, in the terminal's font, upright and
  in the dock's green. It is selectable: letting go of a selection
  copies it, as in a terminal, by the same "Copy on select" setting
  (`terminal.copyOnSelect`), and `Ctrl+C` copies too.
  `Ctrl+Shift+A` copies the active workspace's last reply. It stays
  until `Esc` or the next question. It is a quarter of the workspace
  (between 88 and 320 px) until the divider is dragged, and keeps its
  height while a reply streams in, so the terminals never shift as
  tokens arrive. Its least height leaves room for a line of reply and
  the command row.
- **Command row:** `▸ $ cargo test`, at the bottom of the reply area, so
  a proposed command moves nothing. The command runs at once; `Esc` ends
  the turn, not the command. Single-line commands only.
- **Busy indicator:** animated dots while the model loads or works, and
  only then.
- **Buttons:** icons, never words. Each has a tooltip that says what it
  does. In the dock: send, stop, attach the pane (a paperclip for its
  screen, quotation marks for its selection), install and use a model.
  In the panel: install, delete, cancel a download, the three probes,
  install from a file, copy the reports and clear the output.
- **Model rows:** a radio button sits at the start of each row of the
  panel's MODELS card: filled for the active model, empty for one that
  is installed and can be chosen. Clicking the row chooses the model,
  and the row is tinted under the pointer while a click would. The
  active model's row is tinted, as the Settings dialog tints the
  sidebar entry it is on. Deleting is the one button at the row's end,
  and it asks first.
- **Local AI panel:** everything about the agent is decided here and the
  Settings dialog has no Agent section. At the top sit the switch that
  enables the agent (off by default) and the engine's row, which says
  where its libraries are and downloads them when the build leaves them
  out (section 2.5). Installing, activating, deleting and installing
  from a file are here too. Switching the agent off closes every
  workspace's conversation and removes the shortcut and the tab bars'
  button.

### 4.3 Session and tools

Code lives in `lib/src/agent/` and stays UI-free, as `CONTRIBUTING.md`
requires.

- **`AgentSession`:** one per workspace, holding one conversation with
  the full history over that workspace's focused pane. The shell makes
  it when the dock is first opened there; it goes when the workspace
  closes or the agent is switched off. It holds no model until the first
  question and runs on the core package's
  `generateChatResponseWithTools`. The chats of all workspaces sit on
  the one model the runtime keeps, and the engine answers them one at a
  time. The tool callback is asynchronous.
- **`TerminalBridge`:** pure Dart. It reuses what the Feishu remote
  control already uses in `lib/main.dart`: screen lines, PTY write, the
  full-screen flag, the output tap and the exit code from the existing
  command-completion signal.
- **Tools:**
  - `read_terminal_buffer` reads the pane and writes nothing.
  - `run_command` runs the moment the model proposes it, and is refused
    while a full-screen program is running.
  - `focus_pane` moves the focus at once.

### 4.4 Tests

- session lifecycle with a fake backend;
- a command runs at once, and `Esc` during it ends the turn;
- screen text identical before and after a question;
- palette key routing;
- the palette key is bound only when the agent is enabled;
- the Local AI panel: the switch, choosing a model by clicking its row,
  the tint on the active model's row and under the pointer, and
  deleting: only after the dialog asks, never by choosing a row;
- the dock: its keys, the space it takes, how the divider resizes it,
  how its reply reads, and that letting go of a selection copies it;
- sessions of two workspaces: separate histories, each on its own panes;
- model manager with a fake backend;
- the engine's download (section 2.5): the archive fetched from the
  sites in order and kept only when it matches the pin, what a failure
  and a cancellation leave behind, the runtime's states, the panel's
  engine row, and the build script that takes the libraries out;
- the pin against the engine package's own source;
- where everything is kept, and the one-time move of models out of the
  framework's folder.

### 4.5 Acceptance

The user asks, the proposed command runs, and the result is read inline,
all inside the terminal window with the keyboard. The user can drag the
line between the terminals and the agent's panel. With the agent off, the
app behaves exactly as before.

### 4.6 Phase 1 as built

Decisions taken while building Phase 1:

- **A proposed command runs at once.** The plan had every command
  rehearsed; in use that was a prompt on every command. The row now
  shows the command while it runs, and Esc there ends the turn; it
  cannot take the command back. Only one line runs, never over a
  full-screen program, and the model is told to propose a command only
  when it was asked for.
- **Tab toggles the attachment** rather than sending: a button in the
  palette shows whether the next question carries the pane, a paperclip
  for its screen and quotation marks for its selection. `Enter` sends.
- **Context size:** the selection when there is one, otherwise the last
  80 visible rows without the blank ones at the end. The working
  directory goes in with every question.
- **Command end:** `run_command` returns when the pane's shell reports
  OSC 133 `D`, with the exit code and duration; after 120 s without a
  report it returns "still running" and the model reads the screen.
- **History:** kept for the life of its workspace; `/new` starts another
  conversation. When the context is full the session says so and asks
  for `/new` instead of trimming.
- **Keys are read on the field's own focus node** (`FocusNode.onKeyEvent`):
  a focused `TextField` consumes Enter on every platform and Esc and Tab
  on macOS, so an ancestor handler would not see them.

Changes made after the first build of Phase 1, in use:

- **Scoped to the workspace.** The first build had one conversation and
  one palette for the whole app. Now each workspace has its own session
  and dock, made when the dock is first opened there. A conversation's
  tools act on its own workspace's focused pane, so a command proposed
  after the user switched away goes to the terminal the question was
  about. Each conversation holds its own context in the engine; upstream
  measures about 37 MiB per idle session beyond the second for Gemma 4
  E2B at a 4096 context, and answers one session at a time.
- **Docked, not overlaid.** The palette used to float over the bottom
  rows of the terminal. It is now laid out under the terminals, which
  move up by its height. The reply area is always there once the dock
  opens and keeps its height while a reply streams in, so the terminals
  never shift as tokens arrive; the command row sits inside it, so a
  proposed command moves nothing either.
- **The line between the terminals and the dock can be dragged**, as a
  split between panes is: the terminals keep at least 160 px and the
  reply area a line and its command row, and a double-click puts the
  boundary back. The height is remembered for as long as the workspace's
  dock lives; it is not persisted. The dock caps its own height, since
  a non-flex child of the workspace's column is measured with unbounded
  height and could otherwise outgrow the workspace; what does not fit
  under the divider scrolls.
- **The pane is asked nothing while the dock builds.** The attachment
  button's icon comes from whether the focused pane has a selection,
  which the terminal answers by looking through its element tree. The
  dock is built inside a `LayoutBuilder` of the app shell, and Flutter
  does not allow that walk during a build, so the button reads the pane
  when `Tab` attaches it and keeps that icon. The question itself
  reads the pane again when it is sent.
- **The dock has a tone of its own**: the theme's green (`accentGreen`),
  laid over its surfaces and used for the reply text, the icon, the
  cursor and the focus border. The reply was italic and dimmed with a
  cyan rule, then the theme's blue; green sets the agent's area apart
  from the terminals and from the rest of the chrome.
- **Everything about the agent is in the Local AI panel.** Settings has
  no Agent section. The one switch is a stored setting (`agent.enabled`)
  that the panel shows. The model is the engine's own record of the
  active one, so there is no `agent.model` setting to keep in step.
- **A Local AI button sits on every pane's tab bar**, beside new tab /
  split / maximize. It does what `Ctrl+Shift+I` does and is lit while
  the workspace's dock is open.
- **The keyboard goes back to where it was.** Leaving a workspace, or
  the app losing focus, notes whether its dock had the keyboard; coming
  back hands it to the dock again, or to the focused pane otherwise.
- **The busy dots tick only while the agent works.** The ticker used to
  run from the moment the palette existed, which kept the app redrawing
  every frame.
- **"Ask before running a command" is gone.** It existed for one build,
  to bring the rehearsal back; with auto-run settled, the second switch
  and its waiting row were removed. A settings file that still has
  `agent.confirmCommands` can drop it.
- **Letting go of a selection in the reply copies it.** A terminal
  copies what was selected as soon as the mouse is let go (Copy on
  select, on by default); the reply did not, so selecting there and
  pasting elsewhere gave whatever was copied before. The reply follows
  the same switch, which the shell hands the dock. Only a selection the
  press itself made or changed is copied: a click on text that is
  already selected copies nothing, and neither does a selection made in
  a reply that has since been replaced. `Ctrl+C` copies as before.
- **The buttons are icons**, in the dock and in the panel, and each
  says what it does in a tooltip. They were text buttons, which took
  more room than the thing they did. The attachment button is a
  paperclip for the pane's screen and quotation marks for its
  selection.
- **A model is chosen at the start of its row.** Activating and
  deleting were two icon buttons side by side at the row's end, one
  slip of the pointer apart, and deleting takes away a file that can be
  gigabytes from a download. The choice is now the radio button at the
  row's start, and the row itself can be clicked; deleting is the one
  button at the row's end. The active model's row is tinted, so it is
  plain which one a click is not needed for, and a row that a click
  would choose is tinted half as much under the pointer.
- **Deleting a model asks first**, in the app's usual confirm dialog,
  with Cancel holding the keyboard. The buttons being far apart was not
  enough: a stray click on the one button left at the row's end still
  took away a model that may be gigabytes from a download. For the
  active model the dialog also says that no model is active afterwards,
  which the engine does when it uninstalls the active one.
- **The switch's help is two sentences.** It ended with "Off, the app
  behaves exactly as before", which the switch being off already says.
- **Everything the agent downloads is in one folder of Octodo's**,
  `~/.config/Octodo/ai/`: models and engine alike (section 2.5). They
  were in folders of the framework's own.
- **A Windows release package does not carry the engine.** The build is
  made with `OCTODO_AI_ENGINE_DOWNLOAD=true`, and
  `tool/strip_ai_engine.dart` takes the libraries out of its output,
  which goes from 292.1 MB to 36.9 MB. The app downloads them the
  first time the agent is enabled, from Octodo's host or from GitHub.

Where the code is:

| Piece | File |
|---|---|
| The dock: palette, reply area, command row, first-run model list | `lib/ui/agent/agent_dock.dart` |
| The Local AI panel: the switch, the engine's row, models, probes | `lib/ui/agent/agent_panel.dart` |
| The icon buttons of the dock and the panel | `lib/ui/agent/agent_icon_button.dart` |
| The tab bars' Local AI button | `lib/src/terminal/pane_tree.dart`, `lib/src/terminal/terminal_workspace.dart` |
| `AgentPaths`: where everything of the agent is kept | `lib/src/agent/agent_paths.dart` |
| `AgentFileSystemService`: the framework's models, kept in Octodo's folder | `lib/src/agent/agent_file_system.dart` |
| `EngineBundle`: the archive, its release and its pin | `lib/src/agent/engine_bundle.dart` |
| `EngineFetcher`, `HttpEngineFetcher`: the download | `lib/src/agent/engine_fetcher.dart` |
| `EngineInstaller`: checks the archive, unpacks it, puts it in place | `lib/src/agent/engine_installer.dart` |
| Octodo's folder on Windows' library search path | `lib/src/agent/engine_library_path.dart` |
| `AgentSession`, `AgentChat`, `AgentChatFactory` | `lib/src/agent/agent_session.dart` |
| `AgentTerminalHost`, `TerminalBridge` | `lib/src/agent/terminal_bridge.dart` |
| The three tools and the system instruction | `lib/src/agent/agent_tools.dart` |
| `AgentBindings` | `lib/src/shortcuts/app_shortcuts.dart` |
| The host over one workspace's focused pane, the agent of each workspace, the wiring | `lib/main.dart` (`_WorkspaceAgent`, `_AppShellAgentBridge`, `_initAgent`) |
| `AgentRuntime`: the engine's states, the registration, the model manager | `lib/src/agent/agent_runtime.dart` |
| The build scripts: the libraries taken out of a build; the archive fetched for Octodo's host | `tool/strip_ai_engine.dart`, `tool/engine_archive.dart` |

## 5. Later phases

As in the original design document:

- **Phase 2:** companion character (six states, minimal animation,
  status line, hide option).
- **Phase 3:** project memory and multi-workspace (per-project memory
  injected into each question, background task badge). Conversations
  are already per workspace.
- **Phase 4:** permissions (three tiers, double confirmation for
  dangerous commands, cancel window).
- **Phase 5:** extras (voice, diff cards, selection questions,
  screenshots).

Three keyboard assignments in the design document collide with
existing behaviour. None is needed until these phases:

- `Ctrl+Shift+Space` is the vi-mode placeholder and stays that way.
- `Ctrl+Shift+↑` / `Ctrl+Shift+↓` is "focus pane". The palette takes
  focus by itself and `Esc` returns it.
- `Ctrl+P` / `Ctrl+K` for the command panel: Octodo passes bare
  `Ctrl+letter` to the shell by design, and `Ctrl+Shift+K` is "close
  tab".

## 6. Risks

| Risk | Handling |
|---|---|
| Models download from huggingface.co, and an interrupted download restarts from zero. | Retry automatically; offer a mirror URL and install from a file. |
| Small on-device models may produce weak commands. | Phase 0 measures answer and tool-call quality before any UI is built. |
| The engine's download is slow, interrupted or refused (section 2.5). | Tried on Octodo's host and then on GitHub; one that brings in nothing for two minutes is given up for the next site. Nothing of a failed attempt is kept, the panel says why and offers it again. |
| Machines without GPU acceleration run slower on CPU. | Measured in Phase 0; the busy indicator covers the wait. |
| New plugin code has to build on all four targets. | Phase 0 check 1. |
| macOS 12 and 13 users who take the update get an app that will not start. | Accepted (decision 5). |
| Inference slows when the macOS app is in the background. | Only matters for Phase 3; the framework documents the fix. |
| Every workspace with a conversation holds its own context in the engine, and they are answered one at a time. | A workspace holds one only once a question was asked there, and loses it when it closes or the agent is switched off. No cap yet; measure on a device before adding more. |

## 7. Sources

Checked 2026-11-24:

- [Models](https://flutteredge.ai/docs/models)
- [Model Registry](https://flutteredge.ai/docs/registry)
- [Installation](https://flutteredge.ai/docs/installation)
- [Desktop Support](https://flutteredge.ai/docs/desktop)
- [Function Calling](https://flutteredge.ai/docs/function-calling)
- [llama.cpp](https://flutteredge.ai/docs/llama)
- [pub.dev: flutter_edge_ai](https://pub.dev/packages/flutter_edge_ai)
- [pub.dev: flutter_edge_ai_litertlm](https://pub.dev/packages/flutter_edge_ai_litertlm)
