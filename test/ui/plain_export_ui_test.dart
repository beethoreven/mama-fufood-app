import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart' show XFile;
import 'package:mama_fufood/core/time.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/export_service.dart';
import 'package:mama_fufood/services/photo_service.dart';
import 'package:mama_fufood/services/services.dart';
import 'package:mama_fufood/ui/more/import_export_page.dart';
import 'package:mama_fufood/ui/theme.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../services/fake_cloud.dart';
import '../services/photo_helpers.dart';
import 'harness.dart';
import 'scenarios.dart';

/// 匯入/匯出頁的不加密匯出(空白處 10 秒內點 20 下才出現)與匯入不加密檔時的警告。全部在沒有登入時做。
void main() {
  setUpUiTests();

  late Directory root;
  late _Picker picker;
  late DateTime now;

  setUp(() {
    root = Directory.systemTemp.createTempSync('mff_plain_ui_');
    final paths = PathProviderPlatform.instance, pickers = FilePickerPlatform.instance;
    picker = _Picker(root);
    PathProviderPlatform.instance = TempPaths(root.path);
    FilePickerPlatform.instance = picker;
    now = fixedNow;
    TimeRules.now = () => now;
    addTearDown(() {
      PathProviderPlatform.instance = paths;
      FilePickerPlatform.instance = pickers;
      root.deleteSync(recursive: true);
    });
  });

  /// 在匯入/匯出頁(沒有登入),跑 [body]。
  Future<void> onPage(WidgetTester tester, Future<void> Function(Services services) body) async {
    late Services services;
    final s = Scenario('plain_export', go: (t) => openMenu(t, '匯入/匯出'), shows: () => find.text('匯出'));
    await runScenario(tester, s, screens[2], 1.0, ignoreOverflow: true, seed: (sv) async {
      services = sv;
    }, check: () async {
      expect(services.auth.signedIn, isFalse);
      await body(services);
    });
  }

  Future<void> waitFor(WidgetTester tester, Finder f) async {
    for (var i = 0; i < 200 && f.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(f, findsWidgets);
  }

  final blank = find.byKey(ImportExportPage.blankKey);
  final plainButton = find.widgetWithText(FilledButton, '不加密匯出');

  /// 點空白處 [times] 下,每下之間隔 [gap]。
  Future<void> tapBlank(WidgetTester tester, int times, Duration gap) async {
    for (var i = 0; i < times; i++) {
      if (i > 0) now = now.add(gap);
      await tester.tap(blank);
      await tester.pump(const Duration(milliseconds: 1));
    }
    await settle(tester);
  }

  /// 另一支手機做的不加密匯出檔(寶寶「三寶」)。
  Future<String> plainFile(WidgetTester tester) async => (await tester.runAsync(() async {
        final other = Store(AppDb(NativeDatabase.memory()));
        final photos = PhotoService(other, cloud: () => null, cloudEnabled: () async => false);
        final baby = await other.addBaby('三寶');
        await addRecord(other, babySeq: baby.seq, note: '不加密的');
        final f = File('${root.path}/plain.zip');
        await ExportService(store: other, photos: photos, appVersion: () => '1.0.0').runPlain(download: false, save: (zip, name) async {
          await zip.copy(f.path);
          return Uri.file(f.path);
        });
        await other.db.close();
        return f.path;
      }))!;

  bool enabled(WidgetTester tester, Finder button) => tester.widget<ButtonStyleButton>(button).onPressed != null;

  group('隱藏的入口', () {
    testWidgets('點 19 下不出現', (tester) async {
      await onPage(tester, (_) async {
        expect(blank, findsOneWidget);
        await tapBlank(tester, 19, const Duration(milliseconds: 100));
        expect(plainButton, findsNothing);
      });
    });

    testWidgets('10 秒內點 20 下就出現；按鈕是酒紅色', (tester) async {
      await onPage(tester, (_) async {
        await tapBlank(tester, 20, const Duration(milliseconds: 500)); // 第 1 下到第 20 下:9.5 秒
        expect(plainButton, findsOneWidget);
        final style = tester.widget<FilledButton>(plainButton).style!;
        expect(style.backgroundColor!.resolve({}), const Color(0xFF7B1E2B));
        expect(style.foregroundColor!.resolve({}), Colors.white);
      });
    });

    testWidgets('20 下分散在 11 秒不出現；接著再點，最近 20 下落在 10 秒內才出現（滑動視窗）', (tester) async {
      await onPage(tester, (_) async {
        await tapBlank(tester, 20, const Duration(milliseconds: 579)); // 19 × 579 ms = 11.001 秒
        expect(plainButton, findsNothing);
        // 每再點一下(隔 100 ms),最前面的一下滑出視窗:第 2~21 下 10.522 秒、第 3~22 下 10.043 秒、第 4~23 下 9.564 秒。
        for (final shown in [false, false, true]) {
          now = now.add(const Duration(milliseconds: 100));
          await tapBlank(tester, 1, Duration.zero);
          expect(plainButton, shown ? findsOneWidget : findsNothing);
        }
      });
    });

    testWidgets('離開這一頁再回來就收回', (tester) async {
      await onPage(tester, (_) async {
        await tapBlank(tester, 20, const Duration(milliseconds: 100));
        expect(plainButton, findsOneWidget);
        await tester.binding.handlePopRoute();
        await settle(tester);
        await openMenu(tester, '匯入/匯出');
        expect(plainButton, findsNothing);
      });
    });
  });

  group('不加密匯出（沒有登入）', () {
    testWidgets('不用登入就能存檔；完成訊息說明任何人都能打開，不說「只有這個帳號能匯入」', (tester) async {
      await onPage(tester, (services) async {
        await tapBlank(tester, 20, const Duration(milliseconds: 100));
        await tap(tester, plainButton);
        expect(find.text('我了解，仍要匯出'), findsOneWidget);
        expect(find.textContaining('製作時手機上大約需要'), findsOneWidget);
        expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '我了解，仍要匯出')).style!.backgroundColor!.resolve({}),
            const Color(0xFF7B1E2B));
        await tap(tester, find.text('我了解，仍要匯出'));
        await waitFor(tester, find.text('匯出完成'));
        expect(find.text('只匯出手機上有的'), findsNothing, reason: '沒有只在雲端的照片時不問');
        expect(find.text('需要登入'), findsNothing);
        expect(find.textContaining('已存成不加密的檔案：\n媽媽記副食品_不加密_'), findsOneWidget);
        expect(find.textContaining('請妥善保管，這個檔案任何人都能打開。'), findsOneWidget);
        expect(find.descendant(of: find.byType(AlertDialog), matching: find.textContaining('帳號')), findsNothing);
        expect(picker.savedName, matches(RegExp(r'^媽媽記副食品_不加密_\d{8}_\d{6}\.zip$')));
        expect(picker.savedMime, 'application/zip');
        expect(picker.saved!.readAsBytesSync().sublist(0, 4), [0x50, 0x4b, 0x03, 0x04]);
        expect(_workFiles(root), isEmpty, reason: '暫存的 zip 已刪');
      });
    });

    testWidgets('有照片只在雲端：先問；選只匯出手機上有的就不碰雲端，完成時說有幾張沒放進來', (tester) async {
      const id = '1a2b3c4d-5e6f-4a1b-8c2d-3e4f5a6b7c8d';
      var asked = 0;
      final s = Scenario('plain_export_cloud_only', go: (t) => openMenu(t, '匯入/匯出'), shows: () => find.text('匯出'));
      await runScenario(tester, s, screens[2], 1.0, ignoreOverflow: true, seed: (sv) async {
        sv.debugCloud = () {
          asked++;
          return FakeCloud();
        };
        final r = await addRecord(sv.store, note: '雲端的照片', photoIds: [id]);
        await sv.store.db.into(sv.store.db.photos).insert(PhotosCompanion.insert(
            id: id, recordId: r.id, createdAt: 0, hasLocal: const Value(false), cloudFileId: const Value('f1')));
      }, check: () async {
        await tapBlank(tester, 20, const Duration(milliseconds: 100));
        await tap(tester, plainButton);
        await waitFor(tester, find.text('我了解，仍要匯出'));
        await tap(tester, find.text('我了解，仍要匯出'));
        await waitFor(tester, find.text('有 1 張照片只在雲端。要先下載放進來（需要能連上雲端硬碟），還是只匯出手機上有的？'));
        expect(find.text('取消'), findsOneWidget);
        expect(find.text('下載後放進來'), findsOneWidget);
        await tap(tester, find.text('只匯出手機上有的'));
        await waitFor(tester, find.text('匯出完成'));
        expect(find.textContaining('有 1 張照片拿不到，沒有放進這個檔案。'), findsOneWidget);
        expect(asked, 0, reason: '不加密匯出不用按鈕操作的雲端');
      });
    });

    testWidgets('確認框按取消：不匯出', (tester) async {
      await onPage(tester, (services) async {
        await tapBlank(tester, 20, const Duration(milliseconds: 100));
        await tap(tester, plainButton);
        await tap(tester, find.text('取消'));
        expect(picker.saveCalls, 0);
        expect(services.transfer.step.value, isNull);
      });
    });

    testWidgets('存檔畫面按取消：說「沒有存檔」，沒有完成訊息，暫存已刪', (tester) async {
      picker.cancelSave = true;
      await onPage(tester, (services) async {
        await tapBlank(tester, 20, const Duration(milliseconds: 100));
        await tap(tester, plainButton);
        await tap(tester, find.text('我了解，仍要匯出'));
        await waitFor(tester, find.text('沒有存檔'));
        expect(picker.saveCalls, 1);
        expect(find.text('匯出完成'), findsNothing);
        expect(find.textContaining('已存成'), findsNothing);
        expect(_workFiles(root), isEmpty);
      });
    });
  });

  group('匯入不加密檔（沒有登入）', () {
    testWidgets('跳警告；輸入「匯入」之前不能確定；確定後不用登入就匯入', (tester) async {
      picker.next = await plainFile(tester);
      await onPage(tester, (services) async {
        await tap(tester, find.widgetWithText(OutlinedButton, '匯入'));
        await waitFor(tester, find.text('不加密的匯出檔'));
        expect(find.text('這是一個不加密的匯出檔，內容可能不是由你本人撰寫，會不會有危害手機的內容，我們並不知道，是否確定要匯入'), findsOneWidget);
        expect(find.text('需要登入'), findsNothing);
        final ok = find.widgetWithText(FilledButton, '匯入');
        expect(enabled(tester, ok), isFalse);
        await tester.enterText(find.byType(TextField), '匯');
        await tester.pump();
        expect(enabled(tester, ok), isFalse);
        await tester.enterText(find.byType(TextField), '匯入了');
        await tester.pump();
        expect(enabled(tester, ok), isFalse);
        await tester.enterText(find.byType(TextField), ' 匯入 ');
        await tester.pump();
        expect(enabled(tester, ok), isTrue);
        await tap(tester, ok);
        await waitFor(tester, find.text('要匯入嗎？'));
        await tap(tester, find.widgetWithText(FilledButton, '匯入'));
        await waitFor(tester, find.text('匯入完成'));
        expect(find.text('需要登入'), findsNothing);
        expect((await tester.runAsync(services.store.babies))!.map((b) => b.name), contains('三寶'));
      });
    });

    testWidgets('警告按取消：不匯入，說明沒有確認', (tester) async {
      picker.next = await plainFile(tester);
      await onPage(tester, (services) async {
        await tap(tester, find.widgetWithText(OutlinedButton, '匯入'));
        await waitFor(tester, find.text('不加密的匯出檔'));
        await tap(tester, find.text('取消'));
        await waitFor(tester, find.text('沒有確認，沒有匯入。'));
        expect(find.text('要匯入嗎？'), findsNothing);
        expect((await tester.runAsync(services.store.babies))!.map((b) => b.name), isNot(contains('三寶')));
      });
    });

    testWidgets('點警告框外面等於取消；確認鈕是危險色', (tester) async {
      picker.next = await plainFile(tester);
      await onPage(tester, (services) async {
        await tap(tester, find.widgetWithText(OutlinedButton, '匯入'));
        await waitFor(tester, find.text('不加密的匯出檔'));
        final ok = tester.widget<FilledButton>(find.widgetWithText(FilledButton, '匯入'));
        final danger = Theme.of(tester.element(find.text('不加密的匯出檔'))).extension<AppColors>()!.danger;
        expect(ok.style!.backgroundColor!.resolve({}), danger);
        await tester.tapAt(const Offset(5, 5));
        await settle(tester);
        await waitFor(tester, find.text('沒有確認，沒有匯入。'));
        expect(find.text('要匯入嗎？'), findsNothing);
      });
    });

    testWidgets('第一次開啟頁：從匯出檔匯入不加密檔也跳警告，不要求登入', (tester) async {
      picker.next = await plainFile(tester);
      final s = scenarios.firstWhere((x) => x.name == 'first_baby');
      late Services services;
      await runScenario(tester, s, screens[2], 1.0, ignoreOverflow: true, seed: (sv) async => services = sv, check: () async {
        await tap(tester, find.text('從匯出檔匯入'));
        await waitFor(tester, find.text('不加密的匯出檔'));
        expect(find.text('需要登入'), findsNothing);
        await tester.enterText(find.byType(TextField), '匯入');
        await tester.pump();
        await tap(tester, find.widgetWithText(FilledButton, '匯入'));
        await waitFor(tester, find.text('要匯入嗎？'));
        await tap(tester, find.widgetWithText(FilledButton, '匯入'));
        await waitFor(tester, find.text('匯入完成'));
        expect(find.text('需要登入'), findsNothing);
        expect(services.auth.signedIn, isFalse);
        expect((await tester.runAsync(services.store.babies))!.map((b) => b.name), ['三寶']);
      });
    });

    testWidgets('加密的匯出檔照樣要求登入；不登入就說明沒有匯入的理由', (tester) async {
      picker.next = (await tester.runAsync(() async {
        final cloud = FakeCloud();
        final other = Store(AppDb(NativeDatabase.memory()));
        final photos = PhotoService(other, cloud: () => cloud, cloudEnabled: () async => false);
        await other.addBaby('三寶');
        final done = await ExportService(store: other, photos: photos, appVersion: () => '1.0.0').run(cloud);
        final f = File('${root.path}/a.mff');
        await f.writeAsBytes(cloud.files.values.singleWhere((e) => e.name == done.fileName).bytes);
        await other.db.close();
        return f.path;
      }))!;
      await onPage(tester, (services) async {
        await tap(tester, find.widgetWithText(OutlinedButton, '匯入'));
        await waitFor(tester, find.text('需要登入'));
        expect(find.text('不加密的匯出檔'), findsNothing);
        await tap(tester, find.text('取消'));
        await waitFor(tester, find.text('需要先登入，沒有匯入。'));
      });
    });
  });
}

