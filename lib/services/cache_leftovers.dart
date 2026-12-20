import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/log.dart';

/// 選檔與匯出匯入留在 App 暫存資料夾(cache)的檔案。
///
/// Android 的選擇器不會給 App 使用者的原檔,而是先複製一份到暫存資料夾,用完也不會刪:
/// - 選照片(image_picker):`<cache>/<uuid>/<檔名>`,原始大小、含所有附帶資訊。
/// - 選匯入檔(file_picker):`<cache>/file_picker/<uuid>/<檔名>`。
/// - 存檔時覆蓋既有的檔案(file_picker 的 saveFileFromStream):先把整份寫到 `<cache>/file_picker_save/save*.tmp`,
///   最後才寫進使用者選的檔案;存到一半被關掉就留下一份完整、可讀的資料(例如不加密的匯出檔)。
///
/// 所以讀完就刪([removePicked]);中途被關掉留下的,開 App 時清掉([sweep])。
/// 只刪暫存資料夾裡的東西,不會動到使用者自己的檔案。
/// 這兩種路徑是外掛自己決定的,升級外掛時要再確認一次。
class CacheLeftovers {
  const CacheLeftovers();

  /// 選好、還沒存檔的照片(PhotoService)。
  static const draftFolder = 'photo_draft';
  static const exportPrefix = 'export_';
  static const importPrefix = 'import_';
  static const _filePickerFolder = 'file_picker';
  static const _filePickerSaveFolder = 'file_picker_save';
  static final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$', caseSensitive: false);

  /// 刪掉選擇器複製的那一份,連同外掛為它建的資料夾。不在暫存資料夾裡的不動。不會丟出例外。
  Future<void> removePicked(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return;
      // 暫存資料夾本身可能是連結(/data/user/0 → /data/data),先解開再比對。
      final root = await (await getTemporaryDirectory()).resolveSymbolicLinks();
      final copy = await file.resolveSymbolicLinks();
      if (!p.isWithin(root, copy)) return;
      await File(copy).delete();
      for (var dir = p.dirname(copy); p.isWithin(root, dir); dir = p.dirname(dir)) {
        try {
          await Directory(dir).delete(); // 不遞迴:裡面還有別的東西就留著
        } on FileSystemException {
          break;
        }
      }
    } catch (e) {
      AppLog.warn('cache.picked_not_removed', {'type': e.runtimeType.toString()});
    }
  }

  /// 清掉之前留下的。開 App 時全部清;其他時候要給 [olderThan],才不會刪到正在用的。不會丟出例外。
  Future<void> sweep({Duration? olderThan}) async {
    try {
      final root = await getTemporaryDirectory();
      if (!await root.exists()) return;
      // 先整份列出來再刪:之後才建立的是這一次在用的,不在清單裡。
      final found = <FileSystemEntity>[];
      for (final entry in await root.list(followLinks: false).toList()) {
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
