// Phase 0's measurements of a model (docs/ai-integration-plan.md,
// section 3.5): one streamed reply, one tool call, and whether the model
// copies figures exactly.
//
// The same probes serve the Local AI panel and the Phase 0 integration
// test, so what a person checks by hand and what the test records are
// the same code. The tool here is a throwaway that adds two numbers in
// memory; nothing in this file touches a terminal.

import 'package:flutter_edge_ai/flutter_edge_ai.dart';

const kProbeSystemInstruction = 'You are a concise assistant.';

/// The most tool rounds one probe lets the model take.
const kProbeMaxToolTurns = 4;

typedef ProbeToolAnswer = Map<String, dynamic> Function(
  FunctionCallResponse call,
);

/// A tool call the model made during a probe.
class ProbeToolCall {
  const ProbeToolCall({required this.name, required this.args});

  final String name;

  /// As the model wrote them: numbers stay numbers.
  final Map<String, dynamic> args;

  Map<String, Object?> toJson() => {'name': name, 'args': args};

  @override
  String toString() => '$name($args)';
}

/// What one probe measured.
///
/// The public API of flutter_edge_ai reports no token counts, so speed
/// is in characters, not tokens.
class ProbeReport {
  const ProbeReport({
    required this.modelFile,
    required this.backend,
    required this.maxTokens,
    required this.firstTextMs,
    required this.generateMs,
    required this.text,
    required this.thinkingChars,
    required this.toolCalls,
  });

  /// The file name of the model that answered.
  final String modelFile;

  /// What actually ran: `cpu`, `gpu` or `npu`; null when the engine does
  /// not say.
  final String? backend;

  /// The context window the model was opened with.
  final int maxTokens;

  /// From the message handed to the chat to the first text chunk; -1 when
  /// the model produced no text.
  final int firstTextMs;

  /// From the message handed to the chat to the end of the stream, tool
  /// rounds included.
  final int generateMs;

  /// The reply. In a tool probe, the text that came after the last call.
  final String text;

  /// How much the model reasoned out loud, in characters.
  final int thinkingChars;

  final List<ProbeToolCall> toolCalls;

  int get textChars => text.length;

  double get charsPerSecond =>
      generateMs == 0 ? 0 : textChars * 1000 / generateMs;

  Map<String, Object?> toJson() => {
        'modelFile': modelFile,
        'backend': backend,
        'maxTokens': maxTokens,
        'firstTextMs': firstTextMs,
        'generateMs': generateMs,
        'textChars': textChars,
        'charsPerSecond': double.parse(charsPerSecond.toStringAsFixed(1)),
        'thinkingChars': thinkingChars,
        'toolCalls': toolCalls.map((c) => c.toJson()).toList(),
        'text': text,
      };
}

/// Runs the Phase 0 probes on an open model.
class AgentProbe {
  const AgentProbe();

  /// Streams one reply to [text]. [modelFile] names the model in the
  /// report: the public API of a loaded model does not say which file it
  /// was opened from.
  Future<ProbeReport> prompt(
    InferenceModel model,
    String text, {
    required String modelFile,
    int maxOutputTokens = 256,
  }) async {
    final chat = await model.openChat(
      systemInstruction: kProbeSystemInstruction,
      maxOutputTokens: maxOutputTokens,
    );
    try {
      await chat.addQueryChunk(Message(text: text, isUser: true));
      return await _stream(model, modelFile, chat);
    } finally {
      await chat.close();
    }
  }

  /// Lets the model use [tool]; every call is answered from memory by
  /// [answer] and the model goes on until it replies in text.
  Future<ProbeReport> toolCall(
    InferenceModel model, {
    required String modelFile,
    required String prompt,
    required Tool tool,
    required ProbeToolAnswer answer,
    int maxOutputTokens = 256,
  }) async {
    final chat = await model.openChat(
      systemInstruction: kProbeSystemInstruction,
      tools: [tool],
      supportsFunctionCalls: true,
      maxOutputTokens: maxOutputTokens,
    );
    try {
      await chat.addQueryChunk(Message(text: prompt, isUser: true));
      return await _stream(model, modelFile, chat, onToolCall: answer);
    } finally {
      await chat.close();
    }
  }

