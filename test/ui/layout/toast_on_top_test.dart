import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_image_compress_platform_interface/flutter_image_compress_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart' as ip;
import 'package:mama_fufood/services/services.dart';
import 'package:mama_fufood/ui/record/record_dialog.dart';
import 'package:mama_fufood/ui/widgets/common.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../../services/photo_helpers.dart';
import '../harness.dart';
import '../scenarios.dart';

final _png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

/// 選兩張照片;和真的外掛一樣,複製一份到暫存資料夾。
class _Picker extends ip.ImagePickerPlatform {
  _Picker(this.root);

  final String root;

  @override
  Future<List<ip.XFile>> getMultiImageWithOptions(
          {ip.MultiImagePickerOptions options = const ip.MultiImagePickerOptions()}) async =>
      [
        for (final n in ['a', 'b'])
          ip.XFile((File('$root/tmp/9d8e7f6a-5b4c-4d3e-8f2a-1b0c9d8e7f6$n/$n.png')
                ..createSync(recursive: true)
                ..writeAsBytesSync(_png))
              .path),
      ];
}

class _Compress extends UnsupportedFlutterImageCompress {
  @override
  Future<XFile?> compressAndGetFile(String path, String targetPath,
      {int minWidth = 1920,
      int minHeight = 1080,
      int inSampleSize = 1,
      int quality = 95,
      int rotate = 0,
      bool autoCorrectionAngle = true,
      CompressFormat format = CompressFormat.jpeg,
      bool keepExif = false,
      int numberOfRetries = 5}) async {
    await File(path).copy(targetPath);
    return XFile(targetPath);
  }
}

void main() {
  setUpUiTests();
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('mff_toast_');
    PathProviderPlatform.instance = TempPaths(root.path);
    ip.ImagePickerPlatform.instance = _Picker(root.path);
    FlutterImageCompressPlatform.instance = _Compress();
  });
  tearDown(() => root.deleteSync(recursive: true));

  /// 檔案與資料庫的讀寫是真的非同步:讓它在真的時間裡跑,直到 [done]。
  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 100 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(done(), isTrue);
  }

  /// 新增紀錄:選好食材、加兩張照片,再做 [check]。
  Future<void> withTwoPhotos(WidgetTester tester, Future<void> Function(Services sv) check) async {
    late Services sv;
    await runScenario(tester, Scenario('add', go: (t) => openDay(t, 27), shows: () => find.text('儲存')), screens[1], 1.0,
        seed: (s) async => sv = s, check: () async {
      for (final button in ['選分組', '選食材']) {
        await tester.tap(find.text(button));
        for (var i = 0; i < 60; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }
      await tester.ensureVisible(find.text('加入照片'));
      await settle(tester);
      await tester.tap(find.text('加入照片'));
      await until(tester, () => find.byType(PhotoThumb).evaluate().length == 2);
      await settle(tester);
      await check(sv);
    });
  }

  Future<int> count(WidgetTester tester, Services sv) async =>
      (await tester.runAsync(() => sv.store.watchAll(1).first))!.length;

  /// 提示真的看得到:在那個位置點下去,點到的是提示,不是蓋在上面的東西。
  void expectOnTop(String text) => expect(find.text(text).hitTestable(), findsOneWidget, reason: text);

  testWidgets('選好照片後系統清空暫存資料夾，一樣存得進去', (tester) async {
    await withTwoPhotos(tester, (sv) async {
      final before = await count(tester, sv);
      final tmp = Directory('${root.path}/tmp');
      expect(tmp.listSync(), isEmpty, reason: '選好的照片不留在暫存資料夾');
      tmp.deleteSync(recursive: true);
      await tester.tap(find.text('儲存'));
      await until(tester, () => find.byType(RecordDialog).evaluate().isEmpty);
      expect(await count(tester, sv), before + 1);
      expect(Directory('${root.path}/support/photos').listSync(), hasLength(2));
      expect(Directory('${root.path}/support/work').listSync(recursive: true).whereType<File>(), isEmpty, reason: '用完就刪');
    });
  });

  testWidgets('紀錄介面存檔失敗：提示在最上層，之後再開對話框也蓋不住，也不擋按鈕', (tester) async {
    await withTwoPhotos(tester, (sv) async {
      final before = await count(tester, sv);
      for (final f in Directory('${root.path}/support/work').listSync(recursive: true).whereType<File>()) {
        f.deleteSync();
      }
      const message = '第 1 張照片讀不到了，請點開它、移除，再重新加入一次';
      await tester.tap(find.text('儲存'));
      await until(tester, () => find.text(message).evaluate().isNotEmpty);
      expect(find.byType(RecordDialog), findsOneWidget);
      expect(await count(tester, sv), before);
      expectOnTop(message);
      expect(find.text('儲存').hitTestable(), findsOneWidget);

      final shot = Platform.environment['TOAST_SHOT'];
      if (shot != null) {
        await tester.runAsync(() async {
          final image = await (shotKey.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage(pixelRatio: 2);
          File(shot).writeAsBytesSync((await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List());
        });
      }

      await tester.tap(find.text('取消'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(AlertDialog), findsOneWidget);
      expectOnTop(message);
    });
  });

  testWidgets('沒選食材：對話框裡看得到提示，時間到就收起來', (tester) async {
    await runScenario(tester, Scenario('add', go: (t) => openDay(t, 27), shows: () => find.text('儲存')), screens[1], 1.0,
        check: () async {
      await tester.tap(find.text('儲存'));
      await tester.pump();
      expectOnTop('請選擇分組與食材');
      await tester.pump(const Duration(seconds: 4));
      expect(find.text('請選擇分組與食材'), findsNothing);
    });
  });

  testWidgets('底部選單與鍵盤打開時，提示也在最上層', (tester) async {
    await runScenario(tester, Scenario('calendar', calendarVisible: true, shows: () => find.text('統計')), screens[1], 1.0,
        check: () async {
      final page = tester.element(find.text('統計'));
      showModalBottomSheet<void>(context: page, isScrollControlled: true, builder: (_) => const SizedBox(height: 700)).ignore();
      await settle(tester);
      toast(page, '測試提示');
      await tester.pump();
      expectOnTop('測試提示');
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pump();
      expectOnTop('測試提示');
      expect(tester.getRect(find.text('測試提示')).bottom, lessThan(500));
      await tester.pump(const Duration(seconds: 4));
    });
  });

  test('提示只能走 toast()：SnackBar 會被對話框蓋住', () {
    for (final f in Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
      final code = f.readAsLinesSync().where((l) => !l.trimLeft().startsWith('//')).join('\n');
      expect(code, isNot(matches(RegExp('SnackBar|ScaffoldMessenger|MaterialBanner'))), reason: f.path);
    }
  });
}
