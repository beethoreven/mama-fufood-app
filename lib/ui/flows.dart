import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/log.dart';
import '../core/text.dart';
import '../core/time.dart';
import '../data/store.dart';
import '../domain/catalog.dart';
import '../domain/record.dart';
import '../services/api_client.dart';
import '../services/auth_service.dart';
import '../services/drive_store.dart';
import '../services/feedback_service.dart';
import '../services/long_work.dart';
import '../services/services.dart';
import '../services/sync_engine.dart';
import '../state/providers.dart';
import 'more/babies_page.dart';
import 'more/feedback_page.dart';
import 'shell.dart';
import 'theme.dart';
import 'widgets/common.dart';

/// 需要使用者互動的流程(登入後的檢查、登出、開關雲端、刪除寶寶、同步衝突)。

/// 登入成功之後:換了帳號就自動關掉兩個雲端開關並提示。
Future<void> afterSignIn(BuildContext context, Services services) async {
  final user = services.auth.user;
  if (user == null) return;
  // 開關在登入那一刻就關掉了(Services._accountChosen,不靠畫面);這裡只負責說明。
  if (services.takeAccountSwitched() && context.mounted) {
    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('換了 Google 帳號'),
        content: const Text('這次登入的帳號和上次同步的帳號不同，已經先關閉「紀錄與雲端同步」和「照片存到雲端」。\n\n'
            '舊帳號雲端硬碟裡的照片，換帳號後不能下載來看（最近 7 天看過的可能還看得到）。要用這個帳號同步的話，請到 App 設定重新打開，'
            'App 會比對手機和雲端的資料。'),
        actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('知道了'))],
      ),
    );
  }
  // 不等:每日檢查可能要等剛醒來的伺服器,使用者按的那件事不能跟著等。
  unawaited(services.onForeground());
}