  Future<ProbeReport> _stream(
    InferenceModel model,
    String modelFile,
    InferenceChat chat, {
    ProbeToolAnswer? onToolCall,
  }) async {
    final text = StringBuffer();
    var thinkingChars = 0;
    var firstTextMs = -1;
    final calls = <ProbeToolCall>[];
    final watch = Stopwatch()..start();

    final Stream<ModelResponse> stream = onToolCall == null
        ? chat.generateChatResponseAsync()
        : chat.generateChatResponseWithTools(
            onToolCall: (call) {
              calls.add(
                ProbeToolCall(name: call.name, args: Map.of(call.args)),
              );
              // Text streamed before a call is not the answer.
              text.clear();
              return onToolCall(call);
            },
            maxToolTurns: kProbeMaxToolTurns,
          );

    await for (final response in stream) {
      switch (response) {
        case TextResponse(:final token):
          if (firstTextMs < 0) firstTextMs = watch.elapsedMilliseconds;
          text.write(token);
        case ThinkingResponse(:final content):
          thinkingChars += content.length;
        case FunctionCallResponse() || ParallelFunctionCallResponse():
          break;
      }
    }

    return ProbeReport(
      modelFile: modelFile,
      backend: model.activeBackend?.name,
      maxTokens: model.maxTokens,
      firstTextMs: firstTextMs,
      generateMs: watch.elapsedMilliseconds,
      text: text.toString(),
      thinkingChars: thinkingChars,
      toolCalls: List.unmodifiable(calls),
    );
  }
}

// ── The tool-call check ──────────────────────────────────────────────
//
// One call a model has to get right: `add(a: 17, b: 25)`, then say 42.

const kProbeAddTool = Tool(
  name: 'add',
  description: 'Add two integers and return their sum.',
  parameters: {
    'type': 'object',
    'properties': {
      'a': {'type': 'integer', 'description': 'The first integer.'},
      'b': {'type': 'integer', 'description': 'The second integer.'},
    },
    'required': ['a', 'b'],
  },
);

const kProbeAddPrompt =
    'Use the add tool to add 17 and 25, then tell me the result in one '
    'short sentence.';

const kProbeAddExpected = 42;

/// Answers `add` from memory; any other call, or other arguments, is an
/// error the model can read.
Map<String, dynamic> answerProbeAdd(FunctionCallResponse call) {
  if (call.name != kProbeAddTool.name) {
    return {'error': 'Unknown tool: ${call.name}'};
  }
  final a = call.args['a'];
  final b = call.args['b'];
  if (a is! num || b is! num) {
    return {'error': 'Expected integers a and b, got ${call.args}'};
  }
  return {'sum': a.toInt() + b.toInt()};
}

/// Whether the model made exactly the call the check asks for, with the
/// right arguments, and then used the result.
bool probeAddPassed(ProbeReport report) =>
    report.toolCalls.length == 1 &&
    report.toolCalls.single.name == kProbeAddTool.name &&
    report.toolCalls.single.args['a'] == 17 &&
    report.toolCalls.single.args['b'] == 25 &&
    report.text.contains('$kProbeAddExpected');

// ── The copy check ────────────────────────────────────────────────────
//
// A terminal agent has to carry figures, dates and commands across
// without altering them. The model gets a short build log and is asked
// for five of its values, character for character.

const kProbeCopyLog = r'''
$ octodo --version
octodo 3.2.0 (stable)
$ git rev-parse --short=12 HEAD
3f9a1c7e2b8d
$ git log --oneline -n 25 -- src/lib
b789153 feat(feishu): /newtab can name a shell
7948587 docs(readme): collapse heavy sections
636e61c chore(release): bump version to 3.2.0
$ git checkout -b ai && git status --short
Switched to a new branch 'ai'
nothing to commit, working tree clean
$ flutter pub get
Resolving dependencies...
Changed 40 dependencies!
$ flutter build windows --release
Building with sound null safety
Built build\windows\x64\runner\Release\octodo.exe (2588147712 bytes)
$ ./release/verify.ps1 -Release 3.2.0
Verifying artifact digest
signature: OK
elapsed: 4319.75 s
deployed: 2026/06/23 14:07
result: PASS
''';

const kProbeCopyPrompt =
    'From the terminal log above, report these five values exactly as '
    'written there, one per line, as `name: value`, and nothing else: '
    'the commit hash, the deploy time, the artifact size in bytes, the '
    'git command that lists commits, and the elapsed seconds.';

/// The five values the copy check looks for in the reply, verbatim.
const kProbeCopyFacts = [
  '3f9a1c7e2b8d',
  '2026/06/23 14:07',
  '2588147712',
  '--oneline -n 25',
  '4319.75',
];

String get probeCopyPrompt => '$kProbeCopyLog\n$kProbeCopyPrompt';

/// How many of the five values [reply] reproduces exactly.
int probeCopyScore(String reply) =>
    kProbeCopyFacts.where(reply.contains).length;
