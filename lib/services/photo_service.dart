import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart' as crypto;
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/constants.dart';
import '../core/files.dart';
import '../core/log.dart';
import '../core/text.dart';
import '../core/time.dart';
import '../data/database.dart';
import '../data/store.dart';
import 'auth_service.dart';
import 'cache_leftovers.dart';
import 'drive_store.dart';
import 'drive_transfer.dart';
import 'long_work.dart';
import 'photo_album.dart';

/// 編輯中的照片:已經存在的(只有編號),或剛選的(暫存檔,還沒存進紀錄)。
class DraftPhoto {
  DraftPhoto.existing(this.id) : file = null;

  DraftPhoto.fresh(this.id, File this.file);

  final String id;
  final File? file;

  bool get isNew => file != null;
}

/// 照片:
/// - 一律重新壓縮成 JPEG:長邊 1280 像素、品質 80;先依方向資訊轉正,再移除拍攝地點等
///   所有附帶資訊。
/// - 存在 files/photos/(不在 Android 自動備份的範圍)。
/// - 「照片存到雲端」開著時上傳到使用者看得到的「媽媽記副食品/照片」資料夾;
///   上傳並確認成功(核對 MD5)後,手機上就不再保存正本。
/// - 使用者關掉開關時,先把全部照片下載回手機才關([bringAllBack]);匯入、換帳號時 App 自己關的不下載,
///   已經在雲端的照片照常顯示。
/// - 刪照片時,雲端那一份丟進雲端硬碟的垃圾桶,不永久刪除:另一支手機可能還留著用到它的紀錄,
///   之後對帳([_compareWithCloud])會還原。刪除整個寶寶才永久刪除。
///
/// 雲端已經有的照片,手機上只留暫存(cache/photo_cloud/):剛加的、剛看過的、下載來看的。
/// 檔案時間就是「最後一次看的時間」,[Timing.cacheKeep] 沒再看就刪。
///
/// ★ 刪掉之前一律先問雲端現在還有沒有、內容一不一樣,不能相信資料表以前記的:使用者可能在自己的
///   雲端硬碟刪了它,手機上這一份就是最後一份。問不到(沒網路、沒登入、登入別的帳號)就先留著。
const _folderTrashed = 'folder_trashed';

/// 照片資料夾被丟進雲端硬碟的垃圾桶時,設定頁顯示的說明。
const folderTrashedMessage = '雲端硬碟的「媽媽記副食品/照片」資料夾在垃圾桶裡，照片只剩那裡的一份。'
    '請到雲端硬碟的垃圾桶把它還原。';

/// 照片資料夾在雲端硬碟的垃圾桶裡。[id]:用來之後確認它還在不在垃圾桶的檔案(資料夾本身,或跟著它
/// 進垃圾桶的一張照片)。
class _FolderTrashedError extends CloudError {
  const _FolderTrashedError(this.id) : super(_folderTrashed, folderTrashedMessage);

  final String id;
}

class PhotoService {
  PhotoService(
    this.store, {
    required this.cloud,
    required this.cloudEnabled,
    this.recordsSynced = _no,
    this.rightAccount = _yes,
    this.everyRecordHere = _noneHere,
    this.loadTimeout = PhotoSpec.loadTimeout,
    this.account = _nobody,
  });

  static String? _nobody() => null;

  static Future<bool> _no() async => false;
  static Future<bool> _yes() async => true;
  static Future<bool> _noneHere(CloudStore _) async => false;

  final Store store;

  /// 顯示一張照片最多等多久(見 PhotoSpec.loadTimeout;測試會改短)。
  final Duration loadTimeout;

  /// 需要時才建立(要登入、要有雲端硬碟權限)。
  final CloudStore? Function() cloud;
  final Future<bool> Function() cloudEnabled;

  /// 「紀錄與雲端同步」有沒有開。開著時,在這支手機刪掉的照片,別支手機上傳的那一份也要刪;
  /// 沒開時每支手機各管各的,不能刪別支手機還在用的。
  final Future<bool> Function() recordsSynced;

  /// 登入的是不是存放這些照片的帳號。用別的帳號問,雲端對每個檔案都會回「找不到」,
  /// 不能當成已經被刪掉。
  final Future<bool> Function() rightAccount;

  /// 雲端的每一筆紀錄,這支手機是不是都有了。少一筆就不能判斷哪些照片沒人用。
  final Future<bool> Function(CloudStore cloud) everyRecordHere;

  /// 現在登入的帳號:記下的資料夾編號([_folder])是哪個帳號的雲端硬碟的。
  final String? Function() account;

  static const folderPath = ['媽媽記副食品', '照片'];

  /// 上次找到的「照片」資料夾編號,和它是哪個帳號的:不必每一輪要上傳時都再找一次。
  /// 資料夾被丟進垃圾桶、刪掉,或換了帳號,就重新找。
  ({String? account, String id})? _folder;


  /// 這一輪上傳時發現在垃圾桶裡的資料夾(每一輪開始時清掉)。同一輪的其他張不再去找資料夾:
  /// 找的時候會建新的,要不要把舊的還原是使用者的決定。
  String? _trashedThisRound;

  Future<String> _folderIn(CloudStore c) async {
    final who = account(), known = _folder;
    if (known != null && known.account == who) return known.id;
    final id = await c.folder(folderPath);
    _folder = (account: who, id: id);
    return id;
  }

  AppDb get _db => store.db;

  Future<Directory> _dir(String name, {bool cache = false}) async {
    final base = cache ? await getTemporaryDirectory() : await getApplicationSupportDirectory();
    final d = Directory(p.join(base.path, name));
    await d.create(recursive: true);
    return d;
  }

  Future<File> _localFile(String id) async => File(p.join((await _dir('photos')).path, '$id.jpg'));

  Future<File> _cachedFile(String id) async => File(p.join((await _dir('photo_cloud', cache: true)).path, '$id.jpg'));

  static const _leftovers = CacheLeftovers();

