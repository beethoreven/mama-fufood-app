import 'package:flutter/foundation.dart';

import '../core/constants.dart';
import '../core/log.dart';
import '../core/time.dart';
import '../data/catalog_source.dart';
import '../data/store.dart';
import '../domain/catalog.dart';
import 'api_client.dart';
import 'auth_service.dart';

abstract final class CheckKeys {
  static const lastOkDay = 'check_last_ok_day';
  static const lastAt = 'check_last_at';
  static const failDay = 'check_fail_day';
  static const failCount = 'check_fail_count';
  static const failAt = 'check_fail_at';
  static const checksLeft = 'check_left';

  /// [checksLeft] 是哪一天(台北時間)的:隔天就不算數。
  static const checksLeftDay = 'check_left_day';
  static const forceMin = 'force_min_version';
  static const forceReason = 'force_reason';
  static const forceUrl = 'force_url';
  /// 伺服器最後一次確認「要強制更新」的時間(毫秒),見 DailyCheckService.blocks。
  static const forceAt = 'force_confirmed_at';
  static const notice = 'dataset_notice';

  /// 伺服器說的最新 App 版本(伺服器不知道時留著上次的)。
  static const latestVersion = 'latest_version';

  /// 開 App 時已經提醒過的新版本:每個版本只提醒一次。
  static const latestNotified = 'latest_notified';

  /// 全部:屬於這支手機、不屬於帳號(主動登出清資料時留著;清掉強制更新的旗標會解除強制更新)。
  static const all = {
    lastOkDay, lastAt, failDay, failCount, failAt, checksLeft, checksLeftDay,
    forceMin, forceReason, forceUrl, forceAt, notice, latestVersion, latestNotified,
  };
}

/// 強制更新畫面的「前往更新」能打開的網址。更新網址是後端給的;後端被入侵時,不能讓它把所有人
/// 帶去別人的下載頁,所以只打開 App 自己的 GitHub Release 或網站,其他網址(或沒給)一律改開網站。
abstract final class UpdateLinks {
  /// 網站,首頁有「下載最新版」。mama-fufood.github.io 根網域本身沒有網頁,網址要帶 repo 的路徑。
  static const website = 'https://mama-fufood.github.io/mama-fufood-web/';

  static bool allowed(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.scheme != 'https' || uri.hasPort || uri.userInfo.isNotEmpty) return false;
    if (uri.pathSegments.any((s) => s == '.' || s == '..')) return false;
    final host = uri.host.toLowerCase();
    final path = uri.path.toLowerCase();
    bool under(String prefix) => path == prefix || path.startsWith('$prefix/');
    if (host == 'mama-fufood.github.io') return under('/mama-fufood-web');
    // 只收 Release 的頁面與檔案:同一個 repo 的 issue 頁誰都能留言、附檔。
    if (host == 'github.com') return under('/beethoreven/mama-fufood-app/releases');
    return false;
  }

  /// 「前往更新」實際打開的網址。
  static String target(String url) => allowed(url) ? url.trim() : website;
}

/// 一次檢查的結果,給 [DailyCheckService.maybeRun] 決定要不要馬上再問一次。
enum _Outcome { ok, latestUnknown, notReady, failed, busy }

class ForceUpdate {
  const ForceUpdate({required this.minVersion, required this.reason, required this.url});

  final String minVersion;
  final String reason;
  final String url;
}

/// 每日檢查:登入後,開 App 時每天自動檢查一次公用資料的版本、最新的 App 版本與
/// 最低可用 App 版本;失敗至少間隔 2 小時、一天最多重試 5 次;App 設定也可以手動檢查
/// (和自動檢查共用伺服器的每日 10 次)。「一天」以台北時間計。
class DailyCheckService extends ChangeNotifier {
  DailyCheckService(
      {required this.store,
      required this.auth,
      required this.api,
      required this.appVersion,
      this.coldStartWait = const Duration(seconds: 15)});

  final Store store;
  final AuthService auth;
  final ApiClient api;
  final String Function() appVersion;

  /// [maybeRun] 遇到剛醒來的伺服器時,等這麼久再問一次。後端閒置會休眠(Render):叫醒它的那個請求
  /// 可能等不到回應,或公用資料還沒載入(503,不扣次數)、最新版本還沒查到(在背景查,不等)。
  /// 稍等一下就都有了;等到兩小時後再試,伺服器又睡了。
  final Duration coldStartWait;

  bool _running = false;
  Future<void>? _maybeRunning;

  /// 被強制更新擋住時,App 自己發起的檢查至少間隔這麼久(「前往更新」會切到瀏覽器再回來,
  /// 每次回來都是一次)……
  static const forcedCheckGap = Duration(hours: 2);

