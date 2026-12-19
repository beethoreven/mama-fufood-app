import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants.dart';
import '../../core/env.dart';
import '../../core/time.dart';
import '../../data/store.dart';
import '../../services/daily_check.dart';
import '../../services/photo_service.dart' show folderTrashedMessage;
import '../../services/platform.dart';
import '../../services/sync_engine.dart';
import '../../state/providers.dart';
import '../flows.dart';
import '../shell.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/wheel_picker.dart';
import 'text_pages.dart' show openLink;

/// App 設定:週起始日、主題、紀錄同步開關、照片雲端開關(要先開紀錄同步)、
/// 需登入才能更新公用資料的說明、App 版本與各資料集版本及最後檢查時間、手動「檢查更新」、
/// 開放原始碼授權。
class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

/// 雲端同步現在的狀態(跟著 SyncEngine 變)。設定頁用它決定雲端開關要不要鎖住:
/// 鎖的依據是「同步正在跑」,不是這一頁自己的變數,所以離開設定頁再回來,同步還沒完就還是鎖著。
final syncStateProvider = Provider<SyncState>((ref) {
  final sync = ref.watch(servicesProvider).sync;
  void listener() => ref.invalidateSelf();
  sync.addListener(listener);
  ref.onDispose(() => sync.removeListener(listener));
  return sync.state;
});

/// 正在把照片下載回手機(關掉「照片存到雲端」之前)。一樣看服務的狀態,離開再回來還是鎖著。
final bringingPhotosBackProvider = Provider<bool>((ref) {
  final running = ref.watch(servicesProvider).photos.bringingBack;
  void listener() => ref.invalidateSelf();
  running.addListener(listener);
  ref.onDispose(() => running.removeListener(listener));
  return running.value;
});

class _SettingsPageState extends ConsumerState<SettingsPage> {
  bool _checking = false;
  bool _toggling = false;

