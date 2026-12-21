# 手機端 UI 架構改版：回報

分支：`claude/mobile-ui-redesign`（從 `mobile-redesign` 73eacec 開出）
範圍：只改 UI 層。`lib/services/`、`lib/core/`、`native/` 都沒有修改。

## 一、完成了什麼（每步一個 commit）

| 步驟 | Commit | 內容 |
|---|---|---|
| 0 | d700dad | 從 origin/main 還原快照漏掉的 AGENTS.md、README.md、docs/、.github/、server/、tools/、tool/、scripts/、linux/、macos/、design/ |
| 1 | c26284b, 98862fb | `android-build.yml`（release APK，用 debug key 簽名，可直接安裝；檢查三個 ABI 都有 `librq_station_core.so`）、`ios-build.yml`（不簽名編譯）。pubspec.lock 記錄的是 pub.flutter-io.cn 鏡像，CI 先把網址換成 pub.dev，再用 `--enforce-lockfile`，版本完全不變 |
| 2 | a3e32b5 | `lib/mobile/shell/`：底部導航 4 個分頁（即時／情報／氣象／設定），取代頂部浮動分段列 |
| 3 | 603a799 | `lib/mobile/state/`：`ActiveAlertsModel`（activeAlerts）與 `ReportFeedModel`（reportFeed），兩個獨立的可監聽來源 |
| 4 | aaf0209 | `lib/mobile/reports/`：情報列表、來源篩選、詳情頁 |
| 5 | 98f13e4 | `lib/mobile/live/`：即時分頁的平時、預報、警報三種狀態，以及多事件切換 |
| 6 | decde4b | 分頁聯動（自動切換或頂部橫幅、紅點），通知頻道定義（尚未接入，見第四節） |
| 7 | 319d39f, b665585 | 刪除 `lib/widgets/ui/mobile_sections.dart`（舊的頂部切換列、FittedBox 縮小的桌面側邊欄、預警和列表混在一起的 `MobileEventListLayout`） |

另有 39f7198：截圖、本回報、詳情頁小修正，以及把 `flutter test test/mobile` 加進 Android CI。

**風格修正（依專案負責人的回饋）**：第一版用了大字、大圓角和全螢幕卡片，和專案既有風格不一致，已改成桌面元件的樣式，並且地圖一直可見：

| 部分 | 改成 |
|---|---|
| 預警卡 | 桌面預警模組的樣式：彩色標題列（顏色依最大震度，警報加紅框和紅光）、深色內容、左側淡色震度方塊。不再有全螢幕卡片，警報和本地強震也是底部卡片 |
| 卡片詳情 | 往上滑（或點標題列）展開到最多約半個螢幕，顯示本地預估、S 波倒數和參數；往下滑收起。多個預警在標題列顯示「1/2」和左右箭頭，也可以左右滑 |
| 即時分頁版面 | 照 `design/mobile-sections-review.html`：左側常駐測站卡（既有的 `StationDashboard`），右上常駐資訊輪播（既有的 `_buildRightInfoDrawer`，沒內容時自己隱藏），右下圓形按鈕（桌面樣式），左上連線狀態 |
| 情報列表 | 桌面地震列表的行樣式：依震度著色的細框、淡色震度方塊、地名、時間、規模（依桌面的規模配色）、深度、來源標籤。篩選標籤用桌面列表的小方標籤 |
| 情報頁和詳情頁 | 背景用設定頁的同一張背景圖，內容放在桌面列表色的面板裡；詳情頁頂部是預警卡同款的標題列 |
| 底部導覽 | 仍是 4 個分頁（依你的選擇），改成地圖疊加層用的深色玻璃、細上邊線，選中項用 `#82B1FF` 和頂部短線 |
| 頂部橫幅 | 預警卡標題列的樣式 |
| 設定項 | 用設定頁自己的 `SettingsControlRow` 和 `SettingsGlassAction` |

### 程式架構

```
lib/mobile/
  shell/          mobile_shell.dart（底部導航、地圖單一實例）
                  alert_tab_linker.dart（預警→分頁聯動、橫幅、設定項）
  state/          mobile_feed.dart（ActiveAlertsModel / ReportFeedModel）
                  mobile_feed_models.dart、mobile_feed_scope.dart
  live/           live_overlay.dart、live_alert_panel.dart、alert_card.dart、alert_view_data.dart
  reports/        reports_page.dart、report_detail_page.dart、report_view_data.dart、report_actions.dart
  components/     mobile_glass.dart（配色、玻璃、震度方塊、標籤、圓形按鈕）
                  mobile_page.dart（背景圖＋面板的頁面框架）
  notifications/  mobile_notification_channels.dart（尚未接入）
```

`lib/mobile/` 以外的接入點（之後挑選修改時只需要這三個檔案）：