  /// ……而且留下當天最後幾次給「重新檢查」按鈕:伺服器一天只給 10 次,按鈕也算在內。
  static const checksKeptForButton = 2;

  static int compareVersions(String a, String b) {
    List<int> parts(String v) => v.split('.').map((x) => int.tryParse(x) ?? 0).toList();
    final x = parts(a), y = parts(b);
    for (var i = 0; i < 3; i++) {
      final d = (i < x.length ? x[i] : 0) - (i < y.length ? y[i] : 0);
      if (d != 0) return d;
    }
    return 0;
  }

  /// 現在要不要被強制更新擋住:目前的版本比後台設定的最低可用版本舊,而且伺服器最近
  /// [Timing.forceUpdateExpiry] 內還確認過。這段時間都沒有再確認(例如後端關掉、一直連不上)就不再擋;
  /// 之後檢查成功、伺服器還是說要更新,就會再擋。
  /// 沒有確認時間的旗標(加上這個期限之前存的)照樣擋,確認時間從下一次 [maybeRun] 起算。
  static bool blocks({required String appVersion, required String? minVersion, required String? confirmedAt}) {
    if (minVersion == null || compareVersions(appVersion, minVersion) >= 0) return false;
    final at = int.tryParse(confirmedAt ?? '');
    if (at == null) return true;
    return TimeRules.now().millisecondsSinceEpoch - at < Timing.forceUpdateExpiry.inMilliseconds;
  }

  /// 要擋就回傳強制更新的內容(畫面寫明原因),不用擋是 null。
  Future<ForceUpdate?> forceUpdate() async {
    final min = await store.getSetting(CheckKeys.forceMin);
    final at = await store.getSetting(CheckKeys.forceAt);
    if (min == null || !blocks(appVersion: appVersion(), minVersion: min, confirmedAt: at)) return null;
    return ForceUpdate(
      minVersion: min,
      reason: await store.getSetting(CheckKeys.forceReason) ?? '',
      url: await store.getSetting(CheckKeys.forceUrl) ?? '',
    );
  }

  /// 比現在新的 App 版本;沒有是 null。被強制更新擋住時也是 null(那個畫面已經叫人更新了)。
  Future<String?> newVersion() async {
    final latest = await store.getSetting(CheckKeys.latestVersion);
    if (latest == null || compareVersions(appVersion(), latest) >= 0 || await forceUpdate() != null) return null;
    return latest;
  }

  /// 開 App 時還沒提醒過的新版本;取走就算提醒過。
  Future<String?> takeNewVersion() async {
    final newer = await newVersion();
    if (newer == null || newer == await store.getSetting(CheckKeys.latestNotified)) return null;
    await store.setSetting(CheckKeys.latestNotified, newer);
    return newer;
  }

  /// 開 App 或回到前景時呼叫。同時只跑一份:檢查還在等伺服器時回到 App,就等同一份,不另開一份。
  Future<void> maybeRun() {
    final running = _maybeRunning;
    if (running != null) return running;
    final run = _maybeRun();
    _maybeRunning = run;
    run.whenComplete(() {
      if (identical(_maybeRunning, run)) _maybeRunning = null;
    }).ignore();
    return run;
  }

  Future<void> _maybeRun() async {
    // 加上期限之前存的旗標沒有確認時間:從現在起算(沒登入也要算,不然永遠不會過期)。
    final min = await store.getSetting(CheckKeys.forceMin);
    if (min != null && await store.getSetting(CheckKeys.forceAt) == null) {
      await store.setSetting(CheckKeys.forceAt, '${TimeRules.now().millisecondsSinceEpoch}');
    } else if (min != null && compareVersions(appVersion(), min) < 0 && await forceUpdate() == null) {
      AppLog.info('force_update.expired');
    }
    // 登入已過期時不自動檢查(一定失敗,還會用掉重試次數);重新登入之後就會恢復。
    if (!api.configured || auth.state != AuthState.signedIn) return;
    final today = '${TimeRules.taipeiToday()}';
    // 正在被強制更新擋住時,開 App 與回到 App 都重新檢查(不受「一天一次」限制):後台可能已經調低門檻,
    // 不能讓使用者被擋到隔天。但要隔開,也不能用掉當天最後幾次。
    if (await forceUpdate() != null) {
      final at = int.tryParse(await store.getSetting(CheckKeys.lastAt) ?? '');
      // 取絕對值:手機時間被往回調時,不能因此很久都不檢查。
      if (at != null && (DateTime.now().millisecondsSinceEpoch - at).abs() < forcedCheckGap.inMilliseconds) return;
      final left = await checksLeftToday();
      if (left != null && left <= checksKeptForButton) return;
    } else if (await store.getSetting(CheckKeys.lastOkDay) == today) {
      return;
    }
    if (await store.getSetting(CheckKeys.failDay) == today) {
      final count = int.tryParse(await store.getSetting(CheckKeys.failCount) ?? '') ?? 0;
      final at = int.tryParse(await store.getSetting(CheckKeys.failAt) ?? '') ?? 0;
      if (count >= Timing.dailyCheckRetriesPerDay) return;
      if (DateTime.now().millisecondsSinceEpoch - at < Timing.dailyCheckRetryGap.inMilliseconds) return;
    }
    try {
      var (_, outcome) = await _check();
      // 剛醒來的伺服器:稍等就再問一次,不等兩小時。「還沒準備好」不扣當天的次數;
      // 「不知道最新版」會多用一次,只多問一次。
      for (var i = 0; i < 2 && outcome == _Outcome.notReady; i++) {
        await Future<void>.delayed(coldStartWait);
        (_, outcome) = await _check();
      }
      if (outcome == _Outcome.latestUnknown) {
        await Future<void>.delayed(coldStartWait);
        (_, outcome) = await _check();
      }
      // 還是沒準備好:當天的重試算一次,不是每問一次算一次。
      if (outcome == _Outcome.notReady) await _noteFailure(today);
    } catch (_) {
      // 已經記下失敗;下次開 App 再試。
    }
  }

