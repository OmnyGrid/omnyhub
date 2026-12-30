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

  /// What was sent to the client.
  final List<Object?> sent = [];

  int? closedWith;
  String? closeReasonSent;
  int closeCalls = 0;

  /// Set to pretend that the socket is closing without telling its listener.
  bool closing = false;

  @override
  int get readyState => closing
      ? WebSocket.closing
      : closedWith == null
      ? WebSocket.open
      : WebSocket.closed;

  @override
  void add(Object? data) => sent.add(data);

  @override
  Future<void> close([int? code, String? reason]) async {
    closeCalls++;
    closedWith = code;
    closeReasonSent = reason;
    await closeAnswered?.future;
  }

  /// If set, the client takes until this completes to answer the close.
  Completer<void>? closeAnswered;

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

  test('measures text in bytes, not in characters', () async {
    // Up to a third of the limit any text fits, and beyond the limit none does.
    // In between it depends on the characters.
    for (final (text, fits) in [
      ('x' * _limit, true),
      ('x' * (_limit + 1), false),
      ('€' * (_limit ~/ 3), true),
      ('€' * (_limit ~/ 3 + 1), false),
      ('é' * (_limit ~/ 2), true),
      ('é' * (_limit ~/ 2 + 1), false),
    ]) {
      final socket = _FakeWebSocket();
      final connection = CompressedWebSocketConnection(
        socket,
        maxMessageBytes: _limit,
      );
      final received = <Message>[];
      connection.incoming.listen(received.add);
      socket.data.add(text);
      await pumpEventQueue();
      final name = '${text.length} times ${text[0]}';
      expect(received, fits ? [TextMessage(text)] : isEmpty, reason: name);
      expect(connection.isOpen, fits, reason: name);
      expect(
        socket.closedWith,
        fits ? isNull : WebSocketStatus.messageTooBig,
        reason: name,
      );
    }
  });

  test('sends text and binary messages as such, until it is closed', () async {
    connection
      ..send(const TextMessage('text'))
      ..send(BinaryMessage(const [1, 2]));
    expect(socket.sent, [
      'text',
      [1, 2],
    ]);
    // `dart:io` throws on a socket that is closing already.
    socket.closing = true;
    connection.send(const TextMessage('too late'));
    socket.closing = false;
    await connection.close();
    connection.send(const TextMessage('later still'));
    expect(socket.sent, hasLength(2));
  });

  test('a failing socket closes the connection', () async {
    final received = connection.incoming.toList();
    socket.data.add('last words');
    socket.data.addError(StateError('connection reset'));
    await connection.done.timeout(const Duration(seconds: 5));
    expect(connection.isOpen, isFalse);
    // The end of the messages, not an error that the service has to expect.
    expect(await received, [const TextMessage('last words')]);
  });

  test('closes once, with a reason that fits', () async {
    await connection.close(WsCloseCodes.forbidden, 'x' * 200);
    await connection.close(WsCloseCodes.internalError, 'again');
    expect(socket.closeCalls, 1);
    expect(socket.closedWith, WsCloseCodes.forbidden);
    expect(socket.closeReasonSent, hasLength(121));
    await connection.done;
  });

  test('is closed at once, however long the client takes to answer', () async {
    final answered = socket.closeAnswered = Completer<void>();
    final closing = connection.close(WsCloseCodes.forbidden);
    expect(connection.isOpen, isFalse);
    // Does not close it a second time, and has nothing to wait for.
    await connection.close().timeout(const Duration(seconds: 5));
    expect(socket.closeCalls, 1);
    answered.complete();
    await closing;
    await connection.done;
  });

  test('closing reads on, dropping what still arrives', () async {
    await receive(10);
    await connection.close(WsCloseCodes.forbidden);
    await pumpEventQueue();
    expect(socket.closedWith, WsCloseCodes.forbidden);
    expect(socket.data.isPaused, isFalse);
  });
}
