import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:multi_domain_secure_server/multi_domain_secure_server.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_web_socket/shelf_web_socket.dart';

import '../core/transport_protocol.dart';
import '../http/handler.dart';
import '../http/hub_request.dart';
import '../http/hub_response.dart';
import '../shared/errors/hub_exception.dart';
import 'compressed_web_socket_connection.dart';
import 'tls/tls_provider.dart';
import 'transport.dart';
import 'web_socket_connection.dart';

/// A [Transport] built on `shelf` + `shelf_web_socket`.
///
/// Serves plaintext HTTP (`http`/`ws`) or, with a [TlsProvider], TLS
/// (`https`/`wss`). WebSocket upgrades are handled on the same listener as
/// ordinary requests, so a single port carries both request/response services
/// and WebSocket services.
class HttpTransport implements Transport {
  @override
  final Object address;

  final int _requestedPort;

  /// The TLS material provider, or `null` for a plaintext listener.
  final TlsProvider? tls;

  final bool _secure;

  /// Whether WebSocket connections are compressed (`permessage-deflate`,
  /// RFC 7692) when the client offers it the way `dart:io` and Chromium do.
  ///
  /// Compression is negotiated per connection. A client that does not offer it,
  /// or offers it with parameters `dart:io` cannot honour, is served
  /// uncompressed, exactly as when this is `false`. `dart:io` fixes the
  /// compression level (zlib level 6).
  final bool webSocketCompression;

  /// The largest message accepted on a *compressed* WebSocket connection,
  /// measured after decompression; a larger one closes the connection.
  ///
  /// Without a limit, a few kilobytes from a client that has not authenticated
  /// yet could inflate to gigabytes. For the same reason, such a connection
  /// stops reading while more than this waits to be read by the service. What
  /// arrived with the message that crossed the limit still comes in, so a
  /// connection can hold some multiple of it. Uncompressed connections are not
  /// limited: there a client has to send every byte itself.
  ///
  /// Raise it if clients send larger messages, knowing that `dart:io` briefly
  /// takes several times the size of a message to decompress it.
  final int webSocketMaxMessageBytes;

  /// The default [webSocketMaxMessageBytes] (8 MiB).
  static const int defaultWebSocketMaxMessageBytes = 8 * 1024 * 1024;

  HttpServer? _server;
  MultiDomainSecureServer? _sniServer;
  HubRequestHandler? _onRequest;
  ConnectionHandler? _onUpgrade;

  HttpTransport._({
    required this.address,
    required int port,
    required this._secure,
    required this.webSocketCompression,
    required this.webSocketMaxMessageBytes,
    this.tls,
  }) : _requestedPort = port;

  /// A plaintext HTTP/WS transport bound to [address]:[port]. Pass `port: 0`
  /// for an ephemeral port.
  ///
  /// [webSocketCompression] compresses WebSocket connections whose client
  /// offers it; [webSocketMaxMessageBytes] limits messages on those.
  factory HttpTransport.http({
    Object address = '0.0.0.0',
    required int port,
    bool webSocketCompression = false,
    int webSocketMaxMessageBytes = defaultWebSocketMaxMessageBytes,
  }) => HttpTransport._(
    address: address,
    port: port,
    secure: false,
    webSocketCompression: webSocketCompression,
    webSocketMaxMessageBytes: webSocketMaxMessageBytes,
  );

  /// A TLS HTTPS/WSS transport bound to [address]:[port], using [tls] for
  /// certificate material.
  ///
  /// [webSocketCompression] compresses WebSocket connections whose client
  /// offers it; [webSocketMaxMessageBytes] limits messages on those.
  factory HttpTransport.https({
    Object address = '0.0.0.0',
    required int port,
    required TlsProvider tls,
    bool webSocketCompression = false,
    int webSocketMaxMessageBytes = defaultWebSocketMaxMessageBytes,
  }) => HttpTransport._(
    address: address,
    port: port,
    secure: true,
    tls: tls,
    webSocketCompression: webSocketCompression,
    webSocketMaxMessageBytes: webSocketMaxMessageBytes,
  );

