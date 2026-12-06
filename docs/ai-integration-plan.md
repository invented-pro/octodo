# Local AI integration plan (Octodo × flutter_edge_ai)

Status: approved 2026-11-24. Phase 0 in progress on branch `ai`.

The decisions are recorded in section 2. Upstream facts below were
checked against the flutter_edge_ai documentation on 2026-11-24
(sources at the end); upstream releases often, so re-check them before
relying on a version or a model status.

## 1. Goal

Bring a local, on-device AI agent into Octodo. The user asks a
question in a palette inside the terminal window. The model reads the
focused pane, proposes a command as a rehearsal line, runs it only
after the user presses Enter, and answers inline.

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

Five models are offered in the picker, all on the `.litertlm` engine
and all installable without a Hugging Face token.

| Model | Download | Upstream desktop status | Tool calls |
|---|---|---|---|
| Gemma 4 E2B (default) | 2.59 GB | verified on macOS, Windows x64, Linux x64 | native tool-call tokens |
| Gemma 4 E4B | 3.66 GB | GPU documented, CPU never run | native tool-call tokens |
| Qwen 2.5 1.5B Instruct | 1.60 GB | CPU documented, GPU never run | parsed from reply text |
| Qwen3 0.6B | 345 MB | CPU documented, GPU never run | parsed from reply text |
| Phi-4 Mini Instruct | 3.91 GB | GPU documented, CPU never run | parsed from reply text |

On Linux arm64 only Gemma 4 E2B has any record (documented, GPU and
CPU); the other four have never been run there.

E2B is the default because it is the only model with recorded runs on
all three desktop platforms and the only one verified on CPU.

Left out of v1:

- **DeepSeek R1 Distill Qwen 1.5B** (1.83 GB): function calling, but
  never run on any desktop platform upstream.
- **Gemma 3n E4B** (4.92 GB): gated, so it needs a token and license
  acceptance, and Gemma 4 E4B is smaller.
- **FunctionGemma 270M**: loses its conversation history after every
  reply, so it cannot hold one timeline.
- Everything else in the registry: no function calling.

The picker list is generated from the framework's catalog and
filtered to these five.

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
  the build machine has a JDK. Besides these, the engine's 23 DLLs.
- **macOS:** the framework's own plugin, `connectivity_plus`,
  `large_file_handler`, `shared_preferences_foundation` and
  `path_provider_foundation`.
- **Linux:** the framework's own plugin and `jni`.

The rest of the new packages are Dart only.

### 2.4 Review decisions

| # | Topic | Decision |
|---|---|---|
| 1 | Inline replies | A Flutter layer over the pane, not text written into the terminal buffer. |
| 2 | Agent package | No `flutter_edge_ai_agent`. The session is built on the core package's function calling. |
| 3 | `Ctrl+Shift+Space` | Unchanged. It stays the "Vi mode (reserved — coming soon)" placeholder. The AI palette opens with `Ctrl+Shift+I`. |
| 4 | macOS minimum | Raised from 12.0 to 14.0, as the engine package requires. |
| 5 | Updater on macOS 12 / 13 | Breakage accepted. The updater is not changed. |

Why:

1. **Replies as a layer.** The design document wanted replies inside
   the buffer history. The buffer mirrors the shell's own output, so
   injected rows would desynchronise the shell's cursor and its next
   redraw would garble the reply. The layer keeps the specified look
   and keeps shell copy-paste clean. Acceptance criterion 4 therefore
   reads "never leaves the terminal window" instead of "never leaves
   the terminal buffer".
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
agent. Registration passes `maxDownloadRetries: 3` instead of the
framework's default 10: a download is tried on the catalog's site and
then on its mirror, and on a network that cannot reach huggingface.co
at all the extra attempts only delay the mirror.

### 3.4 Model manager

`lib/src/agent/model_manager.dart` wraps the framework's catalog:

- installs from the catalog; each build is pinned to a commit and
  size-checked after download;
- install, query, delete, and install from a file for offline
  machines;
- model files stay where the framework puts them, so they survive app
  updates.

