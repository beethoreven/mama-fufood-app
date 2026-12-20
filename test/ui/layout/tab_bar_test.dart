import 'package:flutter_test/flutter_test.dart';

import '../harness.dart';

/// 小螢幕(720×1280、密度 3,也就是 240×427 dp)加上 2 倍字:底部頁籤列不能溢出。
/// 四個頁籤都點一次:選到的那個圖示變大、字變粗。用真字型(這個資料夾的 flutter_test_config.dart)。
/// 只看頁籤列(shell.dart):各頁的內容在這個字級另有溢出,版面規格只驗到 1.15 倍(見 harness.dart 的 textScales)。
void main() {
  setUpUiTests();

  const screen = Screen('720x1280', 240, 1280 / 3, top: 24, bottom: 48);

  testWidgets('tab_bar_720x1280_200', (tester) async {
    final services = (await tester.runAsync(seededServices))!;
    final errors = ErrorLog.start();
    try {
      await pumpApp(tester, services, screen, 2.0);
      for (final tab in ['統計', '食材判斷', '腹瀉嘔吐', '行事曆']) {
        await tap(tester, find.text(tab));
      }
    } finally {
      errors.stop();
    }
    final bar = errors.details.where((d) => d.toString().contains('lib/ui/shell.dart')).toList();
    expect(bar, isEmpty, reason: errors.describe(bar));
    await tearDownApp(tester, services);
  });
}
