import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mama_fufood/core/text.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/drive_store.dart';
import 'package:mama_fufood/services/photo_service.dart';
import 'package:mama_fufood/services/sync_engine.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'fake_cloud.dart';
import 'photo_helpers.dart';

/// 一支手機:自己的資料庫與資料夾,和別支手機共用同一個雲端。
class _Phone {
  _Phone(this.root, this.cloud) {
    store = Store(AppDb(NativeDatabase.memory()));
    Future<bool> on(String key) async => await store.getSetting(key) == '1';
    sync = SyncEngine(store: store, cloud: () => cloud, enabled: () => on(Keys.syncRecords))
      ..resolver = (_) async => choice;
    photos = PhotoService(store,
        cloud: () => cloud,
        cloudEnabled: () => on(Keys.syncPhotos),
        recordsSynced: () => on(Keys.syncRecords),
        rightAccount: () async => rightAccount,
        everyRecordHere: sync.hasEveryRecord);
  }

  final Directory root;
  final FakeCloud cloud;
  late final Store store;
  late final SyncEngine sync;
  late final PhotoService photos;
  var choice = ConflictChoice.localWins;
  var rightAccount = true;

  File own(String id) => File('${root.path}/support/photos/$id.jpg');
  File cached(String id) => File('${root.path}/tmp/photo_cloud/$id.jpg');
  bool has(String id) => own(id).existsSync() || cached(id).existsSync();

  /// 照片的資料夾是全域的,換手機時要切過去。
  Future<void> use() async => PathProviderPlatform.instance = TempPaths(root.path);

  Future<void> switches({required bool records, required bool photos}) async {
    await store.setSetting(Keys.syncRecords, records ? '1' : '0');
    await store.setSetting(Keys.syncPhotos, photos ? '1' : '0');
  }

  Future<void> syncAll({bool nextDay = true}) async {
    await use();
    if (nextDay) await store.setSetting(Keys.photosComparedDay, null);
    await sync.syncNow(reason: 'test');
    expect(sync.state, SyncState.ok);
    await photos.processCloud();
  }

  Future<String> addWithPhoto({String? recordId}) async {
    await use();
    final id = newId(), record = recordId ?? newId();
    await addRecord(store, id: record, photoIds: [id]);
    await photos.importPhoto(id, record, id.codeUnits);
    await own(id).setLastModified(DateTime.now());
    return id;
  }
}

