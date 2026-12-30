@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:omnyhub/omnyhub_compression.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

const _limit = 64 * 1024;

/// [length] bytes of repetitive text, like command output.
Uint8List _text(int length) => Uint8List.fromList(
  List.generate(length, (i) => 'line of output 0123\n'.codeUnitAt(i % 20)),
);

/// [length] bytes that do not compress.
Uint8List _noise(int length, {int seed = 7}) {
  final random = Random(seed);
  return Uint8List.fromList(List.generate(length, (_) => random.nextInt(256)));
}

/// 1000 bytes that compress to exactly [compressedLength].
///
/// Searched for by adding noise to text, one byte at a time, since the result
/// may differ a little between versions of zlib. It can grow by two at once, so
/// one kind of noise may miss the wanted size.
Uint8List _shrinkingTo(int compressedLength) {
  for (var seed = 0; seed < 20; seed++) {
    for (var noise = 800; noise <= 1000; noise++) {
      final data = Uint8List.fromList([
        ..._noise(noise, seed: seed),
        ..._text(1000 - noise),
      ]);
      if (PayloadCompression.compress(data).length == compressedLength) {
        return data;
      }
    }
  }
  throw StateError('No sample that compresses to $compressedLength bytes');
}

/// [data] deflated behind a length field that states [length].
Uint8List _stating(int length, List<int> data) {
  final deflated = ZLibCodec().encode(data);
  final out = Uint8List(4 + deflated.length);
  ByteData.sublistView(out).setUint32(0, length);
  out.setAll(4, deflated);
  return out;
}

