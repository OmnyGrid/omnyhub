import 'dart:convert';

/// Shortens [reason] to the 123 bytes a WebSocket close frame has room for.
///
/// `dart:io` refuses a longer one with an error that no caller can catch, and
/// leaves the peer connected. Reasons are often the message of an exception, so
/// their length is not under the caller's control.
String? fitCloseReason(String? reason) {
  const maxBytes = 123;
  if (reason == null) return null;
  final bytes = utf8.encode(reason);
  if (bytes.length <= maxBytes) return reason;
  const ellipsis = '…';
  var end = maxBytes - utf8.encode(ellipsis).length;
  // Step back to the start of a character: the others match 10xxxxxx.
  while (bytes[end] & 0xC0 == 0x80) {
    end--;
  }
  return '${utf8.decode(bytes.sublist(0, end))}$ellipsis';
}
