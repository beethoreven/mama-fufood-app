import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../core/constants.dart';
import '../core/text.dart';
import '../core/time.dart';
import '../domain/catalog.dart';
import '../domain/record.dart';
import '../services/export_format.dart';
import 'database.dart';

class Baby {
  const Baby({required this.seq, required this.name, required this.createdAt});

  final int seq;
  final String name;
  final int createdAt;
}

/// 使用者輸入不合規則時丟出;訊息直接顯示給使用者。
class InputProblem implements Exception {
  const InputProblem(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 設定的鍵。值一律存字串。
abstract final class Keys {
  static const weekStart = 'week_start'; // monday | sunday(預設星期一)
  static const theme = 'theme'; // dark | light | system(預設深色)
  static const syncRecords = 'sync_records';
  static const syncPhotos = 'sync_photos';
  static const photosSwitchingOff = 'photos_switching_off'; // 正在關掉照片開關(最後一次有進展的時間)
  static const photosComparedDay = 'photos_compared_day'; // 照片上次和雲端對帳的日期
  static const photosMissing = 'photos_missing'; // 對帳時手機和雲端都找不到的張數
  static const photosFolderTrashed = 'photos_folder_trashed'; // 雲端的照片資料夾在垃圾桶裡(設定頁提示使用者還原)
  static const currentBaby = 'current_baby';
  static const babySeqMax = 'baby_seq_max';
  static const policyAck = 'policy_ack';
  static const pickerApplyMs = 'picker_apply_ms'; // 捲動選單放手後幾毫秒選定(只存在這支手機,不匯出、不同步)
  static const pickerIdleMs = 'picker_idle_ms'; // 捲動選單沒動幾毫秒選定(同上)

  /// 這支手機上的資料屬於哪個 Google 帳號(sub)與它的 Email。其他帳號不能登入(Services._checkAccount)。
  static const dataOwner = 'data_owner';
  static const dataOwnerEmail = 'data_owner_email';

  /// 主動登出、正在清除手機上的資料(Services.signOutAndClear);中途被關掉,下次開 App 接著清。
  static const clearing = 'clearing_account';
}

FeedRecord recordFromRow(RecordRow row) => FeedRecord(
      id: row.id,
      babySeq: row.babySeq,
      timeUtcMs: row.timeUtc,
      tzOffsetMinutes: row.tzOffset,
      foodId: row.foodId,
      preparedCenti: row.preparedCenti,
      preparedUnitId: row.preparedUnitId,
      eatenCenti: row.eatenCenti,
      eatenUnitId: row.eatenUnitId,
      allergy: Allergy.fromCode(row.allergy),
      reaction: Reaction.fromCode(row.reaction),
      digestive: Digestive.fromCode(row.digestive),
      note: row.note,
      photoIds: row.photoIds.isEmpty ? const [] : row.photoIds.split(','),
      createdAtMs: row.createdAt,
      updatedAtMs: row.updatedAt,
    );

/// 本機資料的讀寫都經過這裡。
class Store {
  Store(this.db, {this.clockDir});

  final AppDb db;

  /// 放伺服器時間([noteServerTime])的資料夾:不備份的資料夾(App 用 Diagnostics.noBackupDir)。
  /// 沒給(測試)就只記在記憶體裡。
  String? clockDir;

  int _now() => TimeRules.now().toUtc().millisecondsSinceEpoch;

  // ── 設定 ────────────────────────────────────────────────

  Future<String?> getSetting(String key) async =>
      (await (db.select(db.settings)..where((s) => s.key.equals(key))).getSingleOrNull())?.value;

  /// 存一個設定;null 是刪掉。
  ///
  /// 值沒變就不寫:每次寫入都會讓監看設定的畫面全部重算(AppGate、設定頁),而同步、每日檢查會一直
  /// 記下很少變的東西。讀和寫在同一個交易裡,較晚的呼叫不會因為較早的那個被略過。
  Future<void> setSetting(String key, String? value) => db.transaction(() async {
        if (await getSetting(key) == value) return;
        if (value == null) {
          await (db.delete(db.settings)..where((s) => s.key.equals(key))).go();
        } else {
          await db.into(db.settings).insertOnConflictUpdate(SettingsCompanion.insert(key: key, value: value));
        }
      });

  Stream<Map<String, String>> watchSettings() =>
      db.select(db.settings).watch().map((rows) => {for (final r in rows) r.key: r.value});

  Future<Map<String, String>> allSettings() async =>
      {for (final r in await db.select(db.settings).get()) r.key: r.value};

  // ── 伺服器的時間 ─────────────────────────────────────────

  /// 伺服器的時間讀到之後,這麼久內拿來校正這支手機的時鐘:每日檢查每天開 App 時都會再讀一次。
  /// 更久的話,手機的時鐘可能已經被改過了。
  static const serverClockTrusted = Duration(days: 3);

  ({int server, int local})? _clockInMemory;

  /// 這支手機自己的事,不跟著備份到別支手機,所以放不備份的資料夾,不放資料庫。
  File? get _clockFile => clockDir == null ? null : File(p.join(clockDir!, 'server_clock.json'));

  /// 每日檢查讀到的伺服器時間,和那一刻這支手機的時間一起記下。
  Future<void> noteServerTime(DateTime server) async {
    final reading = (server: server.millisecondsSinceEpoch, local: DateTime.now().millisecondsSinceEpoch);
    final f = _clockFile;
    if (f == null) {
      _clockInMemory = reading;
      return;
    }
    await f.parent.create(recursive: true);
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode({'server': reading.server, 'local': reading.local}), flush: true);
    await tmp.rename(f.path);
  }

  /// 主動登出清資料時:忘掉記下的伺服器時間。
  Future<void> forgetServerTime() async {
    _clockInMemory = null;
    final f = _clockFile;
    if (f == null) return;
    for (final gone in [f, File('${f.path}.tmp')]) {
      if (await gone.exists()) await gone.delete();
    }
  }

  Future<({int server, int local})?> _serverClock() async {
    final f = _clockFile;
    if (f == null) return _clockInMemory;
    try {
      final m = jsonDecode(await f.readAsString()) as Map;
      final server = m['server'], local = m['local'];
      return server is int && local is int ? (server: server, local: local) : null;
    } catch (_) {
      return null;
    }
  }

  /// 「現在」,判斷雲端的照片存了多久用(毫秒)。
  ///
  /// ★ 取這支手機的時鐘和伺服器時鐘換算的較早者:時鐘快了一個月的手機,會把別支手機剛上傳、紀錄還沒
  ///   同步過來的照片當成很久沒人用。伺服器的時鐘只能往後延,不能提早(錯的伺服器不能讓照片提早被清)。
  ///   最近沒讀到伺服器的時間,就只用手機的時鐘:丟進垃圾桶的照片之後還救得回來,有紀錄用到會自動還原。
  Future<int> cloudAgeNow() async {
    final local = DateTime.now().millisecondsSinceEpoch;
    final clock = await _serverClock();
    if (clock == null) return local;
    final since = local - clock.local;
    if (since <= -const Duration(hours: 1).inMilliseconds || since >= serverClockTrusted.inMilliseconds) return local;
    final byServer = local + clock.server - clock.local;
    return byServer < local ? byServer : local;
  }

  // ── 公用資料 ────────────────────────────────────────────

  Future<DatasetEnvelope?> getDataset(String name) async {
    final row = await (db.select(db.datasets)..where((d) => d.name.equals(name))).getSingleOrNull();
    if (row == null) return null;
    return DatasetEnvelope(
        name: row.name, version: row.version, formatVersion: row.formatVersion,
        content: (jsonDecode(row.content) as Map).cast<String, dynamic>());
  }

  Future<void> putDataset(DatasetEnvelope env) => db.into(db.datasets).insertOnConflictUpdate(DatasetsCompanion.insert(
      name: env.name, version: env.version, formatVersion: env.formatVersion, content: jsonEncode(env.content)));

  Stream<void> watchDatasets() => db.select(db.datasets).watch().map((_) {});

  // ── 寶寶 ────────────────────────────────────────────────

  Stream<List<Baby>> watchBabies() => (db.select(db.babies)
        ..where((b) => b.deleted.equals(false))
        ..orderBy([(b) => OrderingTerm.asc(b.seq)]))
      .watch()
      .map((rows) => [for (final r in rows) Baby(seq: r.seq, name: r.name, createdAt: r.createdAt)]);

  Future<List<Baby>> babies() => watchBabies().first;

  /// 名稱最多 20 字、不可重複、最多 8 個寶寶。
  Future<String> _checkName(String raw, {int? exceptSeq}) async {
    final name = raw.trim();
    if (name.isEmpty) throw const InputProblem('請輸入寶寶名稱');
    if (charCount(name) > Limits.babyNameMaxChars) {
      throw const InputProblem('名稱最多 ${Limits.babyNameMaxChars} 個字');
    }
    final same = (await babies()).where((b) => b.name == name && b.seq != exceptSeq);
    if (same.isNotEmpty) throw const InputProblem('已經有同名的寶寶了，要的話可以加上編號');
    return name;
  }

  Future<Baby> addBaby(String rawName) async {
    final name = await _checkName(rawName);
    return db.transaction(() async {
      if ((await babies()).length >= Limits.maxBabies) {
        throw const InputProblem('最多只能記錄 ${Limits.maxBabies} 個寶寶');
      }
      final seq = await _nextBabySeq();
      final now = _now();
      await db.into(db.babies).insert(BabiesCompanion.insert(
          seq: Value(seq), name: name, createdAt: now, updatedAt: now, dirty: const Value(true)));
      await setSetting(Keys.babySeqMax, '$seq');
      return Baby(seq: seq, name: name, createdAt: now);
    });
  }

  /// 下一個沒用過的序號:刪除後不重複使用。
  Future<int> _nextBabySeq() async {
    final maxRow = await (db.selectOnly(db.babies)..addColumns([db.babies.seq.max()])).getSingle();
    final inTable = maxRow.read(db.babies.seq.max()) ?? 0;
    final remembered = int.tryParse(await getSetting(Keys.babySeqMax) ?? '') ?? 0;
    return (inTable > remembered ? inTable : remembered) + 1;
  }

  Future<void> renameBaby(int seq, String rawName) async {
    final name = await _checkName(rawName, exceptSeq: seq);
    await (db.update(db.babies)..where((b) => b.seq.equals(seq)))
        .write(BabiesCompanion(name: Value(name), updatedAt: Value(_now()), dirty: const Value(true)));
  }

  /// 有開雲端同步時改名:改名就是另一個寶寶。建立新名字的寶寶,把紀錄複製一份
  /// (新的紀錄編號、新的照片編號,視為剛新增),原本的寶寶與紀錄都不動。
  /// 回傳新寶寶,以及每張照片的(舊照片編號, 新照片編號, 新紀錄編號),照片檔由呼叫端複製。
  /// 同步來的資料可能一天超過 10 筆,複製時不檢查每日上限(比照同步與匯入)。
  Future<(Baby, List<(String, String, String)>)> copyBaby(int fromSeq, String rawName) => db.transaction(() async {
        final baby = await addBaby(rawName);
        final rows = await _live(fromSeq).get();
        final now = _now();
        final photos = <(String, String, String)>[];
        for (final r in rows) {
          final id = newId();
          final newPhotos = <String>[];
          for (final ph in r.photoIds.isEmpty ? const <String>[] : r.photoIds.split(',')) {
            final np = newId();
            newPhotos.add(np);
            photos.add((ph, np, id));
          }
          await db.into(db.records).insert(r.copyWith(
              id: id,
              babySeq: baby.seq,
              photoIds: newPhotos.join(','),
              createdAt: now,
              updatedAt: now,
              dirty: true,
              cloudUpdatedAt: const Value(null)));
        }
        return (baby, photos);
      });

  /// 刪除寶寶:紀錄與照片一併刪除(呼叫端負責先刪雲端的資料與照片檔)。寶寶留一筆刪除標記,
  /// 有開同步時讓其他手機也知道。
  Future<List<String>> deleteBabyLocal(int seq) => db.transaction(() async {
        final photoIds = <String>[];
        final rows = await (db.select(db.records)..where((r) => r.babySeq.equals(seq))).get();
        for (final r in rows) {
          if (r.photoIds.isNotEmpty) photoIds.addAll(r.photoIds.split(','));
        }
        await (db.delete(db.records)..where((r) => r.babySeq.equals(seq))).go();
        await (db.delete(db.photos)..where((p) => p.id.isIn(photoIds))).go();
        await (db.update(db.babies)..where((b) => b.seq.equals(seq)))
            .write(BabiesCompanion(deleted: const Value(true), updatedAt: Value(_now()), dirty: const Value(true)));
        if (await getSetting(Keys.currentBaby) == '$seq') await setSetting(Keys.currentBaby, null);
        return photoIds;
      });

  // ── 紀錄 ────────────────────────────────────────────────

  SimpleSelectStatement<$RecordsTable, RecordRow> _live(int babySeq) =>
      db.select(db.records)..where((r) => r.babySeq.equals(babySeq) & r.deleted.equals(false));

  Stream<List<FeedRecord>> watchAll(int babySeq) =>
      (_live(babySeq)..orderBy([(r) => OrderingTerm.asc(r.timeUtc)])).watch().map((rows) => rows.map(recordFromRow).toList());

  Stream<List<FeedRecord>> watchMonth(int babySeq, int year, int month) {
    final prefix = '${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-';
    return (_live(babySeq)
          ..where((r) => r.localDay.like('$prefix%'))
          ..orderBy([(r) => OrderingTerm.asc(r.timeUtc)]))
        .watch()
        .map((rows) => rows.map(recordFromRow).toList());
  }

  Stream<List<FeedRecord>> watchDay(int babySeq, Day day) => (_live(babySeq)
        ..where((r) => r.localDay.equals('$day'))
        ..orderBy([(r) => OrderingTerm.asc(r.timeUtc)]))
      .watch()
      .map((rows) => rows.map(recordFromRow).toList());

  Future<FeedRecord?> record(String id) async {
    final row = await (db.select(db.records)..where((r) => r.id.equals(id) & r.deleted.equals(false))).getSingleOrNull();
    return row == null ? null : recordFromRow(row);
  }

  /// 還有紀錄在用的照片:照片編號 → 紀錄編號。
  Future<Map<String, String>> photosInUse() async {
    final rows = await (db.select(db.records)..where((r) => r.deleted.equals(false) & r.photoIds.equals('').not())).get();
    return {for (final r in rows) for (final id in r.photoIds.split(',')) id: r.id};
  }

  Future<int> countOnDay(int babySeq, Day day, {String? exceptId}) async {
    final rows = await (_live(babySeq)..where((r) => r.localDay.equals('$day'))).get();
    return rows.where((r) => r.id != exceptId).length;
  }

  /// 新增或修改一筆紀錄。檢查:分組/食材必選(畫面先擋)、目標日期已滿 10 筆就報錯。
  ///
  /// 回傳 true:修改的時候,這筆紀錄已經在另一支手機上刪除,用剛剛的內容存回來了
  /// (使用者剛輸入的內容不能悄悄消失)。
  ///
  /// [basedOn]:使用者是從哪個內容開始改的。改的時候,另一支手機的新版本可能已經同步進來:照樣存,
  /// 但是標成「沒看過雲端那一版」([unseenVersion]),下次同步會當成衝突問使用者,不會直接蓋掉雲端的。
  Future<bool> saveRecord(FeedRecord r, {required bool isNew, FeedRecord? basedOn}) async {
    if (await countOnDay(r.babySeq, r.day, exceptId: isNew ? null : r.id) >= Limits.recordsPerDay) {
      throw const InputProblem('這一天已經有 ${Limits.recordsPerDay} 筆紀錄了');
    }
    if (charCount(r.note) > Limits.noteMaxChars) {
      throw const InputProblem('備註最多 ${Limits.noteMaxChars} 個字');
    }
    final now = _now();
    final companion = RecordsCompanion(
      id: Value(r.id),
      babySeq: Value(r.babySeq),
      timeUtc: Value(r.timeUtcMs),
      tzOffset: Value(r.tzOffsetMinutes),
      localDay: Value('${r.day}'),
      foodId: Value(r.foodId),
      preparedCenti: Value(r.preparedCenti),
      preparedUnitId: Value(r.preparedUnitId),
      eatenCenti: Value(r.eatenCenti),
      eatenUnitId: Value(r.eatenUnitId),
      allergy: Value(r.allergy?.code),
      reaction: Value(r.reaction?.code),
      digestive: Value(r.digestive?.code),
      note: Value(r.note),
      photoIds: Value(r.photoIds.join(',')),
      updatedAt: Value(now),
      dirty: const Value(true),
    );
    if (isNew) {
      await db.into(db.records).insert(companion.copyWith(createdAt: Value(now)));
      return false;
    }
    return db.transaction(() async {
      final before = await (db.select(db.records)..where((x) => x.id.equals(r.id))).getSingleOrNull();
      if (before == null) throw const InputProblem('這個寶寶已經在另一支手機上刪除，沒有儲存');
      final unseen = basedOn != null && !before.deleted && !ExportFormat.sameContent(recordFromRow(before), basedOn);
      await (db.update(db.records)..where((x) => x.id.equals(r.id))).write(companion.copyWith(
          deleted: const Value(false), cloudUpdatedAt: unseen ? const Value(unseenVersion) : const Value.absent()));
      return before.deleted;
    });
  }

  /// 紀錄的 cloudUpdatedAt 是這個值:手機上的修改不是從雲端現在那一版改來的。
  static const unseenVersion = -1;

  /// 刪除用標記(避免同步後「復活」),照片另外處理。
  Future<void> deleteRecord(String id) => (db.update(db.records)..where((r) => r.id.equals(id))).write(
      RecordsCompanion(deleted: const Value(true), updatedAt: Value(_now()), dirty: const Value(true), photoIds: const Value('')));

  // ── 統計用的數量 ────────────────────────────────────────

  Future<Map<String, int>> counts() async {
    final babiesCount = (await babies()).length;
    final records = await (db.select(db.records)..where((r) => r.deleted.equals(false))).get();
    final photos = await db.select(db.photos).get();
    return {
      'babies': babiesCount,
      'records': records.length,
      'photos': photos.where((p) => !p.deleteFromCloud).length,
      'pending_records': records.where((r) => r.dirty).length,
      'pending_photos': photos.where((p) => p.hasLocal && p.cloudFileId == null).length,
    };
  }
}
