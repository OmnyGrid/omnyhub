import 'dart:async';
import 'dart:io' show HttpClient;
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../core/connection.dart';
import '../core/transport_protocol.dart';
import '../core/ws_close.dart';
import '../http/gzip.dart';
import '../http/hub_request.dart';
import '../http/hub_response.dart';
import '../http/stream_from.dart';
import '../service/service.dart';
import '../shared/errors/hub_exception.dart';
import '../transport/web_socket_connection.dart';
import 'upstream.dart';

/// A [Service] that reverse-proxies requests to an [Upstream].
///
/// Forwards the full request (streaming the body), copies the response back
/// (streaming, so large payloads never buffer), injects the `X-Forwarded-*`
/// headers, strips hop-by-hop headers, and forwards WebSocket upgrades by
/// dialing the upstream and piping frames in both directions. Because it is an
/// ordinary [Service], it participates in the hub's routing, auth and pipeline
/// exactly like a local service — host-based and path-based gateways differ
/// only in the [RouteRule] used to reach it.
class ProxyService extends ServiceBase {
  /// The upstream target selector.
  final Upstream upstream;

  /// A path prefix removed from the request path before forwarding (e.g. strip
  /// `/api` so `/api/x` reaches the upstream as `/x`). `null` forwards the path
  /// unchanged.
  final String? stripPrefix;

  /// Whether to forward WebSocket upgrade requests to the upstream.
  final bool forwardWebSocket;

  final http.Client _client;
  final bool _ownsClient;

  /// Hop-by-hop headers that must not be forwarded (RFC 7230 §6.1).
  static const _hopByHop = {
    'connection',
    'keep-alive',
    'proxy-authenticate',
    'proxy-authorization',
    'te',
    'trailers',
    'transfer-encoding',
    'upgrade',
  };

  /// Creates a reverse proxy to [upstream].
  ///
  /// Provide a [client] to share an HTTP client (it will not be closed on
  /// [stop]); otherwise one is created and owned. A shared one should not
  /// decompress bodies: `IOClient(HttpClient()..autoUncompress = false)`. If it
  /// does, a gzipped response is passed on decompressed.
  ///
  /// [mount] is the local path the proxy is hosted at when registered via
  /// `registerService`.
  ProxyService(
    this.upstream, {
    required super.name,
    super.mount,
    this.stripPrefix,
    this.forwardWebSocket = true,
    http.Client? client,
  }) : _client = client ?? _passThroughClient(),
       _ownsClient = client == null;

  /// The client used when none is given: it hands over bodies as they arrive.
  ///
  /// By default `dart:io` decompresses a gzipped body but leaves its headers as
  /// they were. Passed on like that, the caller gets plain data labelled gzip,
  /// with the length of the compressed body.
  static http.Client _passThroughClient() =>
      IOClient(HttpClient()..autoUncompress = false);

  @override
  Future<HubResponse> handle(HubRequest request) async {
    final target = _targetUri(request, upstream.select(request));
    final outgoing = http.StreamedRequest(request.method, target)
      ..followRedirects = false;
    _copyRequestHeaders(request, outgoing.headers, target);

    var requestBody = request.read();
    if (request.method == 'GET' || request.method == 'HEAD') {
      // These rarely have a body, so `package:http` 1.7.0 and later refuses to
      // send one unless its framing is stated. But stating it without a body
      // would make some servers refuse the request.
      final (start, all) = await _peek(requestBody, of: 'Request');
      requestBody = all;
      if (start.isNotEmpty) outgoing.headers['transfer-encoding'] = 'chunked';
    }

    // Stream the request body up to the upstream.
    unawaited(
      outgoing.sink.addStream(requestBody).whenComplete(outgoing.sink.close),
    );

    final http.StreamedResponse response;
    try {
      response = await _client.send(outgoing);
    } on Object catch (e) {
      throw ProxyException(message: 'Upstream request failed: $e');
    }

    final headers = _filterResponseHeaders(response.headers);
    Stream<List<int>> body = response.stream;
    if (!_ownsClient &&
        GzipPolicy.isGzip(headers['content-encoding']) &&
        request.method != 'HEAD' &&
        response.statusCode != 304) {
      final (start, rest) = await _peek(
        response.stream,
        of: 'Upstream response',
      );
      body = rest;
      if (!GzipPolicy.looksGzipped(start)) {
        // The given client decompressed it. Neither header is true any more.
        headers
          ..remove('content-encoding')
          ..remove('content-length');
      }
    }
    return HubResponse.stream(
      body,
      statusCode: response.statusCode,
      headers: headers,
    );
  }