  /// 從相簿選照片(系統的照片挑選器,不要求讀取整個相簿的權限),壓縮成還沒存檔的照片(放在系統不會清的工作資料夾)。
  Future<List<DraftPhoto>> pick(int max) async {
    if (max <= 0) return const [];
    final picked = await ImagePicker().pickMultiImage(limit: max >= 2 ? max : null, requestFullMetadata: false);
    final out = <DraftPhoto>[];
    final mine = <File>[];
    try {
      // 先全部搬出暫存資料夾再一張一張壓縮:後面幾張還在等的時候,系統可能把暫存清掉。
      for (final x in picked.take(max)) {
        mine.add(await _leftovers.take(x.path));
      }
      for (final f in mine) {
        out.add(await _compress(f.path));
      }
    } catch (_) {
      await discardDraft(out);
      rethrow;
    } finally {
      // 挑選器複製出來的原檔(含所有附帶資訊):壓縮完就不需要了,沒用到的也一起刪。
      for (final path in [for (final x in picked) x.path, for (final f in mine) f.path]) {
        await _leftovers.removePicked(path);
      }
    }
    AppLog.info('photo.picked', {'n': out.length});
    return out;
  }

  Future<DraftPhoto> _compress(String source) async {
    final id = newId();
    final target = p.join((await CacheLeftovers.workDir(CacheLeftovers.draftFolder)).path, '$id.jpg');
    // 長邊縮到 1280:外掛的縮放規則是「短邊比例與長邊比例取小的」,所以長邊那一側給 1280、
    // 另一側給 1,縮放就由長邊決定。寬高要用沒有轉正之前的(外掛先縮放、後轉正)。
    final buffer = await ui.ImmutableBuffer.fromFilePath(source);
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    final w = descriptor.width, h = descriptor.height;
    descriptor.dispose();
    buffer.dispose();
    final long = w > h ? w : h;
    var sample = 1;
    while (long ~/ (sample * 2) >= PhotoSpec.longEdge) {
      sample *= 2;
    }
    final result = await FlutterImageCompress.compressAndGetFile(
      source,
      target,
      minWidth: w >= h ? PhotoSpec.longEdge : 1,
      minHeight: w >= h ? 1 : PhotoSpec.longEdge,
      quality: PhotoSpec.quality,
      inSampleSize: sample,
      autoCorrectionAngle: true,
      keepExif: false,
      format: CompressFormat.jpeg,
    );
    if (result == null) {
      await deleteIfThere(File(target));
      throw StateError('照片壓縮失敗');
    }
    return DraftPhoto.fresh(id, File(result.path));
  }

  /// 儲存紀錄的第一步(在儲存紀錄的同一個交易裡呼叫):新照片**複製**進 photos/ 並登記。
  /// 暫存檔與拿掉的照片要等交易成功後才處理(afterCommit),交易失敗時什麼都沒少,可以重試。
  Future<void> stageDraft({required String recordId, required List<DraftPhoto> photos}) async {
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    for (final ph in photos.where((x) => x.isNew)) {
      final dest = await _localFile(ph.id);
      await ph.file!.copy(dest.path);
      await _markSeen(dest);
      await _db.into(_db.photos).insertOnConflictUpdate(
          PhotosCompanion.insert(id: ph.id, recordId: recordId, createdAt: now, hasLocal: const Value(true)));
    }
  }

  /// 儲存紀錄成功之後:刪暫存檔、刪掉這次拿掉的照片、開始上傳新照片。
  Future<void> afterCommit({required List<DraftPhoto> photos, required List<String> previous}) async {
    await discardDraft(photos);
    final keep = {for (final ph in photos) ph.id};
    for (final id in previous.where((id) => !keep.contains(id))) {
      await remove(id);
    }
    if (photos.any((x) => x.isNew)) _kick();
  }

  Future<void> discardDraft(List<DraftPhoto> photos) async {
    for (final ph in photos.where((x) => x.isNew)) {
      await deleteIfThere(ph.file!);
    }
  }

  Future<void> onRecordDeleted(List<String> photoIds) async {
    for (final id in photoIds) {
      await remove(id);
    }
  }

  /// 刪一張照片:手機上的馬上刪;雲端有一份的話標記「待刪」,登入時丟進雲端的垃圾桶。
  Future<void> remove(String id) async {
    await deleteFromPhone([id]);
    final row = await _row(id);
    if (row?.cloudFileId != null || await recordsSynced()) {
      // 沒有雲端編號的:可能是別支手機上傳的,之後用檔名找來刪(processCloud)。
      await _db.into(_db.photos).insertOnConflictUpdate(PhotosCompanion.insert(
          id: id,
          recordId: row?.recordId ?? '',
          createdAt: row?.createdAt ?? DateTime.now().toUtc().millisecondsSinceEpoch,
          hasLocal: const Value(false),
          deleteFromCloud: const Value(true)));
      _kick();
    } else if (row != null) {
      await _deleteRow(id);
    }
  }

  /// 手機上的照片檔:正本與暫存都刪。
  Future<void> deleteFromPhone(List<String> photoIds) async {
    for (final id in photoIds) {
      await deleteIfThere(await _localFile(id));
      await deleteIfThere(await _cachedFile(id));
    }
  }

  Future<PhotoRow?> _row(String id) => (_db.select(_db.photos)..where((x) => x.id.equals(id))).getSingleOrNull();

  Future<void> _deleteRow(String id) => (_db.delete(_db.photos)..where((x) => x.id.equals(id))).go();

  Future<int> _setRow(String id, PhotosCompanion values) =>
      (_db.update(_db.photos)..where((x) => x.id.equals(id))).write(values);

  final Map<String, Future<File?>> _resolving = {};

  /// 拿到可以顯示的檔案:本機的、下載過的,或現在從雲端下載(沒網路回 null)。
  /// 同一張照片同時被要好幾次時共用同一個下載(兩個下載寫同一個暫存檔會互相覆蓋)。
  /// 等太久(網路卡住、授權沒有回應)就當作拿不到,畫面不會一直轉圈;下次再要時重新試。
  ///
  /// ★ whenComplete 的清理一定要寫成區塊、不回傳值:寫成 `() => _resolving.remove(id)` 的話,
  ///   remove 會回傳存在表裡的那個 Future——也就是 whenComplete 自己——whenComplete 會等它,
  ///   等於自己等自己,永遠不會完成(所有已存的照片因此一直轉圈)。
  Future<File?> resolve(String id) => _resolving.putIfAbsent(
      id,
      () => _resolve(id).timeout(loadTimeout, onTimeout: () {
            AppLog.warn('photo.resolve_timeout');
            return null;
          }).whenComplete(() {
            _resolving.remove(id);
          }));

