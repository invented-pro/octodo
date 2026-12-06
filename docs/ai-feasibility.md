# Local AI feasibility: what Phase 0 measured

Status: one run on Windows, 2026-12-06. The macOS and Linux runs that
the plan's exit criterion asks for are still to do. The plan is
`docs/ai-integration-plan.md`; its section 3.5 says what had to be
measured, and this is the record of it.

Phi-4 Mini, Qwen 2.5 1.5B and Qwen3 0.6B were in the picker for this run
and have been taken out of it since (plan, section 2.2): the first two
as obsolete, the third as too weak. Their rows stay in the tables: they
are the record of what was measured.

## 1. Summary

All five models of the plan load on Windows and call a tool. The
default, Gemma 4 E2B, starts writing within 2 s on the GPU and within
1 s on the CPU, and read a number off the focused pane without
changing the screen. The engine runs beside the terminals.

Three findings bear on what comes next:

- **Size.** The engine's 23 libraries are 255 MB on disk, against an
  app of 36 MB. A build with the engine comes to about 290 MB before
  compression, eight times what it was. Since the run, a Windows
  release package leaves them out and the app downloads them on first
  use (plan, section 2.5).
- **Figures.** Phi-4 Mini altered two of the five values in its copy
  check on each of the three targets. An agent that proposes commands
  has to carry numbers unchanged.
- **Float32.** A model opened on the GPU in float32 was slower than
  the same model opened the way the agent opens it, for all five.

Nothing measured here moves Gemma 4 E2B off the default.

## 2. The run

- **Command:**
  `flutter test integration_test/agent_phase0_test.dart -d windows`
- **Code:** the tree that became commit `23d96ae`; Flutter 3.47.9;
  `flutter_edge_ai` 2.7.2; `flutter_edge_ai_litertlm` 1.21.2.
- **Build:** debug, which is what `flutter test` makes. The engine's
  own work is native code in any build. The Dart code around it is not
  optimised, and a debug build holds more memory than a release one,
  so a release build is expected to be quicker and smaller. By how
  much was not measured.
- **Machine:** a Windows desktop with a GPU. Which processor and
  graphics card it has is left out on purpose: the repository is
  public.
- **Length:** 12 minutes, 09:42 to 09:54 UTC.
- **Report:** one JSON line per measurement, which the test writes to
  the system temp folder as `octodo-ai-phase0-<time>.jsonl`. Every
  number below comes from the report of this run, except the sizes in
  section 4.5. The report is not kept in the repository; a run writes
  a new one.

What the run does, in order:

1. Starts the real app and waits for its first shell and for the
   engine.
2. Opens the Local AI panel from the drawer and checks that it lists
   the five models. It passed.
3. For each model, smallest first: installs it if it is missing, opens
   it the way the agent does (and leaves it open), and runs the three
   probes below. For the default model it also puts a marker on the
   pane and asks for a number in it.
4. Opens each model again, on the CPU and then on the GPU in float32,
   and runs the three probes on each.

The three probes, each in a chat of its own that is closed afterwards:

- **Ask.** One question: "In one sentence, what does "git stash" do?"
  The reply is streamed. It gives the time to the first character and
  the rate over the whole reply.
- **Tool call.** "Use the add tool to add 17 and 25, then tell me the
  result in one short sentence." The tool adds two integers in memory
  and touches nothing. The probe passes when the model makes that one
  call with 17 and 25, and then says 42. Three runs each time.
- **Copy check.** A short terminal log holds five values: a commit
  hash, a time, a size in bytes, a git command and a number of seconds.
  The model is asked for the five, each as `name: value`. The score is
  how many of the five appear in its reply character for character.
  The score does not check that the reply says which value is which,
  so a high score is needed and does not suffice.

## 3. The plan's six checks

Section 3.5 of the plan lists what Phase 0 has to show. On Windows:

