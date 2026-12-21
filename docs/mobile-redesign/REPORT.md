# 手機端改版：目前狀態

## 目前狀態

- **兩輪 UI 改版都已撤回**（commit `d30b1ff`）：
  - `lib/` 和 `test/` 現在和還原基準 `d700dad` 完全相同；
  - 手機 UI 回到原本的樣子。
- **架構拆分**照 [`ARCHITECTURE_PLAN.md`](ARCHITECTURE_PLAN.md) 第九節實作中，進度見下面「實作進度」。

## 實作進度（第九節）

| 步驟 | 狀態 | 檔案 |
|---|---|---|
| 1 A 預警層 | 完成 | `lib/state/active_alerts.dart`、`active_alerts_selector.dart` |
| 2 B、C 情報 | 完成（JMA 片段種類；其他來源用 reviewType 粗分） | `lib/state/earthquake_information.dart` |
| 3 D 海嘯＋切換器 | 完成 | `lib/state/tsunami_state.dart`、`seismic_view_controller.dart`、`shake_detection_state.dart` |
| 4 ①②③ 三個畫面 | 完成（只有手機） | `lib/state/seismic_feed.dart`、`lib/widgets/ui/mobile_seismic_views.dart`、`main_screen.dart` 的 `_buildPhoneOverlays` |
| 5 浮窗 UI 主卡 | 完成 | `lib/widgets/ui/mobile_eew_live_card.dart` |
| 6 地圖由畫面驅動 | **部分** | 見下面「還沒做的」 |
| 7 其他情報列表和詳細頁 | 完成（桌面和手機） | `lib/state/other_information.dart`、`lib/widgets/ui/other_information_list.dart`、`EqlistPanel(otherInformation:)` |

**怎麼接起來的**：
- `SeismicFeed`（只有手機建立）聽 `QuakeProvider`（`unifiedMapRevision`、海嘯兩個 listenable、`historyListenable`）、`StationEventTracker.currentNiedEvent`（搖晃檢測）和其他情報列表，餵給 A～E，每秒 tick 一次。
- 主卡選擇沿用浮窗的 Rust 規則（`nativeActiveAlertSelector`，iOS 用 portable 規則）；本地預估和 S 波倒數跟浮窗 host 算法一樣。
- ② 選中的地震寫進 `MapStateProvider.selectHistoryEvent`（地圖就顯示那個地震）；離開 ② 只清掉 feed 自己選的。使用者在列表點的地震算「手動選擇」（C 的第 3 條）。
- 地圖寫入都放到 microtask，不會在 provider 通知或 build 裡面改另一個 provider。
- 桌面：`AlertModule(informationOnly:)`、`MobileSeismicOverlays(topInset:)`、`MobileEventListLayout(initiallyExpanded:)` 都是新參數，預設值是原本的行為；桌面只多了 `EqlistPanel` 上方的「其他情報」列（你同意的範圍）。

**還沒做的**：
- **多震央標籤、最終報變淡（地圖上）**：要改 `quake_map_view.dart` 的預警震央圖層。卡片上已經有編號和變淡，地圖上還沒有。
- **① 不畫情報、② 不畫預警、③ 只畫海嘯**：目前三個畫面共用地圖，圖層沒有依畫面過濾（同樣在 `quake_map_view.dart`）。主地圖上的海嘯側欄和海岸線上色在手機也還在。
- **① 的搖晃檢測卡**：`AlertModule` 的震源推定卡（sourceUnified）在 ① 沒有顯示；切換規則已經接 NIED，KMA/TREM/P-Alert 還沒接。NIED `maxShindo` 對應 KEVi 等級：<0 weaker、0 weak、1–2 medium、3–4 strong、≥5 stronger。
- **側欄拆分**：`_buildRightInfoDrawer` 還是整個放在 ① 和 ②，還沒拆成「本地預估在 ①／CMT、LPGM 在 ②／海嘯在 ③」。
- **② 的「查看海嘯」入口**：② 還沒有；① 的海嘯提示可以點進 ③。
- **其他情報**：只有巨大地震注意（定例解説不列）和火山；「活動状況」等還沒有資料來源。
- **切換開關設定頁**（規則 15）：`SeismicViewSettings` 有欄位，設定頁還沒接。
- **其他來源的情報配對**：等 Codex 合併 patch 01 之後，把 `isPairedWithLiveEew` 的 `admittedSources` 換成全部配對。

**驗證**：
- `flutter test --no-pub test/state test/widgets`：36 個全過（狀態層 32、主卡滑動和 8 秒回主卡 2、其他情報 2）。CI 的 Android 工作流程也會跑這兩個資料夾。
- `flutter analyze`：新檔案沒有問題；整個 `lib` 的 issue 數和改之前一樣（原本就有的 `services/debug` 錯誤是本機套件版本造成的）。
- **還沒有在手機上實機跑過**，打包交給 CI（Android／iOS build）。

## 保留的注意事項

- **CI**：
  - `android-build.yml` 會先把 lockfile 裡的 `pub.flutter-io.cn` 改寫成官方來源，再用 `--enforce-lockfile` 取得套件。
  - 產物名稱是 `rhythmquake-android-<edition>`。
  - 撤回時已一併拿掉手機 UI 測試步驟。
- **Gradle 依賴的 Dart 檔**：`android/app/build.gradle.kts` 把 `lib/utils/fe_regions.dart` 和 `assets/travel_times.json` 列為 Rust 編譯的輸入檔。刪除或改名前，要先改 `inputs.file(...)`。這次沒有改。
- **linux-build.yml 不能用**：這個分支的根目錄沒有 `build_linux_edition.sh`，所以這個工作流程手動觸發會失敗。
- **測試很少**：`test/` 只有 3 個檔案，沒辦法跑完整測試套件。
- **通知頻道的構想**：
  - Android 頻道分為「緊急預警／地震情報／海嘯與火山／系統狀態」；
  - iOS 用 Time Sensitive。Critical Alerts 需要另外向 Apple 申請。
  - 發送通知的程式在 `lib/services/background_service.dart` 的 `_show`，屬於目前不能動的範圍，要等 Codex 重構完成，或交給 Codex 處理。
