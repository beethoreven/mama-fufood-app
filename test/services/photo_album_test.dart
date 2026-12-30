import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mama_fufood/services/photo_album.dart';

/// 存一份到手機相簿。真正的複製在 AlbumChannel.kt。
void main() {
  /// 依序用 [codes] 回答的相簿(null:成功),以及它收到什麼。
  (PhotoAlbum, List<Map<String, String>>) album(List<String?> codes) {
    final given = <Map<String, String>>[];
    return (
      PhotoAlbum((file) async {
        given.add(file);
        final code = codes[given.length - 1];
        if (code != null) throw PlatformException(code: code);
      }),
      given
    );
  }

  Future<AlbumSave> save(PhotoAlbum a, {Future<File?> Function()? find}) =>
      a.save(find ?? () async => File('/files/a.jpg'), ext: 'jpg', mime: 'image/jpeg');

  test('交出檔案本身,檔名是 App 名稱加上當時的時間', () async {
    final (a, given) = album([null]);
    expect(await save(a), AlbumSave.saved);
    expect(given.single['path'], '/files/a.jpg');
    expect(given.single['mime'], 'image/jpeg');
    expect(given.single['name'], matches(RegExp(r'^媽媽記副食品_\d{8}_\d{6}\.jpg$')));
    expect(PhotoAlbum.nameAt(DateTime(2026, 1, 2, 3, 4, 5)), '媽媽記副食品_20260102_030405');
  });

  test('檔案剛好被同步搬走:再找一次,只多找一次', () async {
    var asked = 0;
    Future<File?> find() async => File('/files/${++asked}.jpg');
    final (a, given) = album(['gone', null]);
    expect(await save(a, find: find), AlbumSave.saved);
    expect([for (final f in given) f['path']], ['/files/1.jpg', '/files/2.jpg']);
    final (b, more) = album(['gone', 'gone']);
    expect(await save(b, find: find), AlbumSave.failed);
    expect(more, hasLength(2));
  });

  test('手機空間不足、其他失敗、拿不到檔案,分開回答', () async {
    expect(await save(album(['no_room']).$1), AlbumSave.noRoom);
    expect(await save(album(['save_failed']).$1), AlbumSave.failed);
    final (a, given) = album([]);
    expect(await save(a, find: () async => null), AlbumSave.notHad);
    expect(given, isEmpty);
  });
}
