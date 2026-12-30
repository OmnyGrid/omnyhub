@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:omnyhub/omnyhub.dart';
import 'package:test/test.dart';

/// The offer `dart:io` and Chromium clients send, the only one accepted.
const _supportedOffer = 'permessage-deflate; client_max_window_bits';

const _timeout = Duration(seconds: 10);

/// Echoes every message unchanged.
void _echo(Connection connection, HubRequest request) =>
    connection.incoming.listen(connection.send);

Future<HubResponse> _ok(HubRequest request) async => HubResponse.text('ok');

/// Binds a transport that echoes WebSocket messages, closed on tear-down.
Future<HttpTransport> _bind({
  required bool compression,
  ConnectionHandler onUpgrade = _echo,
  TlsProvider? tls,
  int maxMessageBytes = HttpTransport.defaultWebSocketMaxMessageBytes,
}) async {
  final transport = tls == null
      ? HttpTransport.http(
          address: '127.0.0.1',
          port: 0,
          webSocketCompression: compression,
          webSocketMaxMessageBytes: maxMessageBytes,
        )
      : HttpTransport.https(
          address: '127.0.0.1',
          port: 0,
          tls: tls,
          webSocketCompression: compression,
          webSocketMaxMessageBytes: maxMessageBytes,
        );
  await transport.bind(onRequest: _ok, onUpgrade: onUpgrade);
  addTearDown(() => transport.close(force: true));
  return transport;
}

/// A WebSocket client reduced to its bytes: performs the handshake with
/// [offer] as its extension header (none when `null`) and exposes the response
/// head, so a test sees exactly what the transport negotiated.
class _RawClient {
  _RawClient._(this._socket, this.head, this._bytes);

  final Socket _socket;

  /// The handshake response, lower-cased.
  final String head;

  final StreamIterator<Uint8List> _bytes;

  static Future<_RawClient> connect(
    int port, {
    String? offer,
    bool secure = false,
    String path = '/ws',
    String? host,
    List<String> headers = const [],
  }) async {
    final socket = secure
        ? await SecureSocket.connect(
            'localhost',
            port,
            onBadCertificate: (_) => true,
          )
        : await Socket.connect('127.0.0.1', port);
    addTearDown(socket.destroy);
    socket.write(
      [
        'GET $path HTTP/1.1',
        'Host: ${host ?? 'localhost:$port'}',
        'Connection: Upgrade',
        'Upgrade: websocket',
        'Sec-WebSocket-Version: 13',
        'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
        if (offer != null) 'Sec-WebSocket-Extensions: $offer',
        ...headers,
        '\r\n',
      ].join('\r\n'),
    );
    final bytes = StreamIterator(socket);
    final head = StringBuffer();
    while (!head.toString().contains('\r\n\r\n')) {
      if (!await bytes.moveNext().timeout(_timeout)) break;
      head.write(latin1.decode(bytes.current));
    }
    return _RawClient._(socket, head.toString().toLowerCase(), bytes);
  }

  /// The negotiated extensions, or `null` when the response names none.
  String? get extensions => RegExp(
    r'^sec-websocket-extensions: (.*)$',
    multiLine: true,
  ).firstMatch(head)?.group(1)?.trim();

  /// Sends one final client frame with [firstByte] (flags and opcode). The mask
  /// is all zeros, which leaves the payload as it is.
  void sendFrame(int firstByte, List<int> payload) {
    final length = payload.length;
    _socket.add([
      firstByte,
      if (length < 126) ...[
        0x80 | length,
      ] else ...[
        0x80 | 126,
        length >> 8,
        length & 0xff,
      ],
      0, 0, 0, 0, //
      ...payload,
    ]);
  }

  /// Completes once the server has closed the connection.
  Future<void> get closed async {
    try {
      while (await _bytes.moveNext().timeout(_timeout)) {}
    } on SocketException {
      // A reset is a close too.
    }
  }
}

/// [data] as the payload of a compressed WebSocket message (RFC 7692 §7.2.1):
/// raw DEFLATE, sync-flushed, without the trailing `00 00 ff ff`.
List<int> _deflateMessage(List<int> data) {
  final filter = RawZLibFilter.deflateFilter(raw: true)
    ..process(data, 0, data.length);
  final out = <int>[];
  for (var chunk = filter.processed(); chunk != null;) {
    out.addAll(chunk);
    chunk = filter.processed();
  }
  return out.sublist(0, out.length - 4);
}

/// Forwards one connection at a time to [port], counting each direction.
class _CountingProxy {
  _CountingProxy._(this._server);

  final ServerSocket _server;
  int toServer = 0;
  int toClient = 0;

  int get port => _server.port;