- `lib/screens/main_screen.dart`：手機分支改用 `MobileFeedScope` → `AlertTabLinker` → `MobileShell`，地圖上的手機疊加層改成 `LiveOverlay`，刪除舊的手機按鈕方法。非手機分支沒有改動。
- `lib/widgets/ui/settings_page.dart`：通知設定區加一個「收到預警時切換到『即時』頁」的設定項，只在手機版面顯示。
- `lib/widgets/ui/mobile_sections.dart`：刪除。

### 重點行為

- **地圖只有一個實例**，放在「即時」分頁。切到其他分頁時用 `Offstage` 隱藏，並用 `TickerMode` 暫停動畫；氣象分頁開啟氣象地圖時，重用同一個地圖。
- **狀態拆分**：`ActiveAlertsModel` = 進行中的 EEW，加上進行中（pinned）的海嘯警報和注意報，依嚴重程度排序；`ReportFeedModel` = 目錄、情報電文（含火山）、海嘯情報、24 小時內結束的 EEW，依時間排序。兩者只在自己的內容或版本改變時才通知。即時分頁用 `context.select<ActiveAlertsModel>`，情報分頁用 `context.select<ReportFeedModel>`，有測試確認預警更新不會讓情報列表重繪，反之亦然。
- **即時分頁**：
  - 地圖在所有狀態下都看得到。左上是連線狀態（點開是原本的來源狀態對話框），左側常駐測站卡，右上常駐資訊輪播（海嘯、火山、長週期、CMT、地震檢出等原本的右側面板，以 170 寬原尺寸顯示，不用 FittedBox 縮小；沒內容時隱藏），右下是「查看歷史」和「回到中心」。
  - 有預警時：底部一張預警卡，顯示最大震度、地點、規模、深度、時刻，右側是 S 波倒數秒數和本地預估。多個預警左右切換，最嚴重的在第一頁，更嚴重的新預警會跳回第一頁。
  - 往上滑卡片（或點標題列）展開詳情，最多約佔可用高度的 55%；往下滑或再點一次收起。警報級和本地強震不會自動蓋住地圖。
  - 卡片文字重用 `MobileEewCardPresentation`（Android 應用外預警卡片用的同一套），本地預估用現有的原生函式，倒數用 `QuakeProvider.unifiedSCountdown`。
- **情報分頁**：時間排序的列表，用篩選標籤切換來源（全部、預警記錄、情報、海嘯、火山、CENC、JMA、CWA、USGS 等，只顯示有資料的來源）。篩選只影響這個畫面，不會改全域的來源設定。點一條進入詳情頁。
- **詳情頁不建立地圖**。「在即時地圖中查看」會切到即時分頁，並用 `MapStateProvider.selectHistoryEvent` 聚焦該事件；「生成事件圖」開啟現有的 `EventRenderPage`（靜態圖）。
- **分頁聯動**：新情報只在情報圖示上加紅點和數字，看到情報分頁時清零。新預警依設定處理：預設警報級自動切到即時分頁，預報級顯示頂部橫幅（點擊後切換，預警結束後消失）；也可以設成「全部自動切換」或「只顯示橫幅」。

## 二、驗證結果

**單元測試和 widget 測試**：`flutter test test/mobile` 共 25 個通過（另有 7 個截圖測試平常會跳過）。涵蓋：

- 外殼：4 個分頁、地圖只建立一次、隱藏時 TickerMode 關閉、返回鍵回到即時分頁、紅點。
- 狀態：分類與排序、只在內容改變時通知、未讀數。
- 情報：篩選、詳情頁、在地圖中查看。
- 即時：平時（測站和資訊面板常駐）、預報卡在底部、多事件滑動、警報也維持底部卡、上滑展開不超過半屏、下滑和按鈕收起、本地強震不自動展開、更嚴重的預警搶到第一頁、海嘯警報、預警結束後畫面恢復安靜、橫向短螢幕展開不溢出。
- 聯動：自動切換和橫幅、三種設定、新情報不打斷使用者、通知頻道分類。

**靜態分析**：`flutter analyze lib` 的錯誤數和改版前一樣（7 個，都在 `lib/services/debug/map_aux_trace.dart`，原本就有）。`lib/mobile` 沒有任何問題。

**CI**：
- 第 1 步（未修改的程式碼）：Android 和 iOS 都成功。Android APK 約 162 MB，三個 ABI 的 Rust 核心都在。
- 推到第 5 步的版本：iOS 成功。Android 的結果請看 Actions 頁面。
- 最後一次推送的結果也請看 Actions 頁面。

**截圖**（`docs/mobile-redesign/screenshots/`，390×844 @3x）：

| 檔案 | 情境 |
|---|---|
| `1_live_calm.png` | 平時 |
| `2_live_forecast_multi.png` | 預報級，兩個事件 |
| `3_live_warning.png` | 大地震，有多報預警（JMA 警報，另有一個預報級事件） |
| `3b_live_warning_details.png` | 同上，卡片往上滑展開詳情 |
| `4_live_tsunami_warning.png` | 大海嘯警報 |
| `5_reports_list.png` | 只有情報、沒有預警 |
| `6_report_detail.png` | 情報詳情 |
| `7_banner_on_reports.png` | 正在看情報時收到預報級預警 |