  Future<File?> _resolve(String id) async {
    final here = await _onPhone(id);
    if (here != null) {
      await _markSeen(here);
      return here;
    }
    final store = _gatedCloud();
    if (store == null) return null;
    final generation = _generation;
    File? part;
    try {
      part = await _download(store, id);
      if (part == null) return null;
      // 下載的時候紀錄或照片被刪了:不要讓它又出現。
      if (!(await this.store.photosInUse()).containsKey(id)) return null;
      // 下載的時候被握住了(登出、清除手機上的資料):前一個帳號的照片不能留在手機上。
      if (_held || generation != _generation) return null;
      return await part.rename((await _cachedFile(id)).path);
    } catch (e) {
      AppLog.warn('photo.resolve_failed', {'type': e.runtimeType.toString()});
      return null;
    } finally {
      if (part != null) await deleteIfThere(part); // 改名之後就不在了
    }
  }

  /// 複製一份到手機相簿。只在雲端的先下載。
  Future<AlbumSave> saveToAlbum(String id) => const PhotoAlbum().save(() => resolve(id), ext: 'jpg', mime: 'image/jpeg');

  /// 手機上有的那一份:正本或暫存。
  Future<File?> _onPhone(String id) async {
    for (final f in [await _localFile(id), await _cachedFile(id)]) {
      if (await f.exists()) return f;
    }
    return null;
  }

  /// 從雲端下載成工作資料夾裡的 .part,由呼叫端改名或刪掉;雲端找不到回 null。
  /// 每次下載用不同的檔名:等太久放棄之後,前一個下載可能還在寫。
  /// [patience]:匯出用,只看有沒有進度、斷線接著下載,不限總時間。
  Future<File?> _download(CloudStore store, String id, {Patience? patience, void Function()? tellWaiting}) async {
    Future<void> get(String fileId, File to) => patience == null
        ? store.downloadToFile(fileId, to)
        : store.downloadLarge(fileId, to, patience: patience, progress: (_, _, {bool waiting = false}) {
            if (waiting) tellWaiting?.call();
          });
    final part = File(p.join((await CacheLeftovers.workDir(CacheLeftovers.downloadFolder)).path, '$id.${newId()}.part'));
    try {
      final known = (await _row(id))?.cloudFileId;
      if (known != null) {
        try {
          await get(known, part);
          return part;
        } on CloudError catch (e) {
          if (e.kind != 'not_found') rethrow;
        }
      }
      // 另一支手機上傳的照片:用檔名找。
      final named = await store.findByName('$id.jpg');
      if (named == null) return null;
      await get(named.id, part);
      return part;
    } catch (_) {
      await deleteIfThere(part);
      rethrow;
    }
  }

  /// 記下「剛剛看過」(檔案時間)。
  Future<void> _markSeen(File f) async {
    try {
      await f.setLastModified(DateTime.now());
    } on FileSystemException {
      // 剛好被清掉了。
    }
  }

  Future<void>? _running;
  bool _again = false;

  void _kick() {
    processCloud();
  }

  /// 刪掉待刪的雲端照片、清掉到期的暫存、上傳待上傳的照片。失敗就留到下次,絕不先刪本機。
  ///
  /// 正在跑的時候又呼叫(剛存了新照片、剛刪了一張):跑完接著再跑一輪,不用等到下次開 App。
  /// 握住了(主動登出、清除手機上的資料時):不開始新的一輪。
  bool _held = false;

  /// 握住:正在跑的一輪(連同接著跑的)與正在下載來看的照片做完,之後不再碰雲端,直到 [release]。
  /// 雲端:握住之後還沒停下來的工作,下一個雲端操作就失敗(GatedCloud)。
  CloudStore? _gatedCloud() {
    final c = cloud();
    return c == null ? null : GatedCloud(c, () => !_held);
  }

  /// 每握住一次加一:握住之前開始的下載,做完時看到不一樣就丟掉,不放進暫存。
  var _generation = 0;

  Future<void> hold() async {
    _held = true;
    _generation++;
    while (_running != null) {
      try {
        await _running;
      } catch (_) {}
    }
    for (final f in [..._resolving.values]) {
      try {
        await f;
      } catch (_) {}
    }
  }

  void release() => _held = false;

  /// 有紀錄在用、手機上還留著正本的照片張數(上傳並核對過 MD5 才放掉正本,所以這些都還不能確定雲端有)。
  Future<int> ownInUse() async {
    var n = 0;
    for (final id in (await store.photosInUse()).keys) {
      if (await (await _localFile(id)).exists()) n++;
    }
    return n;
  }

  /// 主動登出清資料時:手機上的照片(正本與暫存)全部刪掉。只刪手機,不碰雲端。
  Future<void> deleteAllFiles() async {
    for (final d in [await _dir('photos'), await _dir('photo_cloud', cache: true)]) {
      if (await d.exists()) await d.delete(recursive: true);
    }
  }

  Future<void> processCloud() {
    if (_held) return Future.value();
    if (_running != null) _again = true;
    return _running ??= () async {
      do {
        _again = false;
        await _cloudRound();
      } while (_again);
    }()
        .whenComplete(() {
      _running = null;
    });
  }

  var _compareAsked = false;

  /// 使用者按了「現在同步」:馬上和雲端對帳,不管今天對過了沒有;其他條件都一樣。
  Future<void> compareNow() {
    _compareAsked = true;
    _compareDone = false;
    return processCloud();
  }

  /// 最近一次對帳有沒有確實做完(登出前用:沒做完就不能說照片都在雲端)。出錯、紀錄還沒到齊、
  /// 資料夾在垃圾桶裡而略過,都算沒做完。
  bool get compareDone => _compareDone;
  var _compareDone = false;

