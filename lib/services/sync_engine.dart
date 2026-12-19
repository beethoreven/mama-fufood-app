import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

import '../core/constants.dart';
import '../core/log.dart';
import '../core/time.dart';
import '../data/database.dart';
import '../data/store.dart';
import '../domain/record.dart';
import 'drive_store.dart';
import 'export_format.dart';

/// 雲端上的檔案(都在 App 專用區,使用者看不到):
///
///     mff_manifest.json      版本(每次同步成功寫入新的時間戳)
///     mff_babies.json        寶寶清單(含刪除標記)
///     mff_rec_{UUID}.json    每筆紀錄一個檔(縮小衝突範圍)
///
/// 每個紀錄檔的 appProperties 帶 u(最後修改時間)、d(是否刪除)、b(寶寶序號),
/// 不必下載內容就能比對。
abstract final class CloudNames {
  static const manifest = 'mff_manifest.json';
  static const babies = 'mff_babies.json';
  static const recordPrefix = 'mff_rec_';

  static String record(String id) => '$recordPrefix$id.json';
}

abstract final class SyncKeys {
  static const base = 'sync_base';
  static const pending = 'sync_pending';
  static const account = 'sync_account';
  static const first = 'sync_first';
  static const lastOk = 'sync_last_ok';
  static const lastError = 'sync_last_error';
}

/// 多筆衝突時的四個選項;只有一筆時是「保留手機上的/保留雲端的」。
enum ConflictChoice { keepNewer, localWins, cloudWins, stopSync }

class SyncConflict {
  const SyncConflict({required this.local, required this.remote, required this.remoteUpdatedAt});

  final FeedRecord local;

  /// 雲端那一份(已刪除時為 null)。
  final FeedRecord? remote;
  final int remoteUpdatedAt;
}

typedef ConflictResolver = Future<ConflictChoice> Function(List<SyncConflict> conflicts);

enum SyncState { off, idle, syncing, ok, failed }

class _RemoteRecord {
  _RemoteRecord(this.file)
      : updatedAt = int.tryParse(file.props['u'] ?? '') ?? 0,
        deleted = file.props['d'] == '1';

  final CloudFile file;
  final int updatedAt;
  final bool deleted;
}

/// 同名的檔案排好:用的那一份在最前面。每支手機排出來都一樣。
///
/// 兩支手機同時新增同一個檔案(例如兩支都匯入同一份匯出檔、同時打開同步)時,雲端硬碟會有兩個同名的
/// 檔案(它不擋同名)。不排的話,每一輪用到哪一份要看清單的順序。紀錄檔以較晚存的(`u` 較大)為準,
/// 其他份在這一輪結束時刪掉([SyncEngine._dropLosers])。
List<CloudFile> _ranked(Iterable<CloudFile> files, int Function(CloudFile f) newer) => files.toList()
  ..sort((a, b) {
    final byValue = newer(b).compareTo(newer(a));
    if (byValue != 0) return byValue;
    final byTime = (b.createdAt ?? DateTime(0)).compareTo(a.createdAt ?? DateTime(0));
    return byTime != 0 ? byTime : b.id.compareTo(a.id);
  });

/// 雲端同步。
///
/// - 雲端版本 = 基礎版本 → 沒人動過:上傳,再讀一次雲端確認;確認成功才清掉本機暫存。
/// - 雲端版本 = 上次要寫的版本 → 上次其實傳成功:比對一致才清掉。
/// - 其他 → 有人動過:逐筆比對,無衝突的自動合併;有衝突交給使用者選。
/// - 失敗重試:5 分鐘一次、半天上限 10 次,只在 App 開著時;**沒成功絕不刪本機**。
/// - 一切以單一支手機為優先,第二支手機造成的衝突只求堪用。
class SyncEngine extends ChangeNotifier {
  SyncEngine({required this.store, required this.cloud, required this.enabled, this.signedInAs = _nobody});

  static String? _nobody() => null;

  final Store store;
  final CloudStore? Function() cloud;
  final Future<bool> Function() enabled;

  /// 現在登入的帳號。和同步的帳號([SyncKeys.account])不同時不同步:換帳號後、關掉開關之前的空檔,
  /// 不能把這支手機的紀錄傳到另一個帳號的雲端硬碟。
  final String? Function() signedInAs;
  ConflictResolver? resolver;

  /// 合併時遇到預期外的狀況(例如同名的寶寶):畫面跳「資料整合出現問題」並提供回報。
  Future<void> Function(MergeProblem problem)? onMergeProblem;

  /// 每次同步成功之後:照片要等紀錄都到齊了才能和雲端對帳。
  void Function()? onSynced;

  SyncState state = SyncState.idle;

  /// 正在從雲端取回手機上沒有的紀錄:(第幾筆, 共幾筆)。
  final arriving = ValueNotifier<(int, int)?>(null);

  /// 測試用:直接設定狀態並通知畫面(真的同步要連雲端硬碟)。
  @visibleForTesting
  void debugSetState(SyncState value) {
    state = value;
    notifyListeners();
  }
  DateTime? _lastAttempt;
  Future<void>? _running;
  Timer? _retry;
  Timer? _soon;
  int _retries = 0;
  DateTime _retryWindow = DateTime.now();

  AppDb get _db => store.db;

  int _now() => TimeRules.now().toUtc().millisecondsSinceEpoch;

  /// 開 App 或從背景回來時呼叫;一分鐘內不重複。
  void onForeground() {
    final last = _lastAttempt;
    if (last != null && DateTime.now().difference(last) < Timing.syncMinInterval) return;
    unawaited(syncNow(reason: 'foreground'));
  }

  /// 本機有修改時呼叫:稍等一下再同步(連續修改只同步一次)。
  void requestSoon() {
    _soon?.cancel();
    _soon = Timer(soonDelay, () => unawaited(syncNow(reason: 'local_change')));
  }

