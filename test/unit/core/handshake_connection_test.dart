import 'dart:async';

import 'package:omnyhub/omnyhub.dart';
import 'package:test/test.dart';

/// A [Connection] whose incoming messages the test controls, and which shows
/// whether anybody reads them.
class _FakeConnection implements Connection {
  /// Paused exactly while nobody reads.
  final StreamController<Message> source = StreamController<Message>();
  final List<Message> sent = [];
  final List<(int?, String?)> closes = [];

  @override
  Stream<Message> get incoming => source.stream;

  @override
  void send(Message message) => sent.add(message);

  @override
  Future<void> close([int? code, String? reason]) async =>
      closes.add((code, reason));

  @override
  bool get isOpen => closes.isEmpty;

  @override
  Future<void> get done => source.done;

  @override
  String? get remoteAddress => '10.0.0.1';
}

TextMessage _message(int i) => TextMessage('message $i');

void main() {
  late _FakeConnection inner;
  late HandshakeConnection handshake;

  setUp(() {
    inner = _FakeConnection();
    handshake = HandshakeConnection(inner);
  });

  /// Lets messages [from] up to [to] arrive.
  Future<void> arrive(int from, int to) async {
    for (var i = from; i < to; i++) {
      inner.source.add(_message(i));
    }
    await pumpEventQueue();
  }

  test('hands messages to the handshake and then the service', () async {
    await arrive(0, 3);
    expect(await handshake.receive(), _message(0));
    expect(await handshake.receive(), _message(1));
    final received = <Message>[];
    handshake.incoming.listen(received.add);
    await arrive(3, 5);
    expect(received, [for (var i = 2; i < 5; i++) _message(i)]);
  });

  test('receive also waits for a message that is not there yet', () async {
    final both = Future.wait([handshake.receive(), handshake.receive()]);
    await arrive(0, 2);
    expect(await both, [_message(0), _message(1)]);
  });

  test('reads no further than the handshake asked for', () async {
    expect(inner.source.isPaused, isFalse);
    await arrive(0, 5);
    expect(inner.source.isPaused, isTrue);
    // The next one is there already, so nothing has to be read for it.
    await handshake.receive();
    await pumpEventQueue();
    await handshake.receive();
    await pumpEventQueue();
    expect(inner.source.isPaused, isTrue);
  });

  test('a service that does not listen yet holds the reading back', () async {
    // It may look something up first. What arrives meanwhile has to wait where
    // the inner connection counts it, not here.
    final incoming = handshake.incoming;
    await arrive(0, 5);
    expect(inner.source.isPaused, isTrue);

    final received = <Message>[];
    final service = incoming.listen(received.add);
    await pumpEventQueue();
    expect(received, [for (var i = 0; i < 5; i++) _message(i)]);
    expect(inner.source.isPaused, isFalse);

    service.pause();
    await arrive(5, 7);
    expect(inner.source.isPaused, isTrue);
    expect(received, hasLength(5));
    service.resume();
    await pumpEventQueue();
    expect(received, hasLength(7));
  });

  test('a peer that leaves during the handshake fails it', () async {
    final waiting = expectLater(handshake.receive(), throwsStateError);
    unawaited(inner.source.close());
    await waiting;
  });

  test(
    'a peer that leaves with a message unread is noticed after it',
    () async {
      await arrive(0, 1);
      unawaited(inner.source.close());
      expect(await handshake.receive(), _message(0));
      await expectLater(handshake.receive(), throwsStateError);
    },
  );

  test('the service sees the end and errors of the connection', () async {
    await arrive(0, 1);
    final events = <Object>[];
    final ended = Completer<void>();
    handshake.incoming.listen(
      events.add,
      onError: events.add,
      onDone: ended.complete,
    );
    final error = StateError('broken');
    inner.source.addError(error);
    unawaited(inner.source.close());
    await ended.future.timeout(const Duration(seconds: 5));
    expect(events, [_message(0), error]);
  });

  test('receive gives up after its timeout', () async {
    await expectLater(
      handshake.receive(timeout: const Duration(milliseconds: 10)),
      throwsA(isA<TimeoutException>()),
    );
  });

  test('closes although the service is not reading', () async {
    for (final prepare in <void Function(HandshakeConnection)>[
      (connection) => connection.incoming,
      (connection) => connection.incoming.listen((_) {}).pause(),
      (connection) => connection.incoming.listen((_) {}).cancel(),
    ]) {
      final inner = _FakeConnection();
      final handshake = HandshakeConnection(inner);
      prepare(handshake);
      inner.source.add(_message(0));
      await pumpEventQueue();
      await handshake.close(1000).timeout(const Duration(seconds: 5));
      expect(inner.closes, [(1000, null)]);
    }
  });

  test('passes on everything else', () async {
    handshake.send(const TextMessage('hi'));
    expect(inner.sent, [const TextMessage('hi')]);
    expect(handshake.remoteAddress, '10.0.0.1');
    expect(handshake.isOpen, isTrue);
    // Also while a message waits, which has stopped the reading.
    await arrive(0, 1);
    await handshake.close(WsCloseCodes.forbidden, 'no');
    expect(inner.closes, [(WsCloseCodes.forbidden, 'no')]);
    expect(handshake.isOpen, isFalse);
  });
}