/// 匯出用的工作資料夾還在的。
List<String> _workFiles(Directory root) => [
      for (final e in root.listSync(recursive: true))
        if (e.uri.pathSegments.any((s) => s.startsWith('export_'))) e.path,
    ];

/// 檔案選擇器:選 [next] 這個檔案;存檔時把串流寫進 root 底下的檔案([cancelSave] 時當成按了取消)。
class _Picker extends FilePickerPlatform {
  _Picker(this.root);

  final Directory root;
  String? next;
  bool cancelSave = false;
  int saveCalls = 0;
  File? saved;
  String? savedName;
  String? savedMime;

  @override
  bool get supportsSaveFileFromStream => true;

  @override
  Future<Uri?> saveFileFromStream({
    required String fileName,
    required Stream<Uint8List> data,
    String mimeType = 'application/octet-stream',
    String? dialogTitle,
    String? initialDirectory,
    Function(FilePickerStatus)? onFileSaving,
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    saveCalls++;
    if (cancelSave) return null;
    final f = File('${root.path}/saved.zip');
    await data.cast<List<int>>().pipe(f.openWrite());
    saved = f;
    savedName = fileName;
    savedMime = mimeType;
    return Uri.file(f.path);
  }

  @override
  Future<List<PlatformFile>> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async =>
      [_Picked(next!)];
}

final class _Picked extends PlatformFile {
  _Picked(this._path);

  final String _path;

  @override
  String get name => _path.split('/').last;

  @override
  String? get path => _path;

  @override
  Uri get uri => Uri.file(_path);

  @override
  XFile get xFile => XFile(_path);

  @override
  int? lengthSync() => File(_path).lengthSync();

  @override
  Future<int?> length() => File(_path).length();

  @override
  Future<Uint8List> readAsBytes() => File(_path).readAsBytes();

  @override
  Stream<Uint8List> readAsByteStream() => File(_path).openRead().map(Uint8List.fromList);
}
