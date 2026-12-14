/// 限制與數值集中寫成常數,要調整只改這裡。
library;

abstract final class Limits {
  /// 每個寶寶每天最多 10 筆(第 4 節)。同步或匯入造成超過時資料保留,只是不能再新增。
  static const recordsPerDay = 10;

  /// 最多 8 個寶寶(第 5 節)。
  static const maxBabies = 8;

  /// 寶寶名稱最多 20 字(一個 emoji 算一個字)。
  static const babyNameMaxChars = 20;

  /// 備註最多 500 字(匯出格式第 5.4 節)。
  static const noteMaxChars = 500;

  /// 每筆紀錄最多 3 張照片。
  static const photosPerRecord = 3;

  /// 一次要上傳這麼多張照片以上,就掛「進行中」的通知,切到別的 App 也繼續傳。
  static const manyPhotos = 10;

  /// 月曆的年份範圍(第 7 節)。
  static const yearMin = 2020;
  static const yearMax = 2080;

  /// 意見回饋:描述最多 1000 字、每天最多 3 則、待送清單最多保留 30 天、每天最多自動重試 5 次。
  static const feedbackMaxChars = 1000;
  static const feedbackPerDay = 3;
  static const feedbackQueueDays = 30;
  static const feedbackRetriesPerDay = 5;

  /// 公用資料的名稱字數上限,和後台的檢查一樣;App 收到新的公用資料時也照這些檢查(DatasetRules)。
  /// 食材一律 3 個字以內(月曆每排放 emoji 加名稱)。
  static const foodNameMaxChars = 3;
  static const groupNameMaxChars = 6;
  static const unitNameMaxChars = 4;
}

abstract final class Timing {
  /// 捲動選單放手、停住多久後自動套用並關閉(第 6 節)。這是預設值,使用者可以在 App 設定改。
  static const pickerAutoApply = Duration(milliseconds: 500);

  /// 捲動選單打開後一直沒動,過多久就選定目前停的那一項(通常要的就是第一項或原本的值,不用再點)。
  /// 這是預設值,使用者可以在 App 設定改。
  static const pickerIdleApply = Duration(milliseconds: 1500);

  /// 上面兩個時間在 App 設定裡可以選的範圍:0.5~5 秒,每 0.5 秒一格。
  static final pickerDelayChoices = List<Duration>.unmodifiable([for (var ms = 500; ms <= 5000; ms += 500) Duration(milliseconds: ms)]);

  /// 紀錄介面的選單關掉後,再過這段時間「儲存」才有作用(選單開著時也不能存)。
  static const saveUnlockAfterPicker = Duration(milliseconds: 500);

  /// 換月:放手時兩個條件擇一就換月,都不滿足就彈回(和 Android ViewPager、Flutter PageView 的慣例一樣)。
  /// 1. 甩動:橫向速度 ≥ monthFlingVelocity,而且已經移動 ≥ monthFlingMinDistance,依甩的方向換月;
  ///    最小距離是為了點日期時手滑一下不會換月。
  /// 2. 慢拖:已經拖過寬度的 monthSwipeFraction,依拖的方向換月。
  static const monthSwipeFraction = 0.5;

  /// 甩動換月的速度門檻(邏輯像素/秒)。
  static const monthFlingVelocity = 400.0;

  /// 甩動換月至少要移動的距離(邏輯像素)。
  static const monthFlingMinDistance = 25.0;

  /// 換月時舊的月份滑走、新的月份滑進來的時間;放手後回到原位也用這個時間。
  static const monthSlide = Duration(milliseconds: 220);

  /// 開 App 或從背景回來時比對雲端版本,一分鐘內不重複(第 4 節)。
  static const syncMinInterval = Duration(minutes: 1);

  /// 同步失敗重試:5 分鐘一次、半天上限 10 次(只在 App 開著時有效)。
  static const syncRetryInterval = Duration(minutes: 5);
  static const syncRetriesPerHalfDay = 10;

  /// 每日檢查失敗:至少間隔 2 小時、一天最多重試 5 次(第 3 節第 3 項)。
  static const dailyCheckRetryGap = Duration(hours: 2);
  static const dailyCheckRetriesPerDay = 5;

  /// 強制更新的旗標:伺服器這麼久都沒有再確認「要更新」(例如後端關掉、一直連不上),就不再擋。
  static const forceUpdateExpiry = Duration(days: 7);

  /// 本機診斷記錄只保留一週、記錄檔 2 MB 上限(第 10 節)。
  static const logRetention = Duration(days: 7);
  static const logMaxBytes = 2 * 1024 * 1024;

  /// 暫存檔(看過的雲端照片、選照片與匯出匯入留下的檔案)最多留這麼久。
  static const cacheKeep = Duration(days: 7);

  /// 雲端的照片存了這麼久還沒有紀錄在用,對帳時才丟進垃圾桶:比較新的,可能是另一支手機剛上傳、
  /// 紀錄還沒同步過來。
  static const cloudUnusedKeep = Duration(days: 7);

  /// 關掉「照片存到雲端」時要先把照片全部下載回來,中途斷網的話,已經下載的先留這麼久,下次接著做。
  static const switchOffGoesOn = Duration(days: 1);

  /// 下載到一半的檔案,這麼久沒動就當作已經中斷。
  static const partAbandoned = Duration(hours: 1);

  /// 從背景回來時檢查暫存檔,這麼久內不重複。
  static const housekeepingInterval = Duration(hours: 6);

  /// App 異常關閉後的提示,一天最多跳一次。
  static const crashPromptGap = Duration(days: 1);
}

/// 大檔(匯出檔)的上傳與下載。
abstract final class TransferSpec {
  /// 一段 8 MB(要是 256 KB 的倍數)。每段都要等雲端回覆,太小會很慢。
  static const chunk = 8 * 1024 * 1024;

  /// 這麼久完全沒有動靜,就當作連線斷了。
  static const quiet = Duration(minutes: 2);

  /// 連線斷掉後每次等多久再試;有進度就重新算,連續這麼多次都沒有進度才放棄(斷網時大約 4 分鐘)。
  static const waits = [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 30),
    Duration(seconds: 30),
    Duration(seconds: 30),
    Duration(seconds: 30),
    Duration(seconds: 30),
    Duration(seconds: 30),
  ];
}

abstract final class PhotoSpec {
  /// 照片一律重新壓縮成 JPEG:長邊 1280 像素、品質 80,移除拍攝地點等附帶資訊(第 13 節)。
  static const longEdge = 1280;
  static const quality = 80;

  /// 顯示一張只在雲端的照片,最多等這麼久(下載一張約 0.3 MB 的照片);超過就顯示「無法顯示」,
  /// 不讓縮圖一直轉圈。下次打開會再試。
  static const loadTimeout = Duration(seconds: 45);
}

abstract final class FeedbackSpec {
  /// App 端的上限一定小於伺服器的上限(第 10 節):記錄檔原始 ≤2 MB、logcat ≤500 行、
  /// 追蹤資料 ≤512 KB,上傳的壓縮檔 ≤1 MB(伺服器收 1 MiB 壓縮、4 MiB 解壓)。
  static const logcatLines = 500;
  static const traceMaxBytes = 512 * 1024;
  static const uploadMaxCompressed = 1000 * 1000;
}
