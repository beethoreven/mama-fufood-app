import 'dart:async';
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
import 'package:mama_fufood/ui/flows.dart' show signInMessage;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _MemoryStorage implements AuthStorage {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String? value) async =>
      value == null ? values.remove(key) : values[key] = value;
}

class _FakePlatform extends GoogleSignInPlatform with MockPlatformInterfaceMixin {
  final requests = <AuthorizationRequestDetails>[];
  bool granted = true;
  int lightweightCalls = 0;

  @override
  Future<void> init(InitParameters params) async {}

  @override
  Future<AuthenticationResults?>? attemptLightweightAuthentication(AttemptLightweightAuthenticationParameters params) {
    lightweightCalls++;
    return Future.value(null);
  }

  @override
  bool supportsAuthenticate() => true;

  /// 按登入時 Google 給的帳號與 ID Token;沒設就當成這個測試不會按登入。
  AuthenticationResults? account;
  int signOuts = 0;

  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) async =>
      account ?? (throw UnimplementedError());

  @override
  bool authorizationRequiresUserInteraction() => false;

  @override
  Future<ClientAuthorizationTokenData?> clientAuthorizationTokensForScopes(
      ClientAuthorizationTokensForScopesParameters params) async {
    requests.add(params.request);
    return granted || params.request.promptIfUnauthorized ? const ClientAuthorizationTokenData(accessToken: 'drive-at') : null;
  }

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

