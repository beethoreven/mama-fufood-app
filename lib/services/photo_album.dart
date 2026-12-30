import 'dart:io';

import 'package:flutter/services.dart';

import '../core/log.dart';

/// 存到手機相簿的結果。
enum AlbumSave {
  saved,

  /// 現在拿不到這個檔案(例如只在雲端,又沒有網路)。
  notHad,

  /// 手機的空間不足。
  noRoom,
  failed,
}

/// 把一個檔案原封不動地複製一份到手機相簿(AlbumChannel.kt)。
class PhotoAlbum {
  const PhotoAlbum([this._copy = _toPhone]);

  static const _channel = MethodChannel('tw.com.tutorarthur.mamafufood/album');

  static Future<void> _toPhone(Map<String, String> file) => _channel.invokeMethod<void>('save', file);

  final Future<void> Function(Map<String, String> file) _copy;

  /// [find]:拿到檔案(手機上的,或現在下載)。
  ///
  /// ★ 找到之後、打開之前,同步可能剛好把檔案刪掉或搬走:再找一次。
  Future<AlbumSave> save(Future<File?> Function() find, {required String ext, required String mime}) async {
    for (var again = true;; again = false) {
      final file = await find();
      if (file == null) return AlbumSave.notHad;
      try {
        await _copy({'path': file.path, 'name': '${nameAt(DateTime.now())}.$ext', 'mime': mime});
        AppLog.info('album.saved', {'mime': mime});
        return AlbumSave.saved;
      } catch (e) {
        final code = e is PlatformException ? e.code : 'error';
        if (code == 'gone' && again) continue;
        AppLog.warn('album.save_failed', {'code': code, 'type': e is PlatformException ? e.message : '${e.runtimeType}'});
        return code == 'no_room' ? AlbumSave.noRoom : AlbumSave.failed;
      }
    }
  }

  /// [t] 這個時間(手機的時鐘)存的檔名。同一秒存兩個的話,Android 會自己在後面加號碼。
  static String nameAt(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '媽媽記副食品_${t.year}${two(t.month)}${two(t.day)}_${two(t.hour)}${two(t.minute)}${two(t.second)}';
  }
}
