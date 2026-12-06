// The agent's three tools (docs/ai-integration-plan.md, section 4.3).
// All of them act on the focused pane of the conversation's own
// workspace, and none of them is executed by the model:
// `lib/src/agent/agent_session.dart` answers every call.
//
//   read_terminal_buffer   reads the pane; nothing is written
//   run_command            runs the moment the model proposes it
//   focus_pane             moves the focus at once
//
// The model is told the rules in the tool descriptions, since small
// models follow the description more reliably than the system prompt.

import 'package:flutter_edge_ai/flutter_edge_ai.dart' show Tool;

const kAgentReadScreenToolName = 'read_terminal_buffer';
const kAgentRunCommandToolName = 'run_command';
const kAgentFocusPaneToolName = 'focus_pane';

const kAgentReadScreenTool = Tool(
  name: kAgentReadScreenToolName,
  description:
      "Read what the user's terminal shows right now. Takes no arguments. "
      'Use it after a command ran to see what it printed.',
  parameters: {
    'type': 'object',
    'properties': {},
    'required': [],
  },
);

const kAgentRunCommandTool = Tool(
  name: kAgentRunCommandToolName,
  description:
      "Run one shell command in the user's terminal. Give exactly one line "
      'and no trailing newline. The result tells you whether it ran, its '
      'exit code and how long it took. Propose a command only when the '
      'user asks for it or it is clearly needed.',
  parameters: {
    'type': 'object',
    'properties': {
      'command': {
        'type': 'string',
        'description': 'The exact command line to run.',
      },
    },
    'required': ['command'],
  },
);

const kAgentFocusPaneTool = Tool(
  name: kAgentFocusPaneToolName,
  description:
      'Move the keyboard focus to the terminal pane next to the focused '
      'one.',
  parameters: {
    'type': 'object',
    'properties': {
      'direction': {
        'type': 'string',
        'enum': ['up', 'down', 'left', 'right'],
        'description': 'Which neighbouring pane to focus.',
      },
    },
    'required': ['direction'],
  },
);

const kAgentTools = [
  kAgentReadScreenTool,
  kAgentRunCommandTool,
  kAgentFocusPaneTool,
];

const kAgentSystemInstruction =
    "You are the assistant inside Octodo, a terminal application. You "
    'help with what is on the user\'s terminal, briefly and in plain '
    'text; markdown is not rendered. Commands run through run_command, '
    'and they may run the moment you propose them: so propose a command '
    'only when the user asks for it or it is clearly needed, and never '
    'one that deletes or overwrites anything without asking first. Never '
    'say a command ran unless its result was given to you. If you are '
    'not sure, say so instead of guessing.';

/// The most tool rounds one question may take, so a model that keeps
/// calling tools cannot hold the palette forever.
const kAgentMaxToolTurns = 6;

/// The ceiling on one reply. A reply is read in the palette, not in a
/// document; the plan wants short answers.
const kAgentMaxOutputTokens = 512;
