import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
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
import 'package:mama_fufood/services/sync_engine.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'harness.dart';

/// 登出所有裝置之後重新登入,Google 給的是之前存著的憑證,後端不收:說明原因、讓 Google 忘掉它;
/// 選的帳號已經記住了,換了帳號時跟登入成功一樣先關掉同步。
void main() {
  setUpUiTests();

  late Directory pass;
  late _Google google;
  late ErrorLog errors;

  setUp(() {
    pass = Directory.systemTemp.createTempSync('mff_pass_');
    google = _Google();
    GoogleSignInPlatform.instance = google;
  });
  tearDown(() => pass.deleteSync(recursive: true));

  /// 記得帳號 u1、通行證已經失效(登入已過期),紀錄同步開著。
  Future<Services> start(WidgetTester tester) async {
    final services = (await tester.runAsync(() async {
      final store = Store(AppDb(NativeDatabase.memory()));
      final diagnostics = Diagnostics(store);
      await diagnostics.init();
      await store.setSetting(Keys.policyAck, File('assets/texts/policy_version.txt').readAsStringSync().trim());
      final baby = await store.addBaby('小寶');
      await store.setSetting(Keys.currentBaby, '${baby.seq}');
      await store.setSetting(SyncKeys.account, 'u1');
      await store.setSetting(Keys.syncRecords, '1');
      await StoreAuthStorage(store, passDir: pass.path)
          .write('auth_user', jsonEncode({'sub': 'u1', 'email': 'mom@example.com', 'name': null, 'photo': null}));
      return Services.forTest(
        store: store,
        diagnostics: diagnostics,
        package: PackageInfo(appName: '媽媽記副食品', packageName: 'x', version: '1.0.0', buildNumber: '1000'),
        passDir: pass.path,
        googleConfigured: true,
        api: (auth) => ApiClient(
          auth,
          baseUrl: 'https://backend.test/mama-fufood',
          client: MockClient((req) async => req.url.path.endsWith('/session')
              ? http.Response(jsonEncode({'code': 'signed_out_everywhere', 'error': 'x'}), 401)
              : http.Response('{}', 500)),
        ),
      );
    }))!;
    await tester.runAsync(services.auth.init);
    errors = ErrorLog.start();
    await pumpApp(tester, services, screens[1], 1.0);
    expect(services.auth.state, AuthState.sessionExpired);
    return services;
  }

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

  Future<void> relogin(WidgetTester tester, String waitFor) async {
    await tap(tester, find.byTooltip('登入已過期，請重新登入'));
    await tap(tester, find.text('重新登入'));
    for (var i = 0; i < 100 && find.textContaining(waitFor).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  const told = '這個帳號剛登出所有裝置，這次拿到的是之前的登入資料。請再按一次登入；還是不行的話，請過幾分鐘再試。';

  testWidgets('同一個帳號：說明要再按一次登入，Google 忘掉舊憑證，同步照舊', (tester) async {
    google.account = 'u1';
    await run(tester, (services) async {
      await relogin(tester, told);
      expect(find.text(told), findsOneWidget);
      expect(google.signOuts, 1);
      expect(services.auth.state, AuthState.sessionExpired);
      expect(await tester.runAsync(() => services.store.getSetting(Keys.syncRecords)), '1');
    });
  });

  testWidgets('選了另一個帳號：不讓登入，說手機上的資料是誰的；同步照舊、不會往那個帳號的雲端硬碟同步', (tester) async {
    google.account = 'u2';
    await run(tester, (services) async {
      const owner = '這支手機上的資料屬於 mom@example.com。要換帳號，請先用原本的帳號登入，再登出。';
      await relogin(tester, owner);
      expect(find.text(owner), findsOneWidget);
      expect(services.auth.user!.sub, 'u1');
      expect(await tester.runAsync(() => services.store.getSetting(Keys.syncRecords)), '1');
      expect(google.signOuts, 1);
    });
  });
}

class _Google extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
  String account = 'u1';
  int signOuts = 0;

  @override
  Future<void> init(InitParameters params) async {}

  @override
  Future<AuthenticationResults?>? attemptLightweightAuthentication(AttemptLightweightAuthenticationParameters p) =>
      Future.value(null);

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) async => AuthenticationResults(
      user: GoogleSignInUserData(email: '$account@example.com', id: account),
      // exp: 2100 年
      authenticationTokens: const AuthenticationTokenData(idToken: 'header.eyJleHAiOjQxMDI0NDQ4MDB9.sig'));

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
  Future<void> signOut(SignOutParams params) async => signOuts++;

  @override
  Future<void> disconnect(DisconnectParams params) async {}
}
