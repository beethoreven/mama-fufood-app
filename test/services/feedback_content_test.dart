import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/services/api_client.dart';
import 'package:mama_fufood/services/diagnostics.dart';
import 'package:mama_fufood/services/feedback_service.dart';
import 'package:mama_fufood/services/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// 意見回饋送出的每一個欄位 → 確認畫面的哪一項有列到。
/// ★ 多送一個欄位之前,先寫進隱私權政策第三條與確認畫面(FeedbackService.prepare 的 items),再加到這裡。
const _shownAs = {
  'kind': '類型',
  'description': '描述',
  'id': '意見回饋編號',
  'device_time': '手機的時間',
  'install_id': '安裝 ID',
  'app_version': 'App 版本',
  'build_number': 'App 版本',
  'device_model': '手機',
  'os_version': '手機',
  'snapshot.device.manufacturer': '手機',
  'snapshot.device.brand': '手機',
  'snapshot.device.model': '手機',
  'snapshot.device.release': '手機',
  'snapshot.device.sdk': '手機',
  'snapshot.device.build': '手機',
  'snapshot.datasets.food_list': '公用資料版本',
  'snapshot.datasets.units': '公用資料版本',
  'snapshot.display.width_dp': '螢幕與語言',
  'snapshot.display.height_dp': '螢幕與語言',
  'snapshot.display.density': '螢幕與語言',
  'snapshot.display.font_scale': '螢幕與語言',
  'snapshot.display.dark_mode': '螢幕與語言',
  'snapshot.display.locale': '螢幕與語言',
  'snapshot.settings.week_start': '設定摘要',
  'snapshot.settings.theme': '設定摘要',
  'snapshot.settings.sync_records': '設定摘要',
  'snapshot.settings.sync_photos': '設定摘要',
  'snapshot.settings.signed_in': '設定摘要',
  'snapshot.settings.babies': '設定摘要',
  'snapshot.settings.records': '設定摘要',
  'snapshot.settings.photos': '設定摘要',
  'snapshot.settings.pending_records': '設定摘要',
  'snapshot.settings.pending_photos': '設定摘要',
};

/// 選「遇到問題」時另外送出的。
const _shownForProblem = {
  'snapshot.state.storage_free_mb': '手機狀態',
  'snapshot.state.storage_total_mb': '手機狀態',
  'snapshot.state.battery_percent': '手機狀態',
  'snapshot.state.charging': '手機狀態',
  'snapshot.state.power_save': '手機狀態',
  'snapshot.state.battery_optimized': '手機狀態',
  'snapshot.state.data_saver': '手機狀態',
  'snapshot.state.network': '手機狀態',
  'snapshot.state.memory_available_mb': '手機狀態',
  'snapshot.state.low_memory': '手機狀態',
  'snapshot.cloud.same_account_as_sync': '雲端狀態',
  'snapshot.cloud.drive_scopes': '雲端狀態',
  'snapshot.cloud.last_sync_ok': '雲端狀態',
  'snapshot.cloud.last_sync_error': '雲端狀態',
  'snapshot.cloud.last_check_at': '雲端狀態',
  'snapshot.cloud.last_check_ok_day': '雲端狀態',
  'snapshot.cloud.check_fail_count': '雲端狀態',
  'attachment.logs': '記錄檔',
  'attachment.logcat': '記錄檔',
  'attachment.native_crash': '記錄檔',
  'attachment.exit_reasons.timestamp': '記錄檔',
  'attachment.exit_reasons.reason': '記錄檔',
  'attachment.exit_reasons.status': '記錄檔',
  'attachment.exit_reasons.importance': '記錄檔',
  'attachment.exit_reasons.abnormal': '記錄檔',
  'attachment.exit_reasons.trace': '記錄檔',
};

/// 確認畫面的每一項 → 隱私權政策第三條寫到它的地方。
const _inPolicy = {
  '類型': '選「遇到問題」時另外送出',
  '描述': '你寫的描述',
  '你的 Email': '你的 Email',
  '意見回饋編號': '意見回饋編號',
  '手機的時間': '手機的時間與時區',
  '安裝 ID': '安裝 ID',
  'App 版本': 'App 版本',
  '公用資料版本': '公用資料版本',
  '手機': '手機型號與系統版本',
  '螢幕與語言': '螢幕大小與像素密度、系統字級、是否使用深色模式，以及手機的語言設定',
  '設定摘要': '設定摘要',
  '手機狀態': '手機狀態',
  '雲端狀態': '雲端同步狀態',
  '記錄檔': '最近 7 天的使用記錄',
};

/// 內容裡每一個值的路徑;清單裡的每一項算同一個。
Set<String> _paths(Object? value, [String at = '']) => switch (value) {
      Map() => {for (final e in value.entries) ..._paths(e.value, at.isEmpty ? '${e.key}' : '$at.${e.key}')},
      List() when value.isNotEmpty => {for (final v in value) ..._paths(v, at)},
      _ => {at},
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('意見回饋送出的每一個欄位，確認畫面與隱私權政策都有寫', () async {
    final dir = Directory.systemTemp.createTempSync('mff_feedback_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = Store(AppDb(NativeDatabase.memory()));
    addTearDown(store.db.close);

    // 原生程式回傳的欄位直接從原始碼讀:那邊多加一個,這裡就會多一個。
    final native = File('android/app/src/main/kotlin/tw/com/tutorarthur/mamafufood/DiagnosticsChannel.kt').readAsStringSync();
    Map<String, Object?> answer(String function) {
      final body = native.split('private fun $function(')[1].split('private fun ').first;
      return {for (final m in RegExp(r'"(\w+)" to ').allMatches(body)) m[1]!: 'x'};
    }

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('tw.com.tutorarthur.mamafufood/diagnostics'),
        (call) async => switch (call.method) {
              'device' || 'state' => answer(call.method),
              'exitReasons' => [answer(call.method)],
              'logcat' => 'I/flutter: x',
              _ => null,
            });

    final services = Services.forTest(
      store: store,
      diagnostics: Diagnostics(store)..noBackupDir = dir.path,
      package: PackageInfo(appName: 'x', packageName: 'x', version: '3.9.0', buildNumber: '3090'),
      passDir: dir.path,
      api: (auth) => ApiClient(auth, baseUrl: 'https://backend.test/mama-fufood', client: MockClient((_) => throw 'unused')),
    );

    final policy = File('assets/texts/privacy.md').readAsStringSync();
    for (final kind in FeedbackKind.values) {
      final draft = await services.feedback.prepare(kind, '描述');
      final attachment = draft.body['attachment'] as String?;
      final sent = _paths({
        ...draft.body,
        'attachment': attachment == null ? const {} : jsonDecode(utf8.decode(gzip.decode(base64.decode(attachment)))),
      });
      final shownAs = {..._shownAs, if (kind == FeedbackKind.problem) ..._shownForProblem};
      expect(sent, unorderedEquals(shownAs.keys), reason: '${kind.label}：送出的欄位和清單不一樣');
      final items = {for (final (label, _) in draft.items) label};
      expect(items, unorderedEquals({'你的 Email', ...shownAs.values}), reason: '${kind.label}：確認畫面列的項目');
      expect([for (final label in items) if (!policy.contains(_inPolicy[label]!)) label], isEmpty, reason: '隱私權政策沒有寫');
    }
  });
}
