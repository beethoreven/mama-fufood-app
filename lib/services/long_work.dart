import 'dart:async';

import 'package:flutter/services.dart';

import '../core/log.dart';

/// 做很久的工作(匯出、匯入、下載或上傳很多照片)時,讓手機不要中途停住它:
///
/// - 掛一則「進行中」的通知(WorkService.kt)。切到別的 App 之後,沒有這則通知的話,手機很快就會停掉 App 的網路,
///   或整個暫停。
/// - 螢幕保持亮著。
///
/// 兩樣都是盡量做:手機不允許時,工作照樣進行。可以同時有好幾件,通知顯示最後更新的那件,全部做完才收掉。
abstract final class LongWork {
  static const _work = MethodChannel('tw.com.tutorarthur.mamafufood/work');
  static const _screen = MethodChannel('tw.com.tutorarthur.mamafufood/screen');

  /// Android 會丟掉太密集的通知更新。
  static const _gap = Duration(seconds: 1);

  static final _running = <Object, String>{};
  static var _watching = 0;
  static Timer? _later;

  /// [work] 用收到的函式更新通知上的文字(不要放寶寶名稱或紀錄內容:鎖定畫面看得到)。
  /// [watched]:使用者按了按鈕正在等:螢幕保持亮著,還沒允許通知的話先問。背景自動做的不要打擾。
  static Future<T> during<T>(String text, Future<T> Function(void Function(String text) tell) work, {bool watched = true}) async {
    final me = Object();
    _say(me, text);
    if (watched && ++_watching == 1) _send(_screen, 'keepOn', true);
    try {
      return await work((text) => _say(me, text));
    } finally {
      _say(me, null);
      if (watched && --_watching == 0) _send(_screen, 'keepOn', false);
    }
  }

  static void _say(Object who, String? text) {
    final was = _running.isNotEmpty;
    final before = _running.remove(who); // 重新放進去,排到最後
    if (text != null) _running[who] = text;
    if (_running.isEmpty) {
      _later?.cancel();
      _later = null;
      if (was) _send(_work, 'stop', null);
    } else if (before == null && text != null) {
      // 每一件新的工作都重新掛一次:前一件(例如背景上傳)掛的時候可能被系統拒絕了。
      _send(_work, 'show', text);
    } else {
      // 等一下再送當時最新的文字,最後一次更新才不會被丟掉。
      _later ??= Timer(_gap, () {
        _later = null;
        _send(_work, 'update', _running.values.last);
      });
    }
  }

  /// 一個接一個送:「收掉」不能跑到「掛上」的前面。
  static Future<void> _queue = Future.value();

  static void _send(MethodChannel channel, String method, Object? value) {
    _queue = _queue.then((_) => channel.invokeMethod<void>(method, value)).catchError((Object e) {
      if (e is! MissingPluginException) AppLog.warn('work.notice_failed', {'method': method, 'type': e.runtimeType.toString()});
    });
  }
}