  static Future<_CountingProxy> start(int port) async {
    final proxy = _CountingProxy._(await ServerSocket.bind('127.0.0.1', 0));
    addTearDown(proxy._server.close);
    proxy._server.listen((client) async {
      final server = await Socket.connect('127.0.0.1', port);
      addTearDown(client.destroy);
      addTearDown(server.destroy);
      client.listen((data) {
        proxy.toServer += data.length;
        server.add(data);
      }, onDone: server.destroy);
      server.listen((data) {
        proxy.toClient += data.length;
        client.add(data);
      }, onDone: client.destroy);
    });
    return proxy;
  }
}

StaticTls _localhostTls() => StaticTls.files(
  'test/support/certs/localhost.crt',
  'test/support/certs/localhost.key',
);

/// Serves [_localhostTls] through the transport's SNI listener.
class _SniTls implements TlsProvider, SniTlsProvider {
  final SecurityContext _context = _localhostTls().securityContext();

  @override
  bool get supportsSni => true;

  @override
  SecurityContext? get defaultContext => _context;

  @override
  SecurityContext? contextFor(String? host) => _context;

  @override
  SecurityContext securityContext() => _context;

  @override
  Middleware? get challengeMiddleware => null;

  @override
  bool get hotReloadable => false;

  @override
  Future<void> provision() async {}

  @override
  Future<bool> maybeRenew() async => false;
}