  /// [requestSoon] 等多久;測試會改短。
  @visibleForTesting
  Duration soonDelay = const Duration(seconds: 8);

  /// 一輪同步最多等多久;測試會改短。
  @visibleForTesting
  Duration roundTimeout = const Duration(minutes: 10);

  /// 測試用:忘掉上次同步的時間([onForeground] 一分鐘內不重複)。
  @visibleForTesting
  void debugForgetLastAttempt() => _lastAttempt = null;

  /// 還在跑的每一輪,包括逾時被放棄、其實還沒停下來的([hold] 要等它們)。
  final _rounds = <Future<void>>{};

  /// 第一次開啟同步(或換帳號、匯入之後重新打開):走「第一次同步」的流程。
  Future<void> startFresh(String accountSub) async {
    // 照片資料夾在垃圾桶的提示是舊的那一輪說的(可能是另一個帳號的雲端硬碟):重新看過再說。
    await store.setSetting(Keys.photosFolderTrashed, null);
    await store.setSetting(SyncKeys.first, '1');
    await store.setSetting(SyncKeys.base, null);
    await store.setSetting(SyncKeys.pending, null);
    await store.setSetting(SyncKeys.account, accountSub);
  }

  /// 握住了(主動登出、清除手機上的資料時):不開始新的一輪。
  bool _held = false;

  /// 握住:正在跑的一輪做完,之後不再開始(回到前景、本機修改、重試計時器都一樣),直到 [release]。
  Future<void> hold() async {
    _held = true;
    _retry?.cancel();
    _soon?.cancel();
    final running = _running;
    if (running != null) {
      try {
        await running;
      } catch (_) {}
    }
    // 逾時被放棄的那一輪不會自己停:它手上的雲端已經關上(GatedCloud),下一個雲端操作就失敗;
    // 等它真的結束,它寫進手機的東西才會在清除之前寫完。
    for (final r in [..._rounds]) {
      try {
        await r;
      } catch (_) {}
    }
    // 做完的那一輪可能排了重試。
    _retry?.cancel();
    _soon?.cancel();
  }

  /// 放開([hold])。握住時取消的「稍後同步」補排一次(開關沒開就什麼都不做)。
  void release() {
    if (!_held) return;
    _held = false;
    requestSoon();
  }

  Future<void> syncNow({required String reason}) {
    if (_held) {
      AppLog.info('sync.held', {'reason': reason});
      return Future.value();
    }
    final running = _running;
    if (running != null) return running;
    final f = _guarded(reason).whenComplete(() => _running = null);
    _running = f;
    return f;
  }

  Future<void> _guarded(String reason) async {
    if (!await enabled()) {
      state = SyncState.off;
      notifyListeners();
      return;
    }
    final synced = await store.getSetting(SyncKeys.account), who = signedInAs();
    if (synced != null && who != null && synced != who) {
      // 登入的不是同步的帳號(開關等一下就會被關掉,見 Services._accountChosen):這次不同步。
      AppLog.warn('sync.other_account');
      state = SyncState.off;
      notifyListeners();
      return;
    }
    final raw = cloud();
    if (raw == null) {
      state = SyncState.idle;
      notifyListeners();
      return;
    }
    final c = GatedCloud(raw, () => !_held);
    _lastAttempt = DateTime.now();
    state = SyncState.syncing;
    notifyListeners();
    AppLog.info('sync.start', {'reason': reason});
    try {
      // 一輪同步最多 10 分鐘;每個雲端硬碟操作本身也有上限(drive_store.dart)。
      var done = false;
      for (var round = 0; round < _roundsMost && !done; round++) {
        final r = _round(c);
        final tracked = r.then((_) {}, onError: (Object _) {});
        _rounds.add(tracked);
        unawaited(tracked.whenComplete(() => _rounds.remove(tracked)));
        done = await r.timeout(roundTimeout);
      }
      if (!done) {
        // ★ 雲端一直在變(別支手機一直在寫,或某個檔案每次讀都像被改過):連續幾輪都沒做完就先停,
        //   交給重試(半天最多 10 次)。不能算成功:手機上的修改還沒確定傳上去,重試次數也不歸零,
        //   不然一個一直在變的檔案會讓同步在 App 開著時一直跑。
        state = SyncState.failed;
        await store.setSetting(SyncKeys.lastError, 'changed_meanwhile');
        AppLog.warn('sync.again_stopped');
        _scheduleRetry();
        notifyListeners();
        return;
      }
      state = SyncState.ok;
      _retries = 0;
      await store.setSetting(SyncKeys.lastOk, '${_now()}');
      await store.setSetting(SyncKeys.lastError, null);
      AppLog.info('sync.ok');
      onSynced?.call();
    } on MergeProblem catch (e, st) {
      // 預期外的資料狀況:不重試(重試也一樣),交給畫面說明並讓使用者回報。
      state = SyncState.failed;
      await store.setSetting(SyncKeys.lastError, 'merge_problem');
      AppLog.error('sync.merge_problem', e, st);
      final report = onMergeProblem;
      if (report != null) await report(e);
    } on SyncStopped {
      // 使用者在衝突對話框選了「關閉雲端同步記錄」:不是錯誤,也不重試。
      state = SyncState.off;
      AppLog.info('sync.stopped_by_user');
    } catch (e, st) {
      state = SyncState.failed;
      await store.setSetting(SyncKeys.lastError, e is CloudError ? e.kind : e.runtimeType.toString());
      AppLog.error('sync.failed', e, st);
      _scheduleRetry();
    } finally {
      arriving.value = null;
    }
    notifyListeners();
  }

  void _scheduleRetry() {
    final now = DateTime.now();
    if (now.difference(_retryWindow) > const Duration(hours: 12)) {
      _retryWindow = now;
      _retries = 0;
    }
    if (_retries >= Timing.syncRetriesPerHalfDay) return;
    _retries += 1;
    _retry?.cancel();
    _retry = Timer(Timing.syncRetryInterval, () => unawaited(syncNow(reason: 'retry')));
  }

