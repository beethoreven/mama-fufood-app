import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:image_picker/image_picker.dart' show XFile;
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/export_service.dart';
import 'package:mama_fufood/services/photo_service.dart';
import 'package:mama_fufood/services/services.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import '../services/fake_cloud.dart';
import '../services/photo_helpers.dart';
import 'harness.dart';
import 'scenarios.dart';

/// 匯入時離開匯入/匯出頁(按返回鍵):匯入照樣做完,怎麼結束的也要讓使用者知道。
void main() {
  setUpUiTests();

  late Directory root;
  late FakeCloud cloud;
  late _Picker picker;

  setUp(() {
    root = Directory.systemTemp.createTempSync('mff_import_ui_');
    final paths = PathProviderPlatform.instance, pickers = FilePickerPlatform.instance, google = GoogleSignInPlatform.instance;
    picker = _Picker();
    PathProviderPlatform.instance = TempPaths(root.path);
    FilePickerPlatform.instance = picker;
    GoogleSignInPlatform.instance = _DriveAllowed();
    addTearDown(() {
      PathProviderPlatform.instance = paths;
      FilePickerPlatform.instance = pickers;
      GoogleSignInPlatform.instance = google;
      root.deleteSync(recursive: true);
    });
    cloud = FakeCloud();
  });

  /// 在匯入/匯出頁(登入著、雲端硬碟是 [cloud]),跑 [body]。不看版面溢出(和其他行為測試一樣:
  /// 畫面測試的字型和手機上不同;版面另由 layout_test 檢查)。
  Future<void> onPage(WidgetTester tester, Future<void> Function(Services services) body) async {
    late Services services;
    final s = Scenario('import_leave', go: (t) => openMenu(t, '匯入/匯出'), shows: () => find.text('匯出'));
    await runScenario(tester, s, screens[1], 1.0, ignoreOverflow: true, seed: (sv) async {
      services = sv..debugCloud = () => cloud;
      await sv.store.setSetting('auth_user', jsonEncode({'sub': 'u1', 'email': 'mom@example.com', 'name': null, 'photo': null}));
      await sv.auth.init();
    }, check: () async {
      final errors = ErrorLog.start();
      try {
        await body(services);
      } finally {
        errors.stop();
      }
      final other = errors.details.where((d) => !ErrorLog.isOverflow(d)).toList();
      expect(other, isEmpty, reason: errors.describe(other));
    });
  }

  Future<void> waitFor(WidgetTester tester, Finder f) async {
    for (var i = 0; i < 200 && f.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(f, findsWidgets);
  }

  Future<void> waitUntil(WidgetTester tester, Completer<void> c) async {
    for (var i = 0; i < 200 && !c.isCompleted; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(c.isCompleted, isTrue);
  }

  bool enabled(WidgetTester tester, Finder button) => tester.widget<ButtonStyleButton>(button).onPressed != null;
  final exportButton = find.widgetWithText(FilledButton, '匯出');
  final importButton = find.widgetWithText(OutlinedButton, '匯入');

  testWidgets('匯入寫入資料時離開這一頁：再打開這一頁不能再按匯入或匯出；匯入照樣做完，結果顯示在當時的畫面上', (tester) async {
    // 另一支手機(同一個帳號、同一個雲端硬碟)匯出的檔案。
    picker.next = (await tester.runAsync(() async {
      final other = Store(AppDb(NativeDatabase.memory()));
      final photos = PhotoService(other, cloud: () => cloud, cloudEnabled: () async => false);
      final baby = await other.addBaby('三寶');
      await addRecord(other, babySeq: baby.seq, note: '匯入的');
      final done = await ExportService(store: other, photos: photos, appVersion: () => '1.0.0').run(cloud);
      final f = File('${root.path}/a.mff');
      await f.writeAsBytes(cloud.files.values.singleWhere((e) => e.name == done.fileName).bytes);
      await other.db.close();
      return f.path;
    }))!;
    await onPage(tester, (services) async {
      await tester.tap(importButton);
      await waitFor(tester, find.text('要匯入嗎？'));
      // 按下「匯入」之後在寫入資料的途中,按返回鍵離開這一頁。
      final writing = Completer<void>(), going = Completer<void>();
      services.importer.debugBeforeApply = () {
        writing.complete();
        return going.future;
      };
      await tester.tap(find.widgetWithText(FilledButton, '匯入'));
      await waitUntil(tester, writing);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(exportButton, findsNothing, reason: '離開了匯入/匯出頁');

      // 再打開:還在匯入,兩個按鈕都不能按。
      await openMenu(tester, '匯入/匯出');
      expect(enabled(tester, importButton), isFalse);
      expect(enabled(tester, exportButton), isFalse);
      expect(find.textContaining('寫入資料'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await settle(tester);

      going.complete();
      await waitFor(tester, find.textContaining('匯入完成'));
      expect((await tester.runAsync(services.store.babies))!.map((b) => b.name), contains('三寶'));
      for (var i = 0; i < 100 && services.transfer.step.value != null; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await openMenu(tester, '匯入/匯出');
      expect(enabled(tester, importButton), isTrue, reason: '做完了就能再按');
    });
  });

  testWidgets('匯出途中離開這一頁：再打開不能再按；匯出照樣做完，結果顯示在當時的畫面上', (tester) async {
    await onPage(tester, (services) async {
      // 金鑰還沒有:先建好(第一次匯出會建立),再匯出一次。
      await tester.tap(exportButton);

      await waitFor(tester, find.text('匯出完成'));
      await tester.tap(find.text('好'));
      await settle(tester);
      // 第二次匯出讀雲端的金鑰時卡住,這時離開這一頁。
      final reading = Completer<void>(), going = Completer<void>();
      cloud.beforeRead = (_) {
        cloud.beforeRead = null;
        reading.complete();
        return going.future;
      };

      await tester.tap(exportButton);
      await waitUntil(tester, reading);
      await tester.binding.handlePopRoute();
      await settle(tester);
      await openMenu(tester, '匯入/匯出');
      expect(enabled(tester, exportButton), isFalse);
      expect(enabled(tester, importButton), isFalse);
      await tester.binding.handlePopRoute();
      await settle(tester);

      going.complete();
      await waitFor(tester, find.textContaining('匯出完成，已存到雲端硬碟'));
    });
  });
}

/// 給檔案選擇器:選 [next] 這個檔案。
class _Picker extends FilePickerPlatform {
  String? next;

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

/// 已經給過雲端硬碟權限的 Google 帳號。
class _DriveAllowed extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
  @override
  Future<void> init(InitParameters params) async {}

  @override
  Future<AuthenticationResults?>? attemptLightweightAuthentication(AttemptLightweightAuthenticationParameters p) =>
      Future.value(null);

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) => throw UnimplementedError();

  @override
  bool authorizationRequiresUserInteraction() => false;

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
          ClientAuthorizationTokensForScopesParameters params) async =>
      const ClientAuthorizationTokenData(accessToken: 'drive');

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
          ServerAuthorizationTokensForScopesParameters params) async =>
      null;

  @override
  Future<void> clearAuthorizationToken(ClearAuthorizationTokenParams params) async {}

  @override
  Future<void> signOut(SignOutParams params) async {}

  @override
  Future<void> disconnect(DisconnectParams params) async {}
}