  Future<void> _cloudRound() async {
    try {
      final c = _gatedCloud();
      if (c == null || !await rightAccount()) return;
      await _registerLocalFiles();
      await _deletePending(c);
      await _endCached(c);
      // 照片資料夾在雲端硬碟的垃圾桶裡(設定頁的提示,記著發現時的那個資料夾或照片的編號):每一輪先看它
      // 還在不在垃圾桶。不在了(還原了,或永久刪了)才拿掉提示,並且馬上對帳。還在的話這一輪不對帳:
      // 對帳只會再發現一次,還要把每一張還原一遍。傳進新建的資料夾不算數:舊的那個還在垃圾桶裡。
      _trashedThisRound = null;
      final hint = await store.getSetting(Keys.photosFolderTrashed);
      var stillTrashed = false;
      if (hint != null) {
        CloudFile? now;
        var known = true;
        try {
          now = await c.metadata(hint);
        } on CloudError catch (e) {
          if (e.kind == 'network') rethrow;
          known = false; // 問不到(例如權限):提示留著,這一輪當成還在垃圾桶
        }
        if (known && (now == null || !now.trashed)) {
          await store.setSetting(Keys.photosFolderTrashed, null);
          _compareAsked = true;
          AppLog.info('photo.folder_back');
        } else {
          stillTrashed = true;
        }
      }
      String? trashedId;
      // 在上傳之前:雲端空間滿了的時候上傳會失敗,沒人用的照片還是要能清掉。
      // ★ 對帳出錯不能擋住上傳:當天沒對完會一直重試,照片就永遠傳不上去。
      if (!stillTrashed) {
        try {
          await _compareWithCloud(c);
        } catch (e) {
          if (e is _FolderTrashedError) trashedId = e.id;
          AppLog.warn('photo.compare_failed', {'type': e is CloudError ? e.kind : e.runtimeType.toString()});
        }
      }
      if (trashedId != null) await store.setSetting(Keys.photosFolderTrashed, trashedId);
      if (await cloudEnabled()) {
        await _freeUploaded(c);
        try {
          await _uploadPending(c);
        } on _FolderTrashedError catch (e) {
          if (!stillTrashed) trashedId ??= e.id;
        }
      }
      if (trashedId != null) await store.setSetting(Keys.photosFolderTrashed, trashedId);
    } catch (e) {
      AppLog.warn('photo.cloud_failed', {'type': e.runtimeType.toString()});
    }
  }

  /// 一個檔案被拒絕不擋其他檔案;沒網路、雲端空間不足就整批停下來。
  Future<void> _each<T>(List<T> items, Future<void> Function(T item) action) async {
    for (final item in items) {
      try {
        await action(item);
      } on CloudError catch (e) {
        if (e.kind == 'network' || e.isStorageFull || e.kind == _folderTrashed) rethrow;
        AppLog.warn('photo.one_failed', {'kind': e.kind});
      } on FileSystemException catch (e) {
        AppLog.warn('photo.one_failed', {'kind': e.runtimeType.toString()});
      }
    }
  }

  /// 資料表和資料夾對齊:正本在手機上、資料表卻沒記到的(例如寫到一半被關掉),補記下來,
  /// 不然它永遠不會上傳、也不會被清掉。
  Future<void> _registerLocalFiles() async {
    final files = await _filesIn('photos');
    final rows = {for (final r in await _db.select(_db.photos).get()) r.id: r};
    final used = await store.photosInUse();
    for (final (id, file, _) in files) {
      final recordId = used[id];
      if (id == null || recordId == null || rows[id]?.hasLocal == true || !await file.exists()) continue;
      await _db.into(_db.photos).insertOnConflictUpdate(PhotosCompanion.insert(
          id: id,
          recordId: recordId,
          createdAt: rows[id]?.createdAt ?? DateTime.now().toUtc().millisecondsSinceEpoch,
          hasLocal: const Value(true)));
    }
  }

  Future<void> _deletePending(CloudStore c) async {
    final rows = await (_db.select(_db.photos)..where((x) => x.deleteFromCloud.equals(true))).get();
    await _each(rows, (row) async {
      // 標記之後又有紀錄用到它(例如同步時選了保留雲端那一份):不能刪。
      if ((await store.photosInUse()).containsKey(row.id)) {
        await _setRow(row.id, const PhotosCompanion(deleteFromCloud: Value(false)));
        return;
      }
      final fileId = row.cloudFileId ?? (await c.findByName('${row.id}.jpg'))?.id;
      if (fileId != null) await c.setTrashed(fileId, true);
      await _deleteRow(row.id);
      AppLog.info('photo.cloud_deleted');
    });
  }

  /// 雲端現在的那一份:資料表記的那個,不在了(或在垃圾桶)就用檔名找。沒有回 null。
  Future<CloudFile?> _cloudCopy(CloudStore c, String id) async {
    final known = (await _row(id))?.cloudFileId;
    if (known != null) {
      final copy = await c.metadata(known);
      if (copy != null && !copy.trashed) return copy;
    }
    return c.findByName('$id.jpg');
  }

  /// 很久沒看的暫存:雲端還有同一個檔案才刪。雲端沒有(或那一份是別的檔案、沒說 MD5)的話,
  /// 這就是最後一份,改回手機的正本,「照片存到雲端」開著時會再上傳。
  Future<void> _endCached(CloudStore c) async {
    final due = [for (final (id, f, _) in await _filesIn('photo_cloud', cache: true)) if (id != null && await _isDue(f)) (id, f)];
    if (due.isEmpty) return;
    final used = await store.photosInUse();
    await _each(due, (item) async {
      final (id, f) = item;
      final recordId = used[id];
      // ★ 雲端那一份要就是這一張,和放掉手機正本時一樣([_freeLocal]):同名的別的檔案、沒說 MD5 的,
      //   刪了就哪裡都沒有這一張了。
      final needed = recordId != null && !await _sameInCloud(c, id, f);
      // 問雲端要花時間,這段時間可能又有人打開它。
      if (!await _isDue(f)) return;
      if (!needed) return deleteIfThere(f);
      AppLog.warn('photo.gone_from_cloud');
      await _keepAsOwn(id, recordId);
      await f.rename((await _localFile(id)).path);
    });
  }

  /// 刪掉雲端的一個檔案;已經不在了,就是要的結果。
  static Future<void> _drop(CloudStore c, String fileId) async {
    try {
      await c.delete(fileId);
    } on CloudError catch (e) {
      if (e.kind != 'not_found') rethrow;
    }
  }

  /// 雲端有沒有 [file] 這一張:有一份、說了 MD5,而且一樣。
  Future<bool> _sameInCloud(CloudStore c, String id, File file) async {
    final copy = await _cloudCopy(c, id);
    return copy != null && copy.md5 != null && copy.md5 == crypto.md5.convert(await file.readAsBytes()).toString();
  }

