/// OmnyHub payload compression — for protocols that compress some messages or
/// channels and not others.
///
/// Part of the core library (`package:omnyhub/omnyhub.dart`), and also available
/// on its own because this library **can be imported in a browser build**: it
/// does not depend on `dart:io`. There, [PayloadCompression.isSupported] is
/// `false` and nothing is compressed.
library;

export 'src/compression/payload_compression.dart';
export 'src/shared/errors/hub_exception.dart'
    show HubException, ProtocolException;