/// 主動登出(帳號選單的「登出」;[everywhere]:「登出所有裝置」)。登出會清掉手機上這個帳號的資料,
/// 換別的帳號登入才不會拿到它(Services.signOutAndClear)。所以:
///
/// - 匯出、匯入、同步、把照片下載回來正在進行時不能登出。
/// - [expired](使用者按下去那一刻「登入已過期」):只登出、不刪,資料的主人不變。
/// - 紀錄同步開著:先同步一次並等照片傳完,再看有沒有只在手機上的東西。全部在雲端才直接確認;
///   有的話列出數量,預設是取消。
/// - 紀錄同步沒開:警告會刪掉全部,可以先去匯出。
/// - 「登出所有裝置」([signOutEverywhere])已經先請後端撤銷了,這裡只負責這支手機。
///
/// 回傳 true:已經登出並清掉手機上的資料。
Future<bool> signOutFlow(BuildContext context, Services services,
    {bool expired = false, bool everywhere = false, VoidCallback? openExport}) async {
  final store = services.store;
  // 先拿好:清完之後回到第一次開啟的畫面,這一頁已經不在了,結果要顯示在那時看得到的畫面上。
  final messenger = ScaffoldMessenger.maybeOf(context);
  void say(String text, {int seconds = 5}) => messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text), duration: Duration(seconds: seconds)));
  if (expired) {
    // 只登出、不刪:同步、關照片開關都不擋;正在匯出或匯入(要用雲端硬碟的權限)才等它做完。
    if (services.transfer.step.value != null || services.signingOut.value) {
      toast(context, '正在匯出、匯入或登出，請等它完成再登出');
      return false;
    }
    final ok = await confirm(context, title: '要登出嗎？', message: _expiredKeeps, ok: '登出');
    if (!ok) return false;
    await services.auth.signOut();
    AppLog.info('auth.signed_out_kept');
    say('已登出，手機上的資料保留著', seconds: 3);
    return false;
  }
  if (everywhere) {
    // 後端已經撤銷了這個帳號的通行證:這支手機一定要登出。正在做的事就等它做完。
    await _blocking(context, '正在等匯出、匯入或同步做完…', services.waitUntilIdle);
  } else if (await services.busyForSignOut()) {
    if (context.mounted) toast(context, '正在匯出、匯入、同步或登出，請等它完成再登出');
    return false;
  }
  if (!context.mounted) return false;
  services.signingOut.value = true;
  var held = false, clearing = false;
  try {
    var recordsOn = await store.getSetting(Keys.syncRecords) == '1';
    if (recordsOn) {
      if (!context.mounted) return false;
      await _blocking(context, '正在確認資料都已存到雲端…', services.syncBeforeSignOut);
      // 同步時遇到衝突、選了「關閉雲端同步記錄」:當成同步沒開。
      recordsOn = await store.getSetting(Keys.syncRecords) == '1';
    }
    await services.holdCloud();
    held = true;
    if (!context.mounted) return false;
    final bool go;
    if (recordsOn) {
      final here = await services.onlyHere();
      final safe = here.records == 0 && here.babies == 0 && here.photos == 0 && !here.unsure;
      if (!context.mounted) return false;
      go = safe
          ? await confirm(context,
              title: '要登出嗎？',
              message: '登出後，這支手機上的紀錄與照片會刪除；雲端硬碟裡的保留，之後用同一個帳號登入可以取回。',
              ok: '登出')
          : await _confirmLosing(context, here);
    } else {
      final choice = await _confirmNoSync(context);
      if (choice == 'export') openExport?.call();
      go = choice == 'delete';
    }
    if (!go) return false;
    // 確認框開著的時候,登入可能過期了、通行證可能被撤銷了(不是這次「登出所有裝置」撤銷的),或是被要求
    // 強制更新:這些都不是使用者要的刪除,改成只登出、不刪。
    final forced = await services.check.forceUpdate() != null;
    if (forced || (!everywhere && services.auth.state != AuthState.signedIn)) {
      await services.auth.signOut();
      AppLog.info('auth.signed_out_kept', {'late': true, 'forced': forced});
      say(forced ? '需要先更新 App，這次登出不會刪除手機上的資料。' : _expiredKeeps, seconds: 8);
      return false;
    }
    clearing = true;
    var failed = false;
    Future<void> clear() async {
      try {
        await services.signOutAndClear();
      } catch (e, st) {
        // 已經登出、同步已經停住;沒清完的下次開 App 接著清(Services.finishClearing)。
        AppLog.error('auth.clear_failed', e, st);
        failed = true;
      }
    }

    // 使用者已經確認了:這一頁不在了也照樣清(只是沒有擋住畫面的進度框),不能停在握住的狀態。
    context.mounted ? await _blocking(context, '正在登出並刪除手機上的資料…', clear) : await clear();
    say(failed
        ? '已登出，但手機上的資料還沒刪完；下次開啟 App 時會接著刪除。'
        : everywhere
            ? '已登出所有裝置，這支手機上的資料已刪除'
            : '已登出，這支手機上的資料已刪除');
    return true;
  } finally {
    // 清除開始之後不放開:清完會自己放開;中途出錯的話留著,下次開 App 接著清。
    if (held && !clearing) services.releaseCloud();
    services.signingOut.value = false;
  }
}

const _expiredKeeps = '登入已過期，這次登出不會刪除手機上的資料；要刪除，請先重新登入再登出。';

/// [work] 做的這段時間:擋住畫面並說明在做什麼。
Future<void> _blocking(BuildContext context, String text, Future<void> Function() work) async {
  final nav = Navigator.of(context, rootNavigator: true);
  // 關的時候只關這一個(中間可能跳出別的對話框,例如同步衝突)。
  final route = DialogRoute<void>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(children: [
          const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 16),
          Expanded(child: Text(text)),
        ]),
      ),
    ),
  );
  unawaited(nav.push(route));
  try {
    await work();
  } finally {
    if (route.isActive) nav.removeRoute(route);
  }
}

