import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../core/constants.dart';
import '../core/log.dart';
import 'auth_service.dart';
import 'drive_store.dart';

/// 傳了多少。waiting:連線斷了,正在等著重試。
typedef TransferProgress = void Function(int done, int total, {bool waiting});

/// 斷線之後要等多久、什麼時候放棄(見 [TransferSpec])。
class Patience {
  Patience({this.waits = TransferSpec.waits, this.giveUp = TransferSpec.giveUp});

  final List<Duration> waits;
  final Duration giveUp;
  final _stuck = Stopwatch()..start();
  var failures = 0;

  /// 有進度了:重新算。
  void progress() {
    failures = 0;
    _stuck.reset();
  }

  /// 又失敗了一次:等多久再試;null 是該放棄了。
  ///
  /// 不能只看時間:App 被系統暫停很久再回來時,時間早就過了,卻一次都還沒重試。
  Duration? next() {
    final n = failures++;
    if (n < waits.length) return waits[n];
    return _stuck.elapsed < giveUp ? waits.last : null;
  }

  /// 做 [action],連不上就等一下再試,到該放棄時把例外丟出去。
  Future<T> tryAgain<T>(Future<T> Function() action, {void Function()? waiting}) async {
    while (true) {
      try {
        final result = await action();
        progress();
        return result;
      } catch (e) {
        if (e is! TimeoutException && !(e is CloudError && e.mayRecover)) rethrow;
        final wait = next();
        if (wait == null) rethrow;
        waiting?.call();
        await Future<void>.delayed(wait);
      }
    }
  }
}

/// 大檔(匯出檔可能有幾百 MB)的上傳與下載。
///
/// 不限制總共要多久,只看有沒有進度:連線斷掉、換網路(行動網路 ↔ Wi‑Fi)或太久沒有動靜時,
/// 先問清楚已經到了哪裡,再從那裡接著傳;一直沒有任何進度才放棄(見 [Patience])。
/// googleapis 內建的分段上傳只在伺服器回錯誤代碼時重試,連線一斷就整個失敗,所以這裡自己做。
class DriveTransfer {
  DriveTransfer({
    required this.token,
    required this.dropToken,
    Uri? host,
    this.quiet = TransferSpec.quiet,
    Patience? patience,
    this.chunk = TransferSpec.chunk,
  })  : host = host ?? Uri.parse('https://www.googleapis.com'),
        patience = patience ?? Patience();

  final Future<String> Function() token;
  final Future<void> Function(String token) dropToken;
  final Uri host;
  final Duration quiet;
  final Patience patience;
  final int chunk;

  http.Client? _client;
  String? _token;
  var _refusedInRow = 0;

  /// 上傳,回傳雲端的檔案資料([fields] 指定的欄位)。最後的回覆遺失時,可能只知道傳完了,是空的。
  Future<Map<String, Object?>> upload({
    required String folderId,
    required String name,
    required File source,
    required String mime,
    required String fields,
    TransferProgress? progress,
  }) async {
    final total = await source.length();
    Uri? session;
    var offset = 0, best = 0, ask = false;
    try {
      while (true) {
        try {
          if (session == null) {
            session = await _startSession(folderId, name, mime, total, fields);
            offset = 0;
            ask = false;
          }
          final answer = await _put(session, source, ask || offset >= total ? null : offset, total, progress);
          if (answer.file case final file?) {
            progress?.call(total, total);
            return file;
          }
          if (answer.received > best) {
            best = answer.received;
            patience.progress();
          } else if (answer.received >= total || (!ask && answer.received <= offset)) {
            throw const _Again('no_progress');
          }
          offset = answer.received;
          ask = offset >= total; // 全部收到了卻還沒說完成:再問一次
        } catch (e) {
          if (e is _SessionLost) session = null;
          ask = true;
          await _waitAfter(e, () => progress?.call(offset, total, waiting: true));
        }
      }
    } finally {
      _close();
    }
  }

