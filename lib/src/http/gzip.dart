import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../shared/errors/error_codes.dart';
import '../shared/errors/hub_exception.dart';
import 'handler.dart';
import 'hub_request.dart';
import 'hub_response.dart';
import 'stream_from.dart';
import 'vary.dart';

/// Decides what is worth gzipping, and does it.
///
/// This is standard gzip, for HTTP bodies and anything else that other software
/// has to read. For messages of your own protocol, `PayloadCompression` is
/// smaller and also works out per stream what does not pay.
///
/// Two kinds of payload are left alone:
///
/// * anything below [minBytes]: gzip's overhead can make it larger, and
/// * file types that are compressed already ([skipExtensions]).
///
/// Ways to use it:
///
/// * [gzipResponses]: middleware that compresses the text responses of any
///   service.
/// * [gzipBytesResponse]: one response, for a service that knows better what it
///   is sending.
/// * [GzipRequestBody.readDecodedBytes]: a request body that may be gzipped.
/// * [encode] and [decode]: other transports. Carry a flag that says whether a
///   payload is compressed.
class GzipPolicy {
  /// The default [level]: compresses about as well as gzip's own default of 6,
  /// and markedly faster.
  static const int defaultLevel = 4;

  /// The default [minBytes].
  static const int defaultMinBytes = 1024;

  /// File types whose contents are compressed already, so that compressing them
  /// again costs CPU for next to nothing.
  static const Set<String> defaultSkipExtensions = {
    // images
    'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif', 'avif', 'jp2',
    // video
    'mp4', 'm4v', 'mkv', 'mov', 'avi', 'webm', 'flv', 'wmv', 'mpg', 'mpeg',
    // audio
    'mp3', 'aac', 'ogg', 'oga', 'opus', 'flac', 'm4a', 'wma',
    // archives / already-compressed containers
    'zip', 'gz', 'tgz', 'bz2', 'tbz2', 'xz', 'txz', '7z', 'rar', 'zst', 'br',
    'lz4', 'lzma', 'cab', 'arj',
    // documents (zip-based) & pdf
    'pdf', 'docx', 'xlsx', 'pptx', 'odt', 'ods', 'odp', 'epub',
    // other
    'apk', 'jar', 'war', 'wasm', 'woff', 'woff2', 'dmg', 'iso', 'crx',
  };

  /// The default policy.
  static final GzipPolicy standard = GzipPolicy();

  /// A policy that compresses nothing.
  static final GzipPolicy disabled = GzipPolicy(enabled: false);

  /// Whether this policy compresses at all.
  final bool enabled;

  /// The gzip level used by [encode], from 1 (fastest) to 9 (smallest).
  final int level;

  /// Payloads smaller than this many bytes are not worth compressing.
  final int minBytes;

  /// Extensions, lower-case and without the dot, that [shouldCompress] skips.
  final Set<String> skipExtensions;

  final GZipCodec _codec;

  /// Creates a policy; every setting has a default.
  GzipPolicy({
    this.enabled = true,
    this.level = defaultLevel,
    this.minBytes = defaultMinBytes,
    Set<String>? skipExtensions,
  }) : skipExtensions = skipExtensions ?? defaultSkipExtensions,
       _codec = GZipCodec(level: level);

  /// Whether the file [path], of [byteLength] bytes, is worth compressing.
  bool shouldCompress(String path, int byteLength) {
    if (!shouldCompressBytes(byteLength)) return false;
    final extension = p.extension(path).toLowerCase();
    return extension.isEmpty ||
        !skipExtensions.contains(extension.substring(1));
  }

  /// Whether [byteLength] bytes that have no file name are worth compressing.
  bool shouldCompressBytes(int byteLength) => enabled && byteLength >= minBytes;

  /// Compresses [bytes] at this policy's [level].
  List<int> encode(List<int> bytes) => _codec.encode(bytes);

