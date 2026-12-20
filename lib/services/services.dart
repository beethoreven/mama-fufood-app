import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;

import '../core/log.dart';
import '../data/database.dart';
import '../data/store.dart';
import 'api_client.dart';
import 'cache_leftovers.dart';
import 'auth_service.dart';
import 'daily_check.dart';
import 'diagnostics.dart';
import 'drive_store.dart';
import 'export_service.dart';
import 'feedback_service.dart';
import 'housekeeping.dart';
import 'import_service.dart';
import 'photo_service.dart';
import 'platform.dart';
import 'sync_engine.dart';
import 'transfer_step.dart';

/// App 用到的服務,在 main() 建立一次。
class Services {
  Services._({
    required this.store,
    required this.auth,
    required this.api,
    required this.diagnostics,
    required this.package,
  });

  final Store store;
  final AuthService auth;
  final ApiClient api;
  final Diagnostics diagnostics;
  final PackageInfo package;
  late final DailyCheckService check;
  late final PhotoService photos;
  late final SyncEngine sync;
  late final ExportService exporter;
  late final ImportService importer;
  late final FeedbackService feedback;
  late final Housekeeping housekeeping;

  /// 匯出或匯入正在做什麼(同時只有一件;見 TransferStep)。
  final transfer = TransferStep();

  String get appVersion => package.version;

  String get buildNumber => package.buildNumber;

  static Future<Services> create() async {
    // AES-GCM 用 Android 內建的實作(cryptography_flutter 外掛會自動啟用,比純 Dart 快很多)。
    final store = Store(AppDb.open());
    final diagnostics = Diagnostics(store);
    await diagnostics.init();
    store.clockDir = diagnostics.noBackupDir;
    final auth = AuthService(StoreAuthStorage(store, passDir: diagnostics.noBackupDir));
    final services = Services._(
      store: store,
      auth: auth,
      api: ApiClient(auth),
      diagnostics: diagnostics,
      package: await PackageInfo.fromPlatform(),
    );
    services._wire();
    AppLog.info('app.start', {'version': services.appVersion, 'build': services.buildNumber});
    await services.prepare();
    return services;
  }

  /// 開 App 時、任何同步開始之前:上次主動登出的清除沒做完就接著做完;舊版升級上來、已經登入的,
  /// 記下資料的主人。
  Future<void> prepare() async {
    await auth.init();
    try {
      await finishClearing();
    } catch (e, st) {
      // 不讓 App 開不起來:同步維持握住、旗標留著(這段時間也不能登入),下次開 App 再試。
      AppLog.error('auth.clear_resume_failed', e, st);
      await holdCloud();
    }
    final user = auth.user;
    if (user != null && await store.getSetting(Keys.dataOwner) == null) {
      final synced = await store.getSetting(SyncKeys.account);
      await _setOwner(user.sub, user.email);
      AppLog.info('auth.owner_adopted', {'same_as_sync': synced == null || synced == user.sub});
    }
  }

  /// 畫面測試用(test/ui/):資料庫由測試給(放在記憶體),沒有登入、不連網。
  /// 通行證放在每個測試自己的資料夾([passDir],沒給就開一個新的):同一個測試檔共用一個不備份的資料夾,
  /// 放那裡的話上一個測試的通行證會留給下一個。
  @visibleForTesting
  factory Services.forTest(
      {required Store store,
      required Diagnostics diagnostics,
      required PackageInfo package,
      String? passDir,
      ApiClient Function(AuthService auth)? api,
      bool googleConfigured = false}) {
    final auth = AuthService(StoreAuthStorage(store, passDir: passDir ?? Directory.systemTemp.createTempSync('mff_pass_').path),
        googleConfigured: googleConfigured);
    return Services._(store: store, auth: auth, api: api?.call(auth) ?? ApiClient(auth), diagnostics: diagnostics, package: package)
      .._wire();
  }

