import 'dart:async';

/// 對 [items] 逐一做 [run],同時最多 [atOnce] 個。有一個失敗就不再開新的,等進行中的都做完,再丟出第一個錯誤。
Future<void> together<T>(List<T> items, int atOnce, Future<void> Function(T item) run) async {
  var next = 0;
  (Object, StackTrace)? failure;
  Future<void> worker() async {
    while (failure == null && next < items.length) {
      final item = items[next++];
      try {
        await run(item);
      } catch (e, st) {
        failure ??= (e, st);
      }
    }
  }

  await Future.wait([for (var i = 0; i < atOnce && i < items.length; i++) worker()]);
  final failed = failure;
  if (failed != null) Error.throwWithStackTrace(failed.$1, failed.$2);
}

/// 一次只讓一件工作進行,照來的順序:給不能同時用的東西,例如好幾個下載要放進同一個壓縮檔。
class OneAtATime {
  Future<void> _last = Future.value();

  Future<void> call(Future<void> Function() work) {
    final mine = _last.then((_) => work());
    // 失敗的只告訴等它的人,不影響後面排隊的。
    _last = mine.then((_) {}, onError: (Object _) {});
    return mine;
  }
}
