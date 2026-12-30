import 'dart:async';
import 'dart:io';

import '../exceptions.dart';

/// Compatibility handshake for the proposed project repository protocol.
/// The header is not an authentication or project membership assertion.
/// Probe the exact validated project root; never send credentials or follow
/// redirects. Do not cache compatibility across commands.
Future<void> requireProjectCapability(Uri hostedUrl) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..findProxy = (_) => 'DIRECT';
  const timeout = Duration(seconds: 15);
  try {
    final request = await client.headUrl(hostedUrl).timeout(timeout);
    request
      ..followRedirects = false
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache, no-store');
    final response = await request.close().timeout(timeout);
    final protocol = response.headers['OnePub-Project-Protocol'];
    if ((response.statusCode == HttpStatus.ok ||
            response.statusCode == HttpStatus.noContent) &&
        protocol?.length == 1 &&
        protocol!.single == 'v1') {
      return;
    }
  } on TimeoutException {
    // Avoid diagnostics containing untrusted server response data.
  } on IOException {
    // Old or unavailable servers fail closed.
  } finally {
    client.close(force: true);
  }
  throw ExitException(
      exitCode: 1,
      message: 'This OnePub project repository has not confirmed a compatible '
          'curation protocol. Check the project URL and server support. '
          'No unfiltered repository fallback will be used.');
}