  @override
  Widget build(BuildContext context) {
    final services = ref.watch(servicesProvider);
    final settings = settingsOf(ref);
    final raw = settings.raw;
    final user = ref.watch(authUserProvider);
    final syncing = ref.watch(syncStateProvider) == SyncState.syncing;
    // 開關的處理中(例如等雲端硬碟授權)或同步正在跑:兩個雲端開關都先鎖住。
    final bringingBack = ref.watch(bringingPhotosBackProvider);
    final cloudLocked = _toggling || syncing || bringingBack;
    final catalog = ref.watch(catalogProvider).value;
    final c = context.colors;
    final store = services.store;
    final lastCheck = int.tryParse(raw[CheckKeys.lastAt] ?? '');
    final lastSync = int.tryParse(raw[SyncKeys.lastOk] ?? '');
    final syncError = raw[SyncKeys.lastError];
    final missingPhotos = raw[Keys.photosMissing];
    final folderTrashed = raw[Keys.photosFolderTrashed] != null && (settings.syncRecords || settings.syncPhotos);
    final latest = raw[CheckKeys.latestVersion];
    final newer = latest != null && DailyCheckService.compareVersions(services.appVersion, latest) < 0 ? latest : null;
    String fmt(int? ms) {
      if (ms == null) return '還沒有';
      final t = DateTime.fromMillisecondsSinceEpoch(ms);
      return '${t.year}/${t.month}/${t.day} ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    }

    Widget section(String title, List<Widget> children) => Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(padding: const EdgeInsets.fromLTRB(4, 0, 4, 6), child: Text(title, style: Theme.of(context).textTheme.titleSmall)),
            AppCard(padding: const EdgeInsets.symmetric(vertical: 4), child: Column(children: children)),
          ]),
        );

    final paused = user == null && (settings.syncRecords || settings.syncPhotos);
    return ListView(padding: const EdgeInsets.all(12), children: [
      section('顯示', [
        ListTile(
          title: const Text('週起始日'),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: SegmentedButton<String>(
              showSelectedIcon: false,
              segments: const [ButtonSegment(value: 'monday', label: Text('星期一')), ButtonSegment(value: 'sunday', label: Text('星期日'))],
              selected: {settings.weekStartsMonday ? 'monday' : 'sunday'},
              onSelectionChanged: (v) => store.setSetting(Keys.weekStart, v.first),
            ),
          ),
        ),
        ListTile(
          title: const Text('主題'),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: SegmentedButton<String>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: 'dark', label: Text('深色')),
                ButtonSegment(value: 'light', label: Text('淺色')),
                ButtonSegment(value: 'system', label: Text('跟隨系統')),
              ],
              selected: {settings.themeCode},
              onSelectionChanged: (v) => store.setSetting(Keys.theme, v.first),
            ),
          ),
        ),
        ListTile(
          title: const Text('選單：放手後停多久自動選定'),
          subtitle: Text('${secondsText(settings.pickerAutoApply)} 秒（可選 0.5～5 秒）'),
          trailing: const Icon(Icons.expand_more_rounded),
          onTap: () => _pickDelay(context, store, Keys.pickerApplyMs, '放手後停多久選定', settings.pickerAutoApply),
        ),
        ListTile(
          title: const Text('選單：打開後沒動多久選中間那一項'),
          subtitle: Text('${secondsText(settings.pickerIdleApply)} 秒（可選 0.5～5 秒）'),
          trailing: const Icon(Icons.expand_more_rounded),
          onTap: () => _pickDelay(context, store, Keys.pickerIdleMs, '沒動多久選定', settings.pickerIdleApply),
        ),
      ]),
      section('雲端', [
        if (bringingBack)
          const ListTile(
            leading: SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5)),
            title: Text('正在把照片下載回手機，請勿關閉 App'),
            subtitle: Text('全部下載完才會關閉「照片存到雲端」'),
          )
        else if (syncing)
          ListTile(
            leading: const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5)),
            title: const Text('正在同步，請勿關閉 App'),
            subtitle: const Text('同步完成前，雲端的開關暫時不能切換'),
          ),
        SwitchListTile(
          title: const Text('紀錄與雲端同步'),
          subtitle: Text(paused
              ? '已暫停（未登入）'
              : settings.syncRecords
                  ? '最後同步：${fmt(lastSync)}${syncError == 'merge_problem' ? '（資料整合出現問題，請到意見回饋回報）' : syncError != null ? '（上次失敗，稍後自動重試）' : ''}'
                  : '存到你自己的 Google 雲端硬碟中只有本 App 能讀取的區域'),
          value: settings.syncRecords,
          onChanged: cloudLocked
              ? null
              : (v) async {
                  setState(() => _toggling = true);
                  try {
                    await setRecordSync(context, services, v);
                  } finally {
                    if (mounted) setState(() => _toggling = false);
                  }
                },
        ),
        SwitchListTile(
          title: const Text('照片存到雲端'),
          subtitle: Text(paused
              ? '已暫停（未登入）'
              : '${settings.syncRecords || settings.syncPhotos ? '' : '要先打開「紀錄與雲端同步」。'}'
                  '存到你的雲端硬碟「媽媽記副食品/照片」資料夾。確定上傳成功後，手機上的那一份 7 天沒看就會刪掉，之後要看時再下載'),
          value: settings.syncPhotos,
          onChanged: cloudLocked
              ? null
              : (v) async {
                  setState(() => _toggling = true);
                  try {
                    await setPhotoSync(context, services, v);
                  } finally {
                    if (mounted) setState(() => _toggling = false);
                  }
                },
        ),
        for (final warning in [
          // 以前的版本可以只開照片;現在不行,請使用者把紀錄同步也打開。
          if (settings.syncPhotos && !settings.syncRecords)
            '「照片存到雲端」開著，但「紀錄與雲端同步」沒有開。手機遺失後只剩照片，對應的紀錄會遺失；其他手機也會以為這些照片沒有人用。請打開「紀錄與雲端同步」。',
          if (folderTrashed) folderTrashedMessage,
          if (settings.syncRecords && missingPhotos != null && !folderTrashed)
            '有 $missingPhotos 張照片在手機和雲端硬碟都找不到。可能還沒從另一支手機上傳；如果是把雲端硬碟的「媽媽記副食品」資料夾丟進垃圾桶了，請把整個資料夾還原。',
        ])
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(warning, style: Theme.of(context).textTheme.bodySmall!.copyWith(color: c.warn)),
          ),
        if (settings.syncRecords && user != null)
          ListTile(
            leading: const Icon(Icons.sync_rounded),
            title: const Text('現在同步'),
            onTap: () async {
              await services.sync.syncNow(reason: 'manual');
              // 不看 reason:按的時候如果正好在自動同步,syncNow 會直接等那一次,不會有 manual。
              // 照片可能要傳很久,不等它。
              if (services.sync.state == SyncState.ok) unawaited(services.photos.compareNow());
              if (!context.mounted) return;
              toast(context, services.sync.state == SyncState.ok ? '同步完成' : '同步沒有成功，稍後會自動重試');
            },
          ),
      ]),
      section('公用資料與版本', [
        ListTile(
          title: const Text('食材清單與單位'),
          subtitle: Text('需要登入 Google 才能更新公用資料。\n'
              '食材清單 ${catalog?.foodVersion ?? '-'}\n單位 ${catalog?.unitVersion ?? '-'}\n最後檢查：${fmt(lastCheck)}'),
          isThreeLine: true,
        ),
        ListTile(
          title: const Text('檢查更新'),
          subtitle: Text(Env.backendConfigured
              ? '（每天最多 10 次${raw[CheckKeys.checksLeft]?.isNotEmpty == true && raw[CheckKeys.checksLeftDay] == '${TimeRules.taipeiToday()}' ? '，今天還有 ${raw[CheckKeys.checksLeft]} 次' : ''}）'
              : '這個版本還沒設定後端網址'),
          trailing: _checking
              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.refresh_rounded),
          onTap: _checking || !Env.backendConfigured
              ? null
              : () async {
                  if (!await ensureSignedIn(context, services, '檢查更新', backend: true)) return;
                  setState(() => _checking = true);
                  final message = await services.check.run();
                  if (!mounted) return;
                  setState(() => _checking = false);
                  if (context.mounted) toast(context, message);
                },
        ),
        ListTile(
          title: const Text('App 版本'),
          subtitle: Text('${services.appVersion}(${services.buildNumber})${newer == null ? '' : '，有新版本 $newer 可以下載'}'),
          trailing: newer == null
              ? null
              : TextButton(onPressed: () => openLink(context, UpdateLinks.website), child: const Text('下載')),
        ),
        ListTile(
          title: const Text('開放原始碼授權'),
          subtitle: const Text('本 App 使用的套件與字型（Noto Sans TC 等）的授權條款'),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: () => showLicensePage(
            context: context,
            applicationName: '媽媽記副食品',
            applicationVersion: services.appVersion,
          ),
        ),
      ]),
      if (kDebugMode)
        // 除錯工具只在 debug 版出現;release 版在編譯時就被移除。
        section('除錯工具（只有 debug 版）', [
          ListTile(title: const Text('故意當機（Dart）'), onTap: () => throw StateError('debug crash')),
          ListTile(title: const Text('故意當機（原生層）'), onTap: PlatformInfo.debugCrashNative),
          ListTile(title: const Text('故意無回應'), onTap: PlatformInfo.debugHangMainThread),
        ]),
      const DisclaimerText(Disclaimers.general),
    ]);
  }

  /// 選單自動選定的秒數(0.5~5 秒)。只存在這支手機。
  Future<void> _pickDelay(BuildContext context, Store store, String key, String title, Duration current) async {
    final d = await showWheelPicker<Duration>(context,
        title: title, items: Timing.pickerDelayChoices, initial: current, label: (d) => '${secondsText(d)} 秒');
    if (d != null) await store.setSetting(key, '${d.inMilliseconds}');
  }
}
