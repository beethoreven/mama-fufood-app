import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:googleapis/drive/v3.dart' as drive;
import 'package:googleapis_auth/googleapis_auth.dart' as gauth;
import 'package:http/io_client.dart';

import '../core/log.dart';
import 'auth_service.dart';
import 'drive_transfer.dart';

/// 雲端檔案的基本資料。
class CloudFile {
  const CloudFile({required this.id, required this.name, this.size, this.md5, this.trashed = false, this.createdAt, this.props = const {}});

  final String id;
  final String name;
  final int? size;
  final String? md5;

  /// 使用者把它丟進垃圾桶了(還查得到,但過一陣子會被 Google 刪掉)。
  final bool trashed;

  /// 什麼時候存到雲端的。
  final DateTime? createdAt;

  /// 檔案的 appProperties(同步用:不必下載內容就知道紀錄的版本)。
  final Map<String, String> props;
}

class CloudError implements Exception {
  const CloudError(this.kind, this.message);

  /// network / unavailable / unauthorized / not_found / storage_full / other
  final String kind;
  final String message;

  bool get isStorageFull => kind == 'storage_full';

  /// 等一下再試可能就好了:連不上,或雲端一時忙不過來。
  bool get mayRecover => kind == 'network' || kind == 'unavailable';

  @override
  String toString() => message;
}

/// 雲端硬碟拒絕時,給使用者看的說明。
CloudError driveRefusal(int? status, String? reason) {
  if (status == 404) return const CloudError('not_found', '雲端硬碟上找不到這個檔案');
  if ((status ?? 0) >= 500 || const [408, 429].contains(status) || const ['rateLimitExceeded', 'userRateLimitExceeded'].contains(reason)) {
    return CloudError('unavailable', '雲端硬碟暫時忙不過來（$status），請稍後再試');
  }
  if (reason == 'storageQuotaExceeded') return const CloudError('storage_full', '你的 Google 雲端硬碟空間不足');
  if (status == 401 || status == 403) return const CloudError('unauthorized', '雲端硬碟的權限不足，請重新登入');
  return CloudError('other', '雲端硬碟回應錯誤（$status）');
}

/// 雲端硬碟的操作,包成介面方便測試(測試用 test/services/fake_cloud.dart)。
///
/// - App 專用區(`drive.appdata`,使用者看不到):紀錄同步、匯出檔的金鑰。
/// - 使用者看得到的「媽媽記副食品」資料夾(`drive.file`):匯出檔、雲端的照片
///   (照片放這裡:手機遺失時照片還看得到)。
abstract class CloudStore {
  Future<List<CloudFile>> listAppData(String namePrefix);

  Future<Uint8List> readAppData(String fileId);

  Future<CloudFile> createAppData(String name, Uint8List bytes, {Map<String, String> props = const {}});

  Future<CloudFile> updateAppData(String fileId, Uint8List bytes, {Map<String, String> props = const {}});

  /// 使用者看得到的資料夾(沒有就建立),例如 ['媽媽記副食品', '照片']。
  Future<String> folder(List<String> path);

  Future<CloudFile> upload(String folderId, String name, Stream<List<int>> data, int length, String mime);

  /// 下載到檔案。斷線就失敗,給照片這種小檔用。
  Future<void> downloadToFile(String fileId, File target);

  /// 上傳、下載大檔(匯出檔可能有幾百 MB):斷線會等網路恢復,從斷掉的地方接著傳(見 [DriveTransfer])。
  Future<CloudFile> uploadLarge(String folderId, String name, File source, String mime,
      {TransferProgress? progress, Patience? patience});

  Future<void> downloadLarge(String fileId, File target, {TransferProgress? progress, Patience? patience});

  /// 這個檔案現在的資料;雲端沒有了就回 null。在垃圾桶裡的也查得到(見 [CloudFile.trashed])。
  Future<CloudFile?> metadata(String fileId);

  /// 用檔名找檔案(例如另一支手機上傳的照片),不含垃圾桶裡的。不管在哪個資料夾:使用者可能把它搬走;
  /// App 只看得到自己建立的檔案,檔名又是隨機編號,不會找錯。
  Future<CloudFile?> findByName(String name);

  /// App 在使用者雲端硬碟裡的所有照片,包含垃圾桶裡的(見 [CloudFile.trashed])。
  Future<List<CloudFile>> listPhotos();

  /// 丟進雲端硬碟的垃圾桶(30 天內使用者還救得回來),或從垃圾桶還原。
  /// 丟的時候在檔案上記下 [clearedMark],每一支手機都看得到;還原時拿掉。
  Future<void> setTrashed(String fileId, bool trashed);

  /// 永久刪除,不進垃圾桶。
  Future<void> delete(String fileId);
}

/// 檔案屬性:App 丟進垃圾桶過(見 PhotoService 的對帳)。
const clearedMark = 'mff_cleared';

class GoogleDriveStore implements CloudStore {
  GoogleDriveStore(this.auth, {required this.interactive});

