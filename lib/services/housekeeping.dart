import '../core/constants.dart';
import '../core/log.dart';
import 'cache_leftovers.dart';
import 'diagnostics.dart';
import 'photo_service.dart';

/// 暫存檔什麼時候清,集中在這裡;每一種怎麼清,寫在產生它的地方。
///
/// ★ 暫存檔最多留 [Timing.cacheKeep],不能靠 Android 幫忙清:它只在空間不足時才清暫存資料夾,
///   其他資料夾永遠不清。新增一種暫存檔時,開 App([onStart])與回到 App([onReturn])都要處理。
///
/// 紀錄還在用的照片暫存不在這裡:刪之前要先問雲端還有沒有(PhotoService.processCloud)。
class Housekeeping {
  Housekeeping({required this.photos, required this.diagnostics});

  final PhotoService photos;
  final Diagnostics diagnostics;
  static const _leftovers = CacheLeftovers();
  DateTime? _last;

  /// 開 App 時,還沒有任何東西在選、在寫、在下載。
  Future<void> onStart() async {
    _last = DateTime.now();
    await Future.wait([photos.cleanup(), _leftovers.sweep(), diagnostics.pruneCrashText(), AppLog.prune()]);
  }

  /// 從背景回來:App 可能好幾週沒有重新啟動。這時可能正在編輯,或剛從選照片的畫面回來,
  /// 所以只清放了超過期限的。
  Future<void> onReturn() async {
    final last = _last;
    // abs:手機時間被調回去時,上次的時間可能在很久以後。
    if (last != null && DateTime.now().difference(last).abs() < Timing.housekeepingInterval) return;
    _last = DateTime.now();
    await Future.wait([
      photos.cleanup(onlyOld: true),
      _leftovers.sweep(olderThan: Timing.cacheKeep),
      diagnostics.pruneCrashText(),
      AppLog.prune(),
    ]);
  }
}