  /// 下一輪一定要逐筆比對,不能只看雲端的版本號。
  bool _compareAgain = false;

  /// 一次同步最多跑幾輪(寫入時被別的手機搶先就要再跑一輪)。
  static const _roundsMost = 3;

  /// 一輪同步。回傳 true 表示完成;false 表示寫入時被別的手機搶先,要再跑一輪。
  Future<bool> _round(CloudStore c) async {
    final files = await c.listAppData('mff_');
    final manifests = _manifests(files);
    final manifest = manifests.firstOrNull;
    // 寶寶清單:最早建立的那一份是正本;同時建立的其他份,內容也併進來,上傳後再刪。
    final babiesFiles = _ranked(files.where((f) => f.name == CloudNames.babies), (f) => 0).reversed.toList();
    final babiesFile = babiesFiles.firstOrNull;
    final byRecord = _records(files);
    final remote = {for (final e in byRecord.entries) e.key: e.value.first};
    // 同一筆紀錄的其他檔案(兩支手機同時新增):較晚存的贏,輸的在這一輪結束時刪掉(_dropLosers)。
    final doubled = {for (final e in byRecord.entries) if (e.value.length > 1) e.key: e.value.skip(1).toList()};
    final cloudVersion = manifest?.props['v'];
    final base = await store.getSetting(SyncKeys.base);
    final pending = await store.getSetting(SyncKeys.pending);
    final first = await store.getSetting(SyncKeys.first) == '1' || base == null;

    // 同時建立的其他份先併,正本(最早建立的)最後:序號撞到時正本的寶寶留在原本的序號。
    // 有好幾份時,同一個寶寶以較晚存的為準(不管是哪一份)。
    var babiesChanged = false;
    for (final f in babiesFiles.reversed) {
      if (await _mergeBabies(c, f, onlyNewer: babiesFiles.length > 1)) babiesChanged = true;
    }

    // 使用者改的是比較舊的版本(見 Store.unseenVersion):雲端的版本號沒變,也要逐筆比對才會發現。
    final unseen = await (_db.select(_db.records)..where((r) => r.cloudUpdatedAt.equals(Store.unseenVersion))).get();
    // 有重複的檔案時也要逐筆比對:這支手機上的可能是輸的那一份,雲端的版本號卻沒變。
    final again = _compareAgain || unseen.isNotEmpty || doubled.isNotEmpty;
    _compareAgain = false;
    if (!first && !again && cloudVersion == base) {
      // 沒人動過:只要上傳。
    } else if (!first && !again && cloudVersion != null && cloudVersion == pending) {
      // 上次其實傳成功了:雲端和本機一致的,清掉暫存。
      await _markLanded(remote);
    } else if (!await _merge(c, remote, first: first, doubled: doubled)) {
      AppLog.info('sync.changed_meanwhile');
      _compareAgain = true;
      return false;
    }

    // 輸掉的檔案這一輪結束時刪掉。_merge 讀不懂留下的那一份、或還不能刪(見 _merge 的 tie)的紀錄,
    // 已經從 doubled 拿掉,它的其他份這一輪不刪。
    final losers = [for (final copies in doubled.values) for (final r in copies) r.file];
    final dirty = await (_db.select(_db.records)..where((r) => r.dirty.equals(true))).get();
    final dirtyBabies = await (_db.select(_db.babies)..where((b) => b.dirty.equals(true))).get();
    babiesChanged = babiesChanged || dirtyBabies.isNotEmpty || babiesFile == null || babiesFiles.length > 1;
    // ★ 要刪輸掉的檔案時,一定要寫一個新的版本號:寫那一份的手機看到版本號沒變,就不會逐筆比對,
    //   手機上會一直留著輸掉的內容。
    if (dirty.isEmpty && !babiesChanged && manifest != null && manifests.length == 1 && losers.isEmpty) {
      // 沒有要上傳的:記下目前的雲端版本就好。
      await _finish(cloudVersion);
      return true;
    }

    final previous = int.tryParse(cloudVersion ?? '') ?? 0;
    final version = '${_now() > previous ? _now() : previous + 1}';
    await store.setSetting(SyncKeys.pending, version);

    final uploaded = <String, int>{};
    for (final row in dirty) {
      final bytes = _encodeRecord(row);
      final props = {'u': '${row.updatedAt}', 'd': row.deleted ? '1' : '0', 'b': '${row.babySeq}'};
      final existing = remote[row.id]?.file;
      if (existing == null) {
        await c.createAppData(CloudNames.record(row.id), bytes, props: props);
      } else {
        // 蓋掉之前再問一次:列完清單之後,別支手機可能剛傳了它的修改。
        final now = await c.metadata(existing.id);
        if (now != null && _RemoteRecord(now).updatedAt != remote[row.id]!.updatedAt) {
          AppLog.info('sync.record_race');
          _compareAgain = true;
          return false;
        }
        await c.updateAppData(existing.id, bytes, props: props);
        // ★ 雲端硬碟不能讓寫入等「剛剛問到的版本」:問完到寫入之間,別支手機可能也寫了。它的寫入比這次晚到
        //   的話,雲端是它的版本,不是這支手機的,這次就不算傳成功;下一輪會逐筆比對,兩邊不一樣就問使用者。
        //   沒有完全擋住:別支手機在這支手機問完、寫入之前寫完並且也問過,這次寫入還是會蓋掉它。
        //   再問一次只是把這段時間縮短。
        final after = await c.metadata(existing.id);
        if (after == null || after.props['u'] != props['u'] || after.props['d'] != props['d']) {
          AppLog.info('sync.record_overwritten');
          _compareAgain = true;
          return false;
        }
      }
      uploaded[row.id] = row.updatedAt;
    }
    if (babiesChanged) {
      final all = await _db.select(_db.babies).get();
      final bytes = Uint8List.fromList(utf8.encode(jsonEncode({
        'babies': [
          for (final b in all)
            {'seq': b.seq, 'name': b.name, 'created_at': b.createdAt, 'updated_at': b.updatedAt, 'deleted': b.deleted},
        ],
      })));
      if (babiesFile == null) {
        await c.createAppData(CloudNames.babies, bytes);
      } else {
        await c.updateAppData(babiesFile.id, bytes);
      }
    }
    final manifestBytes = Uint8List.fromList(utf8.encode(jsonEncode({'version': version})));
    if (manifest == null) {
      await c.createAppData(CloudNames.manifest, manifestBytes, props: {'v': version});
    } else {
      await c.updateAppData(manifest.id, manifestBytes, props: {'v': version});
    }

    // 再讀一次雲端確認;確認成功才清掉本機暫存。
    final check = _manifests(await c.listAppData(CloudNames.manifest)).firstOrNull;
    if (check?.props['v'] != version) {
      AppLog.warn('sync.manifest_race');
      return false;
    }
    // 同時建立的其他份版本檔、寶寶清單(內容已經併進剛傳上去的那一份):刪掉。上傳已經確認成功,
    // 這只是清理:刪不掉只記下來,下一輪再刪。寶寶清單在讀過之後又被寫過(例如舊版的 App 只認得一份,
    // 剛好寫進這一份)就這一輪不刪,下一輪先併進來。
    for (final f in [...manifests.skip(1), ...babiesFiles.skip(1)]) {
      try {
        if (f.name == CloudNames.manifest) {
          await _drop(c, f.id);
        } else {
          await _dropIfUnchanged(c, f);
        }
      } catch (e) {
        AppLog.warn('sync.extra_not_dropped', {'type': e is CloudError ? e.kind : e.runtimeType.toString()});
      }
    }
    await _db.transaction(() async {
      for (final e in uploaded.entries) {
        // 上傳之後又被改過的,留著下次再傳。
        await (_db.update(_db.records)..where((r) => r.id.equals(e.key) & r.updatedAt.equals(e.value)))
            .write(RecordsCompanion(dirty: const Value(false), cloudUpdatedAt: Value(e.value)));
      }
      for (final b in dirtyBabies) {
        await (_db.update(_db.babies)..where((x) => x.seq.equals(b.seq) & x.updatedAt.equals(b.updatedAt)))
            .write(BabiesCompanion(dirty: const Value(false), cloudUpdatedAt: Value(b.updatedAt)));
      }
    });
    await _finish(version);
    await _dropLosers(c, losers);
    AppLog.info('sync.uploaded', {'records': uploaded.length, 'babies': babiesChanged});
    return true;
  }

