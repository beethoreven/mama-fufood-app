import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;

import '../core/log.dart';
import '../data/database.dart';
import '../data/store.dart';
import 'api_client.dart';
import 'auth_service.dart';
import 'daily_check.dart';
import 'diagnostics.dart';
import 'drive_store.dart';
import 'export_service.dart';
import 'feedback_service.dart';
import 'housekeeping.dart';
import 'import_service.dart';
import 'photo_service.dart';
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
    return services;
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
    check = DailyCheckService(store: store, auth: auth, api: api, appVersion: () => appVersion);
    photos = PhotoService(
      store,
      cloud: () => auth.signedIn ? GoogleDriveStore(auth, interactive: false) : null,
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
      cloud: () => auth.signedIn ? GoogleDriveStore(auth, interactive: false) : null,
      enabled: () async => await store.getSetting(Keys.syncRecords) == '1',
      signedInAs: () => auth.user?.sub,
    );
    sync.onSynced = photos.processCloud;
    exporter = ExportService(store: store, photos: photos, appVersion: () => appVersion);
    importer = ImportService(store: store, photos: photos, api: api, appVersion: () => appVersion);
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

  /// 按登入選了帳號([AuthService.onAccountChosen]):和上次同步的帳號不同,就關掉兩個雲端開關,
  /// 不然會往這個帳號的雲端硬碟同步。照片資料夾在垃圾桶的提示是舊帳號的,也拿掉。
  Future<void> _accountChosen() async {
    final user = auth.user;
    if (user == null) return;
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

  /// 使用者按了按鈕的操作用這個:沒有雲端硬碟權限時會跳出 Google 的授權畫面。
  CloudStore interactiveCloud() => debugCloud?.call() ?? GoogleDriveStore(auth, interactive: true);

  /// 畫面測試用:按鈕的操作改用這個雲端(假的雲端硬碟)。
  @visibleForTesting
  CloudStore Function()? debugCloud;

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