  /// Decompresses [bytes], which may have been made at any level.
  ///
  /// Gives up as soon as the result exceeds [maxLength], since a few kilobytes
  /// can expand to gigabytes. Pass `null` for no limit, but only for data from
  /// a trusted sender.
  ///
  /// Throws an [AppException] with status 413 above the limit, and a
  /// [ValidationException] unless [bytes] is exactly one whole gzip stream. That
  /// covers data that was changed, and data that was cut off, of which
  /// `gzip.decode` silently returns the start.
  ///
  /// Several gzip streams joined together (as by `cat a.gz b.gz`) are refused
  /// too. The format allows them, but the filter that makes the limit possible
  /// reads only the first, and an error is better than a part of the data.
  static Uint8List decode(List<int> bytes, {required int? maxLength}) {
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    // The header (10 bytes), an empty body (2) and the trailer (8).
    if (data.length < 20 || !looksGzipped(data)) {
      throw const ValidationException('Not gzip data');
    }
    final filter = RawZLibFilter.inflateFilter();
    final out = BytesBuilder(copy: false);

    // The filter hands out its result in small blocks, so too much data is
    // caught long before all of it was produced.
    void takeOutput() {
      for (
        var block = filter.processed();
        block != null;
        block = filter.processed()
      ) {
        out.add(block);
        if (maxLength != null && out.length > maxLength) {
          throw _payloadTooLarge(maxLength);
        }
      }
    }

    final last = data.length - 1;
    try {
      filter.process(data, 0, last);
      takeOutput();
    } on FormatException catch (e) {
      throw ValidationException('Corrupt gzip data: ${e.message}');
    }
    // The stream ends with the length of the result, modulo 2^32.
    final storedLength = ByteData.sublistView(
      data,
    ).getUint32(data.length - 4, Endian.little);
    if (storedLength != out.length & 0xffffffff ||
        !_expectsMore(filter, wrongByte: data[last] ^ 1)) {
      throw const ValidationException(
        'Gzip data is cut off or followed by other data',
      );
    }
    return out.takeBytes();
  }

  /// Whether [filter] still waits for the last byte of its stream. Used by
  /// [decode] once everything before that byte was processed.
  ///
  /// The filter does not say where a stream ended, and silently ignores what
  /// follows. So it gets [wrongByte] in place of the last byte: it rejects that
  /// only if the stream was still open and this was the byte to complete it.
  static bool _expectsMore(RawZLibFilter filter, {required int wrongByte}) {
    try {
      filter.process([wrongByte], 0, 1);
      filter.processed();
      return false;
    } on FormatException {
      return true;
    }
  }

  /// Whether [bytes] start like a gzip stream.
  ///
  /// This is a guess: any file may start with these two bytes. Prefer a header
  /// or a flag of your protocol that says whether data is compressed.
  static bool looksGzipped(List<int> bytes) =>
      bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b;

  /// Whether a client that sent this `Accept-Encoding` value takes gzip.
  ///
  /// `gzip;q=0` means that it does not, also next to a `*` that takes anything.
  /// Without the header this is `false`: such a client may not know gzip.
  static bool acceptsGzip(String? acceptEncoding) {
    if (acceptEncoding == null) return false;
    var accepted = false;
    for (final item in acceptEncoding.toLowerCase().split(',')) {
      final [name, ...parameters] = item.split(';');
      final coding = name.trim();
      if (coding != 'gzip' && coding != 'x-gzip' && coding != '*') continue;
      final refused = parameters.any((parameter) {
        final [key, ...value] = parameter.split('=');
        return key.trim() == 'q' &&
            value.length == 1 &&
            double.tryParse(value.single.trim()) == 0;
      });
      // An entry for gzip itself decides; `*` only covers what is not listed.
      if (coding != '*') return !refused;
      accepted = !refused;
    }
    return accepted;
  }

  /// Whether a `Content-Encoding` value marks a body as gzipped.
  static bool isGzip(String? contentEncoding) =>
      contentEncoding != null && contentEncoding.toLowerCase().contains('gzip');
}

/// The error for more than [maxLength] bytes: status 413. Used wherever this
/// file applies a limit.
///
/// An [AppException], because a new subclass of the sealed [HubException] would
/// break every exhaustive `switch` over it.
AppException _payloadTooLarge(int maxLength) => AppException(
  code: ErrorCodes.payloadTooLarge,
  message: 'Larger than the limit of $maxLength bytes',
  statusCode: HttpStatus.requestEntityTooLarge,
);

