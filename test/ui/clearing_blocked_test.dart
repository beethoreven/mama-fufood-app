import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/diagnostics.dart';
import 'package:mama_fufood/services/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import '../services/photo_helpers.dart';
import 'harness.dart';

/// 主動登出的清除沒做完(開 App 時接著清也失敗):整個 App 擋住,只能重試。不然登出狀態下還能看、還能
/// 新增前一個帳號的紀錄,下次清除時沒說一聲就刪掉。
void main() {
  setUpUiTests();

  testWidgets('清除失敗時整個 App 擋住：看不到紀錄、不能新增；恢復之後按重試就清完', (tester) async {
    final root = Directory.systemTemp.createTempSync('mff_blocked_');
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = TempPaths(root.path);
    GoogleSignInPlatform.instance = _QuietGoogle();
    addTearDown(() {
      PathProviderPlatform.instance = paths;
      root.deleteSync(recursive: true);
    });
    final services = (await tester.runAsync(() async {
      final store = Store(AppDb(NativeDatabase.memory()));
      final diagnostics = Diagnostics(store);
      await diagnostics.init();
      await store.setSetting(Keys.policyAck, File('assets/texts/policy_version.txt').readAsStringSync().trim());
      final baby = await store.addBaby('小寶');
      await store.setSetting(Keys.currentBaby, '${baby.seq}');
      await addRecord(store, babySeq: baby.seq, note: '前一個帳號的');
      await StoreAuthStorage(store, passDir: '${root.path}/pass')
          .write('auth_user', jsonEncode({'sub': 'u1', 'email': 'mom@example.com', 'name': null, 'photo': null}));
      // 上次清到一半;這次清資料庫也會失敗。
      await store.setSetting(Keys.clearing, '1');
      await store.db.customStatement("CREATE TRIGGER no_delete BEFORE DELETE ON records BEGIN SELECT RAISE(ABORT, 'no'); END");
      final services = Services.forTest(
        store: store,
        diagnostics: diagnostics,
        package: PackageInfo(appName: '媽媽記副食品', packageName: 'x', version: '1.0.0', buildNumber: '1000'),
        passDir: '${root.path}/pass',
      );
      await services.prepare();
      return services;
    }))!;
    final errors = ErrorLog.start();
    try {
      await pumpApp(tester, services, screens[1], 1.0);
      expect(find.text('這支手機上的資料還在清除中'), findsOneWidget);
      expect(find.text('重試'), findsOneWidget);
      expect(find.byTooltip('更多'), findsNothing, reason: '主畫面(月曆、紀錄)整個看不到');
      expect(find.textContaining('前一個帳號的'), findsNothing);
      expect(find.text('從雲端取回'), findsNothing);

      // 恢復:拿掉讓刪除失敗的原因。在假時間裡做(放進 runAsync 會跟 App 的資料庫工作互等)。
      var fixed = false;
      unawaited(services.store.db.customStatement('DROP TRIGGER no_delete').then((_) => fixed = true));
      for (var i = 0; i < 100 && !fixed; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tap(tester, find.text('重試'));
      for (var i = 0; i < 200 && find.text('從雲端取回').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('從雲端取回'), findsOneWidget, reason: '清完回到第一次開啟的畫面');
      expect(find.text('這支手機上的資料還在清除中'), findsNothing);
      await tearDownApp(tester, services);
    } finally {
      errors.stop();
    }
    final other = errors.details.where((d) => !ErrorLog.isOverflow(d)).toList();
    expect(other, isEmpty, reason: errors.describe(other));
  });
}

class _QuietGoogle extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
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
      null;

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
