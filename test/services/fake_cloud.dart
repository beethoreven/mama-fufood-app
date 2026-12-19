import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:mama_fufood/services/drive_store.dart';
import 'package:mama_fufood/services/drive_transfer.dart';

/// 測試用的假雲端硬碟:App 專用區與使用者看得到的資料夾都放在記憶體裡。
class FakeCloud implements CloudStore {
  final Map<String, FakeEntry> files = {};
  var _next = 0;
  bool offline = false;

  /// 雲端不回報 MD5。
  bool noMd5 = false;

  /// 使用者看得到的資料夾裡的檔名。
  List<String> get visible => [for (final e in files.values) if (!e.appData && !e.trashed) e.name];

  /// 使用者把整個資料夾丟進垃圾桶:只還原裡面的檔案沒有用。
  bool folderTrashed = false;

  /// 不准丟進垃圾桶或還原。
  bool refuseTrash = false;

  /// 列照片的清單失敗。
  bool failListPhotos = false;

  /// 使用者的雲端硬碟滿了。
  bool full = false;

  /// 再下載這麼多個檔案之後,手機就沒有空間了。
  int? phoneFullAfter;

  /// 再下載這麼多個檔案之後就斷網。
  int? downloadsLeft;

  /// 讀一份 App 專用區的檔案之前做的事(模擬下載到一半時發生別的事)。
  Future<void> Function(String name)? beforeRead;

  /// 查一個檔案的資料之前做的事。
  Future<void> Function(String name)? beforeMetadata;

  /// 改寫一份 App 專用區的檔案之後做的事(模擬別支手機的寫入比這次晚到)。
  Future<void> Function(String name)? afterUpdate;

  /// 下載一個檔案之前做的事。
  Future<void> Function()? beforeDownload;

  /// 接下來這麼多次下載會斷線,之後就恢復。
  int brokenDownloads = 0;

  /// 下載永遠不回應(模擬網路卡住)。
  bool hangDownloads = false;

  /// 一共被呼叫了幾次(任何操作)。
  int ops = 0;

  void _check() {
    ops++;
    if (offline) throw const CloudError('network', '無法連上 Google 雲端硬碟，請確認網路後再試');
  }

  /// 每個檔案現在的樣子(名稱、內容、屬性、在不在垃圾桶),用來比對前後有沒有被動過。
  Map<String, String> snapshot() => {
        for (final e in files.entries)
          e.key: '${e.value.name}|${crypto.md5.convert(e.value.bytes)}|${e.value.props}|${e.value.trashed}',
      };

  String _id() => 'f${_next++}';

  @override
  Future<List<CloudFile>> listAppData(String namePrefix) async {
    _check();
    return [
      for (final e in files.entries)
        if (e.value.appData && e.value.name.startsWith(namePrefix)) e.value.toCloud(e.key),
    ];
  }

  @override
  Future<Uint8List> readAppData(String fileId) async {
    _check();
    final e = files[fileId];
    if (e == null) throw const CloudError('not_found', 'not found');
    final bytes = Uint8List.fromList(e.bytes);
    await beforeRead?.call(e.name);
    return bytes;
  }

  @override
  Future<CloudFile> createAppData(String name, Uint8List bytes, {Map<String, String> props = const {}}) async {
    _check();
    final id = _id();
    files[id] = FakeEntry(name, bytes, Map.of(props), appData: true);
    return files[id]!.toCloud(id);
  }

  @override
  Future<CloudFile> updateAppData(String fileId, Uint8List bytes, {Map<String, String> props = const {}}) async {
    _check();
    final e = files[fileId];
    if (e == null) throw const CloudError('not_found', 'not found');
    e.bytes = bytes;
    e.props.addAll(props);
    final answer = e.toCloud(fileId);
    await afterUpdate?.call(e.name);
    return answer;
  }

  /// 找了幾次資料夾。
  int folderLookups = 0;

  /// 資料夾的第幾代:使用者把資料夾丟進垃圾桶後,再找就是新建的下一代。
  var _generation = 0;

  /// 使用者把找到過的資料夾都丟進垃圾桶:之後放進舊資料夾的檔案也在垃圾桶裡,再找會建一個新的。
  void trashFolders() => _trashedGenerations.add(_generation++);

  /// 使用者把丟進垃圾桶的資料夾都還原(新建的那些照舊)。
  void restoreFolders() => _trashedGenerations.clear();

  final _trashedGenerations = <int>{};

  int _generationOf(String folderId) => int.parse(folderId.split(':')[1]);

  /// setTrashed 被呼叫了幾次(丟進或拿出垃圾桶)。
  int setTrashedCalls = 0;

  /// 這一代以前的資料夾被永久刪掉了:放進去會回 not_found。
  var _deletedBefore = 0;