  /// 資料表說已經在雲端、手機上卻還有正本的(匯入時寫回來的、上次沒刪成的):再確認一次,確認了就不留正本。
  Future<void> _freeUploaded(CloudStore c) async {
    if (await _switchingOff()) return;
    final rows = await (_db.select(_db.photos)
          ..where((x) => x.hasLocal.equals(true) & x.cloudFileId.isNotNull() & x.deleteFromCloud.equals(false)))
        .get();
    await _each(rows, (row) async {
      if (!await (await _localFile(row.id)).exists()) {
        await _setRow(row.id, const PhotosCompanion(hasLocal: Value(false)));
        return;
      }
      final copy = await _cloudCopy(c, row.id);
      if (copy == null) {
        // 使用者在雲端硬碟刪掉了:手機上的是最後一份,當成新照片再上傳。
        AppLog.warn('photo.gone_from_cloud');
        await _setRow(row.id, const PhotosCompanion(cloudFileId: Value(null), cloudMd5: Value(null)));
        return;
      }
      await _freeLocal(row.id, copy.md5);
    });
  }

  /// 一天一次(使用者按「現在同步」時不限,見 [compareNow]),紀錄都到齊之後:雲端的照片和紀錄比對,不管是哪一支手機上傳的。
  ///
  /// - 沒有紀錄在用,而且存了 [Timing.cloudUnusedKeep] 以上:丟進雲端硬碟的垃圾桶。只丟一次:
  ///   使用者自己從垃圾桶撿回來的,就是想留著,不再動它。
  /// - 還在用,卻在垃圾桶:還原。
  /// - 還在用,雲端沒有:手機上有就當成新照片,等一下重新上傳。
  ///
  /// 只看檔名是隨機編號的照片;使用者自己放的檔案、匯出檔都不碰。
  Future<void> _compareWithCloud(CloudStore c) async {
    final asked = _compareAsked;
    _compareAsked = false;
    if (!await recordsSynced()) return;
    final today = '${TimeRules.taipeiToday()}';
    if (!asked && await store.getSetting(Keys.photosComparedDay) == today) return;
    _compareDone = false;
    // 一張都沒有在用的時候不比:剛重裝、紀錄還沒回來時,會把雲端的照片全部當成沒人用。
    // 沒有照片在用,也就沒有照片會只在手機上:算比對完了。
    if ((await store.photosInUse()).isEmpty) {
      _compareDone = true;
      return;
    }
    // ★ 先列雲端的檔案、再確認紀錄到齊、最後才看哪些在用:列完之後才出現的照片不會被判斷到。
    final live = <String, List<CloudFile>>{}, trashed = <String, CloudFile>{};
    for (final f in await c.listPhotos()) {
      final id = p.basenameWithoutExtension(f.name);
      if (!f.name.endsWith('.jpg') || !isUuid4(id)) continue;
      f.trashed ? trashed[id] = f : (live[id] ??= []).add(f);
    }
    if (!await everyRecordHere(c)) {
      AppLog.info('photo.compare_skipped');
      return;
    }
    // 不只看手機的時鐘(Store.cloudAgeNow):時鐘快了的手機會把剛上傳的照片當成很久以前的。
    final before = DateTime.fromMillisecondsSinceEpoch(await store.cloudAgeNow()).subtract(Timing.cloudUnusedKeep);
    var cleared = 0, restored = 0, again = 0, missing = 0;
    final used = await store.photosInUse();
    for (final MapEntry(key: id, value: copies) in live.entries) {
      if (used.containsKey(id)) continue;
      for (final f in copies) {
        if (f.createdAt == null || f.createdAt!.isAfter(before)) continue;
        if (f.props.containsKey(clearedMark)) continue; // 丟過又出現在這裡:使用者撿回來的
        // 剛才這段時間可能匯入了用到它的紀錄,或關掉了紀錄同步。
        if (!await recordsSynced() || (await store.photosInUse()).containsKey(id)) return;
        try {
          await c.setTrashed(f.id, true);
        } on CloudError catch (e) {
          if (e.kind == 'network') rethrow;
          AppLog.warn('photo.one_failed', {'kind': e.kind});
          continue; // 這一張明天再試,不擋其他的
        }
        if ((await _row(id))?.hasLocal == false) await _deleteRow(id);
        cleared++;
      }
    }
    for (final MapEntry(key: id, value: recordId) in used.entries) {
      if (live[id] case final copies?) {
        // 又有紀錄在用了:拿掉記號,以後沒人用時照樣會丟。
        for (final f in copies.where((f) => f.props.containsKey(clearedMark))) {
          try {
            await c.setTrashed(f.id, false);
          } on CloudError catch (e) {
            if (e.kind == 'network') rethrow;
            AppLog.warn('photo.one_failed', {'kind': e.kind});
          }
        }
        continue;
      }
      if (trashed[id] case final there?) {
        var stillTrashed = false;
        try {
          await c.setTrashed(there.id, false);
          final now = await c.metadata(there.id);
          if (now?.trashed == false) {
            restored++;
            continue;
          }
          stillTrashed = now != null;
        } on CloudError catch (e) {
          // 被拒絕(例如權限不足):當成雲端沒有。
          if (e.kind == 'network') rethrow;
          AppLog.warn('photo.one_failed', {'kind': e.kind});
        }
        // 還原了還在垃圾桶:它是跟著整個資料夾進去的,只有使用者能把資料夾還原。停下來告訴使用者,
        // 不自己另外傳一份;今天也不算對完。
        if (stillTrashed) throw _FolderTrashedError(there.id);
      }
      final row = await _row(id);
      final own = await _localFile(id), cached = await _cachedFile(id);
      if (!await own.exists()) {
        if (!await cached.exists()) {
          missing++;
          continue;
        }
        await cached.rename(own.path);
      } else if (row != null && row.cloudFileId == null && row.hasLocal) {
        continue; // 本來就在等上傳
      }
      await _keepAsOwn(id, recordId);
      again++;
    }
    await store.setSetting(Keys.photosMissing, missing == 0 ? null : '$missing');
    await store.setSetting(Keys.photosComparedDay, today);
    // 對帳做完、沒發現資料夾在垃圾桶裡。
    await store.setSetting(Keys.photosFolderTrashed, null);
    _compareDone = true;
    AppLog.info('photo.compared', {'cleared': cleared, 'restored': restored, 'again': again, 'missing': missing});
  }

  /// 手機上的是最後一份:登記成還沒上傳的正本。
  Future<void> _keepAsOwn(String id, String recordId) => _db.into(_db.photos).insertOnConflictUpdate(PhotosCompanion.insert(
      id: id,
      recordId: recordId,
      createdAt: DateTime.now().toUtc().millisecondsSinceEpoch,
      hasLocal: const Value(true),
      cloudFileId: const Value(null),
      cloudMd5: const Value(null)));

