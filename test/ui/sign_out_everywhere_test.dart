import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/api_client.dart';
import 'package:mama_fufood/services/auth_service.dart';
import 'package:mama_fufood/services/diagnostics.dart';
import 'package:mama_fufood/services/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'harness.dart';

/// 帳號選單的「登出所有裝置」:先確認;後端讓這個帳號的通行證全部失效之後,這支手機登出;
/// 失敗時說原因,什麼都不動。
void main() {
  setUpUiTests();

  late Directory pass;
  late List<http.Request> sent;
  late http.Response Function() answer;
  late ErrorLog errors;

  setUp(() {
    pass = Directory.systemTemp.createTempSync('mff_pass_');
    sent = [];
    answer = () => http.Response(jsonEncode({'status': 'ok'}), 200, headers: {'content-type': 'application/json'});
    GoogleSignInPlatform.instance = _QuietGoogle();
  });
  tearDown(() => pass.deleteSync(recursive: true));

  /// 登入著的手機(有通行證)、一個寶寶。
  Future<Services> start(WidgetTester tester) async {
    final services = (await tester.runAsync(() async {
      final store = Store(AppDb(NativeDatabase.memory()));
      final diagnostics = Diagnostics(store);
      await diagnostics.init();
      await store.setSetting(Keys.policyAck, File('assets/texts/policy_version.txt').readAsStringSync().trim());
      final baby = await store.addBaby('小寶');
      await store.setSetting(Keys.currentBaby, '${baby.seq}');
      final storage = StoreAuthStorage(store, passDir: pass.path);
      await storage.write(
        'auth_user',
        jsonEncode({'sub': 'u1', 'email': 'mom@example.com', 'name': null, 'photo': null}),
      );
      await storage.writeAll({
        'auth_app_token': 'mff1.u1',
        'auth_app_token_exp': '${DateTime.now().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}',
      });
      return Services.forTest(
        store: store,
        diagnostics: diagnostics,
        package: PackageInfo(appName: '媽媽記副食品', packageName: 'x', version: '1.0.0', buildNumber: '1000'),
        passDir: pass.path,
        api: (auth) => ApiClient(
          auth,
          baseUrl: 'https://backend.test/mama-fufood',
          client: MockClient((req) async {
            if (req.url.path.endsWith('/session/revoke-all')) {
              sent.add(req);
              return answer();
            }
            return http.Response('{}', 500); // 每日檢查等:這裡不管
          }),
        ),
      );
    }))!;
    await tester.runAsync(services.auth.init);
    // 和其他行為測試一樣不看版面溢出(畫面測試的字型和手機上不同;版面另由 layout_test 檢查)。
    errors = ErrorLog.start();
    await pumpApp(tester, services, screens[1], 1.0);
    expect(services.auth.state, AuthState.signedIn);
    return services;
  }

  /// 跑 [body],最後拆掉畫面,確認除了版面溢出沒有別的錯誤。
  Future<void> run(WidgetTester tester, Future<void> Function(Services services) body) async {
    final services = await start(tester);
    try {
      await body(services);
    } finally {
      await tearDownApp(tester, services);
      errors.stop();
    }
    final other = errors.details.where((d) => !ErrorLog.isOverflow(d)).toList();
    expect(other, isEmpty, reason: errors.describe(other));
  }

  Future<void> openSheetAndPick(WidgetTester tester) async {
    await tap(tester, find.byTooltip('mom@example.com'));
    expect(find.text('登出'), findsOneWidget);
    await tap(tester, find.text('登出所有裝置'));
    expect(find.textContaining('每一支手機（包括這支）都要重新登入'), findsOneWidget);
  }

  testWidgets('確認後：後端讓所有通行證失效，這支手機登出', (tester) async {
    await run(tester, (services) async {
      await openSheetAndPick(tester);
      await tap(tester, find.widgetWithText(FilledButton, '登出所有裝置'));
      for (var i = 0; i < 100 && find.text('已登出所有裝置').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await settle(tester);
      expect(sent.single.method, 'POST');
      expect(sent.single.headers['Authorization'], 'Bearer mff1.u1');
      expect(services.auth.state, AuthState.signedOut);
      expect(find.text('已登出所有裝置'), findsOneWidget);
    });
  });

  testWidgets('後端失敗：說原因，這支手機不登出', (tester) async {
    answer = () => http.Response.bytes(utf8.encode(jsonEncode({'code': 'not_ready', 'error': '暫時無法處理，請稍後再試'})), 503);
    await run(tester, (services) async {
      await openSheetAndPick(tester);
      await tap(tester, find.widgetWithText(FilledButton, '登出所有裝置'));
      for (var i = 0; i < 100 && find.textContaining('沒有登出').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('沒有登出：暫時無法處理，請稍後再試'), findsOneWidget);
      expect(sent, hasLength(1));
      expect(services.auth.state, AuthState.signedIn);
    });
  });

  testWidgets('按取消：什麼都不送', (tester) async {
    await run(tester, (services) async {
      await openSheetAndPick(tester);
      await tap(tester, find.text('取消'));
      expect(sent, isEmpty);
      expect(services.auth.state, AuthState.signedIn);
    });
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
    ClientAuthorizationTokensForScopesParameters params,
  ) async => null;

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
    ServerAuthorizationTokensForScopesParameters params,
  ) async => null;

  @override
  Future<void> clearAuthorizationToken(ClearAuthorizationTokenParams params) async {}

  @override
  Future<void> signOut(SignOutParams params) async {}

  @override
  Future<void> disconnect(DisconnectParams params) async {}
}
