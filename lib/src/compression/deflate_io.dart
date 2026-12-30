import 'dart:io';
import 'dart:typed_data';

/// Whether this platform has a synchronous DEFLATE.
const bool deflateSupported = true;

/// Compresses [data] into a zlib stream: DEFLATE with a checksum of the data.
List<int> deflateBytes(Uint8List data, {required int level}) =>
    ZLibCodec(level: level).encoder.convert(data);

/// Decompresses the zlib stream [data], giving up once the result exceeds
/// [stopAfter] bytes; the caller tells by its length.
///
/// Throws a [FormatException] when [data] is corrupt, which includes a result
/// that does not match its checksum. A stream that ends early is *not*
/// reported: the result is just shorter.
Uint8List inflateBytes(Uint8List data, {required int stopAfter}) {
  final filter = RawZLibFilter.inflateFilter();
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
