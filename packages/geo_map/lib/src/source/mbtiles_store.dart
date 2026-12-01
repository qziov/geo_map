/// Content-agnostic MBTiles reader shared by the SDK and the app.
///
/// ## What belongs here
///
/// Only "turn an asset into a queryable read-only database" and "read the raw
/// bytes of one tile". Everything that interprets those bytes stays in the
/// caller: [MbtilesTileSource] decompresses gzipped MVT, the app's raster
/// adapter feeds PNG/JPEG straight to the image codec.
///
/// This is why the store takes a **TMS** row, not an XYZ row. MBTiles stores
/// rows bottom-up; callers own the flip (the SDK uses core `TileGrid`, the app
/// uses its pure-Dart `tmsRowFor`). Both compute `(1 << z) - 1 - y`.
///
/// ## Why it lives in `geo_map`, not `geo_map_core`
///
/// `geo_map_core` is pure Dart (no Flutter, only `latlong2`). This reader needs
/// `dart:io`, `sqlite3`, `path_provider` and `rootBundle`.
///
/// ## Two entry points
///
/// * [fromAsset] — full pipeline: copy the bundled asset to a writable dir,
///   verify/repair the cached copy, convert WAL to rollback journal, open.
/// * [openFile] — open an already-on-disk database. Kept public so the app's
///   `MbtilesHandle.openFile` and its pure-file unit tests stay intact.
library;

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/open.dart' show open;
import 'package:sqlite3/sqlite3.dart';

/// OHOS 上把 `package:sqlite3` 的动态库加载器指向系统 sqlite3。
///
/// 为什么需要：`sqlite3` 的 `_defaultOpen()` 只处理
/// android/linux/iOS/macOS/windows，遇到 `ohos` 直接 `UnsupportedError`
/// （`sqlite3/lib/src/ffi/load_library.dart:103`），设备日志就是
/// `Unsupported operation: Unsupported platform: ohos`。
/// 而 OpenHarmony 的 sqlite3 是**系统库**——ohos 版 `sqlite3_flutter_libs` 只注册
/// 一个空 MethodChannel、自带 so 都没有，靠系统 dlopen 即可。
///
/// ⚠️ `overrideForAll` 影响**所有平台**，所以必须按平台闸住：Windows 上强行加载
/// `libsqlite3.so` 会 ERROR_MOD_NOT_FOUND，进而被 [openFile] 判成「缓存损坏」并
/// 删掉合法缓存（app_client 早期踩过这个坑）。
///
/// 放在这里而不是各宿主 `main()`：这是「打开 MBTiles」的前提条件，忘了写就是
/// 静默失败（底图全空），SDK 自己兜住比每个宿主抄一遍可靠。
bool _ohosOpenPatched = false;

void _ensureOhosSqliteOpen() {
  if (_ohosOpenPatched) return;
  _ohosOpenPatched = true;
  if (Platform.operatingSystem != 'ohos') return;
  open.overrideForAll(() {
    // 不用猜库名：逐个打开并**验证符号**，第一个真能提供 sqlite3_open_v2 的胜出。
    // 系统库名在不同 OHOS 版本上有 `libsqlite3.so` / `libsqlite.z.so` 两种写法。
    const candidates = <String>[
      'libsqlite3.so',
      'libsqlite.z.so',
      'libsqlite3.z.so',
      // hap 内置 native lib 的落盘路径（万一系统库被裁剪）
      '/data/storage/el1/bundle/libs/arm64/libsqlite3.so',
    ];
    final tried = <String>[];
    for (final name in candidates) {
      try {
        final lib = DynamicLibrary.open(name);
        if (lib.providesSymbol('sqlite3_open_v2')) {
          debugPrint('[geo_map:mbtiles] ohos sqlite3 -> $name');
          return lib;
        }
        tried.add('$name(无符号)');
      } on ArgumentError {
        tried.add('$name(不存在)');
      }
    }
    // 兜底：符号可能已由系统或其它插件载入本进程。
    final proc = DynamicLibrary.process();
    if (proc.providesSymbol('sqlite3_open_v2')) {
      debugPrint('[geo_map:mbtiles] ohos sqlite3 -> process symbols');
      return proc;
    }
    tried.add('process(无符号)');
    throw StateError('OHOS 上找不到可用的 sqlite3 动态库，已尝试：${tried.join('、')}');
  });
}

/// A read-only handle to one MBTiles database.
class MbtilesStore {
  MbtilesStore._(this._db);

  final Database _db;
  bool _disposed = false;

