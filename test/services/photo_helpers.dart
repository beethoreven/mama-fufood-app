import 'package:mama_fufood/core/text.dart';
import 'package:mama_fufood/core/time.dart';
import 'package:mama_fufood/data/store.dart';
import 'package:mama_fufood/domain/record.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// App 的資料夾改到測試用的暫存資料夾。
class TempPaths extends PathProviderPlatform with MockPlatformInterfaceMixin {
  TempPaths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';

  @override
  Future<String?> getTemporaryPath() async => '$root/tmp';
}

FeedRecord recordWith({String? id, int babySeq = 1, String note = '', List<String> photoIds = const []}) => FeedRecord(
      id: id ?? newId(),
      babySeq: babySeq,
      timeUtcMs: TimeRules.toUtcMs(const Day(2026, 10, 23), 9, 0, 480),
      tzOffsetMinutes: 480,
      foodId: 1,
      preparedCenti: 3000,
      preparedUnitId: 1,
      eatenCenti: 2550,
      eatenUnitId: 1,
      allergy: null,
      reaction: null,
      note: note,
      photoIds: photoIds,
      createdAtMs: 0,
      updatedAtMs: 0,
    );

Future<FeedRecord> addRecord(Store store, {String? id, int babySeq = 1, String note = '', List<String> photoIds = const []}) async {
  final r = recordWith(id: id, babySeq: babySeq, note: note, photoIds: photoIds);
  await store.saveRecord(r, isNew: true);
  return r;
}
