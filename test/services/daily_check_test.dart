import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mama_fufood/core/time.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/api_client.dart';
import 'package:mama_fufood/services/auth_service.dart';
import 'package:mama_fufood/services/daily_check.dart';
import 'package:mama_fufood/services/services.dart';

/// 被強制更新擋住時,不能「一天只檢查一次」:後台調低門檻後,下次開 App 就要能解除。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // 內建的公用資料從 assets 讀

  test('被強制更新擋住時，開 App 會重新檢查（至少隔 2 小時、留 2 次給按鈕）；後台調低門檻就解除', () async {
    final store = Store(AppDb(NativeDatabase.memory()));
    addTearDown(store.db.close);
    await store.setSetting('auth_user', jsonEncode({'sub': 'u1', 'email': 'mom@example.com'}));
    await store.setSetting('auth_app_token', 'mff1.x.y');
    await store.setSetting('auth_app_token_exp', '${DateTime.now().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}');
    final auth = AuthService(StoreAuthStorage(store, passDir: Directory.systemTemp.createTempSync('mff_pass_').path));
    await auth.init();

    var minVersion = '1.0.0';
    var calls = 0, left = 9;
    final api = ApiClient(auth, baseUrl: 'https://backend.test', client: MockClient((req) async {
      calls++;
      return http.Response(
          jsonEncode({
            'min_app_version': minVersion,
            'force_update': DailyCheckService.compareVersions('0.1.0', minVersion) < 0,
            'force_reason': '',
            'update_url': '',
            'latest_version': '1.0.0',
            'checks_left': left,
            'datasets': {},
          }),
          200,
          headers: {'content-type': 'application/json'});
    }));
    final check = DailyCheckService(store: store, auth: auth, api: api, appVersion: () => '0.1.0');
    Future<void> twoHoursLater() async => store.setSetting(CheckKeys.lastAt,
        '${DateTime.now().subtract(DailyCheckService.forcedCheckGap).millisecondsSinceEpoch}');

    await check.maybeRun();
    expect(await check.forceUpdate(), isNotNull, reason: '門檻 1.0.0,0.1.0 被擋');
    expect(await store.getSetting(CheckKeys.lastOkDay), '${TimeRules.taipeiToday()}');
    expect(await store.getSetting(CheckKeys.forceAt), isNotNull, reason: '記下伺服器確認的時間');

    // 「前往更新」到瀏覽器再回來:每次回來都是一次,不能一下子把當天的次數用完。
    await check.maybeRun();
    expect(calls, 1, reason: '2 小時內不再自動檢查');

    // 後台把門檻改成 0.1.0。過了 2 小時再開 App:被擋住的狀態要重新檢查,而且解除。
    minVersion = '0.1.0';
    await twoHoursLater();
    await check.maybeRun();
    expect(calls, 2);
    expect(await check.forceUpdate(), isNull);
    expect(await store.getSetting(CheckKeys.forceAt), isNull);

    // 沒被擋住時,同一天不再重複檢查。
    await check.maybeRun();
    expect(calls, 2);

    // 又被擋住,當天只剩 2 次:留給「重新檢查」按鈕,自動的不用。
    minVersion = '1.0.0';
    left = 2;
    expect(await check.run(), contains('已是最新'), reason: '手動檢查照樣可以');
    expect(calls, 3);
    await twoHoursLater();
    await check.maybeRun();
    expect(calls, 3);
    // 昨天記下的「剩 0 次」不算數。
    await store.setSetting(CheckKeys.checksLeftDay, '2000-01-01');
    await check.maybeRun();
    expect(calls, 4);
  });

  test('登入已過期時不自動檢查，也不記成失敗(重新登入後才不會被重試上限擋住)', () async {
    final store = Store(AppDb(NativeDatabase.memory()));
    addTearDown(store.db.close);
    await store.setSetting('auth_user', jsonEncode({'sub': 'u1', 'email': 'mom@example.com'}));
    await store.setSetting('auth_app_token', 'mff1.x.y');
    await store.setSetting('auth_app_token_exp', '${DateTime.now().subtract(const Duration(days: 1)).millisecondsSinceEpoch ~/ 1000}');
    final auth = AuthService(StoreAuthStorage(store, passDir: Directory.systemTemp.createTempSync('mff_pass_').path));
    var calls = 0;
    final api = ApiClient(auth, baseUrl: 'https://backend.test', client: MockClient((req) async {
      calls++;
      return http.Response('{}', 500);
    }));
    auth.exchange = api.createSession;
    await auth.init();
    expect(auth.state, AuthState.sessionExpired);

    final check = DailyCheckService(store: store, auth: auth, api: api, appVersion: () => '0.1.0');
    await check.maybeRun();
    expect(calls, 0);
    expect(await store.getSetting(CheckKeys.failCount), isNull);

    // 手動檢查:告訴使用者要重新登入,同樣不記成失敗。
    expect(await check.run(), contains('登入已過期'));
    expect(calls, 0);
    expect(await store.getSetting(CheckKeys.failCount), isNull);
  });

  test('強制更新的旗標：伺服器 7 天沒再確認就不擋；沒有確認時間的舊旗標從開 App 起算', () async {
    final now = DateTime(2026, 11, 26, 12);
    TimeRules.now = () => now;
    addTearDown(() => TimeRules.now = DateTime.now);
    String ago(Duration d) => '${now.subtract(d).millisecondsSinceEpoch}';
    bool blocks(String version, String? min, String? at) =>
        DailyCheckService.blocks(appVersion: version, minVersion: min, confirmedAt: at);
    expect(blocks('2.0.1', '2.1.0', ago(const Duration(days: 6, hours: 23))), isTrue);
    expect(blocks('2.0.1', '2.1.0', ago(const Duration(days: 7))), isFalse);
    expect(blocks('2.0.1', '2.1.0', null), isTrue, reason: '舊旗標照樣擋');
    expect(blocks('2.1.0', '2.1.0', ago(Duration.zero)), isFalse);
    expect(blocks('2.0.1', null, null), isFalse);

    // 舊旗標:開 App 時從現在起算(沒登入也算)。
    final store = Store(AppDb(NativeDatabase.memory()));
    addTearDown(store.db.close);
    final auth = AuthService(StoreAuthStorage(store, passDir: Directory.systemTemp.createTempSync('mff_pass_').path));
    await auth.init();
    final api = ApiClient(auth, baseUrl: 'https://backend.test', client: MockClient((_) async => http.Response('{}', 500)));
    final check = DailyCheckService(store: store, auth: auth, api: api, appVersion: () => '2.0.1');
    await store.setSetting(CheckKeys.forceMin, '2.1.0');
    await check.maybeRun();
    expect(await store.getSetting(CheckKeys.forceAt), '${now.millisecondsSinceEpoch}');
    expect(await check.forceUpdate(), isNotNull);

    // 之後 7 天都沒有確認:不再擋。
    TimeRules.now = () => now.add(const Duration(days: 7));
    expect(await check.forceUpdate(), isNull);
  });

  test('「前往更新」只打開 App 自己的 GitHub Release 或網站', () {
    for (final ok in [
      'https://github.com/beethoreven/mama-fufood-app/releases/latest',
      'https://github.com/beethoreven/mama-fufood-app/releases/download/v2.1.0/mama-fufood-2.1.0.apk',
      'https://github.com/beethoreven/mama-fufood-app/releases',
      'https://mama-fufood.github.io/mama-fufood-web/',
      'https://MAMA-FUFOOD.github.io/mama-fufood-web/?tab=download',
      ' https://mama-fufood.github.io/mama-fufood-web ',
    ]) {
      expect(UpdateLinks.allowed(ok), isTrue, reason: ok);
      expect(UpdateLinks.target(ok), ok.trim(), reason: ok);
    }
    for (final bad in [
      'http://mama-fufood.github.io/mama-fufood-web/',
      'https://mama-fufood.github.io/',
      'https://mama-fufood.github.io/mama-fufood-web-evil/',
      'https://mama-fufood.github.io/mama-fufood-web/../other/',
      'https://mama-fufood.github.io/mama-fufood-web/%2e%2e/other/',
      'https://github.com/beethoreven/mama-fufood-app/issues/1',
      'https://github.com/beethoreven/mama-fufood-app',
      'https://github.com/someone-else/mama-fufood-app/releases',
      'https://github.com/beethoreven/mama-fufood-app-evil/releases',
      'https://github.com.evil.example/beethoreven/mama-fufood-app/releases',
      'https://mama-fufood.github.io.evil.example/mama-fufood-web/',
      'https://mama-fufood.github.io@example.com/mama-fufood-web/', // 真正的主機是 example.com
      'https://:@mama-fufood.github.io/mama-fufood-web/',
      'https://mama-fufood.github.io:8443/mama-fufood-web/',
      'https://example.com/mama-fufood.apk',
      '',
      'not a url',
    ]) {
      expect(UpdateLinks.allowed(bad), isFalse, reason: bad);
      expect(UpdateLinks.target(bad), UpdateLinks.website, reason: bad);
    }
  });

  test('收到不合規則的公用資料：不存，照實告訴使用者，這次檢查仍算成功（同一天不再重試）', () async {
    final store = Store(AppDb(NativeDatabase.memory()));
    addTearDown(store.db.close);
    await store.setSetting('auth_user', jsonEncode({'sub': 'u1', 'email': 'mom@example.com'}));
    await store.setSetting('auth_app_token', 'mff1.x.y');
    await store.setSetting('auth_app_token_exp', '${DateTime.now().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}');
    final auth = AuthService(StoreAuthStorage(store, passDir: Directory.systemTemp.createTempSync('mff_pass_').path));
    await auth.init();

    // 少了一種食材(ID 永遠不可刪);單位的版本不是文字。
    final foods = (jsonDecode(File('assets/datasets/food_list.json').readAsStringSync()) as Map)['content'] as Map;
    (foods['foods'] as List).removeLast();
    final units = (jsonDecode(File('assets/datasets/units.json').readAsStringSync()) as Map)['content'];
    final api = ApiClient(auth, baseUrl: 'https://backend.test', client: MockClient((req) async {
      return http.Response(
          jsonEncode({
            'min_app_version': '0.1.0',
            'force_update': false,
            'force_reason': '',
            'update_url': '',
            'checks_left': 9,
            'datasets': {
              'food_list': {'status': 'updated', 'version': '20991231000000', 'format_version': 1, 'content': foods},
              'units': {'status': 'updated', 'version': 20991231000000, 'format_version': 1, 'content': units},
            },
          }),
          200,
          headers: {'content-type': 'application/json'});
    }));
    final check = DailyCheckService(store: store, auth: auth, api: api, appVersion: () => '0.1.0');

    expect(await check.run(), endsWith('收到的公用資料有問題，先繼續用手機上的清單'));
    expect(await store.getDataset('food_list'), isNull);
    expect(await store.getDataset('units'), isNull);
    expect(await store.getSetting(CheckKeys.lastOkDay), '${TimeRules.taipeiToday()}');
  });

  test('檢查更新也會說 App 有沒有新版本；開 App 時每個版本只提醒一次', () async {
    final store = Store(AppDb(NativeDatabase.memory()));
    addTearDown(store.db.close);
    await store.setSetting('auth_user', jsonEncode({'sub': 'u1', 'email': 'mom@example.com'}));
    await store.setSetting('auth_app_token', 'mff1.x.y');
    await store.setSetting('auth_app_token_exp', '${DateTime.now().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}');
    final auth = AuthService(StoreAuthStorage(store, passDir: Directory.systemTemp.createTempSync('mff_pass_').path));
    await auth.init();
    Object? latest;
    var minVersion = '0.1.0';
    final api = ApiClient(auth, baseUrl: 'https://backend.test', client: MockClient((req) async => http.Response(
        jsonEncode({
          'min_app_version': minVersion,
          'force_update': DailyCheckService.compareVersions('3.5.0', minVersion) < 0,
          'latest_version': latest,
          'checks_left': 9,
          'datasets': {},
        }),
        200,
        headers: {'content-type': 'application/json'})));
    final check = DailyCheckService(store: store, auth: auth, api: api, appVersion: () => '3.5.0');

    expect(await check.run(), '暫時無法確認有沒有新版本。公用資料已是最新', reason: '伺服器不知道時，不說 App 已是最新');
    latest = '3.5.0';
    expect(await check.run(), 'App 已是最新版，公用資料已是最新');
    expect(await check.takeNewVersion(), isNull);
    latest = null;
    expect(await check.run(), '暫時無法確認有沒有新版本。公用資料已是最新',
        reason: '上次知道的是 3.5.0,但這次伺服器不知道:可能已經有更新的,不能說已是最新');

    latest = '3.10.0';
    expect(await check.run(), '有新版本 3.10.0 可以下載。公用資料已是最新');
    expect(await check.takeNewVersion(), '3.10.0');
    expect(await check.takeNewVersion(), isNull, reason: '提醒過了');
    latest = null;
    expect(await check.run(), startsWith('有新版本 3.10.0'), reason: '伺服器暫時不知道，留著上次的');
    latest = 'v4';
    await check.run();
    expect(await store.getSetting(CheckKeys.latestVersion), '3.10.0', reason: '不是版本號就不理');

    latest = '4.0.0';
    minVersion = '4.0.0';
    await check.run();
    expect(await check.takeNewVersion(), isNull, reason: '強制更新的畫面已經叫人更新了');
  });

  group('剛醒來的伺服器、同時只跑一份、伺服器時間', () {
    late Store store;
    late AuthService auth;
    late Directory pass;
    var asked = 0, notReady = 0, lost = 0;
    Object? latest;
    Map<String, Object?> extra = {};

    setUp(() async {
      store = Store(AppDb(NativeDatabase.memory()));
      pass = Directory.systemTemp.createTempSync('mff_pass_');
      asked = 0;
      notReady = 0;
      lost = 0;
      latest = '3.5.0';
      extra = {};
      await store.setSetting('auth_user', jsonEncode({'sub': 'u1', 'email': 'mom@example.com'}));
      final storage = StoreAuthStorage(store, passDir: pass.path);
      await storage.writeAll({
        'auth_app_token': 'mff1.x.y',
        'auth_app_token_exp': '${DateTime.now().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}',
      });
      auth = AuthService(storage);
      await auth.init();
    });
    tearDown(() async {
      await store.db.close();
      pass.deleteSync(recursive: true);
    });

    DailyCheckService service({Duration wait = Duration.zero}) {
      final api = ApiClient(auth, baseUrl: 'https://backend.test', client: MockClient((req) async {
        asked++;
        if (lost > 0) {
          lost--;
          throw const SocketException('no answer'); // 還在啟動的伺服器,超過請求的時間上限
        }
        if (notReady > 0) {
          notReady--;
          return http.Response(jsonEncode({'code': 'not_ready', 'error': '暫時無法檢查，請稍後再試'}), 503);
        }
        return http.Response(
            jsonEncode({
              'min_app_version': '0.1.0',
              'force_update': false,
              'latest_version': latest,
              'checks_left': 9,
              'datasets': {},
              ...extra,
            }),
            200,
            headers: {'content-type': 'application/json'});
      }));
      return DailyCheckService(store: store, auth: auth, api: api, appVersion: () => '3.5.0', coldStartWait: wait);
    }

    test('剛醒來還沒準備好（503）：稍等再問一次；一直沒好只算一次失敗', () async {
      final check = service();
      notReady = 1;
      await check.maybeRun();
      expect(asked, 2);
      expect(await store.getSetting(CheckKeys.lastOkDay), '${TimeRules.taipeiToday()}');
      expect(await store.getSetting(CheckKeys.failCount), isNull, reason: '還沒準備好不算一次重試');

      await store.setSetting(CheckKeys.lastOkDay, null);
      asked = 0;
      notReady = 99;
      await check.maybeRun();
      expect(asked, 3, reason: '馬上再問兩次,之後等下次開 App');
      expect(await store.getSetting(CheckKeys.failCount), '1', reason: '算一次,不是每問一次算一次');
      expect(await store.getSetting(CheckKeys.lastOkDay), isNull);
    });

    test('完全沒有回應（還在啟動）也稍等再問一次', () async {
      final check = service();
      lost = 1;
      await check.maybeRun();
      expect(asked, 2);
      expect(await store.getSetting(CheckKeys.lastOkDay), '${TimeRules.taipeiToday()}');
      expect(await store.getSetting(CheckKeys.failCount), isNull);
    });

    test('檢查在等伺服器時回到 App：等同一份，只算一次失敗', () async {
      final check = service(wait: const Duration(milliseconds: 50));
      notReady = 99;
      final first = check.maybeRun();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final second = check.maybeRun();
      await Future.wait([first, second]);
      expect(asked, 3);
      expect(await store.getSetting(CheckKeys.failCount), '1');
    });

    test('伺服器還不知道最新版：稍等再問一次（只多一次），之後一天一次', () async {
      final check = service();
      latest = null;
      await check.maybeRun();
      expect(asked, 2, reason: '伺服器在第一個請求之後才在背景查');
      asked = 0;
      await check.maybeRun();
      expect(asked, 0);
    });

    test('手動檢查遇到正在等伺服器的自動檢查：等它跑完再查，不回「正在檢查中」', () async {
      final check = service(wait: const Duration(milliseconds: 30));
      notReady = 1;
      final auto = check.maybeRun();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(await check.run(), 'App 已是最新版，公用資料已是最新');
      await auto;
    });

    test('新通行證只給送出檢查時登入的那個帳號；存不下來也不算檢查失敗', () async {
      extra = {
        'session_token': 'mff1.renewed',
        'session_expires_at': DateTime.now().add(const Duration(days: 180)).millisecondsSinceEpoch ~/ 1000,
      };
      final spy = _RenewSpy(StoreAuthStorage(store, passDir: pass.path));
      await spy.init();
      auth = spy;
      final check = service();
      expect(await check.run(), 'App 已是最新版，公用資料已是最新');
      expect(spy.renewals, [('mff1.renewed', 'u1')], reason: '等伺服器的時候換了帳號,AuthService 才認得出不是現在這個帳號的');

      spy.failing = true;
      await store.setSetting(CheckKeys.lastOkDay, null);
      expect(await check.run(), 'App 已是最新版，公用資料已是最新', reason: '舊的通行證還能用好幾週');
      expect(await store.getSetting(CheckKeys.lastOkDay), '${TimeRules.taipeiToday()}');
      expect(await store.getSetting(CheckKeys.failCount), isNull);
    });

    test('記下伺服器的時間：手機時鐘快了，判斷雲端照片存多久時用伺服器的（只會往後延）', () async {
      final check = service();
      final fast = DateTime.now().add(const Duration(days: 30)); // 手機時鐘快了 30 天
      extra = {'server_time': DateTime.now().toUtc().toIso8601String()};
      await check.run();
      final ageNow = await store.cloudAgeNow();
      expect((ageNow - DateTime.now().millisecondsSinceEpoch).abs(), lessThan(60 * 1000));
      expect(fast.millisecondsSinceEpoch - ageNow, greaterThan(const Duration(days: 29).inMilliseconds));

      // 伺服器的時間比手機快:不提早。
      extra = {'server_time': DateTime.now().add(const Duration(days: 30)).toUtc().toIso8601String()};
      await check.run();
      expect(await store.cloudAgeNow(), lessThanOrEqualTo(DateTime.now().millisecondsSinceEpoch));
    });
  });
}

/// 記下每次換上新通行證時給的帳號;[failing] 時存不下來。
class _RenewSpy extends AuthService {
  _RenewSpy(super.storage);

  final renewals = <(String, String?)>[];
  bool failing = false;

  @override
  Future<void> renewBackendToken(String token, int expiresAt, {String? forSub}) async {
    renewals.add((token, forSub));
    if (failing) throw const FileSystemException('no room');
    return super.renewBackendToken(token, expiresAt, forSub: forSub);
  }
}