  /// Open an already-on-disk MBTiles file.
  ///
  /// Returns `null` when the file is missing, is not SQLite, or has no `tiles`
  /// table/view. A missing tile is a normal condition, but an invalid database
  /// is not — callers use this `null` to decide whether to self-heal.
  static MbtilesStore? openFile(String path) {
    if (!File(path).existsSync()) return null;
    // 必须在第一次 sqlite3.open 之前打补丁（ohos 上默认加载器直接抛）。
    _ensureOhosSqliteOpen();
    Database? db;
    try {
      db = sqlite3.open(path, mode: OpenMode.readOnly);
      // MBTiles spec allows `tiles` to be a VIEW, not just a TABLE.
      final rows = db.select(
        "SELECT name FROM sqlite_master "
        "WHERE name='tiles' AND type IN ('table','view')",
      );
      if (rows.isEmpty) {
        db.dispose();
        return null;
      }
      // 读取性能：MBTiles 是「随机小读」模式（每帧几十次按主键取一行），
      // SQLite 默认页缓存只有 2MB、且走 read() 系统调用；手机上一次冷读几十
      // 毫秒并不奇怪。mmap 让页表直接映射文件，cache_size 放大到 8MB，两项
      // 都是连接级参数，只读连接也能设。
      try {
        db.execute('PRAGMA mmap_size = ${64 * 1024 * 1024}');
        db.execute('PRAGMA cache_size = -8192'); // 负值 = KB
      } catch (_) {
        // 老版本/受限平台不支持就算了，不影响正确性。
      }
      final store = MbtilesStore._(db);
      db = null; // ownership transferred to the store
      return store;
    } catch (e) {
      debugPrint('[geo_map:mbtiles] open failed: $path -> $e');
      db?.dispose();
      return null;
    }
  }