/// Reads request bodies that may be gzipped.
extension GzipRequestBody on HubRequest {
  /// Buffers the request body, decompressed if its `Content-Encoding` is gzip.
  ///
  /// [maxLength] limits both what is received and what it decompresses to. Too
  /// much of either is given up on early, not after buffering it.
  ///
  /// A client that announced a `Content-Length` receives the refusal. One that
  /// streams without it may only see the connection close, since the rest of its
  /// body is not read.
  ///
  /// Throws an [AppException] with status 413 above the limit and 415 for
  /// another encoding, and a [ValidationException] (400) for invalid gzip data.
  Future<Uint8List> readDecodedBytes({required int maxLength}) async {
    final encoding = header('content-encoding')?.trim().toLowerCase() ?? '';
    final gzipped = encoding == 'gzip' || encoding == 'x-gzip';
    if (!gzipped && encoding.isNotEmpty && encoding != 'identity') {
      throw AppException(
        code: ErrorCodes.unsupportedEncoding,
        message: 'Unsupported content encoding "$encoding"',
        statusCode: HttpStatus.unsupportedMediaType,
      );
    }
    final announced = int.tryParse(header('content-length') ?? '');
    if (announced != null && announced > maxLength) {
      throw _payloadTooLarge(maxLength);
    }
    final received = BytesBuilder(copy: false);
    await for (final chunk in read()) {
      received.add(chunk);
      if (received.length > maxLength) throw _payloadTooLarge(maxLength);
    }
    final body = received.takeBytes();
    return gzipped ? GzipPolicy.decode(body, maxLength: maxLength) : body;
  }
}

/// A response to [request] with [bytes], gzipped if [policy] finds it worthwhile
/// and the client takes it.
///
/// For services that know what they send; [gzipResponses] does it for a whole
/// hub. [path] is the name of the file being sent, so that types which are
/// compressed already are left alone. So is a response whose [headers] or
/// [statusCode] rule compression out, such as one with a `Content-Encoding`.
///
/// Data that is gzip itself is never compressed again, whatever its name. That
/// would be wasted, and a client that decompresses by hand cannot always tell
/// whether its HTTP library did so before: the result still looks gzipped.
HubResponse gzipBytesResponse(
  HubRequest request,
  List<int> bytes, {
  GzipPolicy? policy,
  String? path,
  int statusCode = 200,
  String contentType = 'application/octet-stream',
  Map<String, String> headers = const {},
}) {
  final gzip = policy ?? GzipPolicy.standard;
  final given = {
    for (final MapEntry(:key, :value) in headers.entries)
      key.toLowerCase(): value,
  };
  final worthwhile =
      _allowsEncoding(statusCode, given) &&
      !GzipPolicy.looksGzipped(bytes) &&
      (path == null
          ? gzip.shouldCompressBytes(bytes.length)
          : gzip.shouldCompress(path, bytes.length));
  // Also on the plain one: a cache must not give it to everybody either.
  if (worthwhile) given['vary'] = mergeVary(given['vary'], 'Accept-Encoding');
  if (!worthwhile ||
      !GzipPolicy.acceptsGzip(request.header('accept-encoding'))) {
    return HubResponse.bytes(
      bytes,
      statusCode: statusCode,
      contentType: contentType,
      headers: {...given, 'content-length': '${bytes.length}'},
    );
  }
  // Without the length, on purpose. A `ProxyService` before omnyhub 1.11.0
  // decompresses the body and passes on this header with it, and its process
  // ends when the body turns out to be longer.
  return HubResponse.bytes(
    gzip.encode(bytes),
    statusCode: statusCode,
    contentType: contentType,
    headers: _encodedHeaders(given),
  );
}

/// Whether a response with [statusCode] and [headers] (names in lower case) may
/// get another encoding. Used by [gzipBytesResponse] and [gzipResponses].
bool _allowsEncoding(int statusCode, Map<String, String> headers) =>
    statusCode != HttpStatus.noContent &&
    statusCode != HttpStatus.partialContent &&
    statusCode != HttpStatus.notModified &&
    !headers.containsKey('content-encoding') &&
    !headers.containsKey('content-range') &&
    !(headers['cache-control']?.toLowerCase().contains('no-transform') ??
        false);

/// [headers] (names in lower case) for the gzipped form of a body: without what
/// describes the plain one. Used by [gzipBytesResponse] and [gzipResponses].
Map<String, String> _encodedHeaders(Map<String, String> headers) {
  final etag = headers['etag'];
  return {
    for (final MapEntry(:key, :value) in headers.entries)
      if (key != 'content-length' && key != 'accept-ranges') key: value,
    'content-encoding': 'gzip',
    // A strong tag stands for the exact bytes, which are different now.
    if (etag != null && !etag.startsWith('W/')) 'etag': 'W/$etag',
  };
}