截圖用的是真實的顯示程式碼和 App 字型，事件資料是手寫的接近真實的樣本。**地圖是深色佔位圖**，因為 MapLibre 需要真機。左側測站卡是真實的 `StationDashboard`（沒有資料所以顯示「--」）；**右上「地震檢出」是示意框**，因為真實的資訊輪播在 `main_screen` 裡依賴即時服務，測試環境建不出來。時間顯示為 UTC+0，因為測試環境的系統時區是 UTC。重新產生的方法：`RQ_SCREENSHOTS=1 flutter test --update-goldens test/mobile/screenshots/mobile_screenshots_test.dart`。

**桌面版**：`main_screen.dart` 的改動都在 `isPhone` 分支裡，非手機時的條件結果和原本相同；`settings_page.dart` 的新設定項只在手機版面出現。**但沒有實際在 Windows 上執行確認。**

## 三、還沒做的部分

1. **`.rqreplay` 回放測試沒有做**：倉庫裡沒有回放檔，這個雲端環境也沒有 Android 模擬器。請用 CI 產出的 APK 在真機上回放三種情境（多報預警的大地震、只有情報的事件、海嘯警報）。
2. **真機與 Windows 實機沒有跑過**：只有編譯通過和 widget 測試。需要在真機確認的項目：地圖暫停或恢復、橫幅位置、瀏海和手勢列的安全區域、Android 返回鍵、氣象分頁的地圖切換。
3. **通知頻道沒有接入**（見第四節第 1 點）。
4. **iOS Time Sensitive 和 Critical Alerts 都沒做**：Time Sensitive 需要 entitlement 和付費帳號的 provisioning profile；Critical Alerts 需要另外向 Apple 申請。目前只在頻道定義裡寫好了 `InterruptionLevel.timeSensitive`。
5. **詳情頁沒有內嵌靜態圖**：評估結果是 `EventRenderPage` 是 1600×900 的海報工作區，自帶 FlutterMap 和底圖瓦片，每次開詳情頁都在背景渲染一次太重，所以改成「生成事件圖」按鈕。
6. 聲音和震動沿用現有的通知與語音流程，這次沒有改。

## 四、需要專案負責人決定的事

1. **通知頻道接入**：發送通知在 `lib/services/background_service.dart` 的 `_show`，目前固定使用 `rhythmquake_background` 頻道。要接入的話，請在那裡（或 Codex 重構後的對應位置）：
   - 初始化時，對 `MobileNotificationChannel.values` 逐一呼叫 `createNotificationChannel(c.androidChannel)`；
   - 發送時，改用 `MobileNotificationChannel.forEvent(event).androidDetails()` 和 `.darwinDetails`，海嘯則用 `forTsunamiGrade(grade)`。

   要我做、交給 Codex 做，還是等它的重構完成再接？
2. **分類規則**（目前的實作，請確認）：
   - 海嘯：大海嘯警報和海嘯警報算警報級，海嘯注意報算預報級，海嘯預報和情報只進情報列表。
   - 結束的 EEW 在情報列表保留 24 小時。
3. **即時分頁不再顯示地震情報卡片**（震度速報、火山情報等），這些只出現在情報分頁。這是規格要求的，但和原本的手機行為不同，請確認。
4. **排序規則放在 Dart**：預警依等級排序、情報依時間排序，目前寫在 UI 層。AGENTS.md 要求業務策略遷到 Rust。現有的 `NativeMobileEewPopup.select`（應用外卡片選哪一個）和 `internationalListOrder`（桌面列表的海嘯和目錄排序）可以考慮統一給手機端使用。
5. **自動切換的設定是手機專用的新設定**，沒有重用桌面版的「focus」（那個是把視窗帶到前景，而且預設關閉）。

## 五、其他注意事項

- **`android/app/build.gradle.kts` 把 `lib/utils/fe_regions.dart` 列為 Rust 編譯的輸入檔**。如果之後刪掉這個檔案，Gradle 會因為找不到輸入檔而失敗，屆時要從 `inputs.file(...)` 移除。這次沒有改。
- 快照的根目錄沒有 `build_linux_edition.sh`、`.gitignore` 等檔案（不在這次還原的清單內），所以 `.github/workflows/linux-build.yml` 在這個分支上手動觸發會失敗。
- 快照的 `test/` 只有 3 個檔案（main 上有 1286 個），所以沒辦法在這個分支跑完整的測試套件。
- `AlertModule` 的 `layoutBuilder` 參數和 `EqlistPanel` 的 `embedded` 參數現在手機端已經不用了，但它們屬於桌面共用元件，所以沒有刪。