void main() {
  late Directory root;
  late FakeCloud cloud;
  late _Phone a, b;

  Future<_Phone> phone(String name) async {
    final p = _Phone(await Directory('${root.path}/$name').create(), cloud);
    await p.switches(records: true, photos: true);
    return p;
  }

  FakeEntry entry(String id) => cloud.files.values.singleWhere((e) => e.name == '$id.jpg');
  void ageAll() {
    for (final e in cloud.files.values) {
      e.createdAt = DateTime.now().subtract(const Duration(days: 8));
    }
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('mff_compare_');
    cloud = FakeCloud();
    a = await phone('a');
    b = await phone('b');
    await a.store.addBaby('小米');
  });

  tearDown(() async {
    await a.store.db.close();
    await b.store.db.close();
    await root.delete(recursive: true);
  });

  group('每天和雲端對帳', () {
    test('同一筆紀錄的重複檔：輸的那一份（較早存的）刪掉，只有它用到的照片照常當成沒人用；留下的那一份用到的不動', () async {
      final record = newId();
      final mine = await a.addWithPhoto(recordId: record);
      await a.syncAll();
      // 另一支手機同時新增了同一筆、比較早存,用的是另一張照片。
      final theirs = newId();
      await cloud.upload('x', '$theirs.jpg', Stream.value([1]), 1, 'image/jpeg');
      final e = cloud.files.values.singleWhere((e) => e.name == CloudNames.record(record));
      final json = jsonDecode(utf8.decode(e.bytes)) as Map<String, Object?>;
      cloud.files['double'] = FakeEntry(e.name, utf8.encode(jsonEncode({...json, 'photos': [theirs]})),
          {...e.props, 'u': '${int.parse(e.props['u']!) - 10}'},
          appData: true);
      ageAll();
      await a.syncAll();
      expect(cloud.files.containsKey('double'), isFalse);
      expect(entry(theirs).trashed, isTrue);
      expect(entry(mine).trashed, isFalse);
    });

    test('手機時鐘快了（每日檢查讀到的伺服器時間比較早）：照片存了多久照伺服器算，不會提早丟', () async {
      await a.addWithPhoto();
      final orphan = newId();
      await cloud.upload('x', '$orphan.jpg', Stream.value([1]), 1, 'image/jpeg');
      ageAll(); // 照手機的時鐘是 8 天前
      // 伺服器說現在比手機早 5 天:照伺服器算才 3 天。
      await a.store.noteServerTime(DateTime.now().subtract(const Duration(days: 5)));
      await a.syncAll();
      expect(entry(orphan).trashed, isFalse);

      // 伺服器的時間比手機晚:不會因此提早丟(照手機的算,8 天)。
      await a.store.noteServerTime(DateTime.now().add(const Duration(days: 30)));
      await a.syncAll();
      expect(entry(orphan).trashed, isTrue);
    });

    test('沒有紀錄在用的：超過 7 天才丟進垃圾桶，別支手機上傳的也清得掉；使用者自己的檔案不碰', () async {
      final used = await a.addWithPhoto();
      final orphan = newId();
      await cloud.upload('x', '$orphan.jpg', Stream.value([1]), 1, 'image/jpeg');
      await cloud.upload('x', '我的照片.jpg', Stream.value([1]), 1, 'image/jpeg');
      await a.syncAll();
      expect(entry(orphan).trashed, isFalse, reason: '可能是別支手機剛上傳的');

      ageAll();
      await a.photos.processCloud();
      expect(entry(orphan).trashed, isFalse, reason: '一天只對一次');

      await b.syncAll();
      expect(entry(orphan).trashed, isTrue);
      expect(entry(used).trashed, isFalse);
      expect(entry('我的照片').trashed, isFalse);
    });

    test('按「現在同步」：當天對過了也馬上再對；沒存滿 7 天的一樣不丟', () async {
      final used = await a.addWithPhoto();
      final orphan = newId();
      await cloud.upload('x', '$orphan.jpg', Stream.value([1]), 1, 'image/jpeg');
      await a.syncAll();
      entry(used).trashed = true; // 使用者在雲端硬碟丟掉的

      await a.photos.processCloud();
      expect(entry(used).trashed, isTrue, reason: '自動的一天只對一次');

      await a.photos.compareNow();
      expect(entry(used).trashed, isFalse);
      expect(entry(orphan).trashed, isFalse);

      ageAll();
      await a.photos.processCloud();
      expect(entry(orphan).trashed, isFalse, reason: '按一次只多對一次');
      await a.photos.compareNow();
      expect(entry(orphan).trashed, isTrue);
      expect(entry(used).trashed, isFalse);
    });

    test('只丟一次：使用者從垃圾桶撿回來的不再丟；又被用到之後，下次沒人用照樣丟', () async {
      await a.addWithPhoto();
      final orphan = newId();
      await cloud.upload('x', '$orphan.jpg', Stream.value([1]), 1, 'image/jpeg');
      ageAll();
      await a.syncAll();
      expect(entry(orphan).trashed, isTrue);

      entry(orphan).trashed = false; // 使用者撿回來
      await a.syncAll();
      await b.syncAll();
      await b.photos.compareNow();
      expect(entry(orphan).trashed, isFalse, reason: '另一支手機也不丟');

      await a.use();
      final record = await addRecord(a.store, photoIds: [orphan]);
      await a.syncAll();
      expect(entry(orphan).trashed, isFalse);
      expect(entry(orphan).props, isEmpty, reason: '又有人用了，記號拿掉');
      await a.store.deleteRecord(record.id);
      await a.syncAll();
      expect(entry(orphan).trashed, isTrue);
    });

    test('在 App 裡刪掉的照片，使用者撿回來之後也不再丟', () async {
      await a.addWithPhoto();
      final recordId = newId();
      final gone = await a.addWithPhoto(recordId: recordId);
      await a.syncAll();
      ageAll();
      await a.store.deleteRecord(recordId);
      await a.syncAll();
      expect(entry(gone).trashed, isTrue);
      entry(gone).trashed = false;
      await a.syncAll();
      expect(entry(gone).trashed, isFalse);
    });

    test('自動對帳還在跑的時候按「現在同步」：跑完再對一次', () async {
      final used = await a.addWithPhoto();
      await a.syncAll();
      final auto = a.photos.processCloud();
      entry(used).trashed = true;
      await Future.wait([auto, a.photos.compareNow()]);
      expect(entry(used).trashed, isFalse);
    });

    test('紀錄沒有到齊、紀錄同步沒開、別的帳號、手機上還沒有紀錄：都不對帳', () async {
      await a.addWithPhoto();
      await a.syncAll();
      await b.syncAll();
      final late = await a.addWithPhoto();
      await a.syncAll();
      ageAll();

      // b 還沒拿到第二筆紀錄,不能以為它的照片沒人用。
      await b.use();
      Future<void> tryCompare() async {
        await b.store.setSetting(Keys.photosComparedDay, null);
        await b.photos.processCloud();
        await b.photos.compareNow();
        expect(entry(late).trashed, isFalse);
        expect(await b.store.getSetting(Keys.photosComparedDay), isNull);
      }

      await tryCompare();
      await b.switches(records: false, photos: true);
      await tryCompare();
      await b.switches(records: true, photos: true);
      b.rightAccount = false;
      await tryCompare();

      final fresh = await phone('c');
      await fresh.use();
      await fresh.photos.processCloud();
      expect(entry(late).trashed, isFalse);
      await fresh.store.db.close();
    });

    test('還在用卻在垃圾桶：還原；雲端整個不見、手機上有：重新上傳；都沒有：記下張數', () async {
      final trashed = await a.addWithPhoto(), gone = await a.addWithPhoto(), lost = await a.addWithPhoto();
      await a.syncAll();
      entry(trashed).trashed = true;
      cloud.files.removeWhere((_, e) => e.name == '$gone.jpg' || e.name == '$lost.jpg');
      await a.cached(trashed).delete();
      await a.cached(lost).delete();

      await a.syncAll();
      expect(entry(trashed).trashed, isFalse);
      expect(entry(gone).bytes, gone.codeUnits);
      expect(await a.store.getSetting(Keys.photosMissing), '1');
    });

    test('整個資料夾在垃圾桶、單獨還原沒有用：告訴使用者去還原，不自己重新上傳；還原之後就不再提示', () async {
      final id = await a.addWithPhoto();
      await a.syncAll();
      entry(id).trashed = true;
      cloud.folderTrashed = true;
      await a.syncAll();
      final fileId = cloud.files.entries.singleWhere((e) => e.value.name == '$id.jpg').key;
      expect(await a.store.getSetting(Keys.photosFolderTrashed), fileId, reason: '記著跟著資料夾進垃圾桶的那一張');
      expect(cloud.visible, isEmpty, reason: '不另外傳一份');
      expect(await a.store.getSetting(Keys.photosComparedDay), isNull, reason: '沒對完:下一輪再對');

      // 資料夾還在垃圾桶:之後每一輪只看那一張還在不在垃圾桶,不再重跑整套對帳(不再一張張還原)。
      final calls = cloud.setTrashedCalls;
      await a.syncAll();
      await a.syncAll();
      expect(cloud.setTrashedCalls, calls);
      expect(await a.store.getSetting(Keys.photosFolderTrashed), fileId);

      // 使用者到雲端硬碟的垃圾桶把資料夾還原:拿掉提示,馬上對帳(不必等明天)。
      cloud.folderTrashed = false;
      entry(id).trashed = false;
      await a.syncAll(nextDay: false);
      expect(await a.store.getSetting(Keys.photosFolderTrashed), isNull);
      expect(cloud.visible, ['$id.jpg']);
    });

    test('甲拿掉照片、乙同時改了同一筆，最後保留乙的：照片從垃圾桶救回來', () async {
      final record = newId();
      final id = await a.addWithPhoto(recordId: record);
      await a.syncAll();
      await b.syncAll();

      await a.use();
      await a.store.saveRecord(recordWith(id: record), isNew: false);
      await a.photos.afterCommit(photos: const [], previous: [id]);
      await a.syncAll();
      expect(entry(id).trashed, isTrue);

      await b.store.saveRecord(recordWith(id: record, note: '乙', photoIds: [id]), isNew: false);
      await b.syncAll(); // 選「保留手機上的」
      expect(entry(id).trashed, isFalse);
      await a.syncAll();
      expect(await a.photos.resolve(id), isNotNull);
    });

    test('對帳出錯（列不出清單、不准丟或還原）：新照片照樣上傳', () async {
      final kept = await a.addWithPhoto();
      await a.syncAll();
      entry(kept).trashed = true;
      await cloud.upload('x', '${newId()}.jpg', Stream.value([1]), 1, 'image/jpeg');
      ageAll();
      cloud.refuseTrash = true;
      final first = await a.addWithPhoto();
      await a.syncAll();
      expect(cloud.visible, containsAll(['$first.jpg', '$kept.jpg']), reason: '還原不了的，手機上有就重新上傳');

      cloud.failListPhotos = true;
      final second = await a.addWithPhoto();
      await a.syncAll();
      expect(cloud.visible, contains('$second.jpg'));
      expect(await a.store.getSetting(Keys.photosComparedDay), isNull, reason: '沒對成，下次再對');
    });

    test('雲端空間滿了，沒人用的照片還是清得掉', () async {
      await a.addWithPhoto();
      await a.syncAll();
      final orphan = newId();
      await cloud.upload('x', '$orphan.jpg', Stream.value([1]), 1, 'image/jpeg');
      ageAll();
      cloud.full = true;
      await a.addWithPhoto();
      await a.syncAll();
      expect(entry(orphan).trashed, isTrue);
    });
  });

  group('關掉「照片存到雲端」', () {
    test('先全部下載回手機才關，別支手機上傳的也下載；雲端的不動', () async {
      final cached = await a.addWithPhoto(), cloudOnly = await a.addWithPhoto();
      await a.syncAll();
      await a.cached(cloudOnly).delete();
      expect(await a.photos.bytesToBringBack(), cloudOnly.length);
      expect(await a.photos.bringAllBack(), 0);
      expect(await a.store.getSetting(Keys.syncPhotos), '0');
      for (final id in [cached, cloudOnly]) {
        expect(await a.own(id).readAsString(), id);
        expect(entry(id).trashed, isFalse);
      }

      await b.syncAll();
      expect(await b.photos.bringAllBack(), 0);
      expect(b.own(cloudOnly).existsSync(), isTrue);
      await b.syncAll();
      expect(b.own(cloudOnly).existsSync(), isTrue, reason: '關著的時候，正本不能又被清掉');

      // 再打開:雲端已經有了,不重傳,手機上的正本又可以放掉。
      await b.switches(records: true, photos: true);
      await b.syncAll();
      expect(b.own(cloudOnly).existsSync(), isFalse);
      expect(cloud.visible.length, 2);
    });

    test('中途斷網：開關還開著，下載好的留著，下次接著做', () async {
      final ids = [for (var i = 0; i < 3; i++) await a.addWithPhoto()];
      await a.syncAll();
      await b.syncAll();
      cloud.downloadsLeft = 1;
      await expectLater(b.photos.bringAllBack(), throwsA(isA<CloudError>().having((e) => e.kind, 'kind', 'network')));
      expect(await b.store.getSetting(Keys.syncPhotos), '1');
      expect(ids.where((id) => b.own(id).existsSync()).length, 1);

      await b.syncAll();
      expect(ids.where((id) => b.own(id).existsSync()).length, 1, reason: '不能又被當成已上傳的清掉');
      cloud.downloadsLeft = 2;
      expect(await b.photos.bringAllBack(), 0);
      expect(ids.every((id) => b.own(id).existsSync()), isTrue);
    });

    test('手機空間不足：這次下載的清掉，開關開著，雲端不動；原本的暫存還在', () async {
      final ids = [for (var i = 0; i < 3; i++) await a.addWithPhoto()];
      await a.syncAll();
      for (final id in ids.skip(1)) {
        await a.cached(id).delete();
      }
      cloud.phoneFullAfter = 1;
      await expectLater(a.photos.bringAllBack(), throwsA(isA<CloudError>().having((e) => e.kind, 'kind', 'no_room')));
      expect(await a.store.getSetting(Keys.syncPhotos), '1');
      expect(a.photos.bringingBack.value, isFalse);
      expect(ids.where((id) => a.own(id).existsSync()), isEmpty);
      expect(ids.where(a.has), [ids.first]);
      expect(cloud.visible.length, 3);
      cloud.phoneFullAfter = null;
      expect(await (await a.photos.resolve(ids.last))!.readAsString(), ids.last);
    });

    test('雲端找不到的照片不擋關閉，告訴使用者張數', () async {
      final id = await a.addWithPhoto();
      await a.syncAll();
      await a.cached(id).delete();
      cloud.files.removeWhere((_, e) => e.name == '$id.jpg');
      expect(await a.photos.bringAllBack(), 1);
      expect(await a.store.getSetting(Keys.syncPhotos), '0');
    });

    test('登入別的帳號：不關', () async {
      final id = await a.addWithPhoto();
      await a.syncAll();
      await a.cached(id).delete();
      a.rightAccount = false;
      await expectLater(a.photos.bringAllBack(), throwsA(isA<CloudError>()));
      expect(await a.store.getSetting(Keys.syncPhotos), '1');
    });
  });
}