/// 有東西只在這支手機上(或不能確定):列出來,預設取消。
Future<bool> _confirmLosing(BuildContext context, ({int records, int babies, int photos, bool unsure}) here) async {
  final parts = [
    if (here.records > 0) '${here.records} 筆紀錄',
    if (here.babies > 0) '${here.babies} 個寶寶的名稱',
    if (here.photos > 0) '${here.photos} 張照片',
  ];
  final message = [
    if (parts.isNotEmpty) '還有 ${parts.join('、')}只在這支手機上，現在登出會永久遺失。',
    if (here.unsure)
      parts.isEmpty
          ? '無法確認資料都已存到雲端（同步沒有成功，例如沒有網路，或雲端硬碟的照片資料夾在垃圾桶裡）。現在登出，只在這支手機上的資料會永久遺失。'
          : '同步也沒有成功，可能還有其他只在這支手機上的資料。',
  ].join('\n\n');
  final c = context.colors;
  final result = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('有資料只在這支手機上'),
      content: Text(message),
      actions: [
        TextButton(
          style: TextButton.styleFrom(foregroundColor: c.danger),
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('仍要刪除並登出'),
        ),
        FilledButton(autofocus: true, onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
      ],
    ),
  );
  return result ?? false;
}

/// 紀錄同步沒開:'export' 先去匯出、'delete' 刪除並登出、null 取消。
Future<String?> _confirmNoSync(BuildContext context) {
  final c = context.colors;
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('紀錄沒有同步到雲端'),
      content: const Text('這支手機的紀錄沒有同步到雲端。登出會刪除手機上的全部資料，沒有匯出備份就救不回來。'),
      actions: [
        TextButton(
          style: TextButton.styleFrom(foregroundColor: c.danger),
          onPressed: () => Navigator.pop(ctx, 'delete'),
          child: const Text('刪除並登出'),
        ),
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
        FilledButton(autofocus: true, onPressed: () => Navigator.pop(ctx, 'export'), child: const Text('先去匯出')),
      ],
    ),
  );
}

/// 登出所有裝置:確認之後先請後端讓這個帳號到現在為止的通行證全部失效;成功了,這支手機再照主動登出的
/// 流程走(先確認資料都在雲端、說明會刪除什麼)。連不上後端、後端拒絕時什麼都不動:其他手機其實還是
/// 登入狀態,不能讓這支手機看起來像已經做完了。撤銷之後在確認框按取消,這支手機的資料留著,但要重新登入。
Future<bool> signOutEverywhere(BuildContext context, Services services, {VoidCallback? openExport}) async {
  final ok = await confirm(context,
      title: '登出所有裝置？',
      message: '用這個帳號登入的每一支手機（包括這支）都要重新登入，才能檢查公用資料的更新、送出意見回饋；'
          '其他手機的雲端同步照常進行。\n\n'
          '接著這支手機會登出：先確認資料都已存到雲端，再刪除手機上的紀錄與照片（雲端硬碟裡的保留）。'
          '在那一步取消的話，資料留在這支手機上，但要重新登入。',
      ok: '登出所有裝置');
  if (!ok || !context.mounted) return false;
  // 撤銷之前先看:撤銷之後就一定要登出。撤銷的這段時間也算在登出:不能開始新的匯入、匯出。
  if (await services.busyForSignOut()) {
    if (context.mounted) toast(context, '正在匯出、匯入、同步或登出，請等它完成再登出');
    return false;
  }
  services.signingOut.value = true;
  try {
    try {
      await services.api.revokeAllSessions();
    } on ApiError catch (e) {
      if (context.mounted) toast(context, '沒有登出：${e.message}');
      return false;
    } on NotSignedIn {
      if (context.mounted) toast(context, '登入已過期，請先重新登入再試');
      return false;
    }
    AppLog.info('auth.signed_out_everywhere');
    if (!context.mounted) return false;
    return await signOutFlow(context, services, everywhere: true, openExport: openExport);
  } finally {
    services.signingOut.value = false;
  }
}

