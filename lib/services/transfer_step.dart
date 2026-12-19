import 'package:flutter/foundation.dart';

/// 匯出或匯入正在做什麼(沒有在做是 null),給畫面顯示。
///
/// 放在服務,不放在頁面:離開匯入/匯出頁之後工作照樣做完,再打開這一頁要看得到它還在做,
/// 也不能在它做完之前又開始另一次(兩次會用同一個暫存資料夾、同時改同一批紀錄)。
class TransferStep {
  final ValueNotifier<String?> step = ValueNotifier(null);

  /// 正在做的是匯出(畫面多一句「照片多會比較久」的說明)。
  bool exporting = false;

  /// 開始匯出或匯入(整個 App 同時只有一件)。已經有一件在做時回傳 false。
  bool begin(String label, {bool export = false}) {
    if (step.value != null) return false;
    exporting = export;
    step.value = label;
    return true;
  }

  /// 換一個步驟的說明;沒有在做時不理。
  void update(String label) {
    if (step.value == null) return;
    step.value = label;
  }

  void end() {
    exporting = false;
    step.value = null;
  }
}
