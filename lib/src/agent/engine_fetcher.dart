// Brings the engine's archive from a site to a file. Kept apart from
// the installer that uses it, and free of everything Flutter: the tool
// script that fetches the archive for Octodo's host
// (`tool/engine_archive.dart`) runs under plain Dart.

import 'dart:async';
import 'dart:io';

/// How long a download may bring in no bytes before its site is given
/// up for and the next one is tried.
const kAgentEngineStallTimeout = Duration(minutes: 2);

/// How long to wait for a connection, and then for the server's answer.
const kEngineAnswerTimeout = Duration(seconds: 30);

/// Brings the archive at [uri] to [destination]. [HttpEngineFetcher] is
/// the real one; a test brings its own.
abstract interface class EngineFetcher {
  /// Reports [received], the bytes so far, and [total] when the server
  /// named the length. Whatever [onProgress] throws ends the download
  /// with it, which is how a download is cancelled.
  Future<void> fetch(
    Uri uri,
    File destination, {
    required void Function(int received, int? total) onProgress,
  });
}

class HttpEngineFetcher implements EngineFetcher {
  const HttpEngineFetcher({this.stallTimeout = kAgentEngineStallTimeout});

  final Duration stallTimeout;

  @override
  Future<void> fetch(
    Uri uri,
    File destination, {
    required void Function(int received, int? total) onProgress,
  }) async {
    final client = HttpClient()
      // The archive is compressed already. A server that says so again
      // in a header would have it unpacked on the way, and the checksum
      // would then be of another file.
      ..autoUncompress = false
      ..connectionTimeout = kEngineAnswerTimeout;
    try {
      final request = await client.getUrl(uri).timeout(kEngineAnswerTimeout);
      request.headers.set(HttpHeaders.userAgentHeader, 'octodo');
      final response = await request.close().timeout(kEngineAnswerTimeout);
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw HttpException('HTTP ${response.statusCode}', uri: uri);
      }
      final total = response.contentLength >= 0 ? response.contentLength : null;
      var received = 0;
      final sink = destination.openWrite(mode: FileMode.writeOnly);
      try {
        await for (final chunk in response.timeout(
          stallTimeout,
          onTimeout: (sink) {
            sink.addError(
              TimeoutException(
                'no bytes for ${stallTimeout.inSeconds} s',
                stallTimeout,
              ),
            );
            sink.close();
          },
        )) {
          received += chunk.length;
          sink.add(chunk);
          onProgress(received, total);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
      if (total != null && received != total) {
        throw HttpException(
          'the connection ended early, at $received of $total bytes',
          uri: uri,
        );
      }
    } finally {
      client.close(force: true);
    }
  }
}