  void _wire() {
    auth.exchange = api.configured
        ? (idToken) async {
            try {
              return await api.createSession(idToken);
            } on ApiError catch (e) {
              if (e.status == 401) throw SessionRefused(e.code);
              rethrow;
            }
          }
        : null;
    // 登出時,這個帳號還沒送出的意見回饋一起丟掉:後端用通行證的 Email 當寄件人,不能留給下一個帳號送。
    auth.onSignedOut = () => FeedbackService.dropQueue(diagnostics.noBackupDir);
    auth.onAccountChosen = _accountChosen;
    auth.checkAccount = _checkAccount;
    check = DailyCheckService(store: store, auth: auth, api: api, appVersion: () => appVersion);
    photos = PhotoService(
      store,
      cloud: _backgroundCloud,
      cloudEnabled: () async => await store.getSetting(Keys.syncPhotos) == '1',
      recordsSynced: () async => await store.getSetting(Keys.syncRecords) == '1',
      rightAccount: () async {
        final account = await store.getSetting(SyncKeys.account);
        return account == null || account == auth.user?.sub;
      },
      everyRecordHere: (c) => sync.hasEveryRecord(c),
      account: () => auth.user?.sub,
    );
    housekeeping = Housekeeping(photos: photos, diagnostics: diagnostics);
    sync = SyncEngine(
      store: store,
      cloud: _backgroundCloud,
      enabled: () async => await store.getSetting(Keys.syncRecords) == '1',
      signedInAs: () => auth.user?.sub,
    );
    sync.onSynced = photos.processCloud;
    exporter = ExportService(store: store, photos: photos, appVersion: () => appVersion);
    importer = ImportService(
      store: store,
      photos: photos,
      api: api,
      appVersion: () => appVersion,
      freeBytes: () async {
        final mb = (await PlatformInfo.state())['storage_free_mb'];
        return mb is int ? mb * 1024 * 1024 : null;
      },
    );
    feedback = FeedbackService(
      store: store,
      api: api,
      auth: auth,
      diagnostics: diagnostics,
      appVersion: () => appVersion,
      buildNumber: () => buildNumber,
    );
  }

  bool _accountSwitched = false;

  /// 資料的主人:記下的,沒有的話是同步綁定的帳號;都沒有是 null(第一個登入的帳號接手)。
  Future<String?> dataOwner() async => await store.getSetting(Keys.dataOwner) ?? await store.getSetting(SyncKeys.account);

  Future<void> _setOwner(String sub, String email) => store.db.transaction(() async {
        await store.setSetting(Keys.dataOwner, sub);
        await store.setSetting(Keys.dataOwnerEmail, email);
      });

  /// 按登入選了 [chosen]、還沒記住之前([AuthService.checkAccount]):不是資料的主人就不讓登入。
  /// 不然這支手機上的紀錄會變成另一個帳號的,還會被傳到那個帳號的雲端硬碟。要換帳號,先用原本的帳號
  /// 登入再登出(登出時清掉手機上的資料)。
  Future<void> _checkAccount(SignedInUser chosen) async {
    // 正在登出、清除(或上次沒清完):清除會刪掉帳號與主人,這時登入的帳號會變成記憶體裡有、手機上沒有。
    if (signingOut.value || await store.getSetting(Keys.clearing) != null) throw const SignInBlocked();
    final owner = await dataOwner();
    if (owner == null || owner == chosen.sub) return;
    final known = auth.user;
    final email = await store.getSetting(Keys.dataOwnerEmail) ?? (known?.sub == owner ? known!.email : null);
    throw AccountNotOwner(email);
  }

  /// 按登入選了帳號、記住之後([AuthService.onAccountChosen]):還沒有主人就由這個帳號接手。
  ///
  /// 和上次同步的帳號不同時關掉兩個雲端開關:主人以外的帳號已經被 [_checkAccount] 擋下,只剩舊版升級上來、
  /// 主人和同步綁定的帳號不一樣的手機會走到;照樣不能往這個帳號的雲端硬碟同步。
  Future<void> _accountChosen() async {
    final user = auth.user;
    if (user == null) return;
    final owner = await store.getSetting(Keys.dataOwner);
    if (owner == null || owner == user.sub) await _setOwner(user.sub, user.email);
    final synced = await store.getSetting(SyncKeys.account);
    if (synced == null || synced == user.sub) return;
    await store.setSetting(Keys.photosFolderTrashed, null);
    final on = await store.getSetting(Keys.syncRecords) == '1' || await store.getSetting(Keys.syncPhotos) == '1';
    if (!on) return;
    await store.setSetting(Keys.syncRecords, '0');
    await store.setSetting(Keys.syncPhotos, '0');
    _accountSwitched = true;
    AppLog.info('auth.account_switched');
  }

  /// 剛才登入時是不是因為換了帳號而關掉了同步(取走就清掉,畫面只說明一次)。
  bool takeAccountSwitched() {
    final was = _accountSwitched;
    _accountSwitched = false;
    return was;
  }

  // ── 主動登出:先登出、讓同步停住,再只清手機上的資料 ─────────────────────

