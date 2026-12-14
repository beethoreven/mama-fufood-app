import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mama_fufood/services/long_work.dart';

/// 用真的時間跑:訊息是一個接一個排隊送的,模擬的時間跨不過測試。
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <String>[];

  setUp(() {
    calls.clear();
    for (final name in ['work', 'screen']) {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(MethodChannel('tw.com.tutorarthur.mamafufood/$name'), (call) async {
        calls.add('${call.method} ${call.arguments ?? ''}'.trim());
        return null;
      });
    }
  });

  test('掛上通知、更新、做完收掉；太密集的更新只送最新的', () async {
    final done = Completer<void>();
    late void Function(String) tell;
    final work = LongWork.during('匯出', (t) {
      tell = t;
      return done.future;
    });
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(calls, ['show 匯出', 'keepOn true']);

    tell('匯出：照片 1／2');
    tell('匯出：照片 2／2');
    tell('匯出：加密');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(calls, hasLength(2));
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(calls.skip(2), ['update 匯出：加密']);

    tell('匯出：快做完了');
    done.complete();
    await work;
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(calls.skip(3), ['stop', 'keepOn false']);
  });

  test('同時有兩件：都做完才收掉；背景自動做的不動螢幕', () async {
    final a = Completer<void>(), b = Completer<void>();
    final first = LongWork.during('上傳照片', (_) => a.future, watched: false);
    final second = LongWork.during('匯入', (_) => b.future);
    b.complete();
    await second;
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(calls, ['show 上傳照片', 'show 匯入', 'keepOn true', 'keepOn false', 'update 上傳照片'],
        reason: '第一件可能被系統拒絕了，第二件要再掛一次');
    a.complete();
    await first;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(calls.last, 'stop');
  });

  test('工作失敗也會收掉，錯誤照樣丟出來', () async {
    await expectLater(LongWork.during('匯出', (_) async => throw StateError('x')), throwsStateError);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(calls, ['show 匯出', 'keepOn true', 'stop', 'keepOn false']);
  });

  test('手機不允許：工作照樣做完', () async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('tw.com.tutorarthur.mamafufood/work'),
        (call) async => throw PlatformException(code: 'work_failed'));
    expect(await LongWork.during('匯出', (_) async => 7), 7);
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });
}