  /// 版本檔:版本最新的那一份在最前面。
  static List<CloudFile> _manifests(List<CloudFile> files) =>
      _ranked(files.where((f) => f.name == CloudNames.manifest), (f) => int.tryParse(f.props['v'] ?? '') ?? 0);

  /// 每筆紀錄的檔案(同名的可能不只一個),用的那一份(最後修改的)在最前面。
  static Map<String, List<_RemoteRecord>> _records(List<CloudFile> files) {
    final named = <String, List<CloudFile>>{};
    for (final f in files) {
      if (f.name.startsWith(CloudNames.recordPrefix) && f.name.endsWith('.json')) {
        (named[f.name.substring(CloudNames.recordPrefix.length, f.name.length - 5)] ??= []).add(f);
      }
    }
    return {
      for (final e in named.entries)
        e.key: [for (final f in _ranked(e.value, (f) => _RemoteRecord(f).updatedAt)) _RemoteRecord(f)],
    };
  }

  /// 同一筆紀錄輸掉的檔案(同名、較早存的):這一輪做完之後刪掉,不管是哪一支手機寫的。
  ///
  /// 寫那一份的手機下次同步時,手機上記的雲端版本跟留下來的那一份不一樣,會照一般的規則換成它
  /// (手機上沒改過),或當成兩邊都改過來比對(手機上改過)。
  ///
  /// 刪之前再問一次([_dropIfUnchanged]):列出清單之後又被寫過的,下一輪重新比誰較晚存。
  /// 只是清理:刪不掉下一輪再刪,不讓這一輪失敗。
  static Future<void> _dropLosers(CloudStore c, List<CloudFile> losers) async {
    for (final f in losers) {
      try {
        if (await _dropIfUnchanged(c, f)) AppLog.info('sync.double_dropped');
      } catch (e) {
        AppLog.warn('sync.double_not_dropped', {'type': e is CloudError ? e.kind : e.runtimeType.toString()});
      }
    }
  }

  /// 刪掉雲端的一個檔案;已經不在了,就是要的結果。
  static Future<void> _drop(CloudStore c, String fileId) async {
    try {
      await c.delete(fileId);
    } on CloudError catch (e) {
      if (e.kind != 'not_found') rethrow;
    }
  }

  /// [seen] 還是讀到時的那一份(版本 `u`、刪除標記 `d`、內容的 MD5 都一樣)才刪。回傳有沒有刪。
  ///
  /// ★ 列出清單之後,別支手機可能寫進了這一份(例如只認得一份的舊版 App):那是沒人看過的新內容,不能刪。
  ///   雲端沒說 MD5 的也不刪(無法確認)。已經不在了就當成刪掉了。
  static Future<bool> _dropIfUnchanged(CloudStore c, CloudFile seen) async {
    final now = await c.metadata(seen.id);
    if (now == null) return true;
    final same = now.props['u'] == seen.props['u'] && now.props['d'] == seen.props['d'] && seen.md5 != null && now.md5 == seen.md5;
    if (!same) {
      AppLog.info('sync.extra_changed_meanwhile');
      return false;
    }
    await _drop(c, seen.id);
    return true;
  }

