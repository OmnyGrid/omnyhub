import 'dart:typed_data';

/// Browsers only have an asynchronous DEFLATE (`CompressionStream`), which would
/// reorder payloads against the messages sent around them.
const bool deflateSupported = false;

/// Not available on the web.
List<int> deflateBytes(Uint8List data, {required int level}) =>
    throw UnsupportedError('DEFLATE is not available on the web');

/// Not available on the web.
Uint8List inflateBytes(Uint8List data, {required int stopAfter}) =>
    throw UnsupportedError('DEFLATE is not available on the web');
