import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// `scheme://host:port` of an http(s) [url], lower-cased with the default port
/// filled in; null for anything else.
String? originOf(String? url) {
  final uri = url == null ? null : Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  return '$scheme://${uri.host.toLowerCase()}:${uri.port}';
}

/// Whether SDK Core may be downloaded from [url]: https only, so nobody on
/// the network can plant a copy that is stored and runs on later starts.
/// Plain http is allowed on a loopback host, for local development.
bool allowsSdkCoreDownload(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return false;
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'https') return true;
  final host = uri.host.toLowerCase();
  return scheme == 'http' &&
      (host == 'localhost' ||
          host.endsWith('.localhost') ||
          host == '127.0.0.1' ||
          host == '::1');
}

/// Answers SDK Core's `http.request` with the `http.response` to send back.
///
/// Only [appUrl]'s origin is answered; anything else gets `error: "network"`
/// and a [warn]. Redirects are followed only within that origin, or the check
/// would mean nothing; any other redirect reaches SDK Core as it came. Bodies
/// are never logged. `timeoutMs` is a hint: SDK Core owns the timeout and
/// ignores late answers, so this one only has to come after it.
Future<Map<String, Object?>> answerHttpRequest(
  Map<String, Object?> request, {
  required String? appUrl,
  required http.Client client,
  required void Function(String message) warn,
}) async {
  final id = request['id'];
  final url = request['url'];
  final networkError = {'type': 'http.response', 'id': id, 'error': 'network'};
  final origin = originOf(url is String ? url : null);
  if (origin == null || origin != originOf(appUrl)) {
    warn(
      'Refused a request to ${origin ?? 'an invalid URL'}: only the app '
      "URL's origin is answered",
    );
    return networkError;
  }
  final method = request['method'] is String
      ? request['method']! as String
      : 'GET';
  final headers = <String, String>{
    for (final MapEntry(:key, :value)
        in (request['headers'] is Map
                ? request['headers']! as Map
                : const <Object?, Object?>{})
            .entries)
      if (key is String && value is String) key: value,
  };
  final body = request['body'];
  final hint = request['timeoutMs'];
  final timeout = Duration(
    milliseconds: (hint is num && hint > 0 ? hint.toInt() : 10000) + 5000,
  );

  try {
    final response = await _sendWithinOrigin(
      client,
      method,
      Uri.parse(url! as String),
      headers,
      body is String ? body : null,
    ).then(http.Response.fromStream).timeout(timeout);
    return {
      'type': 'http.response',
      'id': id,
      'status': response.statusCode,
      'headers': {
        for (final MapEntry(:key, :value) in response.headers.entries)
          key.toLowerCase(): value,
      },
      'body': utf8.decode(response.bodyBytes, allowMalformed: true),
    };
  } catch (error) {
    warn('$method $origin failed: $error');
    return networkError;
  }
}

/// A GET for the Loader: the status and the raw bytes, since the hash is
/// checked on exactly what the server sent. A body longer than [maxBytes] is
/// cut short once past it, so the caller sees it is too long without reading
/// it all. Null when no answer came within [timeout]. Redirects are followed
/// within [url]'s origin only, as for SDK Core's own calls.
Future<({int status, Uint8List body})?> fetchSdkCoreFile(
  http.Client client,
  String url, {
  required Duration timeout,
  required int maxBytes,
}) async {
  Future<({int status, Uint8List body})> fetch() async {
    final response = await _sendWithinOrigin(
      client,
      'GET',
      Uri.parse(url),
      const {},
      null,
    );
    final body = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      body.add(chunk);
      if (body.length > maxBytes) break;
    }
    return (status: response.statusCode, body: body.takeBytes());
  }

  try {
    return await fetch().timeout(timeout);
  } catch (_) {
    return null;
  }
}

/// Sends the request, following up to 5 redirects on [target]'s own origin.
/// Any other redirect comes back as it came.
Future<http.StreamedResponse> _sendWithinOrigin(
  http.Client client,
  String method,
  Uri target,
  Map<String, String> headers,
  String? body,
) async {
  final origin = originOf('$target');
  var currentTarget = target;
  var currentMethod = method;
  for (var hops = 0; ; hops++) {
    final outgoing = http.Request(currentMethod, currentTarget)
      ..followRedirects = false
      ..headers.addAll(headers);
    if (body != null && currentMethod != 'GET') {
      outgoing.bodyBytes = utf8.encode(body);
    }
    final response = await client.send(outgoing);
    final location = response.headers['location'];
    final next = location == null ? null : currentTarget.resolve(location);
    if (!const {301, 302, 303, 307, 308}.contains(response.statusCode) ||
        hops >= 5 ||
        next == null ||
        originOf('$next') != origin) {
      return response;
    }
    await response.stream.drain<void>();
    // 307 and 308 repeat the request; the others turn it into a GET.
    if (response.statusCode != 307 && response.statusCode != 308) {
      currentMethod = 'GET';
    }
    currentTarget = next;
  }
}