/// 按登入沒有成功時給使用者看的說明。
String signInMessage(Object e) {
  // 剛登出所有裝置,Google 給的是之前存著的登入資料(AuthService.signIn 已經讓 Google 忘掉它,再按一次就會拿到新的)。
  if (e is AccountNotOwner) {
    final owner = e.ownerEmail;
    return '這支手機上的資料屬於${owner == null ? '另一個 Google 帳號' : ' $owner'}。要換帳號，請先用原本的帳號登入，再登出。';
  }
  if (e is SignInBlocked) return '正在登出，請等它完成再登入';
  if (e is SessionRefused && e.code == SessionRefused.signedOutEverywhere) {
    return '這個帳號剛登出所有裝置，這次拿到的是之前的登入資料。請再按一次登入；還是不行的話，請過幾分鐘再試。';
  }
  final text = e.toString();
  if (text.contains('canceled')) return '已取消登入';
  if (text.contains('還沒設定')) return text.replaceFirst('Bad state: ', '');
  return '登入沒有成功，請稍後再試';
}

/// 按登入沒有成功:說明原因。後端不收這次的憑證([SessionRefused])時,選的帳號已經記住了
/// (雲端硬碟照常能用),所以照登入成功時一樣檢查是不是換了帳號([afterSignIn])。
Future<void> signInFailed(BuildContext context, Services services, Object e) async {
  if (e is SessionRefused) await afterSignIn(context, services);
  if (context.mounted) toast(context, signInMessage(e), seconds: e is SessionRefused || e is AccountNotOwner ? 6 : 3);
}

/// 確保已登入。沒登入就先問要不要登入(開啟任何雲端功能時,若未登入,先跳提醒並可跳轉登入)。
/// backend = true:這個操作要連後端(每日檢查、意見回饋),登入已過期時也要先重新登入。
Future<bool> ensureSignedIn(BuildContext context, Services services, String why, {bool backend = false}) async {
  final auth = services.auth;
  final expired = backend && auth.state == AuthState.sessionExpired;
  if (auth.signedIn && !expired) return true;
  final go = expired
      ? await confirm(context, title: '登入已過期', message: '$why需要重新登入 Google 帳號。', ok: '重新登入')
      : await confirm(context, title: '需要登入', message: '$why需要先用 Google 帳號登入。', ok: '登入');
  if (!go) return false;
  try {
    await auth.signIn();
    if (context.mounted) await afterSignIn(context, services);
    return backend ? auth.state == AuthState.signedIn : auth.signedIn;
  } catch (e) {
    if (context.mounted) await signInFailed(context, services, e);
    return false;
  }
}

/// 打開或關掉「紀錄與雲端同步」。打開時走「第一次開啟同步」的流程(多筆衝突對話框)。
/// 「照片存到雲端」跟著它:照片開著時不能關,不然雲端會留下一堆不知道是哪筆紀錄的照片。
Future<void> setRecordSync(BuildContext context, Services services, bool on) async {
  final store = services.store;
  if (!on) {
    if (await store.getSetting(Keys.syncPhotos) == '1') {
      if (context.mounted) toast(context, '請先關閉「照片存到雲端」');
      return;
    }
    await store.setSetting(Keys.syncRecords, '0');
    return;
  }
  if (!await ensureSignedIn(context, services, '紀錄與雲端同步')) return;
  try {
    await services.auth.driveAccessToken(interactive: true);
  } catch (_) {
    if (context.mounted) toast(context, '沒有取得雲端硬碟的權限，同步沒有打開');
    return;
  }
  await services.sync.startFresh(services.auth.user!.sub);
  await store.setSetting(Keys.syncRecords, '1');
  AppLog.info('sync.enabled');
  // 第一次打開可能要取回很多紀錄。登入與授權畫面都過了才開始掛通知。
  await LongWork.during('同步紀錄', (tell) async {
    void show() {
      if (services.sync.arriving.value case (final done, final total)) tell('從雲端取回紀錄 $done／$total');
    }

    services.sync.arriving.addListener(show);
    try {
      await services.sync.syncNow(reason: 'enabled');
    } finally {
      services.sync.arriving.removeListener(show);
    }
  });
}

