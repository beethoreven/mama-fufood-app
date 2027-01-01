import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mama_fufood/core/constants.dart';
import 'package:mama_fufood/core/text.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/domain/record.dart';
import 'package:mama_fufood/services/api_client.dart';
import 'package:mama_fufood/services/cache_leftovers.dart';
import 'package:mama_fufood/services/drive_transfer.dart';
import 'package:mama_fufood/services/export_service.dart';
import 'package:mama_fufood/services/import_service.dart';
import 'package:mama_fufood/services/photo_service.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'fake_cloud.dart';
import 'photo_helpers.dart';

class _NoApi implements ApiClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// 匯出再匯入,走真正的加密檔。
void main() {
  const photo = '9d8e7f6a-5b4c-4d3e-8f2a-1b0c9d8e7f6a';
  late Directory root;
  late Store store;
  late FakeCloud cloud;
  late PhotoService photos;
  late ImportService importer;
  late FeedRecord record;
  var photosOn = true;

  setUp(() async {
    photosOn = true;
    root = await Directory.systemTemp.createTemp('mff_import_');
    PathProviderPlatform.instance = TempPaths(root.path);
    store = Store(AppDb(NativeDatabase.memory()));
    cloud = FakeCloud();
    photos = PhotoService(store, cloud: () => cloud, cloudEnabled: () async => photosOn);
    importer = ImportService(store: store, photos: photos, api: _NoApi(), appVersion: () => '3.1.0');
    await store.addBaby('小寶');
    record = await addRecord(store, note: '原本的', photoIds: [photo]);
    await photos.importPhoto(photo, record.id, [1, 2, 3]);
    await photos.processCloud();
  });

  tearDown(() async {
    await store.db.close();
    await root.delete(recursive: true);
  });

  Future<File> export() async {
    final done = await ExportService(store: store, photos: photos, appVersion: () => '3.1.0').run(cloud);
    final f = File('${root.path}/a.mff');
    await f.writeAsBytes(cloud.files.values.singleWhere((e) => e.name == done.fileName).bytes);
    return f;
  }

  Future<void> import(File f, {bool replace = false}) async {
    photosOn = false; // 匯入前會先關掉雲端開關
    final plan = await importer.prepare(f, cloud);
    await importer.apply(plan, {for (final m in plan.conflicts) m.file.name: replace});
    await importer.cleanup(plan);
    await photos.processCloud();
  }

  test('匯入選「取代」：雲端照片還在，重新打開開關後也不會不見', () async {
    final file = await export();
    await store.saveRecord(recordWith(id: record.id, note: '改過', photoIds: [photo]), isNew: false);
    await import(file, replace: true);
    expect((await store.record(record.id))!.note, '原本的');
    expect(cloud.visible, contains('$photo.jpg'));

    photosOn = true;
    await photos.processCloud();
    expect(cloud.visible.where((n) => n == '$photo.jpg'), hasLength(1));
    expect(await photos.bytesOf(photo), [1, 2, 3]);
    expect(File('${root.path}/support/photos/$photo.jpg').existsSync(), isFalse, reason: '雲端有了，手機不留正本');
  });

  test('取代後沒有紀錄在用的照片，還是會從雲端刪掉', () async {
    final file = await export();
    final extra = await addRecord(store, photoIds: ['extra']);
    await photos.importPhoto('extra', extra.id, [9]);
    await photos.processCloud();
    await import(file, replace: true);
    expect(cloud.visible, isNot(contains('extra.jpg')));
    expect(cloud.visible, contains('$photo.jpg'));
  });

  test('改名之後匯入改名前的檔案：改名後的寶寶的紀錄不動，匯入的用新的編號', () async {
    final file = await export();
    await store.renameBaby(1, '大寶');
    await store.saveRecord(recordWith(id: record.id, note: '改名後寫的', photoIds: [photo]), isNew: false);
    await import(file);

    final babies = await store.babies();
    expect(babies.map((b) => b.name), ['大寶', '小寶']);
    final mine = await store.watchAll(babies[0].seq).first, imported = await store.watchAll(babies[1].seq).first;
    expect(mine.single.note, '改名後寫的');
    expect(mine.single.photoIds, [photo]);
    expect(imported.single.note, '原本的');
    expect(imported.single.id, isNot(record.id));
    expect(imported.single.photoIds.single, isNot(photo));
    expect(await photos.bytesOf(imported.single.photoIds.single), [1, 2, 3]);
  });

  group('匯出時照片只在雲端', () {
    setUp(() async {
      for (final dir in ['support/photos', 'cache/photos']) {
        final f = File('${root.path}/$dir/$photo.jpg');
        if (f.existsSync()) f.deleteSync();
      }
      expect(await photos.bytesOf(photo), [1, 2, 3], reason: '雲端有');
    });

    ExportService exporter() => ExportService(
        store: store, photos: photos, appVersion: () => '3.1.0', 
        patience: () => Patience(waits: List.filled(3, const Duration(milliseconds: 1)), giveUp: Duration.zero));

    /// 匯出的工作資料夾還在的。
    List<String> left() => [
          for (final e in root.listSync(recursive: true))
            if (e.uri.pathSegments.any((s) => s.startsWith(CacheLeftovers.exportPrefix))) e.path,
        ];

    test('做到一半系統清空暫存資料夾：匯出、匯入都照樣完成', () async {
      void purge() {
        final tmp = Directory('${root.path}/tmp');
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      }

      final done = await exporter().run(cloud, progress: (_) => purge());
      final f = File('${root.path}/purged.mff');
      await f.writeAsBytes(cloud.files.values.singleWhere((e) => e.name == done.fileName).bytes);
      final plan = await importer.prepare(f, cloud, progress: (_) => purge());
      purge();
      expect(plan.dir.listSync(), isNotEmpty);
      await importer.cleanup(plan);
      expect(left(), isEmpty);
    });

    test('中途失敗：暫存的工作檔都清掉', () async {
      cloud.brokenDownloads = 99;
      await expectLater(exporter().run(cloud), throwsA(isA<ExportProblem>()));
      expect(left(), isEmpty, reason: '下載照片時失敗');

      cloud.brokenDownloads = 0;
      cloud.full = true;
      var worked = false;
      await expectLater(
          exporter().run(cloud, progress: (_) => worked = worked || left().any((f) => f.endsWith('out.mff'))), throwsA(isA<ExportProblem>()));
      expect(worked, isTrue, reason: '上傳前工作檔真的在');
      expect(left(), isEmpty, reason: '上傳時失敗');
    });

    test('同時下載好幾張，每一張放進去都是完整的', () async {
      final ids = [for (var i = 0; i < 20; i++) newId()];
      for (final (i, id) in ids.indexed) {
        cloud.files['many$i'] = FakeEntry('$id.jpg', List.filled(500 + i, i), {}, appData: false);
      }
      for (var i = 0; i < 20; i += 3) {
        await addRecord(store, photoIds: ids.sublist(i, i + 3 > 20 ? 20 : i + 3));
      }
      var now = 0, most = 0;
      cloud.beforeDownload = () async {
        if (++now > most) most = now;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        now--;
      };
      final steps = <String>[];
      final done = await exporter().run(cloud, progress: steps.add);
      cloud.beforeDownload = null;
      expect(done.photos, 21, reason: '20 張加上原本那一張');
      expect(most, TransferSpec.photosAtOnce);
      expect(steps, containsAllInOrder(['整理照片 0／21', '整理照片 21／21']));

      final f = File('${root.path}/many.mff');
      await f.writeAsBytes(cloud.files.values.singleWhere((e) => e.name == done.fileName).bytes);
      final plan = await importer.prepare(f, cloud);
      for (final (i, id) in ids.indexed) {
        final packed = [
          for (final e in root.listSync(recursive: true))
            if (e is File && e.path.contains(CacheLeftovers.importPrefix) && e.path.endsWith('$id.jpg')) e,
        ];
        expect(packed.single.readAsBytesSync(), List.filled(500 + i, i));
      }
      await importer.cleanup(plan);
    });

    test('下載時斷線：等恢復後接著做，匯出成功', () async {
      cloud.brokenDownloads = 2;
      final steps = <String>[];
      final done = await exporter().run(cloud, progress: steps.add);
      expect(done.photos, 1);
      expect(cloud.brokenDownloads, 0);
      expect(steps, contains(contains('網路中斷')));
    });

    test('一直連不上：試完次數才說沒有匯出', () async {
      cloud.brokenDownloads = 99;
      await expectLater(exporter().run(cloud), throwsA(isA<ExportProblem>()));
      expect(cloud.brokenDownloads, 95);
    });

    test('雲端找不到那張照片：不重試', () async {
      cloud.files.removeWhere((_, e) => e.name == '$photo.jpg');
      final steps = <String>[];
      await expectLater(exporter().run(cloud, progress: steps.add), throwsA(isA<ExportProblem>()));
      expect(steps, isNot(contains(contains('網路中斷'))));
    });
  });
}
