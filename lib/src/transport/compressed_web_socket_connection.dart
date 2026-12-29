import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/connection.dart';
import '../core/message.dart';
import 'close_reason.dart';

/// The server side of a compressed WebSocket, which bounds the memory a client
/// can make it use. Internal to `HttpTransport`.
///
/// A few kilobytes can inflate to megabytes, so a client could fill the memory
/// of the hub with messages that nobody has read yet, even before it has
/// authenticated. This connection therefore stops reading from the socket while
/// more than [maxMessageBytes] of messages wait to be read.
///
/// It uses the `dart:io` [WebSocket] directly because the `web_socket_channel`
/// wrappers read ahead without a limit, so pausing them has no effect.
class CompressedWebSocketConnection implements Connection {
  final WebSocket _socket;

  @override
  final String? remoteAddress;

  /// The largest message to deliver; a larger one closes the connection.
  final int maxMessageBytes;

  late final StreamSubscription<Object?> _subscription;

  /// Messages that arrived and wait to be read.
  late final StreamController<Message> _incoming = StreamController<Message>(
    onCancel: _stopDelivering,
  );

  final Completer<void> _done = Completer<void>();
  bool _open = true;

  /// The size of the messages waiting in [_incoming].
  int _waitingBytes = 0;

  /// Whether [_subscription] is paused because too much is waiting.
  bool _paused = false;

  /// Whether arriving messages are dropped: nobody will read them.
  bool _discarding = false;

  /// Wraps the upgraded [socket].
  CompressedWebSocketConnection(
    this._socket, {
    required this.maxMessageBytes,
    this.remoteAddress,
  }) {
    _subscription = _socket.listen(
      _onData,
      onDone: _handleClosed,
      onError: (Object _) => _handleClosed(),
    );
  }

  // Counts a message as read when the listener gets it: a paused listener pauses
  // `map` too, which leaves the messages in [_incoming].
  @override
  late final Stream<Message> incoming = _incoming.stream.map((message) {
    _waitingBytes -= _sizeOf(message);
    if (_waitingBytes <= maxMessageBytes) _resume();
    return message;
  });

  @override
  bool get isOpen => _open;

  @override
  Future<void> get done => _done.future;

  @override
  void send(Message message) {
    // The socket can be closing before [_handleClosed] runs.
    if (!_open || _socket.readyState != WebSocket.open) return;
    switch (message) {
      case TextMessage(:final data):
        _socket.add(data);
      case BinaryMessage(:final data):
        _socket.add(data);
    }
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (!_open) return;
    _open = false;
    // Keep reading, or the client's answer to the close would never be seen.
    _stopDelivering();
    await _socket.close(code, fitCloseReason(reason));
    _handleClosed();
  }

  void _onData(Object? data) {
    if (_discarding) return;
    // `dart:io` applies the limit to each frame and to inflated data, but not to
    // the sum of the frames of an uncompressed message.
    final tooBig = switch (data) {
      String() => _exceedsUtf8(data, maxMessageBytes),
      List<int>() => data.length > maxMessageBytes,
      _ => false,
    };
    if (tooBig) {
      unawaited(close(WebSocketStatus.messageTooBig, 'Message too big'));
      return;
    }
    final message = switch (data) {
      String() => TextMessage(data),
      List<int>() => BinaryMessage(data),
      _ => null,
    };
    if (message == null) return;
    _waitingBytes += _sizeOf(message);
    _incoming.add(message);
    if (_waitingBytes > maxMessageBytes && !_paused) {
      _paused = true;
      _subscription.pause();
    }
  }

  /// Drops what arrives from now on, and reads on in case that was paused. Used
  /// when the listener cancelled and by [close].
  void _stopDelivering() {
    _discarding = true;
    _resume();
  }

  void _resume() {
    if (!_paused) return;
    _paused = false;
    _subscription.resume();
  }

  void _handleClosed() {
    _open = false;
    if (!_incoming.isClosed) unawaited(_incoming.close());
    if (!_done.isCompleted) _done.complete();
  }

  /// Roughly the memory [message] takes, for [_waitingBytes]. The constant part
  /// keeps a flood of empty messages from counting as nothing.
  static int _sizeOf(Message message) =>
      64 +
      switch (message) {
        TextMessage(:final data) => data.length,
        BinaryMessage(:final data) => data.length,
      };

  /// Whether [text] takes more than [limit] bytes in UTF-8, encoding it only
  /// when its length leaves that open. Used by [_onData].
  static bool _exceedsUtf8(String text, int limit) {
    // Each UTF-16 code unit takes between one and three bytes.
    if (text.length > limit) return true;
    if (text.length * 3 <= limit) return false;
    return utf8.encode(text).length > limit;
  }
}