  /// 使用者把找到過的資料夾都永久刪掉:再找會建一個新的。
  void deleteFolders() => _deletedBefore = ++_generation;

  @override
  Future<String> folder(List<String> path) async {
    _check();
    folderLookups++;
    return 'folder:$_generation:${path.join('/')}';
  }

  @override
  Future<CloudFile> upload(String folderId, String name, Stream<List<int>> data, int length, String mime) async {
    _check();
    if (full) throw const CloudError('storage_full', '你的 Google 雲端硬碟空間不足');
    if (folderId.startsWith('folder:') && _generationOf(folderId) < _deletedBefore) {
      throw const CloudError('not_found', 'not found');
    }
    final bytes = <int>[];
    await for (final chunk in data) {
      bytes.addAll(chunk);
    }
    final id = _id();
    files[id] = FakeEntry(name, bytes, {}, appData: false, folder: folderId)
      ..hideMd5 = noMd5
      ..trashed = folderId.startsWith('folder:') && _trashedGenerations.contains(_generationOf(folderId));
    return files[id]!.toCloud(id);
  }

  @override
  Future<void> downloadToFile(String fileId, File target) async {
    _check();
    await beforeDownload?.call();
    if (brokenDownloads > 0) {
      brokenDownloads--;
      throw const CloudError('network', '無法連上 Google 雲端硬碟，請確認網路後再試');
    }
    if (downloadsLeft case final n?) {
      if (n == 0) throw const CloudError('network', '無法連上 Google 雲端硬碟，請確認網路後再試');
      downloadsLeft = n - 1;
    }
    if (phoneFullAfter case final n?) {
      if (n == 0) throw const FileSystemException('No space left on device');
      phoneFullAfter = n - 1;
    }
    if (hangDownloads) await Completer<void>().future;
    final e = files[fileId];
    if (e == null) throw const CloudError('not_found', 'not found');
    await target.writeAsBytes(e.bytes);
  }

  @override
  Future<CloudFile> uploadLarge(String folderId, String name, File source, String mime,
          {TransferProgress? progress, Patience? patience}) async =>
      upload(folderId, name, source.openRead(), await source.length(), mime);

  @override
  Future<void> downloadLarge(String fileId, File target, {TransferProgress? progress, Patience? patience}) => downloadToFile(fileId, target);

  @override
  Future<CloudFile?> metadata(String fileId) async {
    _check();
    if (fileId.startsWith('folder:')) {
      // 資料夾:永久刪掉的查不到。
      final gen = _generationOf(fileId);
      if (gen < _deletedBefore) return null;
      return CloudFile(id: fileId, name: fileId.split(':').last, trashed: _trashedGenerations.contains(gen));
    }
    if (files[fileId] case final e?) await beforeMetadata?.call(e.name);
    return files[fileId]?.toCloud(fileId);
  }


  @override
  Future<CloudFile?> findByName(String name) async {
    _check();
    for (final e in files.entries) {
      if (!e.value.appData && !e.value.trashed && e.value.name == name) return e.value.toCloud(e.key);
    }
    return null;
  }

  @override
  Future<List<CloudFile>> listPhotos() async {
    _check();
    if (failListPhotos) throw const CloudError('other', '雲端硬碟回應錯誤');
    return [
      for (final e in files.entries)
        if (!e.value.appData && e.value.name.endsWith('.jpg')) e.value.toCloud(e.key),
    ];
  }

  @override
  Future<void> setTrashed(String fileId, bool trashed) async {
    _check();
    final e = files[fileId];
    if (e == null) return;
    setTrashedCalls++;
    if (refuseTrash) throw const CloudError('unauthorized', '雲端硬碟的權限不足，請重新登入');
    trashed ? e.props[clearedMark] = '1' : e.props.remove(clearedMark);
    if (trashed || !folderTrashed) e.trashed = trashed;
  }

  /// 刪除時回這種錯誤(例如 not_found:別支手機剛刪掉;network:斷線),檔案不動。
  String? deleteFails;

  @override
  Future<void> delete(String fileId) async {
    _check();
    if (deleteFails case final kind?) throw CloudError(kind, kind);
    files.remove(fileId);
  }
}

class FakeEntry {
  FakeEntry(this.name, this.bytes, this.props, {required this.appData, this.folder});

  final String name;
  List<int> bytes;
  final Map<String, String> props;
  final bool appData;
  final String? folder;
  bool trashed = false;
  DateTime createdAt = DateTime.now();
  bool hideMd5 = false;

  CloudFile toCloud(String id) => CloudFile(
      id: id,
      name: name,
      size: bytes.length,
      md5: hideMd5 ? null : crypto.md5.convert(bytes).toString(),
      trashed: trashed,
      createdAt: createdAt,
      props: Map.of(props));
}
