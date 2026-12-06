// Where the on-device AI keeps what it downloads (docs/ai-integration-plan.md,
// section 2.5): under Octodo's own directory, `~/.config/Octodo/ai/`, beside
// the settings file and the logs, and never in a folder of the framework's
// own.

import 'dart:io';

import 'package:path/path.dart' as p;

import '../settings/paths.dart';

/// The folder everything of the agent lives in, and what is in it.
class AgentPaths {
  const AgentPaths({required this.root});

  /// `~/.config/Octodo/ai`, found the way the settings file is: under the
  /// same home, whatever the platform. [userHome] is the settings'
  /// own test seam.
  factory AgentPaths.resolve({String? userHome}) {
    final settings = SettingsPaths.resolve(userHome: userHome).file.path;
    return AgentPaths(root: Directory(p.join(p.dirname(settings), 'ai')));
  }

  /// `~/.config/Octodo/ai`.
  final Directory root;

  /// The models. The framework stores them through the storage service
  /// Octodo gives it (`AgentFileSystemService`), so they land here rather
  /// than in a folder of the framework's own.
  Directory get models => Directory(p.join(root.path, 'models'));

  /// The engine's native libraries, when the app downloads them: one
  /// folder per platform beneath this, and beneath that one per release.
  Directory get engine => Directory(p.join(root.path, 'engine'));
}