  /// Copy a bundled MBTiles asset into `<documents>/[cacheDirName]/` and open it.
  ///
  /// Returns `null` only when the **asset itself is missing** — the app treats
  /// that as "package not shipped yet, skip silently", while the SDK turns it
  /// into a [StateError]. Any other failure throws.
  ///
  /// The cached copy is **content-verified against the asset on every open**
  /// (size first, then a chunked byte compare). Re-shipping an updated asset
  /// under the same filename therefore replaces a stale cache automatically —
  /// no manual cache clearing, no id versioning. The two SQLite header bytes
  /// at offsets 18/19 are excluded because [toRollbackJournal] legitimately
  /// rewrites them (WAL -> DELETE).
  static Future<MbtilesStore?> fromAsset({
    required String assetPath,
    required String cacheDirName,
  }) async {
    final ByteData loaded;
    try {
      loaded = await rootBundle.load(assetPath);
    } catch (_) {
      debugPrint('[geo_map:mbtiles] asset missing: $assetPath');
      return null;
    }
    final bytes = Uint8List.sublistView(
        loaded, loaded.offsetInBytes, loaded.lengthInBytes);

    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, cacheDirName));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final target = File(p.join(dir.path, p.basename(assetPath)));

    debugPrint('[geo_map:mbtiles] open: $assetPath -> $cacheDirName/');
    if (!_matchesAsset(target, bytes)) {
      debugPrint('[geo_map:mbtiles] cache missing/stale — re-copying');
      _deleteTrio(target);
      await _writeCopy(target, bytes, assetPath);
      _toRollbackJournal(target.path);
      debugPrint('[geo_map:mbtiles] copied ${target.lengthSync()} bytes');
    } else {
      debugPrint('[geo_map:mbtiles] cache matches asset '
          '(${target.lengthSync()} bytes)');
    }

    var store = openFile(target.path);
    if (store == null) {
      // 只有「文件真的不是合法 SQLite」才值得自愈。若文件头合法，说明 open 失败
      // 来自平台/加载器/权限这类环境问题（例如鸿蒙上还没打加载器补丁时）——
      // 此时删缓存毫无意义，还会白拷一次几十上百 MB 的包，把真实原因埋掉。
      if (_hasSqliteHeader(target)) {
        throw StateError(
          'MBTiles 无法打开，但文件头合法（疑似平台/加载器问题，缓存已保留）: '
          '$assetPath',
        );
      }
      // Corrupt cache copy (interrupted copy / orphaned -wal or -shm):
      // delete the trio and re-copy once. Self-heal instead of staying broken.
      debugPrint('[geo_map:mbtiles] cache copy corrupt — self-healing');
      _deleteTrio(target);
      await _writeCopy(target, bytes, assetPath);
      _toRollbackJournal(target.path);
      store = openFile(target.path);
      if (store == null) {
        throw StateError('MBTiles re-copy still has no tiles table: $assetPath');
      }
    }
    return store;
  }

  /// 文件头是否为 SQLite 魔数 `SQLite format 3\0`（前 16 字节）。
  ///
  /// 用来把「文件坏了」和「平台打不开」分开：前者才该删缓存重拷，后者删除是纯损失。
  static bool _hasSqliteHeader(File file) {
    const magic = 'SQLite format 3\u0000';
    try {
      if (file.lengthSync() < magic.length) return false;
      final raf = file.openSync(mode: FileMode.read);
      try {
        final head = raf.readSync(magic.length);
        if (head.length != magic.length) return false;
        for (var i = 0; i < magic.length; i++) {
          if (head[i] != magic.codeUnitAt(i)) return false;
        }
        return true;
      } finally {
        raf.closeSync();
      }
    } catch (_) {
      return false;
    }
  }

  static Future<void> _writeCopy(
      File target, Uint8List bytes, String assetPath) async {    await target.writeAsBytes(bytes, flush: true);
    if (target.lengthSync() != bytes.length) {
      await target.delete();
      throw StateError('MBTiles copy incomplete: $assetPath');
    }
  }

  /// Whether the cached copy is byte-identical to the asset.
  /// Header offsets 18/19 (journal mode) are excluded, see [fromAsset].
  static bool _matchesAsset(File target, Uint8List asset) {
    if (!target.existsSync()) return false;
    if (target.lengthSync() != asset.length) return false;
    final raf = target.openSync(mode: FileMode.read);
    try {
      const chunkSize = 1 << 20;
      final buf = Uint8List(chunkSize);
      for (var offset = 0; offset < asset.length; offset += chunkSize) {
        var want = chunkSize;
        if (offset + want > asset.length) want = asset.length - offset;
        final got = raf.readIntoSync(buf, 0, want);
        if (got != want) return false;
        for (var i = 0; i < want; i++) {
          final pos = offset + i;
          if (pos == 18 || pos == 19) continue; // journal-mode bytes
          if (buf[i] != asset[pos]) return false;
        }
      }
      return true;
    } finally {
      raf.closeSync();
    }
  }

  /// MBTiles assets are often in WAL mode. We copy only the main file (no
  /// `-wal` sidecar); a read-only connection then cannot build `-shm`/`-wal`
  /// and refuses to open. Converting to DELETE once removes that trap.
  static void _toRollbackJournal(String path) {
    // 这条路径在 openFile 之前跑，补丁也得在这里先打一次。
    _ensureOhosSqliteOpen();
    Database? db;
    try {
      db = sqlite3.open(path);
      db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
      db.execute('PRAGMA journal_mode = DELETE');
    } catch (_) {
      // Best effort — a non-WAL file simply keeps working.
    } finally {
      db?.dispose();
    }
  }

  /// Delete the main file plus `-wal` and `-shm`. Deleting only the main file
  /// leaves orphan sidecars that will corrupt the next copy too.
  static void _deleteTrio(File db) {
    for (final suffix in const ['', '-wal', '-shm']) {
      try {
        final f = File('${db.path}$suffix');
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }

  /// Raw bytes for one tile. [yTms] must already be flipped to the TMS axis.
  ///
  /// Returns `null` for "no such tile" (ocean, uncached region) — a normal,
  /// frequent outcome. Does **not** decompress: gzip handling belongs to the
  /// vector adapter, raster adapters want the bytes untouched.
  ///
  /// A **database error is thrown, not swallowed**. Callers need to tell
  /// "there is no tile" (cache the miss) from "the query broke" (let the engine
  /// retry with the short network TTL). Both existing adapters already wrap
  /// this call in their own try/catch for exactly that reason.
  Uint8List? tile(int z, int x, int yTms) {
    if (_disposed) return null;
    final rows = _db.select(
      'SELECT tile_data FROM tiles '
      'WHERE zoom_level = ? AND tile_column = ? AND tile_row = ?',
      [z, x, yTms],
    );
    if (rows.isEmpty) return null;
    final data = rows.first['tile_data'];
    return data is Uint8List ? data : null;
  }

  /// A `metadata` value, or `null` when the table/row is missing.
  String? metadata(String name) {
    if (_disposed) return null;
    try {
      final rows = _db.select(
          'SELECT value FROM metadata WHERE name = ?', [name]);
      if (rows.isEmpty) return null;
      final value = rows.first['value'];
      return value is String ? value : null;
    } catch (_) {
      return null;
    }
  }

  /// Actual zoom levels present in `tiles`, as `(min, max)`.
  ///
  /// `metadata.minzoom/maxzoom` often lies (a package may claim z1 while the
  /// z1 level has zero tiles). Prefer this data truth; the SDK uses it, the
  /// app intersects it with its declared package range instead.
  (int?, int?) get tileLevels {
    if (_disposed) return (null, null);
    try {
      final rows = _db.select(
          'SELECT DISTINCT zoom_level FROM tiles ORDER BY zoom_level ASC');
      final levels = [
        for (final row in rows)
          if (row['zoom_level'] is int) row['zoom_level'] as int,
      ];
      if (levels.isEmpty) return (null, null);
      debugPrint('[geo_map:mbtiles] real tile levels: '
          'z${levels.first}..${levels.last} (${levels.length} levels)');
      return (levels.first, levels.last);
    } catch (e) {
      debugPrint('[geo_map:mbtiles] real zoom scan failed: $e');
      return (null, null);
    }
  }

  /// Idempotent: a registry that is disposed twice must not double-close.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _db.dispose();
  }
}