  @override
  TransportProtocol get protocol =>
      _secure ? TransportProtocol.https : TransportProtocol.http;

  @override
  bool get isSecure => _secure;

  @override
  bool get isBound => _server != null;

  @override
  int get port => _server?.port ?? _requestedPort;

  @override
  Future<void> bind({
    required HubRequestHandler onRequest,
    ConnectionHandler? onUpgrade,
  }) async {
    if (_server != null) {
      throw const TransportException('Transport is already bound');
    }
    _onRequest = onRequest;
    _onUpgrade = onUpgrade;
    await _bindOn(_requestedPort);
  }

  Future<void> _bindOn(int port) async {
    final provider = tls;
    final SniTlsProvider? sni = (_secure && provider is SniTlsProvider)
        ? provider as SniTlsProvider
        : null;
    try {
      if (sni != null && sni.supportsSni) {
        await _bindSni(sni, port);
      } else {
        final server = _secure
            ? await HttpServer.bindSecure(
                address,
                port,
                provider!.securityContext(),
                shared: true,
              )
            : await HttpServer.bind(address, port, shared: true);
        _serveRequests(server);
        _server = server;
      }
    } on TransportException {
      rethrow;
    } on Object catch (e) {
      throw TransportException('Failed to bind ${protocol.name}: $e');
    }
  }

  /// Binds an SNI-aware TLS listener that selects (and may provision on demand)
  /// a certificate per requested host via [SniTlsProvider.contextFor].
  Future<void> _bindSni(SniTlsProvider provider, int port) async {
    final defaultContext = provider.defaultContext;
    final sniServer = await MultiDomainSecureServer.bind(
      address,
      port,
      shared: true,
      // Require SNI only when there is no default certificate to fall back to.
      requiresHandshakesWithHostname: defaultContext == null,
      defaultSecureContext: defaultContext,
      securityContextResolver: provider.contextFor,
    );
    final httpServer = sniServer.asHttpServer();
    _serveRequests(httpServer);
    _sniServer = sniServer;
    _server = httpServer;
  }

  /// Rebinds the listener with a freshly built [SecurityContext] (used when a
  /// certificate is renewed) **without dropping live connections**: a fresh
  /// `shared` listener is bound on the same port with the new certificate, then
  /// the old listener is drained gracefully (`force: false`) so in-flight
  /// connections finish on the old certificate while new ones use the renewed
  /// one.
  Future<void> rebind() async {
    if (_server == null || _onRequest == null) return;
    final port = _server!.port;
    final oldServer = _server;
    final oldSni = _sniServer;
    _server = null;
    _sniServer = null;
    await _bindOn(port);
    if (oldServer != null) unawaited(oldServer.close(force: false));
    if (oldSni != null) unawaited(oldSni.close());
  }

  @override
  Future<void> close({bool force = false}) async {
    final server = _server;
    final sniServer = _sniServer;
    _server = null;
    _sniServer = null;
    if (server != null) await server.close(force: force);
    if (sniServer != null) await sniServer.close();
  }