  final AuthService auth;

  /// true:使用者按了按鈕,沒有權限時可以跳出授權畫面。
  final bool interactive;

  static const _fields = 'id,name,size,md5Checksum,trashed,createdTime,appProperties';
  final Map<String, String> _folderCache = {};

  /// 一般操作(列表、讀寫小檔)的時間上限;上傳、下載照片另外給長一點,匯出檔不限時間(見 [DriveTransfer])
  /// (同步一次只跑一個,一個沒有上限的請求卡住,之後的同步就全部排在它後面)。
  static const _normalTimeout = Duration(seconds: 60);
  static const _transferTimeout = Duration(minutes: 30);

  Future<T> _call<T>(Future<T> Function(drive.DriveApi api) action,
      {bool retried = false, Duration timeout = _normalTimeout}) async {
    // 不跳授權畫面時,拿權杖也要有時間上限(系統沒有回應時不要讓呼叫的人一直等);
    // 要跳畫面時是等使用者操作,不設上限。
    final tokenRequest = auth.driveAccessToken(interactive: interactive);
    final token = interactive ? await tokenRequest : await tokenRequest.timeout(_normalTimeout);
    final client = gauth.authenticatedClient(
      IOClient(HttpClient()..connectionTimeout = const Duration(seconds: 20)),
      gauth.AccessCredentials(
        gauth.AccessToken('Bearer', token, DateTime.now().toUtc().add(const Duration(minutes: 50))),
        null,
        DriveScopes.all,
      ),
      closeUnderlyingClient: true,
    );
    try {
      return await action(drive.DriveApi(client)).timeout(timeout);
    } on drive.DetailedApiRequestError catch (e) {
      if (e.status == 401 && !retried) {
        await auth.dropDriveToken(token);
        return _call(action, retried: true, timeout: timeout);
      }
      final reason = e.errors.isNotEmpty ? e.errors.first.reason : null;
      AppLog.warn('drive.error', {'status': e.status, 'reason': reason});
      throw driveRefusal(e.status, reason);
    } on CloudError {
      rethrow;
    } on FileSystemException {
      rethrow; // 手機這邊的檔案讀不到或寫不進去(例如空間不足),不是網路的問題
    } on NotSignedIn {
      rethrow;
    } on DriveNotAuthorized {
      rethrow;
    } catch (e) {
      AppLog.warn('drive.network_error', {'type': e.runtimeType.toString()});
      throw const CloudError('network', '無法連上 Google 雲端硬碟，請確認網路後再試');
    } finally {
      client.close();
    }
  }

  static CloudFile _file(drive.File f) => CloudFile(
        id: f.id!,
        name: f.name ?? '',
        size: f.size == null ? null : int.tryParse(f.size!),
        md5: f.md5Checksum,
        trashed: f.trashed ?? false,
        createdAt: f.createdTime,
        props: {
          for (final e in (f.appProperties ?? const <String, String?>{}).entries)
            if (e.value != null) e.key: e.value!,
        },
      );

  @override
  Future<List<CloudFile>> listAppData(String namePrefix) => _call((api) async {
        final out = <CloudFile>[];
        String? page;
        do {
          final list = await api.files.list(
            spaces: 'appDataFolder',
            q: "name contains '${namePrefix.replaceAll("'", "\\'")}' and trashed = false",
            pageSize: 1000,
            pageToken: page,
            $fields: 'nextPageToken,files($_fields)',
          );
          // 「contains」是前綴比對(Drive 的規則),這裡再確認一次。
          out.addAll([for (final f in list.files ?? const <drive.File>[]) if ((f.name ?? '').startsWith(namePrefix)) _file(f)]);
          page = list.nextPageToken;
        } while (page != null);
        return out;
      });

  @override
  Future<Uint8List> readAppData(String fileId) => _call((api) async {
        final media = await api.files.get(fileId, downloadOptions: drive.DownloadOptions.fullMedia) as drive.Media;
        final builder = BytesBuilder(copy: false);
        await for (final chunk in media.stream) {
          builder.add(chunk);
        }
        return builder.takeBytes();
      });

  @override
  Future<CloudFile> createAppData(String name, Uint8List bytes, {Map<String, String> props = const {}}) =>
      _call((api) async => _file(await api.files.create(
            drive.File(name: name, parents: ['appDataFolder'], appProperties: props),
            uploadMedia: drive.Media(Stream.value(bytes), bytes.length, contentType: 'application/json'),
            $fields: _fields,
          )));

  @override
  Future<CloudFile> updateAppData(String fileId, Uint8List bytes, {Map<String, String> props = const {}}) =>
      _call((api) async => _file(await api.files.update(
            drive.File(appProperties: props),
            fileId,
            uploadMedia: drive.Media(Stream.value(bytes), bytes.length, contentType: 'application/json'),
            $fields: _fields,
          )));

