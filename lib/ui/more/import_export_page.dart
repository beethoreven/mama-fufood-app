import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/log.dart';
import '../../core/time.dart';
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

/// 匯入/匯出。一般的匯出與匯入加密檔需要登入 Google 與雲端硬碟權限;不加密匯出(卡片下方空白處的入口)
/// 與匯入不加密檔不用登入。
class ImportExportPage extends ConsumerStatefulWidget {
  const ImportExportPage({super.key, this.exportOnly = false});

  /// 只顯示匯出(強制更新畫面用:匯入舊格式時會把紀錄送到後端轉換)。
  final bool exportOnly;

  /// 卡片下方的空白點擊區(測試用)。
  @visibleForTesting
  static const blankKey = ValueKey('import_export_blank');

  @override
  ConsumerState<ImportExportPage> createState() => _ImportExportPageState();
}

class _ImportExportPageState extends ConsumerState<ImportExportPage> {
  /// 不加密匯出的入口:卡片下方的空白處 10 秒內點 20 下才出現,只在這次留在這一頁時有效。
  static const tapsNeeded = 20;
  static const tapsWithin = Duration(seconds: 10);

  /// 空白處最少的高度(畫面小、字放大時也點得到)。
  static const _tapAreaMin = 160.0;

  /// 酒紅色:淺色、深色主題的卡片上都看得清楚,配白字。
  static const _wine = Color(0xFF7B1E2B);

  /// 最近 [tapsNeeded] 次點空白處的時間(滑動視窗:第 1 下與第 20 下相差不到 [tapsWithin])。
  final _taps = <DateTime>[];
  var _plainShown = false;