| Check | Result |
|---|---|
| 1. The app builds and starts beside the new native code, and terminals still spawn shells | Passes: one terminal, its first line 1.6 s after start |
| 2. E2B downloads, loads and streams, and is still installed after a restart | Loads in 1.7 s and streams. Its file is dated 2026-11-24 and was there at the start of this run, so it has survived restarts. Its download was not timed (4.1) |
| 3. A tool call succeeds on each of the five models | Passes: 45 of 45 probes, every model, every target |
| 4. Without a GPU the engine falls back to the CPU | Partly. Every model answered when opened on the CPU. The automatic fallback was not exercised, since the machine has a GPU |
| 5. The focused pane's screen goes into a prompt and comes back correctly | Passes for E2B. Asked for the four digits at the end of a marker on the screen, it replied `7391`, and the screen was the same before and after |
| 6. Measurements in this document | Done, with the gaps named in section 7 |

## 4. Measurements

### 4.1 Download

Only Qwen3 0.6B was missing at the start of the run, so it is the one
download that was timed.

| Model | Size | Time | Rate | Delivered by |
|---|---|---|---|---|
| Qwen3 0.6B | 345 MB | 151 s | 2.3 MB/s | `hf-mirror.com`, the mirror |

The 151 s is the whole install, from the call to the model being
active. The file came from the mirror, not from the catalog's site,
`huggingface.co`. Whether time was spent on that site first is not
recorded.

The other four models were installed on 24 and 25 November. This run
only activated them, in 9 to 20 ms, so their download times are not
known. At the rate above the largest, Phi-4 Mini at 3.91 GB, would take
about half an hour. That is an estimate from one 345 MB download, not a
measurement, and the plan's risk table notes that an interrupted
download starts again from zero.

The engine's own archive, 95.5 MB from the framework's release on
GitHub, is fetched from Octodo's own host first, with GitHub as the
fallback, since GitHub is slow to reach on some networks (plan,
section 2.5). It was not downloaded in full for this record, so its
checksum against what GitHub serves today is not verified. What is
verified is the pin the build hook checks, which the test suite reads
from the hook's own source.

### 4.2 Start-up and first load

- **App start.** The first shell printed its line 1.6 s after start.
  The engine was registered by then; waiting for it took 1 ms. No model
  is loaded at start, as the plan says.
- **First load.** From opening a model to having it ready, its file
  already on disk:

| Model | As the agent opens it | CPU | GPU, float32 |
|---|---|---|---|
| Qwen3 0.6B | 2.3 s | 2.4 s | 2.7 s |
| Qwen 2.5 1.5B | 3.0 s | 3.8 s | 8.8 s |
| Gemma 4 E2B | 1.7 s | 4.7 s | 1.7 s |
| Gemma 4 E4B | 3.2 s | 6.7 s | 4.1 s |
| Phi-4 Mini | 6.2 s | 1.1 s | 9.8 s |

Upstream says 2 to 10 s. Opened the way the agent opens them, the
models take 1.7 to 6.2 s, and E2B is the quickest of the five. Two
things to keep in mind. Qwen3 0.6B was the first model opened in the
run, so its time includes the engine's own start-up. And each model was
opened while the one before it was still in memory.

### 4.3 Speed

The framework's public API reports no token counts, so the rate is in
characters. The question is the Ask probe's, with one sentence in
reply. The tool call is the middle one of three runs.

| Model | Opened on | First text | Reply done | Characters per second | Tool call |
|---|---|---|---|---|---|
| Qwen3 0.6B | GPU, as the agent opens it | 0.5 s | 0.7 s | 189 | 0.5 s |
| | CPU | 1.8 s | 4.6 s | 28 | 13.5 s |
| | GPU, float32 | 0.9 s | 1.1 s | 83 | 0.5 s |
| Qwen 2.5 1.5B | GPU, as the agent opens it | 0.8 s | 1.0 s | 81 | 1.0 s |
| | CPU | 0.7 s | 1.6 s | 36 | 7.1 s |
| | GPU, float32 | 1.3 s | 1.6 s | 75 | 1.2 s |
| Gemma 4 E2B | GPU, as the agent opens it | 1.9 s | 2.3 s | 73 | 2.2 s |
| | CPU | 1.0 s | 2.8 s | 65 | 3.7 s |
| | GPU, float32 | 2.7 s | 3.1 s | 56 | 2.4 s |
| Gemma 4 E4B | GPU, as the agent opens it | 1.8 s | 2.3 s | 78 | 2.5 s |
| | CPU | 3.1 s | 5.3 s | 24 | 7.8 s |
| | GPU, float32 | 2.3 s | 2.9 s | 62 | 2.9 s |
| Phi-4 Mini | GPU, as the agent opens it | 1.7 s | 2.3 s | 48 | 1.8 s |
| | CPU | 5.5 s | 11.0 s | 10 | 18.0 s |
| | GPU, float32 | 8.9 s | 30.6 s | 4 | 33.2 s |