  Future<void> _finish(String? version) async {
    await store.setSetting(SyncKeys.base, version);
    await store.setSetting(SyncKeys.pending, null);
    await store.setSetting(SyncKeys.first, null);
  }

  Uint8List _encodeRecord(RecordRow row) {
    final r = recordFromRow(row);
    return Uint8List.fromList(utf8.encode(jsonEncode({
      ...ExportFormat.encodeRecord(r, photosAsPaths: false),
      'baby_seq': row.babySeq,
      'deleted': row.deleted,
    })));
  }

  Future<FeedRecord?> _download(CloudStore c, _RemoteRecord r) async {
    if (r.deleted) return null;
    final json = (jsonDecode(utf8.decode(await c.readAppData(r.file.id))) as Map).cast<String, Object?>();
    final seq = json['baby_seq'];
    if (seq is! int) throw const FormatException('雲端紀錄的寶寶序號不對');
    final clean = Map<String, Object?>.of(json)
      ..remove('baby_seq')
      ..remove('deleted');
    return ExportFormat.decodeRecord(clean, babySeq: seq, photosAsPaths: false);
  }

  /// 用雲端的版本蓋掉手機上的。[seen]:決定要蓋的時候,手機上的樣子。
  ///
  /// ★ 下載的時候使用者可能剛好存了修改:和 [seen] 不一樣就不蓋,回傳 false,這一輪要重新比對。
  Future<bool> _writeRemote(FeedRecord? r, String id, int remoteUpdatedAt, {required RecordRow? seen}) =>
      _db.transaction(() async {
        final now = await (_db.select(_db.records)..where((x) => x.id.equals(id))).getSingleOrNull();
        if (now != seen) return false;
        await _overwrite(r, id, remoteUpdatedAt);
        return true;
      });

  Future<void> _overwrite(FeedRecord? r, String id, int remoteUpdatedAt) async {
    if (r == null) {
      // 雲端那份是刪除標記:手機上也標記刪除。
      await (_db.update(_db.records)..where((x) => x.id.equals(id))).write(RecordsCompanion(
          deleted: const Value(true), dirty: const Value(false), cloudUpdatedAt: Value(remoteUpdatedAt), photoIds: const Value('')));
      return;
    }
    await _db.into(_db.records).insertOnConflictUpdate(RecordsCompanion.insert(
          id: r.id,
          babySeq: r.babySeq,
          timeUtc: r.timeUtcMs,
          tzOffset: r.tzOffsetMinutes,
          localDay: '${r.day}',
          foodId: r.foodId,
          preparedCenti: r.preparedCenti,
          preparedUnitId: r.preparedUnitId,
          eatenCenti: r.eatenCenti,
          eatenUnitId: r.eatenUnitId,
          allergy: Value(r.allergy?.code),
          reaction: Value(r.reaction?.code),
          digestive: Value(r.digestive?.code),
          note: Value(r.note),
          photoIds: Value(r.photoIds.join(',')),
          createdAt: r.createdAtMs,
          updatedAt: remoteUpdatedAt,
          deleted: const Value(false),
          dirty: const Value(false),
          cloudUpdatedAt: Value(remoteUpdatedAt),
        ));
  }

  /// 兩邊內容一樣:當成已經同步,修改時間用雲端的。
  /// 比對的時候又被改過的不動,等一下上傳。
  Future<void> _markSame(RecordRow local, int remoteUpdatedAt) =>
      (_db.update(_db.records)..where((x) => x.id.equals(local.id) & x.updatedAt.equals(local.updatedAt))).write(
          RecordsCompanion(dirty: const Value(false), updatedAt: Value(remoteUpdatedAt), cloudUpdatedAt: Value(remoteUpdatedAt)));

  /// 手機上的這一筆剛換成雲端 [cloudUpdatedAt] 那一份:用下一個時間再傳一次(內容不變)。
  /// 這段時間又被改過的不動,它本來就會上傳。
  Future<void> _sendAgain(String id, int cloudUpdatedAt) =>
      (_db.update(_db.records)..where((x) => x.id.equals(id) & x.cloudUpdatedAt.equals(cloudUpdatedAt) & x.dirty.equals(false)))
          .write(RecordsCompanion(dirty: const Value(true), updatedAt: Value(cloudUpdatedAt + 1)));

  /// 衝突只看內容:寶寶、刪除與否、紀錄的每個欄位;不看最後修改時間。
  static bool _sameContent(RecordRow local, FeedRecord? remote) {
    if (local.deleted || remote == null) return local.deleted && remote == null;
    return ExportFormat.sameContent(recordFromRow(local), remote);
  }

  Future<void> _markLanded(Map<String, _RemoteRecord> remote) async {
    final dirty = await (_db.select(_db.records)..where((r) => r.dirty.equals(true))).get();
    for (final row in dirty) {
      final r = remote[row.id];
      if (r != null && r.updatedAt == row.updatedAt) {
        await (_db.update(_db.records)..where((x) => x.id.equals(row.id) & x.updatedAt.equals(row.updatedAt)))
            .write(RecordsCompanion(dirty: const Value(false), cloudUpdatedAt: Value(r.updatedAt)));
      }
    }
  }