  Future<void> _uploadPending(CloudStore c) async {
    final used = await store.photosInUse();
    final rows = [
      for (final r in await (_db.select(_db.photos)
            ..where((x) => x.hasLocal.equals(true) & x.cloudFileId.isNull() & x.deleteFromCloud.equals(false)))
          .get())
        if (used.containsKey(r.id)) r,
    ];
    if (rows.isEmpty) return;
    final synced = await recordsSynced();
    var done = 0;
    // 很多張(例如剛匯入、剛打開開關)才掛通知;平常存一兩張照片不要打擾。
    if (rows.length < Limits.manyPhotos) return _each(rows, (row) => _uploadOne(c, synced, row));
    await LongWork.during('上傳照片', watched: false, (tell) => _each(rows, (row) {
          tell('上傳照片 ${++done}／${rows.length}');
          return _uploadOne(c, synced, row);
        }));
  }

  Future<void> _uploadOne(CloudStore c, bool synced, PhotoRow row) async {
      final file = await _localFile(row.id);
      if (!await file.exists()) return;
      final bytes = await file.readAsBytes();
      final md5 = crypto.md5.convert(bytes).toString();
      if (synced) {
        // 雲端可能已經有了(別支手機上傳的,或這支手機上次傳成功卻沒收到回覆):不要再傳一份。
        final there = await c.findByName('${row.id}.jpg');
        if (there != null && there.md5 == md5) {
          // 那一份不算這支手機的,所以不留資料列:關掉紀錄同步之後,這支手機不能刪掉別人還在用的。
          await _freeLocal(row.id, there.md5);
          if (!await file.exists()) await _deleteRow(row.id);
          return;
        }
      }
      final uploaded = await _uploadInFolder(c, '${row.id}.jpg', bytes);
      if (uploaded.md5 != null && uploaded.md5 != md5) {
        // 雲端那份和手機上的不一樣:刪掉重傳,手機上的保留。
        AppLog.warn('photo.md5_mismatch');
        await _drop(c, uploaded.id);
        return;
      }
      final kept = await (_db.update(_db.photos)..where((x) => x.id.equals(row.id) & x.deleteFromCloud.equals(false)))
          .write(PhotosCompanion(cloudFileId: Value(uploaded.id), cloudMd5: Value(md5)));
      if (kept == 0) {
        // 上傳的時候照片被刪了:剛傳上去的也丟掉。
        await c.setTrashed(uploaded.id, true);
        return;
      }
      AppLog.info('photo.uploaded');
      await _freeLocal(row.id, uploaded.md5);
  }

  /// 傳到「照片」資料夾。
  ///
  /// - 記下的資料夾被永久刪掉了:重新找(找不到會建新的)再傳一次,不讓這一輪因此失敗。
  /// - 傳上去的在垃圾桶裡:資料夾被丟進垃圾桶了,放進去的也跟著在垃圾桶裡。那一份刪掉,這一輪停下來
  ///   ([folderTrashedMessage]):裡面的照片只剩那裡的一份,要讓使用者決定要不要還原。下一輪重新找資料夾。
  Future<CloudFile> _uploadInFolder(CloudStore c, String name, List<int> bytes) async {
    for (var attempt = 0;; attempt++) {
      if (_trashedThisRound case final id?) throw _FolderTrashedError(id);
      final folder = await _folderIn(c);
      final CloudFile uploaded;
      try {
        uploaded = await c.upload(folder, name, Stream.value(bytes), bytes.length, 'image/jpeg');
      } on CloudError catch (e) {
        if (e.kind != 'not_found') rethrow;
        _folder = null;
        AppLog.warn('photo.folder_gone');
        if (attempt > 0) rethrow;
        continue;
      }
      if (!uploaded.trashed) return uploaded;
      _folder = null;
      // 放錯地方的那一份不算傳上去。
      await _drop(c, uploaded.id);
      AppLog.warn('photo.folder_trashed');
      _trashedThisRound = folder;
      throw _FolderTrashedError(folder);
    }
  }

  /// 雲端確定有了,手機上不再保存正本:剛加的、剛看過的轉成暫存(搬過去,不多佔空間),
  /// 很久沒看的(匯入的)直接刪。[cloudMd5] 是雲端剛剛回報的;沒有回報就等於沒有核對過,不刪。
  Future<void> _freeLocal(String id, String? cloudMd5) async {
    if (await _switchingOff()) return;
    final own = await _localFile(id);
    if (!await own.exists()) return;
    if (cloudMd5 == null) {
      AppLog.warn('photo.kept_unchecked', {'has_md5': false});
      return;
    }
    if (crypto.md5.convert(await own.readAsBytes()).toString() != cloudMd5) {
      // 雲端那一份是別的檔案(同名的、壞掉的):手機上的正本留著,當成還沒上傳,等一下重新上傳。
      // 不然它會一直留在手機上,雲端也一直沒有這一張。
      AppLog.warn('photo.kept_unchecked', {'has_md5': true});
      await _setRow(id, const PhotosCompanion(cloudFileId: Value(null), cloudMd5: Value(null)));
      return;
    }
    if (DateTime.now().difference(await own.lastModified()) <= Timing.cacheKeep) {
      try {
        await own.rename((await _cachedFile(id)).path);
      } on FileSystemException {
        // 搬不過去就直接刪,之後要看再下載。
      }
    }
    await deleteIfThere(own);
    await _setRow(id, const PhotosCompanion(hasLocal: Value(false)));
  }

