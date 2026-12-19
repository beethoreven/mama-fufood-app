import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/log.dart';
import '../../data/store.dart';
import '../../services/cache_leftovers.dart';
import '../../services/export_service.dart';
import '../../services/import_service.dart';
import '../../services/long_work.dart';
import '../../services/services.dart';
import '../../state/providers.dart';
import '../flows.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// 匯入/匯出。需要登入 Google 與雲端硬碟權限。
class ImportExportPage extends ConsumerStatefulWidget {
  const ImportExportPage({super.key, this.exportOnly = false});

  /// 只顯示匯出(強制更新畫面用:匯入舊格式時會把紀錄送到後端轉換)。
  final bool exportOnly;

  @override
  ConsumerState<ImportExportPage> createState() => _ImportExportPageState();
}

class _ImportExportPageState extends ConsumerState<ImportExportPage> {
  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final t = Theme.of(context).textTheme;
    final transfer = ref.watch(servicesProvider).transfer;
    // 正在做什麼放在服務(TransferStep):離開這一頁再回來,看到的還是同一件工作,按鈕也還是不能按。
    return ValueListenableBuilder<String?>(
      valueListenable: transfer.step,
      builder: (context, step, _) {
        final busy = step != null;
        return ListView(padding: const EdgeInsets.all(12), children: [
          AppCard(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('匯出', style: t.titleSmall),
              const SizedBox(height: 6),
              Text('把這支手機上全部寶寶的紀錄與照片，整份加密存到你的 Google 雲端硬碟「媽媽記副食品」資料夾。'
                  '沒有紀錄也可以匯出（裡面有設定）。', style: t.bodyMedium),
              const SizedBox(height: 6),
              Text('匯出檔會整份加密（包含照片），只能用目前登入的 Google 帳號匯入。換了帳號就無法匯入，我們也無法幫你解開。',
                  style: t.bodySmall!.copyWith(color: c.warn)),
              const SizedBox(height: 12),
              FilledButton.icon(onPressed: busy ? null : _export, icon: const Icon(Icons.upload_rounded), label: const Text('匯出')),
            ]),
          ),
          if (!widget.exportOnly) ...[
            const SizedBox(height: 12),
            AppCard(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('匯入', style: t.titleSmall),
                const SizedBox(height: 6),
                Text('選一個本 App 的匯出檔（.mff）。要用匯出時的 Google 帳號登入。同名的寶寶如果資料不一樣，'
                    '可以選保留手機上的資料或用匯入檔取代；不同名的寶寶會新增。', style: t.bodyMedium),
                const SizedBox(height: 6),
                Text('匯入前會先關閉「紀錄與雲端同步」與「照片存到雲端」。匯入完成後請自行重新開啟，App 會再處理與雲端資料的差異。',
                    style: t.bodySmall!.copyWith(color: c.warn)),
                const SizedBox(height: 12),
                OutlinedButton.icon(onPressed: busy ? null : _import, icon: const Icon(Icons.download_rounded), label: const Text('匯入')),
              ]),
            ),
          ],
          if (busy) ...[
            const SizedBox(height: 16),
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: 10),
              Flexible(child: Text('$step…', style: t.bodyMedium)),
            ]),
            if (transfer.exporting) ...[
              const SizedBox(height: 8),
              Text('照片多的時候會花比較久。可以先切到別的 App，會繼續匯出，但不要從最近使用的清單把這個 App 滑掉。網路中斷時會等恢復後自動接著傳。',
                  textAlign: TextAlign.center, style: t.bodySmall!.copyWith(color: c.warn)),
            ],
          ],
          const DisclaimerText(Disclaimers.general),
        ]);
      },
    );
  }

  Future<void> _export() async {
    final services = ref.read(servicesProvider);
    final transfer = services.transfer;
    if (!_begin(context, services, '準備', export: true)) return;
    // 先拿好:匯出途中離開這一頁,匯出照樣做完,結果要顯示在當時看得到的畫面上。
    final messenger = ScaffoldMessenger.maybeOf(context);
    void say(String text) => messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 8)));
    try {
      if (!await ensureDrive(context, services, '匯出')) return;
      final result = await LongWork.during(
          '匯出',
          (tell) => services.exporter.run(services.interactiveCloud(), progress: (s) {
                tell('匯出：$s');
                transfer.update(s);
              }));
      transfer.end();
      final where = '已存到雲端硬碟「媽媽記副食品」資料夾：\n${result.fileName}';
      final what = '寶寶 ${result.babies} 個、紀錄 ${result.records} 筆、照片 ${result.photos} 張，已經讀回來檢查過。';
      if (!mounted) {
        say('匯出完成，$where\n$what');
        return;
      }
      await showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('匯出完成'),
          content: Text('$where\n\n$what'),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('好'))],
        ),
      );
    } on ExportProblem catch (e) {
      mounted ? _problem('匯出沒有完成', e.message) : say('匯出沒有完成：${e.message}');
    } catch (e, st) {
      AppLog.error('export.error', e, st);
      mounted ? _problem('匯出沒有完成', '匯出沒有成功，請再試一次。') : say('匯出沒有完成，請再試一次。');
    } finally {
      transfer.end();
    }
  }

  void _problem(String title, String message) => _problemDialog(context, title, message);

  Future<void> _import() => importFlow(context, ref, (_) {});
}