void main() {
  group('negotiation', () {
    test('http and https have the same defaults, as documented', () {
      for (final transport in [
        HttpTransport.http(port: 0),
        HttpTransport.https(port: 0, tls: _localhostTls()),
      ]) {
        final name = transport.protocol.name;
        expect(transport.webSocketCompression, isFalse, reason: name);
        expect(
          transport.webSocketMaxMessageBytes,
          8 * 1024 * 1024,
          reason: name,
        );
      }
    });

    test('is off by default', () async {
      final transport = HttpTransport.http(address: '127.0.0.1', port: 0);
      expect(transport.webSocketCompression, isFalse);
      await transport.bind(onRequest: _ok, onUpgrade: _echo);
      addTearDown(() => transport.close(force: true));
      final client = await _RawClient.connect(
        transport.port,
        offer: _supportedOffer,
      );
      expect(client.head, startsWith('http/1.1 101'));
      expect(client.extensions, isNull);
    });

    test('accepts the offer dart:io and Chromium send', () async {
      final transport = await _bind(compression: true);
      final client = await _RawClient.connect(
        transport.port,
        offer: _supportedOffer,
      );
      expect(client.head, startsWith('http/1.1 101'));
      expect(client.extensions, startsWith('permessage-deflate'));
    });

    // dart:io would answer each of these with parameters the client did not
    // offer, or ignore ones it requires, and a strict client would then fail
    // the connection. They must connect uncompressed instead.
    for (final offer in <String?>[
      null,
      'permessage-deflate',
      'permessage-deflate; client_max_window_bits=10',
      'permessage-deflate; server_max_window_bits=8; client_max_window_bits',
      'permessage-deflate; server_max_window_bits=99; client_max_window_bits',
      'permessage-deflate; server_max_window_bits=010; client_max_window_bits',
      'permessage-deflate; server_no_context_takeover; '
          'client_no_context_takeover',
      'x-webkit-deflate-frame',
    ]) {
      test('connects uncompressed for: ${offer ?? 'no offer'}', () async {
        final transport = await _bind(compression: true);
        final client = await _RawClient.connect(transport.port, offer: offer);
        expect(client.head, startsWith('http/1.1 101'));
        expect(client.extensions, isNull);
      });
    }

    test('a malformed host is answered, not left hanging', () async {
      final transport = await _bind(compression: true);
      final client = await _RawClient.connect(
        transport.port,
        offer: _supportedOffer,
        host: '[bad',
      );
      expect(client.head, startsWith('http/1.1 4'));
    });

    test('a malformed upgrade is still answered by shelf', () async {
      final transport = await _bind(compression: true);
      final response = await http.get(
        Uri.parse('http://127.0.0.1:${transport.port}/ws'),
        headers: {
          'connection': 'upgrade',
          'upgrade': 'websocket',
          'sec-websocket-extensions': _supportedOffer,
        },
      );
      expect(response.statusCode, 400);
    });
  });

  group('messages', () {
    final samples = <String, Message>{
      'text': const TextMessage('héllo'),
      'empty text': const TextMessage(''),
      'binary': BinaryMessage(const [0xff, 0x00, 0xfe, 0x80]),
      'empty binary': BinaryMessage(const []),
      'large binary': BinaryMessage(
        Uint8List.fromList(
          List.generate(200 * 1024, (i) => (i * 31 + i ~/ 7) & 0xff),
        ),
      ),
    };

    Future<void> roundTripAll(WebSocketConnection connection) async {
      final incoming = StreamIterator(connection.incoming);
      for (final MapEntry(key: name, value: message) in samples.entries) {
        connection.send(message);
        expect(await incoming.moveNext().timeout(_timeout), isTrue);
        expect(incoming.current, message, reason: name);
      }
      await connection.close();
    }

    test('round-trip over ws', () async {
      final transport = await _bind(compression: true);
      await roundTripAll(
        await WebSocketConnection.connect(
          Uri.parse('ws://127.0.0.1:${transport.port}/ws'),
        ),
      );
    });

    test('round-trip over wss, also after a rebind', () async {
      final transport = await _bind(compression: true, tls: _localhostTls());
      Future<WebSocketConnection> connect() => WebSocketConnection.connect(
        Uri.parse('wss://127.0.0.1:${transport.port}/ws'),
        onBadCertificate: (_, _, _) => true,
      );
      final beforeRebind = await connect();
      await transport.rebind();
      await roundTripAll(beforeRebind);
      await roundTripAll(await connect());
      final raw = await _RawClient.connect(
        transport.port,
        offer: _supportedOffer,
        secure: true,
      );
      expect(raw.extensions, startsWith('permessage-deflate'));
    }, tags: ['tls']);

    test('round-trip through the SNI listener', () async {
      final transport = await _bind(compression: true, tls: _SniTls());
      final raw = await _RawClient.connect(
        transport.port,
        offer: _supportedOffer,
        secure: true,
      );
      expect(raw.extensions, startsWith('permessage-deflate'));
      // Closed properly: with or without compression, a client that vanishes
      // makes multi_domain_secure_server 1.0.17 throw an unhandled StateError.
      raw.sendFrame(0x88, const []);
      await raw.closed;
      await roundTripAll(
        await WebSocketConnection.connect(
          Uri.parse('wss://localhost:${transport.port}/ws'),
          onBadCertificate: (_, _, _) => true,
        ),
      );
    }, tags: ['tls']);

    test('compression shrinks both directions', () async {
      final message = TextMessage('drwxr-xr-x 5 user staff 160 dir\n' * 1000);

      Future<(int, int)> bytesOnTheWire({required bool compression}) async {
        final transport = await _bind(compression: compression);
        final proxy = await _CountingProxy.start(transport.port);
        final connection = await WebSocketConnection.connect(
          Uri.parse('ws://127.0.0.1:${proxy.port}/ws'),
        );
        final echoed = connection.incoming.first;
        connection.send(message);
        expect(await echoed.timeout(_timeout), message);
        await connection.close();
        return (proxy.toServer, proxy.toClient);
      }

      final plain = await bytesOnTheWire(compression: false);
      final compressed = await bytesOnTheWire(compression: true);
      expect(plain.$1, greaterThan(message.data.length));
      expect(plain.$2, greaterThan(message.data.length));
      expect(compressed.$1, lessThan(message.data.length ~/ 10));
      expect(compressed.$2, lessThan(message.data.length ~/ 10));
    });
  });

  group('the message limit', () {
    const limit = 16 * 1024;

    /// Sends [frame] on a compressed connection, then checks that only that
    /// connection was closed and that no message was delivered.
    Future<void> expectRejected(void Function(_RawClient client) send) async {
      final delivered = <Message>[];
      final transport = await _bind(
        compression: true,
        maxMessageBytes: limit,
        onUpgrade: (connection, _) => connection.incoming.listen((message) {
          delivered.add(message);
          connection.send(message);
        }),
      );
      final client = await _RawClient.connect(
        transport.port,
        offer: _supportedOffer,
      );
      send(client);
      await client.closed;
      expect(delivered, isEmpty);

      // The listener is unharmed.
      final next = await WebSocketConnection.connect(
        Uri.parse('ws://127.0.0.1:${transport.port}/ws'),
      );
      final echoed = next.incoming.first;
      next.send(const TextMessage('still here'));
      expect(await echoed.timeout(_timeout), const TextMessage('still here'));
      await next.close();
    }

    test('rejects a small message that inflates past it', () async {
      final bomb = _deflateMessage(Uint8List(4 * 1024 * 1024));
      expect(bomb.length, lessThan(limit));
      await expectRejected((client) => client.sendFrame(0xc2, bomb));
    });

    test('rejects an uncompressed frame past it', () async {
      await expectRejected(
        (client) => client.sendFrame(0x82, Uint8List(limit + 1)),
      );
    });

    test('corrupt compressed data closes only that connection', () async {
      await expectRejected(
        (client) => client.sendFrame(0xc2, List.filled(32, 0xff)),
      );
    });

    test('rejects fragments that add up to more', () async {
      final half = Uint8List(limit ~/ 2 + 1);
      await expectRejected(
        (client) => client
          ..sendFrame(0x02, half) // binary, more to come
          ..sendFrame(0x80, half), // the last part
      );
    });

    test('counts text in bytes', () async {
      final text = utf8.encode('é' * (limit ~/ 2 + 1));
      await expectRejected(
        (client) => client
          ..sendFrame(0x01, text.sublist(0, limit))
          ..sendFrame(0x80, text.sublist(limit)),
      );
    });

    /// A client that has sent [count] messages of [limit] bytes each, and the
    /// server's side of its connection, which has not read any of them.
    Future<(WebSocketConnection, Connection)> unreadMessages(int count) async {
      final accepted = Completer<Connection>();
      final transport = await _bind(
        compression: true,
        maxMessageBytes: limit,
        onUpgrade: (connection, _) => accepted.complete(connection),
      );
      final client = await WebSocketConnection.connect(
        Uri.parse('ws://127.0.0.1:${transport.port}/ws'),
      );
      for (var i = 0; i < count; i++) {
        client.send(BinaryMessage(Uint8List(limit)..[0] = i & 0xff));
      }
      final server = await accepted.future.timeout(_timeout);
      // Long enough for the limit to be reached.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      return (client, server);
    }

    test('messages read late all arrive, in order', () async {
      final (client, server) = await unreadMessages(2000);
      final firstBytes = await server.incoming
          .take(2000)
          .map((message) => (message as BinaryMessage).data.first)
          .toList()
          .timeout(_timeout);
      expect(firstBytes, [for (var i = 0; i < 2000; i++) i & 0xff]);
      await client.close();
    });

    test('a close gets through although messages wait', () async {
      final (client, server) = await unreadMessages(2000);
      final watch = Stopwatch()..start();
      await server.close(WsCloseCodes.forbidden, 'no').timeout(_timeout);
      await client.done.timeout(_timeout);
      // dart:io gives up on an unanswered close after 5 seconds.
      expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
    });

    test('accepts a message exactly at it', () async {
      final transport = await _bind(compression: true, maxMessageBytes: limit);
      final connection = await WebSocketConnection.connect(
        Uri.parse('ws://127.0.0.1:${transport.port}/ws'),
      );
      final message = BinaryMessage(Uint8List(limit));
      final echoed = connection.incoming.first;
      connection.send(message);
      expect(await echoed.timeout(_timeout), message);
      await connection.close();
    });
  });

  group('the request handed over', () {
    test('is the same with and without compression', () async {
      Future<Map<String, Object?>> describe({required bool compression}) async {
        final received = Completer<Map<String, Object?>>();
        final transport = await _bind(
          compression: compression,
          onUpgrade: (connection, request) => received.complete({
            'method': request.method,
            'path': request.path,
            'query': request.uri.queryParameters,
            'uriScheme': request.uri.scheme,
            'protocol': request.protocol,
            'remote': request.remoteAddress,
            'connectionRemote': connection.remoteAddress,
            'isUpgrade': request.isWebSocketUpgrade,
            // The port differs between the two transports.
            'headers': {...request.headers}..remove('host'),
          }),
        );
        await _RawClient.connect(
          transport.port,
          offer: _supportedOffer,
          path: '/ws/a?x=1&y=two',
          headers: ['X-Multi: one', 'X-Multi: two', 'Authorization: Bearer t'],
        );
        return received.future.timeout(_timeout);
      }

      final plain = await describe(compression: false);
      final compressed = await describe(compression: true);
      expect(compressed, plain);
      expect(compressed['remote'], '127.0.0.1');
      expect(compressed['path'], '/ws/a');
    });

    test('an unauthorized upgrade closes with the same code', () async {
      Future<int?> closeCode({required bool compression}) async {
        final hub = OmnyHub(
          transports: [
            HttpTransport.http(
              address: '127.0.0.1',
              port: 0,
              webSocketCompression: compression,
            ),
          ],
          authenticator: BearerTokenAuthenticator({'ok': Principal(id: 'u')}),
        );
        await hub.start();
        addTearDown(hub.stop);
        final socket = await WebSocket.connect(
          'ws://127.0.0.1:${hub.port}/',
          headers: {'authorization': 'Bearer wrong'},
        );
        await socket.drain<void>().timeout(_timeout);
        return socket.closeCode;
      }

      final plain = await closeCode(compression: false);
      expect(plain, WsCloseCodes.unauthorized);
      expect(await closeCode(compression: true), plain);
    });
  });
}
