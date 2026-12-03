import 'dart:async';
import 'dart:convert';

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
    var target = Uri.parse(url! as String);
    var currentMethod = method;
    for (var hops = 0; ; hops++) {
      final outgoing = http.Request(currentMethod, target)
        ..followRedirects = false
        ..headers.addAll(headers);
      if (body is String && currentMethod != 'GET') {
        outgoing.bodyBytes = utf8.encode(body);
      }
      final response = await client
          .send(outgoing)
          .then(http.Response.fromStream)
          .timeout(timeout);
      final location = response.headers['location'];
      final next = location == null ? null : target.resolve(location);
      if (const {301, 302, 303, 307, 308}.contains(response.statusCode) &&
          hops < 5 &&
          next != null &&
          originOf('$next') == origin) {
        // 307 and 308 repeat the request; the others turn it into a GET.
        if (response.statusCode != 307 && response.statusCode != 308) {
          currentMethod = 'GET';
        }
        target = next;
        continue;
      }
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
    }
  } catch (error) {
    warn('$method $origin failed: $error');
    return networkError;
  }
}