  void _tapBlank() {
    if (_plainShown) return;
    _taps.add(TimeRules.now());
    if (_taps.length > tapsNeeded) _taps.removeAt(0);
    if (_taps.length == tapsNeeded && _taps.last.difference(_taps.first) < tapsWithin) {
      setState(() => _plainShown = true);
    }
  }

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
        return CustomScrollView(slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
            sliver: SliverList.list(children: [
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
              if (_plainShown) ...[
                const SizedBox(height: 12),
                AppCard(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('不加密匯出', style: t.titleSmall),
                    const SizedBox(height: 6),
                    Text.rich(
                        TextSpan(children: [
                          const TextSpan(text: '把這支手機上全部寶寶的紀錄與照片，存成一個'),
                          const TextSpan(text: '不加密', style: TextStyle(fontWeight: FontWeight.bold)),
                          const TextSpan(text: '的檔案，存到你選的位置。'),
                        ]),
                        style: t.bodyMedium),
                    const SizedBox(height: 6),
                    Text(_plainWarning, style: t.bodySmall!.copyWith(color: c.warn)),
                    const SizedBox(height: 12),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(backgroundColor: _wine, foregroundColor: Colors.white),
                      onPressed: busy ? null : _exportPlain,
                      icon: const Icon(Icons.lock_open_rounded),
                      label: const Text('不加密匯出'),
                    ),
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
            ]),
          ),
          // 卡片下方剩下的空白:不透明的點擊區,沒有任何回饋,也不給無障礙服務。
          SliverFillRemaining(
            hasScrollBody: false,
            child: GestureDetector(
              key: ImportExportPage.blankKey,
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: _tapBlank,
              child: const SizedBox(width: double.infinity, height: _tapAreaMin),
            ),
          ),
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

  static const _plainWarning = '這個檔案不會加密，也不綁任何 Google 帳號：檔案一旦外流，任何人都能打開、拿去用。要用這種方式匯出，請三思。';

  /// 不加密匯出:不需要登入,存到使用者選的位置(檔案很大也不整個放進記憶體:從暫存的 zip 一段一段寫出)。
  Future<void> _exportPlain() async {
    final services = ref.read(servicesProvider);
    final transfer = services.transfer;
    if (!FilePicker.supportsSaveFileFromStream) {
      _problem('匯出沒有完成', '這支手機不能用這種方式存檔。');
      return;
    }
    if (!_begin(context, services, '準備', export: true)) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    void say(String text) => messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 8)));
    try {
      final room = await services.exporter.roomNeededPlain();
      if (!mounted) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('不加密匯出'),
          content: SingleChildScrollView(
            child: Text('要把這支手機上全部寶寶的紀錄與照片匯出成一個不加密的檔案嗎？\n\n$_plainWarning\n\n'
                '製作時手機上大約需要 ${megabytesText(room)} 的空間，完成後會清掉。'),
          ),
          actions: [
            TextButton(autofocus: true, onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: _wine, foregroundColor: Colors.white),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('我了解，仍要匯出'),
            ),
          ],
        ),
      );
      if (go != true) return;
      // 只在雲端的照片由使用者選:下載要連得上雲端硬碟(原本的帳號拿不到權杖時會失敗),只匯出手機上有的完全不碰雲端。
      final cloudOnly = await services.exporter.cloudOnlyPhotos();
      var download = false;
      if (cloudOnly > 0) {
        if (!mounted) return;
        final choice = await _askCloudOnly(context, cloudOnly);
        if (choice == null) return;
        download = choice;
      }
      final result = await LongWork.during(
          '匯出',
          (tell) => services.exporter.runPlain(
              download: download,
              save: _saveZip,
              progress: (s) {
                tell('匯出：$s');
                transfer.update(s);
              }));
      transfer.end();
      if (result == null) {
        say('沒有存檔');
        return;
      }
      final lacks = result.missing == 0 ? '' : '\n\n有 ${result.missing} 張照片拿不到，沒有放進這個檔案。';
      final text = '已存成不加密的檔案：\n${result.fileName}\n\n'
          '寶寶 ${result.babies} 個、紀錄 ${result.records} 筆、照片 ${result.photos} 張。\n\n'
          '請妥善保管，這個檔案任何人都能打開。$lacks';
      if (!mounted) {
        say('匯出完成，$text');
        return;
      }
      await showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('匯出完成'),
          content: Text(text),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('好'))],
        ),
      );
    } on ExportProblem catch (e) {
      mounted ? _problem('匯出沒有完成', e.message) : say('匯出沒有完成：${e.message}');
    } catch (e, st) {
      AppLog.error('export.plain_failed', e, st);
      mounted ? _problem('匯出沒有完成', '匯出沒有成功，請再試一次。') : say('匯出沒有完成，請再試一次。');
    } finally {
      transfer.end();
    }
  }

  /// 有照片只在雲端:true 是下載後放進來,false 是只匯出手機上有的,null 是取消。
  static Future<bool?> _askCloudOnly(BuildContext context, int n) => showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: SingleChildScrollView(
            child: Text('有 $n 張照片只在雲端。要先下載放進來（需要能連上雲端硬碟），還是只匯出手機上有的？'),
          ),
          actions: [
            TextButton(autofocus: true, onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('只匯出手機上有的')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('下載後放進來')),
          ],
        ),
      );

  static Future<Uri?> _saveZip(File zip, String name) => FilePicker.saveFileFromStream(
        fileName: name,
        data: zip.openRead().map((chunk) => chunk is Uint8List ? chunk : Uint8List.fromList(chunk)),
        mimeType: 'application/zip',
      );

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
    // 不加密的匯出檔:不用登入,但要先看過警告、輸入「匯入」;加密的(和認不出來的)照原本的流程。
    final plain = await services.importer.kindOf(file) == ImportKind.plain;
    if (plain) {
      if (!context.mounted) return;
      transfer.update('等待確認');
      if (!await _approvePlain(context, picked.single.name)) throw const ImportProblem('沒有確認，沒有匯入。');
    } else {
      await services.importer.checkFile(file);
      if (!context.mounted) return;
      if (!await ensureDrive(context, services, '匯入')) {
        throw ImportProblem(services.auth.signedIn ? '沒有取得雲端硬碟的權限，沒有匯入。' : '需要先登入，沒有匯入。');
      }
    }
    final ready = await LongWork.during(
        '匯入',
        (tell) => services.importer.prepare(file, plain ? null : services.interactiveCloud(), plainApproved: plain, progress: (s) {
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
    AppLog.error('import.error', _WithoutNames(e, [...paths, for (final f in picked) f.name]), st);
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

/// 記錄用:例外的說明裡拿掉選到的檔案的路徑與檔名(檔名可能是任何東西,記錄的遮蔽只認得常見的副檔名)。
class _WithoutNames {
  _WithoutNames(this.error, this.names);

  final Object error;
  final List<String> names;

  @override
  String toString() {
    var text = error.toString();
    for (final name in [...names]..sort((a, b) => b.length - a.length)) {
      if (name.isNotEmpty) text = text.replaceAll(name, '[檔名]');
    }
    // 記錄的 type 欄位會是這個類別:原本的類型放在說明前面。
    return '${error.runtimeType}: $text';
  }
}

/// 選到不加密的匯出檔:說明風險,輸入「匯入」才能按確定。
Future<bool> _approvePlain(BuildContext context, String name) async {
  final controller = TextEditingController();
  final ok = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        scrollable: true,
        title: const Text('不加密的匯出檔'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('這是一個不加密的匯出檔，內容可能不是由你本人撰寫，會不會有危害手機的內容，我們並不知道，是否確定要匯入'),
          const SizedBox(height: 8),
          Text('檔案：$name', style: Theme.of(ctx).textTheme.bodySmall),
          const SizedBox(height: 8),
          TextField(
            controller: controller,
            decoration: const InputDecoration(hintText: '請輸入「匯入」'),
            onChanged: (_) => setState(() {}),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            onPressed: controller.text.trim() == '匯入' ? () => Navigator.pop(ctx, true) : null,
            child: const Text('匯入'),
          ),
        ],
      ),
    ),
  );
  return ok == true;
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