  @override
  Future<String> folder(List<String> path) async {
    final key = path.join('/');
    final cached = _folderCache[key];
    if (cached != null) return cached;
    var parent = 'root';
    for (final name in path) {
      parent = await _call((api) async {
        final escaped = name.replaceAll("'", "\\'");
        final found = await api.files.list(
          q: "mimeType = 'application/vnd.google-apps.folder' and name = '$escaped' and '$parent' in parents and trashed = false",
          $fields: 'files(id)',
          pageSize: 10,
        );
        final existing = found.files ?? const <drive.File>[];
        if (existing.isNotEmpty) return existing.first.id!;
        final created = await api.files.create(
          drive.File(name: name, mimeType: 'application/vnd.google-apps.folder', parents: [parent]),
          $fields: 'id',
        );
        return created.id!;
      });
    }
    _folderCache[key] = parent;
    return parent;
  }

  @override
  Future<CloudFile> upload(String folderId, String name, Stream<List<int>> data, int length, String mime) =>
      _call((api) async => _file(await api.files.create(
            drive.File(name: name, parents: [folderId]),
            uploadMedia: drive.Media(data, length, contentType: mime),
            uploadOptions: length > 5 * 1024 * 1024 ? drive.ResumableUploadOptions() : drive.UploadOptions.defaultOptions,
            $fields: _fields,
          )), timeout: _transferTimeout);

  @override
  Future<void> downloadToFile(String fileId, File target) => _call((api) async {
        final media = await api.files.get(fileId, downloadOptions: drive.DownloadOptions.fullMedia) as drive.Media;
        final sink = target.openWrite();
        try {
          await sink.addStream(media.stream);
        } finally {
          await sink.close();
        }
      }, timeout: _transferTimeout);

  /// 開始之前可以跳授權畫面;傳到一半換新的權杖時不跳,使用者可能已經離開這個畫面。
  Future<DriveTransfer> _transfer(Patience? patience) async {
    if (interactive) {
      try {
        await auth.driveAccessToken(interactive: true);
      } on NotSignedIn {
        rethrow;
      } on DriveNotAuthorized {
        rethrow;
      } catch (_) {
        // 沒有網路:等一下傳的時候會再試
      }
    }
    return DriveTransfer(
        token: () => auth.driveAccessToken(interactive: false).timeout(_normalTimeout),
        dropToken: auth.dropDriveToken,
        patience: patience);
  }

  @override
  Future<CloudFile> uploadLarge(String folderId, String name, File source, String mime,
      {TransferProgress? progress, Patience? patience}) async {
    final made = await (await _transfer(patience))
        .upload(folderId: folderId, name: name, source: source, mime: mime, fields: _fields, progress: progress);
    if (made['id'] is String) return _file(drive.File.fromJson(made));
    // 最後的回覆遺失,只知道傳完了:用檔名找回來,不要再傳一份。
    final found = await (patience ?? Patience()).tryAgain(() => findByName(name));
    return found ?? (throw const CloudError('network', '無法確認檔案有沒有存好，請稍後再試'));
  }

  @override
  Future<void> downloadLarge(String fileId, File target, {TransferProgress? progress, Patience? patience}) async =>
      (await _transfer(patience)).download(fileId, target, progress: progress);

  @override
  Future<CloudFile?> metadata(String fileId) async {
    try {
      return await _call((api) async => _file(await api.files.get(fileId, $fields: _fields) as drive.File));
    } on CloudError catch (e) {
      if (e.kind == 'not_found') return null;
      rethrow;
    }
  }

  @override
  Future<CloudFile?> findByName(String name) => _call((api) async {
        final escaped = name.replaceAll("'", "\\'");
        final found = await api.files.list(
          q: "name = '$escaped' and trashed = false",
          $fields: 'files($_fields)',
          pageSize: 5,
        );
        for (final f in found.files ?? const <drive.File>[]) {
          if (f.trashed != true) return _file(f);
        }
        return null;
      });

  @override
  Future<List<CloudFile>> listPhotos() => _call((api) async {
        final out = <CloudFile>[];
        String? page;
        do {
          final list = await api.files.list(
            q: "mimeType = 'image/jpeg'",
            pageSize: 1000,
            pageToken: page,
            $fields: 'nextPageToken,files($_fields)',
          );
          out.addAll([for (final f in list.files ?? const <drive.File>[]) _file(f)]);
          page = list.nextPageToken;
        } while (page != null);
        return out;
      });

  @override
  Future<void> setTrashed(String fileId, bool trashed) async {
    try {
      await _call((api) => api.files.update(
          // null 會拿掉這個屬性
          drive.File(trashed: trashed, appProperties: {clearedMark: trashed ? '1' : null}),
          fileId,
          $fields: 'id'));
    } on CloudError catch (e) {
      if (e.kind != 'not_found') rethrow; // 已經永久刪除了
    }
  }

  @override
  Future<void> delete(String fileId) async {
    try {
      await _call((api) => api.files.delete(fileId));
    } on CloudError catch (e) {
      if (e.kind != 'not_found') rethrow; // 已經不在了,就是我們要的結果
    }
  }
}
