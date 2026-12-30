import 'dart:convert';

import 'package:omnyhub/src/transport/close_reason.dart';
import 'package:test/test.dart';

void main() {
  test('leaves alone what fits, up to 123 bytes', () {
    for (final reason in [null, '', 'no', 'x' * 123, '${'é' * 61}x']) {
      expect(fitCloseReason(reason), reason);
    }
  });

  test('shortens the rest between two characters', () {
    // Characters of one to four bytes, and each possible place to cut them.
    for (final character in ['x', 'é', '€', '😀']) {
      for (final start in ['', 'a', 'ab', 'abc']) {
        final reason = '$start${character * 124}';
        final fitted = fitCloseReason(reason)!;
        final size = utf8.encode(fitted).length;
        final why = '$start + $character: $fitted';
        expect(fitted, endsWith('…'), reason: why);
        expect(
          reason,
          startsWith(fitted.substring(0, fitted.length - 1)),
          reason: why,
        );
        // As much as fits: one more character would not.
        expect(size, lessThanOrEqualTo(123), reason: why);
        expect(size + utf8.encode(character).length, greaterThan(123));
      }
    }
  });

  test('shortens what is a single byte too long', () {
    expect(fitCloseReason('x' * 124), '${'x' * 120}…');
  });
}