/// 打開或關掉「照片存到雲端」。要先打開「紀錄與雲端同步」;關掉之前先把全部照片下載回手機。
Future<void> setPhotoSync(BuildContext context, Services services, bool on) async {
  final store = services.store;
  if (!on) {
    await _turnPhotosOff(context, services);
    return;
  }
  if (await store.getSetting(Keys.syncRecords) != '1') {
    if (context.mounted) toast(context, '請先打開「紀錄與雲端同步」');
    return;
  }
  if (!context.mounted) return;
  if (!await ensureSignedIn(context, services, '照片存到雲端')) return;
  try {
    await services.auth.driveAccessToken(interactive: true);
  } catch (_) {
    if (context.mounted) toast(context, '沒有取得雲端硬碟的權限，照片雲端沒有打開');
    return;
  }
  await store.setSetting(Keys.photosSwitchingOff, null);
  await store.setSetting(Keys.syncPhotos, '1');
  await store.setSetting(SyncKeys.account, services.auth.user!.sub);
  AppLog.info('photos.cloud_enabled');
  services.photos.processCloud();
}

Future<void> _turnPhotosOff(BuildContext context, Services services) async {
  if (!await ensureSignedIn(context, services, '把照片下載回手機')) return;
  // 登入了別的帳號:開關已經跟著關掉了(afterSignIn)。
  if (await services.store.getSetting(Keys.syncPhotos) != '1') return;
  try {
    await services.auth.driveAccessToken(interactive: true);
    final bytes = await services.photos.bytesToBringBack();
    if (!context.mounted) return;
    final ok = await confirm(context,
        title: '關閉照片存到雲端？',
        message: '關閉前會先把全部照片下載回手機，${bytes == 0 ? '現在都已經在手機上' : '大約 ${megabytesText(bytes)}'}。'
            '手機空間不足的話會取消，並清掉這次下載的照片。\n\n'
            '關閉後，新照片只存在手機上；已經在雲端硬碟的照片會留著。',
        ok: bytes == 0 ? '關閉' : '下載並關閉');
    if (!ok) return;
    final missing = await LongWork.during('把照片下載回手機', (tell) => services.photos.bringAllBack(
        progress: (done, total) => tell('把照片下載回手機 $done／$total')));
    if (context.mounted) {
      toast(context, missing == 0 ? '已關閉，照片都在手機上了' : '已關閉，照片都在手機上了，只有 $missing 張在雲端硬碟裡找不到');
    }
  } on CloudError catch (e) {
    if (!context.mounted) return;
    toast(context, e.kind == 'no_room' || e.kind == 'busy' ? e.message : '${e.message}。還沒有關閉，已經下載的照片會先留著，再關一次就會接著做',
        seconds: 8);
  } catch (e) {
    AppLog.warn('photos.off_failed', {'type': e.runtimeType.toString()});
    if (context.mounted) toast(context, '連不上雲端硬碟，還沒有關閉，請稍後再試');
  }
}

/// 檔案大小,例如「12.3 MB」。
String megabytesText(int bytes) => bytes < 100 * 1024 ? '不到 0.1 MB' : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

