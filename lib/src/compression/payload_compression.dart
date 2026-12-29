import 'dart:typed_data';

import '../shared/errors/hub_exception.dart';
import 'deflate_io.dart' if (dart.library.js_interop) 'deflate_web.dart';

/// Compresses single binary payloads, each one independently.
///
/// For protocols that decide *per message* or *per channel* what is worth
/// compressing, such as one that carries command output next to files that are
/// already compressed. WebSocket compression cannot do that: it covers every
/// message of a connection.
///
/// The two peers have to agree on it first, and each message has to say whether
/// its payload is compressed; both are up to the protocol. [deflate] is the name
/// to negotiate with. As no payload depends on another, any of them can be sent
/// as is, and an idle connection keeps no compression state.
///
/// ```dart
/// final compressor = AdaptiveCompressor(); // one per outgoing stream
/// final compressed = compressor.compress(payload);
/// send(compressed ?? payload, isCompressed: compressed != null);
///
/// // The other end:
/// final payload = isCompressed
///     ? PayloadCompression.decompress(data, maxLength: 64 * 1024)
///     : data;
/// ```
///
/// ## Format of [deflate]
///
/// | bytes | content |
/// |---|---|
/// | 0–3 | length of the uncompressed payload (big-endian uint32) |
/// | 4–… | the payload as a zlib stream (RFC 1950), as in HTTP's `deflate` |
///
/// The zlib stream ends with a checksum of the payload. Bytes after its end are
/// ignored.
///
/// Peers of different versions exchange this, so it must never change. A
/// different format needs a different name.
abstract final class PayloadCompression {
  /// The name of the format, for the peers to agree on.
  static const String deflate = 'deflate';

  /// The default compression level: close to zlib's own default (6) in size,
  /// for clearly less CPU.
  static const int defaultLevel = 4;

  /// Whether this platform can compress and decompress. `false` in browsers,
  /// which have no synchronous DEFLATE: do not offer or accept compression
  /// there.
  static const bool isSupported = deflateSupported;

  /// The size of the length field in front of the zlib stream.
  ///
  /// `dart:io` accepts a stream that ends early and returns what it got, without
  /// reaching the checksum, so without the length a cut-off payload would pass
  /// as a shorter one.
  static const int _lengthFieldSize = 4;

  /// Compresses [payload] at [level] (1, fastest, to 9, smallest).
  ///
  /// The result can be larger than [payload] when that does not compress; use
  /// an [AdaptiveCompressor] to send those as they are. Throws an
  /// [UnsupportedError] unless [isSupported].
  static Uint8List compress(Uint8List payload, {int level = defaultLevel}) {
    final deflated = deflateBytes(payload, level: level);
    final out = Uint8List(_lengthFieldSize + deflated.length);
    ByteData.sublistView(out).setUint32(0, payload.length);
    out.setRange(_lengthFieldSize, out.length, deflated);
    return out;
  }

  /// Decompresses a [payload] made by [compress].
  ///
  /// Throws a [ProtocolException] when it was changed or cut off, or when the
  /// result would exceed [maxLength]. Always set that to the largest payload the
  /// protocol allows: DEFLATE can shrink data a thousandfold, so a small message
  /// could otherwise claim a lot of memory. Also throws one unless
  /// [isSupported], since the peer then sent what was never agreed on.
  static Uint8List decompress(Uint8List payload, {required int maxLength}) {
    if (!isSupported) {
      throw const ProtocolException('Unexpected compressed payload');
    }
    if (payload.length < _lengthFieldSize) {
      throw _corrupt('shorter than its length field');
    }
    final length = ByteData.sublistView(payload).getUint32(0);
    if (length > maxLength) {
      throw _corrupt('it expands to $length bytes, more than $maxLength');
    }
    final Uint8List data;
    try {
      data = inflateBytes(
        Uint8List.sublistView(payload, _lengthFieldSize),
        stopAfter: length,
      );
    } on FormatException catch (e) {
      throw _corrupt(e.message);
    }
    if (data.length != length) {
      throw _corrupt('it does not hold the $length bytes it states');
    }
    return data;
  }

  /// The error [decompress] reports for a payload it cannot trust.
  static ProtocolException _corrupt(String detail) =>
      ProtocolException('Corrupt compressed payload: $detail');
}

/// Decides which payloads of one stream are worth compressing.
///
/// Small payloads are left alone, and so is data that does not shrink (a photo,
/// an archive): after a few poor results it is only tried again now and then,
/// so it costs almost no CPU.
///
/// Keeps count per stream, so use one instance for each. In browsers
/// ([PayloadCompression.isSupported] is `false`) it never compresses.
class AdaptiveCompressor {
  /// Payloads below this many bytes are not compressed: there is little to gain.
  final int minBytes;

  /// A payload that shrinks by less than this percentage is a poor result.
  final int minSavingsPercent;

  /// How many poor results in a row lead to a pause.
  final int maxPoorResults;

  /// How many payloads a pause lasts. Then one is tried, since the stream may
  /// have moved on to data that compresses; one more poor result pauses again.
  final int pausedPayloads;

  /// The compression level (see [PayloadCompression.compress]).
  final int level;

  int _poorResults = 0;
  int _pausedLeft = 0;

  /// Creates a compressor for one stream.
  AdaptiveCompressor({
    this.minBytes = 256,
    this.minSavingsPercent = 10,
    this.maxPoorResults = 4,
    this.pausedPayloads = 16,
    this.level = PayloadCompression.defaultLevel,
  }) : assert(minSavingsPercent >= 0 && minSavingsPercent <= 100),
       assert(maxPoorResults >= 1),
       assert(pausedPayloads >= 0),
       assert(level >= 1 && level <= 9);

  /// Returns [payload] compressed, or `null` when it should be sent as is. A
  /// result is always smaller than [payload].
  Uint8List? compress(Uint8List payload) {
    if (!PayloadCompression.isSupported || payload.length < minBytes) {
      return null;
    }
    if (_pausedLeft > 0) {
      _pausedLeft--;
      return null;
    }
    final compressed = PayloadCompression.compress(payload, level: level);
    final goodSize = payload.length * (100 - minSavingsPercent) / 100;
    if (compressed.length <= goodSize) {
      _poorResults = 0;
    } else if (++_poorResults >= maxPoorResults) {
      _pausedLeft = pausedPayloads;
      _poorResults = maxPoorResults - 1;
    }
    return compressed.length < payload.length ? compressed : null;
  }
}
