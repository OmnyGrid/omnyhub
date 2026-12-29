@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:omnyhub/omnyhub.dart';
import 'package:omnyhub/src/transport/compressed_web_socket_connection.dart';
import 'package:test/test.dart';

/// A [WebSocket] whose incoming data the test controls.
class _FakeWebSocket extends StreamView<dynamic> implements WebSocket {
  _FakeWebSocket._(this.data) : super(data.stream);

  factory _FakeWebSocket() => _FakeWebSocket._(StreamController<dynamic>());

  /// What the client sends. Paused exactly while nobody reads the socket.
  final StreamController<dynamic> data;

  int? closedWith;

  @override
  int get readyState => closedWith == null ? WebSocket.open : WebSocket.closed;

  @override
  Future<void> close([int? code, String? reason]) async => closedWith = code;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _limit = 1000;

void main() {
  late _FakeWebSocket socket;
  late CompressedWebSocketConnection connection;

  setUp(() {
    socket = _FakeWebSocket();
    connection = CompressedWebSocketConnection(socket, maxMessageBytes: _limit);
  });

  /// Sends [count] messages of [size] bytes and lets them arrive.
  Future<void> receive(int count, {int size = 400}) async {
    for (var i = 0; i < count; i++) {
      socket.data.add(Uint8List(size));
    }
    await pumpEventQueue();
  }

  test('reads ahead up to the limit, then stops', () async {
    await receive(2);
    expect(socket.data.isPaused, isFalse);
    await receive(1);
    expect(socket.data.isPaused, isTrue);
  });

  test('empty messages count too', () async {
    await receive(100, size: 0);
    expect(socket.data.isPaused, isTrue);
  });

  test('reads on once enough was read, and stops again', () async {
    await receive(10);
    final messages = StreamIterator(connection.incoming);
    for (var i = 0; i < 10; i++) {
      expect(await messages.moveNext(), isTrue, reason: '$i');
    }
    await pumpEventQueue();
    expect(socket.data.isPaused, isFalse);
    // The iterator is paused until its next move, so these wait again.
    await receive(5);
    expect(socket.data.isPaused, isTrue);
  });

  test('a handshake that is not reading stops it as well', () async {
    final handshake = HandshakeConnection(connection);
    await receive(10);
    expect(socket.data.isPaused, isTrue);

    // Nothing is lost on the way to the handshake and then the service.
    await handshake.receive();
    await handshake.receive();
    var received = 0;
    final service = handshake.incoming.listen((_) => received++);
    await pumpEventQueue();
    expect(received, 8);
    expect(socket.data.isPaused, isFalse);

    // A service that pauses is heard too.
    service.pause();
    await receive(10);
    expect(socket.data.isPaused, isTrue);
  });

  test('a listener that cancelled does not stop the reading', () async {
    await receive(10);
    expect(socket.data.isPaused, isTrue);
    await connection.incoming.listen((_) {}).cancel();
    await receive(10);
    expect(socket.data.isPaused, isFalse);
    unawaited(socket.data.close());
    await connection.done;
    expect(connection.isOpen, isFalse);
  });

  test('closes on a message over the limit, without delivering it', () async {
    final received = <Message>[];
    connection.incoming.listen(received.add);
    await receive(1, size: _limit);
    await receive(1, size: _limit + 1);
    await connection.done;
    expect(received, hasLength(1));
    expect(socket.closedWith, WebSocketStatus.messageTooBig);
  });

  test('closing reads on, dropping what still arrives', () async {
    await receive(10);
    await connection.close(WsCloseCodes.forbidden);
    await pumpEventQueue();
    expect(socket.closedWith, WsCloseCodes.forbidden);
    expect(socket.data.isPaused, isFalse);
  });
}
