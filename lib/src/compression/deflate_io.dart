import 'dart:io';
import 'dart:typed_data';

/// Whether this platform has a synchronous DEFLATE.
const bool deflateSupported = true;

/// Compresses [data] into a raw DEFLATE stream.
List<int> deflateBytes(Uint8List data, {required int level}) =>
    ZLibCodec(level: level, raw: true).encoder.convert(data);

/// Decompresses the raw DEFLATE stream [data], giving up once the result
/// exceeds [stopAfter] bytes; the caller tells by its length.
///
/// Throws a [FormatException] when [data] is corrupt. A stream that ends early
/// is *not* reported: the result is just shorter.
Uint8List inflateBytes(Uint8List data, {required int stopAfter}) {
  final filter = RawZLibFilter.inflateFilter(raw: true);
  final out = BytesBuilder(copy: false);
  filter.process(data, 0, data.length);
  // The filter hands out its result in small blocks, so too much data is caught
  // long before all of it was produced.
  for (
    var block = filter.processed(end: true);
    block != null && out.length <= stopAfter;
    block = filter.processed(end: true)
  ) {
    out.add(block);
  }
  return out.takeBytes();
}