  /// 今天還剩幾次檢查(伺服器上次說的);不知道是 null。
  Future<int?> checksLeftToday() async {
    if (await store.getSetting(CheckKeys.checksLeftDay) != '${TimeRules.taipeiToday()}') return null;
    return int.tryParse(await store.getSetting(CheckKeys.checksLeft) ?? '');
  }

  /// 執行一次檢查。手動檢查也走這裡。回傳給使用者看的結果。
  ///
  /// 自動檢查正在等伺服器時(例如剛登入),等它跑完再查,不回「正在檢查中」。
  Future<String> run() async {
    final auto = _maybeRunning;
    if (auto != null) await auto.catchError((Object _) {});
    return (await _check()).$1;
  }

  /// 一次檢查:給使用者看的結果,以及結果是哪一種。
  Future<(String, _Outcome)> _check() async {
    if (_running) return ('正在檢查中', _Outcome.busy);
    _running = true;
    final source = CatalogSource(store);
    final today = '${TimeRules.taipeiToday()}';
    // 送出時登入的是哪個帳號:等伺服器的這段時間可能換了帳號,帶回來的新通行證就不是現在這個帳號的。
    final asking = auth.user?.sub;
    try {
      final datasets = <String, Map<String, Object?>>{};
      for (final name in supportedDatasetFormats.keys) {
        final current = await source.current(name);
        datasets[name] = {'version': current.version, 'formats': supportedDatasetFormats[name]};
      }
      final res = await api.check(appVersion: appVersion(), datasets: datasets);
      var updated = 0;
      var rejected = 0;
      final results = (res['datasets'] as Map? ?? const {}).cast<String, Object?>();
      String? notice;
      for (final e in results.entries) {
        final info = (e.value as Map).cast<String, Object?>();
        if (info['status'] == 'updated' && info['content'] is Map) {
          final version = info['version'], format = info['format_version'];
          final DatasetApply result;
          if (version is String && format is int) {
            result = await source.apply(DatasetEnvelope(
                name: e.key,
                version: version,
                formatVersion: format,
                content: (info['content'] as Map).cast<String, dynamic>()));
          } else {
            AppLog.warn('catalog.rejected', {'dataset': e.key, 'problem': 'envelope', 'n': 1});
            result = DatasetApply.rejected;
          }
          if (result == DatasetApply.applied) updated++;
          if (result == DatasetApply.rejected) rejected++;
        } else if (info['status'] == 'app_update_required') {
          notice = res['notice'] as String? ?? 'App 有重大更新，更新後才能抓新的清單。';
        }
      }
      await store.setSetting(CheckKeys.notice, notice);
      if (res['force_update'] == true) {
        await store.setSetting(CheckKeys.forceMin, res['min_app_version'] as String?);
        await store.setSetting(CheckKeys.forceReason, res['force_reason'] as String? ?? '');
        await store.setSetting(CheckKeys.forceUrl, res['update_url'] as String? ?? '');
        await store.setSetting(CheckKeys.forceAt, '${TimeRules.now().millisecondsSinceEpoch}');
      } else {
        await store.setSetting(CheckKeys.forceMin, null);
        await store.setSetting(CheckKeys.forceAt, null);
      }
      final latest = res['latest_version'];
      // 伺服器不知道(連不上 GitHub、剛重新啟動):留著上次知道的。
      final latestKnown = latest is String && RegExp(r'^\d+\.\d+\.\d+$').hasMatch(latest);
      if (latestKnown) await store.setSetting(CheckKeys.latestVersion, latest);
      await store.setSetting(CheckKeys.lastOkDay, today);
      await store.setSetting(CheckKeys.lastAt, '${DateTime.now().millisecondsSinceEpoch}');
      final left = res['checks_left'];
      await store.setSetting(CheckKeys.checksLeft, left is int ? '$left' : null);
      await store.setSetting(CheckKeys.checksLeftDay, left is int ? today : null);
      // 伺服器的時間:照片對帳判斷「存了多久」時,不能只靠這支手機的時鐘(見 Store.noteServerTime)。
      // 沒有送(舊的後端)就沿用上次的;記不下來也不算檢查失敗。
      final serverTime = res['server_time'];
      final server = serverTime is String ? DateTime.tryParse(serverTime) : null;
      if (server != null) {
        try {
          await store.noteServerTime(server);
        } catch (e) {
          AppLog.warn('check.server_time_not_kept', {'type': e.runtimeType.toString()});
        }
      }
      // 後端順便換了一張新的通行證(舊的發出一段時間了)。存不下來也不算檢查失敗:舊的還能用好幾週。
      final renewed = res['session_token'];
      final renewedExp = res['session_expires_at'];
      if (renewed is String && renewedExp is int) {
        try {
          await auth.renewBackendToken(renewed, renewedExp, forSub: asking);
        } catch (e) {
          AppLog.warn('check.pass_not_kept', {'type': e.runtimeType.toString()});
        }
      }
      AppLog.info('check.ok', {'updated': updated, 'rejected': rejected, 'force': res['force_update'] == true});
      notifyListeners();
      final data = notice ??
          // 不合規則的內容沒有存。這次檢查還是算成功:同一天再試,拿到的也是同一份。
          (rejected > 0
              ? '收到的公用資料有問題，先繼續用手機上的清單'
              : updated > 0
                  ? '已更新公用資料'
                  : '公用資料已是最新');
      final outcome = latestKnown ? _Outcome.ok : _Outcome.latestUnknown;
      final newer = await newVersion();
      if (newer != null) return ('有新版本 $newer 可以下載。$data', outcome);
      // 這次伺服器沒說最新版是哪一版:不能說已是最新(上次知道的可能已經舊了)。
      if (!latestKnown) return ('暫時無法確認有沒有新版本。$data', outcome);
      return (compareVersions(appVersion(), latest) >= 0 ? 'App 已是最新版，$data' : data, outcome);
    } on ApiError catch (e) {
      AppLog.warn('check.failed', {'status': e.status, 'code': e.code});
      if (e.isDailyLimit) {
        // 今天的額度用完了:今天不再自動重試。
        await store.setSetting(CheckKeys.checksLeft, '0');
        await store.setSetting(CheckKeys.checksLeftDay, today);
        await store.setSetting(CheckKeys.failDay, today);
        await store.setSetting(CheckKeys.failCount, '${Timing.dailyCheckRetriesPerDay}');
        notifyListeners();
        return ('今天的檢查次數已經用完，明天會自動恢復', _Outcome.failed);
      }
      if (e.isNotReady) {
        // 不扣當天的次數;maybeRun 稍等再問,再失敗才算一次。
        return ('暫時無法檢查，請稍後再試', _Outcome.notReady);
      }
      if (e.isNetwork && e.code == 'network') {
        // 完全沒有回應也一樣:還在啟動的伺服器可能超過請求的時間上限。
        return (e.message, _Outcome.notReady);
      }
      await _noteFailure(today);
      return (e.message, _Outcome.failed);
    } on NotSignedIn {
      return (
        auth.signedIn ? '登入已過期，請重新登入 Google 帳號，才能更新公用資料' : '請先用 Google 帳號登入，才能更新公用資料',
        _Outcome.failed
      );
    } catch (e, st) {
      AppLog.error('check.error', e, st);
      await _noteFailure(today);
      return ('檢查失敗，請稍後再試', _Outcome.failed);
    } finally {
      _running = false;
    }
  }

  Future<void> _noteFailure(String today) async {
    final sameDay = await store.getSetting(CheckKeys.failDay) == today;
    final count = sameDay ? (int.tryParse(await store.getSetting(CheckKeys.failCount) ?? '') ?? 0) : 0;
    await store.setSetting(CheckKeys.failDay, today);
    await store.setSetting(CheckKeys.failCount, '${count + 1}');
    await store.setSetting(CheckKeys.failAt, '${DateTime.now().millisecondsSinceEpoch}');
  }
}