  /// The first two bytes of [body], or fewer if it is shorter, and all of [body]
  /// again. Used by [handle] to see whether a request has a body at all, and
  /// whether that of a response is still gzipped, since a client does not say so.
  /// [of] names the body in the error thrown if it fails.
  static Future<(List<int>, Stream<List<int>>)> _peek(
    Stream<List<int>> body, {
    required String of,
  }) async {
    final chunks = StreamIterator(body);
    final start = BytesBuilder();
    try {
      while (start.length < 2 && await chunks.moveNext()) {
        start.add(chunks.current);
      }
    } on Object catch (e) {
      throw ProxyException(message: '$of failed: $e');
    }
    final read = start.takeBytes();
    return (read, streamFrom(read, chunks));
  }

  @override
  FutureOr<void> handleConnection(
    Connection connection,
    HubRequest request,
  ) async {
    if (!forwardWebSocket) {
      await connection.close(WsCloseCodes.unsupported, 'WebSocket not proxied');
      return;
    }

    final target = _webSocketTarget(request, upstream.select(request));
    final WebSocketConnection upstreamConn;
    try {
      upstreamConn = await WebSocketConnection.connect(
        target,
        headers: _webSocketForwardHeaders(request),
      );
    } on Object {
      await connection.close(WsCloseCodes.badGateway, 'Upstream unavailable');
      return;
    }

    // Pipe frames both ways until either side closes.
    final downToUp = connection.incoming.listen(
      upstreamConn.send,
      onDone: () => unawaited(upstreamConn.close()),
      onError: (_) => unawaited(upstreamConn.close()),
    );
    final upToDown = upstreamConn.incoming.listen(
      connection.send,
      onDone: () => unawaited(connection.close()),
      onError: (_) => unawaited(connection.close()),
    );

    await Future.any([connection.done, upstreamConn.done]);
    await connection.close();
    await upstreamConn.close();
    await downToUp.cancel();
    await upToDown.cancel();
  }

  @override
  Future<void> stop() async {
    if (_ownsClient) _client.close();
  }

  Uri _targetUri(HubRequest request, Uri base) {
    final basePath = base.path.replaceAll(RegExp(r'/+$'), '');
    final path = '$basePath${_forwardPath(request)}';
    return base.replace(
      path: path.isEmpty ? '/' : path,
      query: request.uri.hasQuery ? request.uri.query : null,
    );
  }

  Uri _webSocketTarget(HubRequest request, Uri base) {
    final scheme = switch (base.scheme) {
      'https' || 'wss' => 'wss',
      _ => 'ws',
    };
    return _targetUri(request, base).replace(scheme: scheme);
  }

  String _forwardPath(HubRequest request) {
    var path = request.path;
    final strip = stripPrefix;
    if (strip != null && strip.isNotEmpty && path.startsWith(strip)) {
      path = path.substring(strip.length);
      if (!path.startsWith('/')) path = '/$path';
    }
    return path;
  }

  void _copyRequestHeaders(
    HubRequest request,
    Map<String, String> out,
    Uri target,
  ) {
    for (final entry in request.headers.entries) {
      if (_hopByHop.contains(entry.key) ||
          entry.key == 'host' ||
          entry.key == 'content-length') {
        continue;
      }
      out[entry.key] = entry.value;
    }
    // Otherwise `dart:io` asks for gzip, which this caller may not understand.
    out.putIfAbsent('accept-encoding', () => 'identity');
    out['host'] = target.hasPort
        ? '${target.host}:${target.port}'
        : target.host;
    _appendForwarded(request, out);
  }

  void _appendForwarded(HubRequest request, Map<String, String> out) {
    final remote = request.remoteAddress;
    if (remote != null) {
      final existing = out['x-forwarded-for'];
      out['x-forwarded-for'] = existing == null ? remote : '$existing, $remote';
    }
    out['x-forwarded-proto'] = request.protocol.isSecure
        ? 'https'
        : (request.protocol == TransportProtocol.ws ? 'ws' : 'http');
    out['x-forwarded-host'] = request.host;
  }

  Map<String, String> _webSocketForwardHeaders(HubRequest request) {
    final out = <String, String>{};
    const wsManaged = {
      'host',
      'connection',
      'upgrade',
      'sec-websocket-key',
      'sec-websocket-version',
      'sec-websocket-extensions',
      'sec-websocket-accept',
      'sec-websocket-protocol',
    };
    for (final entry in request.headers.entries) {
      if (_hopByHop.contains(entry.key) || wsManaged.contains(entry.key)) {
        continue;
      }
      out[entry.key] = entry.value;
    }
    _appendForwarded(request, out);
    return out;
  }

  Map<String, String> _filterResponseHeaders(Map<String, String> headers) {
    final out = <String, String>{};
    for (final entry in headers.entries) {
      final key = entry.key.toLowerCase();
      if (_hopByHop.contains(key)) continue;
      out[key] = entry.value;
    }
    return out;
  }
}
