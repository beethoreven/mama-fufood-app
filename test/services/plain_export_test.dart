import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/api_client.dart';
import 'package:mama_fufood/services/auth_service.dart';
import 'package:mama_fufood/services/cache_leftovers.dart';
import 'package:mama_fufood/services/drive_store.dart';
import 'package:mama_fufood/services/drive_transfer.dart';
import 'package:mama_fufood/services/export_format.dart';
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

/// 沒有登入的雲端:任何操作都丟 NotSignedIn。
class _SignedOutCloud implements CloudStore {
  var calls = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls++;
    throw const NotSignedIn();
  }
}

/// 雲端硬碟拒絕(沒有權限)。
class _RefusingCloud implements CloudStore {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw const CloudError('unauthorized', '雲端硬碟的權限不足，請重新登入');
}

/// 不加密匯出:不需要登入,做出的 zip 在另一支手機(全新的資料庫)不用登入就能匯入。
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const local = '9d8e7f6a-5b4c-4d3e-8f2a-1b0c9d8e7f6a';
  const cloudOnly = '1a2b3c4d-5e6f-4a1b-8c2d-3e4f5a6b7c8d';
  late Directory root;
  late Store store;
  late FakeCloud cloud;
  late PhotoService photos;
  late CloudStore? Function() current;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('mff_plain_');
    PathProviderPlatform.instance = TempPaths(root.path);
    store = Store(AppDb(NativeDatabase.memory()));
    cloud = FakeCloud();
    current = () => cloud;
    photos = PhotoService(store, cloud: () => current(), cloudEnabled: () async => true);
    final baby = await store.addBaby('小寶');
    await store.setSetting(Keys.weekStart, 'sunday');
    // 只在雲端的那張:先傳上雲端,再把手機上的刪掉。
    final up = await addRecord(store, babySeq: baby.seq, note: '雲端的照片', photoIds: [cloudOnly]);
    await photos.importPhoto(cloudOnly, up.id, [7, 7, 7]);
    await photos.processCloud();
    for (final f in root.listSync(recursive: true)) {
      if (f is File && f.path.endsWith('$cloudOnly.jpg')) f.deleteSync();
    }
    expect(await photos.bytesOf(cloudOnly), [7, 7, 7], reason: '雲端有');
    final rec = await addRecord(store, babySeq: baby.seq, note: '手機上的照片', photoIds: [local]);
    await photos.importPhoto(local, rec.id, [1, 2, 3]);
    final second = await store.addBaby('二寶');
    await addRecord(store, babySeq: second.seq, note: '沒有照片');
  });

  tearDown(() async {
    await store.db.close();
    await root.delete(recursive: true);
  });

  ExportService exporter() => ExportService(
      store: store,
      photos: photos,
      appVersion: () => '3.8.0',
      patience: () => Patience(waits: List.filled(3, const Duration(milliseconds: 1)), giveUp: Duration.zero));

  /// 匯出用的工作資料夾還在的。
  List<String> left() => [
        for (final e in root.listSync(recursive: true))
          if (e.uri.pathSegments.any((s) => s.startsWith(CacheLeftovers.exportPrefix))) e.path,
      ];

  /// 「使用者選的位置」:把串流寫進 [to]。
  Future<Uri?> Function(File zip, String name) saveTo(File to) => (zip, name) async {
        await zip.openRead().pipe(to.openWrite());
        return Uri.file(to.path);
      };

  /// 在全新的手機(另一個資料庫)匯入,不用登入、沒有雲端。
  Future<(Store, PhotoService)> importFresh(File file) async {
    final other = Store(AppDb(NativeDatabase.memory()));
    final otherPhotos = PhotoService(other, cloud: () => null, cloudEnabled: () async => false);
    final importer = ImportService(store: other, photos: otherPhotos, api: _NoApi(), appVersion: () => '3.8.0');
    final plan = await importer.prepare(file, null, plainApproved: true);
    await importer.apply(plan, const {});
    await importer.cleanup(plan);
    return (other, otherPhotos);
  }

  group('驗收：沒有登入也能匯出，換一支手機不用登入也能匯入', () {
    for (final (label, signedOut) in <(String, CloudStore? Function())>[
      ('雲端的每個操作都丟 NotSignedIn', () => _SignedOutCloud()),
      ('取雲端時就丟 NotSignedIn', () => throw const NotSignedIn()),
      ('沒有雲端（沒登入）', () => null),
    ]) {
      test(label, () async {
        current = signedOut;
        final out = File('${root.path}/out.zip');
        final done = (await exporter().runPlain(save: saveTo(out)))!;
        expect(done.babies, 2);
        expect(done.records, 3);
        expect(done.photos, 1, reason: '手機上的那張');
        expect(done.missing, 1, reason: '只在雲端的那張拿不到');
        expect(done.fileName, matches(RegExp(r'^媽媽記副食品_不加密_\d{8}_\d{6}\.zip$')));
        expect(left(), isEmpty, reason: '暫存的 zip 已刪');

        // 就是一般匯出檔裡面的那個 zip:沒有加密檔頭、同樣的格式版本。
        final head = out.readAsBytesSync().sublist(0, 4);
        expect(head, [0x50, 0x4b, 0x03, 0x04]);
        final archive = ZipDecoder().decodeBytes(out.readAsBytesSync());
        final data = jsonDecode(utf8.decode(archive.findFile('data.json')!.readBytes()!)) as Map;
        expect(data['format_version'], ExportFormat.version);
        expect(archive.map((e) => e.name).toSet(), {'data.json', 'photos/$local.jpg'});

        final (other, otherPhotos) = await importFresh(out);
        expect((await other.babies()).map((b) => b.name), ['小寶', '二寶']);
        final all = [for (final b in await other.babies()) ...await other.watchAll(b.seq).first];
        expect(all.map((r) => r.note).toSet(), {'雲端的照片', '手機上的照片', '沒有照片'});
        expect(all.singleWhere((r) => r.note == '手機上的照片').photoIds, [local]);
        expect(all.singleWhere((r) => r.note == '雲端的照片').photoIds, isEmpty, reason: '沒放進來的照片從紀錄拿掉，匯入才不會整份被拒');
        expect(await otherPhotos.bytesOf(local), [1, 2, 3]);
        expect(await other.getSetting(Keys.weekStart), 'sunday');
        await other.db.close();
      });
    }
  });

  group('只在雲端的照片', () {
    test('登入著、拿得到：下載放進去', () async {
      final out = File('${root.path}/out.zip');
      final done = (await exporter().runPlain(save: saveTo(out)))!;
      expect(done.photos, 2);
      expect(done.missing, 0);
      final (other, otherPhotos) = await importFresh(out);
      expect(await otherPhotos.bytesOf(cloudOnly), [7, 7, 7]);
      await other.db.close();
    });

    test('沒有權限、雲端找不到：算沒放進來，繼續做', () async {
      current = () => _RefusingCloud();
      expect((await exporter().runPlain(save: saveTo(File('${root.path}/a.zip'))))!.missing, 1);
      current = () => cloud;
      cloud.files.removeWhere((_, e) => e.name == '$cloudOnly.jpg');
      final done = (await exporter().runPlain(save: saveTo(File('${root.path}/b.zip'))))!;
      expect(done.missing, 1);
      expect(done.photos, 1);
    });

    test('手機空間不足：整份中止，暫存清掉，不會叫人選存放位置', () async {
      cloud.phoneFullAfter = 0;
      var asked = false;
      await expectLater(
          exporter().runPlain(save: (zip, name) async {
            asked = true;
            return null;
          }),
          throwsA(isA<ExportProblem>().having((e) => e.message, 'message', contains('空間不足'))));
      expect(asked, isFalse);
      expect(left(), isEmpty);
    });

    test('一直連不上：跟一般匯出一樣試完才放棄，整份中止', () async {
      cloud.brokenDownloads = 99;
      await expectLater(exporter().runPlain(save: (zip, name) async => Uri.file(zip.path)), throwsA(isA<ExportProblem>()));
      expect(cloud.brokenDownloads, 95);
      expect(left(), isEmpty);
    });

    test('斷線一下：等恢復後接著做', () async {
      cloud.brokenDownloads = 2;
      final steps = <String>[];
      final done = (await exporter().runPlain(save: saveTo(File('${root.path}/out.zip')), progress: steps.add))!;
      expect(done.missing, 0);
      expect(steps, contains(contains('網路中斷')));
    });
  });

  test('確認框寫的大約空間：暫存的 zip 與存檔時另存的一份；只在雲端的照片用估計值', () async {
    final room = await exporter().roomNeededPlain();
    expect(room, greaterThanOrEqualTo(2 * (1024 * 1024 + 3 + 600 * 1024)));
    expect(room, lessThan(2 * (1024 * 1024 + 3 + 600 * 1024) + 64 * 1024));
  });

  group('暫存的 zip 一定刪掉', () {
    test('存檔畫面按取消：回傳 null（沒有存檔），暫存已刪', () async {
      var existed = false;
      final done = await exporter().runPlain(save: (zip, name) async {
        existed = zip.existsSync() && left().isNotEmpty;
        return null;
      });
      expect(existed, isTrue, reason: '存檔時暫存的 zip 真的在');
      expect(done, isNull);
      expect(left(), isEmpty);
    });

    test('寫出失敗：例外照樣丟出，暫存已刪', () async {
      await expectLater(exporter().runPlain(save: (zip, name) async => throw StateError('寫不進去')), throwsStateError);
      expect(left(), isEmpty);
    });
  });

  group('匯入：服務層也要擋', () {
    late ImportService importer;
    late File plain;

    setUp(() async {
      importer = ImportService(store: store, photos: photos, api: _NoApi(), appVersion: () => '3.8.0');
      plain = File('${root.path}/plain.zip');
      await exporter().runPlain(save: saveTo(plain));
    });

    test('沒有確認過的不加密檔：拒絕，不用給雲端也不會去讀', () async {
      final signedOut = _SignedOutCloud();
      await expectLater(importer.prepare(plain, signedOut),
          throwsA(isA<ImportProblem>().having((e) => e.message, 'message', ImportService.plainNotApproved)));
      await expectLater(importer.prepare(plain, null),
          throwsA(isA<ImportProblem>().having((e) => e.message, 'message', ImportService.plainNotApproved)));
      final plan = await importer.prepare(plain, signedOut, plainApproved: true);
      expect(signedOut.calls, 0, reason: '不加密檔不碰雲端');
      expect(plan.header, isNull);
      expect(plan.parsed.babies, hasLength(2));
      await importer.cleanup(plan);
      expect(plain.existsSync(), isTrue, reason: '使用者選的檔案不在匯入時刪掉');
    });

    test('分類：加密的、不加密的、其他', () async {
      await exporter().run(cloud);
      final mff = File('${root.path}/a.mff')..writeAsBytesSync(cloud.files.values.singleWhere((e) => e.name.endsWith('.mff')).bytes);
      final other = File('${root.path}/x.txt')..writeAsStringSync('hello');
      final short = File('${root.path}/empty')..writeAsBytesSync(const []);
      expect(await importer.kindOf(mff), ImportKind.encrypted);
      expect(await importer.kindOf(plain), ImportKind.plain);
      expect(await importer.kindOf(other), ImportKind.other);
      expect(await importer.kindOf(short), ImportKind.other);
      // 確認過也不能拿加密檔不用金鑰匯入。
      await expectLater(importer.prepare(mff, null, plainApproved: true), throwsA(isA<ImportProblem>()));
    });

    test('跟加密檔共用同一套檢查：多了不認得的檔案、路徑跳出資料夾、格式版本不對都拒絕', () async {
      final archive = ZipDecoder().decodeBytes(plain.readAsBytesSync());
      final data = jsonDecode(utf8.decode(archive.findFile('data.json')!.readBytes()!)) as Map<String, Object?>;
      var n = 0;
      Future<void> refused(Archive a) async {
        final f = File('${root.path}/bad${n++}.zip')..writeAsBytesSync(ZipEncoder().encodeBytes(a));
        await expectLater(importer.prepare(f, null, plainApproved: true), throwsA(isA<ImportProblem>()));
      }

      Archive copy({Map<String, Object?>? json, List<ArchiveFile> extra = const []}) {
        final a = Archive()
          ..addFile(ArchiveFile.string('data.json', jsonEncode(json ?? data)))
          ..addFile(ArchiveFile.bytes('photos/$local.jpg', [1, 2, 3]))
          ..addFile(ArchiveFile.bytes('photos/$cloudOnly.jpg', [7, 7, 7]));
        for (final f in extra) {
          a.addFile(f);
        }
        return a;
      }

      await refused(copy(extra: [ArchiveFile.string('evil.sh', 'x')]));
      const stray = '0f1e2d3c-4b5a-4987-8a6b-5c4d3e2f1a0b';
      await refused(copy(extra: [ArchiveFile.string('../photos/$stray.jpg', 'x')]));
      await refused(copy(extra: [ArchiveFile.bytes('photos/$stray.jpg', [9])]));
      await refused(copy(json: {...data, 'format_version': ExportFormat.version + 1}));
      // 對照:原樣重新包一次可以匯入。
      final ok = File('${root.path}/ok.zip')..writeAsBytesSync(ZipEncoder().encodeBytes(copy()));
      final plan = await importer.prepare(ok, null, plainApproved: true);
      await importer.cleanup(plan);
    });
  });
}