"First text" runs from the message handed to the model to its first
character, and "reply done" to the end of the stream. The rate is the
reply's characters over that whole time, so it includes the wait for
the first character, which for one sentence is most of it: E2B's 171
characters arrived in the 0.4 s after the first. Every other figure in
the table is one run.

What the numbers say:

- **On the GPU, as the agent opens them,** every model starts writing
  within 2 s and has a sentence done within 2.5 s. A tool call takes
  from 0.5 s (Qwen3 0.6B) to 2.5 s (Gemma 4 E4B).
- **On the CPU,** Qwen 2.5 1.5B and E2B start within a second (0.7 and
  1.0 s), Qwen3 0.6B at 1.8 s, E4B at 3.1 s and Phi-4 Mini at 5.5 s. A
  tool call takes 3.7 s on E2B, 7.8 s on E4B and 18 s on Phi-4 Mini.
- **Float32 on the GPU** was slower than the agent's own way for every
  model: to first text, to the end of the reply and for the tool call.
  For Phi-4 Mini it is far slower, 31 s for a sentence and 33 s for a
  tool call against 2.3 s and 1.8 s.

### 4.4 Memory

Resident memory of the whole app process, in MiB as the test counts
it (bytes divided by 1024 twice), read at fixed moments:

| Moment | Qwen3 0.6B | Qwen 2.5 1.5B | Gemma 4 E2B | Gemma 4 E4B | Phi-4 Mini |
|---|---|---|---|---|---|
| After its probes, opened as the agent does | 934 | 1,212 | 1,209 | 1,333 | 1,744 |
| Just after a load on the CPU | 2,911 | 2,318 | 2,370 | 2,502 | 2,917 |
| Just after a load on the GPU in float32 | 2,059 | 2,329 | 2,153 | 2,265 | 5,729 |

At start, with no model, the app held 417 MiB.

Each figure is the whole process at that moment, with whatever the
engine still held from the models opened before it, so none of them is
one model's own footprint. In the first pass each model was opened
while the one before it was still in memory. The second pass made each
model active and then opened a second copy of it. All of it is from a
debug build. What can be read from the table: the app with one model
open on the GPU stayed under 1.8 GiB, with a model opened on the CPU
under 2.9 GiB, and Phi-4 Mini in float32 on the GPU reached 5.6 GiB.

### 4.5 Package size

Measured from the build output on this machine, not from the report.
Sizes are decimal, a million bytes to the MB, as the plan gives them.

| What | Size |
|---|---|
| The engine's native libraries (`flutter_edge_ai_litertlm` 1.21.2) | 23 DLLs, 255.1 MB |
| The plugin libraries new with the core package (`flutter_edge_ai_plugin.dll`, `connectivity_plus_plugin.dll`, `dartjni.dll`) | 3 DLLs, 2.3 MB |
| A release build of 2026-09-11, made before the engine | 35.7 MB |
| A release build with the engine, by addition | about 290 MB |

The engine's libraries arrive as a download of about 95 MB, as
`CONTRIBUTING.md` gives it, and unpack to 255 MB. The largest is
`openvino_intel_npu_compiler.dll` at 100.3 MB, for Intel NPUs. Four of
the libraries are present twice, once with and once without a `lib`
prefix, which is 44.9 MB of the total.

No release build with the engine has been made. The last row is the
third plus the two above it, from files whose size does not depend on
the build mode. The Windows installer is an MSIX, which compresses its
files, so it gains less than that. The engine's own archive of the same
libraries is that download of about 95 MB, which is a guide to what the
installer gains. That has not been measured either.

Since the run, a Windows release package no longer carries the
libraries (plan, section 2.5): the app downloads the archive the first
time the agent is enabled. A release build made as the package is made
now, with the libraries taken out, was 36.9 MB in 45 files, against
292.1 MB in 68 with them. The app is back at about the size it had on
2026-09-11.

## 5. What the models answered

The three numbers in a cell are for the three targets, in the order of
the speed table.

