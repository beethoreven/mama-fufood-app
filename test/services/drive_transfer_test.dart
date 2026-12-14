import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mama_fufood/services/drive_store.dart';
import 'package:mama_fufood/services/drive_transfer.dart';

/// 在本機開一個照 Google 續傳規則回應的伺服器,可以故意斷線。
class _Drive {
  late final HttpServer server;
  final got = BytesBuilder();
  Uint8List content = Uint8List(0);
  final ranges = <String>[];
  final tokens = <String>[];
  var sessions = 0;

  /// 每次請求先看這裡要不要搗亂;回傳 true 表示已經處理掉。
  Future<bool> Function(HttpRequest request)? trouble;

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      try {
        tokens.add(r.headers.value('authorization') ?? '');
        if (trouble != null && await trouble!(r)) return;
        await switch (r.method) { 'POST' => _begin(r), 'PUT' => _receive(r), _ => _give(r) };
      } catch (_) {
        // 測試故意斷線
      }
    });
  }

  Uri get host => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> _begin(HttpRequest r) async {
    await r.drain<void>();
    sessions++;
    got.clear();
    r.response.headers.set('location', '$host/session/$sessions');
    await r.response.close();
  }

  Future<void> _receive(HttpRequest r) async {
    final range = r.headers.value('content-range')!;
    ranges.add(range);
    final total = int.parse(range.split('/').last);
    final from = RegExp(r'bytes (\d+)-').firstMatch(range);
    if (from != null) expect(int.parse(from.group(1)!), got.length, reason: '要從收到的地方接著傳');
    await for (final part in r) {
      got.add(part);
    }
    await answer(r, total);
  }

  Future<void> answer(HttpRequest r, int total) async {
    if (got.length == total) {
      r.response.headers.contentType = ContentType.json;
      r.response.write(jsonEncode({'id': 'new', 'name': 'a.mff', 'size': '$total'}));
    } else {
      r.response.statusCode = 308;
      if (got.length > 0) r.response.headers.set('range', 'bytes=0-${got.length - 1}');
    }
    await r.response.close();
  }

  Future<void> _give(HttpRequest r) async {
    final range = r.headers.value('range')!;
    ranges.add(range);
    final from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
    r.response.statusCode = 206;
    r.response.headers.set('content-range', 'bytes $from-${content.length - 1}/${content.length}');
    r.response.contentLength = content.length - from;
    r.response.add(content.sublist(from));
    await r.response.close();
  }

  /// 只收(或只給)一部分就把連線切斷。
  Future<void> cut(HttpRequest r, int keep) async {
    if (r.method == 'PUT') {
      var left = keep;
      await for (final part in r) {
        got.add(part.sublist(0, min(left, part.length)));
        left -= min(left, part.length);
        if (left == 0) break;
      }
      (await r.response.detachSocket(writeHeaders: false)).destroy();
    } else {
      final from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(r.headers.value('range')!)!.group(1)!);
      ranges.add(r.headers.value('range')!);
      r.response.statusCode = 206;
      r.response.headers.set('content-range', 'bytes $from-${content.length - 1}/${content.length}');
      r.response.contentLength = content.length - from;
      final socket = await r.response.detachSocket();
      socket.add(content.sublist(from, from + keep));
      await socket.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      socket.destroy();
    }
  }
}