/// 開始匯出或匯入;已經有一件在做(可能是離開這一頁之前開始的)就說明並回傳 false。
bool _begin(BuildContext context, Services services, String label, {bool export = false}) {
  // 正在登出:清除會刪掉這些資料與暫存,不能同時匯出或匯入。
  if (services.signingOut.value) {
    toast(context, '正在登出，請等它完成');
    return false;
  }
  if (services.transfer.begin(label, export: export)) return true;
  toast(context, '正在匯出或匯入，請等它完成');
  return false;
}

/// 匯入流程(匯入/匯出頁與第一次開啟共用)。step 回報目前的步驟,null 表示沒有在跑。
Future<void> importFlow(BuildContext context, WidgetRef ref, void Function(String? step) step) async {
  final services = ref.read(servicesProvider);
  final transfer = services.transfer;
  if (!_begin(context, services, '選擇匯出檔')) return;
  // 先拿好:離開這一頁之後匯入還是會做完(紀錄照樣寫進去),那時這一頁的 context 已經不能用,
  // 結果要顯示在當時看得到的畫面上,不然沒有人知道匯入完成了沒有。
  final messenger = ScaffoldMessenger.maybeOf(context);
  void say(String text) => messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 8)));
  String? current;
  void setStep(String? s) {
    current = s;
    step(s);
    if (s != null) transfer.update(s);
  }

  // 系統檔案選擇器改用一般檔案類型挑選,再由 App 檢查檔頭。
  final List<PlatformFile> picked;
  try {
    picked = await FilePicker.pickFiles(type: FileType.any);
  } catch (_) {
    transfer.end();
    rethrow;
  }
  if (picked.isEmpty) {
    transfer.end();
    return;
  }
  final paths = [for (final f in picked) ?f.path];
  ImportPlan? plan;
  try {
    if (!context.mounted || paths.isEmpty) return;
    if (picked.length > 1) throw const ImportProblem('一次只能匯入一個檔案，請只選一個匯出檔。');
    final file = File(paths.single);
    setStep('檢查檔案');
    await services.importer.checkFile(file);
    if (!context.mounted) return;
    if (!await ensureDrive(context, services, '匯入')) return;
    final ready = await LongWork.during(
        '匯入',
        (tell) => services.importer.prepare(file, services.interactiveCloud(), progress: (s) {
              tell('匯入：$s');
              setStep(s);
            }));
    plan = ready;
    if (!context.mounted) {
      say('離開了匯入的頁面，這次沒有匯入。');
      return;
    }
    setStep(null);
    transfer.update('等待確認');

    // 第 8 步:先說明,再關閉兩個雲端開關。
    final go = await confirm(context,
        title: '要匯入嗎？',
        message: '檔案裡有 ${ready.parsed.babies.length} 個寶寶、'
            '${ready.parsed.babies.fold<int>(0, (n, b) => n + b.records.length)} 筆紀錄。\n\n'
            '匯入前會先關閉「紀錄與雲端同步」與「照片存到雲端」。匯入完成後請自行重新開啟，App 會再處理與雲端資料的差異。',
        ok: '匯入');
    if (!go || !context.mounted) return;
    await services.store.setSetting(Keys.syncRecords, '0');
    await services.store.setSetting(Keys.syncPhotos, '0');

    // 第 9 步:同名寶寶有資料衝突 → 保留舊資料或匯入(直接取代);取代前要輸入寶寶名稱確認。
    final replace = <String, bool>{};
    for (final m in ready.conflicts) {
      if (!context.mounted) return;
      replace[m.file.name] = await _askReplace(context, m.file.name);
    }
    setStep('寫入資料');
    final summary = await LongWork.during('匯入：寫入資料', (_) => services.importer.apply(ready, replace));
    final done = '匯入了 ${summary.babies} 個寶寶、${summary.records} 筆紀錄'
        '${summary.skipped > 0 ? '，保留了 ${summary.skipped} 個寶寶在手機上的資料' : ''}。';
    const syncAgain = '要同步的話，請到 App 設定重新打開「紀錄與雲端同步」與「照片存到雲端」。';
    if (!context.mounted) {
      // 寫入的時候離開了這一頁:結果照樣要說。
      say('匯入完成：$done$syncAgain');
      return;
    }
    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('匯入完成'),
        content: Text('$done\n\n$syncAgain'),
        actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('好'))],
      ),
    );
  } on ImportProblem catch (e) {
    context.mounted ? _problemDialog(context, '沒有匯入', e.message) : say('沒有匯入：${e.message}');
  } catch (e, st) {
    AppLog.error('import.error', e, st);
    if (!context.mounted) {
      // 紀錄的寫入在同一個交易裡,失敗時手機上的紀錄不變。
      say('匯入沒有成功，手機上的紀錄沒有改變，請再試一次。');
      return;
    }
    // 寫入資料(和手機上的資料整合)時出錯是預期外的:提供回報。紀錄的寫入在同一個交易裡,失敗時手機上的紀錄不變。
    if (current == '寫入資料') {
      await showIntegrationProblem(context, ref);
    } else {
      _problemDialog(context, '沒有匯入', '匯入沒有成功，請再試一次。');
    }
  } finally {
    if (plan != null) await services.importer.cleanup(plan);
    // 選擇器複製到暫存資料夾的那一份,用完就刪(使用者自己的檔案不會動到)。
    for (final path in paths) {
      await const CacheLeftovers().removePicked(path);
    }
    setStep(null);
    transfer.end();
  }
}

