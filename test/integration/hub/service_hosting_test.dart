@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:omnyhub/omnyhub.dart';
import 'package:test/test.dart';

/// Keeps the `error` field of what is logged as an error.
class _ErrorLogger with LoggerBase implements Logger {
  final List<String> errors = [];

  @override
  void log(
    LogLevel level,
    String message, {
    Map<String, Object?> context = const {},
  }) {
    if (level == LogLevel.error) errors.add('${context['error']}');
  }

  @override
  Logger child(Map<String, Object?> context) => this;
}

/// Refuses everyone, for another reason than missing credentials.
class _RefusingAuthenticator implements Authenticator {
  @override
  Future<Principal?> authenticate(HubRequest request) async =>
      throw const ForbiddenException('banned');
}

void main() {
  group('OmnyHub multi-service hosting', () {
    late OmnyHub hub;
    late String base;

    setUp(() async {
      hub = OmnyHub(
        transports: [HttpTransport.http(address: '127.0.0.1', port: 0)],
      );
      await hub.registerService(
        HandlerService(
          name: 'api',
          mount: '/api',
          handler: (r) async =>
              HubResponse.json({'service': 'api', 'path': r.path}),
        ),
      );
      await hub.registerService(
        HandlerService(
          name: 'metrics',
          mount: '/metrics',
          handler: (_) async => HubResponse.text('requests 1'),
        ),
      );
      await hub.registerService(
        HandlerService(
          name: 'echo-ws',
          mount: '/ws',
          handler: (_) async => HubResponse.text('use a websocket'),
          onConnection: (conn, _) {
            conn.incoming.listen((m) {
              if (m is TextMessage) conn.send(TextMessage('echo:${m.data}'));
            });
          },
        ),
      );
      await hub.start();
      base = 'http://127.0.0.1:${hub.port}';
    });

    tearDown(() => hub.stop());

    test('routes to the correct service by mount prefix', () async {
      final api = await http.get(Uri.parse('$base/api/items'));
      expect(jsonDecode(api.body), {'service': 'api', 'path': '/api/items'});

      final metrics = await http.get(Uri.parse('$base/metrics'));
      expect(metrics.body, 'requests 1');
    });

    test('unmatched paths return 404 with an error envelope', () async {
      final res = await http.get(Uri.parse('$base/nope'));
      expect(res.statusCode, 404);
      expect(
        (jsonDecode(res.body)['error'] as Map)['code'],
        ErrorCodes.noRoute,
      );
    });

    test('WebSocket service on the same port echoes', () async {
      final conn = await WebSocketConnection.connect(
        Uri.parse('ws://127.0.0.1:${hub.port}/ws'),
      );
      final first = conn.incoming.first;
      conn.send(const TextMessage('hi'));
      expect(await first, const TextMessage('echo:hi'));
      await conn.close();
    });

    test('services can be added and removed at runtime', () async {
      expect((await http.get(Uri.parse('$base/live'))).statusCode, 404);

      await hub.registerService(
        HandlerService(
          name: 'live',
          mount: '/live',
          handler: (_) async => HubResponse.text('now here'),
        ),
      );
      expect((await http.get(Uri.parse('$base/live'))).body, 'now here');

      await hub.unregisterService('live');
      expect((await http.get(Uri.parse('$base/live'))).statusCode, 404);
    });

    test('duplicate service names are rejected', () {
      expect(
        () => hub.registerService(
          HandlerService(name: 'api', handler: (_) async => HubResponse.ok()),
        ),
        throwsA(isA<ValidationException>()),
      );
    });
  });

  group('a WebSocket connection that fails', () {
    /// Connects to a hub whose `/bad` service throws [error] and whose
    /// authorizer throws for `/denied`; returns the close code of [path].
    Future<(int?, List<String>)> closeCodeOf(String path, Object error) async {
      final logger = _ErrorLogger();
      final hub = OmnyHub(
        transports: [HttpTransport.http(address: '127.0.0.1', port: 0)],
        authorizer: PredicateAuthorizer(
          (_, context) async => context.path == '/denied' ? throw error : true,
        ),
        logger: logger,
      );
      addTearDown(hub.stop);
      await hub.registerService(
        HandlerService(
          name: 'all',
          handler: (_) async => HubResponse.text('up'),
          onConnection: (conn, request) async {
            if (request.path == '/bad') throw error;
            conn.incoming.listen(conn.send);
          },
        ),
      );
      await hub.start();
      final base = 'ws://127.0.0.1:${hub.port}';
      final other = await WebSocket.connect('$base/good');
      final failing = await WebSocket.connect('$base$path');
      await failing.drain<void>();

      // Everything else goes on. An error that escaped would fail this test.
      other.add('still here');
      expect(await other.first, 'still here');
      await other.close();
      return (failing.closeCode, logger.errors);
    }

    test('in its service is closed and logged; the hub goes on', () async {
      final (code, errors) = await closeCodeOf('/bad', StateError('a bug'));
      expect(code, WsCloseCodes.internalError);
      expect(errors.single, contains('a bug'));
    });

    test('in the authorizer is refused the same way', () async {
      final (code, errors) = await closeCodeOf('/denied', StateError('no db'));
      expect(code, WsCloseCodes.internalError);
      expect(errors.single, contains('no db'));
    });

    test('because it was refused says so, and is not logged', () async {
      // The message is longer than a close frame can hold.
      final (code, errors) = await closeCodeOf(
        '/denied',
        TooManyRequestsException('slow down ' * 30),
      );
      expect(code, WsCloseCodes.tooManyRequests);
      expect(errors, isEmpty);
    });

    test('because the authenticator refused it says so too', () async {
      final logger = _ErrorLogger();
      final hub = OmnyHub(
        transports: [HttpTransport.http(address: '127.0.0.1', port: 0)],
        authenticator: _RefusingAuthenticator(),
        logger: logger,
      );
      addTearDown(hub.stop);
      await hub.start();
      final ws = await WebSocket.connect('ws://127.0.0.1:${hub.port}/');
      await ws.drain<void>();
      expect(ws.closeCode, WsCloseCodes.forbidden);
      expect(ws.closeReason, 'banned');
      expect(logger.errors, isEmpty);
    });
  });

  group('OmnyHub lifecycle and middleware', () {
    test('runs middleware and reports lifecycle state', () async {
      var seen = 0;
      final hub = OmnyHub(
        transports: [HttpTransport.http(address: '127.0.0.1', port: 0)],
        middleware: [
          (inner) => (req) async {
            seen++;
            final res = await inner(req);
            return res;
          },
        ],
      );
      await hub.registerService(
        HandlerService(
          name: 'root',
          handler: (_) async => HubResponse.text('hi'),
        ),
      );
      expect(hub.isRunning, isFalse);
      await hub.start();
      expect(hub.isRunning, isTrue);

      await http.get(Uri.parse('http://127.0.0.1:${hub.port}/'));
      expect(seen, 1);

      expect(() => hub.use((h) => h), throwsStateError);
      expect(hub.start, throwsStateError);

      await hub.stop();
      expect(hub.isRunning, isFalse);
    });
  });
}