  /// 逐筆比對。無衝突的自動合併;衝突交給使用者選。回傳 false:比對的時候使用者又改了,要重新比對才能上傳。
  ///
  /// [doubled]:同一筆紀錄輸掉的檔案(見 [_dropLosers])。
  Future<bool> _merge(CloudStore c, Map<String, _RemoteRecord> remote,
      {required bool first, required Map<String, List<_RemoteRecord>> doubled}) async {
    final locals = {for (final r in await _db.select(_db.records).get()) r.id: r};
    final conflicts = <(RecordRow, _RemoteRecord, FeedRecord?)>[];
    var pulled = 0, arrived = 0, touched = false;
    final coming = remote.entries.where((e) => !locals.containsKey(e.key) && !e.value.deleted).length;
    // 第一次同步遇到 tie 的紀錄:比對完之後用新的時間再傳一次(見下面)。
    final tiesFirst = <String, int>{};
    for (final entry in remote.entries) {
      final r = entry.value;
      final local = locals[entry.key];
      // 輸掉的檔案跟留下的那一份同一個時間、內容卻不一樣:看時間分不出哪支手機上的是哪一份。這支手機
      // 換成留下的那一份,再用新的時間傳一次,其他手機才會發現雲端的這一筆變了。
      final tie = (doubled[entry.key] ?? const <_RemoteRecord>[])
          .any((d) => d.updatedAt == r.updatedAt && (d.file.md5 == null || d.file.md5 != r.file.md5));
      // 有其他份的紀錄,留下的那一份讀不懂:這筆跳過(手機上的不動),其他份這一輪也不刪。
      // 沒有其他份的照舊(讀不懂就是同步失敗)。
      Future<(bool, FeedRecord?)> kept() async {
        try {
          return (true, await _download(c, r));
        } on FormatException {
          if (!doubled.containsKey(entry.key)) rethrow;
          AppLog.warn('sync.record_unreadable');
          doubled.remove(entry.key);
          return (false, null);
        }
      }

      if (local == null) {
        if (r.deleted) {
          // 在別支手機新增又刪掉的,這支手機沒看過,不用管。但 tie 時輸的那一份是活的紀錄:有那一份的
          // 手機記的雲端時間跟這個刪除標記一樣,刪了它,那支手機就永遠不會發現已經刪掉。這一輪先不刪,
          // 等那支手機自己走 tie(換成刪除標記、用新的時間再傳)。
          if (tie) doubled.remove(entry.key);
          continue;
        }
        arriving.value = (++arrived, coming);
        final (ok, record) = await kept();
        if (!ok) continue;
        if (!await _writeRemote(record, entry.key, r.updatedAt, seen: local)) {
          touched = true;
        } else if (tie) {
          await _sendAgain(entry.key, r.updatedAt);
        }
        pulled++;
        continue;
      }
      // 第一次同步(打開同步、換帳號)時手機上的紀錄不一定是 dirty,卻可能和兩份都不一樣:不直接換,
      // 走下面「比內容、不一樣就問」。
      if (tie && !local.dirty && !first) {
        final (ok, record) = await kept();
        if (!ok) continue;
        if (await _writeRemote(record, entry.key, r.updatedAt, seen: local)) {
          await _sendAgain(entry.key, r.updatedAt);
        } else {
          touched = true;
        }
        pulled++;
        continue;
      }
      final known = first ? null : local.cloudUpdatedAt;
      // tie 時同一個時間有兩種內容,不能只看時間就當成一樣。
      final compare = tie && first;
      if (compare) tiesFirst[entry.key] = r.updatedAt;
      if (!compare && known == r.updatedAt) {
        // 雲端沒變;本機有改的話等一下上傳。
      } else if (!compare && known != null && !local.dirty) {
        final (ok, record) = await kept();
        if (!ok) continue;
        if (!await _writeRemote(record, entry.key, r.updatedAt, seen: local)) touched = true;
        pulled++;
      } else if (!compare && local.updatedAt == r.updatedAt && local.deleted == r.deleted) {
        await _markSame(local, r.updatedAt);
      } else {
        // 兩邊都可能改過:比內容,不比修改時間(例如匯入的紀錄標成剛修改,但內容和雲端一樣)。
        final (ok, remoteRecord) = await kept();
        if (!ok) {
          tiesFirst.remove(entry.key);
          continue;
        }
        if (_sameContent(local, remoteRecord)) {
          await _markSame(local, r.updatedAt);
        } else {
          conflicts.add((local, r, remoteRecord));
        }
      }
    }
    // 雲端沒有、手機上有的:上傳(雲端檔案不見了也不刪手機上的,重新傳上去)。
    for (final local in locals.values) {
      if (!remote.containsKey(local.id) && !local.dirty && !(local.deleted && local.cloudUpdatedAt == null)) {
        await (_db.update(_db.records)..where((x) => x.id.equals(local.id))).write(const RecordsCompanion(dirty: Value(true)));
      }
    }
    if (pulled > 0) AppLog.info('sync.pulled', {'n': pulled});
    if (conflicts.isEmpty) {
      await _bumpTies(tiesFirst);
      return !touched;
    }

    final list = <SyncConflict>[];
    for (final (local, r, remoteRecord) in conflicts) {
      list.add(SyncConflict(local: recordFromRow(local), remote: remoteRecord, remoteUpdatedAt: r.updatedAt));
    }
    AppLog.info('sync.conflicts', {'n': list.length});
    final ask = resolver;
    final choice = ask == null ? ConflictChoice.keepNewer : await ask(list);
    AppLog.info('sync.conflict_choice', {'choice': choice});
    if (choice == ConflictChoice.stopSync) {
      // 照片開關跟著紀錄同步,不能只剩它開著。
      await store.setSetting(Keys.syncPhotos, '0');
      await store.setSetting(Keys.syncRecords, '0');
      throw const SyncStopped();
    }
    for (var i = 0; i < list.length; i++) {
      final conflict = list[i];
      final (local, r, _) = conflicts[i];
      final takeRemote = switch (choice) {
        ConflictChoice.cloudWins => true,
        ConflictChoice.localWins => false,
        _ => r.updatedAt > local.updatedAt,
      };
      if (takeRemote) {
        if (!await _writeRemote(conflict.remote, local.id, r.updatedAt, seen: local)) touched = true;
      } else {
        // 手機上的贏:記下看過的雲端版本,保持 dirty,等一下覆蓋雲端。
        await (_db.update(_db.records)..where((x) => x.id.equals(local.id)))
            .write(RecordsCompanion(dirty: const Value(true), cloudUpdatedAt: Value(r.updatedAt)));
      }
    }
    await _bumpTies(tiesFirst);
    return !touched;
  }

