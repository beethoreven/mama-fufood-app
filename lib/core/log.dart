import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:characters/characters.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'constants.dart';

/// 手機上的結構化記錄檔。只存在 App 私有空間,不會自動上傳;
/// 使用者主動送出「遇到問題」的意見回饋時才附上。
///
/// ★ 白名單寫法:只收事件代碼、數字與選項值,不收自由文字;錯誤訊息只留說明(見 [reason]),先遮蔽再截斷。
///   不記寶寶名稱、備註與紀錄內容(連吃了哪種食材都不記)。
/// - 同一個錯誤連續重複時只記一筆加上次數,避免錯誤迴圈把一週的記錄洗掉。
/// - 只保留 7 天;記錄檔總共 2 MB 上限,超過時先刪最舊的。
/// - debug 版印出所有等級;release 版只記 info 以上,也不印到 logcat。
abstract final class AppLog {
  static Directory? _dir;
  static final List<String> _pending = [];
  static String? _lastKey;
  static int _repeat = 0;
  static Future<void> _writing = Future.value();

  /// 遮蔽用的寶寶名稱(App 知道自己的寶寶叫什麼,逐字比對)。
  static List<String> babyNames = const [];

  /// 遮蔽用的 Google 帳號顯示名稱(通常是本名;登入、登出時由 AuthService 設定)。
  static String? accountName;

  static final _safeValue = RegExp(r'^[A-Za-z0-9_.:\-/]{0,48}$');

  static Future<void> init(String noBackupDir) async {
    final dir = Directory(p.join(noBackupDir, 'diagnostics'));
    await dir.create(recursive: true);
    _dir = dir;
    await prune();
    final pending = List<String>.of(_pending);
    _pending.clear();
    for (final line in pending) {
      _append(line);
    }
  }

  static void debug(String code, [Map<String, Object?> fields = const {}]) {
    if (kDebugMode) _log('debug', code, fields);
  }

  static void info(String code, [Map<String, Object?> fields = const {}]) => _log('info', code, fields);

  static void warn(String code, [Map<String, Object?> fields = const {}]) => _log('warn', code, fields);

  static void error(String code, Object error, [StackTrace? stack, Map<String, Object?> fields = const {}]) {
    _log('error', code, {
      ...fields,
      'type': error.runtimeType.toString(),
      'msg': redact(reason(error)),
      if (stack != null) 'stack': _shortStack(stack),
    }, allowText: true);
  }

  static void _log(String level, String code, Map<String, Object?> fields, {bool allowText = false}) {
    final clean = <String, Object?>{};
    fields.forEach((k, v) {
      if (v == null || v is num || v is bool) {
        clean[k] = v;
      } else if (v is String && (allowText || _safeValue.hasMatch(v))) {
        clean[k] = v;
      } else if (v is Enum) {
        clean[k] = v.name;
      }
      // 其他型別(自由文字、物件)一律不記。
    });
    final key = '$level|$code|${jsonEncode(clean)}';
    if (key == _lastKey) {
      _repeat += 1;
      return;
    }
    if (_repeat > 0) {
      _emit('info', 'log.repeat', {'n': _repeat});
      _repeat = 0;
    }
    _lastKey = key;
    _emit(level, code, clean);
  }

  static void _emit(String level, String code, Map<String, Object?> fields) {
    final line = jsonEncode({'t': DateTime.now().toUtc().toIso8601String(), 'lv': level, 'c': code, ...fields});
    if (kDebugMode) debugPrint('[mff] $line');
    if (_dir == null) {
      if (_pending.length < 500) _pending.add(line);
      return;
    }
    _append(line);
  }

  static void _append(String line) {
    final dir = _dir!;
    _writing = _writing.then((_) async {
      final day = DateTime.now().toUtc().toIso8601String().substring(0, 10).replaceAll('-', '');
      final file = File(p.join(dir.path, 'log-$day.jsonl'));
      await file.writeAsString('$line\n', mode: FileMode.append, flush: false);
    }).catchError((Object _) {});
  }

