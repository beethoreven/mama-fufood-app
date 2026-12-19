import 'dart:convert';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mama_fufood/core/text.dart';
import 'package:mama_fufood/core/time.dart';
import 'package:mama_fufood/data/database.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/domain/record.dart';
import 'package:mama_fufood/services/sync_engine.dart';

import 'fake_cloud.dart';

/// 一支手機:自己的本機資料庫 + 同一個(假的)雲端硬碟。
class Phone {
  Phone(this.cloud) : store = Store(AppDb(NativeDatabase.memory())) {
    sync = SyncEngine(store: store, cloud: () => cloud, enabled: () async => await store.getSetting(Keys.syncRecords) == '1');
  }

  final FakeCloud cloud;
  final Store store;
  late final SyncEngine sync;
  ConflictChoice answer = ConflictChoice.keepNewer;
  int asked = 0;

  Future<void> enable() async {
    sync.resolver = (conflicts) async {
      asked = conflicts.length;
      return answer;
    };
    await sync.startFresh('account-1');
    await store.setSetting(Keys.syncRecords, '1');
  }

  Future<FeedRecord> add(int babySeq, {int food = 1, String note = '', Day day = const Day(2026, 10, 23)}) async {
    final r = FeedRecord(
      id: newId(),
      babySeq: babySeq,
      timeUtcMs: TimeRules.toUtcMs(day, 9, 0, 480),
      tzOffsetMinutes: 480,
      foodId: food,
      preparedCenti: 3000,
      preparedUnitId: 1,
      eatenCenti: 2550,
      eatenUnitId: 1,
      allergy: Allergy.none,
      reaction: Reaction.like,
      note: note,
      photoIds: const [],
      createdAtMs: 0,
      updatedAtMs: 0,
    );
    await store.saveRecord(r, isNew: true);
    return (await store.record(r.id))!;
  }

  Future<void> edit(String id, String note) async {
    final r = (await store.record(id))!;
    await store.saveRecord(
        FeedRecord(
          id: r.id, babySeq: r.babySeq, timeUtcMs: r.timeUtcMs, tzOffsetMinutes: r.tzOffsetMinutes, foodId: r.foodId,
          preparedCenti: r.preparedCenti, preparedUnitId: r.preparedUnitId, eatenCenti: r.eatenCenti,
          eatenUnitId: r.eatenUnitId, allergy: r.allergy, reaction: r.reaction, note: note, photoIds: r.photoIds,
          createdAtMs: r.createdAtMs, updatedAtMs: r.updatedAtMs,
        ),
        isNew: false);
  }

  Future<List<FeedRecord>> all(int seq) => store.watchAll(seq).first;

  /// 模擬匯入:同樣的紀錄(編號、內容、建立時間都一樣),標成剛修改、還沒同步。
  Future<void> importFrom(Phone other, int fromSeq, int toSeq) async {
    final rows = await (other.store.db.select(other.store.db.records)..where((r) => r.babySeq.equals(fromSeq))).get();
    for (final r in rows) {
      await store.db.into(store.db.records).insert(r.copyWith(
          babySeq: toSeq, updatedAt: TimeRules.now().millisecondsSinceEpoch, dirty: true, cloudUpdatedAt: const Value(null)));
    }
  }

  Future<List<String>> babyList() async => [for (final b in await store.babies()) '${b.seq}:${b.name}'];

  Future<int> dirty() async => (await (store.db.select(store.db.records)..where((r) => r.dirty.equals(true))).get()).length;
}