| Model | Tool calls, of 3 | Copy check, of 5 | Context in tokens |
|---|---|---|---|
| Gemma 4 E2B | 3, 3, 3 | 5, 5, 5 | 4096 |
| Gemma 4 E4B | 3, 3, 3 | 5, 5, 5 | 4096 |
| Qwen3 0.6B | 3, 3, 3 | 4, 5, 5 | 4096 |
| Qwen 2.5 1.5B | 3, 3, 3 | 5, 2, 5 | 1024 |
| Phi-4 Mini | 3, 3, 3 | 3, 3, 3 | 4096 |

Every model made the tool call it was asked for, with the right
arguments and the right result, 45 times out of 45, on the CPU as on
the GPU. Upstream had never run four of the five models on one backend
each (plan, section 2.2); all four ran on it here: E4B and Phi-4 Mini
on the CPU, Qwen 2.5 1.5B and Qwen3 0.6B on the GPU.

The models differ in the copy check and in the one-sentence answers:

- **Gemma 4 E4B** gave the cleanest copy replies: five labelled lines,
  each time. Its answer to the question was right on all three targets.
- **Gemma 4 E2B** had every value right each time, and wrote the word
  `name` in front of each, as the request's `name: value` pattern reads
  to the letter; on the CPU it used real labels. Its answers were right
  on all three targets. Reading the pane, it replied `7391` in 0.14 s.
- **Qwen3 0.6B** is the fastest and the least steady. Opened as the
  agent opens it, it gave the elapsed seconds as the deploy time, hence
  its 4. On the CPU it called git stash a feature of GitHub. It is out
  of the picker since, as too weak (plan, section 2.2).
- **Qwen 2.5 1.5B** scored 5 with a reply that strings the values
  together rather than naming them. On the CPU it got two of the five:
  it rewrote the date, named the wrong command and left out the
  seconds. Its answer to the question was wrong on the CPU and off the
  mark in float32, and it opens with a context of 1024 tokens, a
  quarter of the others.
- **Phi-4 Mini** altered figures. It wrote 25,888,148,000 twice and
  25,888,147,12 once for 2588147712, and 43.75 for 4319.75, in all
  three of its copy checks.

Three short probes do not say how a model fares at proposing a command
from a full screen; that is for the agent in use to show. They do say
that the two Gemma models carried every figure unchanged where two of
the others did not.

## 6. Findings

1. **The engine fits the app.** It is registered as the app starts, it
   loads every model the plan chose, and it runs beside the terminals.
2. **Gemma 4 E2B stays the default.** It is the quickest of the five to
   load and the quickest of the models of 2 GB and up to start writing
   on the CPU. It passed every check with its figures intact and read
   the focused pane.
3. **Gemma 4 E4B** is E2B's equal in these checks and cleaner in its
   labels. Its tool call takes 0.4 s longer on the GPU and twice as
   long on the CPU.
4. **Two models were unsafe with figures.** Phi-4 Mini altered numbers
   in every copy check; Qwen 2.5 1.5B did so on the CPU and opened with
   a context of 1024. A command with a wrong number in it runs wrong.
   The plan's risk table lists weak commands from small models; altered
   figures are one way that would show. Both are out of the picker now.
5. **Float32 on the GPU gains nothing.** It was slower for every model.
6. **The package grew about eight times on disk,** from 36 MB to about
   290 MB, for a feature that is off by default. It is since decided
   that a Windows release package leaves the libraries out and the app
   downloads them on first use (plan, section 2.5).

## 7. What is not measured

- **macOS and Linux.** The exit criterion of the plan's section 3.5
  needs the same run on both. Nothing here speaks for them, nor for
  whether a Linux build needs `lld` (plan, section 3.2).
- **A machine without a GPU.** Every model answered when opened on the
  CPU; the automatic fallback was not exercised.
- **Download times** for the four larger models, and for any model from
  `huggingface.co`.
- **A release build with the engine,** and so the size of the
  installer.
- **A token rate.** The framework's public API reports no token counts.
- **The agent at work.** Phase 0's probes ask for one sentence at a
  time on purpose. How well a model proposes a command from a real
  screen is seen in Phase 1, in use.

Every figure is from one run on one machine. A second run would give
different times, and the small models would answer differently here
and there.