  /// 第一次同步比對過的 tie 紀錄(紀錄編號 → 雲端的時間):不管留下哪一邊,都用比雲端晚的時間再傳一次,
  /// 有另一份的手機才會發現這一筆變了(同一個時間它會以為雲端沒變)。這段時間又改過的本來就比較晚。
  Future<void> _bumpTies(Map<String, int> ties) async {
    for (final MapEntry(key: id, value: at) in ties.entries) {
      await (_db.update(_db.records)..where((x) => x.id.equals(id) & x.updatedAt.isSmallerOrEqualValue(at)))
          .write(RecordsCompanion(dirty: const Value(true), updatedAt: Value(at + 1)));
    }
  }

  /// 寶寶清單的合併。寶寶用**名字**認:手機上和雲端同名的就是同一個寶寶,
  /// 手機上的改用雲端的序號(紀錄在雲端是用序號掛在寶寶底下的)。雲端的序號在手機上被另一個
  /// 不同名的寶寶占著,就把那個寶寶換到下一個沒用過的序號。合併後如果還有同名的寶寶,
  /// 是預期外的狀況:丟 [MergeProblem],不自動改名。
  ///
  /// [onlyNewer]:雲端有好幾份清單(同時建立的)。同一個寶寶只在這一份比手機上的晚存時才用它的,
  /// 不然後併的那一份會蓋掉先併的、比較晚存的那一份。
  Future<bool> _mergeBabies(CloudStore c, CloudFile? file, {bool onlyNewer = false}) async {
    if (file == null) return false;
    final json = (jsonDecode(utf8.decode(await c.readAppData(file.id))) as Map).cast<String, Object?>();
    final remote = [for (final b in (json['babies'] as List? ?? const [])) (b as Map).cast<String, Object?>()];
    final liveNames = [for (final rb in remote) if (rb['deleted'] != true) rb['name'] as String];
    if (liveNames.toSet().length != liveNames.length) throw const MergeProblem('cloud_duplicate_names');
    final remoteMax = remote.fold<int>(0, (m, rb) => (rb['seq'] as int) > m ? rb['seq'] as int : m);
    var changed = false;
    for (final rb in remote) {
      final seq = rb['seq'] as int;
      final createdAt = rb['created_at'] as int;
      final updatedAt = rb['updated_at'] as int;
      final deleted = rb['deleted'] == true;
      final name = rb['name'] as String;
      var local = await _babyAt(seq);
      final byName = deleted
          ? null
          : await (_db.select(_db.babies)..where((b) => b.name.equals(name) & b.deleted.equals(false))).getSingleOrNull();

      if (byName != null && byName.seq != seq) {
        // 同一個寶寶、序號不同:先讓出雲端的序號,再把手機上的這個搬過去。
        if (local != null) {
          if (local.deleted) {
            await (_db.delete(_db.babies)..where((b) => b.seq.equals(seq))).go();
          } else {
            await _moveBaby(local, await _freeSeq(remoteMax));
          }
        }
        await _moveBaby(byName, seq, recordsDirty: false);
        await (_db.update(_db.babies)..where((b) => b.seq.equals(seq))).write(BabiesCompanion(
            createdAt: Value(createdAt), updatedAt: Value(updatedAt), dirty: const Value(false), cloudUpdatedAt: Value(updatedAt)));
        await _bumpSeqMax(seq);
        AppLog.info('sync.baby_matched_by_name');
        changed = true;
        continue;
      }

      if (byName != null && byName.cloudUpdatedAt == null) {
        // 同一個寶寶、序號也相同,但手機上的是新建的(例如重裝後新增再匯入):直接認雲端那個。
        await (_db.update(_db.babies)..where((b) => b.seq.equals(seq))).write(BabiesCompanion(
            createdAt: Value(createdAt), updatedAt: Value(updatedAt), dirty: const Value(false), cloudUpdatedAt: Value(updatedAt)));
        AppLog.info('sync.baby_matched_by_name');
        continue;
      }

      // 雲端這個序號在手機上是另一個寶寶(名字不同,或手機上這個從沒同步過、雲端那個已經刪掉):
      // 手機上的換到新序號,雲端的放進來。
      if (local != null && !local.deleted && byName == null && (local.name != name || local.cloudUpdatedAt == null)) {
        await _moveBaby(local, await _freeSeq(remoteMax));
        AppLog.info('sync.baby_renumbered');
        local = null;
        changed = true;
      } else if (local != null && local.deleted && local.name != name) {
        // 手機上這個序號是另一個寶寶的刪除標記,雲端沒有它:用雲端的取代。
        await (_db.delete(_db.babies)..where((b) => b.seq.equals(seq))).go();
        local = null;
      }

      if (local == null) {
        await _db.into(_db.babies).insert(BabiesCompanion.insert(
            seq: Value(seq), name: name, createdAt: createdAt, updatedAt: updatedAt, deleted: Value(deleted),
            cloudUpdatedAt: Value(updatedAt)));
        await _bumpSeqMax(seq);
        changed = true;
        continue;
      }
      final remoteChanged = updatedAt != (local.cloudUpdatedAt ?? -1);
      if (!remoteChanged) continue;
      final takeRemote = updatedAt > local.updatedAt || !local.dirty && !onlyNewer;
      if (!takeRemote) continue;
      if (deleted && !local.deleted) {
        // 別支手機刪了這個寶寶(那邊已經過三步確認):這支手機也刪。
        await store.deleteBabyLocal(seq);
        await (_db.update(_db.babies)..where((b) => b.seq.equals(seq)))
            .write(BabiesCompanion(dirty: const Value(false), updatedAt: Value(updatedAt), cloudUpdatedAt: Value(updatedAt)));
        AppLog.info('sync.baby_deleted_remotely');
        continue;
      }
      await (_db.update(_db.babies)..where((b) => b.seq.equals(seq))).write(BabiesCompanion(
          name: Value(name), deleted: Value(deleted), updatedAt: Value(updatedAt), dirty: const Value(false),
          cloudUpdatedAt: Value(updatedAt)));
    }
    final live = await (_db.select(_db.babies)..where((b) => b.deleted.equals(false))).get();
    if (live.map((b) => b.name).toSet().length != live.length) throw const MergeProblem('duplicate_names');
    return changed;
  }

