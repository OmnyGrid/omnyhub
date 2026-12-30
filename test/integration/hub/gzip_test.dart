@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:omnyhub/omnyhub.dart';
import 'package:test/test.dart';

const String _app = 'https://app.test';
const Duration _patience = Duration(seconds: 10);

/// Gzip on a real hub, over real sockets, with the clients people use.
void main() {
  late OmnyHub hub;
  late HttpTransport transport;
  late HttpClient rawClient;
  late StreamController<SseEvent> events;
  final page = 'some words to compress. ' * 500;

  setUp(() async {
    events = StreamController<SseEvent>();
    transport = HttpTransport.http(address: '127.0.0.1', port: 0);
    hub = OmnyHub(
      transports: [transport],
      outerMiddleware: [
        cors(allowedOrigins: [_app]),
      ],
      middleware: [gzipResponses()],
    );
    await hub.registerService(
      RouterService(name: 'site')
        ..all(
          '/page',
          (r, p) async => HubResponse.text(
            page,
            headers: {'cache-control': 'public, max-age=60', 'etag': '"v1"'},
          ),
        )
        ..get(
          '/file',
          (r, p) async => gzipBytesResponse(r, utf8.encode(page), path: 'a.md'),
        )
        ..get(
          '/events',
          (r, p) async => sseResponse(
            events.stream,
            // The response starts with its first bytes, here a keep-alive.
            keepAlive: const Duration(milliseconds: 50),
          ),
        )
        ..put('/upload', (r, p) async {
          final body = await r.readDecodedBytes(maxLength: 100000);
          return HubResponse.json({'length': body.length});
        }),
    );
    await hub.start();
    // Shows what is on the wire; other clients decompress by themselves.
    rawClient = HttpClient()..autoUncompress = false;
  });

  tearDown(() async {
    rawClient.close(force: true);
    await hub.stop();
    if (!events.isClosed) unawaited(events.close());
  });

  Uri url(String path) => Uri.parse('http://127.0.0.1:${transport.port}$path');

  /// Sends one request that shows the body as it came over the wire.
  Future<(HttpClientResponse, Uint8List)> fetch(
    String path, {
    String method = 'GET',
    Map<String, String> headers = const {},
    List<int> body = const [],
    int? port,
  }) async {
    final request = await rawClient.openUrl(
      method,
      url(path).replace(port: port ?? transport.port),
    );
    headers.forEach(request.headers.set);
    if (body.isNotEmpty) request.contentLength = body.length;
    request.add(body);
    final response = await request.close().timeout(_patience);
    final bytes = BytesBuilder(copy: false);
    await response.forEach(bytes.add).timeout(_patience);
    return (response, bytes.takeBytes());
  }

  for (final path in ['/page', '/file']) {
    test('$path is compressed on the wire', () async {
      final (response, body) = await fetch(path);
      expect(response.headers.value('content-encoding'), 'gzip');
      expect(response.headers.value('vary'), contains('Accept-Encoding'));
      expect(body.length, lessThan(page.length ~/ 5));
      expect(utf8.decode(gzip.decode(body)), page);

      final (plain, plainBody) = await fetch(
        path,
        headers: {'accept-encoding': 'gzip;q=0'},
      );
      expect(plain.headers.value('content-encoding'), isNull);
      expect(plain.headers.value('vary'), contains('Accept-Encoding'));
      expect(utf8.decode(plainBody), page);
    });

    test('$path reads the same in ordinary clients', () async {
      final viaPackage = await http.get(url(path)).timeout(_patience);
      expect(utf8.decode(viaPackage.bodyBytes), page);

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final response = await (await client.getUrl(url(path))).close();
      expect(await utf8.decodeStream(response).timeout(_patience), page);
    });
  }

  test('works together with CORS', () async {
    final (response, body) = await fetch('/page', headers: {'origin': _app});
    expect(utf8.decode(gzip.decode(body)), page);
    expect(response.headers.value('access-control-allow-origin'), _app);
    expect(response.headers.value('vary'), 'Accept-Encoding, Origin');
    expect(response.headers.value('etag'), 'W/"v1"');
  });

  test('HEAD keeps working', () async {
    final (response, body) = await fetch('/page', method: 'HEAD');
    expect(response.statusCode, 200);
    expect(response.headers.value('content-encoding'), isNull);
    expect(response.headers.value('vary'), 'Accept-Encoding');
    expect(body, isEmpty);
  });

  test('live events are neither compressed nor held back', () async {
    final client = http.Client();
    addTearDown(client.close);
    final response = await client
        .send(http.Request('GET', url('/events')))
        .timeout(_patience);
    expect(response.headers, isNot(contains('content-encoding')));
    final received = StreamIterator(
      response.stream.transform(utf8.decoder).transform(const LineSplitter()),
    );
    // One after the other: each has to arrive before the next is sent.
    for (final word in ['one', 'two']) {
      events.add(SseEvent(word));
      do {
        expect(await received.moveNext().timeout(_patience), isTrue);
      } while (received.current != 'data: $word');
    }
    await received.cancel();
  });

  test('uploads are decompressed, and refused with the right status', () async {
    final body = utf8.encode(page);
    final packed = gzip.encode(body);
    Future<(int, Object?)> upload(List<int> data, [String? encoding]) async {
      final (response, answer) = await fetch(
        '/upload',
        method: 'PUT',
        headers: {'content-encoding': ?encoding},
        body: data,
      );
      return (
        response.statusCode,
        (jsonDecode(utf8.decode(answer)) as Map)['length'],
      );
    }

    expect(await upload(body), (200, body.length));
    expect(await upload(packed, 'gzip'), (200, body.length));
    expect(await upload(packed.sublist(0, packed.length ~/ 2), 'gzip'), (
      400,
      null,
    ));
    expect(await upload(packed, 'br'), (415, null));
    expect(await upload(gzip.encode(Uint8List(100001)), 'gzip'), (413, null));
  });

  test('a cache gives each client what it can read', () async {
    final cache = HttpCache(const HttpCacheOptions(maxBytes: 1 << 20));
    final front = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(front.close);
    front.listen((client) async {
      final upstream = await Socket.connect('127.0.0.1', transport.port);
      final relay = HttpRelay(
        cache: cache,
        timeouts: HttpRelayTimeouts.none,
        toUpstream: upstream.add,
        toClient: client.add,
        closeConnection: () {
          client.destroy();
          upstream.destroy();
        },
      );
      client.listen(
        relay.addFromClient,
        onDone: () {
          relay.dispose();
          upstream.destroy();
        },
        onError: (_) => upstream.destroy(),
      );
      upstream.listen(relay.addFromUpstream, onDone: relay.closeUpstream);
    });

    final results = <String>[];
    for (final accept in ['gzip', 'gzip', 'identity', 'identity', 'gzip']) {
      final (response, body) = await fetch(
        '/page',
        port: front.port,
        headers: {'accept-encoding': accept},
      );
      final encoding = response.headers.value('content-encoding');
      expect(encoding, accept == 'gzip' ? 'gzip' : null);
      expect(
        utf8.decode(encoding == 'gzip' ? gzip.decode(body) : body),
        page,
        reason: accept,
      );
      results.add(response.headers.value('x-cache') ?? '');
    }
    // The cache was in use, or this test would show nothing.
    expect(results.where((r) => r.toUpperCase().contains('HIT')), isNotEmpty);
  });
}
