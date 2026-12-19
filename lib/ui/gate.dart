import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData, rootBundle;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/log.dart';
import '../data/store.dart';
import '../services/daily_check.dart';
import '../services/services.dart';
import '../state/providers.dart';
import 'first_run/first_baby_page.dart';
import 'first_run/principles_page.dart';
import 'flows.dart';
import 'more/feedback_page.dart';
import 'more/import_export_page.dart';
import 'more/text_pages.dart';
import 'shell.dart';
import 'theme.dart';
import 'widgets/common.dart';
import '../services/feedback_service.dart';

/// 決定現在要顯示什麼:資料運用原則 → 第一個寶寶 → 強制更新 → 主畫面。
class AppGate extends ConsumerStatefulWidget {
  const AppGate({super.key, required this.navigatorKey});

  final GlobalKey<NavigatorState> navigatorKey;

  @override
  ConsumerState<AppGate> createState() => _AppGateState();
}

class _AppGateState extends ConsumerState<AppGate> with WidgetsBindingObserver {
  String? _policyVersion;
  bool _firstRunBusy = false;
  bool _startedForeground = false;
  bool _noticeShown = false;

  /// 主動登出開始、結束時重畫(清除期間不顯示第一次開啟的畫面)。
  late final ValueNotifier<bool> _signingOut = ref.read(servicesProvider).signingOut;

  void _signingOutChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _signingOut.addListener(_signingOutChanged);
    rootBundle.loadString('assets/texts/policy_version.txt').then((v) {
      if (mounted) setState(() => _policyVersion = v.trim());
    });
  }

  @override
  void dispose() {
    _signingOut.removeListener(_signingOutChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      AppLog.info('app.resumed');
      final services = ref.read(servicesProvider);
      unawaited(services.housekeeping.onReturn());
      unawaited(services.onForeground().then((_) => _offerNewVersion()));
    }
  }

  /// 有新版本:每個版本提醒一次。
  Future<void> _offerNewVersion() async {
    if (!mounted || !_startedForeground) return;
    final services = ref.read(servicesProvider);
    final newer = await services.check.takeNewVersion();
    final ctx = widget.navigatorKey.currentContext;
    if (newer == null || ctx == null || !ctx.mounted) return;
    final go = await showDialog<bool>(
      context: ctx,
      builder: (c) => AlertDialog(
        title: const Text('有新版本'),
        content: Text('媽媽記副食品 $newer 已經可以下載（目前是 ${services.appVersion}）。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('之後再說')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('前往下載')),
        ],
      ),
    );
    if (go == true && ctx.mounted) await openLink(ctx, UpdateLinks.website);
  }

  Future<void> _startOnce() async {
    if (_startedForeground) return;
    _startedForeground = true;
    final services = ref.read(servicesProvider);
    installConflictResolver(services, widget.navigatorKey, ref);
    await services.auth.init();
    final opened = services.onForeground();
    await _askAboutCrash(services);
    await opened;
    await _offerNewVersion();
  }

  Future<void> _askAboutCrash(Services services) async {
    // App 異常關閉後,下次開啟時提示(一天最多一次;只提示,不自動送)。
    final exit = await services.diagnostics.unexpectedExit();
    if (exit == null || !mounted) return;
    final ctx = widget.navigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    final go = await showDialog<bool>(
      context: ctx,
      builder: (c) => AlertDialog(
        content: const Text('App 上次意外關閉，要送出意見回饋告訴我們嗎？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('不要')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('要')),
        ],
      ),
    );
    if (!mounted) return;
    if (go == true) {
      final shell = ref.read(shellProvider.notifier);
      while (shell.pop()) {}
      shell.push(SubPage('意見回饋', (_) => const FeedbackPage(kind: FeedbackKind.problem)));
    } else {
      final c2 = widget.navigatorKey.currentContext;
      if (c2 != null && c2.mounted) {
        await showDialog(
          context: c2,
          builder: (c) => AlertDialog(
            content: const Text('如果問題持續發生，可點選右上角選單中的「意見回饋」提交問題，我們會嘗試進行修正。'),
            actions: [FilledButton(onPressed: () => Navigator.pop(c), child: const Text('好'))],
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final settingsAsync = ref.watch(settingsProvider);
    final babiesAsync = ref.watch(babiesProvider);
    final services = ref.watch(servicesProvider);
    final c = context.colors;
    if (!settingsAsync.hasValue || !babiesAsync.hasValue || _policyVersion == null) {
      return Scaffold(backgroundColor: c.bg, body: const SizedBox.expand());
    }
    final settings = settingsAsync.value!;
    final babies = babiesAsync.value!;
    AppLog.babyNames = [for (final b in babies) b.name];

    // 0. 主動登出的清除沒做完(上次中途被關掉、或清除失敗):整個 App 擋住,只能重試。
    //    不然登出狀態下還能看、還能新增前一個帳號的紀錄,下次清除時沒說一聲就一起刪掉。
    //    正在登出的流程自己會擋畫面(清完才放開),這時不換成這一頁。
    if (settings.raw[Keys.clearing] != null && !services.signingOut.value) {
      return _ClearingBlockedPage(services: services);
    }
    // 1. 資料運用原則(第一次開啟,或條款、政策改版後)。
    if (settings.policyAck != _policyVersion) {
      return PrinciplesPage(
        isUpdate: settings.policyAck != null,
        onAccepted: () => ref.read(storeProvider).setSetting(Keys.policyAck, _policyVersion),
      );
    }
    // 2. 沒有任何寶寶:新增寶寶、從匯出檔匯入、從雲端取回,三選一(匯入或取回進行中也留在這一頁)。
    // 主動登出、正在清除手機上的資料:清完、放開同步之前不顯示第一次開啟的畫面(那時從雲端取回會拿不到)。
    if (babies.isEmpty && services.signingOut.value) {
      return Scaffold(
        backgroundColor: c.bg,
        body: const Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text('正在登出…'),
          ]),
        ),
      );
    }
    if (babies.isEmpty || _firstRunBusy) {
      return FirstBabyPage(
        navigatorKey: widget.navigatorKey,
        onBusy: (busy) {
          if (mounted) setState(() => _firstRunBusy = busy);
        },
      );
    }
    // 3. 強制更新(只對有網路且有做版本檢查的手機生效;伺服器 7 天沒再確認就不擋,見 DailyCheckService.blocks)。
    if (DailyCheckService.blocks(
        appVersion: services.appVersion,
        minVersion: settings.raw[CheckKeys.forceMin],
        confirmedAt: settings.raw[CheckKeys.forceAt])) {
      return _ForceUpdatePage(reason: settings.raw[CheckKeys.forceReason] ?? '', url: settings.raw[CheckKeys.forceUrl] ?? '');
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_startOnce());
      _maybeNotice(settings.raw[CheckKeys.notice]);
    });
    return const MainShell();
  }

  /// 「App 有重大更新,更新後才能抓新的清單」:不強制,關得掉(一直跳出來又關不掉的提示會讓 App 很難用)。
  void _maybeNotice(String? notice) {
    if (notice == null || notice.isEmpty || _noticeShown) return;
    _noticeShown = true;
    final ctx = widget.navigatorKey.currentContext;
    if (ctx != null) toast(ctx, notice);
  }
}