  /// 下載到檔案,邊收邊寫。
  Future<void> download(String fileId, File target, {TransferProgress? progress}) async {
    final uri = host.replace(path: '/drive/v3/files/$fileId', queryParameters: {'alt': 'media'});
    var have = 0, best = 0;
    var total = 0;
    await target.writeAsBytes(const []);
    try {
      while (true) {
        try {
          final request = http.Request('GET', uri)
            ..headers['accept-encoding'] = 'identity' // 壓縮過就對不上位置,沒辦法接著下載
            ..headers['range'] = 'bytes=$have-';
          final response = await _open(request, _Pulse());
          if (response.statusCode == 416) {
            have = 0;
            throw const _Again('range');
          }
          if (response.statusCode != 200 && response.statusCode != 206) throw await _refused(response);
          final range = RegExp(r'^bytes (\d+)-\d+/(\d+)$').firstMatch(response.headers['content-range'] ?? '');
          // 沒有照要求的位置給,就是整份重來。
          if (response.statusCode == 200 || range == null || int.parse(range.group(1)!) != have) {
            if (response.statusCode == 206) {
              have = 0;
              throw const _Again('range');
            }
            have = 0;
          }
          final size = range != null ? int.parse(range.group(2)!) : response.contentLength;
          total = size ?? 0;
          final out = await target.open(mode: have == 0 ? FileMode.write : FileMode.append);
          final parts = StreamIterator(response.stream);
          try {
            while (await parts.moveNext().timeout(quiet)) {
              await out.writeFrom(parts.current);
              have += parts.current.length;
              if (have > best) {
                best = have;
                patience.progress();
              }
              if (total > 0) progress?.call(have, total);
            }
          } finally {
            await out.close();
            parts.cancel().ignore();
          }
          if (size == null || have == size) return;
          if (have > size) have = 0;
          throw const _Again('cut_off');
        } catch (e) {
          await _waitAfter(e, () => progress?.call(have, total, waiting: true));
        }
      }
    } finally {
      _close();
    }
  }

  Future<Uri> _startSession(String folderId, String name, String mime, int total, String fields) async {
    final request = http.Request(
        'POST', host.replace(path: '/upload/drive/v3/files', queryParameters: {'uploadType': 'resumable', 'fields': fields}))
      ..headers.addAll({
        'content-type': 'application/json; charset=UTF-8',
        'x-upload-content-type': mime,
        'x-upload-content-length': '$total',
      })
      ..body = jsonEncode({
        'name': name,
        'parents': [folderId],
      });
    final response = await _open(request, _Pulse());
    final location = response.headers['location'];
    if (response.statusCode != 200 || location == null) throw await _refused(response);
    await response.stream.drain<void>().timeout(quiet);
    return Uri.parse(location);
  }

  /// 傳從 [from] 開始的一段;null:只問雲端收到哪裡了。
  Future<({Map<String, Object?>? file, int received})> _put(
      Uri session, File source, int? from, int total, TransferProgress? progress) async {
    final pulse = _Pulse();
    final _StreamRequest request;
    if (from == null) {
      request = _StreamRequest('PUT', session, const Stream.empty(), 0)..headers['content-range'] = 'bytes */$total';
    } else {
      final end = from + chunk < total ? from + chunk : total;
      var sent = from;
      final data = source.openRead(from, end).map((part) {
        pulse.beat();
        progress?.call(sent, total); // 這一塊正要送出,所以回報的是它之前的量
        sent += part.length;
        return part;
      });
      request = _StreamRequest('PUT', session, data, end - from)..headers['content-range'] = 'bytes $from-${end - 1}/$total';
    }
    request.followRedirects = false;
    final response = await _open(request, pulse);
    if (response.statusCode == 200 || response.statusCode == 201) {
      final body = await response.stream.bytesToString().timeout(quiet);
      Map<String, Object?> file;
      try {
        file = (jsonDecode(body) as Map).cast<String, Object?>();
      } catch (_) {
        file = const {}; // 傳完了,只是沒有附上檔案資料
      }
      return (file: file, received: total);
    }
    if (response.statusCode == 308) {
      await response.stream.drain<void>().timeout(quiet);
      final last = RegExp(r'-(\d+)$').firstMatch(response.headers['range'] ?? '');
      return (file: null, received: last == null ? 0 : int.parse(last.group(1)!) + 1);
    }
    if (response.statusCode == 404 || response.statusCode == 410) throw const _SessionLost();
    throw await _refused(response);
  }