void main() {
  group('PayloadCompression', () {
    void refuses(Uint8List payload, {int maxLength = _limit, String? reason}) =>
        expect(
          () => PayloadCompression.decompress(payload, maxLength: maxLength),
          throwsA(isA<ProtocolException>()),
          reason: reason,
        );

    test('restores what it compressed, at any level', () {
      for (final data in [_text(_limit), _noise(_limit), _text(1), _text(0)]) {
        for (final level in [1, PayloadCompression.defaultLevel, 9]) {
          expect(
            PayloadCompression.decompress(
              PayloadCompression.compress(data, level: level),
              maxLength: _limit,
            ),
            data,
            reason: '${data.length} bytes at level $level',
          );
        }
      }
    });

    test('keeps the published format', () {
      // Bytes made with Python's zlib, not with this library. If this fails,
      // released peers can no longer talk to each other: give a new format a
      // new name instead of changing this one.
      const hello = 'hello hello hello hello';
      final published = Uint8List.fromList([
        0, 0, 0, 23, // the length, big-endian
        0x78, 0x9c, // zlib header
        0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0xc8, 0x40, 0x27, 0x01, // DEFLATE
        0x68, 0x03, 0x08, 0xb1, // checksum
      ]);
      expect(PayloadCompression.deflate, 'deflate');
      expect(
        utf8.decode(PayloadCompression.decompress(published, maxLength: 23)),
        hello,
      );
      final made = PayloadCompression.compress(utf8.encode(hello));
      expect(made.sublist(0, 4), [0, 0, 0, 23]);
      expect(ZLibDecoder().convert(made.sublist(4)), hello.codeUnits);
    });

    test('reads a payload that is a view into a larger buffer', () {
      // The usual case: the payload is a slice of a received frame.
      final compressed = PayloadCompression.compress(_text(1000));
      final frame = Uint8List(10 + compressed.length + 5)
        ..setAll(10, compressed);
      expect(
        PayloadCompression.decompress(
          Uint8List.sublistView(frame, 10, 10 + compressed.length),
          maxLength: _limit,
        ),
        _text(1000),
      );
    });

    test('accepts a result of exactly the limit, not one byte more', () {
      final payload = PayloadCompression.compress(_text(500));
      expect(
        PayloadCompression.decompress(payload, maxLength: 500),
        hasLength(500),
      );
      refuses(payload, maxLength: 499);
    });

    test('refuses a payload that expands beyond the limit', () {
      final zeros = Uint8List(32 * 1024 * 1024);
      final honest = _stating(zeros.length, zeros);
      expect(honest.length, lessThan(_limit));
      refuses(honest, reason: 'states its size');
      refuses(_stating(_limit, zeros), reason: 'understates its size');
    });

    test('refuses a payload that was cut off', () {
      // dart:io alone would return the part that did arrive.
      final whole = PayloadCompression.compress(_text(20000));
      for (final keep in [0, 3, 4, 5, whole.length ~/ 2]) {
        refuses(Uint8List.sublistView(whole, 0, keep), reason: '$keep bytes');
      }
    });

    test('refuses a payload that holds less than it states', () {
      refuses(_stating(101, _text(100)));
    });

    test('refuses data that is no zlib stream', () {
      refuses(Uint8List.fromList([0, 0, 1, 0, ..._noise(500)]));
    });

    test('never returns wrong data when a bit was changed', () {
      // Many changes still decode, to the right length but other bytes: only
      // the checksum tells. Text with some variety, so that they do occur.
      final text = utf8.encode([for (var i = 0; i < 60; i++) 'n$i'].join(' '));
      final good = PayloadCompression.compress(text);
      for (var bit = 0; bit < good.length * 8; bit++) {
        final changed = Uint8List.fromList(good)..[bit >> 3] ^= 1 << (bit & 7);
        Uint8List? result;
        try {
          result = PayloadCompression.decompress(changed, maxLength: _limit);
        } on ProtocolException {
          continue;
        }
        expect(result, text, reason: 'bit $bit');
      }
    });
  });

  group('AdaptiveCompressor', () {
    test('compresses text, but not a small payload', () {
      final compressor = AdaptiveCompressor();
      expect(compressor.compress(_text(4096))!.length, lessThan(400));
      expect(compressor.compress(_text(compressor.minBytes)), isNotNull);
      expect(compressor.compress(_text(compressor.minBytes - 1)), isNull);
    });

    test('pauses on data that does not shrink, then tries again', () {
      final compressor = AdaptiveCompressor();
      for (var i = 0; i < compressor.maxPoorResults; i++) {
        expect(compressor.compress(_noise(4096)), isNull);
      }
      // Paused: even text goes as is, until the pause is over.
      for (var i = 0; i < compressor.pausedPayloads; i++) {
        expect(compressor.compress(_text(4096)), isNull, reason: 'payload $i');
      }
      expect(compressor.compress(_text(4096)), isNotNull);
      // That good result cleared the count: one poor result does not pause.
      expect(compressor.compress(_noise(4096)), isNull);
      expect(compressor.compress(_text(4096)), isNotNull);
    });

    test('pauses again after one poor retry', () {
      final compressor = AdaptiveCompressor(
        maxPoorResults: 3,
        pausedPayloads: 1,
      );
      for (var i = 0; i < 3; i++) {
        compressor.compress(_noise(4096));
      }
      expect(compressor.compress(_text(4096)), isNull, reason: 'paused');
      expect(compressor.compress(_noise(4096)), isNull, reason: 'the retry');
      expect(compressor.compress(_text(4096)), isNull, reason: 'paused again');
      expect(compressor.compress(_text(4096)), isNotNull);
    });

    test('has the documented defaults', () {
      final compressor = AdaptiveCompressor();
      expect(compressor.level, 4);
      expect(compressor.minBytes, 256);
      expect(compressor.minSavingsPercent, 10);
      expect(compressor.maxPoorResults, 4);
      expect(compressor.pausedPayloads, 16);
    });

    test('refuses settings that make no sense, not the outermost ones', () {
      for (final create in [
        () => AdaptiveCompressor(level: 0),
        () => AdaptiveCompressor(level: 10),
        () => AdaptiveCompressor(minSavingsPercent: -1),
        () => AdaptiveCompressor(minSavingsPercent: 101),
        () => AdaptiveCompressor(maxPoorResults: 0),
        () => AdaptiveCompressor(pausedPayloads: -1),
      ]) {
        expect(create, throwsA(isA<AssertionError>()));
      }
      for (final compressor in [
        AdaptiveCompressor(level: 1, minSavingsPercent: 0),
        AdaptiveCompressor(level: 9, minSavingsPercent: 100),
      ]) {
        expect(compressor.compress(_text(4096)), isNotNull);
      }
      // Without a pause, no number of poor results stops it.
      final tireless = AdaptiveCompressor(maxPoorResults: 1, pausedPayloads: 0);
      expect(tireless.compress(_noise(4096)), isNull);
      expect(tireless.compress(_text(4096)), isNotNull);
    });

    test('a result is poor just below the wanted savings, not at them', () {
      for (final (size, poor) in [(900, false), (901, true)]) {
        final compressor = AdaptiveCompressor(
          minSavingsPercent: 10,
          maxPoorResults: 1,
          pausedPayloads: 1,
        );
        // Smaller either way, so it is used even if it is poor.
        expect(compressor.compress(_shrinkingTo(size)), hasLength(size));
        // A pause shows that it counted as poor.
        expect(
          compressor.compress(_text(4096)),
          poor ? isNull : isNotNull,
          reason: '1000 bytes to $size',
        );
      }
    });

    test('sends a payload as is when nothing is gained', () {
      final compressor = AdaptiveCompressor(minSavingsPercent: 0);
      expect(compressor.compress(_shrinkingTo(999)), hasLength(999));
      expect(compressor.compress(_shrinkingTo(1000)), isNull);
    });

    test('only poor results in a row lead to a pause', () {
      final compressor = AdaptiveCompressor(maxPoorResults: 2);
      for (var i = 0; i < 5; i++) {
        expect(compressor.compress(_noise(4096)), isNull);
        expect(compressor.compress(_text(4096)), isNotNull, reason: 'round $i');
      }
    });

    test('follows its settings', () {
      expect(AdaptiveCompressor(minBytes: 0).compress(_text(100)), isNotNull);
      // Nothing saves 100%, so every result is poor, yet still smaller.
      final strict = AdaptiveCompressor(
        minSavingsPercent: 100,
        maxPoorResults: 1,
        pausedPayloads: 1,
      );
      expect(strict.compress(_text(4096)), isNotNull);
      expect(strict.compress(_text(4096)), isNull);
    });
  });

  test('omnyhub_compression.dart can be imported in a browser build', () {
    // Follows what a web compiler would load. `dart compile js` accepts an
    // import of dart:io and fails only at run time, so compiling proves nothing.
    final seen = <String>{};
    void visit(String path) {
      if (!seen.add(path)) return;
      final source = File(path).readAsStringSync();
      expect(source, isNot(contains("'dart:io'")), reason: path);
      final directives = RegExp(
        r"^(?:import|export)\s+'([^']+)'"
        r"(?:\s+if \(dart\.library\.js_interop\)\s+'([^']+)')?",
        multiLine: true,
      );
      for (final match in directives.allMatches(source)) {
        final uri = match.group(2) ?? match.group(1)!;
        if (uri.startsWith('dart:')) continue;
        expect(uri, isNot(startsWith('package:')), reason: '$path: check it');
        visit(p.normalize(p.join(p.dirname(path), uri)));
      }
    }

    visit(p.join('lib', 'omnyhub_compression.dart'));
    expect(seen, contains(endsWith('deflate_web.dart')));
    expect(seen, isNot(contains(endsWith('deflate_io.dart'))));
  });
}
