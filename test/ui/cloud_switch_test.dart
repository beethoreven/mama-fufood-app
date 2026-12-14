import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/services.dart';

import 'harness.dart';
import 'scenarios.dart';

/// 「照片存到雲端」跟著「紀錄與雲端同步」:先開紀錄才能開照片,照片開著不能關紀錄。
void main() {
  setUpUiTests();

  testWidgets('兩個雲端開關的先後；只開照片的舊狀態會提醒', (tester) async {
    late Services services;
    final s = Scenario('cloud_switches', go: (t) => openMenu(t, 'App 設定'), shows: () => find.text('週起始日'));
    await runScenario(tester, s, screens[1], 1.0, ignoreOverflow: true, seed: (sv) async => services = sv, check: () async {
      Future<(String?, String?)> switches() async =>
          (await services.store.getSetting(Keys.syncRecords), await services.store.getSetting(Keys.syncPhotos));
      Future<void> set(String records, String photos) async {
        await services.store.setSetting(Keys.syncRecords, records);
        await services.store.setSetting(Keys.syncPhotos, photos);
        await settle(tester);
      }

      Future<void> tapSwitch(String title) async {
        final tile = find.widgetWithText(SwitchListTile, title);
        await tester.scrollUntilVisible(tile, 200, scrollable: find.byType(Scrollable).first);
        await settle(tester);
        await tester.tap(find.descendant(of: tile, matching: find.byType(Switch)));
        await settle(tester);
      }

      await set('0', '0');
      await tapSwitch('照片存到雲端');
      expect(find.text('請先打開「紀錄與雲端同步」'), findsOneWidget);
      expect(await switches(), ('0', '0'));

      await set('1', '1');
      await tapSwitch('紀錄與雲端同步');
      expect(find.text('請先關閉「照片存到雲端」'), findsOneWidget);
      expect(await switches(), ('1', '1'));
      expect(find.textContaining('請打開「紀錄與雲端同步」。'), findsNothing);

      // 以前的版本留下來的。
      await set('0', '1');
      expect(find.textContaining('請打開「紀錄與雲端同步」。'), findsOneWidget);

      await set('1', '0');
      await tapSwitch('紀錄與雲端同步');
      expect(await switches(), ('0', '0'));
    });
  });
}
