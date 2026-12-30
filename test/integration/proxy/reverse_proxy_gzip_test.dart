@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:omnyhub/omnyhub.dart';
import 'package:test/test.dart';

/// Compressed responses through [ProxyService]: what arrives has to match its
/// headers, whatever client the proxy uses.
void main() {
  const patience = Duration(seconds: 10);
  final page = 'some words to compress. ' * 500;
  final packed = gzip.encode(utf8.encode(page));

  late HttpServer upstream;
  late HttpClient rawClient;
  // The `Accept-Encoding` that the upstream got last.
  String? askedFor;

  setUp(() async {
    rawClient = HttpClient()..autoUncompress = false;
    // Plain `dart:io`, to control each header.
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      askedFor = request.headers.value('accept-encoding');
      final response = request.response;
      final compress = askedFor!.contains('gzip');
      final body = compress ? packed : utf8.encode(page);
      if (compress) response.headers.set('content-encoding', 'gzip');
      switch (request.uri.path) {
        case '/length':
          response.contentLength = body.length;
        case '/single-bytes':
          // The start of the body does not arrive in one piece.
          response.bufferOutput = false;
          for (final byte in body.take(3)) {
            response.add([byte]);
            await response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          response.add(body.sublist(3));
          await response.close();
          return;
        case '/unchanged':
          response.statusCode = HttpStatus.notModified;
          await response.close();
          return;
        case '/breaks-off':
          response.contentLength = body.length;
          (await response.detachSocket()).destroy();
          return;
      }
      if (request.method != 'HEAD') response.add(body);
      await response.close();
    });
  });

  tearDown(() async {
    rawClient.close(force: true);
    await upstream.close(force: true);
  });

  /// Starts a hub that proxies everything with [client]; returns its port.
  Future<int> startProxy(http.Client? client) async {
    final hub = OmnyHub(
      transports: [HttpTransport.http(address: '127.0.0.1', port: 0)],
    );
    await hub.registerService(
      ProxyService(
        Upstream.uri('http://127.0.0.1:${upstream.port}'),
        name: 'proxy',
        client: client,
      ),
    );
    await hub.start();
    addTearDown(hub.stop);
    return hub.port!;
  }

  Future<(HttpHeaders, Uint8List)> fetch(
    int port,
    String path, {
    String method = 'GET',
    String? accept,
  }) async {
    final request = await rawClient.open(method, '127.0.0.1', port, path);
    // `dart:io` adds `gzip` by itself.
    request.headers.removeAll('accept-encoding');
    if (accept != null) request.headers.set('accept-encoding', accept);
    final response = await request.close().timeout(patience);
    final body = BytesBuilder(copy: false);
    await response.forEach(body.add).timeout(patience);
    return (response.headers, body.takeBytes());
  }

  final clients = <String, http.Client Function()?>{
    'its own client': null,
    'a client that decompresses': http.Client.new,
    'a client that does not': () =>
        IOClient(HttpClient()..autoUncompress = false),
  };
  for (final MapEntry(key: name, value: create) in clients.entries) {
    group('with $name', () {
      late int port;
      setUp(() async {
        final client = create?.call();
        if (client != null) addTearDown(client.close);
        port = await startProxy(client);
      });

      for (final path in ['/length', '/chunked', '/single-bytes']) {
        test('$path: the body matches its headers', () async {
          for (final accept in ['gzip', 'identity', null]) {
            final (headers, body) = await fetch(port, path, accept: accept);
            final gzipped = headers.value('content-encoding') == 'gzip';
            expect(
              utf8.decode(gzipped ? gzip.decode(body) : body),
              page,
              reason: '$accept',
            );
            final length = headers.value('content-length');
            if (length != null) expect(length, '${body.length}');
            // Only what the caller understands, and compressed if possible.
            expect(
              gzipped,
              accept == 'gzip' && name != 'a client that decompresses',
              reason: '$accept',
            );
            expect(askedFor, accept ?? 'identity');
          }
        });
      }

      test('HEAD keeps the headers of the compressed body', () async {
        final (headers, body) = await fetch(
          port,
          '/length',
          method: 'HEAD',
          accept: 'gzip',
        );
        expect(body, isEmpty);
        expect(headers.value('content-encoding'), 'gzip');
        expect(headers.value('content-length'), '${packed.length}');
      });

      test('304 keeps the encoding of what the caller has stored', () async {
        final (headers, body) = await fetch(port, '/unchanged', accept: 'gzip');
        expect(body, isEmpty);
        expect(headers.value('content-encoding'), 'gzip');
      });

      test('an upstream that breaks off is an error, not a page', () async {
        // Without a look at the body, the status was already passed on.
        Object? outcome;
        try {
          final request = await rawClient.get('127.0.0.1', port, '/breaks-off');
          final response = await request.close().timeout(patience);
          await response.drain<void>().timeout(patience);
          outcome = response.statusCode;
        } on IOException catch (e) {
          // An [HttpException] or a [SocketException], as the platform has it.
          outcome = e;
        }
        expect(
          outcome,
          name == 'its own client' ? isA<IOException>() : HttpStatus.badGateway,
        );
        // The proxy itself goes on.
        final (_, body) = await fetch(port, '/length', accept: 'identity');
        expect(utf8.decode(body), page);
      });

      test('an ordinary client reads the page', () async {
        final response = await http
            .get(Uri.parse('http://127.0.0.1:$port/length'))
            .timeout(patience);
        expect(utf8.decode(response.bodyBytes), page);
      });
    });
  }
}