  /// Serves [requests] through shelf, like `shelf_io.serveRequests`, with one
  /// correction to `dart:io`'s defaults.
  ///
  /// `dart:io` pre-sets `Content-Type: text/plain; charset=utf-8` on every
  /// response (dart-lang/sdk#64442), and shelf only ever adds headers. A
  /// `204 No Content` or `304 Not Modified` has no content, so that default is
  /// removed unless the handler set a type itself. On a `304` it is actively
  /// harmful: caches merge a `304`'s fields into the stored response, so a
  /// relayed `304` labelled `text/plain` would relabel a cached `text/html`
  /// page.
  ///
  /// A body that fails while it is sent (an upstream that breaks off, or a wrong
  /// `Content-Length`) ends that connection. The status is sent by then, so this
  /// is how the client learns of it. Uncaught, the error would end the process.
  ///
  /// WebSocket upgrades that will be compressed skip shelf: see
  /// [_upgradeCompressed].
  void _serveRequests(Stream<HttpRequest> requests) {
    requests.listen((io) async {
      final onUpgrade = _onUpgrade;
      if (webSocketCompression &&
          onUpgrade != null &&
          WebSocketTransformer.isUpgradeRequest(io) &&
          _offersSupportedCompression(io)) {
        unawaited(_upgradeCompressed(io, onUpgrade));
        return;
      }
      try {
        await shelf_io.handleRequest(io, (request) async {
          final response = await _handle(request);
          final status = response.statusCode;
          if ((status == 204 || status == 304) &&
              !response.headers.containsKey(HttpHeaders.contentTypeHeader)) {
            io.response.headers.removeAll(HttpHeaders.contentTypeHeader);
          }
          return response;
        });
      } on Object catch (e) {
        // Where shelf reports the errors of handlers too.
        stderr.writeln('Response to ${io.method} ${io.uri.path} failed: $e');
      }
    });
  }

  /// The one compression offer `dart:io` negotiates correctly, and the one that
  /// `dart:io` and Chromium clients send.
  static final RegExp _supportedCompressionOffer = RegExp(
    r'^\s*permessage-deflate\s*;\s*client_max_window_bits\s*$',
  );

  /// Whether [io] offers compression in a form `dart:io` can accept without
  /// breaking the client. Used by [_serveRequests] to pick the upgrade path.
  ///
  /// `dart:io` answers *every* `permessage-deflate` offer with
  /// `client_max_window_bits=15`, and ignores `server_no_context_takeover`.
  /// RFC 7692 forbids both unless they match the offer, so a strict client that
  /// offered anything else would fail a connection that works uncompressed. It
  /// also accepts window sizes zlib rejects. Any other offer is therefore
  /// declined, which every client must tolerate.
  static bool _offersSupportedCompression(HttpRequest io) {
    final offers = io.headers['sec-websocket-extensions'];
    return offers != null &&
        offers.length == 1 &&
        _supportedCompressionOffer.hasMatch(offers.single);
  }

  /// Upgrades [io] to a compressed WebSocket and hands it to [onUpgrade]. Used
  /// by [_serveRequests].
  ///
  /// This bypasses shelf because `shelf_web_socket` cannot compress: it writes
  /// its own handshake and wraps the socket with [WebSocket.fromUpgradedSocket],
  /// which has no way to receive negotiated compression. Only
  /// [WebSocketTransformer.upgrade] both negotiates and enables it.
  Future<void> _upgradeCompressed(
    HttpRequest io,
    ConnectionHandler onUpgrade,
  ) async {
    final WebSocket webSocket;
    final HubRequest hubRequest;
    try {
      // Built first: the upgrade detaches the socket, and with it goes the
      // connection info the remote address is read from.
      hubRequest = _ioUpgradeToHubRequest(io);
      webSocket = await WebSocketTransformer.upgrade(
        io,
        maxPayloadLength: webSocketMaxMessageBytes,
      );
    } on Object {
      // Either the request is malformed (e.g. its `Host`), which shelf would
      // answer with an error too, or the client left during the handshake.
      try {
        io.response.statusCode = HttpStatus.badRequest;
        await io.response.close();
      } on Object {
        // The client is gone: there is nobody to answer.
      }
      return;
    }
    await onUpgrade(
      CompressedWebSocketConnection(
        webSocket,
        maxMessageBytes: webSocketMaxMessageBytes,
        remoteAddress: hubRequest.remoteAddress,
      ),
      hubRequest,
    );
  }

