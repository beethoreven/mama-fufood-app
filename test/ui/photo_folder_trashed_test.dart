import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/photo_service.dart';

import 'harness.dart';
import 'scenarios.dart';

/// 照片資料夾被丟進雲端硬碟的垃圾桶:設定頁請使用者去還原;還原之後提示就不見。
void main() {
  setUpUiTests();

  testWidgets('照片資料夾在垃圾桶裡：設定頁顯示要使用者還原', (tester) async {
    late Store store;
    final s = Scenario('photo_folder_trashed', go: (t) => openMenu(t, 'App 設定'), shows: () => find.text('週起始日'));
    await runScenario(tester, s, screens[1], 1.0, ignoreOverflow: true, seed: (sv) async {
      store = sv.store;
      await store.setSetting(Keys.syncRecords, '1');
      await store.setSetting(Keys.syncPhotos, '1');
      await store.setSetting(Keys.photosFolderTrashed, '1');
    }, check: () async {
      final warning = find.text(folderTrashedMessage);
      await tester.scrollUntilVisible(warning, 200, scrollable: find.byType(Scrollable).first);
      expect(warning, findsOneWidget);

      await tester.runAsync(() => store.setSetting(Keys.photosFolderTrashed, null));
      await settle(tester);
      expect(find.text(folderTrashedMessage), findsNothing);
    });
  });
}