  /// 送出請求,等到回應開始;太久沒有動靜就當作斷了。
  Future<http.StreamedResponse> _open(http.BaseRequest request, _Pulse pulse) async {
    request.headers['authorization'] = 'Bearer ${_token ??= await token()}';
    final client = _client ??= IOClient(HttpClient()..connectionTimeout = const Duration(seconds: 20));
    final answer = Completer<http.StreamedResponse>();
    client.send(request).then((r) {
      if (!answer.isCompleted) answer.complete(r);
    }, onError: (Object e, StackTrace st) {
      if (!answer.isCompleted) answer.completeError(e, st);
    });
    final watch = Timer.periodic(quiet ~/ 10, (_) {
      if (pulse.quietFor >= quiet && !answer.isCompleted) answer.completeError(TimeoutException('no progress'));
    });
    try {
      final response = await answer.future;
      if (response.statusCode != 401) _refusedInRow = 0;
      return response;
    } finally {
      watch.cancel();
    }
  }

  /// 雲端不接受時要丟出的例外:等一下再試([_Again])或直接失敗([CloudError])。
  Future<Object> _refused(http.StreamedResponse response) async {
    final status = response.statusCode;
    final body = await response.stream.bytesToString().timeout(quiet);
    String? reason;
    try {
      reason = (((jsonDecode(body) as Map)['error'] as Map)['errors'] as List).first['reason'] as String?;
    } catch (_) {
      // 不是雲端硬碟平常的錯誤格式
    }
    AppLog.warn('drive.error', {'status': status, 'reason': reason});
    if (status == 401 && ++_refusedInRow < 3) {
      // 傳到一半權杖過期了:換一張新的,接著傳。
      final old = _token;
      _token = null;
      if (old != null) await dropToken(old);
      return const _Again('token');
    }
    final refusal = driveRefusal(status, reason);
    return refusal.mayRecover ? _Again('$status') : refusal;
  }

  Future<void> _waitAfter(Object e, void Function() tell) async {
    // 再試也不會好的:手機的檔案讀寫失敗(例如空間不足)、沒有登入或權限、雲端明確拒絕。
    if (e is CloudError || e is FileSystemException || e is NotSignedIn || e is DriveNotAuthorized) throw e;
    _close();
    final wait = patience.next();
    AppLog.warn('drive.transfer_retry', {'n': patience.failures, 'why': e is _Again ? e.why : e.runtimeType.toString()});
    if (wait == null) {
      throw const CloudError('network', '連線一直中斷，這次沒有完成。請到網路穩定的地方再試一次');
    }
    tell();
    await Future<void>.delayed(wait);
  }

  void _close() {
    _client?.close();
    _client = null;
  }
}

class _Again implements Exception {
  const _Again(this.why);

  final String why;
}

/// 上傳的工作階段失效了(很少見),要從頭傳。
class _SessionLost extends _Again {
  const _SessionLost() : super('session_lost');
}

class _Pulse {
  final _watch = Stopwatch()..start();

  Duration get quietFor => _watch.elapsed;

  void beat() => _watch.reset();
}

/// 內容直接從檔案讀出來送,不放進記憶體。
class _StreamRequest extends http.BaseRequest {
  _StreamRequest(super.method, super.url, this._data, int length) {
    contentLength = length;
  }

  final Stream<List<int>> _data;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_data);
  }
}