  /// 清掉沒有紀錄在用的照片檔(紀錄在別支手機被刪、存到一半被關掉等),以及下載到一半的檔案。
  /// 紀錄還在用的暫存不在這裡刪,見 [_endCached]。
  ///
  /// [onlyOld]:不是剛開 App 時用。可能正在編輯或匯入,所以只刪超過期限沒看的。
  ///
  /// ★ 看紀錄的內容,不看 photos 資料表:別支手機上傳的照片,這支手機的資料表裡沒有。
  /// ★ 檔案清單和檔案時間一定要先讀,再問哪些還在用:反過來的話,剛存好的照片會被當成沒人用。
  Future<void> cleanup({bool onlyOld = false}) async {
    try {
      final own = await _filesIn('photos');
      final cached = await _filesIn('photo_cloud', cache: true);
      final used = await store.photosInUse();
      final now = DateTime.now();
      var removed = 0;
      for (final (id, file, modified) in [...own, ...cached]) {
        final isOwn = p.basename(p.dirname(file.path)) == 'photos';
        final Duration keep;
        if (id == null) {
          keep = Timing.partAbandoned;
        } else if (used.containsKey(id)) {
          continue;
        } else if (onlyOld) {
          keep = Timing.cacheKeep;
        } else {
          keep = isOwn ? const Duration(minutes: 1) : Duration.zero;
        }
        if (now.difference(modified).abs() < keep) continue;
        await deleteIfThere(file);
        removed++;
        if (id != null && isOwn) {
          await (_db.delete(_db.photos)
                ..where((x) => x.id.equals(id) & x.cloudFileId.isNull() & x.deleteFromCloud.equals(false)))
              .go();
          await _setRow(id, const PhotosCompanion(hasLocal: Value(false)));
        }
      }
      if (removed > 0) AppLog.info('photo.cleaned', {'n': removed});
    } catch (e) {
      AppLog.warn('photo.cleanup_failed', {'type': e.runtimeType.toString()});
    }
  }

  /// 資料夾裡的檔案:照片編號(下載或寫入到一半的是 null)、檔案、檔案時間。
  Future<List<(String?, File, DateTime)>> _filesIn(String name, {bool cache = false}) async {
    final out = <(String?, File, DateTime)>[];
    await for (final e in (await _dir(name, cache: cache)).list(followLinks: false)) {
      if (e is! File) continue;
      try {
        out.add((e.path.endsWith('.jpg') ? p.basenameWithoutExtension(e.path) : null, e, await e.lastModified()));
      } on FileSystemException {
        // 剛好被刪掉或改名了。
      }
    }
    return out;
  }

  /// 暫存超過期限沒有人看。手機時間曾經被調快過的,從現在重新算。
  Future<bool> _isDue(File f) async {
    try {
      final unseen = DateTime.now().difference(await f.lastModified());
      if (unseen < const Duration(minutes: -1)) await _markSeen(f);
      return unseen > Timing.cacheKeep;
    } on FileSystemException {
      return false;
    }
  }

  /// 匯出與複製用:照片的位元組;拿不到回 null。不算「看過」,為這件事下載的也不留在手機上。
  /// [patience]:下載時斷線或卡住就等一下再試(匯出用;預設不重試)。雲端找不到、沒有權限就不重試。
  Future<List<int>?> bytesOf(String id, {Patience? patience, void Function()? waiting}) async {
    // 兩次:剛要讀的時候,正本可能剛好被搬到暫存。
    for (var i = 0; i < 2; i++) {
      try {
        final here = await _onPhone(id);
        if (here != null) return await here.readAsBytes();
      } on FileSystemException {
        continue;
      }
    }
    final c = _gatedCloud();
    if (c == null) return null;
    Future<List<int>?> fetch() => _fetchBytes(c, id, patience: patience, waiting: waiting);

    try {
      return await (patience == null ? fetch().timeout(loadTimeout) : patience.tryAgain(fetch, waiting: waiting));
    } catch (e) {
      AppLog.warn('photo.bytes_failed', {'type': e.runtimeType.toString()});
      return null;
    }
  }

  /// 只讀手機上那一份(正本或暫存),完全不碰雲端;手機上沒有回 null。
  Future<List<int>?> bytesOnPhone(String id) async {
    // 兩次:剛要讀的時候,正本可能剛好被搬到暫存。
    for (var i = 0; i < 2; i++) {
      try {
        final here = await _onPhone(id);
        if (here == null) return null;
        return await here.readAsBytes();
      } on FileSystemException {
        continue;
      }
    }
    return null;
  }

  /// 手機上那一份(正本或暫存)的大小;手機上沒有回 null。
  Future<int?> phoneBytes(String id) async {
    try {
      return await (await _onPhone(id))?.length();
    } on FileSystemException {
      return null;
    }
  }

  /// 不加密匯出用:和 [bytesOf] 一樣先找手機上的,再從雲端下載(斷線時照 [patience] 等)。
  ///
  /// 回 null 只代表「這支手機拿不到」:沒有登入、沒有雲端硬碟權限、雲端找不到。
  /// 其他的照樣丟出去,由匯出中止:斷線等到放棄、手機寫不進去(空間不足)、正在登出。
  Future<List<int>?> bytesIfReachable(String id, {required Patience patience, void Function()? waiting}) async {
    final here = await bytesOnPhone(id);
    if (here != null) return here;
    try {
      final c = _gatedCloud();
      if (c == null) return null;
      return await patience.tryAgain(() => _fetchBytes(c, id, patience: patience, waiting: waiting), waiting: waiting);
    } on NotSignedIn {
      return null;
    } on DriveNotAuthorized {
      return null;
    } on CloudError catch (e) {
      if (e.kind == 'unauthorized' || e.kind == 'not_found') return null;
      rethrow;
    }
  }

  Future<List<int>?> _fetchBytes(CloudStore c, String id, {Patience? patience, void Function()? waiting}) async {
    final part = await _download(c, id, patience: patience, tellWaiting: waiting);
    if (part == null) return null;
    try {
      return await part.readAsBytes();
    } finally {
      await deleteIfThere(part);
    }
  }

  /// 匯入與複製用:把照片寫進 photos/ 並登記(照片雲端開著時會上傳)。
  Future<void> importPhoto(String id, String recordId, List<int> bytes) async {
    await writeImported(id, bytes);
    await registerImported(id, recordId);
    await markUnseen([id]);
  }

  /// 匯入的第一步:只寫檔案。寫完才改成正式的檔名,中途被關掉不會留下半張照片。
  Future<void> writeImported(String id, List<int> bytes) async {
    final f = await _localFile(id);
    final part = File('${f.path}.part');
    await part.writeAsBytes(bytes, flush: true);
    await part.rename(f.path);
    await deleteIfThere(await _cachedFile(id));
  }

  /// 匯入的第二步(和紀錄在同一個交易裡):登記。雲端已經有的保留雲端編號。
  ///
  /// ★ 一定要清掉「待刪雲端」的標記:取代時,舊紀錄和匯入檔常常是同一張照片,標記留著的話,
  ///   雲端那一份會被刪掉。
  Future<void> registerImported(String id, String recordId) =>
      _db.into(_db.photos).insertOnConflictUpdate(PhotosCompanion.insert(
          id: id,
          recordId: recordId,
          createdAt: DateTime.now().toUtc().millisecondsSinceEpoch,
          hasLocal: const Value(true),
          deleteFromCloud: const Value(false)));

