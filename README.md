# 中文

## 媽媽記副食品 — Android App

寶寶副食品紀錄 App「媽媽記副食品」的 Flutter App（目前做 Android）。這份文件分成兩個獨立的部分，請依需求閱讀：

- **[專案報告](#專案報告)**：App 做什麼、資料放在哪裡、同步與加密為什麼這樣設計、刻意的取捨與已知限制。
- **[架設 SOP](#架設-sop)**：開發環境、跑測試、打包與要填的設定。

這兩部分刻意分開，不要交叉閱讀；報告是背景知識，SOP 是操作手冊。

---

## 專案報告

### 這是什麼

給新手爸媽記錄寶寶副食品的 App：每次吃了什麼、準備多少、吃了多少、有沒有過敏狀況、寶寶喜不喜歡，整理成三個頁籤：

- **行事曆**：月曆上每一天最多三排「emoji + 食材名稱」，點一天看當天的清單或直接新增。
- **統計**：依分組列出每種食材在一段期間內的食用量。
- **食材判斷**：依固定規則把紀錄整理成「過敏」與「喜好」的圖示。**這不是醫療判斷**，各介面都會提醒「僅供記錄與參考，非基於醫學知識做的判斷」與「任何反應請諮詢醫師」；規則完整公開在 App 的「判斷邏輯說明」頁。

另外有多個寶寶（最多 8 個）、雲端同步、照片、加密匯出與匯入、意見回饋。預設深色模式，因為常在深夜哄睡之後記錄。

### 系統架構

整個專案是一個 git meta-repo（`mama-fufood`）透過 submodule 掛載三個獨立 repo：

```
mama-fufood/                     ← meta-repo，本身不部署
├── mama-fufood-app/             ← 本 repo，Flutter Android App，打包成 APK
├── mama-fufood-web/             ← 網站與管理後台，部署到 GitHub Pages
└── router-backend/              ← 好幾個專案共用的後端，部署到 Render（Flask + gunicorn）；
                                    本專案的程式在 apps/mama_fufood/，網址掛在 /mama-fufood
```

Dart 的套件名稱是 `mama_fufood`（程式裡 `package:mama_fufood/...` 的 import），和資料夾名稱不同，因為 Dart 套件名稱只能用小寫字母、數字與底線。

App 連到的地方：

| 對象 | 做什麼 |
|---|---|
| 手機本機的資料庫（SQLite，用 drift） | 所有紀錄，一定先存這裡；斷網照常使用 |
| 使用者自己的 Google 雲端硬碟 | 紀錄同步（App 專用區，使用者看不到）、照片（看得到的「媽媽記副食品/照片」資料夾）、匯出檔與它的金鑰 |
| 後端（router-backend 的 `/mama-fufood`） | 登入時換通行證、每天一次的版本與公用資料檢查、意見回饋、匯入舊格式檔時的格式轉換。**不送任何寶寶資料** |

### 離線優先：紀錄永遠先存在手機

- 每筆紀錄有 UUID 與最後修改時間；刪除用「標記」而不是真的刪掉，否則同步時另一支手機會把它「復活」。
- 時間存 UTC，同時存記錄當下的時區偏移（例如 +08:00）。月曆上的日期 = UTC 加上那個偏移，出國時打開也不會跑到前一天。
- 數量用「百分之一」的整數存（0～999.99，最多 2 位小數），避免浮點誤差。
- 使用者訂的限制都集中在 `lib/core/constants.dart`：每個寶寶每天最多 10 筆、最多 8 個寶寶、名稱最多 20 字（一個 emoji 算一個字）、備註最多 500 字、每筆最多 3 張照片。
- Android 自動備份只備份資料庫的資料夾（`files/db/`）：照片、診斷記錄、待送的意見回饋都不備份。自動備份每個 App 上限 25 MB，超過就整份不備份，所以照片要靠「照片存到雲端」保護。

### 登入：Google 的憑證只用一次

Google 的 ID Token 大約一小時就過期，不能當長期憑證。所以登入時 App 把它送到後端的 `/api/v1/session` 換一張我們自己的通行證，之後的請求只帶通行證；後端除了這個端點，不收 Google 的 ID Token。「登入的是誰」存在手機的資料庫裡，通行證存在 Android 不備份的資料夾（它是憑證，不能跟著備份到別支手機；從備份還原的手機要按一次登入），關掉 App 再打開直接讀回來，不靠 Google 的靜默登入判斷有沒有登入（靜默登入會因為我們控制不了的原因失敗，還可能自己跳出選帳號畫面）。

手機上的資料只屬於一個 Google 帳號（資料的主人，第一個登入的帳號接手）。用別的帳號登入會被擋下，不然紀錄會變成那個帳號的、還會被傳到它的雲端硬碟；要換帳號，先用原本的帳號登入再登出。主動登出會清掉這支手機上這個帳號的資料：紀錄同步開著時先同步並和雲端對帳，全部在雲端才直接清，有只在手機上的就列出來、預設取消；同步沒開時警告並可以先匯出。順序是先登出、讓同步與照片停住，再只清手機（直接刪資料表與檔案，不走平常的刪除，不碰雲端）；清到一半被關掉，下次開 App 先確定已登出再接著清。登入已過期時登出只登出、不刪。

### 雲端同步：每筆紀錄一個檔

同步用使用者自己雲端硬碟的 App 專用區（`drive.appdata` 權限），我們的伺服器看不到。Google 雲端硬碟沒有「條件式更新」（比對版本後才寫入），兩支手機同時寫同一個檔就會互蓋，所以：

- **每筆紀錄一個檔**（`mff_rec_{UUID}.json`），另外有寶寶清單與版本檔。衝突的範圍縮小到「同一筆紀錄兩邊都改了」。每個檔的屬性帶最後修改時間、是否刪除、屬於哪個寶寶，不用下載內容就能比對。
- **三種情況**：雲端版本等於上次同步的版本 → 沒人動過，直接上傳，再讀一次確認；雲端版本等於上次「要寫」的版本 → 上次其實已經傳成功；其他 → 有人動過，逐筆比對，沒衝突的自動合併，有衝突的才問使用者（保留較新的 / 手機上的 / 雲端的 / 先停止同步）。
- **衝突只看內容**：同一筆紀錄兩邊的內容不同才算衝突，最後修改時間不同但內容一樣的不算（例如匯入的紀錄會標成剛修改，內容和雲端一樣就直接當成已同步）。多筆衝突的對話框會列出衝突的日期。
- **寶寶用名字認**：匯入和同步都一樣，同名的就是同一個寶寶。紀錄在雲端是用寶寶序號掛在寶寶底下的，名字對上、序號不同時，手機上的寶寶改用雲端的序號。這裡的坑是：用「序號 + 建立時間」認寶寶的話，重裝 App 後先新增同名寶寶再匯入、再打開同步，會被當成兩個寶寶。
- **改名就是另一個寶寶**：有開同步時改名，會另外建立新名字的寶寶並複製紀錄與照片，原本的寶寶不動。這樣雲端上不會出現「同一個序號換了名字」，另一支手機不用猜改名前後是不是同一個。沒開同步時直接改名。
- **預期外的狀況不自動修**：合併後出現同名的寶寶這類不該發生的狀況，停下來、寫進診斷記錄並提供回報，而不是自動在名字後面加編號；這種情況重試也一樣，所以不自動重試。
- **沒成功絕不刪本機**：雲端少了檔案也不刪手機上的紀錄。
- 失敗重試：5 分鐘一次、半天最多 10 次，只在 App 開著時。每個雲端硬碟的呼叫都有時間上限，整輪同步最多 10 分鐘，不會卡住。
- 以「一支手機為主」設計；第二支手機造成的衝突只求堪用。

### 匯出檔整份加密，金鑰在使用者自己的雲端硬碟

匯出檔（`.mff`）存到使用者雲端硬碟的「媽媽記副食品」資料夾，裡面是寶寶的名稱、紀錄與照片，所以整份加密：

- **格式**：檔頭（`MAMAFF` 識別字 + 長度 + JSON：格式版本、App 版本、匯出時間、金鑰代號、加密方式）+ 以 1 MiB 為一段的 AES-256-GCM 密文。每段的 nonce = 8 bytes 的隨機前綴 + 4 bytes 的段落序號，並把整個檔頭與「是不是最後一段」當成附加驗證資料，所以檔頭被改、段落被調換或截斷都解不開。
- **金鑰**：一個 Google 帳號一把 256 位元的金鑰，存在該帳號雲端硬碟的 App 專用區，我們拿不到，也沒辦法幫忙解開。這是刻意的取捨：使用者遺失雲端硬碟的資料，匯出檔就打不開。建立前一定先查有沒有既有的；**只有雲端硬碟明確回答「沒有」才建立**，讀取失敗（例如斷網）一律當作錯誤。兩支手機剛好同時第一次匯出、各建了一把時，兩把都保留，之後一律用建立時間最早的那把；匯入時依檔頭的金鑰代號找。
- **匯出完立刻驗證**：把剛上傳的檔下載回來、解密、核對筆數與照片；驗證失敗就刪掉那個檔並告訴使用者，不會留下一個打不開的備份。
- **大檔可以續傳**：匯出檔可能有幾百 MB，所以上傳與下載不限總時間，只看有沒有進度（`drive_transfer.dart`）。斷線或換網路時，先問雲端收到哪裡，再從那裡接著傳；一直沒有進度，10 分鐘後才放棄；匯出時下載照片也一樣，而且同時下載 6 張。googleapis 內建的分段上傳連線一斷就整個失敗，所以自己實作。進行中螢幕保持亮著。App 被系統關掉的話要重新匯出。
- **切到別的 App 也繼續做**（`long_work.dart`、`WorkService.kt`）：匯出、匯入、第一次同步、一次下載或上傳很多照片時，用 Android 的前景服務（`dataSync`）掛一則進行中的通知，不然手機很快就會停掉背景 App 的網路。Android 15 起這種服務一天最多 6 小時；使用者不允許通知時照樣進行；從最近使用滑掉就會中斷。
- 格式改版時，舊檔由後端逐版轉換成新格式（轉完就丟，不保存）。

### 照片

- 用系統的照片挑選器，不需要讀取全部相簿的權限。
- 檢視紀錄時點開的照片，可以複製一份到相簿的「媽媽記副食品」，檔案一個位元組都不改。Android 10 起這不用權限，所以由 `AlbumChannel.kt` 直接寫進系統的媒體庫，不用套件。複製出去的那一份跟 App 分開，App 不會刪它。
- 一律重新壓縮成 JPEG：長邊 1280 像素、品質 80，依方向資訊轉正，並移除拍攝地點等附帶資訊（HEIF 也轉成 JPEG）。
- 開啟「照片存到雲端」時，照片上傳到使用者看得到的「媽媽記副食品/照片」資料夾（`drive.file` 權限：只能存取 App 自己建立的檔案），**核對雲端那一份（MD5）無誤後，手機上才不再保存正本**。
- **照片的開關跟著紀錄同步**：先開「紀錄與雲端同步」才能開照片，照片開著時不能關紀錄同步。只開照片的話，別支手機看不到對應的紀錄，對帳時會以為照片沒有人用。
- **關掉照片開關**時，先把全部照片下載回手機才關：斷網就停在那裡、下次接著做；手機空間不足就清掉這次下載的，開關維持開著。雲端上的照片保留。匯入、換帳號時 App 自己關的不下載。
- **每天和雲端對帳一次**，使用者按「現在同步」時也會馬上對（`PhotoService._compareWithCloud`）：沒有紀錄在用、存了超過 7 天的照片丟進雲端硬碟的垃圾桶，不管是哪支手機上傳的（只丟一次：檔案上記著 `mff_cleared`，使用者撿回來的不再丟）；還在用卻在垃圾桶的還原；雲端沒有、手機有的重新上傳。紀錄同步沒開、登入別的帳號、有任何一筆紀錄還沒到齊時不對帳。
- **刪照片是丟進雲端硬碟的垃圾桶**，不永久刪除：兩支手機改到同一筆時，保留下來的那一份可能還用到它，對帳時才還原得回來。刪除整個寶寶才永久刪除。
- **暫存最多留 7 天**（`lib/services/housekeeping.dart`）：已經在雲端的照片，手機上只留剛加的、看過的，7 天沒再看就刪；刪之前先問雲端還有沒有，雲端沒有就改成留下來重新上傳，問不到（沒網路、沒登入、登入別的帳號）就先留著。選照片與匯入時系統複製的檔案，用完就刪；中途被關掉留下的，下次開 App 時刪。

### 判斷規則寫死在 App 裡

過敏與喜好的規則（`lib/domain/judgement.dart`）直接寫在 App 裡，不從後端下載：要改規則就發新版 App，而且「判斷邏輯說明」頁的文字要在同一版一起改，說明與實際行為才不會不一致。

- **過敏**：沒有 0 分、隔天發生 0.3 分、當天發生 1 分，平均 0.2 以下「穩定」、0.7 以下「風險」、以上「過敏」；另有最低標示（任一筆當天 → 至少風險；兩筆以上隔天 → 至少風險；兩筆以上當天 → 過敏）。
- **喜好**：排斥 -1、接受 0、喜歡 1，取「最近 10 筆」與「近 3 個月」中筆數較多的一組。
- 紀錄不足時**不放圖示**，位置留空，代表還不能判斷。分數一律用整數算，避免浮點誤差。

### 公用資料：照後端同一套規則再檢查一次

食材清單與單位是後端給的公用資料。App 收到時照後台存檔時同一套規則檢查（`lib/domain/dataset_rules.dart`）：名稱長度、ID 正整數且不重複、分組存在、恰好一個預設單位等；版本要是 14 位數字而且比手上的新，已經有的 ID 不能消失（食材與分組的 ID 永遠不改、不刪、不重用）。不合規則就不存，繼續用手機上的清單。這是為了後端出問題時不把壞資料帶進手機；規則內的改名擋不住，這是刻意接受的。

### 強制更新不能把人鎖在自己的紀錄外面

後台可以設「最低可用版本」。被擋住時：

- 每次開 App 都重新檢查，後台調低門檻就解除，不用等到隔天。
- 伺服器 7 天沒再確認「要更新」就不擋（例如後端關掉、一直連不上）。
- 被擋的畫面一定能匯出（匯出直接存到使用者自己的雲端硬碟）；不放匯入，因為匯入舊格式檔要把紀錄送到後端轉換。
- 「前往更新」只打開 App 自己的 GitHub Release 或網站，其他網址改開網站：門檻與網址都是後端給的，後端被入侵時不能把人帶去別人的下載頁。

### 診斷記錄與當機捕捉

- 記錄檔只收事件代碼、數字與選項值，不收自由文字；不記寶寶名稱、備註與紀錄內容（連吃了哪種食材都不記）。只保留 7 天、總共 2 MB。
- 使用者在意見回饋選「遇到問題」才附上記錄檔、系統記錄摘錄與上次異常結束的原因。送出前在手機上遮蔽 Email、登入憑證、網址的查詢參數、檔名、引號內的文字、寶寶名稱、帳號的顯示名稱、電話、IP、裝置識別碼、雲端硬碟的檔案編號（`AppLog.redact`，有測試）。資料庫的錯誤只記代碼，不記當時要寫入的值；檔案讀不懂時只記說明，不記原文。
- 意見回饋送出的每一個欄位，送出前的確認畫面與隱私權政策都要有寫；多送一個欄位而沒有寫，`test/services/feedback_content_test.dart` 會失敗。
- 機型、電量、網路類型、儲存空間這些除錯資訊由 App 自己的原生程式取得（`DiagnosticsChannel.kt`），只取需要的那幾項；**不取** IMEI、序號、廣告 ID、位置、其他 App 清單。原生層當機寫進一個檔，下次開啟時讀出來。
- 最低支援 Android 11（API 30）：選的 emoji 要 Android 11 才能完整顯示，讀「上次結束原因」（`ApplicationExitInfo`）也要 Android 11。
- 除錯工具（故意當機、故意無回應）只在 debug 版出現，release 版在編譯時就移除。

### 正式版一定要用自己的金鑰簽

正式版的簽署金鑰非常重要：**裝到手機之後，之後的每一版都要用同一把簽**，否則只能先解除安裝（手機上的資料會不見）。所以 `android/app/build.gradle.kts` 在沒有 `android/key.properties` 時，打包正式版會直接停下來並說明原因，避免不小心用除錯金鑰簽出一版裝到要長期使用的手機上。憑證只寫 `CN=mama-fufood`：憑證的欄位會寫進每一個 APK，任何人都讀得到。

### 套件版本的取捨

套件與 Flutter 都釘在正式版（`pubspec.yaml`、`.fvmrc`），例外與原因寫在 `pubspec.yaml` 旁邊：

- 不用 `device_info_plus`、`battery_plus`、`connectivity_plus`：後兩者彼此綁了不同版本的 `dbus`，而且需要的欄位只有幾個，改由自己的原生程式取得。
- 介面仍用 `package:flutter/material.dart`：顯示條款用的 Markdown 套件還不支援新的 Material 套件，換過去會讓引言的樣式跑掉。

### 畫面測試

`test/ui/` 對每個主要畫面 × 三種螢幕（320×640、360×800、412×915 dp）× 兩種字級（預設、大一級 1.15 倍）檢查版面不溢出、觸控目標至少 48 dp，並做截圖比對。每個情境都另外確認「真的走到了那個畫面」，空白畫面不會被當成通過。唯一的例外：不到 336 dp 寬的螢幕，月曆一列 7 格放不下 48 dp 寬，測試對月曆格子只要求「螢幕寬 ÷ 7」。

設計時注意的坑：drift 產生的資料列類別一律加 `Row`（`RecordRow`、`BabyRow`），叫 `Record` 會和 Dart 內建的 Record 型別撞名。

### 檔案結構

```
lib/
  core/       常數（使用者訂的限制都在 constants.dart）、時間、記錄檔與遮蔽、建置時的設定
  domain/     判斷規則（寫死在 App）、統計、月曆排法、食材清單與紀錄的模型、公用資料的檢查規則
  data/       本機資料庫（drift）與讀寫；database.g.dart 是產生出來的
  services/   Google 登入、後端、每日檢查、雲端同步、照片、匯出加密與匯入、意見回饋、除錯資訊
  state/      Riverpod 的 provider
  ui/         畫面：主畫面框架、首次使用、行事曆、新增與檢視紀錄、統計、食材判斷、更多選單的各頁
assets/
  datasets/   內建的公用資料（食材清單、單位；和後端第一次建表用的是同一份）
  texts/      使用者條款、隱私權政策、判斷邏輯說明、資料運用原則（和網站的是同一份）
  fonts/      Noto Sans TC 可變字型與它的授權條款（OFL）
android/      套件名稱 tw.com.tutorarthur.mamafufood；除錯資訊、當機捕捉與存到相簿（Kotlin）；備份規則
test/
  core/ data/ domain/ services/ state/   單元測試（雲端同步用假的雲端跑兩支手機的情境）
  ui/         畫面測試：layout/（版面與觸控目標，真字型）、golden/（截圖比對）
tool/check_version.dart   版本號規則檢查
.fvmrc        Flutter 版本
```

`assets/datasets/` 與 `assets/texts/` 和後端、網站的是同一份，不要只改這裡。

### 已知限制

- iOS 還沒做。
- 上架前的 0.x 版匯出的第 0 版檔案，匯入時由後端轉成第 1 版，所以匯入舊檔需要網路。
- 320 dp 寬的小螢幕，月曆格子不到 48 dp 寬（見「畫面測試」）。
- release 版不把記錄印到系統記錄，要看記錄只能透過意見回饋。
- 雲端同步以一支手機為主，兩支手機同時改同一筆時會請使用者選擇。
- `cryptography_flutter`、`flutter_image_compress_common` 兩個外掛還在用舊的 Kotlin 外掛設定，將來的 Flutter 版本可能因此打包失敗；它們已經是最新版，沒有新版可升。如果一直沒有新版：`cryptography_flutter` 可以拿掉（匯出加密改用純 Dart 的實作，功能一樣、比較慢），`flutter_image_compress` 要找替代套件。

---

# 架設 SOP / Setup Guide

## Part A. 開發環境

### 1. 安裝 Flutter（用 FVM）

這個 repo 釘在 `.fvmrc` 寫的 Flutter 版本（`pubspec.yaml` 的 `environment.flutter` 也是同一版）。Flutter 用 [FVM](https://fvm.app/) 管理：每個專案用自己 `.fvmrc` 寫的版本，電腦上其他 Flutter 專案用別的版本也不會互相影響。下面的指令一律寫成 `fvm flutter …`、`fvm dart …`。

1. 裝 FVM（擇一）：`brew tap leoafarias/fvm && brew install fvm`，或已經有 Dart 的話 `dart pub global activate fvm`（這種裝法要把 `~/.pub-cache/bin` 加進 PATH）。
2. 在這個資料夾下載並啟用 `.fvmrc` 寫的版本：

```bash
fvm install
```

**確認**：`fvm flutter --version` 顯示的版本和 `.fvmrc` 一樣。`.fvm/` 是 FVM 自動建立的捷徑，已經在 `.gitignore` 裡。

### 2. 安裝 Android SDK 與模擬器

裝 [Android Studio](https://developer.android.com/studio)，在 **SDK Manager** 裝好 Android SDK、Platform Tools（裡面有 `adb`）與一個模擬器映像檔，然後執行 `fvm flutter doctor`，照它的提示補齊（例如 `fvm flutter doctor --android-licenses`）。

模擬器要開視窗並用電腦的顯示卡（`-gpu host`；無頭模式畫不出第一個畫面）。`emulator` 在 Android SDK 的 `emulator/` 資料夾裡：

```bash
emulator -avd <模擬器名稱> -gpu host
```

### 3. 取得套件並執行

```bash
cd mama-fufood-app
fvm flutter pub get
fvm flutter run
```

這樣跑起來的 App 可以在手機上記錄，但登入、檢查更新、意見回饋會顯示「還沒設定」。要連上後端與 Google 登入，先照 Part D 建立 `env/prod.json`，再：

```bash
fvm flutter run --dart-define-from-file=env/prod.json
```

### 4. 改了資料庫的定義之後

`lib/data/database.dart` 改了之後，要重新產生 `database.g.dart`：

```bash
fvm dart run build_runner build
```

---

## Part B. 跑測試

```bash
fvm flutter analyze
fvm flutter test
fvm dart run tool/check_version.dart
```

- `tool/check_version.dart` 檢查版本號：App 版本 x.y.z 的 x 在重大修改時升（匯出格式的版本另外記，不必等於 x），Android 版本碼 = x×1000 + y×10 + z。
- 截圖比對（`test/ui/golden/`）的文字畫成方塊，在不同電腦上畫出來才會一樣。**故意改了版面時**，重新產生截圖、看過再提交：

```bash
fvm flutter test test/ui/golden --update-goldens
```

想看實際的樣子（真字型，存到 `test/ui/layout/shots/`，不進 git）：

```bash
fvm flutter test test/ui/layout --dart-define=MFF_SHOTS=true --update-goldens
```

---

## Part C. 打包正式版

正式版要填後端網址與 Google 用戶端 ID，簽署金鑰的 SHA-1 也要登記到 Google Cloud，所以完整的上線步驟集中寫在 meta repo [`mama-fufood`](https://github.com/beethoreven/mama-fufood) README 的「上線 SOP」，照那份的順序做（簽署金鑰是 Part G，打包與安裝是 Part H）。

正式版（`assembleRelease`、`bundleRelease`）打包完，`android/app/build.gradle.kts` 會另外複製一份檔名帶版本號的檔案：`build/app/outputs/flutter-apk/mama-fufood-<版本>.apk`、`build/app/outputs/bundle/release/mama-fufood-<版本>.aab`，版本取自 `pubspec.yaml`。Flutter 的指令會去找 `app-release.apk`，所以原檔名保留、另外複製，不是直接改名。

只想在自己的模擬器上試 release 版時，不需要正式的金鑰：

```bash
MFF_ALLOW_DEBUG_SIGNING=1 fvm flutter build apk --release
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

**這樣簽出來的版本不要裝到要長期使用的手機上**：之後換成正式金鑰簽的版本會裝不上去，只能解除安裝（資料會不見）。

---

## Part D. 設定值總覽

**`env/prod.json`**（不進 git；格式見 `env/prod.example.json`；建置時用 `--dart-define-from-file=env/prod.json` 帶入，不是秘密）：

| 欄位 | 必填 | 說明 |
|---|---|---|
| `MFF_API_BASE` | 要用連網功能時必填 | 後端網址，例如 `https://router-backend-3hl2.onrender.com/mama-fufood`，**結尾不要斜線**。沒填時，檢查更新、意見回饋顯示「這個版本還沒設定後端網址」。 |
| `MFF_WEB_CLIENT_ID` | 要用 Google 登入時必填 | Google Cloud「網頁應用程式」用戶端 ID（和後端的 `MAMA_FUFOOD__GOOGLE_CLIENT_ID` 是同一個）。Android 用戶端的 ID 不用填，Google 用套件名稱加 SHA-1 對應。 |

**`android/key.properties`**（不進 git；正式版的簽署金鑰）：

| 欄位 | 必填 | 說明 |
|---|---|---|
| `storePassword` | 必填 | 金鑰庫的密碼 |
| `keyPassword` | 必填 | 金鑰的密碼（用 `keytool` 建立時通常和上面一樣） |
| `keyAlias` | 必填 | 金鑰的別名，例如 `upload` |
| `storeFile` | 必填 | 金鑰檔的**完整路徑**（`~` 不會展開） |

**環境變數：**

| 變數 | 必填 | 說明 |
|---|---|---|
| `MFF_ALLOW_DEBUG_SIGNING` | 選填 | 設成 `1` 時，沒有 `key.properties` 也能打包正式版（用除錯金鑰簽，只給自己的模擬器用）。 |

---

# English

## Mama's Baby Food Log — Android App

The Flutter app for *媽媽記副食品* ("Mama's Baby Food Log"), an app for logging a baby's complementary food (Android for now). This document has two independent parts; read whichever you need:

- **[Project Report](#project-report)**: what the app does, where the data lives, why sync and encryption are designed the way they are, deliberate trade-offs and known limitations.
- **[Setup Guide](#setup-guide)**: development environment, running the tests, building, and the settings to fill in.

The two parts are deliberately separate; don't read them interleaved. The report is background; the guide is the manual.

---

## Project Report

### What This Is

An app for new parents to log a baby's complementary food: what was eaten each time, how much was prepared, how much was eaten, any allergic reaction, and whether the baby liked it, organized into three tabs:

- **Calendar**: each day on the month view shows up to three rows of "emoji + food name"; tap a day to see its list or add a record.
- **Statistics**: how much of each food was eaten over a period, by group.
- **Food judgement**: fixed rules turn the records into "allergy" and "preference" icons. **This is not a medical judgement**; every screen reminds the user that it is "for record-keeping and reference only, not a judgement based on medical knowledge" and to "consult a doctor about any reaction". The rules are published in full on the app's "judgement logic" page.

It also supports multiple babies (up to 8), cloud sync, photos, encrypted export and import, and feedback. Dark mode is the default, because records are often made late at night after putting the baby to sleep.

### System Architecture

The project is a git meta-repo (`mama-fufood`) that mounts three independent repos as submodules:

```
mama-fufood/                     ← meta-repo, not deployed itself
├── mama-fufood-app/             ← this repo, the Flutter Android app, built as an APK
├── mama-fufood-web/             ← website and admin console, deployed to GitHub Pages
└── router-backend/              ← backend shared by several projects, deployed to Render (Flask + gunicorn);
                                    this project's code is in apps/mama_fufood/, mounted at /mama-fufood
```

The Dart package name is `mama_fufood` (as in `package:mama_fufood/...` imports), different from the folder name, because Dart package names may only use lowercase letters, digits and underscores.

What the app connects to:

| Target | What for |
|---|---|
| The phone's local database (SQLite via drift) | All records, always saved here first; works offline |
| The user's own Google Drive | Record sync (the app data folder, invisible to the user), photos (a visible "媽媽記副食品/照片" folder), export files and their key |
| The backend (`/mama-fufood` on router-backend) | Exchanging a pass at sign-in, the once-a-day version and public data check, feedback, converting old-format files on import. **No baby data is sent** |

### Offline First: Records Always Live on the Phone First

- Every record has a UUID and a last-modified time; deletion sets a flag instead of really deleting, or another phone would "resurrect" the record during sync.
- Times are stored in UTC along with the time-zone offset at the moment of recording (e.g. +08:00). The calendar date = UTC plus that offset, so opening the app abroad doesn't shift records to the previous day.
- Amounts are stored as integers in hundredths (0–999.99, up to 2 decimal places) to avoid floating-point error.
- User-set limits are all in `lib/core/constants.dart`: at most 10 records per baby per day, at most 8 babies, names up to 20 characters (an emoji counts as one), notes up to 500 characters, at most 3 photos per record.
- Android Auto Backup only backs up the database folder (`files/db/`): photos, diagnostic logs and unsent feedback are not backed up. Auto Backup has a 25 MB per-app limit and skips the whole backup when exceeded, so photos are protected by "Save photos to cloud" instead.

### Sign-in: Google's Credential Is Used Once

A Google ID Token expires in about an hour and can't serve as a long-lived credential. So at sign-in the app sends it to the backend's `/api/v1/session` and exchanges it for our own pass; every later request carries only the pass, and apart from that endpoint the backend doesn't accept Google ID Tokens. "Who is signed in" is stored in the phone's database and the pass in a folder Android doesn't back up (it is a credential and must not follow a backup to another phone; a phone restored from a backup asks to sign in once), and both are read back when the app is reopened; whether the user is signed in is never decided by Google's silent sign-in (it fails for reasons outside our control and may pop up the account picker on its own).

The data on a phone belongs to one Google account (the data owner; the first account to sign in takes it over). Signing in with another account is refused, or the records would become that account's and be uploaded to its Drive; to switch accounts, sign in with the original one and sign out. Signing out clears this account's data from the phone: with record sync on, the app first syncs and compares with the cloud, clears at once only if everything is there, and otherwise lists what is only on the phone with cancel as the default; with sync off it warns and offers to export first. The order is sign out first, hold the sync and photo work, then clear the phone only (tables and files deleted directly, not through the usual deletion, and nothing in the cloud touched); a clearing cut short goes on at the next launch, once signed out. Signing out while the sign-in has expired only signs out and deletes nothing.

### Cloud Sync: One File per Record

Sync uses the app data folder of the user's own Drive (`drive.appdata` scope), which our server can't see. Google Drive has no "conditional update" (write only if the version matches), so two phones writing the same file overwrite each other. Therefore:

- **One file per record** (`mff_rec_{UUID}.json`), plus a baby list and a version file. Conflicts shrink to "the same record changed on both sides". Each file's properties carry the last-modified time, the deleted flag and the baby it belongs to, so files can be compared without downloading their content.
- **Three cases**: the cloud version equals the last synced version → nobody touched it; upload and read back to confirm. The cloud version equals the version last "about to be written" → the previous upload actually succeeded. Anything else → someone changed it; compare record by record, merge non-conflicting ones automatically and ask the user only about conflicts (keep the newer / the phone's / the cloud's / stop syncing for now).
- **Conflicts are about content only**: a record conflicts only when its content differs between the two sides; a different last-modified time with identical content doesn't count (for example, imported records are marked as just modified and are treated as synced when their content matches the cloud). The dialog for multiple conflicts lists their dates.
- **Babies are matched by name**: in both import and sync, the same name means the same baby. Records in the cloud hang under a baby by its serial number; when names match but serial numbers differ, the phone's baby takes the cloud's serial number. The pitfall: matching babies by "serial number + creation time" would treat them as two babies if, after reinstalling, the user adds a baby with the same name, then imports, then turns on sync.
- **Renaming makes a different baby**: with sync on, renaming creates a new baby with the new name and copies the records and photos, leaving the original untouched. That way the cloud never has "the same serial number with a new name", and another phone doesn't have to guess whether the before and after are the same baby. Without sync, the baby is simply renamed.
- **Unexpected states are not auto-fixed**: something that shouldn't happen, such as two babies with the same name after a merge, stops the sync, is written to the diagnostic log and offers to report it, instead of silently appending a number to the name; retrying gives the same result, so there is no automatic retry.
- **Local data is never deleted unless the cloud step succeeded**: a file missing from the cloud never deletes the record on the phone.
- Retry on failure: every 5 minutes, at most 10 times per half day, only while the app is open. Every Drive call has a time limit and a full sync round is capped at 10 minutes, so nothing hangs.
- Designed around "one main phone"; conflicts caused by a second phone only need to be workable.

### Export Files Are Fully Encrypted, with the Key in the User's Own Drive

Export files (`.mff`) are saved to the "媽媽記副食品" folder in the user's Drive and contain the babies' names, records and photos, so the whole file is encrypted:

- **Format**: a header (the `MAMAFF` magic + length + JSON: format version, app version, export time, key ID, cipher) followed by AES-256-GCM ciphertext in 1 MiB segments. Each segment's nonce = an 8-byte random prefix + a 4-byte segment number, and the whole header plus an "is this the last segment" flag are used as associated data, so a modified header or reordered or truncated segments fail to decrypt.
- **Key**: one 256-bit key per Google account, stored in that account's Drive app data folder; we can't get it and can't help decrypt. This is a deliberate trade-off: if the user loses that Drive data, the export files can't be opened. Before creating a key the app always checks for an existing one; **a key is created only when Drive explicitly answers "none"**, and a failed read (e.g. offline) is always treated as an error. If two phones happen to export for the first time simultaneously and each creates a key, both are kept and the earliest-created one is used from then on; import looks the key up by the key ID in the header.
- **Verified right after export**: the just-uploaded file is downloaded, decrypted and checked against the record and photo counts; if verification fails, the file is deleted and the user is told, so no unopenable backup is left behind.
- **Large files resume**: an export can be hundreds of MB, so uploads and downloads have no total time limit and only give up when nothing moves (`drive_transfer.dart`). After a dropped connection or a network switch, the app asks Drive how much it has received and continues from there, giving up only after 10 minutes without any progress; downloading photos for an export works the same way, six at a time. The chunked upload built into googleapis fails outright when the connection drops, hence our own implementation. The screen stays on meanwhile. If the system kills the app, the export has to be started again.
- **Work goes on while another app is in front** (`long_work.dart`, `WorkService.kt`): exports, imports, the first sync and downloading or uploading many photos run under an Android foreground service (`dataSync`) with an ongoing notification; without it the phone soon cuts off a background app's network. From Android 15 such services get at most 6 hours a day. The work goes on even if the user doesn't allow notifications; swiping the app away from recents stops it.
- When the format changes, old files are converted version by version by the backend (discarded after conversion, never stored).

### Photos

- The system photo picker is used, so no permission to read the whole gallery is needed.
- A photo opened while viewing a record can be copied to the phone's album (媽媽記副食品), byte for byte. From Android 10 on that needs no permission, so `AlbumChannel.kt` writes to the system's media store itself, without a package. The copy is separate from the app, which never deletes it.
- Photos are always recompressed to JPEG: 1280 pixels on the long side, quality 80, rotated upright per the orientation data, with location and other metadata removed (HEIF is converted to JPEG too).
- With "Save photos to cloud" on, photos are uploaded to the user-visible "媽媽記副食品/照片" folder (`drive.file` scope: access only to files the app itself created), and **the phone gives up its own copy only after the cloud's copy is verified (MD5)**.
- **The photo switch follows record sync**: it can be turned on only when "Sync records to cloud" is on, and record sync can't be turned off while it is on. With photos alone, other phones can't see the matching records and the daily comparison would take the photos for unused.
- **Turning the photo switch off** first downloads every photo back to the phone. Without a network it stops there and goes on from that point next time; when the phone runs out of space, what this run downloaded is removed and the switch stays on. The photos in the cloud stay. When the app turns it off by itself (import, switching accounts), nothing is downloaded.
- **Compared with the cloud once a day**, and right away when the user taps "Sync now" (`PhotoService._compareWithCloud`): photos no record uses that have been there for more than 7 days go to Drive's trash, whichever phone uploaded them (only once: the file is marked `mff_cleared`, and one the user takes out of the trash is left alone); photos still used but in the trash are restored; photos missing from the cloud are uploaded again when the phone has them. It is skipped when record sync is off, another account is signed in, or any record hasn't arrived yet.
- **Deleting a photo moves it to Drive's trash** rather than deleting it for good: when two phones edit the same record, the version that is kept may still use it, and only then can the comparison bring it back. Only deleting a whole baby deletes photos permanently.
- **Temporary files stay for at most 7 days** (`lib/services/housekeeping.dart`): of the photos that are in the cloud, the phone keeps only those just added or looked at, and deletes them after 7 days without being viewed. Before deleting one it asks the cloud whether its copy is still there: if not, the phone's copy is kept and uploaded again; if there is no answer (offline, signed out, another account), it stays for now. The copies the system makes when picking photos or an import file are deleted right after use, and whatever an interrupted run leaves behind goes the next time the app is opened.

### The Judgement Rules Are Hard-Coded in the App

The allergy and preference rules (`lib/domain/judgement.dart`) are written into the app rather than downloaded from the backend: changing a rule means releasing a new version, and the "judgement logic" page text must change in the same version so the explanation never disagrees with the behaviour.

- **Allergy**: none scores 0, a next-day reaction 0.3, a same-day reaction 1; an average up to 0.2 is "stable", up to 0.7 "risk", above that "allergy"; there are also minimum labels (any same-day record → at least risk; two or more next-day → at least risk; two or more same-day → allergy).
- **Preference**: refused -1, accepted 0, liked 1, taken from whichever of "the last 10 records" and "the last 3 months" has more records.
- With too few records **no icon is shown**, leaving the spot empty to mean "can't judge yet". Scores are always computed with integers to avoid floating-point error.

### Public Data: Checked Again with the Backend's Rules

The food list and units are public data from the backend. On receipt the app checks them with the same rules the admin console uses when saving (`lib/domain/dataset_rules.dart`): name lengths, unique positive IDs, existing groups, exactly one default unit, and so on; the version must be 14 digits and newer than the current one, and no existing ID may disappear (food and group IDs are never changed, deleted or reused). Data that breaks the rules is not saved and the phone keeps its current list. This keeps bad data off phones if the backend misbehaves; a rename within the rules can't be blocked, which is deliberately accepted.

### A Forced Update Must Not Lock People Out of Their Own Records

The admin console can set a "minimum usable version". While blocked:

- The app rechecks on every launch, so lowering the threshold in the console unblocks it without waiting until the next day.
- If the server hasn't reconfirmed "update required" for 7 days (for example the backend is down or unreachable), the app stops blocking.
- The blocking screen can always export (export goes straight to the user's own Drive); it has no import, because importing an old-format file sends records to the backend for conversion.
- "Go to update" only opens the app's own GitHub Releases or the website; any other URL opens the website instead. The threshold and URL come from the backend, and a compromised backend must not be able to send people to someone else's download page.

### Diagnostic Logs and Crash Capture

- The log only records event codes, numbers and option values, never free text; it doesn't record baby names, notes or record content (not even which food was eaten). It keeps 7 days and 2 MB in total.
- The log, a system-log excerpt and the reason for the last abnormal exit are attached only when the user chooses "I ran into a problem" in feedback. Before sending, the phone redacts emails, credentials, URL query parameters, file names, quoted text, baby names, account display names, phone numbers, IPs, device identifiers and Drive file IDs (`AppLog.redact`, covered by tests). For a database error only the code is logged, never the values being written; for a file that can't be read only the description, never the text.
- Every field sent with feedback has to be listed on the confirmation screen and in the privacy policy; `test/services/feedback_content_test.dart` fails when one is sent without being listed.
- Debug information such as device model, battery, network type and storage is read by the app's own native code (`DiagnosticsChannel.kt`), limited to those few items; it does **not** read the IMEI, serial number, advertising ID, location or the list of other apps. Native crashes are written to a file and read back on the next launch.
- The minimum is Android 11 (API 30): the chosen emoji need Android 11 to display fully, and reading the "last exit reason" (`ApplicationExitInfo`) also needs Android 11.
- Debug tools (deliberate crash, deliberate hang) only appear in debug builds and are removed from release builds at compile time.

### Release Builds Must Be Signed with Your Own Key

The release signing key is critical: **once a build is on a phone, every later version must be signed with the same key**, or the app must first be uninstalled (losing the data on the phone). So without `android/key.properties`, `android/app/build.gradle.kts` stops the release build and explains why, to avoid accidentally signing a build with the debug key and installing it on a phone meant for long-term use. The certificate only says `CN=mama-fufood`: its fields are written into every APK and anyone can read them.

### Dependency Version Trade-offs

Packages and Flutter are pinned to stable releases (`pubspec.yaml`, `.fvmrc`); exceptions and their reasons are written next to them in `pubspec.yaml`:

- No `device_info_plus`, `battery_plus` or `connectivity_plus`: the latter two depend on different versions of `dbus`, and only a few fields are needed, so the app's own native code reads them.
- The UI still uses `package:flutter/material.dart`: the Markdown package used to show the terms doesn't support the new Material package yet, and switching breaks the blockquote style.

### Screen Tests

`test/ui/` checks every main screen × three screen sizes (320×640, 360×800, 412×915 dp) × two text scales (default and one step larger, 1.15×) for no overflow and touch targets of at least 48 dp, plus screenshot comparison. Every scenario also confirms that it "really reached that screen", so a blank screen never counts as a pass. The one exception: on screens narrower than 336 dp, a calendar row of 7 cells can't be 48 dp wide each, so the tests only require "screen width ÷ 7" for calendar cells.

A pitfall kept in mind: drift-generated row classes always end in `Row` (`RecordRow`, `BabyRow`), because `Record` would clash with Dart's built-in Record type.

### File Layout

```
lib/
  core/       constants (all user-set limits are in constants.dart), time, logging and redaction, build-time settings
  domain/     judgement rules (hard-coded), statistics, calendar layout, food list and record models, public data rules
  data/       local database (drift) and access; database.g.dart is generated
  services/   Google sign-in, backend, daily check, cloud sync, photos, export encryption and import, feedback, debug info
  state/      Riverpod providers
  ui/         screens: main shell, first run, calendar, add/view record, statistics, food judgement, the "more" menu pages
assets/
  datasets/   built-in public data (food list, units; the same files the backend seeds its tables with)
  texts/      terms of use, privacy policy, judgement logic, data-use principles (the same files as the website)
  fonts/      Noto Sans TC variable font and its license (OFL)
android/      package name tw.com.tutorarthur.mamafufood; debug info, crash capture and saving to the album (Kotlin); backup rules
test/
  core/ data/ domain/ services/ state/   unit tests (cloud sync runs two-phone scenarios against a fake cloud)
  ui/         screen tests: layout/ (layout and touch targets, real fonts), golden/ (screenshot comparison)
tool/check_version.dart   version number rule check
.fvmrc        Flutter version
```

`assets/datasets/` and `assets/texts/` are the same files as the backend's and the website's; don't change them only here.

### Known Limitations

- iOS isn't done yet.
- Version-0 export files from the pre-release 0.x versions are converted to version 1 by the backend on import, so importing old files needs a network connection.
- On 320 dp-wide screens, calendar cells are narrower than 48 dp (see "Screen Tests").
- Release builds don't print logs to the system log; logs are only available through feedback.
- Cloud sync is designed around one main phone; when two phones change the same record at once, the user is asked to choose.
- The `cryptography_flutter` and `flutter_image_compress_common` plugins still use the old Kotlin plugin setup, which may make builds fail on a future Flutter version; both are already on their latest releases with nothing newer to upgrade to. If no new release appears: `cryptography_flutter` can be dropped (export encryption falls back to a pure-Dart implementation, same function, slower), and `flutter_image_compress` needs a replacement package.

---

# Setup Guide

## Part A. Development Environment

### 1. Install Flutter (with FVM)

This repo is pinned to the Flutter version in `.fvmrc` (`environment.flutter` in `pubspec.yaml` is the same version). Flutter is managed with [FVM](https://fvm.app/): each project uses the version in its own `.fvmrc`, so other Flutter projects on the same computer can use other versions without interfering. All commands below are written as `fvm flutter …` and `fvm dart …`.

1. Install FVM (either one): `brew tap leoafarias/fvm && brew install fvm`, or, if you already have Dart, `dart pub global activate fvm` (this way needs `~/.pub-cache/bin` on your PATH).
2. In this folder, download and activate the version in `.fvmrc`:

```bash
fvm install
```

**Check**: `fvm flutter --version` shows the same version as `.fvmrc`. `.fvm/` is a shortcut FVM creates automatically and is already in `.gitignore`.

### 2. Install the Android SDK and an Emulator

Install [Android Studio](https://developer.android.com/studio), use its **SDK Manager** to install the Android SDK, Platform Tools (which include `adb`) and an emulator image, then run `fvm flutter doctor` and follow its hints (e.g. `fvm flutter doctor --android-licenses`).

Run the emulator in a window using the computer's GPU (`-gpu host`; headless mode can't draw the first screen). `emulator` is in the Android SDK's `emulator/` folder:

```bash
emulator -avd <emulator name> -gpu host
```

### 3. Get the Packages and Run

```bash
cd mama-fufood-app
fvm flutter pub get
fvm flutter run
```

An app run this way can record on the phone, but sign-in, update checks and feedback say "not configured". To connect to the backend and Google sign-in, first create `env/prod.json` per Part D, then:

```bash
fvm flutter run --dart-define-from-file=env/prod.json
```

### 4. After Changing the Database Definition

After changing `lib/data/database.dart`, regenerate `database.g.dart`:

```bash
fvm dart run build_runner build
```

---

## Part B. Run the Tests

```bash
fvm flutter analyze
fvm flutter test
fvm dart run tool/check_version.dart
```

- `tool/check_version.dart` checks the version number: the x in app version x.y.z goes up on major changes (the export format version is tracked separately and needn't equal x), and the Android version code = x×1000 + y×10 + z.
- Screenshot comparison (`test/ui/golden/`) draws text as boxes so the images come out the same on different computers. **When you change a layout on purpose**, regenerate the screenshots and review them before committing:

```bash
fvm flutter test test/ui/golden --update-goldens
```

To see what it really looks like (real fonts, saved to `test/ui/layout/shots/`, not committed):

```bash
fvm flutter test test/ui/layout --dart-define=MFF_SHOTS=true --update-goldens
```

---

## Part C. Build a Release

A release needs the backend URL and the Google client ID, and the signing key's SHA-1 must be registered in Google Cloud, so the full setup steps are collected in the "Setup Guide" of the meta repo [`mama-fufood`](https://github.com/beethoreven/mama-fufood)'s README; follow them in that order (the signing key is Part G, building and installing is Part H).

After a release build (`assembleRelease`, `bundleRelease`), `android/app/build.gradle.kts` also copies the output to a file with the version in its name: `build/app/outputs/flutter-apk/mama-fufood-<version>.apk` and `build/app/outputs/bundle/release/mama-fufood-<version>.aab`, with the version taken from `pubspec.yaml`. Flutter's commands look for `app-release.apk`, so the original name is kept and a copy is made, rather than renaming.

To try a release build only on your own emulator, no real key is needed:

```bash
MFF_ALLOW_DEBUG_SIGNING=1 fvm flutter build apk --release
adb install -r build/app/outputs/flutter-apk/app-release.apk
```

**Don't install a build signed this way on a phone meant for long-term use**: a later build signed with the real key won't install over it, and the only way out is uninstalling (losing the data).

---

## Part D. Settings Overview

**`env/prod.json`** (not committed; format in `env/prod.example.json`; passed at build time with `--dart-define-from-file=env/prod.json`; not secret):

| Field | Required | Description |
|---|---|---|
| `MFF_API_BASE` | Required for online features | The backend URL, e.g. `https://router-backend-3hl2.onrender.com/mama-fufood`, **no trailing slash**. Without it, update checks and feedback say "this version has no backend URL configured". |
| `MFF_WEB_CLIENT_ID` | Required for Google sign-in | The Google Cloud "Web application" client ID (the same as the backend's `MAMA_FUFOOD__GOOGLE_CLIENT_ID`). The Android client's ID isn't needed; Google matches it by package name plus SHA-1. |

**`android/key.properties`** (not committed; the release signing key):

| Field | Required | Description |
|---|---|---|
| `storePassword` | Required | The keystore password |
| `keyPassword` | Required | The key password (usually the same as above when created with `keytool`) |
| `keyAlias` | Required | The key alias, e.g. `upload` |
| `storeFile` | Required | The **full path** to the keystore (`~` isn't expanded) |

**Environment variables:**

| Variable | Required | Description |
|---|---|---|
| `MFF_ALLOW_DEBUG_SIGNING` | Optional | Set to `1` to build a release without `key.properties` (signed with the debug key, for your own emulator only). |
