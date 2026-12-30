@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:omnyhub/omnyhub.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

HubRequest _request({
  String method = 'GET',
  String? accept = 'gzip',
  Map<String, String> headers = const {},
  Stream<List<int>>? body,
}) => HubRequest(
  method: method,
  uri: Uri.parse('http://hub/thing'),
  protocol: TransportProtocol.http,
  headers: {'accept-encoding': ?accept, ...headers},
  body: body,
);

/// Compressible text of at least [length] characters.
String _text(int length) =>
    ('some words to compress. ' * (length ~/ 24 + 1)).substring(0, length);

/// Matches a [HubException] with [status].
TypeMatcher<HubException> _status(int status) =>
    isA<HubException>().having((e) => e.statusCode, 'statusCode', status);

void main() {
  final policy = GzipPolicy.standard;
  final text = utf8.encode(_text(12000));

  test('omnyhub_gzip.dart loads no transport, TLS or proxy code', () {
    final seen = <String>{};
    final packages = <String>{};
    void visit(String path) {
      if (!seen.add(path)) return;
      final directives = RegExp(
        r"^(?:import|export)\s+'([^']+)'",
        multiLine: true,
      );
      for (final match in directives.allMatches(
        File(path).readAsStringSync(),
      )) {
        final uri = match.group(1)!;
        if (uri.startsWith('package:')) packages.add(uri.split('/').first);
        if (uri.contains(':')) continue;
        visit(p.normalize(p.join(p.dirname(path), uri)));
      }
    }

    visit(p.join('lib', 'omnyhub_gzip.dart'));
    expect(seen, contains(p.join('lib', 'src', 'http', 'gzip.dart')));
    // Both are small; `meta` holds only annotations.
    expect(packages, {'package:path', 'package:meta'});
    expect(seen.where((path) => path.contains('transport${p.separator}')), []);
  });

  group('what is worth compressing', () {
    test('has the documented defaults', () {
      expect(policy.enabled, isTrue);
      expect(policy.level, 4);
      expect(policy.minBytes, 1024);
      expect(policy.skipExtensions, GzipPolicy.defaultSkipExtensions);
      // `shouldCompress` compares in lower case and without the dot.
      for (final extension in GzipPolicy.defaultSkipExtensions) {
        expect(extension, matches(r'^[a-z0-9]+$'));
      }
    });

    test('depends on the size', () {
      expect(policy.shouldCompress('a.txt', policy.minBytes - 1), isFalse);
      expect(policy.shouldCompress('a.txt', policy.minBytes), isTrue);
      expect(policy.shouldCompressBytes(policy.minBytes - 1), isFalse);
      expect(policy.shouldCompressBytes(policy.minBytes), isTrue);
    });

    test('depends on the file type', () {
      for (final path in ['notes.txt', 'data.json', 'LICENSE', 'a/b.c/d']) {
        expect(policy.shouldCompress(path, 5000), isTrue, reason: path);
      }
      for (final path in ['photo.jpg', 'CLIP.MP4', 'x.tar.gz', 'dir/a.pdf']) {
        expect(policy.shouldCompress(path, 5000), isFalse, reason: path);
      }
    });

    test('can be configured, or turned off', () {
      final custom = GzipPolicy(minBytes: 16, skipExtensions: {'log'});
      expect(custom.shouldCompress('tiny.txt', 16), isTrue);
      expect(custom.shouldCompress('app.log', 5000), isFalse);
      expect(custom.shouldCompress('photo.jpg', 5000), isTrue);
      expect(GzipPolicy.disabled.shouldCompress('a.txt', 5000), isFalse);
      expect(GzipPolicy.disabled.shouldCompressBytes(5000), isFalse);
    });
  });

  group('encode and decode', () {
    test('round-trip at every level, also what does not shrink', () {
      final random = Random(1);
      final samples = [
        <int>[],
        [7],
        text,
        List.generate(200000, (_) => random.nextInt(256)),
      ];
      for (final level in [1, 4, 9]) {
        for (final sample in samples) {
          final packed = GzipPolicy(level: level).encode(sample);
          expect(gzip.decode(packed), sample);
          expect(
            GzipPolicy.decode(packed, maxLength: sample.length),
            sample,
            reason: 'level $level, ${sample.length} bytes',
          );
        }
      }
    });

    test('decode stops at the limit', () {
      final packed = policy.encode(text);
      expect(
        () => GzipPolicy.decode(packed, maxLength: text.length - 1),
        throwsA(
          _status(
            413,
          ).having((e) => e.code, 'code', ErrorCodes.payloadTooLarge),
        ),
      );
      expect(GzipPolicy.decode(packed, maxLength: null), text);

      // Far beyond the limit, and refused without producing it all.
      final bomb = policy.encode(Uint8List(100 << 20));
      final watch = Stopwatch()..start();
      for (var i = 0; i < 20; i++) {
        expect(
          () => GzipPolicy.decode(bomb, maxLength: 1000),
          throwsA(_status(413)),
        );
      }
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    });

    test('decode refuses data that is cut off, wherever', () {
      final packed = policy.encode(text);
      for (var length = 0; length < packed.length; length++) {
        expect(
          () => GzipPolicy.decode(packed.sublist(0, length), maxLength: null),
          throwsA(_status(400)),
          reason: '$length of ${packed.length} bytes',
        );
      }
    });

    test('decode refuses what follows the stream', () {
      final packed = policy.encode(text);
      for (final (name, extra) in [
        // The same data again, so that the length at the end still matches.
        ('a second stream', packed),
        ('junk', [1, 2, 3, 4, 5]),
        ('its own trailer', packed.sublist(packed.length - 8)),
      ]) {
        expect(
          () => GzipPolicy.decode([...packed, ...extra], maxLength: null),
          throwsA(_status(400)),
          reason: name,
        );
      }
    });

    test('decode never returns changed data', () {
      final packed = policy.encode(utf8.encode(_text(500)));
      for (var bit = 0; bit < packed.length * 8; bit++) {
        final changed = Uint8List.fromList(packed)
          ..[bit >> 3] ^= 1 << (bit & 7);
        Uint8List? result;
        try {
          result = GzipPolicy.decode(changed, maxLength: 1 << 20);
        } on HubException catch (e) {
          expect(e.statusCode, 400);
          continue;
        }
        // Some bits, such as the time in the header, mean nothing.
        expect(utf8.decode(result), _text(500), reason: 'bit $bit');
      }
    });

    test('decode refuses other formats', () {
      for (final data in [utf8.encode(_text(100)), zlib.encode(text)]) {
        expect(
          () => GzipPolicy.decode(data, maxLength: null),
          throwsA(_status(400)),
        );
      }
    });
  });

  group('headers', () {
    test('acceptsGzip follows the quality values', () {
      const cases = {
        null: false,
        '': false,
        'gzip': true,
        'GZIP': true,
        'x-gzip': true,
        'gzip, deflate, br': true,
        'br;q=1.0, gzip;q=0.8, *;q=0.1': true,
        'gzip;q=0': false,
        'gzip; q=0.000': false,
        'gzip;q=0, *': false,
        '*, gzip;q=0': false,
        '*': true,
        '*;q=0': false,
        'identity': false,
        'br, deflate': false,
        'gzip;q=': true,
        ';;,,=': false,
      };
      for (final MapEntry(key: header, value: accepted) in cases.entries) {
        expect(GzipPolicy.acceptsGzip(header), accepted, reason: '$header');
      }
    });

    test('isGzip and looksGzipped', () {
      expect(GzipPolicy.isGzip('gzip'), isTrue);
      expect(GzipPolicy.isGzip('identity'), isFalse);
      expect(GzipPolicy.isGzip(null), isFalse);
      expect(GzipPolicy.looksGzipped(policy.encode(text)), isTrue);
      expect(GzipPolicy.looksGzipped(text), isFalse);
      expect(GzipPolicy.looksGzipped(const [0x1f]), isFalse);
      expect(GzipPolicy.looksGzipped(const [0x1f, 0x8b]), isTrue);
      expect(GzipPolicy.looksGzipped(const [0x1f, 0x8c]), isFalse);
      expect(GzipPolicy.looksGzipped(const [0x1e, 0x8b]), isFalse);
    });
  });

  group('readDecodedBytes', () {
    Future<Uint8List> read(
      List<int> body, {
      String? encoding,
      int maxLength = 100000,
      Map<String, String> headers = const {},
    }) => _request(
      method: 'PUT',
      headers: {'content-encoding': ?encoding, ...headers},
      body: Stream.fromIterable([
        for (var i = 0; i < body.length; i += 1000)
          body.sublist(i, min(i + 1000, body.length)),
      ]),
    ).readDecodedBytes(maxLength: maxLength);

    test('returns plain and gzipped bodies', () async {
      expect(await read(text), text);
      expect(await read(text, encoding: 'identity'), text);
      expect(await read(policy.encode(text), encoding: 'gzip'), text);
      expect(await read(policy.encode(text), encoding: ' X-GZIP '), text);
      expect(await read(const []), isEmpty);
    });

    test('limits both sizes', () async {
      final random = Random(1);
      final noise = List.generate(2000, (_) => random.nextInt(256));
      // Exactly at the limit is fine, whether or not the length was announced.
      for (final headers in [
        <String, String>{},
        {'content-length': '${text.length}'},
        {'content-length': 'nonsense'},
      ]) {
        expect(
          await read(text, maxLength: text.length, headers: headers),
          text,
          reason: '$headers',
        );
      }
      for (final (body, encoding) in [
        (text, null), // received
        (policy.encode(text), 'gzip'), // decompressed
        (policy.encode(noise), 'gzip'), // both
      ]) {
        await expectLater(
          read(body, encoding: encoding, maxLength: 1500),
          throwsA(_status(413)),
        );
      }
    });

    test('does not trust an announced length that is too small', () async {
      await expectLater(
        read(text, maxLength: 5000, headers: {'content-length': '10'}),
        throwsA(_status(413)),
      );
    });

    test('passes on an error while receiving', () async {
      Stream<List<int>> failing() async* {
        yield text;
        throw StateError('client left');
      }

      await expectLater(
        _request(
          method: 'PUT',
          body: failing(),
        ).readDecodedBytes(maxLength: 100000),
        throwsStateError,
      );
    });

    test('gives up early', () async {
      var produced = 0;
      Stream<List<int>> endless() async* {
        while (true) {
          produced++;
          yield Uint8List(1000);
        }
      }

      await expectLater(
        _request(
          method: 'PUT',
          body: endless(),
        ).readDecodedBytes(maxLength: 5000),
        throwsA(_status(413)),
      );
      expect(produced, lessThan(10));

      // With an announced length nothing is read at all.
      produced = 0;
      await expectLater(
        _request(
          method: 'PUT',
          headers: {'content-length': '5001'},
          body: endless(),
        ).readDecodedBytes(maxLength: 5000),
        throwsA(_status(413)),
      );
      expect(produced, 0);
    });

    test('refuses invalid gzip data and other encodings', () async {
      final packed = policy.encode(text);
      await expectLater(
        read(packed.sublist(0, packed.length ~/ 2), encoding: 'gzip'),
        throwsA(_status(400)),
      );
      await expectLater(read(text, encoding: 'gzip'), throwsA(_status(400)));
      for (final encoding in ['br', 'gzip, gzip']) {
        await expectLater(
          read(packed, encoding: encoding),
          throwsA(_status(415)),
          reason: encoding,
        );
      }
    });
  });

  group('gzipBytesResponse', () {
    test('compresses for a client that takes it', () async {
      final response = gzipBytesResponse(
        _request(),
        text,
        contentType: 'text/plain',
        statusCode: 201,
        headers: {
          'X-Other': '1',
          'Vary': 'Origin',
          'ETag': '"v1"',
          'Content-Length': '${text.length}',
        },
      );
      expect(gzip.decode(await response.readBytes()), text);
      expect(response.statusCode, 201);
      // No length: older proxies would pass it on with a decompressed body.
      expect(response.headers, {
        'content-type': 'text/plain',
        'content-encoding': 'gzip',
        'vary': 'Origin, Accept-Encoding',
        'x-other': '1',
        'etag': 'W/"v1"',
      });
    });

    test('respects headers and statuses that rule it out', () async {
      for (final (statusCode, headers) in [
        (200, {'Content-Encoding': 'br'}),
        (200, {'Cache-Control': 'no-transform'}),
        (206, {'Content-Range': 'bytes 0-11999/20000'}),
      ]) {
        final response = gzipBytesResponse(
          _request(),
          text,
          statusCode: statusCode,
          headers: {...headers, 'ETag': '"v1"'},
        );
        expect(await response.readBytes(), text, reason: '$headers');
        expect(response.headers, {
          'content-type': 'application/octet-stream',
          'content-length': '${text.length}',
          'etag': '"v1"',
          for (final MapEntry(:key, :value) in headers.entries)
            key.toLowerCase(): value,
        });
      }
    });

    test('sends the plain bytes otherwise', () async {
      for (final (name, response, varies) in [
        // A cache must still learn that others get something else.
        ('refused', gzipBytesResponse(_request(accept: null), text), true),
        ('small', gzipBytesResponse(_request(), [1, 2, 3]), false),
        ('type', gzipBytesResponse(_request(), text, path: 'a.zip'), false),
        (
          'disabled',
          gzipBytesResponse(_request(), text, policy: GzipPolicy.disabled),
          false,
        ),
      ]) {
        final body = await response.readBytes();
        final headers = response.headers;
        expect(response.statusCode, 200, reason: name);
        expect(headers, isNot(contains('content-encoding')), reason: name);
        expect(headers['content-length'], '${body.length}', reason: name);
        expect(headers['vary'], varies ? 'Accept-Encoding' : null);
        expect(body, name == 'small' ? [1, 2, 3] : text, reason: name);
      }
    });

    test('never compresses gzip data again, whatever its name', () async {
      final random = Random(1);
      final archive = gzip.encode(
        List.generate(5000, (_) => random.nextInt(256)),
      );
      for (final path in [null, 'backup.dat']) {
        final response = gzipBytesResponse(_request(), archive, path: path);
        expect(response.headers, isNot(contains('content-encoding')));
        expect(await response.readBytes(), archive);
      }
    });
  });

  group('gzipResponses', () {
    /// What the middleware makes of [response].
    Future<HubResponse> through(
      HubResponse response, {
      HubRequest? request,
      GzipPolicy? policy,
    }) => gzipResponses(policy: policy)((_) async => response)(
      request ?? _request(),
    );

    test('compresses text, whatever kind', () async {
      for (final type in [
        'text/html; charset=utf-8',
        'application/json',
        'application/problem+json',
        'application/javascript',
        'Image/SVG+XML',
      ]) {
        final response = await through(
          HubResponse.bytes(
            text,
            contentType: type,
            headers: {
              'content-length': '${text.length}',
              'accept-ranges': 'bytes',
              'etag': '"v1"',
            },
          ),
        );
        expect(response.headers, {
          'content-type': type,
          'content-encoding': 'gzip',
          'vary': 'Accept-Encoding',
          'etag': 'W/"v1"',
        });
        expect(gzip.decode(await response.readBytes()), text);
      }
    });

    test('leaves alone what must not or need not change', () async {
      HubResponse html({
        int statusCode = 200,
        String type = 'text/html',
        Map<String, String> headers = const {},
        bool bufferOutput = true,
      }) => HubResponse(
        statusCode: statusCode,
        headers: {'content-type': type, ...headers},
        body: Stream.value(text),
        bufferOutput: bufferOutput,
      );
      for (final (name, response) in [
        ('image', html(type: 'image/png')),
        ('no type', HubResponse(statusCode: 200, body: Stream.value(text))),
        ('events', html(type: 'text/event-stream')),
        ('live', html(bufferOutput: false)),
        ('partial', html(statusCode: 206)),
        ('range', html(headers: {'content-range': 'bytes 0-1/2'})),
        ('encoded', html(headers: {'content-encoding': 'br'})),
        ('fixed', html(headers: {'cache-control': 'public, No-Transform'})),
      ]) {
        expect(await through(response), same(response), reason: name);
      }
      final response = html();
      expect(
        await through(response, policy: GzipPolicy.disabled),
        same(response),
      );
    });

    test('adds only Vary to an answer without a body', () async {
      const given = {'etag': '"v1"', 'vary': 'Origin'};
      const html = {...given, 'content-type': 'text/html'};
      const image = {...given, 'content-type': 'image/png'};
      for (final (method, statusCode, headers, varies) in [
        ('HEAD', 200, {...html, 'content-length': '5000'}, true),
        ('HEAD', 200, image, false),
        ('GET', 304, given, true),
        ('GET', 304, html, true),
        ('GET', 304, image, false),
      ]) {
        final response = await through(
          HubResponse(statusCode: statusCode, headers: headers),
          request: _request(method: method),
        );
        expect(response.headers, {
          ...headers,
          'vary': varies ? 'Origin, Accept-Encoding' : 'Origin',
        }, reason: '$method $statusCode $headers');
      }
    });

    test('sends plain text to a client that refuses gzip', () async {
      final response = await through(
        HubResponse.bytes(
          text,
          contentType: 'text/plain',
          headers: {'etag': '"v1"', 'vary': 'Origin'},
        ),
        request: _request(accept: 'gzip;q=0'),
      );
      expect(response.headers, {
        'content-type': 'text/plain',
        'etag': '"v1"',
        'vary': 'Origin, Accept-Encoding',
      });
      expect(await response.readBytes(), text);
    });

    test('leaves short responses alone, in however many pieces', () async {
      for (final size in [0, 1, policy.minBytes - 1, policy.minBytes]) {
        final body = text.sublist(0, size);
        final response = await through(
          HubResponse.stream(
            Stream.fromIterable([
              for (final byte in body) [byte],
            ]),
            headers: {'content-type': 'text/plain', 'content-length': '$size'},
          ),
        );
        final compressed = size == policy.minBytes;
        expect(
          response.headers['content-encoding'],
          compressed ? 'gzip' : null,
          reason: '$size',
        );
        expect(response.headers['content-length'], compressed ? null : '$size');
        final received = await response.readBytes();
        expect(compressed ? gzip.decode(received) : received, body);
      }
    });

    test('compresses all of a body that comes in pieces', () async {
      // More than what is held back at first, so that every part of the way is
      // used: the start, what follows it, and an empty piece between them.
      for (final size in [1, 100, policy.minBytes, 5000]) {
        final response = await through(
          HubResponse.stream(
            Stream.fromIterable([
              for (var i = 0; i < text.length; i += size) ...[
                text.sublist(i, min(i + size, text.length)),
                <int>[],
              ],
            ]),
            headers: {'content-type': 'text/plain'},
          ),
        );
        expect(response.headers['content-encoding'], 'gzip');
        expect(
          gzip.decode(await response.readBytes()),
          text,
          reason: 'pieces of $size bytes',
        );
      }
    });

    test('starts as soon as there is enough to compress', () async {
      final source = StreamController<List<int>>();
      // Not awaited: it completes only once somebody reads the rest.
      addTearDown(() => unawaited(source.close()));
      source.add(text.sublist(0, policy.minBytes));
      // The rest is still to come: waiting for it would delay the page.
      final response = await through(
        HubResponse.stream(
          source.stream,
          headers: {'content-type': 'text/plain'},
        ),
      ).timeout(const Duration(seconds: 5));
      expect(response.headers['content-encoding'], 'gzip');
    });

    test('keeps the status of the response', () async {
      for (final accept in ['gzip', 'identity']) {
        for (final body in [text, text.sublist(0, 10)]) {
          final response = await through(
            HubResponse.bytes(body, statusCode: 404, contentType: 'text/html'),
            request: _request(accept: accept),
          );
          expect(response.statusCode, 404, reason: '$accept ${body.length}');
        }
      }
    });

    test('names Accept-Encoding only once in Vary', () async {
      for (final (given, expected) in [
        ('accept-encoding', 'accept-encoding'),
        ('Origin, ACCEPT-ENCODING', 'Origin, ACCEPT-ENCODING'),
        ('*', '*'),
        (' ', 'Accept-Encoding'),
        // Not the same header, only the same start.
        ('Accept', 'Accept, Accept-Encoding'),
      ]) {
        final response = await through(
          HubResponse.bytes(
            text,
            contentType: 'text/plain',
            headers: {'vary': given},
          ),
        );
        expect(response.headers['vary'], expected, reason: '"$given"');
      }
    });

    test('streams, and stops the source when the client leaves', () async {
      final random = Random(1);
      var produced = 0;
      final stopped = Completer<void>();
      Stream<List<int>> endless() async* {
        try {
          while (true) {
            produced++;
            // Does not compress, so that output follows soon.
            yield List.generate(4096, (_) => random.nextInt(256));
          }
        } finally {
          stopped.complete();
        }
      }

      final response = await through(
        HubResponse.stream(endless(), headers: {'content-type': 'text/plain'}),
      );
      expect(produced, lessThan(5));
      expect(await response.read().first, isNotEmpty);
      await stopped.future.timeout(const Duration(seconds: 5));
      expect(produced, lessThan(100));
    });

    test('an error of the body still arrives', () async {
      Stream<List<int>> failing(int bytes) async* {
        yield text.sublist(0, bytes);
        throw StateError('source failed');
      }

      HubResponse response(int bytes) => HubResponse.stream(
        failing(bytes),
        headers: {'content-type': 'text/plain'},
      );
      // While its start is held back: before anything was sent.
      await expectLater(through(response(10)), throwsStateError);
      // Later: in the stream, so that the client sees a broken response.
      final started = await through(response(5000));
      await expectLater(started.readBytes(), throwsStateError);
    });
  });
}
