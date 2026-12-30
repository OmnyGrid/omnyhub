/// OmnyHub gzip — for clients and custom transports that share the gzip rules
/// of a hub but do not run one.
///
/// Part of the core library (`package:omnyhub/omnyhub.dart`), and also available
/// on its own because this library does not load the transports, TLS and proxy
/// code. A program that is started from source starts noticeably faster without
/// them. It depends on `dart:io`.
library;

export 'src/http/gzip.dart' show GzipPolicy;
export 'src/shared/errors/hub_exception.dart'
    show AppException, HubException, ValidationException;
