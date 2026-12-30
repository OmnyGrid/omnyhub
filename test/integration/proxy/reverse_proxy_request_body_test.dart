@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:omnyhub/omnyhub.dart';
import 'package:test/test.dart';

/// Request bodies through [ProxyService], for every method. A `GET` may carry
/// one too, which search APIs such as Elasticsearch's use.
void main() {
  const patience = Duration(seconds: 10);
  late HttpServer upstream;
  late HttpClient client;
  late int port;
  // How the last request reached the upstream.
  late ({String method, String body, int length, bool chunked}) received;

  setUp(() async {
    // Plain `dart:io`: a hub would hide how the body was framed.
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      received = (
        method: request.method,
        body: await utf8.decodeStream(request),
        length: request.contentLength,
        chunked: request.headers.chunkedTransferEncoding,
      );
      await request.response.close();
    });
    final hub = OmnyHub(
      transports: [HttpTransport.http(address: '127.0.0.1', port: 0)],
    );
    await hub.registerService(
      ProxyService(
        Upstream.uri('http://127.0.0.1:${upstream.port}'),
        name: 'proxy',
      ),
    );
    await hub.start();
    addTearDown(hub.stop);
    port = hub.port!;
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await upstream.close(force: true);
  });

  /// Sends [body] in one piece per element and returns the status.
  Future<int> send(
    String method,
    List<String> body, {
    required bool announceLength,
  }) async {
    final request = await client.open(method, '127.0.0.1', port, '/search');
    if (announceLength) {
      request.contentLength = utf8.encode(body.join()).length;
    } else {
      request.headers.chunkedTransferEncoding = true;
    }
    for (final piece in body) {
      request.add(utf8.encode(piece));
      await request.flush();
    }
    final response = await request.close().timeout(patience);
    await response.drain<void>();
    return response.statusCode;
  }

  for (final method in ['GET', 'POST', 'PUT', 'PATCH', 'DELETE']) {
    for (final announceLength in [true, false]) {
      final how = announceLength ? 'with a length' : 'in chunks';
      test('$method passes on a body sent $how', () async {
        final status = await send(method, [
          '{"query":',
          '"é"}',
        ], announceLength: announceLength);
        expect(status, 200);
        expect(received.method, method);
        expect(received.body, '{"query":"é"}');
      });
    }
  }

  for (final method in ['GET', 'HEAD']) {
    test('$method without a body reaches the upstream without one', () async {
      final request = await client.open(method, '127.0.0.1', port, '/');
      final response = await request.close().timeout(patience);
      await response.drain<void>();
      expect(response.statusCode, 200);
      expect(received.body, isEmpty);
      // Some servers refuse a `GET` that announces a body, even an empty one.
      expect(received.chunked, isFalse);
      expect(received.length, lessThanOrEqualTo(0));
    });
  }
}
