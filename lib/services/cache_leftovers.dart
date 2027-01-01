import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/files.dart';
import '../core/log.dart';
import '../core/text.dart';

/// 正在處理的檔案放哪裡,以及選檔、匯出匯入留下的怎麼清。
///
/// ★ 正在處理的檔案(選好還沒存檔的照片、匯出匯入的工作檔、下載到一半的照片)一律放在 [workDir],
///   不能放在暫存資料夾(cache):手機空間不足時,Android 會定時清掉每個 App 的 cache,
///   App 正在前景使用、檔案才剛寫好也一樣。cache 只放「不見了也能再拿一次」的東西。
///
/// Android 的選擇器不會給 App 使用者的原檔,而是先複製一份到暫存資料夾,用完也不會刪:
/// - 選照片(image_picker):`<cache>/<uuid>/<檔名>`,原始大小、含所有附帶資訊。
/// - 選匯入檔(file_picker):`<cache>/file_picker/<uuid>/<檔名>`。
/// - 存檔時覆蓋既有的檔案(file_picker 的 saveFileFromStream):先把整份寫到 `<cache>/file_picker_save/save*.tmp`,
///   最後才寫進使用者選的檔案;存到一半被關掉就留下一份完整、可讀的資料(例如不加密的匯出檔)。
///
/// 所以選完馬上搬進 [workDir]([take]),用完就刪([removePicked]);中途被關掉留下的,開 App 時清掉([sweep])。
/// 只動暫存資料夾與 [workDir] 裡的東西,不會動到使用者自己的檔案。
/// 這兩種路徑是外掛自己決定的,升級外掛時要再確認一次。
class CacheLeftovers {
  const CacheLeftovers();

  /// 選好、還沒存檔的照片(PhotoService)。
  static const draftFolder = 'photo_draft';

  /// 選擇器複製的檔案搬過來的地方。
  static const pickedFolder = 'picked';

  /// 正在從雲端下載的照片(PhotoService)。
  static const downloadFolder = 'photo_download';
  static const exportPrefix = 'export_';
  static const importPrefix = 'import_';
  static const _filePickerFolder = 'file_picker';
  static const _filePickerSaveFolder = 'file_picker_save';
  static final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', caseSensitive: false);

  /// 正在處理的檔案放的地方:App 自己的資料夾,系統不會清,也不在自動備份的範圍(只備份 db/)。
  static Future<Directory> workDir([String? name]) async {
    final d = Directory(p.join((await getApplicationSupportDirectory()).path, 'work', name));
    await d.create(recursive: true);
    return d;
  }

  /// 選擇器複製到暫存資料夾的那一份,搬進 [workDir] 再用(同一個儲存區,只是改名,不多佔空間)。
  /// 不在暫存資料夾裡的是使用者自己的檔案,不動,直接用原本的。
  Future<File> take(String path) async {
    final tmp = await getTemporaryDirectory();
    if (!await tmp.exists()) return File(path);
    final root = await tmp.resolveSymbolicLinks();
    final copy = await File(path).resolveSymbolicLinks();
    if (!p.isWithin(root, copy)) return File(path);
    final to = p.join((await workDir(pickedFolder)).path, '${newId()}${p.extension(copy)}');
    File moved;
    try {
      moved = await File(copy).rename(to);
    } on FileSystemException {
      moved = await File(copy).copy(to);
      await deleteIfThere(File(copy));
    }
    await _removeEmptyParents(copy, root);
    return moved;
  }

  static Future<void> _removeEmptyParents(String path, String root) async {
    for (var dir = p.dirname(path); p.isWithin(root, dir); dir = p.dirname(dir)) {
      try {
        await Directory(dir).delete(); // 不遞迴:裡面還有別的東西就留著
      } on FileSystemException {
        break;
      }
    }
  }

  /// 刪掉選擇器複製的那一份([take] 搬過的也算),連同外掛為它建的資料夾。其他地方的不動。不會丟出例外。
  Future<void> removePicked(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return;
      // 資料夾本身可能是連結(/data/user/0 → /data/data),先解開再比對。
      final copy = await file.resolveSymbolicLinks();
      if (p.isWithin(await (await workDir()).resolveSymbolicLinks(), copy)) {
        await File(copy).delete();
        return;
      }
      final root = await (await getTemporaryDirectory()).resolveSymbolicLinks();
      if (!p.isWithin(root, copy)) return;
      await File(copy).delete();
      await _removeEmptyParents(copy, root);
    } catch (e) {
      AppLog.warn('cache.picked_not_removed', {'type': e.runtimeType.toString()});
    }
  }

  /// 清掉之前留下的。開 App 時全部清;其他時候要給 [olderThan],才不會刪到正在用的。不會丟出例外。
  Future<void> sweep({Duration? olderThan}) async {
    try {
      // 先整份列出來再刪:之後才建立的是這一次在用的,不在清單裡。
      final found = <FileSystemEntity>[];
      for (final entry in await (await workDir()).list(followLinks: false).toList()) {
        final name = p.basename(entry.path);
        if (entry is! Directory || name.startsWith(exportPrefix) || name.startsWith(importPrefix)) {
          found.add(entry);
        } else if (name != draftFolder || olderThan == null) {
          // 選好還沒存檔的照片:紀錄介面可能還開著,只有開 App 與登出時才清。
          found.addAll(await entry.list(followLinks: false).toList());
        }
      }
      // 暫存資料夾:外掛自己放的,和舊版 App 留下的工作檔(舊版放在這裡)。
      final root = await getTemporaryDirectory();
      for (final entry in await root.exists() ? await root.list(followLinks: false).toList() : const <FileSystemEntity>[]) {
        if (entry is! Directory) continue;
        final name = p.basename(entry.path);
        if (name == draftFolder || name == _filePickerFolder || name == _filePickerSaveFolder) {
          found.addAll(await entry.list(followLinks: false).toList());
        } else if (name.startsWith(exportPrefix) || name.startsWith(importPrefix) || _uuid.hasMatch(name)) {
          found.add(entry);
        }
      }
      var removed = 0, failed = 0;
      for (final entry in found) {
        try {
          if (olderThan != null && DateTime.now().difference((await entry.stat()).modified) <= olderThan) continue;
          await entry.delete(recursive: true);
          removed++;
        } on FileSystemException {
          failed++;
        }
      }
      if (removed > 0 || failed > 0) AppLog.info('cache.swept', {'removed': removed, 'failed': failed});
    } catch (e) {
      AppLog.warn('cache.sweep_failed', {'type': e.runtimeType.toString()});
    }
  }
}
