/// Stub for platforms without `dart:io` (web).
///
/// The real implementation lives in `memory_probe_io.dart`; this file keeps
/// the package importable on web, where `/proc` does not exist.
library;

/// A snapshot of the process's memory usage, in kilobytes.
class ProcessMemorySnapshot {
  const ProcessMemorySnapshot({
    required this.rssKb,
    required this.anonKb,
    required this.fileKb,
    required this.shmemKb,
    required this.dataKb,
  });

  final int rssKb;
  final int anonKb;
  final int fileKb;
  final int shmemKb;
  final int dataKb;

  double get anonMb => anonKb / 1024;

  double get fileMb => fileKb / 1024;

  @override
  String toString() => 'anon=${anonMb.toStringAsFixed(1)}MB '
      'file=${fileMb.toStringAsFixed(1)}MB '
      'rss=${(rssKb / 1024).toStringAsFixed(1)}MB';
}

/// Always `null` on platforms without `/proc`.
ProcessMemorySnapshot? readProcessMemory() => null;