/// 改名。沒開雲端同步:直接改。有開同步:改名就是另一個寶寶,
/// 另外建立新名字的寶寶、複製目前的紀錄與照片,原本的寶寶保留。
Future<void> renameBabyFlow(BuildContext context, WidgetRef ref, Baby baby) async {
  final services = ref.read(servicesProvider);
  final store = services.store;
  final name = await askBabyName(context, title: '改名', initial: baby.name);
  if (name == null || name == baby.name || !context.mounted) return;
  final syncOn = await store.getSetting(Keys.syncRecords) == '1';
  try {
    if (!syncOn) {
      await store.renameBaby(baby.seq, name);
      return;
    }
    if (!context.mounted) return;
    final go = await confirm(context,
        title: '改名會變成另一個寶寶',
        message: '有開「紀錄與雲端同步」時，改名就是另一個寶寶：會另外建立「$name」，'
            '並把「${baby.name}」目前的紀錄與照片複製一份過去。\n\n'
            '原本的「${baby.name}」和它的紀錄會保留，不需要的話可以之後刪除。',
        ok: '建立「$name」');
    if (!go || !context.mounted) return;
    // 先確定每張照片都讀得到(可能只在雲端),讀不到就整個不做。
    final rows = await store.watchAll(baby.seq).first;
    final bytes = <String, List<int>>{};
    for (final id in [for (final r in rows) ...r.photoIds]) {
      final b = await services.photos.bytesOf(id);
      if (b == null) {
        if (context.mounted) toast(context, '有照片暫時讀不到（可能沒有網路），沒有改名');
        return;
      }
      bytes[id] = b;
    }
    final (copy, photos) = await store.copyBaby(baby.seq, name);
    for (final (oldId, newPhotoId, recordId) in photos) {
      await services.photos.importPhoto(newPhotoId, recordId, bytes[oldId]!);
    }
    await store.setSetting(Keys.currentBaby, '${copy.seq}');
    AppLog.info('baby.copied_on_rename', {'records': rows.length, 'photos': photos.length});
    if (context.mounted) toast(context, '已建立「$name」，複製了 ${rows.length} 筆紀錄；原本的「${baby.name}」保留著');
  } on InputProblem catch (e) {
    if (context.mounted) toast(context, e.message);
  } finally {
    services.sync.requestSoon();
  }
}

/// 刪除寶寶:①警告通知按確定 → ②輸入「刪除{寶寶名}的紀錄」按確定 →
/// ③重新登入 Google(只有該寶寶在雲端有資料時才需要,而且必須是存放這些資料的同一個帳號),
/// 成功後執行並通知。確認視窗註明「已匯出的檔案不會被刪除」。
Future<void> deleteBabyFlow(BuildContext context, WidgetRef ref, Baby baby) async {
  final services = ref.read(servicesProvider);
  final store = services.store;
  final ok1 = await confirm(context,
      title: '刪除「${baby.name}」？',
      message: '「${baby.name}」的所有紀錄與照片都會刪除，而且無法復原。\n已匯出的檔案不會被刪除。',
      ok: '繼續',
      danger: true);
  if (!ok1 || !context.mounted) return;
  final phrase = '刪除${baby.name}的紀錄';
  final typed = await showDialog<bool>(
    context: context,
    builder: (ctx) {
      final controller = TextEditingController();
      return StatefulBuilder(builder: (ctx, setState) {
        return AlertDialog(
          title: const Text('再確認一次'),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('請輸入「$phrase」'),
            const SizedBox(height: 8),
            TextField(controller: controller, autofocus: true, onChanged: (_) => setState(() {})),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: ctx.colors.danger, foregroundColor: ctx.colors.bg),
              onPressed: controller.text.trim() == phrase ? () => Navigator.pop(ctx, true) : null,
              child: const Text('刪除'),
            ),
          ],
        );
      });
    },
  );
  if (typed != true || !context.mounted) return;

  // 這個寶寶在雲端有沒有資料(紀錄或照片任一)。
  final db = store.db;
  final rows = await (db.select(db.records)..where((r) => r.babySeq.equals(baby.seq))).get();
  final photoIds = [for (final r in rows) if (r.photoIds.isNotEmpty) ...r.photoIds.split(',')];
  final cloudPhotos = await services.photos.cloudFileIds(photoIds);
  final syncedAccount = await store.getSetting(SyncKeys.account);
  final everSynced = rows.any((r) => r.cloudUpdatedAt != null) || syncedAccount != null && await store.getSetting(Keys.syncRecords) == '1';
  final hasCloud = cloudPhotos.isNotEmpty || everSynced;
  if (hasCloud) {
    if (!context.mounted) return;
    final relogin = await confirm(context,
        title: '重新登入 Google',
        message: '「${baby.name}」在雲端硬碟也有資料，要一起刪除。請重新登入存放這些資料的 Google 帳號。',
        ok: '登入');
    if (!relogin) return;
    try {
      await services.auth.signIn();
    } on SessionRefused catch (e) {
      if (context.mounted) await afterSignIn(context, services);
      if (context.mounted) {
        toast(context, e.code == SessionRefused.signedOutEverywhere ? signInMessage(e) : '沒有登入，所以沒有刪除', seconds: 5);
      }
      return;
    } on AccountNotOwner catch (e) {
      if (context.mounted) toast(context, signInMessage(e), seconds: 6);
      return;
    } catch (_) {
      if (context.mounted) toast(context, '沒有登入，所以沒有刪除');
      return;
    }
    if (syncedAccount != null && services.auth.user?.sub != syncedAccount) {
      // 換成了別的帳號:同步跟著關掉(afterSignIn),不然會往這個帳號的雲端硬碟同步。
      if (context.mounted) await afterSignIn(context, services);
      if (context.mounted) toast(context, '這不是存放這些資料的帳號，所以沒有刪除');
      return;
    }
    try {
      final CloudStore cloud = services.interactiveCloud();
      final recordFiles = await services.sync.cloudRecordsOfBaby(cloud, baby.seq);
      // 同步過的話,別支手機上傳的照片也一起刪,包含這支手機還沒同步下來的紀錄的照片。
      // 沒同步過的只刪這支手機上傳的:別支手機可能還在用同一張。
      final here = {for (final r in rows) CloudNames.record(r.id)};
      final photoFiles = everSynced
          ? await services.photos.cloudFileIds([
              ...photoIds,
              ...await services.sync.photoIdsIn(cloud, recordFiles.where((f) => !here.contains(f.name))),
            ], byName: cloud)
          : cloudPhotos;
      for (final id in photoFiles) {
        await cloud.delete(id);
      }
      for (final f in recordFiles) {
        await cloud.delete(f.id);
      }
    } catch (e) {
      AppLog.warn('baby.cloud_delete_failed', {'type': e.runtimeType.toString()});
      if (context.mounted) toast(context, '雲端的資料沒有刪成功，請確認網路後再試；手機上的資料還在');
      return;
    }
  }
  final removed = await store.deleteBabyLocal(baby.seq);
  await services.photos.deleteFromPhone(removed);
  AppLog.info('baby.deleted', {'cloud': hasCloud});
  services.sync.requestSoon();
  if (context.mounted) toast(context, '已刪除「${baby.name}」的紀錄');
}

