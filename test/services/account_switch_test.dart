import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/auth_service.dart';
import 'package:mama_fufood/services/diagnostics.dart';
import 'package:mama_fufood/services/services.dart';
import 'package:mama_fufood/services/sync_engine.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// 資料的主人:手機上的資料屬於哪個帳號。主人以外的帳號不能登入,不然資料會變成那個帳號的、
/// 還會被傳到它的雲端硬碟。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late Store store;
  late Services services;
  late _Google google;

  /// [signedIn]:手機記得的帳號(null:沒登入)。
  Future<void> start({String? signedIn, String? owner, String? ownerEmail, bool expired = false}) async {
    dir = Directory.systemTemp.createTempSync('mff_owner_');
    google = _Google();
    GoogleSignInPlatform.instance = google;
    store = Store(AppDb(NativeDatabase.memory()));
    await store.addBaby('小寶');
    if (owner != null) await store.setSetting(Keys.dataOwner, owner);
    if (ownerEmail != null) await store.setSetting(Keys.dataOwnerEmail, ownerEmail);
    final storage = StoreAuthStorage(store, passDir: dir.path);
    if (signedIn != null) {
      await storage.write('auth_user', jsonEncode({'sub': signedIn, 'email': '$signedIn@example.com', 'name': null, 'photo': null}));
      await storage.writeAll({
        'auth_app_token': 'mff1.$signedIn',
        'auth_app_token_exp':
            '${DateTime.now().add(Duration(days: expired ? -1 : 100)).millisecondsSinceEpoch ~/ 1000}',
      });
    }
    services = Services.forTest(
      store: store,
      diagnostics: Diagnostics(store)..noBackupDir = dir.path,
      package: PackageInfo(appName: 'x', packageName: 'x', version: '1.0.0', buildNumber: '1000'),
      passDir: dir.path,
      googleConfigured: true,
    );
    // 登入已過期:有後端時才算(沒有後端的版本不會過期)。
    if (expired) services.auth.exchange = (_) async => throw const SessionRefused();
    await services.prepare();
  }

  tearDown(() async {
    services.sync.dispose();
    await store.db.close();
    dir.deleteSync(recursive: true);
  });

  test('主人是 A，用 B 登入：不讓登入，不記住 B，資料還在，說是誰的，Google 登出', () async {
    await start(signedIn: 'u1', owner: 'u1', ownerEmail: 'u1@example.com');
    await store.setSetting(Keys.syncRecords, '1');
    await store.setSetting(SyncKeys.account, 'u1');
    var exchanged = 0;
    services.auth.exchange = (_) async {
      exchanged++;
      return (token: 'mff1.u2', expiresAt: DateTime.now().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000);
    };
    google.account = 'u2';
    await expectLater(services.auth.signIn(),
        throwsA(isA<AccountNotOwner>().having((e) => e.ownerEmail, 'ownerEmail', 'u1@example.com')));
    expect(exchanged, 0, reason: '沒有拿 B 的憑證去換通行證');
    expect(await services.auth.backendToken(), 'mff1.u1', reason: '通行證還是 A 的');
    expect(await store.getSetting(Keys.dataOwner), 'u1');
    expect(await store.getSetting(Keys.dataOwnerEmail), 'u1@example.com');
    expect(services.auth.user!.sub, 'u1');
    expect(jsonDecode((await store.getSetting('auth_user'))!)['sub'], 'u1', reason: '記住的還是 A');
    expect(google.signOuts, 1, reason: '下次按登入可以重新選帳號');
    expect(await store.babies(), hasLength(1));
    expect(await store.getSetting(Keys.syncRecords), '1', reason: '同步照舊(還是 A 的)');
  });

  test('A 登入已過期，重新登入選了 B：一樣擋下，還是 A 的「登入已過期」', () async {
    await start(signedIn: 'u1', owner: 'u1', ownerEmail: 'u1@example.com', expired: true);
    expect(services.auth.state, AuthState.sessionExpired);
    google.account = 'u2';
    await expectLater(services.auth.signIn(), throwsA(isA<AccountNotOwner>()));
    expect(services.auth.user!.sub, 'u1');
    expect(services.auth.state, AuthState.sessionExpired);
  });

  test('已經登出、手機上還有 A 的資料（登入已過期時登出）：B 被擋，訊息有 A 的 Email；A 可以登入', () async {
    await start(owner: 'u1', ownerEmail: 'u1@example.com');
    google.account = 'u2';
    await expectLater(services.auth.signIn(),
        throwsA(isA<AccountNotOwner>().having((e) => e.ownerEmail, 'ownerEmail', 'u1@example.com')));
    expect(services.auth.user, isNull);
    google.account = 'u1';
    await services.auth.signIn();
    expect(services.auth.user!.sub, 'u1');
    expect(await store.babies(), hasLength(1));
  });

  test('只記得同步綁定的帳號（舊版、沒登入）：它就是主人，別的帳號被擋，不知道 Email 就說另一個帳號', () async {
    await start();
    await store.setSetting(SyncKeys.account, 'u1');
    google.account = 'u2';
    await expectLater(
        services.auth.signIn(), throwsA(isA<AccountNotOwner>().having((e) => e.ownerEmail, 'ownerEmail', isNull)));
  });

  test('沒有主人：第一個登入的帳號接手', () async {
    await start();
    google.account = 'u2';
    await services.auth.signIn();
    expect(await store.getSetting(Keys.dataOwner), 'u2');
    expect(await store.getSetting(Keys.dataOwnerEmail), 'u2@example.com');
  });

  test('舊版升級上來、已經登入：開 App 時記下主人', () async {
    await start(signedIn: 'u1');
    expect(await store.getSetting(Keys.dataOwner), 'u1');
    expect(await store.getSetting(Keys.dataOwnerEmail), 'u1@example.com');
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
          ClientAuthorizationTokensForScopesParameters params) async =>
      null;

  @override
  Future<ServerAuthorizationTokenData?> serverAuthorizationTokensForScopes(
          ServerAuthorizationTokensForScopesParameters params) async =>
      null;

  @override
  Future<void> clearAuthorizationToken(ClearAuthorizationTokenParams params) async {}

  @override
  Future<void> signOut(SignOutParams params) async => signOuts++;

  @override
  Future<void> disconnect(DisconnectParams params) async {}
}
