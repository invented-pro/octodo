// The engine's native libraries for Windows: one archive, pinned.
//
// The engine package's build hook (`hook/build.dart` of litertlm_dart)
// downloads this archive when the app is built, checks it against a
// SHA-256 it pins, and has Flutter ship what the archive holds beside the
// app. A release build leaves the libraries out of the package instead
// (`--dart-define=OCTODO_AI_ENGINE_DOWNLOAD=true`, then
// `tool/strip_ai_engine.dart`), and the app downloads the same archive
// the first time the agent is enabled (docs/ai-integration-plan.md,
// section 2.5). A user who never enables the agent never carries them.
//
// The values here are the hook's own. `test/engine_bundle_test.dart`
// reads them from the hook's source, so a package upgrade that moves the
// pin fails there and not at a user's first download.

/// One platform's libraries: where the archive is and what it must be.
class EngineBundle {
  const EngineBundle({
    required this.releaseTag,
    required this.platform,
    required this.archiveBytes,
    required this.sha256,
    required this.mainLibrary,
  });

  /// The GitHub release the archive is an asset of, e.g. `native-v0.19.1-c`.
  final String releaseTag;

  /// The hook's name for the platform, e.g. `windows_x86_64`: the archive
  /// is named after it, and so is the folder the libraries are unpacked
  /// into.
  final String platform;

  /// How long the archive is in bytes. The server is expected to say the
  /// same; the checksum is what decides.
  final int archiveBytes;

  /// The SHA-256 of the archive, in hex.
  final String sha256;

  /// The file whose presence means the libraries are all there: the
  /// folder is put in place whole, by a rename, or not at all.
  final String mainLibrary;

  /// `litertlm-windows_x86_64.tar.gz`.
  String get archiveName => 'litertlm-$platform.tar.gz';

  /// The archive's address under [site], which ends in `/`: the site,
  /// then the release tag, then the archive.
  Uri uriAt(Uri site) => site.resolve('$releaseTag/$archiveName');
}

/// The engine as the packages of this pubspec pin it.
const kAgentEngineWindows = EngineBundle(
  releaseTag: 'native-v0.19.1-c',
  platform: 'windows_x86_64',
  archiveBytes: 95520988,
  sha256: 'c114569468a5bbe8a68ca48ba1c5ff31a5c96d635042b71ab84cf56ed3c3a1dc',
  mainLibrary: 'LiteRtLm.dll',
);

/// Where the archive is tried, first to last. Octodo's own host comes
/// first: it is the host the updates come from, and on a network that
/// reaches GitHub slowly or not at all it is the one that answers. The
/// framework's release is the fallback, and the only source until the
/// archive is put on Octodo's host.
final kAgentEngineSites = <Uri>[
  Uri.https('s3.primorial.net', '/octodo/ai-engine/'),
  Uri.https(
    'github.com',
    '/DenisovAV/flutter_edge_ai/releases/download/',
  ),
];
