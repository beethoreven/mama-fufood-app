import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/constants.dart';
import '../core/log.dart';
import '../core/parallel.dart';
import '../core/time.dart';
import '../data/store.dart';
import 'cache_leftovers.dart';
import 'drive_store.dart';
import 'drive_transfer.dart';
import 'export_crypto.dart';
import 'export_format.dart';
import 'export_keys.dart';
import 'photo_service.dart';

class ExportProblem implements Exception {
  const ExportProblem(this.message);

  final String message;

  @override
  String toString() => message;
}

class ExportResult {
  const ExportResult({required this.fileName, required this.babies, required this.records, required this.photos});

  final String fileName;
  final int babies;
  final int records;
  final int photos;
}

/// 不加密匯出的結果。[missing]:只在雲端、這支手機拿不到,沒有放進去的照片張數。
class PlainExportResult {
  const PlainExportResult(
      {required this.fileName, required this.babies, required this.records, required this.photos, required this.missing});

  /// 建議的檔名(使用者在存檔畫面可以改)。
  final String fileName;
  final int babies;
  final int records;
  final int photos;
  final int missing;
}

/// 匯出:
/// 一個檔包含這支手機上的全部寶寶;整份加密(包含照片);存到使用者自己的雲端硬碟
/// 「媽媽記副食品」資料夾。沒有任何紀錄也可以匯出(裡面有設定)。
///
/// 另有不加密匯出([runPlain],畫面上不直接顯示的入口):同樣的內容不加密、不綁帳號,存到使用者選的位置;
/// 暫存的 zip 一律刪掉。App 只在這個入口寫出不加密的匯出檔。
class ExportService {
  ExportService({required this.store, required this.photos, required this.appVersion, this.patience = Patience.new});

  final Store store;
  final PhotoService photos;
  final String Function() appVersion;

  /// 每一步斷線時等多久、什麼時候放棄(測試會改短)。
  final Patience Function() patience;

  static const folder = ['媽媽記副食品'];

  /// 檔名不放寶寶名稱(外流時會洩漏名字),時間用手機當地時間。
  static String fileName(DateTime local) => '媽媽記副食品_匯出_${_stamp(local)}.mff';

  /// 不加密匯出的建議檔名:同樣的規則,標明「不加密」,副檔名是 .zip。
  static String plainFileName(DateTime local) => '媽媽記副食品_不加密_${_stamp(local)}.zip';

