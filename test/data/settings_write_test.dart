import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';

/// 設定值沒變就不寫:每次寫入都會讓監看設定的畫面重算。
void main() {
  test('同樣的值再存一次不寫入（監看設定的畫面不重算）；不同的值、刪除照樣寫', () async {
    final store = Store(AppDb(NativeDatabase.memory()));
    addTearDown(store.db.close);
    final seen = <Map<String, String>>[];
    final sub = store.watchSettings().listen(seen.add);
    addTearDown(sub.cancel);
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 20));

    await settle();
    expect(seen, [<String, String>{}]);
    await store.setSetting('k', 'a');
    await settle();
    expect(seen, hasLength(2));
    await store.setSetting('k', 'a');
    await store.setSetting('gone', null);
    await settle();
    expect(seen, hasLength(2), reason: '值沒變、本來就沒有的刪除:都不寫');
    await store.setSetting('k', 'b');
    await store.setSetting('k', null);
    await settle();
    expect(seen.last, <String, String>{});
    expect(await store.getSetting('k'), isNull);
  });

  test('同時存同一個設定：最後一個呼叫的值留下來', () async {
    final store = Store(AppDb(NativeDatabase.memory()));
    addTearDown(store.db.close);
    await store.setSetting('k', 'a');
    await Future.wait([store.setSetting('k', 'b'), store.setSetting('k', 'a')]);
    expect(await store.getSetting('k'), 'a');
  });
}