  /// 刪掉超過 7 天的檔案,並維持總大小在 2 MB 以內(先刪最舊的)。
  static Future<void> prune() async {
    final dir = _dir;
    if (dir == null) return;
    final cutoff = DateTime.now().subtract(Timing.logRetention);
    final files = <File>[];
    await for (final e in dir.list()) {
      if (e is File) files.add(e);
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    var total = 0;
    final keep = <File>[];
    for (final f in files) {
      final stat = await f.stat();
      if (stat.modified.isBefore(cutoff)) {
        await f.delete();
      } else {
        keep.add(f);
        total += stat.size;
      }
    }
    while (total > Timing.logMaxBytes && keep.length > 1) {
      final oldest = keep.removeAt(0);
      total -= await oldest.length();
      await oldest.delete();
    }
  }

  /// 主動登出清資料時:記錄檔全部刪掉。不然下一個帳號送意見回饋時,會帶出前一個帳號最近 7 天的使用記錄。
  static Future<void> clearAll() async {
    // 先等還在寫的寫完,不然它會在刪完之後又建出檔案;寫不完(例如檔案系統卡住)也不無限等。
    try {
      await _writing.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      AppLog.warn('log.clear_waited');
    }
    _pending.clear();
    _lastKey = null;
    _repeat = 0;
    final dir = _dir;
    if (dir == null || !await dir.exists()) return;
    await for (final e in dir.list()) {
      if (e is File) await e.delete();
    }
  }

  /// 測試用:換一個資料夾重新開始;null 是不寫檔。
  @visibleForTesting
  static Future<void> debugRestart(String? noBackupDir) async {
    await _writing;
    _dir = null;
    _pending.clear();
    _lastKey = null;
    _repeat = 0;
    if (noBackupDir != null) await init(noBackupDir);
  }

  /// 最近 7 天的記錄(送意見回饋用)。
  static Future<List<Map<String, Object?>>> recent() async {
    await _writing;
    final dir = _dir;
    if (dir == null) return const [];
    await prune();
    final files = [await for (final e in dir.list()) if (e is File && e.path.endsWith('.jsonl')) e]
      ..sort((a, b) => a.path.compareTo(b.path));
    final out = <Map<String, Object?>>[];
    for (final f in files) {
      for (final line in await f.readAsLines()) {
        try {
          out.add((jsonDecode(line) as Map).cast<String, Object?>());
        } catch (_) {}
      }
    }
    return out;
  }

  static final _databaseError = RegExp(r'SqliteException\(\d+\)');

  /// 錯誤的說明,不含資料本身。
  ///
  /// ★ 資料庫的錯誤訊息會附上整句 SQL 和當時要寫入的值(寶寶名稱、備註),FormatException 會附上讀不懂的那段
  ///   原文。遮蔽只認得固定的樣式與已經存在的寶寶名稱,認不出這些(例如正在新增、改名或匯入的寶寶)。所以前者
  ///   只留錯誤代碼(例如 13 是空間已滿),後者只留說明。
  static String reason(Object error) {
    if (error is FormatException) return error.message;
    final text = error.toString();
    if (!text.contains('SqliteException(')) return text;
    return {for (final m in _databaseError.allMatches(text)) m[0]!}.join(', ');
  }

  static String _shortStack(StackTrace stack) =>
      stack.toString().split('\n').where((l) => l.trim().isNotEmpty).take(25).map(redact).join('\n');

  // ★ 以「一長串字」開頭的樣式不能沒有限制(這裡和 _fileName):每個字都會當成開頭,各往後找一遍,沒有空白的
  //   一萬多字就要好幾秒。@ 前面最多 64 字是 Email 的規格。這裡不能像 _fileName 一樣看前一個字:兩個 Email
  //   緊接在一起時,第二個會漏掉。
  static final _email = RegExp(r'[A-Za-z0-9._%+\-]{1,64}@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}');
  static final _jwt = RegExp(r'eyJ[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+');
  static final _token = RegExp(r'\b(?:ya29|1//)[A-Za-z0-9_\-.]+');
  static final _bearer = RegExp(r'(Bearer\s+)\S+', caseSensitive: false);
  static final _query = RegExp(r'(https?://[^\s?#"]+)\?[^\s"]*');
  static final _quoted = RegExp(r'"[^"]{1,200}"|「[^」]{1,200}」|' r"'[^']{1,200}'");
  // 台灣的手機(09xx 或 +886 9xx)與市話(0x 開頭、可加括號),數字間可以有空白或連字號。
  static final _phone = RegExp(r'(?<![\w+])(?:\+886[-\s]?9|09)\d{2}[-\s]?\d{3}[-\s]?\d{3}(?!\d)|'
      r'(?<![\w(])\(?0\d{1,2}\)?[-\s]?\d{3,4}[-\s]?\d{4}(?!\d)');
  // Android ID 這類 16 位十六進位的裝置識別碼。
  static final _deviceId = RegExp(r'\b[0-9a-fA-F]{16}\b');
  // 只從一串字的第一個字開始找;一串裡有副檔名的話,從頭就找得到。
  static final _fileName = RegExp(
      r'(?<![^\s/\\:"])[^\s/\\:"]+\.(mff|jpg|jpeg|png|webp|gif|heic|heif|json|zip|sqlite)\b',
      caseSensitive: false);
  static final _ip = RegExp(r'\b\d{1,3}(?:\.\d{1,3}){3}\b');
  // 雲端硬碟的檔案編號這類長字串;紀錄的 UUID 保留(除錯需要),所以排除 UUID 的形狀。
  // 前後都要是整段字串的邊界(不能接在字母、數字、- 後面),否則 UUID 第一段之後的 27 個字會被當成檔案編號。
  static final _driveId = RegExp(r'(?<![\w-])(?![0-9a-fA-F]{8}-[0-9a-fA-F]{4}-)[A-Za-z0-9_\-]{25,}(?![\w-])');

  /// 遮蔽個人資料與憑證,再截斷到 300 字。
  static String redact(String text) {
    var t = text;
    for (final name in babyNames) {
      if (name.isNotEmpty) t = t.replaceAll(name, '[寶寶]');
    }
    final account = accountName?.trim() ?? '';
    // 一個字的名稱太容易誤傷其他文字,兩個字以上才比對。
    if (account.characters.length >= 2) t = t.replaceAll(account, '[姓名]');
    t = t
        .replaceAll(_jwt, '[token]')
        .replaceAll(_token, '[token]')
        .replaceAllMapped(_bearer, (m) => '${m[1]}[token]')
        .replaceAll(_email, '[email]')
        .replaceAllMapped(_query, (m) => '${m[1]}?[…]')
        .replaceAllMapped(_fileName, (m) => '[檔名].${m[1]}')
        .replaceAll(_quoted, '"[文字]"')
        .replaceAll(_ip, '[ip]')
        .replaceAll(_phone, '[電話]')
        .replaceAll(_deviceId, '[id]')
        .replaceAll(_driveId, '[id]');
    return t.length > 300 ? '${t.substring(0, 300)}…' : t;
  }
}

/// 記錄用:例外的說明裡拿掉選到的檔案的路徑與檔名(檔名可能是任何東西,記錄的遮蔽只認得常見的副檔名)。
class ErrorWithoutNames {
  ErrorWithoutNames(this.error, this.names);

  final Object error;
  final List<String> names;

  @override
  String toString() {
    var text = AppLog.reason(error);
    for (final name in [...names]..sort((a, b) => b.length - a.length)) {
      if (name.isNotEmpty) text = text.replaceAll(name, '[檔名]');
    }
    // 記錄的 type 欄位會是這個類別:原本的類型放在說明前面。
    return '${error.runtimeType}: $text';
  }
}