/// Middleware that gzips text responses (HTML, JSON, JavaScript, XML, SVG, …)
/// for clients that take it, which browsers and `dart:io` clients do by default.
///
/// ```dart
/// final hub = OmnyHub(
///   transports: [HttpTransport.http(port: 8080)],
///   middleware: [gzipResponses()],
/// );
/// ```
///
/// It does not compress what must stay as it is: responses without a body, parts
/// of a file (`206`), bodies that are encoded already, `Cache-Control:
/// no-transform`, and live streams such as Server-Sent Events
/// ([HubResponse.bufferOutput] `false`). Other bodies are compressed while they
/// are streamed.
///
/// A strong `ETag` becomes a weak one, since it named the uncompressed bytes. A
/// service that answers `If-None-Match` itself should ignore the `W/` prefix.
///
/// **Leave it off for responses that contain a secret next to text chosen by
/// somebody else**, such as a session token on a page that repeats the query:
/// the compressed size can then reveal the secret (the BREACH attack).
Middleware gzipResponses({GzipPolicy? policy}) {
  final gzip = policy ?? GzipPolicy.standard;
  return (inner) => (request) async {
    final response = await inner(request);
    if (!gzip.enabled) return response;
    if (_answersWithoutBody(request, response)) {
      return response.withHeaders({
        'vary': mergeVary(response.headers['vary'], 'Accept-Encoding'),
      });
    }
    if (!_mayGzip(request, response)) return response;
    final headers = {
      ...response.headers,
      'vary': mergeVary(response.headers['vary'], 'Accept-Encoding'),
    };
    if (!GzipPolicy.acceptsGzip(request.header('accept-encoding'))) {
      return _replace(response, headers, response.read());
    }

    // A response rarely says how long it is. So hold back its start until there
    // is enough to be worth compressing.
    final body = StreamIterator(response.read());
    final start = BytesBuilder(copy: false);
    var ended = false;
    while (start.length < gzip.minBytes) {
      if (!await body.moveNext()) {
        ended = true;
        break;
      }
      start.add(body.current);
    }
    if (ended && start.length < gzip.minBytes) {
      return _replace(response, headers, Stream.value(start.takeBytes()));
    }
    return _replace(
      response,
      _encodedHeaders(headers),
      GZipCodec(
        level: gzip.level,
      ).encoder.bind(streamFrom(start.takeBytes(), body)),
    );
  };
}

/// Whether [gzipResponses] may change [response] at all, whatever its size.
bool _mayGzip(HubRequest request, HubResponse response) =>
    request.method != 'HEAD' &&
    response.bufferOutput &&
    _allowsEncoding(response.statusCode, response.headers) &&
    _isText(response.headers['content-type']);

/// Whether [response] has no body itself but stands for one that
/// [gzipResponses] would compress. It gets the same `Vary`, since caches apply
/// its headers to the response that they stored.
bool _answersWithoutBody(HubRequest request, HubResponse response) {
  final type = response.headers['content-type'];
  if (response.statusCode == HttpStatus.notModified) {
    // Usually without a type, so there is no telling what it stands for.
    return type == null || _isText(type);
  }
  return request.method == 'HEAD' &&
      _allowsEncoding(response.statusCode, response.headers) &&
      _isText(type);
}

/// Whether [contentType] is text that compresses well. Used by [_mayGzip].
bool _isText(String? contentType) {
  final type = contentType?.split(';').first.trim().toLowerCase();
  if (type == null || type == 'text/event-stream') return false;
  return type.startsWith('text/') ||
      type.endsWith('+json') ||
      type.endsWith('+xml') ||
      const {
        'application/json',
        'application/x-ndjson',
        'application/javascript',
        'application/x-javascript',
        'application/xml',
      }.contains(type);
}

/// [response] with other [headers] and [body]. Used by [gzipResponses], which
/// also has to remove headers; [HubResponse.withHeaders] can only add them.
HubResponse _replace(
  HubResponse response,
  Map<String, String> headers,
  Stream<List<int>> body,
) => HubResponse(
  statusCode: response.statusCode,
  headers: headers,
  body: body,
  bufferOutput: response.bufferOutput,
);
