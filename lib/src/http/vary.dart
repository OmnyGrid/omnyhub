/// Adds [name] to the `Vary` value [existing], keeping what a handler already
/// varies on (a proxied response may well carry `vary: accept-encoding`).
///
/// Internal to the HTTP middleware: `cors` and `gzipResponses`.
String mergeVary(String? existing, String name) {
  if (existing == null || existing.trim().isEmpty) return name;
  final wanted = name.toLowerCase();
  final present = existing.split(',').map((part) => part.trim().toLowerCase());
  if (present.contains(wanted) || present.contains('*')) return existing;
  return '$existing, $name';
}