/// 強制更新畫面。
///
/// 被擋住時主畫面不會載入,所以這裡自己準備登入狀態並重新檢查一次:後台調低門檻之後,
/// 使用者不用等到隔天、也不用重裝就能繼續用。也可以手動按「重新檢查」。
///
/// ★ 門檻與更新網址都是後端給的。為了不讓被入侵的後端把人鎖在自己的紀錄外面,或帶去別人的下載頁:
///   - 這一頁一定能匯出。匯出直接存到使用者自己的雲端硬碟,不經過我們的後端。不放匯入:
///     匯入舊格式的檔案時,要把紀錄送到後端轉換。
///   - 「前往更新」只打開 App 自己的 GitHub Release 或網站(UpdateLinks),其他網址改開網站。
///   - 實際會打開的網址也印在頁面上,點了一樣打開、也能複製(打不開瀏覽器時可以貼到別處)。
///     原因可以選取複製,但裡面的網址不做成連結:原因是後台的自由文字,不經過 UpdateLinks。
///   - 小螢幕、大字級或原因很長時放不下:整頁可以捲動,內容少時照樣置中。
class _ForceUpdatePage extends ConsumerStatefulWidget {
  const _ForceUpdatePage({required this.reason, required this.url});

  final String reason;
  final String url;

  @override
  ConsumerState<_ForceUpdatePage> createState() => _ForceUpdatePageState();
}