  /// 正在做、不能登出的事:匯出或匯入、同步、關掉照片開關(把照片下載回來)。
  /// 正在主動登出(從確認資料到清完):這段時間匯入、匯出、登入、再一次登出、從雲端取回都不行。
  final signingOut = ValueNotifier<bool>(false);

  /// 正在做、不能開始登出的事:匯出或匯入、同步、正在把照片下載回來(關照片開關)、已經在登出。
  /// 照片開關「關到一半斷網」記下的時間不算:那不是正在做的事,算進去會讓人一整天登不出。
  ///
  /// 不是非同步:檢查完、到設定 [signingOut] 之間不能有 await,不然兩次登出可能都通過檢查。
  bool busyForSignOut() =>
      signingOut.value ||
      transfer.step.value != null ||
      sync.state == SyncState.syncing ||
      photos.bringingBack.value;

  /// 等正在做的事做完(登出所有裝置:後端已經撤銷了,這支手機一定要登出)。
  Future<void> waitUntilIdle() async {
    while (transfer.step.value != null || sync.state == SyncState.syncing || photos.bringingBack.value) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  /// 登出前(紀錄同步開著):同步一次,再馬上和雲端對帳照片(不只看手機上的正本:雲端那一份可能被刪了、
  /// 丟進垃圾桶了,手機上只剩暫存)。對帳發現雲端沒有的會改回手機的正本,算進「只在手機上」。
  Future<void> syncBeforeSignOut() async {
    try {
      await auth.driveAccessToken(interactive: true);
    } catch (_) {
      // 拿不到權限:同步不會成功,會算成「不能確定都在雲端」。
    }
    await sync.syncNow(reason: 'sign_out');
    await photos.compareNow();
  }

  /// 握住同步與照片:正在跑的一輪做完,之後不再開始(回到前景、重試計時器都一樣),直到 [releaseCloud]。
  ///
  /// 兩個都先握住、再一起等:各自的 hold() 在第一個 await 之前就設好「握住」,所以呼叫的那一刻兩邊都不會
  /// 再開始新的一輪;不能等同步做完才握住照片(那段時間照片還能開始一輪)。
  Future<void> holdCloud() async {
    final syncHeld = sync.hold(), photosHeld = photos.hold();
    await syncHeld;
    await photosHeld;
  }

  void releaseCloud() {
    sync.release();
    photos.release();
  }

  /// 只在這支手機上、雲端還沒有的東西。要在 [holdCloud] 之後算,不然算完又變。
  ///
  /// - [records]:還沒送出的紀錄修改;[babies]:還沒送出的寶寶清單修改。
  /// - [photos]:有紀錄在用、手機上還留著正本的照片(上傳並核對過 MD5 才放掉正本;照片開關沒開時每一張都是)。
  /// - [unsure]:不能確定雲端有全部:最後一次同步沒有成功、照片資料夾在雲端硬碟的垃圾桶裡、
  ///   最近一次照片對帳沒有做完。
  Future<({int records, int babies, int photos, bool unsure})> onlyHere() async {
    final db = store.db;
    final records = (await (db.select(db.records)..where((r) => r.dirty.equals(true))).get()).length;
    final babies = (await (db.select(db.babies)..where((b) => b.dirty.equals(true))).get()).length;
    // 照片:登出前那一次對帳要確實做完(出錯、紀錄沒到齊、被略過都不算),不然手機上只剩暫存、雲端那份
    // 已經不見的照片會被當成在雲端。
    final unsure = sync.state != SyncState.ok ||
        await store.getSetting(Keys.photosFolderTrashed) != null ||
        !photos.compareDone;
    return (records: records, babies: babies, photos: await photos.ownInUse(), unsure: unsure);
  }

  /// 主動登出並清掉手機上這個帳號的資料。呼叫的人先 [holdCloud]、跟使用者確認過。
  ///
  /// ★ 順序不能改:先登出(帳號、通行證、同步開關與綁定的帳號),同步與照片停住,才清。清的時候同步
  ///   還能跑的話,手機上清空的紀錄會被當成刪除傳上去,對帳也會把雲端的照片當成沒人用丟進垃圾桶。
  /// ★ 只清手機:直接刪資料表與檔案,不走平常的刪除(那會留下刪除標記、待刪的雲端照片),不碰雲端。
  Future<void> signOutAndClear() async {
    await store.setSetting(Keys.clearing, '1');
    AppLog.info('auth.clearing_started');
    await _signOutForClearing();
    await _clearLocal();
  }

  /// 清除沒做完(上次中途被關掉,或清除失敗):在「還在清除」的畫面按重試。失敗就丟例外,畫面照樣擋住。
  Future<void> retryClearing() => finishClearing();

  /// 上次的清除沒做完(中途被關掉):先確定已經登出、同步已經關掉,再接著清。
  Future<void> finishClearing() async {
    if (await store.getSetting(Keys.clearing) == null) return;
    AppLog.warn('auth.clearing_resumed');
    await _signOutForClearing();
    await _clearLocal();
  }

  /// 先關開關、握住同步與照片,再登出:登出之後就不會有任何一輪再開始,而且在登出之前就停住。
  Future<void> _signOutForClearing() async {
    await store.db.transaction(() async {
      await store.setSetting(Keys.syncRecords, '0');
      await store.setSetting(Keys.syncPhotos, '0');
      await store.setSetting(SyncKeys.account, null);
    });
    await holdCloud();
    await auth.signOut();
  }

  /// 清除時留下的設定:跟帳號無關、屬於這支手機的(外觀、捲動選單、看過的資料運用原則、每日檢查與
  /// 強制更新、當機提示、意見回饋的每日次數)。其他全部清掉(列在這裡以外的,預設當成帳號的)。
  static final _deviceSettings = {
    Keys.theme,
    Keys.weekStart,
    Keys.policyAck,
    Keys.pickerApplyMs,
    Keys.pickerIdleMs,
    Keys.clearing,
    ...CheckKeys.all,
    ...Diagnostics.settingKeys,
    ...FeedbackService.settingKeys,
  };

  Future<void> _clearLocal() async {
    final db = store.db;
    // 資料庫一次清完(一個交易)。公用資料(食材清單、單位)不是帳號的,留著。
    await db.transaction(() async {
      await db.delete(db.records).go();
      await db.delete(db.babies).go();
      await db.delete(db.photos).go();
      await (db.delete(db.settings)..where((s) => s.key.isNotIn(_deviceSettings))).go();
    });
    // 檔案:照片(正本與暫存)、選照片與匯出匯入留下的暫存、伺服器時鐘、待送的意見回饋、使用記錄與當機的內容
    // (意見回饋會附上,不能帶給下一個帳號;通行證在登出時已經刪了)。刪不掉的只記下來,不擋開 App:資料庫已經清空,沒有紀錄在用的照片檔之後的清理也會刪掉。
    for (final (what, step) in [
      ('photos', photos.deleteAllFiles),
      ('cache', const CacheLeftovers().sweep),
      ('clock', store.forgetServerTime),
      ('feedback', () => FeedbackService.dropQueue(diagnostics.noBackupDir)),
      ('crash', diagnostics.clearCrashText),
      ('logs', AppLog.clearAll),
    ]) {
      try {
        await step();
      } catch (e) {
        AppLog.warn('auth.clear_file_failed', {'what': what, 'type': e.runtimeType.toString()});
      }
    }
    await store.setSetting(Keys.clearing, null);
    releaseCloud();
    AppLog.info('auth.cleared');
  }

  /// 使用者按了按鈕的操作用這個:沒有雲端硬碟權限時會跳出 Google 的授權畫面。
  CloudStore interactiveCloud() => debugCloud?.call() ?? GoogleDriveStore(auth, interactive: true);

  /// 畫面測試用:按鈕的操作改用這個雲端(假的雲端硬碟)。
  @visibleForTesting
  CloudStore Function()? debugCloud;

  /// 測試用:沒登入也給同步與照片 [debugCloud](證明是握住擋下的,不是靠登出)。
  @visibleForTesting
  bool debugCloudEvenSignedOut = false;

  /// 同步與照片用的雲端:沒登入是 null。
  CloudStore? _backgroundCloud() {
    if (auth.signedIn) return debugCloud?.call() ?? GoogleDriveStore(auth, interactive: false);
    return debugCloudEvenSignedOut ? debugCloud?.call() : null;
  }

  /// 開 App、回到前景時:同步、照片上傳、每日檢查、重送意見回饋。都不擋畫面。
  ///
  /// 同步與照片不等每日檢查:檢查可能要等剛醒來的伺服器(DailyCheckService.coldStartWait)。
  /// 意見回饋在檢查之後才重送:檢查可能換了一張新的通行證。
  Future<void> onForeground() async {
    sync.onForeground();
    photos.processCloud();
    try {
      await check.maybeRun();
    } catch (_) {}
    try {
      await feedback.retryQueued();
    } catch (_) {}
  }
}

/// 登入狀態存在手機上,關掉 App 再打開還是登入狀態。
///
/// - 哪個帳號:Store 的設定表(files/db/,會跟著 Android 的備份),從備份還原的手機知道是哪個帳號,
///   只要按一次「登入」(顯示「登入已過期」)。
/// - App 的通行證與到期日:不備份的資料夾裡的一個檔案。★ 不要搬回資料庫:它是憑證,不能跟著雲端備份
///   或換機搬移到另一支手機。3.6.0 以前存在設定表,第一次讀的時候搬過來(先寫進檔案,再從設定表拿掉),
///   更新 App 不會被登出。
class StoreAuthStorage implements AuthStorage, AuthStorageAllAtOnce {
  StoreAuthStorage(this.store, {required this.passDir});

