import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mama_fufood/core/text.dart';
import 'package:mama_fufood/core/time.dart';
import 'package:mama_fufood/services/daily_check.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/api_client.dart';
import 'package:mama_fufood/services/auth_service.dart';
import 'package:mama_fufood/services/diagnostics.dart';
import 'package:mama_fufood/services/services.dart';
import 'package:mama_fufood/services/sync_engine.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import '../services/fake_cloud.dart';
import '../services/photo_helpers.dart';
import 'harness.dart';

/// 帳號選單的「登出」與「登出所有裝置」:登出會清掉手機上這個帳號的資料,只在確定都在雲端時才直接刪;
/// 其他情況說清楚會失去什麼,預設取消。登入已過期時只登出、不刪。
void main() {
  setUpUiTests();

  late Directory root, pass;
  late List<http.Request> sent;
  late http.Response Function() answer;
  late ErrorLog errors;
  late FakeCloud cloud;
  late PathProviderPlatform paths;
  late _GatedPaths gated;

  setUp(() {
    root = Directory.systemTemp.createTempSync('mff_signout_');
    pass = Directory('${root.path}/pass')..createSync();
    paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = gated = _GatedPaths(root.path);
    sent = [];
    answer = () => http.Response(jsonEncode({'status': 'ok'}), 200, headers: {'content-type': 'application/json'});
    GoogleSignInPlatform.instance = _QuietGoogle();
    cloud = FakeCloud();
  });
  tearDown(() {
    PathProviderPlatform.instance = paths;
    root.deleteSync(recursive: true);
  });

  /// 登入著的手機(有通行證)、一個寶寶、一筆紀錄。[syncOn]:紀錄同步開著,已經同步過一次。
  /// [expired]:登入已過期。
  Future<Services> start(WidgetTester tester, {bool syncOn = false, bool expired = false}) async {
    final services = (await tester.runAsync(() async {
      final store = Store(AppDb(NativeDatabase.memory()));
      final diagnostics = Diagnostics(store);
      await diagnostics.init();
      await store.setSetting(Keys.policyAck, File('assets/texts/policy_version.txt').readAsStringSync().trim());
      final baby = await store.addBaby('小寶');
      await store.setSetting(Keys.currentBaby, '${baby.seq}');
      await addRecord(store, babySeq: baby.seq, note: '第一口');
      final storage = StoreAuthStorage(store, passDir: pass.path);
      await storage.write(
        'auth_user',
        jsonEncode({'sub': 'u1', 'email': 'mom@example.com', 'name': null, 'photo': null}),
      );
      await storage.writeAll({
        'auth_app_token': 'mff1.u1',
        'auth_app_token_exp':
            '${(expired ? fixedNow.subtract(const Duration(days: 1)) : DateTime.now().add(const Duration(days: 100))).millisecondsSinceEpoch ~/ 1000}',
      });
      final services = Services.forTest(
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
      )..debugCloud = () => cloud;
      await services.prepare();
      if (syncOn) {
        await services.sync.startFresh('u1');
        await store.setSetting(Keys.syncRecords, '1');
        await services.sync.syncNow(reason: 'test');
      }
      return services;
    }))!;
    // 和其他行為測試一樣不看版面溢出(畫面測試的字型和手機上不同;版面另由 layout_test 檢查)。
    errors = ErrorLog.start();
    await pumpApp(tester, services, screens[1], 1.0);
    return services;
  }

  /// 跑 [body],最後拆掉畫面,確認除了版面溢出沒有別的錯誤。
  Future<void> run(WidgetTester tester, Future<void> Function(Services services) body,
      {bool syncOn = false, bool expired = false}) async {
    final services = await start(tester, syncOn: syncOn, expired: expired);
    try {
      expect(services.auth.state, expired ? AuthState.sessionExpired : AuthState.signedIn);
      await body(services);
    } finally {
      await tearDownApp(tester, services);
      errors.stop();
    }
    final other = errors.details.where((d) => !ErrorLog.isOverflow(d)).toList();
    expect(other, isEmpty, reason: errors.describe(other));
  }

  Future<void> waitFor(WidgetTester tester, Finder f) async {
    for (var i = 0; i < 200 && f.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(f, findsWidgets);
  }

  Future<int> babies(WidgetTester tester, Services s) async => (await tester.runAsync(s.store.babies))!.length;

  Future<void> pick(WidgetTester tester, String item, {String tooltip = 'mom@example.com'}) async {
    await tap(tester, find.byTooltip(tooltip));
    await tap(tester, find.text(item));
  }

  group('登出所有裝置', () {
    testWidgets('確認後先請後端讓所有通行證失效，再照登出的流程確認資料；這支手機登出並清掉資料', (tester) async {
      await run(tester, (services) async {
        await pick(tester, '登出所有裝置');
        expect(find.textContaining('每一支手機（包括這支）都要重新登入'), findsOneWidget);
        await tap(tester, find.widgetWithText(FilledButton, '登出所有裝置'));
        await waitFor(tester, find.text('紀錄沒有同步到雲端'));
        expect(sent, hasLength(1), reason: '先撤銷');
        await tap(tester, find.text('刪除並登出'));
        await waitFor(tester, find.text('已登出所有裝置，這支手機上的資料已刪除'));
        expect(sent.single.method, 'POST');
        expect(sent.single.headers['Authorization'], 'Bearer mff1.u1');
        expect(services.auth.state, AuthState.signedOut);
        expect(await babies(tester, services), 0);
        await waitFor(tester, find.text('從雲端取回'));
      });
    });

    testWidgets('後端失敗：說原因，這支手機不登出、資料都在', (tester) async {
      answer = () => http.Response.bytes(utf8.encode(jsonEncode({'code': 'not_ready', 'error': '暫時無法處理，請稍後再試'})), 503);
      await run(tester, (services) async {
        await pick(tester, '登出所有裝置');
        await tap(tester, find.widgetWithText(FilledButton, '登出所有裝置'));
        await waitFor(tester, find.textContaining('沒有登出'));
        expect(find.text('紀錄沒有同步到雲端'), findsNothing, reason: '撤銷失敗就什麼都不動');
        expect(find.text('沒有登出：暫時無法處理，請稍後再試'), findsOneWidget);
        expect(sent, hasLength(1));
        expect(services.auth.state, AuthState.signedIn);
        expect(await babies(tester, services), 1);
      });
    });

    testWidgets('按取消：什麼都不送', (tester) async {
      await run(tester, (services) async {
        await pick(tester, '登出所有裝置');
        await tap(tester, find.text('取消'));
        expect(sent, isEmpty);
        expect(services.auth.state, AuthState.signedIn);
      });
    });
  });

  testWidgets('同步開、全部在雲端：說明雲端的保留，確認後清掉手機上的資料，雲端不動，回到第一次開啟的畫面', (tester) async {
    await run(tester, syncOn: true, (services) async {
      final before = cloud.snapshot();
      await pick(tester, '登出');
      await waitFor(tester, find.textContaining('雲端硬碟裡的保留'));
      await tap(tester, find.widgetWithText(FilledButton, '登出'));
      await waitFor(tester, find.text('已登出，這支手機上的資料已刪除'));
      expect(services.auth.state, AuthState.signedOut);
      expect(await babies(tester, services), 0);
      expect(cloud.snapshot(), before);
      await waitFor(tester, find.text('從雲端取回'));
    });
  });

  testWidgets('同步開、有紀錄只在手機上（沒有網路）：列出來，預設取消；按「仍要刪除並登出」才刪', (tester) async {
    await run(tester, syncOn: true, (services) async {
      await tester.runAsync(() async {
        final baby = (await services.store.babies()).single;
        await addRecord(services.store, babySeq: baby.seq, id: newId(), note: '剛寫的');
      });
      cloud.offline = true;
      await pick(tester, '登出');
      await waitFor(tester, find.text('有資料只在這支手機上'));
      expect(find.textContaining('還有 1 筆紀錄只在這支手機上，現在登出會永久遺失。'), findsOneWidget);
      await tap(tester, find.widgetWithText(FilledButton, '取消'));
      expect(services.auth.state, AuthState.signedIn);
      expect(await babies(tester, services), 1);

      await pick(tester, '登出');
      await waitFor(tester, find.text('有資料只在這支手機上'));
      await tap(tester, find.text('仍要刪除並登出'));
      await waitFor(tester, find.text('已登出，這支手機上的資料已刪除'));
      expect(await babies(tester, services), 0);
    });
  });

  testWidgets('同步沒開：警告；取消不刪；可以先去匯出；確認才刪', (tester) async {
    await run(tester, (services) async {
      await pick(tester, '登出');
      await waitFor(tester, find.text('紀錄沒有同步到雲端'));
      await tap(tester, find.text('取消'));
      expect(services.auth.state, AuthState.signedIn);
      expect(await babies(tester, services), 1);

      await pick(tester, '登出');
      await waitFor(tester, find.text('紀錄沒有同步到雲端'));
      await tap(tester, find.text('先去匯出'));
      expect(find.widgetWithText(FilledButton, '匯出'), findsOneWidget, reason: '開了匯出頁');
      expect(services.auth.state, AuthState.signedIn);

      await pick(tester, '登出');
      await waitFor(tester, find.text('紀錄沒有同步到雲端'));
      await tap(tester, find.text('刪除並登出'));
      await waitFor(tester, find.text('已登出，這支手機上的資料已刪除'));
      expect(await babies(tester, services), 0);
      expect(find.widgetWithText(FilledButton, '匯出'), findsNothing, reason: '回到第一次開啟的畫面');
    });
  });

  testWidgets('清除進行中：擋住畫面，不顯示第一次開啟的畫面；清完放開才顯示', (tester) async {
    await run(tester, (services) async {
      await pick(tester, '登出');
      await waitFor(tester, find.text('紀錄沒有同步到雲端'));
      gated.block = Completer<void>(); // 資料庫清完、刪照片檔時卡住
      await tap(tester, find.text('刪除並登出'));
      for (var i = 0; i < 100 && await babies(tester, services) > 0; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(await babies(tester, services), 0, reason: '資料庫已經清完');
      await settle(tester);
      expect(find.text('從雲端取回'), findsNothing, reason: '同步還握著,這時取回會什麼都拿不到');
      expect(find.text('正在登出並刪除手機上的資料…'), findsOneWidget);
      expect(services.signingOut.value, isTrue);

      gated.block!.complete();
      gated.block = null;
      await waitFor(tester, find.text('已登出，這支手機上的資料已刪除'));
      await waitFor(tester, find.text('從雲端取回'));
      expect(services.signingOut.value, isFalse);
    });
  });

  testWidgets('確認框開著的時候登入過期了：改成只登出、不刪，說明原因', (tester) async {
    await run(tester, (services) async {
      await pick(tester, '登出');
      await waitFor(tester, find.text('紀錄沒有同步到雲端'));
      await tester.runAsync(services.auth.invalidateBackendToken);
      expect(services.auth.state, AuthState.sessionExpired);
      await tap(tester, find.text('刪除並登出'));
      await waitFor(tester, find.text('登入已過期，這次登出不會刪除手機上的資料；要刪除，請先重新登入再登出。'));
      expect(services.auth.state, AuthState.signedOut);
      expect(await babies(tester, services), 1);
      expect(await tester.runAsync(() => services.store.getSetting(Keys.dataOwner)), 'u1');
    });
  });

  testWidgets('登出所有裝置：撤銷之後剛好在同步，等它做完再登出，不會留下「已撤銷卻還登入著」', (tester) async {
    late Services current;
    answer = () {
      // 撤銷的這段時間,同步開始跑了一輪;過一下才結束。
      current.sync.debugSetState(SyncState.syncing);
      Future<void>.delayed(const Duration(milliseconds: 600), () => current.sync.debugSetState(SyncState.ok));
      return http.Response(jsonEncode({'status': 'ok'}), 200, headers: {'content-type': 'application/json'});
    };
    await run(tester, (services) async {
      current = services;
      await pick(tester, '登出所有裝置');
      await tap(tester, find.widgetWithText(FilledButton, '登出所有裝置'));
      await waitFor(tester, find.text('紀錄沒有同步到雲端'));
      await tap(tester, find.text('刪除並登出'));
      await waitFor(tester, find.text('已登出所有裝置，這支手機上的資料已刪除'));
      expect(services.auth.state, AuthState.signedOut);
    });
  });

  testWidgets('確認框開著的時候被要求強制更新：只登出、不刪，說要先更新（不是登入過期）', (tester) async {
    await run(tester, (services) async {
      await pick(tester, '登出');
      await waitFor(tester, find.text('紀錄沒有同步到雲端'));
      // 不放進 runAsync:App 自己的資料庫工作在假時間裡排隊,兩邊會互等。
      var flagged = false;
      unawaited(() async {
        await services.store.setSetting(CheckKeys.forceMin, '99.0.0');
        await services.store.setSetting(CheckKeys.forceAt, '${TimeRules.now().millisecondsSinceEpoch}');
        flagged = true;
      }());
      for (var i = 0; i < 100 && !flagged; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(flagged, isTrue);
      await tap(tester, find.text('刪除並登出'));
      await waitFor(tester, find.text('需要先更新 App，這次登出不會刪除手機上的資料。'));
      expect(find.textContaining('登入已過期'), findsNothing);
      expect(services.auth.state, AuthState.signedOut);
      expect(await babies(tester, services), 1);
    });
  });

  testWidgets('登出所有裝置：撤銷的這段時間也算在登出（不能開始匯入、匯出）；撤銷失敗就放開', (tester) async {
    late Services current;
    final during = <bool>[];
    answer = () {
      during.add(current.signingOut.value);
      return http.Response.bytes(utf8.encode(jsonEncode({'code': 'not_ready', 'error': '暫時無法處理，請稍後再試'})), 503);
    };
    await run(tester, (services) async {
      current = services;
      await pick(tester, '登出所有裝置');
      await tap(tester, find.widgetWithText(FilledButton, '登出所有裝置'));
      await waitFor(tester, find.textContaining('沒有登出'));
      expect(during, [true], reason: '撤銷送出去的時候已經擋住了');
      expect(services.signingOut.value, isFalse, reason: '撤銷失敗就放開');
    });
  });

  testWidgets('登入已過期時按登出：只登出、不刪，資料的主人不變', (tester) async {
    await run(tester, expired: true, (services) async {
      await pick(tester, '登出', tooltip: '登入已過期，請重新登入');
      expect(find.text('登入已過期，這次登出不會刪除手機上的資料；要刪除，請先重新登入再登出。'), findsOneWidget);
      await tap(tester, find.widgetWithText(FilledButton, '登出'));
      await waitFor(tester, find.text('已登出，手機上的資料保留著'));
      expect(services.auth.state, AuthState.signedOut);
      expect(await babies(tester, services), 1);
      expect(await tester.runAsync(() => services.store.getSetting(Keys.dataOwner)), 'u1');
      expect(await tester.runAsync(() => services.store.getSetting(SyncKeys.account)), isNull);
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
  ) async => const ClientAuthorizationTokenData(accessToken: 'drive');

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

/// 刪照片暫存(用到暫存資料夾)的時候可以卡住。
class _GatedPaths extends TempPaths {
  _GatedPaths(super.root);

  Completer<void>? block;

  @override
  Future<String?> getTemporaryPath() async {
    await block?.future;
    return super.getTemporaryPath();
  }
}
