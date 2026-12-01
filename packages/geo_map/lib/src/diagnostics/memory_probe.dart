/// Platform-agnostic entry point for the process memory probe.
///
/// Uses `dart:io` where available and falls back to a stub on web.
library;

export 'memory_probe_stub.dart'
    if (dart.library.io) 'memory_probe_io.dart';