/// 同步衝突:只有一筆 → 顯示差異,選保留哪一邊;多筆 → 四個選項,
/// 覆蓋類的選項按下前再多一層確認。
Future<ConflictChoice> resolveConflicts(BuildContext context, Catalog? catalog, List<SyncConflict> conflicts) async {
  if (conflicts.length == 1) {
    final c = conflicts.first;
    String describe(FeedRecord? r) {
      if (r == null) return '（已刪除）';
      final food = catalog?.food(r.foodId);
      final t = r.localTime;
      return '${t.month}/${t.day} ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}'
          ' ${food?.emoji ?? ''}${food?.name ?? ''}\n食用量 ${Amount.format(r.eatenCenti)}'
          '${r.note.isEmpty ? '' : '\n備註：${r.note}'}';
    }

    final keepLocal = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('有一筆資料與雲端衝突'),
        content: SingleChildScrollView(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            const Text('手機上的：'),
            Text(describe(c.local)),
            const SizedBox(height: 12),
            const Text('雲端的：'),
            Text(describe(c.remote)),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('保留雲端的')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('保留手機上的')),
        ],
      ),
    );
    return keepLocal == true ? ConflictChoice.localWins : ConflictChoice.cloudWins;
  }
  while (true) {
    if (!context.mounted) return ConflictChoice.keepNewer;
    final choice = await showDialog<ConflictChoice>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => SimpleDialog(
        title: Text('你有 ${conflicts.length} 筆資料與雲端衝突，無法同步'),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
            child: Text('衝突的日期：${conflictDaysText(conflicts)}\n可以先選「關閉雲端同步記錄」自己修改（「照片存到雲端」也會一起關閉）；'
                '最快的做法是「以雲端覆蓋本機」。'),
          ),
          SimpleDialogOption(onPressed: () => Navigator.pop(ctx, ConflictChoice.keepNewer), child: const Text('每筆保留較新的（建議）')),
          SimpleDialogOption(onPressed: () => Navigator.pop(ctx, ConflictChoice.localWins), child: const Text('以本機覆蓋雲端')),
          SimpleDialogOption(onPressed: () => Navigator.pop(ctx, ConflictChoice.cloudWins), child: const Text('以雲端覆蓋本機')),
          SimpleDialogOption(onPressed: () => Navigator.pop(ctx, ConflictChoice.stopSync), child: const Text('關閉雲端同步記錄')),
        ],
      ),
    );
    if (choice == null) continue;
    if (choice == ConflictChoice.localWins || choice == ConflictChoice.cloudWins) {
      if (!context.mounted) return ConflictChoice.keepNewer;
      final sure = await confirm(context,
          title: '確定嗎？',
          message: choice == ConflictChoice.localWins ? '衝突的資料會全部以手機上的為準，雲端的那份會被蓋掉。' : '衝突的資料會全部以雲端的為準，手機上的那份會被蓋掉。',
          ok: '確定',
          danger: true);
      if (!sure) continue;
    }
    return choice;
  }
}