  static String _stamp(DateTime local) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}${two(local.month)}${two(local.day)}_${two(local.hour)}${two(local.minute)}${two(local.second)}';
  }

  /// 組出 data.json(不含已刪除的紀錄;不認得的食材或單位照樣匯出)。
  Future<Map<String, Object?>> buildData() async {
    final settings = await store.allSettings();
    final db = store.db;
    final babies = await (db.select(db.babies)
          ..where((b) => b.deleted.equals(false))
          ..orderBy([(b) => OrderingTerm.asc(b.seq)]))
        .get();
    final out = <Map<String, Object?>>[];
    for (final b in babies) {
      final rows = await (db.select(db.records)
            ..where((r) => r.babySeq.equals(b.seq) & r.deleted.equals(false))
            ..orderBy([(r) => OrderingTerm.asc(r.timeUtc)]))
          .get();
      out.add({
        'seq': b.seq,
        'name': b.name,
        'records': [for (final r in rows) ExportFormat.encodeRecord(recordFromRow(r), photosAsPaths: true)],
      });
    }
    return {
      'format_version': ExportFormat.version,
      'settings': {
        'week_start': settings[Keys.weekStart] == 'sunday' ? 'sunday' : 'monday',
        'theme': const ['light', 'system'].contains(settings[Keys.theme]) ? settings[Keys.theme] : 'dark',
      },
      'babies': out,
    };
  }

  /// 刪掉工作資料夾。刪不掉只記下來:匯出本身已經有結果(存好了也不能說成失敗);留下的在下次開 App 時
  /// 由 [CacheLeftovers.sweep] 清掉。
  static Future<void> _removeWorkDir(Directory tmp) async {
    try {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    } catch (e) {
      AppLog.warn('export.tmp_cleanup_failed', {'type': e.runtimeType.toString()});
    }
  }

  /// [file] 一段 1 MiB 讀出來(存檔外掛每一段要過一次 Android 的通道,檔案串流自己的 64 KB 會變成好幾千次)。
  static Stream<Uint8List> chunks(File file) async* {
    final raf = await file.open();
    try {
      while (true) {
        final chunk = await raf.read(1024 * 1024);
        if (chunk.isEmpty) break;
        yield chunk;
      }
    } finally {
      await raf.close();
    }
  }

  Future<Directory> _workDir() async {
    final tmp = Directory(p.join((await getTemporaryDirectory()).path, '${CacheLeftovers.exportPrefix}${DateTime.now().millisecondsSinceEpoch}'));
    await tmp.create(recursive: true);
    return tmp;
  }

  /// 只在雲端的照片估計的大小(長邊 1280、品質 80 的 JPEG 多半比這小)。
  static const _roughPhotoBytes = 600 * 1024;

  /// 不加密匯出製作時手機上大約需要的空間:暫存的 zip,加上存檔時覆蓋既有檔案的話,存檔外掛先另存的一份。
  /// 只在雲端的照片用 [_roughPhotoBytes] 估計。
  Future<int> roomNeededPlain() async {
    final data = await buildData();
    var bytes = 1024 * 1024 + utf8.encode(jsonEncode(data)).length;
    for (final id in _photoIdsOf(data)) {
      bytes += await photos.phoneBytes(id) ?? _roughPhotoBytes;
    }
    return 2 * bytes;
  }

  /// 要匯出的照片裡,手機上沒有(只在雲端)的張數。只看手機,不碰雲端。
  Future<int> cloudOnlyPhotos() async {
    var n = 0;
    for (final id in _photoIdsOf(await buildData())) {
      if (await photos.phoneBytes(id) == null) n++;
    }
    return n;
  }

  /// data.json 裡紀錄提到的照片(不重複)。
  static List<String> _photoIdsOf(Map<String, Object?> data) => {
        for (final b in data['babies'] as List)
          for (final r in (b as Map)['records'] as List)
            for (final path in (r as Map)['photos'] as List) _photoId(path as String),
      }.toList();

  /// 整理資料、收齊照片,做成匯出檔裡面的那個 zip(data.json 與 photos/{UUID}.jpg)。
  ///
  /// - [_Photos.all](一般匯出):任何一張照片拿不到,整份匯出失敗(備份要嘛完整、要嘛不做)。
  /// - [_Photos.reachable](不加密匯出,下載只在雲端的):這支手機拿不到的照片(沒登入、沒有權限、雲端找不到)
  ///   不放進去;斷線等到放棄、手機寫不進去等其他錯誤,一樣整份失敗。
  /// - [_Photos.phoneOnly](不加密匯出,只放手機上有的):完全不碰雲端,手機上沒有的不放進去。
  ///
  /// 沒放進去的照片也從 data.json 的紀錄裡拿掉:匯入時 data.json 提到的照片一定要在 zip 裡,不然整份不收。
  /// data.json 在照片之後才寫:要先知道哪些照片沒放進來。
  Future<_Packed> _pack(Directory tmp, {required _Photos mode, void Function(String step)? progress}) async {
    progress?.call('整理資料');
    final data = await buildData();
    // 不重複(格式上一張照片只屬於一筆紀錄,這裡再保險一次):同時下載同一張會寫同一個檔案。
    final photoIds = _photoIdsOf(data);
    final zipFile = File(p.join(tmp.path, 'data.zip'));
    final encoder = ZipFileEncoder()..create(zipFile.path);
    final missing = <String>{};
    var done = 0;
    void tell() => progress?.call('整理照片 $done／${photoIds.length}');
    final inTurn = OneAtATime();
    tell();
    try {
      // 照片只在雲端時先下載,斷線會等恢復再試。
      // 同時下載好幾張:一張才幾百 KB,一張接一張的話,時間大多花在等雲端回覆。
      await together(photoIds, TransferSpec.photosAtOnce, (id) async {
        void waiting() => progress?.call('網路中斷，等恢復後接著下載照片（已完成 $done／${photoIds.length}）');
        final bytes = switch (mode) {
          _Photos.all => await photos.bytesOf(id, patience: patience(), waiting: waiting),
          _Photos.reachable => await photos.bytesIfReachable(id, patience: patience(), waiting: waiting),
          _Photos.phoneOnly => await photos.bytesOnPhone(id),
        };
        if (bytes == null) {
          if (mode == _Photos.all) throw const ExportProblem('有照片無法從雲端下載，這次沒有匯出。請確認網路後再試。');
          missing.add(id);
          done++;
          tell();
          return;
        }
        final f = File(p.join(tmp.path, '$id.jpg'));
        await f.writeAsBytes(bytes);
        // ★ 放進壓縮檔一定要一張一張來,同時寫會互相蓋壞。
        await inTurn(() => encoder.addFile(f, 'photos/$id.jpg', ZipFileEncoder.store));
        await f.delete();
        done++;
        tell();
      });
      if (missing.isNotEmpty) {
        for (final b in data['babies'] as List) {
          for (final r in (b as Map)['records'] as List) {
            final record = r as Map;
            record['photos'] = [for (final path in record['photos'] as List) if (!missing.contains(_photoId(path as String))) path];
          }
        }
      }
      encoder.addArchiveFile(ArchiveFile.string('data.json', jsonEncode(data)));
    } finally {
      await encoder.close(); // 這時候沒有人還在寫了
    }
    final babies = data['babies'] as List;
    return _Packed(
      zip: zipFile,
      babies: babies.length,
      records: babies.fold<int>(0, (n, b) => n + ((b as Map)['records'] as List).length),
      photoIds: [for (final id in photoIds) if (!missing.contains(id)) id],
      missing: missing.length,
    );
  }

  static String _photoId(String path) => RegExp(r'photos/(.+)\.jpg').firstMatch(path)!.group(1)!;

  /// 打開做好的 zip 檢查:data.json 讀得懂、紀錄筆數一樣、每張照片都在。回傳寶寶個數。
  static Future<int> _verify(File zip, _Packed packed) async {
    final archive = ZipDecoder().decodeStream(InputFileStream(zip.path));
    try {
      final dataEntry = archive.findFile('data.json');
      if (dataEntry == null) throw const _VerifyFailed();
      final parsed = ExportFormat.parse((jsonDecode(utf8.decode(dataEntry.readBytes()!)) as Map).cast<String, Object?>());
      final records = parsed.babies.fold<int>(0, (n, b) => n + b.records.length);
      if (records != packed.records) throw const _VerifyFailed();
      for (final id in packed.photoIds) {
        final entry = archive.findFile('photos/$id.jpg');
        if (entry == null || entry.size == 0) throw const _VerifyFailed();
      }
      if (archive.where((e) => e.name.startsWith('photos/')).length != packed.photoIds.length) throw const _VerifyFailed();
      return parsed.babies.length;
    } finally {
      await archive.clear();
    }
  }

  Future<ExportResult> run(CloudStore cloud, {void Function(String step)? progress}) async {
    final tmp = await _workDir();
    String? uploadedId;
    try {
      final packed = await _pack(tmp, mode: _Photos.all, progress: progress);

      progress?.call('加密');
      void waiting() => progress?.call('網路中斷，等恢復後接著做');
      final key = await patience().tryAgain(ExportKeys(cloud).getOrCreate, waiting: waiting);
      final header = MffHeader(
        formatVersion: ExportFormat.version,
        appVersion: appVersion(),
        exportedAt: TimeRules.isoMillis(DateTime.now().toUtc().millisecondsSinceEpoch),
        keyId: key.id,
        noncePrefix: base64.encode(MffCrypto.randomBytes(8)),
      );
      final mff = File(p.join(tmp.path, 'out.mff'));
      await MffCrypto.encryptFile(plain: packed.zip, out: mff, header: header, key: key.bytes, progress: _transferStep('加密', progress));

      progress?.call('上傳到雲端硬碟');
      final name = fileName(DateTime.now());
      final folderId = await patience().tryAgain(() => cloud.folder(folder), waiting: waiting);
      final uploaded =
          await cloud.uploadLarge(folderId, name, mff, 'application/octet-stream',
              progress: _transferStep('上傳到雲端硬碟', progress), patience: patience());
      uploadedId = uploaded.id;

      // 匯出後立即驗證:重新讀回、逐段解密,核對紀錄筆數與每張照片都在。
      progress?.call('驗證');
      final back = File(p.join(tmp.path, 'back.mff'));
      await cloud.downloadLarge(uploaded.id, back, progress: _transferStep('讀回來檢查', progress), patience: patience());
      final backZip = File(p.join(tmp.path, 'back.zip'));
      await MffCrypto.decryptFile(mff: back, out: backZip, key: key.bytes);
      final babies = await _verify(backZip, packed);
      AppLog.info('export.ok', {'babies': babies, 'records': packed.records, 'photos': packed.photoIds.length});
      return ExportResult(fileName: name, babies: babies, records: packed.records, photos: packed.photoIds.length);
    } on _VerifyFailed {
      AppLog.warn('export.verify_failed');
      if (uploadedId != null) await cloud.delete(uploadedId);
      throw const ExportProblem('匯出沒有成功，請再試一次。（壞掉的檔案已刪除）');
    } on MffCorrupted {
      AppLog.warn('export.verify_failed');
      if (uploadedId != null) await cloud.delete(uploadedId);
      throw const ExportProblem('匯出沒有成功，請再試一次。（壞掉的檔案已刪除）');
    } on CloudError catch (e) {
      if (e.isStorageFull) throw const ExportProblem('你的 Google 雲端硬碟空間不足，這次沒有匯出。');
      if (uploadedId != null && e.mayRecover) {
        throw const ExportProblem('匯出檔已經存到雲端硬碟，但是網路中斷，沒有讀回來檢查完。請到網路穩定的地方再匯出一次。');
      }
      throw ExportProblem(e.message);
    } finally {
      await _removeWorkDir(tmp);
    }
  }

  /// 不加密匯出:做出跟一般匯出檔裡面一樣的 zip(同樣的 data.json、照片資料夾與格式版本),不加密、
  /// 不綁任何帳號,由 [save] 讓使用者選地方存([save] 回傳 null 是使用者取消:回傳 null,沒有存檔)。
  ///
  /// 不需要登入:不讀金鑰、不碰雲端硬碟的資料夾、不上傳。只在雲端的照片:
  /// - [download] = false:完全不碰雲端(不要權杖、不連線),都不放進去。
  /// - [download] = true:照一般匯出的耐心下載;這支手機拿不到的(沒登入、沒有權限、雲端找不到)不放進去,
  ///   其他任何錯誤(斷線等到放棄、系統給不出權杖等)整份中止,訊息提醒可以改成只匯出手機上有的。
  /// 沒放進去的張數是 [PlainExportResult.missing]。
  ///
  /// ★ 暫存的 zip 是任何人都讀得懂的完整資料:成功、失敗、取消都在這裡刪掉;中途被關掉留下的,
  ///   開 App 時由 [CacheLeftovers.sweep] 清掉(資料夾名稱以 [CacheLeftovers.exportPrefix] 開頭)。
  Future<PlainExportResult?> runPlain(
      {required bool download,
      required Future<Uri?> Function(File zip, String fileName) save,
      void Function(String step)? progress}) async {
    final tmp = await _workDir();
    var packing = true;
    try {
      final packed = await _pack(tmp, mode: download ? _Photos.reachable : _Photos.phoneOnly, progress: progress);
      packing = false;
      progress?.call('檢查');
      final babies = await _verify(packed.zip, packed);
      progress?.call('選擇存放的位置');
      final name = plainFileName(DateTime.now());
      if (await save(packed.zip, name) == null) return null;
      AppLog.info('export.plain_done',
          {'babies': babies, 'records': packed.records, 'photos': packed.photoIds.length, 'missing': packed.missing});
      return PlainExportResult(
          fileName: name, babies: babies, records: packed.records, photos: packed.photoIds.length, missing: packed.missing);
    } on _VerifyFailed {
      AppLog.warn('export.verify_failed');
      throw const ExportProblem('匯出沒有成功，請再試一次。');
    } on FileSystemException {
      throw ExportProblem('手機的空間不足或寫不進去，這次沒有匯出。請清出一些空間再試。${download && packing ? phoneOnlyHint : ''}');
    } catch (e) {
      if (!(download && packing)) rethrow;
      // 下載只在雲端的照片時:拿不到的已經略過了,到這裡的是其他任何錯誤(斷線或雲端一直忙等到放棄、
      // 系統給不出權杖、正在登出……),都中止,並提醒可以改成不碰雲端。
      AppLog.warn('export.plain_download_failed', {'type': e.runtimeType.toString()});
      final why = e is CloudError && !e.mayRecover ? '${e.message}，這次沒有匯出。' : '有照片無法從雲端下載，這次沒有匯出。請確認網路後再試。';
      throw ExportProblem('$why$phoneOnlyHint');
    } finally {
      await _removeWorkDir(tmp);
    }
  }
}

/// 下載只在雲端的照片失敗時,附在訊息後面的提示。
const phoneOnlyHint = '也可以改選「只匯出手機上有的」。';

/// 匯出時照片怎麼拿(見 [ExportService._pack])。
enum _Photos { all, reachable, phoneOnly }

class _Packed {
  const _Packed({required this.zip, required this.babies, required this.records, required this.photoIds, required this.missing});

  final File zip;
  final int babies;
  final int records;

  /// 放進 zip 的照片。
  final List<String> photoIds;

  /// 拿不到、沒放進去的照片張數。
  final int missing;
}

/// 把傳了多少變成畫面上的文字,文字有變才回報。
TransferProgress? _transferStep(String label, void Function(String step)? progress) {
  if (progress == null) return null;
  String? last;
  return (done, total, {waiting = false}) {
    final percent = total == 0 ? 0 : done * 100 ~/ total;
    const mb = 1024 * 1024;
    final size = total >= 10 * mb ? '（${done ~/ mb}／${total ~/ mb} MB）' : '';
    final text = waiting ? '網路中斷，等恢復後接著傳（已完成 $percent%）' : '$label $percent%$size';
    if (text != last) progress(last = text);
  };
}

class _VerifyFailed implements Exception {
  const _VerifyFailed();
}