void main() {
  test('一直沒有進度：次數試完、時間也到了才放棄；有進度就重新算', () async {
    const wait = Duration(milliseconds: 1);
    final p = Patience(waits: [wait, wait * 2], giveUp: const Duration(milliseconds: 60));
    expect([p.next(), p.next(), p.next()], [wait, wait * 2, wait * 2], reason: '時間還沒到，一直用最後一個');
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(p.next(), isNull);
    p.progress();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect([p.next(), p.next(), p.next()], [wait, wait * 2, null], reason: '被暫停很久回來，還是先試過才放棄');
  });

  const chunk = 256 * 1024;
  late Directory tmp;
  late _Drive drive;
  late File source, target;
  late Uint8List bytes;
  var token = 't1';

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('mff_transfer_');
    drive = _Drive();
    await drive.start();
    final random = Random(7);
    bytes = Uint8List.fromList([for (var i = 0; i < chunk * 4 + 1234; i++) random.nextInt(256)]);
    source = File('${tmp.path}/a.mff')..writeAsBytesSync(bytes);
    target = File('${tmp.path}/back.mff');
    drive.content = bytes;
    token = 't1';
  });

  tearDown(() async {
    await drive.server.close(force: true);
    tmp.deleteSync(recursive: true);
  });

  DriveTransfer transfer({Duration quiet = const Duration(seconds: 5), int tries = 4}) => DriveTransfer(
        token: () async => token,
        dropToken: (_) async => token = 't2',
        host: drive.host,
        chunk: chunk,
        quiet: quiet,
        patience: Patience(waits: List.filled(tries, const Duration(milliseconds: 5)), giveUp: Duration.zero),
      );

  Future<Map<String, Object?>> upload(DriveTransfer t, {TransferProgress? progress}) =>
      t.upload(folderId: 'f', name: 'a.mff', source: source, mime: 'application/octet-stream', fields: 'id', progress: progress);

  Matcher problem(String kind) => throwsA(isA<CloudError>().having((e) => e.kind, 'kind', kind));

  test('上傳：分段送完，內容一樣', () async {
    final seen = <int>[];
    final file = await upload(transfer(), progress: (done, total, {waiting = false}) => seen.add(done));
    expect(file['id'], 'new');
    expect(drive.got.toBytes(), bytes);
    expect(drive.ranges, hasLength(5));
    expect(seen.last, bytes.length);
    expect(seen, [...seen]..sort());
  });

  test('上傳途中斷線：從雲端收到的地方接著傳，不重頭來', () async {
    var cuts = 0;
    final waited = <bool>[];
    drive.trouble = (r) async {
      if (r.method != 'PUT' || r.headers.value('content-range')!.contains('*') || cuts >= 3) return false;
      cuts++;
      await drive.cut(r, 100000);
      return true;
    };
    await upload(transfer(), progress: (done, total, {waiting = false}) => waited.add(waiting));
    expect(cuts, 3);
    expect(drive.sessions, 1);
    expect(drive.got.toBytes(), bytes);
    expect(waited, contains(true));
  });

  test('最後一段送到了、回覆卻遺失：不會多傳一份', () async {
    var lost = false;
    drive.trouble = (r) async {
      if (lost || r.method != 'PUT' || !r.headers.value('content-range')!.startsWith('bytes ${chunk * 4}-')) return false;
      lost = true;
      await drive.cut(r, 1234);
      return true;
    };
    expect((await upload(transfer()))['id'], 'new');
    expect(lost, isTrue);
    expect(drive.sessions, 1);
    expect(drive.got.toBytes(), bytes);
  });

  test('傳完了，但是回覆裡沒有檔案資料：不再重傳', () async {
    var asked = 0;
    drive.trouble = (r) async {
      if (r.method != 'PUT' || !r.headers.value('content-range')!.startsWith('bytes ${chunk * 4}-')) return false;
      asked++;
      await r.drain<void>();
      await r.response.close();
      return true;
    };
    expect(await upload(transfer()), isEmpty);
    expect(asked, 1);
  });

  test('連線卡住沒有動靜：中斷後接著傳', () async {
    var stuck = false;
    drive.trouble = (r) async {
      if (stuck || r.method != 'PUT') return false;
      return stuck = true; // 永遠不回應
    };
    await upload(transfer(quiet: const Duration(milliseconds: 300)));
    expect(stuck, isTrue);
    expect(drive.got.toBytes(), bytes);
  });

  test('上傳途中權杖過期：換一張接著傳', () async {
    drive.trouble = (r) async {
      if (drive.got.length < chunk * 2 || r.headers.value('authorization') == 'Bearer t2') return false;
      await r.drain<void>();
      r.response.statusCode = 401;
      await r.response.close();
      return true;
    };
    await upload(transfer());
    expect(drive.tokens.last, 'Bearer t2');
    expect(drive.sessions, 1);
    expect(drive.got.toBytes(), bytes);
  });

  test('工作階段失效：重新開始', () async {
    drive.trouble = (r) async {
      if (r.method != 'PUT' || drive.sessions > 1 || drive.got.length < chunk) return false;
      await r.drain<void>();
      r.response.statusCode = 404;
      await r.response.close();
      return true;
    };
    await upload(transfer(tries: 1));
    expect(drive.sessions, 2);
    expect(drive.got.toBytes(), bytes);
  });

  test('雲端滿了：馬上失敗，不重試', () async {
    var asked = 0;
    drive.trouble = (r) async {
      asked++;
      await r.drain<void>();
      r.response.statusCode = 403;
      r.response.write(jsonEncode({
        'error': {
          'errors': [
            {'reason': 'storageQuotaExceeded'}
          ]
        }
      }));
      await r.response.close();
      return true;
    };
    await expectLater(upload(transfer()), problem('storage_full'));
    expect(asked, 1);
  });

  test('一直連不上：試完次數才放棄', () async {
    var asked = 0;
    drive.trouble = (r) async {
      if (r.method == 'POST') return false;
      asked++;
      (await r.response.detachSocket(writeHeaders: false)).destroy();
      return true;
    };
    await expectLater(upload(transfer(tries: 3)), problem('network'));
    expect(asked, 4);
  });

  test('雲端全收到了卻一直不說完成：試完次數就放棄，不會一直問', () async {
    var asked = 0;
    drive.trouble = (r) async {
      if (r.method != 'PUT' || drive.got.length < bytes.length) return false;
      asked++;
      r.response.statusCode = 308;
      r.response.headers.set('range', 'bytes=0-${bytes.length - 1}');
      await r.response.close();
      return true;
    };
    final last = drive.trouble!;
    drive.trouble = (r) async {
      if (await last(r)) return true;
      if (r.method != 'PUT' || !r.headers.value('content-range')!.startsWith('bytes ${chunk * 4}-')) return false;
      await for (final part in r) {
        drive.got.add(part);
      }
      return last(r);
    };
    await expectLater(upload(transfer(tries: 3)), problem('network'));
    expect(asked, lessThan(8));
  });

  test('下載途中斷線：從斷掉的地方接著下載', () async {
    var cuts = 0;
    drive.trouble = (r) async {
      if (cuts >= 2) return false;
      cuts++;
      await drive.cut(r, 300000);
      return true;
    };
    await transfer().download('x', target);
    expect(target.readAsBytesSync(), bytes);
    expect(drive.ranges, hasLength(3));
    expect(drive.ranges.first, 'bytes=0-');
    expect(drive.ranges.last, isNot('bytes=0-'));
  });

  test('下載時雲端找不到檔案：馬上失敗', () async {
    drive.trouble = (r) async {
      r.response.statusCode = 404;
      await r.response.close();
      return true;
    };
    await expectLater(transfer().download('x', target), problem('not_found'));
  });
}