  final Store store;

  /// 不備份的資料夾(App 用 Diagnostics.noBackupDir)。
  final String passDir;
  Map<String, String>? _pass;

  static const _passKeys = {AuthService.tokenKey, AuthService.tokenExpiryKey};
  static const fileName = 'auth_pass.json';

  File get _file => File(p.join(passDir, fileName));

  @override
  Future<String?> read(String key) async {
    if (!_passKeys.contains(key)) return store.getSetting(key);
    try {
      return (await _load())[key];
    } catch (e) {
      // 讀不到:帳號照樣記得,最多是「登入已過期」。
      AppLog.warn('auth.pass_unreadable', {'type': e.runtimeType.toString()});
      return null;
    }
  }

  /// 通行證一次只寫一份:每次都重寫整個檔案,而 401 丟掉舊的與換上新的可能同時發生。
  Future<void> _writing = Future.value();

  @override
  Future<void> write(String key, String? value) => writeAll({key: value});

  /// 通行證與到期日一次寫進檔案;其他的寫進設定表。
  @override
  Future<void> writeAll(Map<String, String?> values) async {
    for (final e in values.entries) {
      if (!_passKeys.contains(e.key)) await store.setSetting(e.key, e.value);
    }
    final pass = {for (final e in values.entries) if (_passKeys.contains(e.key)) e.key: e.value};
    if (pass.isEmpty) return;
    final run = _writing.then((_) => _writePass(pass));
    _writing = run.catchError((Object _) {});
    return run;
  }

