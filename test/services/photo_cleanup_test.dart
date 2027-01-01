import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mama_fufood/core/constants.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/cache_leftovers.dart';
import 'package:mama_fufood/services/photo_service.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'fake_cloud.dart';
import 'photo_helpers.dart';

/// 照片暫存最多留 7 天。不用真的等:把檔案時間改成 8 天前。
void main() {
  late Directory root;
  late Store store;
  late FakeCloud cloud;
  late PhotoService photos;
  var signedIn = true, photosOn = true, recordsOn = false, rightAccount = true;

  File own(String id) => File('${root.path}/support/photos/$id.jpg');
  File cached(String id) => File('${root.path}/tmp/photo_cloud/$id.jpg');
  Future<void> age(File f, Duration d) => f.setLastModified(DateTime.now().subtract(d));
  Future<PhotoRow?> row(String id) =>
      (store.db.select(store.db.photos)..where((x) => x.id.equals(id))).getSingleOrNull();

  /// 使用者剛加的照片(存在手機、還沒上傳)。
  Future<void> addPhoto(String id, {String? recordId}) async {
    await addRecord(store, id: recordId, photoIds: [id]);
    await photos.importPhoto(id, recordId ?? 'r', id.codeUnits);
    await own(id).setLastModified(DateTime.now());
  }

  setUp(() async {
    signedIn = photosOn = rightAccount = true;
    recordsOn = false;
    root = await Directory.systemTemp.createTemp('mff_clean_');
    PathProviderPlatform.instance = TempPaths(root.path);
    store = Store(AppDb(NativeDatabase.memory()));
    cloud = FakeCloud();
    photos = PhotoService(store,
        cloud: () => signedIn ? cloud : null,
        cloudEnabled: () async => photosOn,
        recordsSynced: () async => recordsOn,
        rightAccount: () async => rightAccount);
  });

  tearDown(() async {
    await store.db.close();
    await root.delete(recursive: true);
  });

  test('上傳後正本轉成暫存；7 天內留著，超過 7 天沒看才刪，再看時重新下載', () async {
    await addPhoto('a');
    await photos.processCloud();
    expect(cloud.visible, ['a.jpg']);
    expect(own('a').existsSync(), isFalse);
    expect(cached('a').existsSync(), isTrue);

    await age(cached('a'), const Duration(days: 6));
    await photos.processCloud();
    expect(cached('a').existsSync(), isTrue, reason: '還沒到期');

    await age(cached('a'), const Duration(days: 8));
    await photos.processCloud();
    expect(cached('a').existsSync(), isFalse);

    expect(await (await photos.resolve('a'))!.readAsBytes(), 'a'.codeUnits);
    expect(cached('a').existsSync(), isTrue);
  });

  test('看過就重新計算 7 天', () async {
    await addPhoto('a');
    await photos.processCloud();
    await age(cached('a'), const Duration(days: 8));
    await photos.resolve('a');
    await photos.processCloud();
    expect(cached('a').existsSync(), isTrue);
  });

  test('匯入的（沒人看過）上傳後直接刪，不留暫存；之前匯入寫回來的正本也會清掉', () async {
    await addRecord(store, photoIds: ['a']);
    await photos.importPhoto('a', 'r', 'a'.codeUnits);
    await photos.processCloud();
    expect(own('a').existsSync() || cached('a').existsSync(), isFalse);

    // 已經在雲端的照片又被匯入寫回來一份。
    await photos.importPhoto('a', 'r', 'a'.codeUnits);
    await photos.processCloud();
    expect(own('a').existsSync() || cached('a').existsSync(), isFalse);
    expect(cloud.visible, ['a.jpg']);
  });

  test('雲端沒有回報 MD5：手機上的正本不刪', () async {
    cloud.noMd5 = true;
    await addPhoto('a');
    await photos.processCloud();
    expect(own('a').existsSync(), isTrue);
  });

  test('到期時雲端那份已經不在（或在垃圾桶）：手機上是最後一份，留下來重新上傳', () async {
    await addPhoto('a');
    await photos.processCloud();
    cloud.files.values.single.trashed = true;
    await age(cached('a'), const Duration(days: 8));
    await photos.processCloud();
    expect(cloud.visible, ['a.jpg'], reason: '重新上傳了');
    expect(await photos.bytesOf('a'), 'a'.codeUnits);
  });

  test('到期時雲端同名的是別的檔案（或沒說 MD5）：不刪，留下來重新上傳', () async {
    await addPhoto('a');
    await photos.processCloud();
    // 雲端那一份被換成別的內容(壞掉的、同名的別的檔案)。
    cloud.files.values.single.bytes = 'other'.codeUnits;
    await age(cached('a'), const Duration(days: 8));
    await photos.processCloud();
    expect([for (final e in cloud.files.values) String.fromCharCodes(e.bytes)], contains('a'), reason: '這是這一張的最後一份,重新上傳了');
    expect(await photos.bytesOf('a'), 'a'.codeUnits);
  });

  test('已經上傳、手機還留著正本，雲端那一份卻是別的檔案：重新上傳，傳好才放掉正本', () async {
    await addRecord(store, photoIds: ['a']);
    cloud.noMd5 = true; // 上傳時沒說 MD5:正本先留著
    await photos.importPhoto('a', 'r', 'a'.codeUnits);
    await photos.processCloud();
    expect(own('a').existsSync(), isTrue);
    cloud.files.values.single
      ..hideMd5 = false
      ..bytes = 'other'.codeUnits;
    cloud.noMd5 = false;
    await photos.processCloud();
    await photos.processCloud();
    expect([for (final e in cloud.files.values) String.fromCharCodes(e.bytes)], contains('a'), reason: '重新上傳了');
    expect(own('a').existsSync(), isFalse, reason: '傳好、核對過才放掉');
    expect(await photos.bytesOf('a'), 'a'.codeUnits);
  });

  test('資料夾找過一次就記住，不是每一輪上傳都找；被永久刪掉時，同一輪重新找再傳', () async {
    await addPhoto('a', recordId: 'r1');
    await photos.processCloud();
    await addPhoto('b', recordId: 'r2');
    await photos.processCloud();
    expect(cloud.folderLookups, 1);

    cloud.deleteFolders();
    await addPhoto('d', recordId: 'r4');
    await photos.processCloud();
    expect(cloud.folderLookups, 2);
    expect(cloud.visible, contains('d.jpg'));
    expect(own('d').existsSync(), isFalse);
  });

  test('資料夾被丟進垃圾桶：這一輪停下來告訴使用者，不在同一輪自己建新的；放進垃圾桶的那一份刪掉', () async {
    await addPhoto('a', recordId: 'r1');
    await photos.processCloud();
    expect(cloud.folderLookups, 1);

    cloud.trashFolders();
    await addPhoto('b', recordId: 'r2');
    await addPhoto('c', recordId: 'r3');
    await photos.processCloud();
    expect(cloud.folderLookups, 1, reason: '這一輪不再找(找的時候會建新的資料夾)');
    expect(cloud.files.values.where((e) => e.name == 'b.jpg' || e.name == 'c.jpg'), isEmpty, reason: '放錯地方的那一份刪掉,下一張也不傳');
    expect(own('b').existsSync() && own('c').existsSync(), isTrue, reason: '手機上的留著');
    final trashedFolder = await store.getSetting(Keys.photosFolderTrashed);
    expect(trashedFolder, startsWith('folder:0:'), reason: '設定頁要說資料夾在垃圾桶裡;記著是哪一個資料夾');

    // 下一輪:跟沒有被丟進垃圾桶時一樣重新找資料夾(會建新的)再傳。傳進新的資料夾不算數:
    // 舊的那個還在垃圾桶裡,裡面的照片只剩那一份,提示一直留著。
    await photos.processCloud();
    expect(cloud.folderLookups, 2);
    expect(cloud.visible, containsAll(['b.jpg', 'c.jpg']));
    expect(await store.getSetting(Keys.photosFolderTrashed), trashedFolder);
    await photos.processCloud();
    expect(await store.getSetting(Keys.photosFolderTrashed), trashedFolder);

    // 使用者把它還原:下一輪拿掉提示。
    cloud.restoreFolders();
    await photos.processCloud();
    expect(await store.getSetting(Keys.photosFolderTrashed), isNull);
  });

  test('一次傳好幾張、其中一張發現資料夾在垃圾桶：同一輪其他張不再找資料夾、不建新的', () async {
    await addPhoto('a', recordId: 'r1');
    await photos.processCloud();
    cloud.trashFolders();
    final more = ['p1', 'p2', 'p3', 'p4', 'p5', 'p6'];
    for (final (i, id) in more.indexed) {
      await addPhoto(id, recordId: 'm$i');
    }
    await photos.processCloud();
    expect(cloud.folderLookups, 1, reason: '這一輪沒有再找(找的時候會建新的資料夾)');
    for (final id in more) {
      expect(cloud.files.values.where((e) => e.name == '$id.jpg'), isEmpty, reason: '垃圾桶裡沒有留下傳錯的');
      expect(own(id).existsSync(), isTrue);
    }
    expect(await store.getSetting(Keys.photosFolderTrashed), isNotNull);

    // 下一輪:重新找資料夾(建新的)再傳。
    await photos.processCloud();
    expect(cloud.folderLookups, 2);
    expect(cloud.visible, containsAll([for (final id in more) '$id.jpg']));
  });

  test('在垃圾桶的資料夾後來被永久刪掉：拿掉提示', () async {
    await addPhoto('a', recordId: 'r1');
    await photos.processCloud();
    cloud.trashFolders();
    await addPhoto('b', recordId: 'r2');
    await photos.processCloud();
    expect(await store.getSetting(Keys.photosFolderTrashed), isNotNull);
    cloud.deleteFolders();
    await photos.processCloud();
    expect(await store.getSetting(Keys.photosFolderTrashed), isNull);
  });

  test('到期但問不到雲端（沒網路、沒登入、登入別的帳號）：先留著', () async {
    await addPhoto('a');
    await photos.processCloud();
    await age(cached('a'), const Duration(days: 8));
    cloud.offline = true;
    await photos.processCloud();
    cloud.offline = false;
    signedIn = false;
    await photos.processCloud();
    signedIn = true;
    rightAccount = false;
    await photos.processCloud();
    expect(cached('a').existsSync(), isTrue);
    rightAccount = true;
    await photos.processCloud();
    expect(cached('a').existsSync(), isFalse);
  });

  test('沒有紀錄在用的照片檔會清掉；還在用的不動', () async {
    await addPhoto('used');
    photosOn = false;
    for (final f in [own('orphan'), cached('orphan'), File('${cached('x').path}.1.part')]) {
      await f.create(recursive: true);
      await age(f, const Duration(hours: 2));
    }
    await photos.cleanup(onlyOld: true);
    expect(own('orphan').existsSync(), isTrue, reason: '從背景回來時只清超過 7 天的');
    expect(File('${cached('x').path}.1.part').existsSync(), isFalse, reason: '下載到一半、早就中斷的');
    await photos.cleanup();
    expect(own('orphan').existsSync() || cached('orphan').existsSync(), isFalse);
    expect(own('used').existsSync(), isTrue);
  });

  test('匯出用的照片讀完不留在手機上', () async {
    await addPhoto('a');
    await photos.processCloud();
    await cached('a').delete();
    expect(await photos.bytesOf('a'), 'a'.codeUnits);
    expect(cached('a').parent.listSync(), isEmpty);
  });

  test('刪照片：有開紀錄同步時，別支手機上傳的那一份也刪；沒開時不動別人的', () async {
    Future<void> fromOtherPhone(String id) =>
        cloud.upload('f', '$id.jpg', Stream.value([1]), 1, 'image/jpeg');
    await fromOtherPhone('a');
    await photos.remove('a');
    await photos.processCloud();
    expect(cloud.visible, ['a.jpg']);
    recordsOn = true;
    await photos.remove('a');
    await photos.processCloud();
    expect(cloud.visible, isEmpty);
    expect(await row('a'), isNull);
  });

  test('標記待刪之後又有紀錄用到：不刪雲端的', () async {
    await addPhoto('a', recordId: 'r1');
    await photos.processCloud();
    signedIn = false;
    await photos.remove('a');
    signedIn = true;
    await photos.processCloud();
    expect(cloud.visible, ['a.jpg']);
    expect((await row('a'))!.deleteFromCloud, isFalse);
  });

  test('刪除寶寶：找得到別支手機上傳的照片', () async {
    await addPhoto('mine');
    await photos.processCloud();
    await cloud.upload('f', 'other.jpg', Stream.value([1]), 1, 'image/jpeg');
    await cloud.upload('f', 'another_baby.jpg', Stream.value([1]), 1, 'image/jpeg');
    final ids = await photos.cloudFileIds(['mine', 'other'], byName: cloud);
    expect({for (final id in ids) cloud.files[id]!.name}, {'mine.jpg', 'other.jpg'});
    await photos.deleteFromPhone(['mine']);
    expect(cached('mine').existsSync(), isFalse);
  });

  test('選檔、存檔與匯出匯入留下的：開 App 全部清，其他時候只清超過 7 天的；別的檔案不動', () async {
    final tmp = '${root.path}/tmp';
    const uuid = '9d8e7f6a-5b4c-4d3e-8f2a-1b0c9d8e7f6a';
    final left = [
      File('$tmp/$uuid/IMG_1.jpg'),
      File('$tmp/file_picker/$uuid/a.mff'),
      File('$tmp/file_picker_save/save123.tmp'),
      File('$tmp/photo_draft/x.jpg'),
      File('$tmp/export_1/data.zip'),
      File('$tmp/import_1/y.jpg'),
    ];
    final other = File('$tmp/other/keep.txt');
    for (final f in [...left, other]) {
      await f.create(recursive: true);
    }
    const leftovers = CacheLeftovers();
    await leftovers.sweep(olderThan: Timing.cacheKeep);
    expect(left.every((f) => f.existsSync()), isTrue);

    await leftovers.removePicked(left[1].path);
    expect(left[1].existsSync(), isFalse);
    final mine = await File('${root.path}/mine.mff').create();
    await leftovers.removePicked(mine.path);
    expect(mine.existsSync(), isTrue, reason: '使用者自己的檔案');

    await leftovers.sweep();
    expect(left.any((f) => f.existsSync()), isFalse);
    expect(other.existsSync(), isTrue);
  });

  test('選擇器複製的那一份搬進工作資料夾；系統清掉暫存也還在。使用者自己的檔案不動', () async {
    const leftovers = CacheLeftovers();
    const uuid = '9d8e7f6a-5b4c-4d3e-8f2a-1b0c9d8e7f6a';
    final copy = await File('${root.path}/tmp/$uuid/IMG_1.jpg').create(recursive: true);
    await copy.writeAsBytes([1, 2, 3]);
    final taken = await leftovers.take(copy.path);
    expect(copy.parent.existsSync(), isFalse, reason: '外掛建的資料夾也不留');
    Directory('${root.path}/tmp').deleteSync(recursive: true);
    expect(taken.readAsBytesSync(), [1, 2, 3]);
    await leftovers.removePicked(taken.path);
    expect(taken.existsSync(), isFalse);

    await Directory('${root.path}/tmp').create();
    final mine = await File('${root.path}/mine.mff').create();
    expect((await leftovers.take(mine.path)).path, mine.path);
    expect(mine.existsSync(), isTrue);
  });

  test('工作資料夾：開 App 時全部清；回到 App 時只清超過 7 天的，還沒存檔的照片不清', () async {
    final draft = File('${(await CacheLeftovers.workDir(CacheLeftovers.draftFolder)).path}/a.jpg');
    final picked = File('${(await CacheLeftovers.workDir(CacheLeftovers.pickedFolder)).path}/b.jpg');
    final export = File('${(await CacheLeftovers.workDir('${CacheLeftovers.exportPrefix}1')).path}/data.zip');
    for (final f in [draft, picked, export]) {
      await f.create();
    }
    await picked.setLastModified(DateTime.now().subtract(Timing.cacheKeep + const Duration(hours: 1)));
    await draft.setLastModified(DateTime.now().subtract(Timing.cacheKeep + const Duration(hours: 1)));
    const leftovers = CacheLeftovers();
    await leftovers.sweep(olderThan: Timing.cacheKeep);
    expect([draft, picked, export].map((f) => f.existsSync()), [true, false, true]);
    await leftovers.sweep();
    expect([draft, export].any((f) => f.existsSync()), isFalse);
  });
}