  /// 一次進來很多、沒有人看過的照片:存到雲端之後直接刪,不用再留 7 天。
  Future<void> markUnseen(Iterable<String> ids) async {
    for (final id in ids) {
      try {
        await (await _localFile(id)).setLastModified(DateTime(2000));
      } on FileSystemException {
        // 不在了,或改不了時間:頂多多留幾天。
      }
    }
  }

  // ── 關掉「照片存到雲端」 ──

  /// 正在把照片下載回手機(設定頁離開再回來,也要看得到還在跑)。
  final bringingBack = ValueNotifier(false);

  /// 紀錄在用、手機上沒有正本的照片。看紀錄,不看資料表:別支手機上傳的沒有資料列。
  Future<List<String>> _elsewhere() async => [
        for (final id in (await store.photosInUse()).keys)
          if (!await (await _localFile(id)).exists()) id,
      ];

  Future<CloudStore> _cloudNow() async {
    final c = _gatedCloud();
    if (c == null) throw const CloudError('signed_out', '請先登入存放照片的 Google 帳號');
    if (!await rightAccount()) throw const CloudError('other_account', '目前登入的帳號跟存放照片的帳號不同，請換回原本的帳號');
    return c;
  }

  /// 關掉開關大約要下載多少位元組。
  Future<int> bytesToBringBack() async {
    final ids = {
      for (final id in await _elsewhere())
        if (!await (await _cachedFile(id)).exists()) id,
    };
    if (ids.isEmpty) return 0;
    final sizes = {
      for (final f in await (await _cloudNow()).listPhotos())
        if (!f.trashed) p.basenameWithoutExtension(f.name): f.size ?? 0,
    };
    return ids.fold<int>(0, (sum, id) => sum + (sizes[id] ?? 0));
  }

  /// 正在關掉照片開關(把照片下載回手機,包含斷網停下來、一天內還會接著做的)。
  Future<bool> switchingOff() => _switchingOff();

  /// 剛剛才在關掉開關(包含斷網停下來的):手機上的正本先都留著,不然下次又要從頭下載。
  Future<bool> _switchingOff() async {
    final at = int.tryParse(await store.getSetting(Keys.photosSwitchingOff) ?? '');
    if (at == null) return false;
    return DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(at)).abs() < Timing.switchOffGoesOn;
  }

  Future<void> _stillSwitchingOff() =>
      store.setSetting(Keys.photosSwitchingOff, '${DateTime.now().millisecondsSinceEpoch}');

  /// 把全部照片下載回手機,都回來了才關掉開關。回傳雲端找不到的張數。雲端的照片不動。
  ///
  /// 沒有網路:停在這裡,已經下載的留著,下次接著做。手機空間不足:這次下載的刪掉(雲端都還有),
  /// 開關維持開著,不然手機會一直是滿的。兩種都丟例外,[CloudError.message] 可以直接顯示。
  Future<int> bringAllBack({void Function(int done, int total)? progress}) async {
    if (bringingBack.value) throw const CloudError('busy', '正在把照片下載回手機，請稍候');
    bringingBack.value = true;
    final downloaded = <String>[], moved = <String>[];
    var done = 0;
    final missing = <String>{};
    try {
      await _stillSwitchingOff();
      while (true) {
        // 下載的時候可能又同步進來新的紀錄,所以做完再看一次。
        final left = [for (final id in await _elsewhere()) if (!missing.contains(id)) id];
        if (left.isEmpty) break;
        final total = done + left.length;
        for (final id in left) {
          progress?.call(++done, total);
          final own = await _localFile(id);
          final cached = await _cachedFile(id);
          if (await cached.exists()) {
            await cached.rename(own.path);
            moved.add(id);
          } else {
            final c = await _cloudNow();
            final part = await _download(c, id);
            if (part == null) {
              missing.add(id);
              continue;
            }
            try {
              final expected = (await _cloudCopy(c, id))?.md5;
              if (expected != null && crypto.md5.convert(await part.readAsBytes()).toString() != expected) {
                throw const CloudError('other', '下載的照片不完整');
              }
              await part.rename(own.path);
            } finally {
              await deleteIfThere(part);
            }
            downloaded.add(id);
          }
          final recordId = (await store.photosInUse())[id];
          if (recordId == null) {
            await deleteIfThere(own); // 下載的時候被刪掉了
            continue;
          }
          await registerImported(id, recordId);
          // 每一張都記:照片很多時,可能要下載很久。
          await _stillSwitchingOff();
        }
      }
      await markUnseen(downloaded);
      await store.setSetting(Keys.syncPhotos, '0');
      await store.setSetting(Keys.photosSwitchingOff, null);
      AppLog.info('photos.cloud_disabled', {'downloaded': downloaded.length, 'missing': missing.length});
      return missing.length;
    } catch (e, st) {
      if (e is CloudError || e is NotSignedIn || e is DriveNotAuthorized || e is TimeoutException) rethrow;
      AppLog.error('photos.bring_back_failed', e, st);
      for (final id in downloaded) {
        await deleteIfThere(await _localFile(id));
      }
      for (final id in moved) {
        final own = await _localFile(id);
        if (await own.exists()) await own.rename((await _cachedFile(id)).path);
      }
      for (final id in [...downloaded, ...moved]) {
        await _setRow(id, const PhotosCompanion(hasLocal: Value(false)));
      }
      await store.setSetting(Keys.photosSwitchingOff, null);
      throw const CloudError('no_room', '手機空間不足，下載失敗，所以沒有關閉。這次下載的照片已經清掉，雲端的照片都還在。請先騰出空間再試');
    } finally {
      bringingBack.value = false;
    }
  }

  /// 刪除寶寶時:這些照片在雲端的檔案。[byName]:連別支手機上傳的也找出來(用檔名)。
  Future<Set<String>> cloudFileIds(List<String> photoIds, {CloudStore? byName}) async {
    final ids = photoIds.toSet();
    return {
      for (final r in await _db.select(_db.photos).get()) if (ids.contains(r.id) && r.cloudFileId != null) r.cloudFileId!,
      if (byName != null)
        for (final f in await byName.listPhotos()) if (ids.contains(p.basenameWithoutExtension(f.name))) f.id,
    };
  }
}
