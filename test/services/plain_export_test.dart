import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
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
import 'package:path/path.dart' as p;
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

/// 系統給不出權杖(原本的帳號被停用或從手機移除時可能這樣):每個操作都丟 GoogleSignInException。
class _NoTokenCloud implements CloudStore {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw const GoogleSignInException(code: GoogleSignInExceptionCode.unknownError, description: 'Authorization failed');
}

/// 已知的雲端編號下載時找不到,用檔名找時給不出權杖。
class _ByNameFails implements CloudStore {
  _ByNameFails(this.inner);

  final FakeCloud inner;

  @override
  Future<void> downloadLarge(String fileId, File target, {TransferProgress? progress, Patience? patience}) =>
      throw const CloudError('not_found', '雲端硬碟上找不到這個檔案');

  @override
  Future<CloudFile?> findByName(String name) =>
      throw const GoogleSignInException(code: GoogleSignInExceptionCode.unknownError, description: 'Authorization failed');

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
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
        final done = (await exporter().runPlain(download: true, save: saveTo(out)))!;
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
      final done = (await exporter().runPlain(download: true, save: saveTo(out)))!;
      expect(done.photos, 2);
      expect(done.missing, 0);
      final (other, otherPhotos) = await importFresh(out);
      expect(await otherPhotos.bytesOf(cloudOnly), [7, 7, 7]);
      await other.db.close();
    });

    test('沒有權限、雲端找不到：算沒放進來，繼續做', () async {
      current = () => _RefusingCloud();
      expect((await exporter().runPlain(download: true, save: saveTo(File('${root.path}/a.zip'))))!.missing, 1);
      current = () => cloud;
      cloud.files.removeWhere((_, e) => e.name == '$cloudOnly.jpg');
      final done = (await exporter().runPlain(download: true, save: saveTo(File('${root.path}/b.zip'))))!;
      expect(done.missing, 1);
      expect(done.photos, 1);
    });

    test('手機空間不足：整份中止，暫存清掉，不會叫人選存放位置', () async {
      cloud.phoneFullAfter = 0;
      var asked = false;
      await expectLater(
          exporter().runPlain(download: true, save: (zip, name) async {
            asked = true;
            return null;
          }),
          throwsA(isA<ExportProblem>().having((e) => e.message, 'message', contains('空間不足'))));
      expect(asked, isFalse);
      expect(left(), isEmpty);
    });

    test('一直連不上：跟一般匯出一樣試完才放棄，整份中止', () async {
      cloud.brokenDownloads = 99;
      await expectLater(exporter().runPlain(download: true, save: (zip, name) async => Uri.file(zip.path)), throwsA(isA<ExportProblem>()));
      expect(cloud.brokenDownloads, 95);
      expect(left(), isEmpty);
    });

    test('斷線一下：等恢復後接著做', () async {
      cloud.brokenDownloads = 2;
      final steps = <String>[];
      final done = (await exporter().runPlain(download: true, save: saveTo(File('${root.path}/out.zip')), progress: steps.add))!;
      expect(done.missing, 0);
      expect(steps, contains(contains('網路中斷')));
    });
  });

  test('確認框寫的大約空間：暫存的 zip 與存檔時另存的一份；只在雲端的照片用估計值', () async {
    final room = await exporter().roomNeededPlain();
    expect(room, greaterThanOrEqualTo(2 * (1024 * 1024 + 3 + 600 * 1024)));
    expect(room, lessThan(2 * (1024 * 1024 + 3 + 600 * 1024) + 64 * 1024));
  });

  group('只在雲端的照片由使用者選', () {
    test('數只在雲端的照片：只看手機，不碰雲端', () async {
      var asked = 0;
      current = () {
        asked++;
        return cloud;
      };
      final ops = cloud.ops;
      expect(await exporter().cloudOnlyPhotos(), 1);
      expect(asked, 0);
      expect(cloud.ops, ops);
      // 只在雲端的那筆刪掉之後就沒有了(不用問使用者)。
      final up = (await store.watchAll(1).first).singleWhere((r) => r.note == '雲端的照片');
      await store.deleteRecord(up.id);
      expect(await exporter().cloudOnlyPhotos(), 0);
    });

    test('只匯出手機上有的：雲端一次都沒碰，數量正確，換一支手機匯入得了', () async {
      var asked = 0;
      final signedOut = _SignedOutCloud();
      current = () {
        asked++;
        return signedOut;
      };
      final ops = cloud.ops;
      final out = File('${root.path}/out.zip');
      final done = (await exporter().runPlain(download: false, save: saveTo(out)))!;
      expect(asked, 0, reason: '連取雲端都沒有');
      expect(signedOut.calls, 0);
      expect(cloud.ops, ops);
      expect(done.photos, 1);
      expect(done.missing, 1);
      final (other, otherPhotos) = await importFresh(out);
      final all = [for (final b in await other.babies()) ...await other.watchAll(b.seq).first];
      expect(all, hasLength(3));
      expect(all.singleWhere((r) => r.note == '雲端的照片').photoIds, isEmpty);
      expect(await otherPhotos.bytesOf(local), [1, 2, 3]);
      await other.db.close();
    });

    for (final (label, broken) in <(String, CloudStore Function())>[
      ('每個操作都給不出權杖', () => _NoTokenCloud()),
      // 已知的雲端編號找不到,改用檔名找時才給不出權杖(對應 GoogleDriveStore 在 try 外面拿權杖的那條路)。
      ('用檔名找照片時給不出權杖', () => _ByNameFails(cloud)),
    ]) {
      test('下載後放進來：$label → 中止，提醒可以改選只匯出手機上有的；暫存清掉', () async {
        current = broken;
        var asked = false;
        await expectLater(
            exporter().runPlain(
                download: true,
                save: (zip, name) async {
                  asked = true;
                  return null;
                }),
            throwsA(isA<ExportProblem>().having((e) => e.message, 'message', endsWith(phoneOnlyHint))));
        expect(asked, isFalse);
        expect(left(), isEmpty);
      });
    }

    test('下載後放進來：一直連不上也提醒可以改選', () async {
      cloud.brokenDownloads = 99;
      await expectLater(exporter().runPlain(download: true, save: (zip, name) async => Uri.file(zip.path)),
          throwsA(isA<ExportProblem>().having((e) => e.message, 'message', allOf(contains('網路'), endsWith(phoneOnlyHint)))));
    });
  });

  test('存檔時一段 1 MiB', () async {
    final f = File('${root.path}/big.bin')..writeAsBytesSync(List.filled(2 * 1024 * 1024 + 512 * 1024, 5));
    final sizes = [await for (final c in ExportService.chunks(f)) c.length];
    expect(sizes, [1024 * 1024, 1024 * 1024, 512 * 1024]);
  });

  group('工作資料夾刪不掉：只記下來，已經完成的匯出不能說成失敗', () {
    /// 讓放工作資料夾的地方不能刪東西,做完 [body] 再改回來。
    Future<T> locked<T>(Future<T> Function(void Function() lock) body) async {
      final tmpRoot = '${root.path}/support/work';
      try {
        return await body(() => Process.runSync('chmod', ['555', tmpRoot]));
      } finally {
        Process.runSync('chmod', ['755', tmpRoot]);
      }
    }

    test('不加密匯出', () async {
      final out = File('${root.path}/out.zip');
      final done = await locked((lock) => exporter().runPlain(
          download: false,
          save: (zip, name) async {
            await zip.copy(out.path);
            lock();
            return Uri.file(out.path);
          }));
      expect(done, isNotNull);
      expect(left(), isNotEmpty, reason: '真的沒刪掉(下次開 App 時清)');
      await const CacheLeftovers().sweep();
      expect(left(), isEmpty);
    });

    test('一般匯出', () async {
      final done = await locked((lock) => exporter().run(cloud, progress: (step) {
            if (step == '驗證') lock();
          }));
      expect(cloud.files.values.where((e) => e.name == done.fileName), hasLength(1));
      expect(left(), isNotEmpty);
    });
  });

  group('暫存的 zip 一定刪掉', () {
    test('存檔畫面按取消：回傳 null（沒有存檔），暫存已刪', () async {
      var existed = false;
      final done = await exporter().runPlain(download: true, save: (zip, name) async {
        existed = zip.existsSync() && left().isNotEmpty;
        return null;
      });
      expect(existed, isTrue, reason: '存檔時暫存的 zip 真的在');
      expect(done, isNull);
      expect(left(), isEmpty);
    });

    test('寫出失敗：例外照樣丟出，暫存已刪', () async {
      await expectLater(exporter().runPlain(download: true, save: (zip, name) async => throw StateError('寫不進去')), throwsStateError);
      expect(left(), isEmpty);
    });
  });

  group('匯入：服務層也要擋', () {
    late ImportService importer;
    late File plain;

    setUp(() async {
      importer = ImportService(store: store, photos: photos, api: _NoApi(), appVersion: () => '3.8.0');
      plain = File('${root.path}/plain.zip');
      await exporter().runPlain(download: true, save: saveTo(plain));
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

    group('解開時數實際的位元組，不只信 zip 宣告的大小', () {
      late Map<String, Object?> data;
      setUp(() {
        final archive = ZipDecoder().decodeBytes(plain.readAsBytesSync());
        data = jsonDecode(utf8.decode(archive.findFile('data.json')!.readBytes()!)) as Map<String, Object?>;
      });
      tearDown(() => ImportService.dataJsonMax = 64 * 1024 * 1024);

      /// data.json 後面加很多空白(還是合法的 JSON,壓縮後很小),照片照樣放進去。
      Uint8List zipWith({int padding = 0, int photoBytes = 3}) => ZipEncoder().encodeBytes(Archive()
        ..addFile(ArchiveFile.string('data.json', jsonEncode(data) + ' ' * padding))
        ..addFile(ArchiveFile.bytes('photos/$local.jpg', List.filled(photoBytes, 1)))
        ..addFile(ArchiveFile.bytes('photos/$cloudOnly.jpg', [7, 7, 7])));

      Future<void> expectRefused(List<int> bytes, String message) async {
        final f = File('${root.path}/z${bytes.length}_${message.length}.zip')..writeAsBytesSync(bytes);
        await expectLater(importer.prepare(f, null, plainApproved: true),
            throwsA(isA<ImportProblem>().having((e) => e.message, 'message', message)));
        expect(f.existsSync(), isTrue);
      }

      test('對照：沒改過的可以匯入', () async {
        final f = File('${root.path}/fine.zip')..writeAsBytesSync(zipWith(padding: 2 * 1024 * 1024, photoBytes: 100 * 1024));
        await importer.cleanup(await importer.prepare(f, null, plainApproved: true));
      });

      test('data.json 宣告 100 位元組、實際 2 MB：拒絕', () async {
        await expectRefused(_declare(zipWith(padding: 2 * 1024 * 1024), 'data.json', 100), ImportService.incomplete);
      });

      test('照片宣告 10 位元組、實際 100 KB：拒絕', () async {
        await expectRefused(_declare(zipWith(photoBytes: 100 * 1024), 'photos/$local.jpg', 10), ImportService.incomplete);
      });

      test('解開後會讓手機剩不到 100 MB：說空間不足；讀不到可用空間時不設這個上限', () async {
        final big = zipWith(photoBytes: 200 * 1024);
        final f = File('${root.path}/room.zip')..writeAsBytesSync(big);
        ImportService withFree(Future<int?> Function() free) =>
            ImportService(store: store, photos: photos, api: _NoApi(), appVersion: () => '3.8.0', freeBytes: free);
        await expectLater(withFree(() async => ImportService.keepFree + 100 * 1024).prepare(f, null, plainApproved: true),
            throwsA(isA<ImportProblem>().having((e) => e.message, 'message', ImportService.noRoom)));
        await expectLater(withFree(() async => 10).prepare(f, null, plainApproved: true),
            throwsA(isA<ImportProblem>().having((e) => e.message, 'message', ImportService.noRoom)));
        for (final free in <Future<int?> Function()>[
          () async => ImportService.keepFree + 10 * 1024 * 1024,
          () async => null,
          () async => throw StateError('讀不到'),
        ]) {
          await withFree(free).cleanup(await withFree(free).prepare(f, null, plainApproved: true));
        }
      });

      test('照片宣告的大小造假：有可用空間的上限時，一樣解到宣告的大小就停', () async {
        final lying = _declare(zipWith(photoBytes: 300 * 1024), 'photos/$local.jpg', 10);
        final f = File('${root.path}/lying.zip')..writeAsBytesSync(lying);
        final importer = ImportService(
            store: store, photos: photos, api: _NoApi(), appVersion: () => '3.8.0', freeBytes: () async => ImportService.keepFree + 100 * 1024);
        await expectLater(importer.prepare(f, null, plainApproved: true),
            throwsA(isA<ImportProblem>().having((e) => e.message, 'message', ImportService.incomplete)));
      });

      test('data.json 超過上限：拒絕', () async {
        ImportService.dataJsonMax = 1000;
        await expectRefused(zipWith(padding: 2000), ImportService.tooBig);
      });

      test('Mac Finder 壓縮的 zip：__MACOSX/ 底下的項目與 photos/ 資料夾項目略過，照樣匯入', () async {
        // AppleDouble 檔頭(內容不重要,只要不是照片)。
        final appleDouble = [0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00, ...List.filled(200, 0x20)];
        final finder = Archive()
          ..addFile(ArchiveFile.string('data.json', jsonEncode(data)))
          ..addFile(ArchiveFile.directory('photos/'))
          ..addFile(ArchiveFile.bytes('photos/$local.jpg', [1, 2, 3]))
          ..addFile(ArchiveFile.bytes('photos/$cloudOnly.jpg', [7, 7, 7]))
          ..addFile(ArchiveFile.directory('__MACOSX/'))
          ..addFile(ArchiveFile.bytes('__MACOSX/._data.json', appleDouble))
          ..addFile(ArchiveFile.directory('__MACOSX/photos/'))
          ..addFile(ArchiveFile.bytes('__MACOSX/photos/._$local.jpg', appleDouble))
          ..addFile(ArchiveFile.bytes('__MACOSX/photos/._$cloudOnly.jpg', const []));
        final f = File('${root.path}/finder.zip')..writeAsBytesSync(ZipEncoder().encodeBytes(finder));
        final plan = await importer.prepare(f, null, plainApproved: true);
        expect(plan.parsed.photoIds, {local, cloudOnly});
        final unpacked = [for (final e in plan.dir.listSync(recursive: true)) p.basename(e.path)]..sort();
        expect(unpacked, ['$cloudOnly.jpg', '$local.jpg']..sort(), reason: '__MACOSX 的項目沒有解出來');
        await importer.cleanup(plan);
      });

      test('項目超過 100000 個（略過的、0 位元組的都算）：拒絕', () async {
        final many = copyWithin(data, extra: 100000 - 3 + 1);
        await expectRefused(many, ImportService.incomplete);
        final atLimit = copyWithin(data, extra: 100000 - 3);
        final f = File('${root.path}/limit.zip')..writeAsBytesSync(atLimit);
        await importer.cleanup(await importer.prepare(f, null, plainApproved: true));
      });

      test('結構不對的 zip、被截斷的 zip：說檔案損壞或內容不完整，不是一般錯誤', () async {
        await expectRefused([0x50, 0x4b, 0x03, 0x04, for (var i = 0; i < 500; i++) (i * 37) % 251], ImportService.broken);
        final whole = zipWith(padding: 4096);
        await expectRefused(whole.sublist(0, whole.length - 30), ImportService.broken);
      });
    });
  });
}

/// 把 zip 裡 [name] 這一項宣告的解開後大小(本地檔頭與中央目錄兩處)改成 [size]。
Uint8List _declare(Uint8List zip, String name, int size) {
  final out = Uint8List.fromList(zip);
  final view = ByteData.sublistView(out);
  final wanted = utf8.encode(name);
  bool named(int at, int length) => length == wanted.length && listEquals(out.sublist(at, at + length), wanted);
  var patched = 0;
  for (var i = 0; i + 46 <= out.length; i++) {
    final sig = view.getUint32(i, Endian.little);
    if (sig == 0x04034b50 && named(i + 30, view.getUint16(i + 26, Endian.little))) {
      view.setUint32(i + 22, size, Endian.little);
      patched++;
    } else if (sig == 0x02014b50 && named(i + 46, view.getUint16(i + 28, Endian.little))) {
      view.setUint32(i + 24, size, Endian.little);
      patched++;
    }
  }
  expect(patched, 2, reason: '本地檔頭與中央目錄各一處');
  return out;
}

/// data.json、兩張照片,再加 [extra] 個 0 位元組的 __MACOSX 項目。
Uint8List copyWithin(Map<String, Object?> data, {required int extra}) {
  const local = '9d8e7f6a-5b4c-4d3e-8f2a-1b0c9d8e7f6a';
  const cloudOnly = '1a2b3c4d-5e6f-4a1b-8c2d-3e4f5a6b7c8d';
  final a = Archive()
    ..addFile(ArchiveFile.string('data.json', jsonEncode(data)))
    ..addFile(ArchiveFile.bytes('photos/$local.jpg', [1, 2, 3]))
    ..addFile(ArchiveFile.bytes('photos/$cloudOnly.jpg', [7, 7, 7]));
  for (var i = 0; i < extra; i++) {
    // 不壓縮:一般的寫法逐項嘗試壓縮,十萬項要好幾十秒。
    a.addFile(ArchiveFile.noCompress('__MACOSX/._$i', 0, const []));
  }
  return ZipEncoder().encodeBytes(a);
}
