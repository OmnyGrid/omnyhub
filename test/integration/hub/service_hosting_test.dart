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

/// Refuses everyone with [refusal].
class _RefusingAuthenticator implements Authenticator {
  _RefusingAuthenticator(this.refusal);

  final HubException refusal;

  @override
  Future<Principal?> authenticate(HubRequest request) async => throw refusal;
}

/// Hands connections to the hub when the test says so, without a socket.
class _ManualTransport implements Transport {
  ConnectionHandler? onUpgrade;

  /// Completes once the hub is done with accepting or refusing [connection].
  Future<void> connect(Connection connection) async => onUpgrade!(
    connection,
    HubRequest(
      method: 'GET',
      uri: Uri.parse('ws://hub/'),
      protocol: TransportProtocol.ws,
    ),
  );

  @override
  Future<void> bind({
    required HubRequestHandler onRequest,
    ConnectionHandler? onUpgrade,
  }) async => this.onUpgrade = onUpgrade;

  @override
  Future<void> close({bool force = false}) async => onUpgrade = null;

  @override
  bool get isBound => onUpgrade != null;

  @override
  TransportProtocol get protocol => TransportProtocol.http;

  @override
  Object get address => 'manual';

  @override
  int get port => 0;

  @override
  bool get isSecure => false;
}

/// Records with which codes it is closed. With [failsToClose] it is broken so
/// badly that closing it fails as well.
class _RecordingConnection implements Connection {
  _RecordingConnection({this.failsToClose = false});

  final bool failsToClose;
  final List<int?> closeCodes = [];

  @override
  Future<void> close([int? code, String? reason]) async {
    closeCodes.add(code);
    if (failsToClose) throw StateError('socket is gone');
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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
    /// authorizer throws it for `/denied` and says no to `/forbidden`; returns
    /// the close code of [path] and the logged errors.
    Future<(int?, List<String>)> closeCodeOf(String path, Object error) async {
      final logger = _ErrorLogger();
      final hub = OmnyHub(
        transports: [HttpTransport.http(address: '127.0.0.1', port: 0)],
        authorizer: PredicateAuthorizer(
          (_, context) async => switch (context.path) {
            '/denied' => throw error,
            '/forbidden' => false,
            _ => true,
          },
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

    test('because the authorizer said no is closed as forbidden', () async {
      final (code, errors) = await closeCodeOf('/forbidden', StateError('-'));
      expect(code, WsCloseCodes.forbidden);
      expect(errors, isEmpty);
    });

    test('and cannot even be closed is logged; nothing escapes', () async {
      final transport = _ManualTransport();
      final logger = _ErrorLogger();
      final hub = OmnyHub(transports: [transport], logger: logger);
      addTearDown(hub.stop);
      await hub.registerService(
        HandlerService(
          name: 'all',
          handler: (_) async => HubResponse.text('up'),
          onConnection: (_, _) async => throw StateError('a bug'),
        ),
      );
      await hub.start();
      final connection = _RecordingConnection(failsToClose: true);
      // Completes normally: an error here would end the process of a hub.
      await transport.connect(connection);
      expect(connection.closeCodes, [WsCloseCodes.internalError]);
      expect(logger.errors.single, contains('a bug'));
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
        authenticator: _RefusingAuthenticator(
          // Another reason than missing credentials.
          const ForbiddenException('banned'),
        ),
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

    // Closing is not enough: the service must never get to see the client.
    for (final (name, authenticator, authorizer, code) in [
      (
        'without valid credentials',
        _RefusingAuthenticator(const UnauthorizedException()),
        null,
        WsCloseCodes.unauthorized,
      ),
      (
        'that is banned',
        _RefusingAuthenticator(const ForbiddenException('banned')),
        null,
        WsCloseCodes.forbidden,
      ),
      (
        'that is not allowed here',
        null,
        PredicateAuthorizer((_, _) async => false),
        WsCloseCodes.forbidden,
      ),
      (
        'that the authorizer refuses',
        null,
        PredicateAuthorizer((_, _) async => throw const ForbiddenException()),
        WsCloseCodes.forbidden,
      ),
    ]) {
      test('a client $name never reaches the service', () async {
        final transport = _ManualTransport();
        final hub = OmnyHub(
          transports: [transport],
          authenticator: authenticator ?? const AnonymousAuthenticator(),
          authorizer: authorizer ?? const AllowAllAuthorizer(),
        );
        addTearDown(hub.stop);
        var reached = false;
        await hub.registerService(
          HandlerService(
            name: 'all',
            handler: (_) async => HubResponse.text('up'),
            onConnection: (_, _) => reached = true,
          ),
        );
        await hub.start();
        final connection = _RecordingConnection();
        await transport.connect(connection);
        expect(reached, isFalse);
        expect(connection.closeCodes, [code]);
      });
    }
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