class _ForceUpdatePageState extends ConsumerState<_ForceUpdatePage> {
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final services = ref.read(servicesProvider);
      await services.auth.init();
      await services.check.maybeRun();
    });
  }

  Future<void> _recheck() async {
    final services = ref.read(servicesProvider);
    if (!await ensureSignedIn(context, services, '重新檢查版本', backend: true)) return;
    setState(() => _checking = true);
    try {
      final message = await services.check.run();
      final stillForced = await services.check.forceUpdate() != null;
      if (mounted && stillForced) toast(context, '還是需要更新（$message）');
    } catch (_) {
      if (mounted) toast(context, '檢查失敗，請稍後再試');
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  void _openUpdate() {
    final url = widget.url;
    if (url.isNotEmpty && !UpdateLinks.allowed(url)) {
      AppLog.warn('force_update.url_refused');
      toast(context, '更新網址不對，改開媽媽記副食品的網站');
    }
    openLink(context, UpdateLinks.target(url));
  }

  Future<void> _copyUpdateLink() async {
    await Clipboard.setData(ClipboardData(text: UpdateLinks.target(widget.url)));
    if (mounted) toast(context, '已複製更新網址');
  }

  void _openExport() {
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => Scaffold(appBar: AppBar(title: const Text('匯出紀錄')), body: const ImportExportPage(exportOnly: true)),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final reason = widget.reason;
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: SafeArea(
          child: LayoutBuilder(builder: (context, box) => SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: box.maxHeight - 48),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('需要更新', style: t.titleLarge),
              const SizedBox(height: 12),
              Text('這個版本需要更新才能繼續使用。', style: t.bodyLarge),
              if (reason.isNotEmpty) ...[
                const SizedBox(height: 8),
                SelectableText('原因：$reason', style: t.bodyLarge),
              ],
              const SizedBox(height: 16),
              Text('手機上的紀錄不會受影響，更新前也可以先匯出。', style: t.bodyMedium),
              const SizedBox(height: 24),
              FilledButton.icon(
                onPressed: _openUpdate,
                icon: const Icon(Icons.open_in_new_rounded),
                label: const Text('前往更新'),
              ),
              const SizedBox(height: 4),
              Row(children: [
                Expanded(
                  child: InkWell(
                    onTap: _openUpdate,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(
                        UpdateLinks.target(widget.url),
                        style: t.bodyMedium?.copyWith(
                          color: Theme.of(context).colorScheme.primary,
                          decoration: TextDecoration.underline,
                        ),
                      ),
                    ),
                  ),
                ),
                IconButton(
                  onPressed: _copyUpdateLink,
                  tooltip: '複製更新網址',
                  icon: const Icon(Icons.copy_rounded),
                ),
              ]),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: _checking ? null : _recheck,
                icon: _checking
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.refresh_rounded),
                label: const Text('重新檢查'),
              ),
              const SizedBox(height: 8),
              TextButton.icon(
                onPressed: _openExport,
                icon: const Icon(Icons.upload_rounded),
                label: const Text('匯出紀錄'),
              ),
            ]),
            ),
          )),
        ),
      ),
    );
  }
}

/// 主動登出時的清除沒做完:擋住整個 App,只能按「重試」。
class _ClearingBlockedPage extends StatefulWidget {
  const _ClearingBlockedPage({required this.services});

  final Services services;

  @override
  State<_ClearingBlockedPage> createState() => _ClearingBlockedPageState();
}

class _ClearingBlockedPageState extends State<_ClearingBlockedPage> {
  bool _trying = false;

  Future<void> _retry() async {
    setState(() => _trying = true);
    try {
      await widget.services.retryClearing();
    } catch (e, st) {
      AppLog.error('auth.clear_retry_failed', e, st);
      if (mounted) toast(context, '還是沒有刪完，請稍後再試；一直不行的話，請重新開啟 App');
    } finally {
      if (mounted) setState(() => _trying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('這支手機上的資料還在清除中', style: t.titleLarge),
                const SizedBox(height: 12),
                Text('上次登出時，手機上的資料沒有刪完（雲端硬碟裡的不受影響）。刪完之前不能使用 App，請按「重試」。',
                    style: t.bodyLarge),
                const SizedBox(height: 24),
                FilledButton.icon(
                  onPressed: _trying ? null : _retry,
                  icon: _trying
                      ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.refresh_rounded),
                  label: const Text('重試'),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
