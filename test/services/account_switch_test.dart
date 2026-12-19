import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/diagnostics.dart';
import 'package:mama_fufood/services/services.dart';
import 'package:mama_fufood/services/sync_engine.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// 按登入選了別的帳號:兩個雲端開關在登入那一刻就關掉,不靠畫面(畫面可能已經關了)。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late Store store;
  late Services services;
  late _Google google;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('mff_switch_');
    google = _Google();
    GoogleSignInPlatform.instance = google;
    store = Store(AppDb(NativeDatabase.memory()));
    await store.setSetting(SyncKeys.account, 'u1');
    await store.setSetting(Keys.syncRecords, '1');
    await store.setSetting(Keys.syncPhotos, '1');
    await store.setSetting(Keys.photosFolderTrashed, 'folder:0:x');
    await StoreAuthStorage(store, passDir: dir.path)
        .write('auth_user', jsonEncode({'sub': 'u1', 'email': 'u1@example.com', 'name': null, 'photo': null}));
    services = Services.forTest(
      store: store,
      diagnostics: Diagnostics(store)..noBackupDir = dir.path,
      package: PackageInfo(appName: 'x', packageName: 'x', version: '1.0.0', buildNumber: '1000'),
      passDir: dir.path,
      googleConfigured: true,
    );
    await services.auth.init();
  });
  tearDown(() async {
    services.sync.dispose();
    await store.db.close();
    dir.deleteSync(recursive: true);
  });

  test('選了別的帳號：開關關掉、資料夾提示拿掉，畫面之後可以說明一次', () async {
    google.account = 'u2';
    await services.auth.signIn();
    expect(await store.getSetting(Keys.syncRecords), '0');
    expect(await store.getSetting(Keys.syncPhotos), '0');
    expect(await store.getSetting(Keys.photosFolderTrashed), isNull);
    expect(services.takeAccountSwitched(), isTrue);
    expect(services.takeAccountSwitched(), isFalse, reason: '只說明一次');
  });

  test('同一個帳號：開關不動', () async {
    google.account = 'u1';
    await services.auth.signIn();
    expect(await store.getSetting(Keys.syncRecords), '1');
    expect(await store.getSetting(Keys.photosFolderTrashed), 'folder:0:x');
    expect(services.takeAccountSwitched(), isFalse);
  });
}

class _Google extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
  String account = 'u1';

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
  Future<void> signOut(SignOutParams params) async {}

  @override
  Future<void> disconnect(DisconnectParams params) async {}
}
