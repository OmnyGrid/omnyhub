import 'dart:async';

/// [start], which was read from [rest] already, and then the rest.
///
/// Internal to code that looks at the start of a body before passing all of it
/// on: `gzipResponses` and `ProxyService`.
Stream<List<int>> streamFrom(
  List<int> start,
  StreamIterator<List<int>> rest,
) async* {
  try {
    yield start;
    while (await rest.moveNext()) {
      yield rest.current;
    }
  } finally {
    // The client may leave before the end: then stop the source too.
    await rest.cancel();
  }
}