In Phase 0 the manager is reachable only from the drawer's "Local AI"
panel, a standalone dialog that holds the developer page.

### 3.5 Proof that it works

Windows first, then a macOS build and a Linux build.

1. The app builds and starts, terminals still spawn shells next to the
   new native code, and all new plugin code builds.
2. E2B downloads, loads and streams an answer, and is still installed
   after a restart.
3. A tool call succeeds on each of the five models, using a throwaway
   in-memory tool that never touches the terminal.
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

## 4. Phase 1: the UI

Everything mounts at app level, next to the existing in-app
notification banner in `AppShell`, so it survives workspace switches.

### 4.1 Palette key

`Ctrl+Shift+I` (`Cmd+Shift+I` on macOS), "I" for inline reply.

- Bound in `AppShellBindings` only while the agent is enabled.
- Listed in Settings → Shortcuts (`allShortcuts` in
  `lib/src/shortcuts/app_shortcuts.dart`), in the README shortcut table
  and in `test/app_shortcuts_test.dart`.
- `Ctrl+Shift+Space` is not touched.

### 4.2 UI

- **Command palette:** a single-line input docked at the bottom of the
  workspace area.
  - `Enter` sends.
  - `Esc` closes it and returns focus to the terminal.
  - `Tab` attaches the selection or the last N lines of the focused
    pane as context.
  - Keys go to the input, never to the shell.
  - On first use with no model, it shows the five models with size and
    status, then download progress.
- **Inline reply:** streams at the bottom of the pane area in the
  terminal's font, with a cyan left rule, italic and dimmed. It is
  selectable and `Ctrl+Shift+A` copies the last reply. It stays until
  `Esc` or the next question. It is a layer over the pane.
- **Rehearsal row:** `▸ $ cargo test   [Enter run · Esc cancel]`, grey
  italic, above the palette position. `Enter` runs exactly the shown
  line; `Esc` sends nothing. Single-line commands only.
- **Busy indicator:** animated dots inside the palette bar while the
  model loads or works.
- **Settings → Agent:** a new catalog section with an enable switch
  (off by default), a model picker (E2B the default), and download,
  delete and install-from-file. Switching it off closes the session and
  the model and removes the shortcut.

### 4.3 Session and tools

Code lives in `lib/src/agent/` and stays UI-free, as `CONTRIBUTING.md`
requires.

- **`AgentSession`:** one instance for the life of the app, holding one
  model and one conversation with the full history. It is created on
  first use and runs on the core package's
  `generateChatResponseWithTools`. The tool callback is asynchronous,
  and the rehearsal is that callback waiting for `Enter` or `Esc`.
- **`TerminalBridge`:** pure Dart. It reuses what the Feishu remote
  control already uses in `lib/main.dart`: screen lines, PTY write, the
  full-screen flag, the output tap and the exit code from the existing
  command-completion signal.
- **Tools:**
  - `read_terminal_buffer` runs without confirmation.
  - `run_command` is always rehearsed and refused while a full-screen
    program is running.
  - `focus_pane` is rehearsed.

### 4.4 Tests

- session lifecycle with a fake backend;
- rehearsal on `Enter` and `Esc`;
- screen text identical before and after a question;
- palette key routing;
- the palette key is bound only when the agent is enabled;
- settings rows;
- model manager with a fake backend.

### 4.5 Acceptance

The user asks, sees the rehearsal, confirms, and reads the result
inline, all inside the terminal window with the keyboard. With the
agent off, the app behaves exactly as before.

## 5. Later phases

As in the original design document:

- **Phase 2:** companion character (six states, minimal animation,
  status line, hide option).
- **Phase 3:** project memory and multi-workspace (per-project memory
  injected into each question, background task badge).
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
| Machines without GPU acceleration run slower on CPU. | Measured in Phase 0; the busy indicator covers the wait. |
| New plugin code has to build on all four targets. | Phase 0 check 1. |
| macOS 12 and 13 users who take the update get an app that will not start. | Accepted (decision 5). |
| Inference slows when the macOS app is in the background. | Only matters for Phase 3; the framework documents the fix. |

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
