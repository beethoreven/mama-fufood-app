import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/api_client.dart';
import 'package:mama_fufood/services/diagnostics.dart';
import 'package:mama_fufood/services/services.dart';
import 'package:mama_fufood/services/sync_engine.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// 開 App、回到前景:同步不等每日檢查(檢查可能要等剛醒來的伺服器)。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('每日檢查還在等伺服器時，同步已經開始', () async {
    final dir = Directory.systemTemp.createTempSync('mff_fg_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = Store(AppDb(NativeDatabase.memory()));
    addTearDown(store.db.close);
    final server = Completer<http.Response>();
    addTearDown(() {
      if (!server.isCompleted) server.complete(http.Response('{}', 500));
    });
    final storage = StoreAuthStorage(store, passDir: dir.path);
    await storage.write('auth_user', jsonEncode({'sub': 'u1', 'email': 'mom@example.com', 'name': null, 'photo': null}));
    await storage.writeAll({
      'auth_app_token': 'mff1.u1',
      'auth_app_token_exp': '${DateTime.now().add(const Duration(days: 100)).millisecondsSinceEpoch ~/ 1000}',
    });
    final services = Services.forTest(
      store: store,
      diagnostics: Diagnostics(store)..noBackupDir = dir.path,
      package: PackageInfo(appName: 'x', packageName: 'x', version: '3.6.0', buildNumber: '3060'),
      passDir: dir.path,
      api: (auth) => ApiClient(auth, baseUrl: 'https://backend.test/mama-fufood', client: MockClient((_) => server.future)),
    );
    addTearDown(services.sync.dispose);
    await services.auth.init();
    expect(services.sync.state, SyncState.idle);

    final opened = services.onForeground();
    await pumpEventQueue();
    expect(services.sync.state, SyncState.off, reason: '同步跑過了(紀錄同步沒開)');
    expect(server.isCompleted, isFalse, reason: '檢查還在等');
    server.complete(http.Response(
        jsonEncode({'min_app_version': '0.1.0', 'force_update': false, 'latest_version': '3.6.0', 'checks_left': 9, 'datasets': {}}),
        200,
        headers: {'content-type': 'application/json'}));
    await opened;
  });
}