  Future<BabyRow?> _babyAt(int seq) => (_db.select(_db.babies)..where((b) => b.seq.equals(seq))).getSingleOrNull();

  /// 把手機上的寶寶換到另一個序號,紀錄跟著搬。recordsDirty:搬過去的紀錄要不要重新上傳
  /// (手機上自己的寶寶換號時要;對齊雲端序號時不用,雲端那份本來就掛在這個序號底下)。
  Future<void> _moveBaby(BabyRow row, int newSeq, {bool recordsDirty = true}) async {
    await _db.transaction(() async {
      await (_db.delete(_db.babies)..where((b) => b.seq.equals(row.seq))).go();
      await _db.into(_db.babies).insert(row.copyWith(seq: newSeq, dirty: true, cloudUpdatedAt: const Value(null)));
      await (_db.update(_db.records)..where((r) => r.babySeq.equals(row.seq)))
          .write(RecordsCompanion(babySeq: Value(newSeq), dirty: recordsDirty ? const Value(true) : const Value.absent()));
      if (await store.getSetting(Keys.currentBaby) == '${row.seq}') await store.setSetting(Keys.currentBaby, '$newSeq');
    });
    await _bumpSeqMax(newSeq);
  }

  Future<int> _freeSeq([int atLeast = 0]) async {
    final rows = await _db.select(_db.babies).get();
    final maxInTable = rows.fold<int>(0, (m, b) => b.seq > m ? b.seq : m);
    final remembered = int.tryParse(await store.getSetting(Keys.babySeqMax) ?? '') ?? 0;
    return [maxInTable, remembered, atLeast].reduce((a, b) => a > b ? a : b) + 1;
  }

  Future<void> _bumpSeqMax(int seq) async {
    final remembered = int.tryParse(await store.getSetting(Keys.babySeqMax) ?? '') ?? 0;
    if (seq > remembered) await store.setSetting(Keys.babySeqMax, '$seq');
  }

  /// 進入修改前先確認雲端的版本。雲端比較新而且手機上沒有未上傳的修改,
  /// 就先拉回來。回傳 true 表示手機上的內容被更新了。最多等 8 秒,連不上就用手機上的。
  Future<bool> refreshBeforeEdit(String recordId) async {
    if (_held || !await enabled()) return false;
    final c = cloud();
    if (c == null) return false;
    var late = false;
    try {
      return await Future(() async {
        // 同名的可能不只一份:和同步一樣,用排在最前面的那一份。
        final r = _records(await c.listAppData(CloudNames.record(recordId)))[recordId]?.first;
        if (r == null) return false;
        final local = await (_db.select(_db.records)..where((x) => x.id.equals(recordId))).getSingleOrNull();
        if (local == null || local.dirty || local.cloudUpdatedAt == r.updatedAt) return false;
        final newer = await _download(c, r);
        // 等太久,使用者已經用手機上的版本開始改了:不能在底下換掉它。
        if (late || !await _writeRemote(newer, recordId, r.updatedAt, seen: local)) return false;
        AppLog.info('sync.refreshed_before_edit');
        return true;
      }).timeout(const Duration(seconds: 8));
    } catch (e) {
      late = true;
      AppLog.warn('sync.refresh_failed', {'type': e.runtimeType.toString()});
      return false;
    }
  }

  /// 雲端的每一筆紀錄(含刪除標記),這支手機是不是都已經有最新的內容。
  Future<bool> hasEveryRecord(CloudStore c) async {
    final files = _records(await c.listAppData(CloudNames.recordPrefix));
    final locals = {for (final r in await _db.select(_db.records).get()) r.id: r};
    for (final MapEntry(key: id, value: copies) in files.entries) {
      final r = copies.first;
      final local = locals[id];
      if (r.deleted ? local != null && !local.deleted : local?.cloudUpdatedAt != r.updatedAt) return false;
    }
    return true;
  }

  /// 刪除寶寶時:雲端上屬於這個寶寶的紀錄檔(有開同步時)。
  Future<List<CloudFile>> cloudRecordsOfBaby(CloudStore c, int seq) async {
    final files = await c.listAppData(CloudNames.recordPrefix);
    return [for (final f in files) if (f.props['b'] == '$seq') f];
  }

  /// 這些紀錄檔裡的照片編號(刪除寶寶時,用來找出這支手機還沒同步下來的紀錄的照片)。
  Future<Set<String>> photoIdsIn(CloudStore c, Iterable<CloudFile> recordFiles) async {
    final out = <String>{};
    for (final f in recordFiles) {
      try {
        out.addAll((await _download(c, _RemoteRecord(f)))?.photoIds ?? const []);
      } on FormatException {
        AppLog.warn('sync.record_unreadable');
      }
    }
    return out;
  }

  @override
  void dispose() {
    _retry?.cancel();
    _soon?.cancel();
    super.dispose();
  }
}

/// 資料整合時遇到預期外的狀況。code 只是代碼,不含寶寶名稱或紀錄內容(會寫進診斷記錄)。
class MergeProblem implements Exception {
  const MergeProblem(this.code);

  final String code;

  @override
  String toString() => 'MergeProblem($code)';
}

class SyncStopped implements Exception {
  const SyncStopped();

  @override
  String toString() => '已關閉紀錄同步';
}