  /// The [HubRequest] for the upgrade request [io], equal to what
  /// [_toHubRequest] builds from shelf's view of it. Used by
  /// [_upgradeCompressed], which has no shelf request.
  HubRequest _ioUpgradeToHubRequest(HttpRequest io) {
    final headers = <String, String>{};
    // Repeated headers are joined with a comma, as shelf does.
    io.headers.forEach((name, values) => headers[name] = values.join(','));
    return HubRequest(
      method: io.method,
      uri: io.requestedUri,
      protocol: _protocolFor(upgrade: true),
      headers: headers,
      remoteAddress: _addressOrNull(() => io.connectionInfo),
    );
  }

  Future<shelf.Response> _handle(shelf.Request request) async {
    final isUpgrade = _isWebSocketUpgrade(request);
    final onUpgrade = _onUpgrade;

    if (isUpgrade && onUpgrade != null) {
      final hubRequest = _toHubRequest(request, upgrade: true);
      final wsHandler = webSocketHandler((channel, _) {
        onUpgrade(
          WebSocketConnection.fromChannel(
            channel,
            remoteAddress: hubRequest.remoteAddress,
          ),
          hubRequest,
        );
      });
      return await Future.sync(() => wsHandler(request));
    }

    final hubRequest = _toHubRequest(request, upgrade: false);
    try {
      final response = await _onRequest!(hubRequest);
      return _toShelfResponse(response);
    } on HubException catch (e) {
      return _toShelfResponse(HubResponse.error(e));
    } on Object catch (_) {
      return _toShelfResponse(
        HubResponse.error(const TransportException('Internal server error')),
      );
    }
  }

  /// The protocol a request is reported as: `ws`/`wss` for an [upgrade].
  TransportProtocol _protocolFor({required bool upgrade}) => upgrade
      ? (_secure ? TransportProtocol.wss : TransportProtocol.ws)
      : (_secure ? TransportProtocol.https : TransportProtocol.http);

  HubRequest _toHubRequest(shelf.Request request, {required bool upgrade}) {
    return HubRequest(
      method: request.method,
      uri: request.requestedUri,
      protocol: _protocolFor(upgrade: upgrade),
      headers: request.headers,
      remoteAddress: remoteAddressOf(request),
      body: upgrade ? null : request.read(),
    );
  }

  /// Renders a [HubResponse] onto shelf.
  ///
  /// The body is handed over as a stream, never buffered here. But `dart:io`
  /// buffers *output*: it holds written bytes until an 8 KiB buffer fills or the
  /// response closes, which would strand the small events of a live stream.
  /// `shelf.io.buffer_output` is the only lever that disables it, so a response
  /// asking not to be buffered is translated into that context key. Buffered
  /// responses pass `null` — shelf's own default — and so are unchanged.
  shelf.Response _toShelfResponse(HubResponse response) => shelf.Response(
    response.statusCode,
    body: response.read(),
    headers: response.headers,
    context: response.bufferOutput
        ? null
        : const {'shelf.io.buffer_output': false},
  );

  static bool _isWebSocketUpgrade(shelf.Request request) {
    final upgrade = request.headers['upgrade']?.toLowerCase();
    final connection = request.headers['connection']?.toLowerCase();
    return upgrade == 'websocket' && (connection?.contains('upgrade') ?? false);
  }

  /// The client's address, or `null` if it is unknown.
  ///
  /// Since shelf 1.4.3 the connection info is read from the socket lazily, on
  /// first access, and throws a [StateError] if the client has already
  /// disconnected. That is an unknown address, not a handler failure.
  @visibleForTesting
  static String? remoteAddressOf(shelf.Request request) {
    final info = request.context['shelf.io.connection_info'];
    return _addressOrNull(() => info is HttpConnectionInfo ? info : null);
  }

  /// The remote address in the info [read] returns, or `null` when there is
  /// none or the client has already disconnected (a [StateError], see
  /// [remoteAddressOf]). Shared by both upgrade paths.
  static String? _addressOrNull(HttpConnectionInfo? Function() read) {
    try {
      return read()?.remoteAddress.address;
    } on StateError {
      return null;
    }
  }
}
