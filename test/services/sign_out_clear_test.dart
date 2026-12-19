import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:mama_fufood/core/log.dart';
import 'package:mama_fufood/core/text.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/auth_service.dart';
import 'package:mama_fufood/services/daily_check.dart';
import 'package:mama_fufood/services/diagnostics.dart';
import 'package:mama_fufood/services/services.dart';
import 'package:mama_fufood/services/sync_engine.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'fake_cloud.dart';
import 'photo_helpers.dart';

/// 主動登出清掉手機上的資料:先登出、同步停住,再只清手機。雲端一個檔案都不能動,
/// 同一個帳號再登入「從雲端取回」要能全部拿回。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late FakeCloud cloud;
  final opened = <(Services, Store)>[];

  setUp(() {
    root = Directory.systemTemp.createTempSync('mff_clear_');
    PathProviderPlatform.instance = TempPaths(root.path);
    GoogleSignInPlatform.instance = _Google();
    cloud = FakeCloud();
  });
  tearDown(() async {
    for (final (s, store) in opened) {
      s.sync.dispose();
      await store.db.close();
    }
    opened.clear();
    root.deleteSync(recursive: true);
  });

  /// 一支登入著 u1 的手機(資料庫是新的,同一個假雲端)。
  Future<Services> phone({bool signedIn = true, Future<void> Function(Store store)? before}) async {
    final store = Store(AppDb(NativeDatabase.memory()));
    final pass = Directory('${root.path}/pass_${opened.length}')..createSync();
    final storage = StoreAuthStorage(store, passDir: pass.path);
    if (signedIn) {
      await storage.write('auth_user', jsonEncode({'sub': 'u1', 'email': 'u1@example.com', 'name': null, 'photo': null}));
      await storage.writeAll({
        'auth_app_token': 'mff1.u1',
        'auth_app_token_exp': '${DateTime.now().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}',
      });
    }
    await before?.call(store);
    final services = Services.forTest(
      store: store,
      diagnostics: Diagnostics(store)..noBackupDir = pass.path,
      package: PackageInfo(appName: 'x', packageName: 'x', version: '1.0.0', buildNumber: '1000'),
      passDir: pass.path,
      googleConfigured: true,
    )..debugCloud = () => cloud;
    opened.add((services, store));
    await services.prepare();
    return services;
  }

  /// 打開兩個雲端開關,寫一個寶寶、兩筆紀錄(一筆有照片),同步完、照片傳上去。
  Future<(Services, String photo)> syncedPhone() async {
    final s = await phone();
    await s.sync.startFresh('u1');
    await s.store.setSetting(Keys.syncRecords, '1');
    await s.store.setSetting(Keys.syncPhotos, '1');
    final baby = await s.store.addBaby('小寶');
    final photo = newId();
    final r = await addRecord(s.store, babySeq: baby.seq, note: '有照片', photoIds: [photo]);
    await s.photos.importPhoto(photo, r.id, [1, 2, 3]);
    await addRecord(s.store, babySeq: baby.seq, note: '沒照片');
    // 跟這個帳號無關、要留著的:外觀、看過的資料運用原則、強制更新的旗標、公用資料。
    await s.store.setSetting(Keys.theme, 'light');
    await s.store.setSetting(Keys.policyAck, 'v1');
    await s.store.setSetting(CheckKeys.forceMin, '9.0.0');
    await s.sync.syncNow(reason: 'test');
    await s.photos.processCloud();
    expect(s.sync.state, SyncState.ok);
    final here = await s.onlyHere();
    expect((here.records, here.babies, here.photos, here.unsure), (0, 0, 0, false), reason: '全部都在雲端');
    // 雲端的照片都放很久了:清完之後要是對帳還能跑,它們會被當成沒人用丟進垃圾桶。
    for (final e in cloud.files.values) {
      e.createdAt = DateTime.now().subtract(const Duration(days: 30));
    }
    return (s, photo);
  }

  Future<List<String>> settingKeys(Store store) async => (await store.allSettings()).keys.toList()..sort();

  test('同步開、全部在雲端：登出後手機上的全刪、跟帳號無關的留著；雲端一個檔案都沒動；同一個帳號取回全部拿回', () async {
    final (s, photo) = await syncedPhone();
    final before = cloud.snapshot();

    await s.holdCloud();
    await s.signOutAndClear();

    expect(s.auth.state, AuthState.signedOut);
    expect(await s.store.babies(), isEmpty);
    final db = s.store.db;
    expect(await db.select(db.records).get(), isEmpty);
    expect(await db.select(db.photos).get(), isEmpty);
    expect(Directory('${root.path}/support/photos').existsSync(), isFalse);
    expect(Directory('${root.path}/tmp/photo_cloud').existsSync(), isFalse);
    expect(await settingKeys(s.store), [CheckKeys.forceMin, Keys.policyAck, Keys.theme]..sort(),
        reason: '帳號、同步記號、主人、目前的寶寶都清掉;強制更新不能因此解除');

    // 清完之後:回到前景、本機修改、重試、對帳,都碰不到雲端(已經登出)。
    final ops = cloud.ops;
    s.sync.onForeground();
    s.sync.requestSoon();
    await s.sync.syncNow(reason: 'test');
    await s.photos.compareNow();
    expect(cloud.ops, ops);
    expect(cloud.snapshot(), before, reason: '雲端的紀錄檔、照片一個都沒有被刪掉或丟進垃圾桶');

    // 同一個帳號在新手機(或同一支)登入,從雲端取回。
    final again = await phone();
    await again.sync.startFresh('u1');
    await again.store.setSetting(Keys.syncRecords, '1');
    await again.store.setSetting(Keys.syncPhotos, '1');
    await again.sync.syncNow(reason: 'test');
    final babies = await again.store.babies();
    expect(babies.map((b) => b.name), ['小寶']);
    expect((await again.store.watchAll(babies.single.seq).first).map((r) => r.note).toSet(), {'有照片', '沒照片'});
    expect(await again.photos.bytesOf(photo), [1, 2, 3]);
  });

  test('清完之後在同一支手機用同一個帳號登入、從雲端取回：同步沒有被一直握住，全部拿回', () async {
    final (s, photo) = await syncedPhone();
    await s.holdCloud();
    await s.signOutAndClear();
    await s.auth.signIn();
    expect(await s.store.getSetting(Keys.dataOwner), 'u1', reason: '沒有主人了,登入的帳號接手');
    await s.sync.startFresh('u1');
    await s.store.setSetting(Keys.syncRecords, '1');
    await s.store.setSetting(Keys.syncPhotos, '1');
    await s.sync.syncNow(reason: 'test');
    expect(s.sync.state, SyncState.ok);
    final babies = await s.store.babies();
    expect((await s.store.watchAll(babies.single.seq).first).length, 2);
    expect(await s.photos.bytesOf(photo), [1, 2, 3]);
  });

  test('只在手機上的照片也算：照片開關沒開時，有紀錄在用的照片都只在手機上', () async {
    final (s, _) = await syncedPhone();
    await s.store.setSetting(Keys.syncPhotos, '0');
    final baby = (await s.store.babies()).single;
    final photo = newId();
    final r = await addRecord(s.store, babySeq: baby.seq, note: '新照片', photoIds: [photo]);
    await s.photos.importPhoto(photo, r.id, [4, 5]);
    await s.syncBeforeSignOut();
    await s.holdCloud();
    final here = await s.onlyHere();
    expect(here.photos, 1);
    expect(here.records, 0, reason: '紀錄傳上去了');
    s.releaseCloud();
  });

  test('雲端的照片被刪掉、手機上只剩暫存：登出前對帳會發現；照片開關開著就重傳，沒開就算只在手機上', () async {
    final (s, photo) = await syncedPhone();
    await s.photos.resolve(photo); // 看過:手機上有暫存
    cloud.files.removeWhere((_, e) => e.name == '$photo.jpg');
    await s.syncBeforeSignOut();
    await s.holdCloud();
    expect((await s.onlyHere()).photos, 0);
    expect(cloud.visible, contains('$photo.jpg'), reason: '重新傳上去了');
    s.releaseCloud();

    await s.photos.resolve(photo);
    cloud.files.removeWhere((_, e) => e.name == '$photo.jpg');
    await s.store.setSetting(Keys.syncPhotos, '0');
    await s.syncBeforeSignOut();
    await s.holdCloud();
    expect((await s.onlyHere()).photos, 1, reason: '不能說「雲端硬碟裡的保留」');
    s.releaseCloud();
  });

  test('清除時刪掉使用記錄與當機的內容：下一個帳號送意見回饋不會帶出前一個帳號的', () async {
    final (s, _) = await syncedPhone();
    final noBackup = s.diagnostics.noBackupDir;
    await AppLog.init(noBackup);
    AppLog.info('sync.ok');
    AppLog.info('test.before_sign_out');
    File('$noBackup/last_native_crash.txt').writeAsStringSync('crash');
    File('$noBackup/native_crash.txt').writeAsStringSync('crash');
    expect([for (final l in await AppLog.recent()) l['c']], contains('test.before_sign_out'));

    await s.holdCloud();
    await s.signOutAndClear();

    expect([for (final l in await AppLog.recent()) l['c']], isNot(contains('test.before_sign_out')));
    expect(File('$noBackup/last_native_crash.txt').existsSync(), isFalse);
    expect(File('$noBackup/native_crash.txt').existsSync(), isFalse);
  });

  test('握住之後，同步與照片都不開始新的一輪（回到前景、本機修改、重試、手動都一樣）', () async {
    final (s, _) = await syncedPhone();
    await s.holdCloud();
    final ops = cloud.ops;
    s.sync.onForeground();
    s.sync.requestSoon();
    await s.sync.syncNow(reason: 'test');
    await s.photos.processCloud();
    await s.photos.compareNow();
    expect(cloud.ops, ops);
    s.releaseCloud();
    await s.sync.syncNow(reason: 'test');
    expect(cloud.ops, greaterThan(ops), reason: '取消登出就放開');
  });

  test('按登出時有一輪同步卡在途中：等它做完才清，它寫進來的不會留下', () async {
    // 另一支手機剛傳了一筆,這支手機的這一輪正在下載它。
    final (s, _) = await syncedPhone();
    final other = await phone(signedIn: true);
    await other.sync.startFresh('u1');
    await other.store.setSetting(Keys.syncRecords, '1');
    await other.sync.syncNow(reason: 'test');
    final baby = (await other.store.babies()).single;
    await addRecord(other.store, babySeq: baby.seq, note: '另一支剛寫的');
    await other.sync.syncNow(reason: 'test');

    final reading = Completer<void>(), go = Completer<void>();
    cloud.beforeRead = (name) async {
      if (!name.startsWith(CloudNames.recordPrefix)) return;
      cloud.beforeRead = null;
      reading.complete();
      await go.future;
    };
    final round = s.sync.syncNow(reason: 'test');
    await reading.future;
    final clearing = () async {
      await s.holdCloud();
      await s.signOutAndClear();
    }();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    go.complete();
    await round;
    await clearing;
    final db = s.store.db;
    expect(await db.select(db.records).get(), isEmpty);
    expect(await s.store.babies(), isEmpty);
  });

  test('資料庫清完、照片檔還沒刪就被關掉：下次開 App 把檔案刪完', () async {
    final (s, photo) = await syncedPhone();
    await s.photos.resolve(photo); // 手機上有暫存
    final store = s.store;
    // 已經登出、資料庫清空,只剩「正在清除」與照片檔。
    await s.holdCloud();
    await store.setSetting(Keys.clearing, '1');
    await store.setSetting(Keys.syncRecords, '0');
    await store.setSetting(Keys.syncPhotos, '0');
    await s.auth.signOut();
    final db = store.db;
    await db.delete(db.records).go();
    await db.delete(db.babies).go();
    await db.delete(db.photos).go();
    final cached = Directory('${root.path}/tmp/photo_cloud');
    expect(cached.existsSync() && cached.listSync().isNotEmpty, isTrue);
    final reopened = Services.forTest(
      store: store,
      diagnostics: Diagnostics(store)..noBackupDir = s.diagnostics.noBackupDir,
      package: PackageInfo(appName: 'x', packageName: 'x', version: '1.0.0', buildNumber: '1000'),
      passDir: s.diagnostics.noBackupDir,
      googleConfigured: true,
    )..debugCloud = () => cloud;
    await reopened.prepare();
    reopened.sync.dispose();
    expect(cached.existsSync(), isFalse);
    expect(await store.getSetting(Keys.clearing), isNull);
  });

  test('清到一半被關掉：下次開 App 先確定已登出、同步已關，再清完', () async {
    final (s, _) = await syncedPhone();
    final before = cloud.snapshot();
    // 只記下了「正在清除」就被關掉:帳號、同步開關、資料都還在。
    await s.store.setSetting(Keys.clearing, '1');
    final store = s.store;
    final reopened = Services.forTest(
      store: store,
      diagnostics: Diagnostics(store)..noBackupDir = s.diagnostics.noBackupDir,
      package: PackageInfo(appName: 'x', packageName: 'x', version: '1.0.0', buildNumber: '1000'),
      passDir: s.diagnostics.noBackupDir,
      googleConfigured: true,
    )..debugCloud = () => cloud;
    await reopened.prepare();
    reopened.sync.dispose();
    expect(reopened.auth.state, AuthState.signedOut);
    expect(await store.getSetting(Keys.syncRecords), isNot('1'));
    expect(await store.babies(), isEmpty);
    expect(await store.getSetting(Keys.clearing), isNull);
    expect(cloud.snapshot(), before);
  });
}

class _Google extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
  @override
  Future<void> init(InitParameters params) async {}

  @override
  Future<AuthenticationResults?>? attemptLightweightAuthentication(AttemptLightweightAuthenticationParameters p) =>
      Future.value(null);

  @override
  bool supportsAuthenticate() => true;

  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) async => AuthenticationResults(
      user: GoogleSignInUserData(email: 'u1@example.com', id: 'u1'),
      // exp: 2100 年
      authenticationTokens: const AuthenticationTokenData(idToken: 'header.eyJleHAiOjQxMDI0NDQ4MDB9.sig'));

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