  Future<void> _writePass(Map<String, String?> values) async {
    final pass = {...await _load()};
    for (final e in values.entries) {
      final value = e.value;
      value == null ? pass.remove(e.key) : pass[e.key] = value;
    }
    await _save(pass);
    _pass = pass;
  }

  Future<Map<String, String>> _load() async {
    final known = _pass;
    if (known != null) return known;
    var pass = <String, String>{};
    final f = _file;
    if (await f.exists()) {
      try {
        final raw = jsonDecode(await f.readAsString()) as Map;
        pass = {for (final e in raw.entries) if (e.key is String && e.value is String) e.key as String: e.value as String};
      } catch (e) {
        // 壞掉的檔案等於沒有通行證:顯示「登入已過期」。
        AppLog.warn('auth.pass_file_broken', {'type': e.runtimeType.toString()});
      }
    }
    // 3.6.0 以前存在設定表(會跟著 Android 的備份):搬過來一次。只搬完整的一張,而且只在檔案裡還沒有時:
    // 檔案裡的比較新,只剩一半(搬到一半被關掉)的也沒有用。沒有手機在用 3.6.0 以前的版本之後可以拿掉。
    final legacy = {for (final k in _passKeys) k: await store.getSetting(k)};
    if (legacy.values.any((v) => v != null)) {
      if (!pass.containsKey(AuthService.tokenKey) && legacy.values.every((v) => v != null)) {
        pass = {for (final e in legacy.entries) e.key: e.value!};
        await _save(pass);
        AppLog.info('auth.pass_moved');
      }
      await store.db.transaction(() async {
        for (final k in _passKeys) {
          await store.setSetting(k, null);
        }
      });
    }
    return _pass = pass;
  }

  Future<void> _save(Map<String, String> pass) async {
    final f = _file;
    if (pass.isEmpty) {
      // 連寫到一半留下的一起刪:裡面也可能有通行證。
      for (final gone in [f, File('${f.path}.tmp')]) {
        if (await gone.exists()) await gone.delete();
      }
      return;
    }
    await f.parent.create(recursive: true);
    // 整份寫好才換上:寫到一半被關掉,不能只留半張通行證。
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(pass), flush: true);
    await tmp.rename(f.path);
  }
}