/// 登入一次就記住:開 App 不請系統「自動登入」(那會在系統不肯時跳出選帳號畫面)。
void main() {
  late _MemoryStorage storage;
  late _FakePlatform platform;

  setUp(() {
    storage = _MemoryStorage();
    platform = _FakePlatform();
    GoogleSignInPlatform.instance = platform;
  });

  Future<AuthService> restored({String? token, DateTime? expiry}) async {
    storage.values['auth_user'] = jsonEncode({'sub': 'u1', 'email': 'mom@example.com', 'name': '媽媽', 'photo': null});
    if (token != null) {
      storage.values['auth_app_token'] = token;
      storage.values['auth_app_token_exp'] = '${expiry!.millisecondsSinceEpoch ~/ 1000}';
    }
    final auth = AuthService(storage);
    await auth.init();
    return auth;
  }

  test('重開 App:記住的帳號直接是登入狀態，不會請系統自動登入', () async {
    final auth = await restored(token: 'mff1.a.b', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    expect(auth.signedIn, isTrue);
    expect(auth.user!.email, 'mom@example.com');
    expect(platform.lightweightCalls, 0);
    expect(await auth.backendToken(), 'mff1.a.b');
  });

  test('沒登入過:不是登入狀態，後端請求要先登入', () async {
    final auth = AuthService(storage);
    await auth.init();
    expect(auth.signedIn, isFalse);
    expect(auth.backendToken, throwsA(isA<NotSignedIn>()));
  });

  test('通行證快過期或被後端拒絕:用這次登入的 ID Token 換一張；換不到就請使用者重新登入', () async {
    final auth = await restored(token: 'mff1.old', expiry: DateTime.now().toUtc().add(const Duration(hours: 2)));
    var exchanged = 0;
    auth.exchange = (idToken) async {
      exchanged++;
      return (token: 'mff1.new', expiresAt: DateTime.now().toUtc().add(const Duration(days: 180)).millisecondsSinceEpoch ~/ 1000);
    };
    // 這次開 App 沒按登入,手上沒有 ID Token:換不到新的,先用手上還沒過期的那張。
    expect(await auth.backendToken(), 'mff1.old');
    expect(exchanged, 0);
    auth.debugSetIdToken('google-id', DateTime.now().toUtc().add(const Duration(minutes: 30)));
    expect(await auth.backendToken(), 'mff1.new');
    expect(exchanged, 1);
    expect(storage.values['auth_app_token'], 'mff1.new', reason: '換到的通行證要存起來,下次開 App 還在');

    await auth.invalidateBackendToken();
    expect(storage.values.containsKey('auth_app_token'), isFalse);
  });

  test('後端不收這次登入的 ID Token（401，例如登出所有裝置之後）：變成「登入已過期」，不是停在已登入', () async {
    final auth = await restored();
    auth.exchange = (_) async => throw const SessionRefused(SessionRefused.signedOutEverywhere);
    auth.debugSetIdToken('google-id', DateTime.now().toUtc().add(const Duration(minutes: 30)));
    expect(auth.state, AuthState.signedIn);
    var told = 0;
    auth.addListener(() => told++);
    await expectLater(
        auth.backendToken(),
        throwsA(isA<NotSignedIn>()
            .having((e) => e is SessionRefused ? e.code : null, '後端說的原因(往外丟的仍是 NotSignedIn)', 'signed_out_everywhere')));
    expect(auth.state, AuthState.sessionExpired);
    expect(told, greaterThan(0), reason: '畫面要知道');
    // 其他錯誤(連不上)不是被拒絕:ID Token 留著,之後再試。
    auth.debugSetIdToken('google-id-2', DateTime.now().toUtc().add(const Duration(minutes: 30)));
    auth.exchange = (_) async => throw const ApiError(0, 'network', '連不上');
    await expectLater(auth.backendToken(), throwsA(isA<ApiError>()));
    expect(auth.state, AuthState.signedIn);
  });

  group('按登入時後端不收 Google 給的憑證（登出所有裝置之後，Google 給了之前存著的舊憑證）', () {
    const idToken = 'header.eyJleHAiOjQxMDI0NDQ4MDB9.sig'; // exp: 2100 年
    setUp(() => platform.account = const AuthenticationResults(
        user: GoogleSignInUserData(email: 'mom@example.com', id: 'u1'),
        authenticationTokens: AuthenticationTokenData(idToken: idToken)));

    test('讓 Google 登出（下次才拿得到新的憑證），往外丟原因，不當成登入成功', () async {
      final auth = AuthService(storage, googleConfigured: true);
      final sent = <String>[];
      auth.exchange = (token) async {
        sent.add(token);
        throw const SessionRefused('signed_out_everywhere');
      };
      await expectLater(auth.signIn(), throwsA(isA<SessionRefused>().having((e) => e.code, 'code', 'signed_out_everywhere')));
      expect(sent, [idToken]);
      expect(platform.signOuts, 1, reason: '清掉 Google 存著的登入');
      expect(auth.state, isNot(AuthState.signedIn), reason: '沒有通行證、這張 ID Token 也不能再用');
    });

    test('換通行證只是連不上：照舊算登入成功，不讓 Google 登出', () async {
      final auth = AuthService(storage, googleConfigured: true);
      auth.exchange = (_) async => throw const ApiError(0, 'network', '連不上');
      final user = await auth.signIn();
      expect(user.sub, 'u1');
      expect(platform.signOuts, 0);
      expect(auth.state, AuthState.signedIn, reason: '這張 ID Token 之後還能換');
    });
  });

  group('建立服務時接上的換通行證', () {
    late Directory dir;
    late Store store;
    late http.Response Function() answer;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('mff_refused_');
      store = Store(AppDb(NativeDatabase.memory()));
    });
    tearDown(() async {
      await store.db.close();
      await dir.delete(recursive: true);
    });

    Services services() => Services.forTest(
          store: store,
          diagnostics: Diagnostics(store)..noBackupDir = dir.path,
          package: PackageInfo(appName: 'x', packageName: 'x', version: '3.7.0', buildNumber: '3070'),
          passDir: dir.path,
          api: (auth) => ApiClient(auth,
              baseUrl: 'https://backend.test/mama-fufood', client: MockClient((_) async => answer())),
        );

    test('後端回 401：丟 SessionRefused，帶著後端說的原因', () async {
      answer = () => http.Response(jsonEncode({'code': 'signed_out_everywhere', 'error': 'x'}), 401);
      await expectLater(services().auth.exchange!('id'),
          throwsA(isA<SessionRefused>().having((e) => e.code, 'code', 'signed_out_everywhere')));
      answer = () => http.Response(jsonEncode({'code': 'invalid_token', 'error': 'x'}), 401);
      await expectLater(services().auth.exchange!('id'), throwsA(isA<SessionRefused>().having((e) => e.code, 'code', 'invalid_token')));
    });

    test('其他錯誤（例如後端還在醒來的 503）不是拒絕：照原樣往外丟', () async {
      answer = () => http.Response(jsonEncode({'code': 'not_ready', 'error': 'x'}), 503);
      await expectLater(services().auth.exchange!('id'), throwsA(isA<ApiError>().having((e) => e.status, 'status', 503)));
    });
  });

  test('登入失敗的說明：剛登出所有裝置、拿到舊憑證時說原因；其他 401 是一般的登入失敗', () {
    expect(signInMessage(const SessionRefused('signed_out_everywhere')), '這個帳號剛登出所有裝置，這次拿到的是之前的登入資料。請再按一次登入；還是不行的話，請過幾分鐘再試。');
    expect(signInMessage(const SessionRefused('invalid_token')), '登入沒有成功，請稍後再試');
    expect(signInMessage(const SessionRefused()), '登入沒有成功，請稍後再試');
  });

  SessionExchange neverCalled() => (_) async => fail('不該換通行證');

  group('登入已過期(記住了帳號,但通行證拿不到)', () {
    test('重開 App 時通行證已過期、手上沒有 ID Token:是「登入已過期」，不是未登入，也不請系統自動登入', () async {
      storage.values['auth_user'] = jsonEncode({'sub': 'u1', 'email': 'mom@example.com', 'name': null, 'photo': null});
      storage.values['auth_app_token'] = 'mff1.old';
      storage.values['auth_app_token_exp'] = '${DateTime.now().toUtc().subtract(const Duration(days: 1)).millisecondsSinceEpoch ~/ 1000}';
      final auth = AuthService(storage)..exchange = neverCalled();
      final seen = <AuthState>[];
      auth.addListener(() => seen.add(auth.state));
      await auth.init();
      expect(auth.state, AuthState.sessionExpired);
      expect(seen, [AuthState.sessionExpired], reason: '通知畫面時通行證要已經讀回來,不能先通知一個不對的狀態');
      expect(auth.signedIn, isTrue, reason: '帳號還記得,雲端硬碟照常能用');
      expect(platform.lightweightCalls, 0);
      await expectLater(auth.backendToken(), throwsA(isA<NotSignedIn>()));
      expect(await auth.driveAccessToken(interactive: false), 'drive-at');
    });

    test('重開 App 時通行證還有效:直接是登入狀態，畫面只收到一次正確的通知', () async {
      storage.values['auth_user'] = jsonEncode({'sub': 'u1', 'email': 'mom@example.com', 'name': null, 'photo': null});
      storage.values['auth_app_token'] = 'mff1.ok';
      storage.values['auth_app_token_exp'] = '${DateTime.now().toUtc().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}';
      final auth = AuthService(storage)..exchange = neverCalled();
      final seen = <AuthState>[];
      auth.addListener(() => seen.add(auth.state));
      await auth.init();
      expect(seen, [AuthState.signedIn]);
    });

    test('後端拒絕通行證(401):通知畫面變成「登入已過期」；重新登入拿到 ID Token 後恢復', () async {
      final auth = await restored(token: 'mff1.a.b', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
      auth.exchange = (_) async =>
          (token: 'mff1.new', expiresAt: DateTime.now().toUtc().add(const Duration(days: 180)).millisecondsSinceEpoch ~/ 1000);
      expect(auth.state, AuthState.signedIn);
      var notified = 0;
      auth.addListener(() => notified++);
      await auth.invalidateBackendToken();
      expect(auth.state, AuthState.sessionExpired);
      expect(notified, 1);

      auth.debugSetIdToken('google-id', DateTime.now().toUtc().add(const Duration(minutes: 30)));
      expect(auth.state, AuthState.signedIn);
      expect(await auth.backendToken(), 'mff1.new');
    });

    test('backendToken 發現拿不到通行證時通知畫面', () async {
      final auth = await restored();
      auth.exchange = neverCalled();
      var notified = 0;
      auth.addListener(() => notified++);
      await expectLater(auth.backendToken(), throwsA(isA<NotSignedIn>()));
      expect(notified, 1);
    });

    test('沒有設定後端的版本:沒有通行證也算登入，不會顯示登入已過期', () async {
      final auth = await restored();
      expect(auth.exchange, isNull);
      expect(auth.state, AuthState.signedIn);
    });

    test('換新通行證失敗(連不上後端)時，手上還沒過期的先繼續用', () async {
      final auth = await restored(token: 'mff1.old', expiry: DateTime.now().toUtc().add(const Duration(hours: 2)));
      auth.exchange = (_) async => throw Exception('offline');
      auth.debugSetIdToken('google-id', DateTime.now().toUtc().add(const Duration(minutes: 30)));
      expect(await auth.backendToken(), 'mff1.old');
    });

    test('登出後是未登入', () async {
      final auth = await restored();
      auth.exchange = neverCalled();
      expect(auth.state, AuthState.sessionExpired);
      await auth.signOut();
      expect(auth.state, AuthState.signedOut);
    });
  });

  test('每日檢查附的新通行證會換上', () async {
    final auth = await restored(token: 'mff1.old', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    await auth.renewBackendToken('mff1.renewed', DateTime.now().toUtc().add(const Duration(days: 180)).millisecondsSinceEpoch ~/ 1000);
    expect(await auth.backendToken(), 'mff1.renewed');
  });

  test('登出:帳號與通行證都清掉', () async {
    final auth = await restored(token: 'mff1.a.b', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    await auth.signOut();
    expect(auth.signedIn, isFalse);
    expect(storage.values, isEmpty);
  });

  test('雲端硬碟授權:指定記住的帳號，不跳畫面；沒有授權時只有使用者按按鈕才跳', () async {
    final auth = await restored();
    expect(await auth.driveAccessToken(interactive: false), 'drive-at');
    expect(platform.requests.single.userId, 'u1');
    expect(platform.requests.single.email, 'mom@example.com');
    expect(platform.requests.single.promptIfUnauthorized, isFalse);

    platform.granted = false;
    expect(() => auth.driveAccessToken(interactive: false), throwsA(isA<DriveNotAuthorized>()));
    expect(await auth.driveAccessToken(interactive: true), 'drive-at');
    expect(platform.requests.last.promptIfUnauthorized, isTrue);
    expect(platform.lightweightCalls, 0);
  });

  test('每日檢查等待中換了帳號:帶回來的新通行證是前一個帳號的,不換上', () async {
    final auth = await restored(token: 'mff1.mine', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    await auth.renewBackendToken(
      'mff1.someone-else',
      DateTime.now().toUtc().add(const Duration(days: 180)).millisecondsSinceEpoch ~/ 1000,
      forSub: 'another-account',
    );
    expect(await auth.backendToken(), 'mff1.mine');
  });

  test('401 晚回來、通行證已經換新:只丟送出去的那張,新的留著並拿來重送', () async {
    final auth = await restored(token: 'mff1.old', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    auth.exchange = neverCalled();
    final answer = Completer<void>();
    final sent = <String?>[];
    final api = ApiClient(auth,
        baseUrl: 'https://backend.test/mama-fufood',
        client: MockClient((req) async {
          sent.add(req.headers['Authorization']);
          if (sent.length == 1) {
            await answer.future;
            return http.Response('{"code":"invalid_token","error":"x"}', 401);
          }
          return http.Response('{"id":"f1"}', 200);
        }));
    final call = api.feedback({'id': 'f1'});
    await pumpEventQueue();
    // 同時,每日檢查拿到一張新的。
    await auth.renewBackendToken('mff1.new', DateTime.now().toUtc().add(const Duration(days: 180)).millisecondsSinceEpoch ~/ 1000);
    answer.complete();
    expect(await call, {'id': 'f1'});
    expect(sent, ['Bearer mff1.old', 'Bearer mff1.new']);
    expect(auth.state, AuthState.signedIn);
    expect(storage.values['auth_app_token'], 'mff1.new');
  });

  test('401 拒絕的就是手上這張:丟掉', () async {
    final auth = await restored(token: 'mff1.bad', expiry: DateTime.now().toUtc().add(const Duration(days: 100)));
    auth.exchange = neverCalled();
    final api = ApiClient(auth,
        baseUrl: 'https://backend.test/mama-fufood',
        client: MockClient((req) async => http.Response('{"code":"invalid_token","error":"x"}', 401)));
    await expectLater(api.feedback({'id': 'f1'}), throwsA(isA<NotSignedIn>()));
    expect(storage.values.containsKey('auth_app_token'), isFalse);
    expect(auth.state, AuthState.sessionExpired);
  });

  group('通行證不進 Android 的備份與換機搬移(files/db/ 會備份)', () {
    late Store store;
    late Directory noBackup;
    setUp(() {
      store = Store(AppDb(NativeDatabase.memory()));
      noBackup = Directory.systemTemp.createTempSync('mff_nobackup_');
    });
    tearDown(() async {
      await store.db.close();
      if (noBackup.existsSync()) noBackup.deleteSync(recursive: true);
    });

    StoreAuthStorage storeStorage() => StoreAuthStorage(store, passDir: noBackup.path);
    String inDays(int days) => '${DateTime.now().toUtc().add(Duration(days: days)).millisecondsSinceEpoch ~/ 1000}';
    const user = '{"sub":"u1","email":"mom@example.com","name":null,"photo":null}';

    test('重開 App 仍是登入狀態;通行證不在資料庫裡;還原到新手機要重新登入', () async {
      final first = storeStorage();
      await first.write('auth_user', user);
      await first.write('auth_app_token', 'mff1.x.y');
      await first.write('auth_app_token_exp', inDays(100));
      expect(await store.getSetting('auth_app_token'), isNull, reason: '資料庫會跟著雲端備份到別支手機');
      expect(await store.getSetting('auth_app_token_exp'), isNull);
      expect(await store.getSetting('auth_user'), isNotNull, reason: '記住的帳號照樣備份,新手機知道是誰');

      // 重開:同一個資料庫、同一支手機,全新的服務。
      final again = AuthService(storeStorage())..exchange = neverCalled();
      await again.init();
      expect(again.state, AuthState.signedIn);
      expect(await again.backendToken(), 'mff1.x.y');
      expect(platform.lightweightCalls, 0);

      // 新手機:資料庫從備份還原,不備份的資料夾是空的。
      noBackup = Directory.systemTemp.createTempSync('mff_nobackup_new_');
      final restoredPhone = AuthService(storeStorage())..exchange = neverCalled();
      await restoredPhone.init();
      expect(restoredPhone.state, AuthState.sessionExpired, reason: '帳號記得,但要按一次登入才拿得到通行證');
      expect(platform.lightweightCalls, 0);
    });

    test('同時寫入(401 丟掉舊的、同時換上新的)也不會讓檔案跟手上的不一致', () async {
      final storage = storeStorage();
      await storage.write('auth_user', user);
      await Future.wait([
        storage.write('auth_app_token', null),
        storage.write('auth_app_token_exp', null),
        storage.write('auth_app_token', 'mff1.new'),
        storage.write('auth_app_token_exp', inDays(180)),
      ]);
      final again = AuthService(storeStorage())..exchange = neverCalled();
      await again.init();
      expect(await again.backendToken(), 'mff1.new');
    });

    test('舊版升級上來不會被登出:資料庫裡的通行證搬到不備份的地方', () async {
      // 3.6.0 以前把通行證跟帳號一起存在資料庫的設定表。
      await store.setSetting('auth_user', user);
      await store.setSetting('auth_app_token', 'mff1.old');
      await store.setSetting('auth_app_token_exp', inDays(100));

      final upgraded = AuthService(storeStorage())..exchange = neverCalled();
      await upgraded.init();
      expect(upgraded.state, AuthState.signedIn);
      expect(await upgraded.backendToken(), 'mff1.old');
      expect(platform.lightweightCalls, 0);
      expect(await store.getSetting('auth_app_token'), isNull, reason: '搬走之後下一次備份就沒有它');
      expect(await store.getSetting('auth_app_token_exp'), isNull);

      final next = AuthService(storeStorage())..exchange = neverCalled();
      await next.init();
      expect(next.state, AuthState.signedIn);
      expect(await next.backendToken(), 'mff1.old');

      await next.signOut();
      final afterSignOut = AuthService(storeStorage());
      await afterSignOut.init();
      expect(afterSignOut.state, AuthState.signedOut);
      expect(await storeStorage().read('auth_app_token'), isNull);
    });

    test('搬移時檔案裡已經有通行證(較新的):不被資料庫裡的舊值蓋掉;只剩一半的舊值也不搬', () async {
      final storage = storeStorage();
      await storage.write('auth_user', user);
      await storage.writeAll({'auth_app_token': 'mff1.new', 'auth_app_token_exp': inDays(100)});
      // 從 3.6.0 以前的備份還原的設定表,或搬到一半被關掉留下的。
      await store.setSetting('auth_app_token', 'mff1.old');
      final again = AuthService(storeStorage())..exchange = neverCalled();
      await again.init();
      expect(await again.backendToken(), 'mff1.new');
      expect(await store.getSetting('auth_app_token'), isNull, reason: '舊值照樣從會備份的地方拿掉');

      await again.signOut();
      await store.setSetting('auth_user', user);
      await store.setSetting('auth_app_token_exp', inDays(100)); // 只剩到期日
      final half = AuthService(storeStorage())..exchange = neverCalled();
      await half.init();
      expect(half.state, AuthState.sessionExpired);
      expect(await store.getSetting('auth_app_token_exp'), isNull);
    });

    test('通行證和到期日一次寫入:中途被關掉不會只留一半', () async {
      final storage = _CountingStorage(storeStorage());
      await storage.write('auth_user', user);
      final auth = AuthService(storage)..exchange = neverCalled();
      await auth.init();
      storage.writes.clear();
      final exp = inDays(100); // 只算一次:跨過整秒時,兩次算出來會差 1
      await auth.renewBackendToken('mff1.r', int.parse(exp));
      expect(storage.writes, [
        {'auth_app_token': 'mff1.r', 'auth_app_token_exp': exp},
      ]);
      final m = jsonDecode(File('${noBackup.path}/${StoreAuthStorage.fileName}').readAsStringSync()) as Map;
      expect((m['auth_app_token'], m['auth_app_token_exp']), ('mff1.r', exp));
    });

    test('登出時通行證寫不進去:照樣變成未登入,其他清理也照做', () async {
      final storage = _FailingPassStorage(storeStorage());
      await storage.write('auth_user', user);
      await storage.inner.writeAll({'auth_app_token': 'mff1.x', 'auth_app_token_exp': inDays(100)});
      var cleaned = false;
      final auth = AuthService(storage)
        ..exchange = neverCalled()
        ..onSignedOut = () async => cleaned = true;
      await auth.init();
      expect(auth.state, AuthState.signedIn);
      storage.failing = true;
      await auth.signOut();
      expect(auth.state, AuthState.signedOut);
      expect(await store.getSetting('auth_user'), isNull);
      expect(cleaned, isTrue, reason: '待送的意見回饋照樣丟掉');
    });
  });
}

/// 記下每一次寫入,每次寫入帶了哪些值。
class _CountingStorage implements AuthStorage, AuthStorageAllAtOnce {
  _CountingStorage(this.inner);

  final StoreAuthStorage inner;
  final writes = <Map<String, String?>>[];

  @override
  Future<String?> read(String key) => inner.read(key);

  @override
  Future<void> write(String key, String? value) {
    writes.add({key: value});
    return inner.write(key, value);
  }

  @override
  Future<void> writeAll(Map<String, String?> values) {
    writes.add(Map.of(values));
    return inner.writeAll(values);
  }
}

/// [failing] 打開之後,寫通行證一律失敗(像檔案寫不進去)。
class _FailingPassStorage implements AuthStorage, AuthStorageAllAtOnce {
  _FailingPassStorage(this.inner);

  final StoreAuthStorage inner;
  bool failing = false;

  @override
  Future<String?> read(String key) => inner.read(key);

  @override
  Future<void> write(String key, String? value) => writeAll({key: value});

  @override
  Future<void> writeAll(Map<String, String?> values) async {
    if (failing && values.keys.any((k) => k.startsWith('auth_app_token'))) {
      throw const FileSystemException('no room');
    }
    return inner.writeAll(values);
  }
}
