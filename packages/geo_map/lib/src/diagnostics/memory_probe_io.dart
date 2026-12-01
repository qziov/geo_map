/// Process memory breakdown read from `/proc/self/status`.
///
/// ## Why this exists
///
/// `ProcessInfo.currentRss` is a single number that mixes three very
/// different kinds of pages:
///
/// * **anonymous** — Dart heap, native malloc (jemalloc), stack. Real
///   pressure: the kernel can only reclaim it by swapping or OOM-killing.
/// * **file-backed** — pages of mmap'd files (the MBTiles database, font
///   files). **Evictable at will**: under memory pressure the kernel simply
///   drops them and reads them back from disk later.
/// * **shared** — pages shared with other processes. Costs this process
///   almost nothing.
///
/// A map that rotates over a large mmap'd MBTiles file touches more and more
/// of that file, so `currentRss` climbs fast **without any leak**. Reading
/// `RssAnon` vs `RssFile` separately is the only way to tell "really using
/// more memory" from "more of the database file got paged in".
///
/// This is the single most useful number when chasing a suspected leak on
/// OHOS, where the totals are routinely reported in the tens of gigabytes.
library;

import 'dart:io';

/// A snapshot of the process's memory usage, in kilobytes.
class ProcessMemorySnapshot {
  const ProcessMemorySnapshot({
    required this.rssKb,
    required this.anonKb,
    required this.fileKb,
    required this.shmemKb,
    required this.dataKb,
  });

  /// Total resident set size.
  final int rssKb;

  /// Resident **anonymous** pages: Dart heap + native malloc + stacks.
  /// This is the number that actually indicates pressure.
  final int anonKb;

  /// Resident **file-backed** pages (mmap'd files). Evictable.
  final int fileKb;

  /// Resident **shared** pages.
  final int shmemKb;

  /// `VmData` — the size of the data segment (heap reservations).
  final int dataKb;

  /// Anonymous pages in megabytes.
  double get anonMb => anonKb / 1024;

  /// File-backed pages in megabytes.
  double get fileMb => fileKb / 1024;

  @override
  String toString() =>
      'anon=${anonMb.toStringAsFixed(1)}MB file=${fileMb.toStringAsFixed(1)}MB '
      'rss=${(rssKb / 1024).toStringAsFixed(1)}MB';
}

/// Read the current process's memory breakdown, or `null` if unavailable.
ProcessMemorySnapshot? readProcessMemory() {
  try {
    final status = File('/proc/self/status').readAsStringSync();
    int? valueOf(String key) {
      for (final line in status.split('\n')) {
        if (line.startsWith('$key:')) {
          final parts = line.split(RegExp(r'\s+'));
          if (parts.length >= 2) return int.tryParse(parts[1]);
        }
      }
      return null;
    }

    final rss = valueOf('VmRSS');
    if (rss == null) return null;
    return ProcessMemorySnapshot(
      rssKb: rss,
      anonKb: valueOf('RssAnon') ?? 0,
      fileKb: valueOf('RssFile') ?? 0,
      shmemKb: valueOf('RssShmem') ?? 0,
      dataKb: valueOf('VmData') ?? 0,
    );
  } catch (_) {
    // Some platforms sandbox /proc; the caller simply gets no data.
    return null;
  }
}
