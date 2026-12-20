import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:drift/drift.dart' show Value;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/constants.dart';
import '../core/log.dart';
import '../core/text.dart';
import '../core/time.dart';
import '../data/database.dart';
import '../data/store.dart';
import '../domain/record.dart';
import 'api_client.dart';
import 'cache_leftovers.dart';
import 'drive_store.dart';
import 'export_crypto.dart';
import 'export_format.dart';
import 'export_keys.dart';
import 'photo_service.dart';

class ImportProblem implements Exception {
  const ImportProblem(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 同名寶寶的狀況。
class BabyMatch {
  BabyMatch({required this.file, required this.localSeq, required this.conflict});

  final ParsedBaby file;

  /// 手機上同名的寶寶(沒有的話 null:匯入時建立新寶寶)。
  final int? localSeq;

  /// 直接用匯入檔取代,會讓手機上的東西不見或被改掉。
  final bool conflict;
}

class ImportPlan {
  ImportPlan({required this.dir, required this.parsed, required this.matches, required this.header});

  final Directory dir;
  final ParsedExport parsed;
  final List<BabyMatch> matches;

  /// 加密匯出檔的檔頭;不加密的匯出檔沒有(null)。
  final MffHeader? header;

  List<BabyMatch> get conflicts => matches.where((m) => m.conflict).toList();
}

class ImportSummary {
  const ImportSummary({required this.babies, required this.records, required this.skipped});

  final int babies;
  final int records;
  final int skipped;
}

/// 選到的檔案是哪一種:加密的匯出檔(開頭是 MAMAFF 的檔頭)、不加密的匯出檔(zip)、其他。
enum ImportKind { encrypted, plain, other }

/// 匯入。檢查有固定的順序,
/// 任何一步不通過,整份不匯入,並說明原因。
///
/// 不加密的匯出檔(zip,沒有檔頭)只在呼叫的一方明確說使用者確認過([prepare] 的 plainApproved)時才收;
/// 不用登入、不找金鑰,解開之後的檢查與加密檔完全相同。
class ImportService {
  ImportService({required this.store, required this.photos, required this.api, required this.appVersion, this.freeBytes});

  final Store store;
  final PhotoService photos;
  final ApiClient api;
  final String Function() appVersion;

  /// 手機的可用空間(位元組);讀不到回 null。
  final Future<int?> Function()? freeBytes;

  /// 匯入之後手機上至少要留下的空間(資料庫與其他東西要用)。
  static const keepFree = 100 * 1024 * 1024;

  static const tooBig = '檔案太大，無法匯入。';
  static const noRoom = '手機的空間不足，請先騰出空間再試。';

  /// 這次最多可以解開多少:可用空間減 [keepFree]。讀不到可用空間時是 null(只靠固定的上限與手機寫不進去時停)。
  Future<int?> _roomToUnpack() async {
    try {
      final free = await freeBytes?.call();
      return free == null ? null : max(0, free - keepFree);
    } catch (e) {
      AppLog.warn('import.free_room_unknown', {'type': e.runtimeType.toString()});
      return null;
    }
  }

  static int _cmp(String a, String b) {
    List<int> parts(String v) => v.split('.').map((x) => int.tryParse(x) ?? 0).toList();
    final x = parts(a), y = parts(b);
    for (var i = 0; i < 3; i++) {
      final d = (i < x.length ? x[i] : 0) - (i < y.length ? y[i] : 0);
      if (d != 0) return d;
    }
    return 0;
  }

  /// zip 本身壞了、解不開或內容和宣告的不符。
  static const broken = '檔案損壞或內容不完整，無法匯入。';

  /// 解開的內容比 zip 宣告的多,或超過上限:停下來,不再寫。
  static const incomplete = '檔案內容不完整，無法匯入。';

  /// zip 裡最多幾個項目(每一項都算)。
  static const entriesMax = 100000;

  /// 解開後全部加起來的上限。
  static const unpackedMax = 4 * 1024 * 1024 * 1024;

  /// data.json 的上限(整份讀進記憶體)。
  @visibleForTesting
  static int dataJsonMax = 64 * 1024 * 1024;

  /// 解開一項寫到 [out],邊寫邊數,超過 [most] 位元組就停,說 [over]。回傳寫了多少。
  /// zip 函式庫本身也不讓一項解出比宣告的大小更多的內容(ArchiveLimitException):說 [incomplete]。
  static int _unpack(ArchiveFile entry, OutputStream out, int most, {required String over}) {
    final counted = _Counted(out, most);
    try {
      entry.writeContent(counted);
    } on ArchiveLimitException {
      throw ImportProblem(counted.exceeded ? over : incomplete);
    } on FormatException {
      throw ImportProblem(counted.exceeded ? over : broken);
    }
    if (counted.exceeded) throw ImportProblem(over);
    return counted.written;
  }

  /// 不加密的匯出檔需要先確認(對話框);沒有確認就匯入時的訊息。
  static const plainNotApproved = '這是不加密的匯出檔，需要先確認才能匯入';

  /// 看檔案的開頭:讀得到匯出檔的檔頭是加密的,zip 的開頭是不加密的,其他的交給 [checkFile] 拒絕。
  Future<ImportKind> kindOf(File file) async {
    if (await MffCrypto.readHeader(file) != null) return ImportKind.encrypted;
    final raf = await file.open();
    try {
      final head = await raf.read(4);
      if (head.length == 4 && head[0] == 0x50 && head[1] == 0x4b && head[2] == 0x03 && head[3] == 0x04) return ImportKind.plain;
    } finally {
      await raf.close();
    }
    return ImportKind.other;
  }

  /// 第 1~2 步:不用登入就能檢查的部分。
  Future<MffHeader> checkFile(File file) async {
    final parsed = await MffCrypto.readHeader(file);
    if (parsed == null) throw const ImportProblem('這不是媽媽記副食品的匯出檔。');
    final header = parsed.$1;
    if (_cmp(header.appVersion, appVersion()) > 0) {
      throw const ImportProblem('這個檔案是用較新版本的 App 匯出的，請先更新 App 再匯入。');
    }
    if (header.cipher != MffCrypto.cipherName) throw const ImportProblem('檔案損壞或被修改過，無法匯入。');
    return header;
  }

  /// 第 3~7 步:找金鑰、解密、解壓縮、(必要時)轉換格式、檢查內容。
  ///
  /// 不加密的匯出檔:[plainApproved] 不是 true 就拒絕([plainNotApproved]);確認過的不用 [cloud]
  /// (不用登入),直接從解壓縮開始。加密的匯出檔一定要給 [cloud]。
  Future<ImportPlan> prepare(File file, CloudStore? cloud, {bool plainApproved = false, void Function(String step)? progress}) async {
    final plain = await kindOf(file) == ImportKind.plain;
    if (plain && !plainApproved) throw const ImportProblem(plainNotApproved);
    final header = plain ? null : await checkFile(file);
    final dir = Directory(p.join((await getTemporaryDirectory()).path, '${CacheLeftovers.importPrefix}${DateTime.now().millisecondsSinceEpoch}'));
    await dir.create(recursive: true);
    try {
      final File zip;
      if (header == null) {
        zip = file; // 使用者選的檔案本身:讀完不能刪(選擇器複製的那一份由呼叫的一方處理)
      } else {
        if (cloud == null) throw const ImportProblem('請用匯出這個檔案時的 Google 帳號登入，才能匯入。');
        progress?.call('讀取金鑰');
        ExportKey? key;
        try {
          key = await ExportKeys(cloud).find(header.keyId);
        } on CloudError catch (e) {
          throw ImportProblem(e.message);
        }
        if (key == null) throw const ImportProblem('請用匯出這個檔案時的 Google 帳號登入，才能匯入。');

        progress?.call('解密');
        zip = File(p.join(dir.path, 'data.zip'));
        try {
          await MffCrypto.decryptFile(mff: file, out: zip, key: key.bytes);
        } on MffCorrupted {
          throw const ImportProblem('檔案損壞或被修改過，無法匯入。');
        }
      }

      progress?.call('檢查內容');
      final ParsedExport parsed;
      final input = InputFileStream(zip.path);
      try {
        final Archive archive;
        try {
          // verify:每一項都核對 CRC,結構不對的 zip 直接丟例外,不會默默略過。
          archive = ZipDecoder().decodeStream(input, verify: true);
        } on FormatException {
          throw const ImportProblem(broken);
        }
        // 安全檢查:路徑不能跳出資料夾、不能有絕對路徑;只能有 data.json 與 photos/{UUID}.jpg;
        // 解開後的大小不能超過手機可用空間(這裡另外設一個保守的上限)。先看 zip 宣告的大小擋掉明顯太大的,
        // 解開時再數實際寫出的位元組([_unpack]):宣告的大小可以造假。
        // 項目數有固定的上限(每一項都算,包含下面略過的與 0 位元組的):只列清單還沒解開任何東西。
        if (archive.length > entriesMax) throw const ImportProblem(incomplete);
        var total = 0;
        for (final entry in archive) {
          final name = entry.name;
          // Mac 的 Finder 壓縮時替每個檔多放一個 __MACOSX/._<檔名>:不解開、也不當成照片。
          // 資料夾項目 photos/ 也是 Finder 會放的,本身沒有內容。
          if (name.startsWith('__MACOSX/') || (!entry.isFile && name == 'photos/')) continue;
          final ok = name == 'data.json' || RegExp(r'^photos/[0-9a-f\-]{36}\.jpg$').hasMatch(name);
          if (!entry.isFile || !ok || p.isAbsolute(name) || name.contains('..')) {
            throw const ImportProblem('檔案損壞或被修改過，無法匯入。');
          }
          total += entry.size;
        }
        if (total > unpackedMax) throw const ImportProblem(tooBig);
        final room = await _roomToUnpack();
        if (room != null && total > room) throw const ImportProblem(noRoom);
        final most = room == null ? unpackedMax : min(unpackedMax, room);
        final overMost = room != null && room < unpackedMax ? noRoom : tooBig;
        final dataEntry = archive.findFile('data.json');
        if (dataEntry == null) throw const ImportProblem('檔案損壞或被修改過，無法匯入。');
        if (dataEntry.size > dataJsonMax) throw const ImportProblem(tooBig);
        final dataBytes = OutputMemoryStream();
        var written = _unpack(dataEntry, dataBytes, min(dataJsonMax, most), over: tooBig);
        final Map<String, Object?> data;
        try {
          data = (jsonDecode(utf8.decode(dataBytes.getBytes())) as Map).cast<String, Object?>();
        } on FormatException {
          throw const ImportProblem(broken);
        } on TypeError {
          throw const ImportProblem(broken);
        }

        parsed = await upgradeAndParse(data, progress: progress);
        for (final id in parsed.photoIds) {
          if (archive.findFile('photos/$id.jpg') == null) throw const ImportProblem('檔案損壞或被修改過，無法匯入。');
        }
        final photoEntries = archive.where((e) => e.isFile && e.name.startsWith('photos/')).length;
        if (photoEntries != parsed.photoIds.length) throw const ImportProblem('檔案損壞或被修改過，無法匯入。');
        for (final id in parsed.photoIds) {
          final out = OutputFileStream(p.join(dir.path, '$id.jpg'));
          try {
            written += _unpack(archive.findFile('photos/$id.jpg')!, out, most - written, over: overMost);
          } finally {
            await out.close();
          }
        }
        await archive.clear();
      } finally {
        await input.close();
      }
      if (header != null) await zip.delete(); // 解密出來的暫存

      final matches = await _match(parsed);
      final localNames = {for (final b in await store.babies()) b.name};
      final newOnes = matches.where((m) => m.localSeq == null).length;
      if (localNames.length + newOnes > Limits.maxBabies) {
        throw const ImportProblem('匯入後寶寶會超過 ${Limits.maxBabies} 個，不能匯入。');
      }
      AppLog.info('import.prepared', {'babies': parsed.babies.length, 'conflicts': matches.where((m) => m.conflict).length});
      return ImportPlan(dir: dir, parsed: parsed, matches: matches, header: header);
    } catch (_) {
      if (await dir.exists()) await dir.delete(recursive: true);
      rethrow;
    }
  }

  /// 同名寶寶的「資料衝突」:① 手機上有、匯入檔裡沒有的紀錄,
  /// 或 ② 同一筆紀錄兩邊內容不同(包含手機上已經刪除、匯入檔裡還在的)。
  Future<List<BabyMatch>> _match(ParsedExport parsed) async {
    final db = store.db;
    final babies = await store.babies();
    final out = <BabyMatch>[];
    for (final fb in parsed.babies) {
      final local = babies.where((b) => b.name == fb.name).firstOrNull;
      if (local == null) {
        out.add(BabyMatch(file: fb, localSeq: null, conflict: false));
        continue;
      }
      final rows = await (db.select(db.records)..where((r) => r.babySeq.equals(local.seq))).get();
      final fileById = {for (final r in fb.records) r.id: r};
      var conflict = false;
      for (final row in rows) {
        final f = fileById[row.id];
        if (row.deleted) {
          if (f != null) conflict = true;
          continue;
        }
        if (f == null) {
          conflict = true;
        } else if (jsonEncode(ExportFormat.encodeRecord(recordFromRow(row), photosAsPaths: true)) !=
            jsonEncode(ExportFormat.encodeRecord(f, photosAsPaths: true))) {
          conflict = true;
        }
        if (conflict) break;
      }
      out.add(BabyMatch(file: fb, localSeq: local.seq, conflict: conflict));
    }
    return out;
  }

  /// 第 10 步:寫入資料、套用設定。replace[name] = true 表示那個同名寶寶要取代。
  /// 匯入的紀錄視為剛修改(之後開同步時會走第一次同步的流程)。
  /// 畫面測試用:寫入資料之前先等這個(模擬寫入要花一段時間)。
  @visibleForTesting
  Future<void> Function()? debugBeforeApply;

  Future<ImportSummary> apply(ImportPlan plan, Map<String, bool> replace) async {
    await debugBeforeApply?.call();
    final db = store.db;
    final now = TimeRules.now().toUtc().millisecondsSinceEpoch;
    final owner = {for (final r in await db.select(db.records).get()) r.id: r.babySeq};
    final chosen = <(BabyMatch, List<FeedRecord>)>[];
    final photoIds = <String>{};
    var records = 0, skipped = 0;
    for (final m in plan.matches) {
      if (m.conflict && replace[m.file.name] != true) {
        skipped++;
        continue;
      }
      final list = <FeedRecord>[];
      for (final r in m.file.records) {
        // 同一個編號在手機上屬於另一個寶寶(匯出之後改過名字):改名就是另一個寶寶,
        // 匯入的要用新的編號,不能把那個寶寶的紀錄搬走。
        final taken = owner.containsKey(r.id) && owner[r.id] != m.localSeq;
        final photoOf = {for (final ph in r.photoIds) ph: taken ? newId() : ph};
        list.add(taken ? _withNewIds(r, photoOf.values.toList()) : r);
        for (final MapEntry(key: from, value: to) in photoOf.entries) {
          // 照片檔先寫好,再寫紀錄:中途被關掉或寫不進去時,不會有紀錄卻沒有照片。
          await photos.writeImported(to, await File(p.join(plan.dir.path, '$from.jpg')).readAsBytes());
          photoIds.add(to);
        }
      }
      chosen.add((m, list));
      records += list.length;
    }
    final replacedPhotos = <String>{};
    await db.transaction(() async {
      for (final (m, list) in chosen) {
        final seq = m.localSeq ?? (await store.addBaby(m.file.name)).seq;
        if (m.conflict) {
          // 取代:不做整合,手機上這個寶寶的紀錄全部換成匯入檔的。
          final old = await (db.select(db.records)..where((r) => r.babySeq.equals(seq))).get();
          replacedPhotos.addAll([for (final r in old) if (r.photoIds.isNotEmpty) ...r.photoIds.split(',')]);
          await (db.update(db.records)..where((r) => r.babySeq.equals(seq)))
              .write(RecordsCompanion(deleted: const Value(true), dirty: const Value(true), updatedAt: Value(now), photoIds: const Value('')));
        }
        for (final r in list) {
          await db.into(db.records).insertOnConflictUpdate(_row(r, seq, now));
          for (final ph in r.photoIds) {
            await photos.registerImported(ph, r.id);
          }
        }
      }
      await store.setSetting(Keys.weekStart, plan.parsed.weekStart);
      await store.setSetting(Keys.theme, plan.parsed.theme);
    });
    await photos.markUnseen(photoIds);
    // 交易成功之後才刪被取代的舊照片(交易失敗時,舊紀錄還用得到它們)。
    // ★ 只刪沒有紀錄在用的:匯入檔裡多半就是同一批照片。
    final used = await store.photosInUse();
    for (final id in replacedPhotos.where((id) => !used.containsKey(id))) {
      await photos.remove(id);
    }
    // 匯入後顯示序號最小的寶寶(序號 1 可能已經刪掉、不再使用)。
    final all = await store.babies();
    if (all.isNotEmpty) await store.setSetting(Keys.currentBaby, '${all.first.seq}');
    AppLog.info('import.done', {'babies': chosen.length, 'records': records, 'skipped': skipped});
    return ImportSummary(babies: chosen.length, records: records, skipped: skipped);
  }

  static FeedRecord _withNewIds(FeedRecord r, List<String> photoIds) => FeedRecord(
        id: newId(),
        babySeq: r.babySeq,
        timeUtcMs: r.timeUtcMs,
        tzOffsetMinutes: r.tzOffsetMinutes,
        foodId: r.foodId,
        preparedCenti: r.preparedCenti,
        preparedUnitId: r.preparedUnitId,
        eatenCenti: r.eatenCenti,
        eatenUnitId: r.eatenUnitId,
        allergy: r.allergy,
        reaction: r.reaction,
        digestive: r.digestive,
        note: r.note,
        photoIds: photoIds,
        createdAtMs: r.createdAtMs,
        updatedAtMs: r.updatedAtMs,
      );

  RecordsCompanion _row(FeedRecord r, int seq, int now) => RecordsCompanion.insert(
        id: r.id,
        babySeq: seq,
        timeUtc: r.timeUtcMs,
        tzOffset: r.tzOffsetMinutes,
        localDay: '${TimeRules.localDay(r.timeUtcMs, r.tzOffsetMinutes)}',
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
        updatedAt: now,
        deleted: const Value(false),
        dirty: const Value(true),
        cloudUpdatedAt: const Value(null),
      );

  Future<void> cleanup(ImportPlan plan) async {
    if (await plan.dir.exists()) await plan.dir.delete(recursive: true);
  }

  /// 匯入的第 6、7 步:格式版本比這支 App 舊就只把 data.json 送後端逐版轉換(需登入,每人每天 5 次),
  /// 再檢查型別、允許的值、寶寶名稱不重複等。
  @visibleForTesting
  Future<ParsedExport> upgradeAndParse(Map<String, Object?> data, {void Function(String)? progress}) async {
    // 第 6 步:格式版本比這支 App 舊 → 只把 data.json 送後端逐版轉換(需登入,每人每天 5 次)。
    final fv = data['format_version'];
    if (fv is! int) throw const ImportProblem('檔案損壞或被修改過，無法匯入。');
    if (fv > ExportFormat.version) throw const ImportProblem('這個檔案是用較新版本的 App 匯出的，請先更新 App 再匯入。');
    if (fv < ExportFormat.version) {
      progress?.call('轉換舊格式');
      try {
        final res = await api.convert(data);
        if ((res['missing'] as List? ?? const []).isNotEmpty) {
          // 目前沒有這種欄位;以後有了再做補資料的介面。
          throw const ImportProblem('這個檔案缺少新版需要的資料，請更新 App 後再試。');
        }
        data = (res['data'] as Map).cast<String, Object?>();
      } on ApiError catch (e) {
        throw ImportProblem(e.isDailyLimit ? '今天的格式轉換次數已經用完，請明天再試。' : e.message);
      }
    }

    // 第 7 步:型別、允許的值、寶寶名稱不重複、照片都在、寶寶總數不超過 8 個。
    final ParsedExport parsed;
    try {
      parsed = ExportFormat.parse(data);
    } on FormatException catch (e) {
      throw ImportProblem('檔案的內容不符合格式：${e.message}');
    }
    return parsed;
  }
}

/// 數寫出了多少位元組,超過上限就丟 [ArchiveLimitException](zip 函式庫一定會把它往外丟,不會吞掉)。
class _Counted extends OutputStream {
  _Counted(this.output, this.max) : super(byteOrder: output.byteOrder);

  final OutputStream output;
  final int max;
  int written = 0;
  bool exceeded = false;

  void _add(int n) {
    written += n;
    if (written > max) {
      exceeded = true;
      throw ArchiveLimitException('more than $max bytes');
    }
  }

  @override
  int get length => output.length;

  @override
  void open() => output.open();

  @override
  Future<void> close() => output.close();

  @override
  void closeSync() => output.closeSync();

  @override
  bool get isOpen => output.isOpen;

  @override
  void clear() => output.clear();

  @override
  void flush() => output.flush();

  @override
  void writeByte(int value) {
    _add(1);
    output.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    _add(length ?? bytes.length);
    output.writeBytes(bytes, length: length);
  }

  @override
  void writeStream(InputStream stream) {
    _add(stream.length);
    output.writeStream(stream);
  }

  @override
  void writeBackReference(int distance, int count) {
    _add(count);
    output.writeBackReference(distance, count);
  }

  @override
  Uint8List subset(int start, [int? end]) => output.subset(start, end);
}
