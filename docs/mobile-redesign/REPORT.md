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
| 6 地圖由畫面驅動 | 完成（只有手機） | `lib/state/seismic_map_scope.dart`、`quake_map_view.dart`、`unified_event_wave_layers.dart` |
| 7 其他情報列表和詳細頁 | 完成（桌面和手機） | `lib/state/other_information.dart`、`lib/widgets/ui/other_information_list.dart`、`EqlistPanel(otherInformation:)` |

**怎麼接起來的**：
- `SeismicFeed`（只有手機建立）聽 `QuakeProvider`（`unifiedMapRevision`、海嘯兩個 listenable、`historyListenable`）、`StationEventTracker.currentNiedEvent`（搖晃檢測）和其他情報列表，餵給 A～E，每秒 tick 一次。
- 主卡選擇沿用浮窗的 Rust 規則（`nativeActiveAlertSelector`，iOS 用 portable 規則）；本地預估和 S 波倒數跟浮窗 host 算法一樣。
- ② 選中的地震寫進 `MapStateProvider.selectHistoryEvent`（地圖就顯示那個地震）；離開 ② 只清掉 feed 自己選的。使用者在列表點的地震算「手動選擇」（C 的第 3 條）。
- 地圖寫入都放到 microtask，不會在 provider 通知或 build 裡面改另一個 provider。
- 桌面：`AlertModule(informationOnly:)`、`MobileSeismicOverlays(topInset:)`、`MobileEventListLayout(initiallyExpanded:)` 都是新參數，預設值是原本的行為；桌面只多了 `EqlistPanel` 上方的「其他情報」列（你同意的範圍）。

**第二輪補完（原本「還沒做的」）**：
- **地圖跟著畫面**：`SeismicFeed` 發布 `seismicMapScope`（桌面是 null，全部照舊）。
  - ① 只畫預警和測站（含 P-Alert 推定、震源推定）；② 只畫選中的地震（情報填色、CMT、ShakeMap、DYFI、CENC IR、歷史標記）；③ 只畫海嘯。火山除了 ③ 都畫。
  - 圖層用 `Visibility(maintainState: true)` 隱藏，切回來不會重建狀態。
  - 兩條以上預警時，震央旁邊有固定編號；最終報和取消報變淡。
  - 鏡頭：② 原本就以選中地震優先；③ 對準海嘯報的震央（縮放 5）；切換畫面時重新跑一次鏡頭規則。
- **① 的搖晃檢測卡**：`AlertModule(sourceEstimationOnly:)` 只顯示震源推定卡，放在預警主卡上方。
- **其他測站網**：地圖把 KMA、TREM、P-Alert 正在偵測的點數發布給 `SeismicFeed`（`stationShakeDetections`，只有手機）。沒有等級資料，所以一律算 medium；點數變多算區域擴大，不切換。
- **右側資訊欄拆分**：① 本地預估、NIED 偵測、S-net；② CMT、火山、LPGM、巨大地震注意；海嘯頁由 ③ 取代。手機原本「打開側欄常駐」關閉時不顯示，這個沒改。
- **② 的「查看海嘯」**：海嘯報生效時，② 左上角有入口。目前不判斷是不是同一個地震。
- **切換開關設定頁**：設定 → 進階 → 界面行為，手機多四個開關（預警、搖晃、情報、海嘯）。關閉後只顯示提醒點。存在 SharedPreferences。

**仍然沒做的**：
- 「活動状況」等其他情報沒有資料來源。
- 預警期間只放行 JMA 情報；等 Codex 合併 patch 01 後再放行其他機構。
- patch 02、情報來源輸出片段種類、其他情報統一格式：交給 Codex（見 `codex-handoff/HANDOFF.md`）。

**驗證**：
- `flutter test --no-pub test/state test/widgets`：40 個全過（狀態層 32、地圖範圍 4、主卡滑動和 8 秒回主卡 2、其他情報 2）。CI 的 Android 工作流程也會跑這兩個資料夾。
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