Future<bool> _askReplace(BuildContext context, String name) async {
  final choice = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      title: Text('「$name」的資料不一樣'),
      content: Text('手機上的「$name」和匯入檔裡的不一樣。要保留手機上的資料，還是用匯入檔直接取代（不做整合）？'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('匯入（取代）')),
        FilledButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('保留舊資料')),
      ],
    ),
  );
  if (choice != true || !context.mounted) return false;
  final controller = TextEditingController();
  final typed = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        title: const Text('確定要取代嗎？'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('手機上「$name」的紀錄會全部換成匯入檔的，匯入檔裡沒有的照片也會刪除，無法在 App 裡復原（已經存到雲端的，會移到雲端硬碟的垃圾桶）。請輸入寶寶名稱「$name」確認。'),
          const SizedBox(height: 8),
          TextField(controller: controller, autofocus: true, onChanged: (_) => setState(() {})),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('保留舊資料')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: ctx.colors.danger, foregroundColor: ctx.colors.bg),
            onPressed: controller.text.trim() == name ? () => Navigator.pop(ctx, true) : null,
            child: const Text('取代'),
          ),
        ],
      ),
    ),
  );
  return typed == true;
}

void _problemDialog(BuildContext context, String title, String message) {
showDialog(
  context: context,
  builder: (ctx) => AlertDialog(
    title: Text(title),
    content: Text(message),
    actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('好'))],
  ),
);
}