/// 衝突的日期:手機上與雲端那份的日期都算,從舊到新,最多列 10 個。
String conflictDaysText(List<SyncConflict> conflicts, {int max = 10}) {
  final days = <Day>{
    for (final c in conflicts) ...[c.local.day, if (c.remote != null) c.remote!.day],
  }.toList()
    ..sort();
  final shown = days.take(max).map((d) => '${d.year}/${d.month}/${d.day}').join('、');
  return days.length > max ? '$shown 等共 ${days.length} 天' : shown;
}

/// 不跳畫面的同步(背景)遇到衝突或預期外的狀況時,用最上層的畫面問使用者。
void installConflictResolver(Services services, GlobalKey<NavigatorState> navigator, WidgetRef ref) {
  services.sync.resolver = (conflicts) async {
    final context = navigator.currentContext;
    if (context == null) return ConflictChoice.keepNewer;
    return resolveConflicts(context, ref.read(catalogProvider).value, conflicts);
  };
  var shown = false;
  services.sync.onMergeProblem = (_) async {
    // 每次開 App 只說一次;之後的同步遇到同樣的狀況,設定頁會顯示。
    if (shown) return;
    final context = navigator.currentContext;
    if (context == null || !context.mounted) return;
    shown = true;
    await showIntegrationProblem(context, ref);
  };
}

/// 資料整合(同步或匯入)遇到預期外的狀況:說明手機上的資料沒動,並在同一個視窗提供回報。
/// 相關資訊已經寫進診斷記錄,回報時會一起送出。
Future<void> showIntegrationProblem(BuildContext context, WidgetRef ref) async {
  final report = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('資料整合出現問題'),
      content: const Text('合併資料時遇到預期外的狀況，這次沒有完成，手機上的資料沒有變動。\n\n'
          '相關資訊已經記下來了，回報給我們可以幫助我們修正。'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('關閉')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('回報錯誤')),
      ],
    ),
  );
  if (report != true) return;
  final shell = ref.read(shellProvider.notifier);
  while (shell.pop()) {}
  shell.push(SubPage('意見回饋', (_) => const FeedbackPage(kind: FeedbackKind.problem)));
}

/// 需要雲端硬碟權限的操作前用:先確定登入、再要權限。
Future<bool> ensureDrive(BuildContext context, Services services, String why) async {
  if (!await ensureSignedIn(context, services, why)) return false;
  try {
    await services.auth.driveAccessToken(interactive: true);
    return true;
  } on NotSignedIn {
    return false;
  } catch (_) {
    if (context.mounted) toast(context, '沒有取得雲端硬碟的權限');
    return false;
  }
}
