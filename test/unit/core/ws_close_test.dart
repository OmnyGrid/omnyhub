import 'package:omnyhub/omnyhub.dart';
import 'package:test/test.dart';

void main() {
  test('forException echoes the HTTP status of the exception', () {
    // Clients act on these numbers, so they are spelled out.
    const codes = {
      400: 4401, // no code of its own: a refusal
      401: 4401,
      403: 4403,
      404: 4404,
      429: 4429,
      500: 4500,
      502: 4502,
      503: 4502,
      504: 4502,
    };
    for (final MapEntry(key: status, value: code) in codes.entries) {
      final exception = AppException(
        code: 'any',
        message: 'any',
        statusCode: status,
      );
      expect(WsCloseCodes.forException(exception), code, reason: '$status');
    }
  });
}