void main() {
  // 每支假手機各有一個記憶體資料庫,是刻意的。
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  var clock = DateTime.utc(2026, 10, 23, 1);
  setUp(() {
    clock = DateTime.utc(2026, 10, 23, 1);
    TimeRules.now = () => clock = clock.add(const Duration(seconds: 1));
  });

  test('一支手機：上傳、確認後清掉暫存；再同步不重傳', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud);
    await a.enable();
    final baby = await a.store.addBaby('小寶');
    await a.add(baby.seq);
    await a.add(baby.seq, food: 2);
    await a.sync.syncNow(reason: 'test');
    expect(a.sync.state, SyncState.ok);
    expect(await a.dirty(), 0);
    expect(cloud.files.values.where((f) => f.name.startsWith(CloudNames.recordPrefix)).length, 2);
    final writes = cloud.files.length;
    await a.sync.syncNow(reason: 'again');
    expect(cloud.files.length, writes);
  });

  test('第二支手機：第一次同步把雲端的寶寶與紀錄拉下來', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud);
    await a.enable();
    final baby = await a.store.addBaby('小寶');
    await a.add(baby.seq, note: '第一口');
    await a.sync.syncNow(reason: 'test');

    final b = Phone(cloud);
    await b.enable();
    final seen = <(int, int)?>[];
    b.sync.arriving.addListener(() => seen.add(b.sync.arriving.value));
    await b.sync.syncNow(reason: 'test');
    expect(seen, [(1, 1), null], reason: '取回的進度');
    final babies = await b.store.babies();
    expect(babies.map((x) => x.name), ['小寶']);
    final records = await b.all(babies.first.seq);
    expect(records.single.note, '第一口');
    expect(records.single.eatenCenti, 2550);
    expect(b.asked, 0);
  });

  group('同步的時候剛好又有人改', () {
    late FakeCloud cloud;
    late Phone a, b;
    late String id;

    setUp(() async {
      cloud = FakeCloud();
      a = Phone(cloud);
      b = Phone(cloud);
      await a.enable();
      final baby = await a.store.addBaby('小寶');
      id = (await a.add(baby.seq, note: '原本')).id;
      await a.sync.syncNow(reason: 'test');
      await b.enable();
      await b.sync.syncNow(reason: 'test');
    });

    Future<String> note(Phone p) async => (await p.store.record(id))!.note;
    Future<RecordRow> row(Phone p) async =>
        (p.store.db.select(p.store.db.records)..where((r) => r.id.equals(id))).getSingle();
    FakeEntry used() => cloud.files.values.singleWhere((e) => e.name == CloudNames.record(id));

    test('同時間的兩份、留下的是刪除標記：沒有這一筆的手機不刪活的那份，有活的那份的手機會發現已經刪掉', () async {
      final e = used();
      cloud.files['tomb'] = FakeEntry(e.name, utf8.encode('{"deleted":true}'), {...e.props, 'd': '1'}, appData: true)
        ..createdAt = e.createdAt.add(const Duration(seconds: 1));
      // 第三支手機:手機上沒有這一筆。
      final c = Phone(cloud);
      await c.enable();
      await c.sync.syncNow(reason: 'test');
      expect(c.sync.state, SyncState.ok);
      // b 有活的那份,記的雲端時間跟刪除標記一樣。
      await b.sync.syncNow(reason: 'test');
      expect((await row(b)).deleted, isTrue, reason: 'b 發現這一筆已經刪掉');
      await a.sync.syncNow(reason: 'test');
      expect((await row(a)).deleted, isTrue);
      expect(cloud.files.values.where((x) => x.name == CloudNames.record(id)).map((x) => x.props['d']), ['1']);
    });

    test('有其他份、留下的那一份讀不懂（不是同時間）：這筆跳過，同步照常，其他份這一輪不刪', () async {
      final e = used();
      cloud.files['broken'] = FakeEntry(e.name, utf8.encode('{"broken"'), {...e.props, 'u': '${int.parse(e.props['u']!) + 10}'},
          appData: true);
      await b.sync.syncNow(reason: 'test');
      expect(b.sync.state, SyncState.ok);
      expect(await note(b), '原本', reason: '手機上的不動');
      expect(cloud.files.values.where((x) => x.name == CloudNames.record(id)), hasLength(2));
    });

    test('第一次同步（重新打開同步）遇到同時間的兩份：比內容、不一樣就問，之後用新的時間再傳', () async {
      final e = used();
      final u = int.parse(e.props['u']!);
      cloud.files['other'] = FakeEntry(e.name, utf8.encode(utf8.decode(e.bytes).replaceAll('原本', '另一支的')), Map.of(e.props),
          appData: true)
        ..createdAt = e.createdAt.add(const Duration(seconds: 1));
      await b.store.setSetting(Keys.syncRecords, '0');
      await b.enable(); // startFresh:第一次同步,手機上的紀錄不是 dirty
      expect((await row(b)).dirty, isFalse);
      await b.sync.syncNow(reason: 'test');
      expect(b.asked, 1, reason: '手機上的(原本)和留下的(另一支的)不一樣');
      expect(int.parse(used().props['u']!), greaterThan(u), reason: '用新的時間再傳,其他手機才會發現');
      await a.sync.syncNow(reason: 'test');
      expect(await note(a), await note(b));
    });


    test('下載新版本的時候，使用者存了修改：不會被蓋掉，當成衝突問', () async {
      await a.edit(id, 'A 改的');
      await a.sync.syncNow(reason: 'test');
      cloud.beforeRead = (name) async {
        if (name != CloudNames.record(id)) return;
        cloud.beforeRead = null;
        await b.edit(id, 'B 剛存的');
      };
      await b.sync.syncNow(reason: 'test');
      expect(b.asked, 1);
      expect(await note(b), 'B 剛存的');
      expect(await b.dirty(), 0);
      await a.sync.syncNow(reason: 'test');
      expect(await note(a), 'B 剛存的');
    });

    test('上傳之前，另一支手機剛傳了它的修改：不會直接蓋掉，當成衝突問', () async {
      await b.edit(id, 'B 改的');
      cloud.beforeMetadata = (name) async {
        if (name != CloudNames.record(id)) return;
        cloud.beforeMetadata = null;
        // A 的紀錄傳上去了,版本號還沒更新。
        final e = cloud.files.values.singleWhere((e) => e.name == name);
        e.bytes = utf8.encode(utf8.decode(e.bytes).replaceAll('原本', 'A 剛傳的'));
        e.props['u'] = '${int.parse(e.props['u']!) + 1}';
      };
      await b.sync.syncNow(reason: 'test');
      expect(b.asked, 1);
      expect(await b.dirty(), 0);
    });

    test('上傳之後，另一支手機的寫入比這次晚到：不算傳成功，當成衝突問，不會在下次同步被悄悄蓋掉', () async {
      await b.edit(id, 'B 改的');
      cloud.afterUpdate = (name) async {
        if (name != CloudNames.record(id)) return;
        cloud.afterUpdate = null;
        // A 的寫入比 B 的晚到:雲端留下的是 A 的版本。
        final e = cloud.files.values.singleWhere((e) => e.name == name);
        e.bytes = utf8.encode(utf8.decode(e.bytes).replaceAll('B 改的', 'A 晚到的'));
        e.props['u'] = '${int.parse(e.props['u']!) + 1}';
      };
      await b.sync.syncNow(reason: 'test');
      expect(b.asked, 1, reason: 'B 的修改沒有當成已經傳上去');
    });

    test('雲端一直在變：連續幾輪都沒做完就停下來交給重試，不算同步成功', () async {
      await b.edit(id, 'B 改的');
      b.answer = ConflictChoice.localWins;
      // 每次問都像剛被別支手機改過。
      cloud.beforeMetadata = (name) async {
        if (name != CloudNames.record(id)) return;
        final e = cloud.files.values.singleWhere((e) => e.name == name);
        e.props['u'] = '${int.parse(e.props['u']!) + 1}';
      };
      await b.sync.syncNow(reason: 'test');
      expect(b.sync.state, SyncState.failed);
      expect(await b.store.getSetting(SyncKeys.lastError), 'changed_meanwhile');
      expect(await b.store.getSetting(SyncKeys.lastOk), isNotNull, reason: '是設定時那一次的,不是這一次');
      expect(await b.dirty(), 1, reason: '還沒傳上去的修改留著');
    });

    test('同一筆紀錄在雲端有兩個檔案（兩支手機同時新增）：內容一樣的刪掉多的', () async {
      final e = cloud.files.values.singleWhere((e) => e.name == CloudNames.record(id));
      cloud.files['double'] = FakeEntry(e.name, List.of(e.bytes), Map.of(e.props), appData: true);
      await b.sync.syncNow(reason: 'test');
      expect(cloud.files.values.where((e) => e.name == CloudNames.record(id)), hasLength(1));
      expect(b.asked, 0);
      expect(await note(b), '原本');
    });

    List<FakeEntry> copies() => [for (final e in cloud.files.values) if (e.name == CloudNames.record(id)) e];

    /// 另一支手機同時新增了同一筆紀錄:雲端多一個同名的檔案,內容是 [text],修改時間比原本的多 [later]。
    void addDouble(String text, {required int later}) {
      final e = cloud.files.values.singleWhere((e) => e.name == CloudNames.record(id));
      cloud.files['double'] = FakeEntry(e.name, utf8.encode(utf8.decode(e.bytes).replaceAll(RegExp('"note":"[^"]*"'), '"note":"$text"')),
          {...e.props, 'u': '${int.parse(e.props['u']!) + later}'},
          appData: true)
        ..createdAt = e.createdAt.add(const Duration(seconds: 1));
    }

    test('同一筆紀錄的兩個檔案內容不一樣：較晚存的贏，任何一支手機看到就刪掉另一份，不問使用者', () async {
      await b.edit(id, 'B 改的');
      await b.sync.syncNow(reason: 'test');
      addDouble('另一支的', later: 10);

      // 從來沒有 B 那一份的手機:用較晚存的那一份,B 那一份這一輪就刪掉。
      final c = Phone(cloud);
      await c.enable();
      await c.sync.syncNow(reason: 'test');
      expect(await note(c), '另一支的');
      expect(copies(), hasLength(1));
      expect(c.asked, 0);

      // B 手機上的是輸的那一份:換成贏的,不問。
      await b.sync.syncNow(reason: 'test');
      expect(b.asked, 0);
      expect(await note(b), '另一支的');
      expect(await b.dirty(), 0);
    });

    test('持有輸的那一份的手機不再上線：另一支手機也會收尾，雲端只留一份', () async {
      // 不再上線的手機寫的那一份比較舊:輸。A 手上的是贏的那一份。
      addDouble('不再上線的', later: -10);
      await a.sync.syncNow(reason: 'test');
      expect(a.sync.state, SyncState.ok);
      expect(copies(), hasLength(1));
      expect(utf8.decode(copies().single.bytes), contains('原本'));
      expect(await note(a), '原本');
      expect(a.asked, 0);

      // 反過來,不再上線的手機那一份比較新:A 換成它的,舊的刪掉。
      addDouble('不再上線、比較新的', later: 10);
      await a.sync.syncNow(reason: 'test');
      expect(copies(), hasLength(1));
      expect(await note(a), '不再上線、比較新的');
      expect(a.asked, 0);
    });

    test('輸的那一份是 B 手機上的、雲端的版本號也還是 B 記的：A 收尾之後，B 下次同步也換成贏的那一份', () async {
      // 另一支手機同時新增了同一筆、比較新,版本號沒有變(B 記的還是目前的版本號)。
      addDouble('另一支的', later: 10);
      await a.sync.syncNow(reason: 'test');
      expect(copies(), hasLength(1));
      await b.sync.syncNow(reason: 'test');
      expect(await note(b), '另一支的', reason: 'A 刪掉輸的那一份時寫了新的版本號,B 才會逐筆比對');
      expect(b.asked, 0);
    });

    test('同一筆的兩個檔案修改時間一樣、內容不一樣：每支手機都用排在前面的那一份，手機上的是另一份也換掉，不問', () async {
      addDouble('同時存的', later: 0);
      await b.sync.syncNow(reason: 'test');
      expect(b.asked, 0);
      expect(await note(b), '同時存的');
      expect(copies(), hasLength(1));
      await a.sync.syncNow(reason: 'test');
      expect(await note(a), '同時存的');
      expect(a.asked, 0);
    });

    test('手機上有沒上傳的修改、雲端多一份比較舊的：照常傳到較晚存的那一份，舊的刪掉，不問', () async {
      await b.edit(id, 'B 剛改的');
      addDouble('另一支的', later: -10);
      // B 手上記的雲端版本是原本那一份(現在贏的):照常上傳,蓋掉贏的那一份;輸的刪掉。
      await b.sync.syncNow(reason: 'test');
      expect(b.asked, 0);
      expect(copies(), hasLength(1));
      expect(utf8.decode(copies().single.bytes), contains('B 剛改的'));
    });

    test('刪多的檔案時雲端說已經不在（not_found）：當成刪掉了，同步照常成功', () async {
      final e = cloud.files.values.singleWhere((e) => e.name == CloudNames.record(id));
      cloud.files['double'] = FakeEntry(e.name, List.of(e.bytes), Map.of(e.props), appData: true);
      cloud.deleteFails = 'not_found';
      await b.sync.syncNow(reason: 'test');
      expect(b.sync.state, SyncState.ok);
    });

    test('多的檔案在讀過之後又被寫過（只認得一份的舊版 App 剛好寫進它）：這一輪不刪，下一輪當成不一樣的處理', () async {
      final e = cloud.files.values.singleWhere((e) => e.name == CloudNames.record(id));
      cloud.files['double'] = FakeEntry(e.name, List.of(e.bytes), Map.of(e.props), appData: true)
        ..createdAt = e.createdAt.subtract(const Duration(seconds: 1));
      cloud.beforeMetadata = (name) async {
        if (name != CloudNames.record(id)) return;
        cloud.beforeMetadata = null;
        final old = cloud.files['double']!;
        old.bytes = utf8.encode(utf8.decode(old.bytes).replaceAll('原本', '舊版寫的'));
        old.props['u'] = '${int.parse(old.props['u']!) - 1}';
      };
      await b.sync.syncNow(reason: 'test');
      expect(b.sync.state, SyncState.ok);
      expect(cloud.files.containsKey('double'), isTrue, reason: '沒人看過的新內容不能刪');
    });

    test('同一筆有兩個檔案、排在前面的那一份讀不懂：手機上的不動，同步照常', () async {
      final e = cloud.files.values.singleWhere((e) => e.name == CloudNames.record(id));
      cloud.files['double'] = FakeEntry(e.name, utf8.encode('{"broken"'), Map.of(e.props), appData: true)
        ..createdAt = e.createdAt.add(const Duration(seconds: 1));
      await b.sync.syncNow(reason: 'test');
      expect(b.sync.state, SyncState.ok);
      expect(await note(b), '原本');
      expect(b.asked, 0);
    });

    test('同一筆有兩個檔案時，打開修改前比對雲端用的是排在前面（最新）的那一份', () async {
      final e = cloud.files.values.singleWhere((e) => e.name == CloudNames.record(id));
      cloud.files['double'] = FakeEntry(e.name, utf8.encode(utf8.decode(e.bytes).replaceAll('原本', '比較新的')),
          {...e.props, 'u': '${int.parse(e.props['u']!) + 10}'},
          appData: true)
        ..createdAt = e.createdAt.add(const Duration(seconds: 1));
      expect(await b.sync.refreshBeforeEdit(id), isTrue);
      expect(await note(b), '比較新的');
    });

    test('上傳確認成功之後，清掉多的版本檔失敗（斷線）：只記下來，不算同步失敗', () async {
      final m = cloud.files.values.singleWhere((e) => e.name == CloudNames.manifest);
      cloud.files['manifest2'] = FakeEntry(m.name, List.of(m.bytes), {'v': '1'}, appData: true);
      await b.edit(id, 'B 改的');
      cloud.deleteFails = 'network';
      await b.sync.syncNow(reason: 'test');
      expect(b.sync.state, SyncState.ok);
      expect(await b.dirty(), 0);
      cloud.deleteFails = null;
      await b.sync.syncNow(reason: 'test');
      expect(cloud.files.values.where((e) => e.name == CloudNames.manifest), hasLength(1), reason: '下一輪再刪');
    });

    test('修改畫面開著的時候，另一支手機的新版本同步進來：存檔後當成衝突問，不會直接蓋掉', () async {
      final opened = (await b.store.record(id))!;
      await a.edit(id, 'A 改的');
      await a.sync.syncNow(reason: 'test');
      await b.sync.syncNow(reason: 'test');
      expect(await note(b), 'A 改的');

      await b.store.saveRecord(
          FeedRecord(
            id: id, babySeq: opened.babySeq, timeUtcMs: opened.timeUtcMs, tzOffsetMinutes: opened.tzOffsetMinutes,
            foodId: opened.foodId, preparedCenti: opened.preparedCenti, preparedUnitId: opened.preparedUnitId,
            eatenCenti: opened.eatenCenti, eatenUnitId: opened.eatenUnitId, allergy: opened.allergy,
            reaction: opened.reaction, note: 'B 從舊的改的', photoIds: opened.photoIds,
            createdAtMs: opened.createdAtMs, updatedAtMs: 0,
          ),
          isNew: false,
          basedOn: opened);
      await b.sync.syncNow(reason: 'test');
      expect(b.asked, 1);
      expect(await note(b), 'B 從舊的改的');
      expect(await b.dirty(), 0);
      await b.sync.syncNow(reason: 'test');
      expect(b.asked, 1, reason: '選過就不再問');
    });

    test('打開修改前比對雲端等太久：之後才下載到的不會在底下換掉內容', () async {
      await a.edit(id, 'A 改的');
      await a.sync.syncNow(reason: 'test');
      cloud.beforeRead = (_) => Future<void>.delayed(const Duration(milliseconds: 8300));
      expect(await b.sync.refreshBeforeEdit(id), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(await note(b), '原本');
    });
  });

  test('兩支手機同時建立寶寶清單（雲端有兩份）：兩份的寶寶都併進來，合成一份', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud);
    await a.enable();
    await a.store.addBaby('小寶');
    await a.sync.syncNow(reason: 'test');
    final first = cloud.files.values.singleWhere((e) => e.name == CloudNames.babies);
    final t = DateTime.utc(2026, 10, 23).millisecondsSinceEpoch;
    cloud.files['double'] = FakeEntry(
        CloudNames.babies,
        utf8.encode(jsonEncode({
          'babies': [
            {'seq': 2, 'name': '二寶', 'created_at': t, 'updated_at': t, 'deleted': false},
          ],
        })),
        {},
        appData: true)
      ..createdAt = first.createdAt.add(const Duration(seconds: 1));

    await a.sync.syncNow(reason: 'test');
    expect(await a.babyList(), ['1:小寶', '2:二寶']);
    expect(cloud.files.values.where((e) => e.name == CloudNames.babies), hasLength(1));
    final b = Phone(cloud);
    await b.enable();
    await b.sync.syncNow(reason: 'test');
    expect(await b.babyList(), ['1:小寶', '2:二寶']);
  });

  test('多的寶寶清單在合併之後又被寫進新的寶寶（舊版 App 只認得一份）：這一輪不刪，下一輪併進來再刪', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud);
    await a.enable();
    await a.store.addBaby('小寶');
    await a.sync.syncNow(reason: 'test');
    final first = cloud.files.values.singleWhere((e) => e.name == CloudNames.babies);
    final t = DateTime.utc(2026, 10, 23).millisecondsSinceEpoch;
    Map<String, Object?> baby(int seq, String name) =>
        {'seq': seq, 'name': name, 'created_at': t, 'updated_at': t, 'deleted': false};
    cloud.files['double'] = FakeEntry(
        CloudNames.babies,
        utf8.encode(jsonEncode({
          'babies': [baby(2, '二寶')],
        })),
        {},
        appData: true)
      ..createdAt = first.createdAt.add(const Duration(seconds: 1));
    cloud.beforeMetadata = (name) async {
      if (name != CloudNames.babies) return;
      cloud.beforeMetadata = null;
      cloud.files['double']!.bytes = utf8.encode(jsonEncode({
        'babies': [baby(2, '二寶'), baby(3, '三寶')],
      }));
    };
    await a.sync.syncNow(reason: 'test');
    expect(cloud.files.containsKey('double'), isTrue);
    await a.sync.syncNow(reason: 'test');
    expect(await a.babyList(), ['1:小寶', '2:二寶', '3:三寶']);
    expect(cloud.files.values.where((e) => e.name == CloudNames.babies), hasLength(1));
  });

  test('兩份寶寶清單對同一個寶寶不一樣（一份刪了、一份沒刪）：較晚存的贏，不管是哪一份先建立的', () async {
    for (final deletedInFirst in [true, false]) {
      final cloud = FakeCloud();
      final a = Phone(cloud);
      await a.enable();
      await a.store.addBaby('大寶');
      await a.sync.syncNow(reason: 'test');
      final first = cloud.files.values.singleWhere((e) => e.name == CloudNames.babies);
      final t = DateTime.utc(2026, 10, 23).millisecondsSinceEpoch;
      Map<String, Object?> small({required bool deleted, required int at}) =>
          {'seq': 2, 'name': '小寶', 'created_at': t, 'updated_at': at, 'deleted': deleted};
      // 先建立的那一份和後建立的那一份各有一個版本的「小寶」;刪除的那一個比較晚存。
      first.bytes = utf8.encode(jsonEncode({
        'babies': [
          ...((jsonDecode(utf8.decode(first.bytes)) as Map)['babies'] as List),
          small(deleted: deletedInFirst, at: deletedInFirst ? t + 1000 : t),
        ],
      }));
      cloud.files['double'] = FakeEntry(
          CloudNames.babies,
          utf8.encode(jsonEncode({
            'babies': [small(deleted: !deletedInFirst, at: deletedInFirst ? t : t + 1000)],
          })),
          {},
          appData: true)
        ..createdAt = first.createdAt.add(const Duration(seconds: 1));

      final b = Phone(cloud);
      await b.enable();
      await b.sync.syncNow(reason: 'test');
      expect(await b.babyList(), ['1:大寶'], reason: '刪掉「小寶」的那一份比較晚存(先建立的那份刪了:$deletedInFirst)');
      expect(cloud.files.values.where((e) => e.name == CloudNames.babies), hasLength(1));
      final c = Phone(cloud);
      await c.enable();
      await c.sync.syncNow(reason: 'test');
      expect(await c.babyList(), ['1:大寶']);
    }
  });

  test('登入的不是同步的帳號（換帳號後、關掉開關之前的空檔）：不同步', () async {
    final cloud = FakeCloud();
    final store = Store(AppDb(NativeDatabase.memory()));
    addTearDown(store.db.close);
    var who = 'account-1';
    final sync = SyncEngine(
        store: store,
        cloud: () => cloud,
        enabled: () async => await store.getSetting(Keys.syncRecords) == '1',
        signedInAs: () => who);
    addTearDown(sync.dispose);
    await sync.startFresh('account-1');
    await store.setSetting(Keys.syncRecords, '1');
    await store.addBaby('小寶');
    who = 'account-2';
    await sync.syncNow(reason: 'test');
    expect(cloud.files, isEmpty, reason: '不能傳到另一個帳號的雲端硬碟');
    expect(sync.state, SyncState.off);
    who = 'account-1';
    await sync.syncNow(reason: 'test');
    expect(sync.state, SyncState.ok);
  });

  test('換到 B 帳號同步、再換回 A：A 的雲端不會悄悄蓋掉這段時間的修改；不一樣的都要問過使用者', () async {
    final clouds = {'A': FakeCloud(), 'B': FakeCloud()};
    var account = 'A';
    final phone = Phone(clouds['A']!);
    final sync = SyncEngine(
        store: phone.store,
        cloud: () => clouds[account],
        enabled: () async => await phone.store.getSetting(Keys.syncRecords) == '1');
    var asked = <SyncConflict>[];
    sync.resolver = (conflicts) async {
      asked = conflicts;
      return ConflictChoice.keepNewer;
    };
    addTearDown(sync.dispose);
    // 打開同步(換帳號時 App 會先關掉,使用者再自己打開:一律走第一次同步)。
    Future<void> use(String who) async {
      account = who;
      await phone.store.setSetting(Keys.syncRecords, '0');
      await sync.startFresh(who);
      await phone.store.setSetting(Keys.syncRecords, '1');
      await sync.syncNow(reason: 'test');
      expect(sync.state, SyncState.ok);
    }

    final baby = await phone.store.addBaby('小寶');
    final kept = await phone.add(baby.seq, note: '留著');
    final gone = await phone.add(baby.seq, note: '要刪的', food: 2);
    final edited = await phone.add(baby.seq, note: '會改的', food: 3);
    await use('A');

    await use('B');
    await phone.store.deleteRecord(gone.id);
    await phone.edit(edited.id, '改過了');
    await sync.syncNow(reason: 'test');

    asked = [];
    await use('A');
    expect({for (final c in asked) c.local.id}, {gone.id, edited.id},
        reason: '只有這段時間改過的才問;沒改過的不問');
    final notes = [for (final r in await phone.all(baby.seq)) r.note]..sort();
    expect(notes, ['改過了', '留著'], reason: '選「每筆保留較新的」:刪掉的沒有回來,修改留著');
    expect((await phone.store.record(kept.id))!.note, '留著');
    Map<String, String> propsOf(String id) => clouds['A']!.files.values.singleWhere((f) => f.name == CloudNames.record(id)).props;
    expect(propsOf(gone.id)['d'], '1', reason: 'A 的雲端也收到刪除');
  });

  test('沒有衝突的修改自動合併；同一筆兩邊都改 → 交給使用者選（每筆保留較新的）', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud), b = Phone(cloud);
    await a.enable();
    final baby = await a.store.addBaby('小寶');
    final r1 = await a.add(baby.seq);
    final r2 = await a.add(baby.seq, food: 2);
    await a.sync.syncNow(reason: 'test');
    await b.enable();
    await b.sync.syncNow(reason: 'test');

    await a.edit(r1.id, 'A 改了第一筆');
    await b.edit(r2.id, 'B 改了第二筆');
    await a.sync.syncNow(reason: 'test');
    await b.sync.syncNow(reason: 'test');
    await a.sync.syncNow(reason: 'test');
    for (final p in [a, b]) {
      final notes = {for (final r in await p.all(baby.seq)) r.id: r.note};
      expect(notes[r1.id], 'A 改了第一筆');
      expect(notes[r2.id], 'B 改了第二筆');
    }
    expect(a.asked + b.asked, 0, reason: '改的是不同筆，沒有衝突');

    await a.edit(r1.id, 'A 先改');
    await b.edit(r1.id, 'B 後改');
    await a.sync.syncNow(reason: 'test');
    await b.sync.syncNow(reason: 'test');
    expect(b.asked, 1);
    expect((await b.all(baby.seq)).firstWhere((r) => r.id == r1.id).note, 'B 後改', reason: 'B 的比較新');
    await a.sync.syncNow(reason: 'test');
    expect((await a.all(baby.seq)).firstWhere((r) => r.id == r1.id).note, 'B 後改');
  });

  test('衝突時選「以雲端覆蓋本機」', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud), b = Phone(cloud);
    await a.enable();
    final baby = await a.store.addBaby('小寶');
    final r = await a.add(baby.seq);
    await a.sync.syncNow(reason: 'test');
    await b.enable();
    await b.sync.syncNow(reason: 'test');
    await a.edit(r.id, '雲端的');
    await a.sync.syncNow(reason: 'test');
    await b.edit(r.id, '手機的（比較新）');
    b.answer = ConflictChoice.cloudWins;
    await b.sync.syncNow(reason: 'test');
    expect((await b.all(baby.seq)).single.note, '雲端的');
  });

  test('刪除用標記，同步後不會「復活」', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud), b = Phone(cloud);
    await a.enable();
    final baby = await a.store.addBaby('小寶');
    final r = await a.add(baby.seq);
    await a.sync.syncNow(reason: 'test');
    await b.enable();
    await b.sync.syncNow(reason: 'test');
    await a.store.deleteRecord(r.id);
    await a.sync.syncNow(reason: 'test');
    await b.sync.syncNow(reason: 'test');
    expect(await b.all(baby.seq), isEmpty);
    await b.sync.syncNow(reason: 'test');
    await a.sync.syncNow(reason: 'test');
    expect(await a.all(baby.seq), isEmpty);
  });

  test('斷網時同步失敗，手機上的資料一筆都不少，恢復後補上傳', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud);
    await a.enable();
    final baby = await a.store.addBaby('小寶');
    await a.add(baby.seq);
    cloud.offline = true;
    await a.sync.syncNow(reason: 'test');
    expect(a.sync.state, SyncState.failed);
    expect((await a.all(baby.seq)).length, 1);
    expect(await a.dirty(), 1);
    cloud.offline = false;
    await a.sync.syncNow(reason: 'test');
    expect(a.sync.state, SyncState.ok);
    expect(await a.dirty(), 0);
  });

  test('雲端的檔案不見了（例如刪了 App 的隱藏資料）：不刪手機上的，重新傳上去', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud);
    await a.enable();
    final baby = await a.store.addBaby('小寶');
    await a.add(baby.seq);
    await a.sync.syncNow(reason: 'test');
    cloud.files.clear();
    await a.sync.syncNow(reason: 'test');
    expect((await a.all(baby.seq)).length, 1);
    expect(cloud.files.values.where((f) => f.name.startsWith(CloudNames.recordPrefix)).length, 1);
  });

  test('兩支手機離線時各自新增寶寶撞號：後到的自動改用下一個沒用過的序號', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud), b = Phone(cloud);
    await a.enable();
    await b.enable();
    final ba = await a.store.addBaby('大寶');
    clock = clock.add(const Duration(minutes: 1));
    final bb = await b.store.addBaby('二寶');
    expect(ba.seq, bb.seq, reason: '兩邊都是序號 1');
    await b.add(bb.seq, note: '二寶的紀錄');
    await a.sync.syncNow(reason: 'test');
    await b.sync.syncNow(reason: 'test');
    final babiesB = await b.store.babies();
    expect(babiesB.map((x) => '${x.seq}:${x.name}'), ['1:大寶', '2:二寶']);
    expect((await b.all(2)).single.note, '二寶的紀錄');
    await a.sync.syncNow(reason: 'test');
    expect((await a.store.babies()).map((x) => '${x.seq}:${x.name}'), ['1:大寶', '2:二寶']);
    expect((await a.all(2)).single.note, '二寶的紀錄');
  });

  test('多筆衝突選「關閉雲端同步記錄」：關掉開關，手機上的資料不動', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud), b = Phone(cloud);
    await a.enable();
    final baby = await a.store.addBaby('小寶');
    final r1 = await a.add(baby.seq);
    final r2 = await a.add(baby.seq, food: 2);
    await a.sync.syncNow(reason: 'test');
    await b.enable();
    await b.sync.syncNow(reason: 'test');
    await a.edit(r1.id, 'a1');
    await a.edit(r2.id, 'a2');
    await a.sync.syncNow(reason: 'test');
    await b.edit(r1.id, 'b1');
    await b.edit(r2.id, 'b2');
    b.answer = ConflictChoice.stopSync;
    await b.sync.syncNow(reason: 'test');
    expect(b.asked, 2);
    expect(await b.store.getSetting(Keys.syncRecords), '0');
    expect({for (final r in await b.all(baby.seq)) r.note}, {'b1', 'b2'});
  });

  test('重裝後先新增同名寶寶、匯入、再打開同步：認成同一個寶寶，不出現「(2)」，也不算衝突', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud);
    await a.enable();
    final baby = await a.store.addBaby('小明');
    await a.add(baby.seq, note: '第一口');
    await a.add(baby.seq, food: 2, day: const Day(2026, 10, 24));
    await a.sync.syncNow(reason: 'test');

    clock = clock.add(const Duration(days: 1));
    final b = Phone(cloud);
    final mine = await b.store.addBaby('小明');
    await b.importFrom(a, baby.seq, mine.seq);
    await b.enable();
    await b.sync.syncNow(reason: 'test');
    expect(b.sync.state, SyncState.ok);
    expect(await b.babyList(), ['1:小明']);
    expect((await b.all(1)).map((r) => r.note), containsAll(['第一口']));
    expect((await b.all(1)).length, 2);
    expect(b.asked, 0, reason: '內容一樣，只是修改時間不同，不算衝突');
    expect(await b.dirty(), 0);
  });

  test('名字對上、序號不同：手機上的改用雲端的序號；占著那個序號的寶寶換到新序號', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud);
    await a.enable();
    final baby = await a.store.addBaby('小明');
    await a.add(baby.seq, note: '小明的');
    await a.sync.syncNow(reason: 'test');

    final b = Phone(cloud);
    final big = await b.store.addBaby('大寶');
    await b.add(big.seq, note: '大寶的');
    final ming = await b.store.addBaby('小明');
    await b.importFrom(a, baby.seq, ming.seq);
    await b.enable();
    await b.sync.syncNow(reason: 'test');
    expect(await b.babyList(), ['1:小明', '3:大寶']);
    expect((await b.all(1)).single.note, '小明的');
    expect((await b.all(3)).single.note, '大寶的');
    expect(b.asked, 0);

    await a.sync.syncNow(reason: 'test');
    expect(await a.babyList(), ['1:小明', '3:大寶']);
    expect((await a.all(3)).single.note, '大寶的');
  });

  test('同一筆紀錄內容真的不同才是衝突', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud);
    await a.enable();
    final baby = await a.store.addBaby('小明');
    final r = await a.add(baby.seq, note: '雲端的');
    await a.sync.syncNow(reason: 'test');

    final b = Phone(cloud);
    final mine = await b.store.addBaby('小明');
    await b.importFrom(a, baby.seq, mine.seq);
    await b.edit(r.id, '手機上改過');
    await b.enable();
    await b.sync.syncNow(reason: 'test');
    expect(b.asked, 1);
  });

  test('預期外的狀況（雲端有兩個同名的寶寶）：不自動改名，交給畫面說明、不重試', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud), b = Phone(cloud);
    await a.enable();
    await a.store.addBaby('小明');
    await a.sync.syncNow(reason: 'test');
    // 舊版 App 留下的狀況:手動把雲端清單改成兩個同名的寶寶。
    final file = cloud.files.values.firstWhere((f) => f.name == CloudNames.babies);
    final now = TimeRules.now().millisecondsSinceEpoch;
    file.bytes = utf8.encode('{"babies":[{"seq":1,"name":"小明","created_at":1,"updated_at":$now,"deleted":false},'
            '{"seq":2,"name":"小明","created_at":2,"updated_at":$now,"deleted":false}]}');
    MergeProblem? reported;
    b.sync.onMergeProblem = (p) async => reported = p;
    await b.enable();
    await b.sync.syncNow(reason: 'test');
    expect(b.sync.state, SyncState.failed);
    expect(reported?.code, 'cloud_duplicate_names');
    expect(await b.babyList(), isEmpty);
  });

  test('有開同步時改名：另外建立新名字的寶寶並複製紀錄，原本的寶寶與紀錄都不動，另一支手機兩個都有', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud), b = Phone(cloud);
    await a.enable();
    final ming = await a.store.addBaby('小明');
    final r = await a.add(ming.seq, note: '原本的');
    await a.sync.syncNow(reason: 'test');
    await b.enable();
    await b.sync.syncNow(reason: 'test');

    final (copy, photos) = await a.store.copyBaby(ming.seq, '明明');
    expect(photos, isEmpty);
    await a.sync.syncNow(reason: 'test');
    await b.sync.syncNow(reason: 'test');
    for (final p in [a, b]) {
      expect(await p.babyList(), ['1:小明', '2:明明']);
      expect((await p.all(1)).single.id, r.id);
      final copied = (await p.all(copy.seq)).single;
      expect(copied.note, '原本的');
      expect(copied.id, isNot(r.id));
    }
    expect(a.asked + b.asked, 0);
  });

  test('編輯時紀錄已經在另一支手機刪除：儲存後會存回來，兩支手機都看得到，不會悄悄消失', () async {
    final cloud = FakeCloud();
    final a = Phone(cloud), b = Phone(cloud);
    await a.enable();
    final baby = await a.store.addBaby('小寶');
    final r = await a.add(baby.seq, note: '原本的');
    await a.sync.syncNow(reason: 'test');
    await b.enable();
    await b.sync.syncNow(reason: 'test');

    await b.store.deleteRecord(r.id);
    await b.sync.syncNow(reason: 'test');
    await a.sync.syncNow(reason: 'test');
    expect(await a.all(baby.seq), isEmpty);

    expect(await a.store.saveRecord(r, isNew: false), isTrue);
    await a.sync.syncNow(reason: 'test');
    await b.sync.syncNow(reason: 'test');
    expect((await a.all(baby.seq)).single.note, '原本的');
    expect((await b.all(baby.seq)).single.note, '原本的');
  });

  test('編輯時整個寶寶已經在另一支手機刪除：說明沒有儲存，不會假裝成功', () async {
    final a = Phone(FakeCloud());
    final baby = await a.store.addBaby('小寶');
    final r = await a.add(baby.seq);
    await a.store.deleteBabyLocal(baby.seq);
    await expectLater(a.store.saveRecord(r, isNew: false), throwsA(isA<InputProblem>()));
  });
}
