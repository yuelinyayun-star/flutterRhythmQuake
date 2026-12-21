# 交給 Codex：預警與情報相關的 Rust／Dart 修改

這份文件交給 Codex 合併。之所以由 Codex 處理，是因為修改落在 `native/`、`lib/services/` 這些 Codex 正在重構的範圍，這個分支不直接改，只附上修改檔。

- **基準**：分支 `claude/mobile-ui-redesign`，commit `52f5625` 之後的樹，也就是 `native/` 和 `lib/` 與 `mobile-redesign` 的 `d700dad` 相同。
- **套用方式**：在基準上執行 `git apply --check` 已確認兩個修改檔都能乾淨套用。如果重構後的位置變了，請照下面的規格移植，不必強套修改檔。
- **使用者已確認**：兩項修改都會改變桌面行為，使用者已經同意。

| 檔案 | 內容 |
|---|---|
| `01-eew-information-gate.patch` | 預警源與情報源配對加上「同一地震」篩選 |
| `02-eew-lifetime.patch` | 預警退場規則：取消報 180 秒、深發地震至少 400 秒 |

---

## 01：預警源與情報源配對的「同一地震」篩選

### 目的

預警還生效時，只有「和某個生效中的預警配對，而且是同一個地震」的情報，才觸發桌面鏡頭聚焦和手機切換到情報畫面。

原本只檢查來源有沒有配對，所以以下這些也會被放行：
- 舊地震的修訂；
- 外國地震；
- USGS 全球任一筆更新。

使用者要求：
- 不比對事件編號，因為各 API 的編號前綴不同；
- 改用時間加距離判斷。

### 規格

**輸入**：`NativeCameraFocus.prepare({'op':'eewInformationFocus', ...})`

| 欄位 | 內容 |
|---|---|
| `eews` | **取代原本的 `eewSources`**。每個生效中、未取消的預警一筆：`{source, originUs, lat, lng}` |
| `reports[]` | 原有欄位，加上 `originUs`、`lat`、`lng` |

`originUs` 是發震時刻的絕對時間（微秒）：
- 用 `QuakeTime.unifiedInstantUtc(event)` 計算，等同 Rust 的 `instant(e, "originTime")`，也就是先減掉 `timeZone`；
- 沒有 `originTime` 時為 `null`。

**放行條件**（全部符合才算候選）：

1. 不是取消報，也不是 JMA LPGM（原有）。
2. 來源配對（原有表，不變）：

   | 情報來源 | 配對的預警 |
   |---|---|
   | `jmaEqlist`、`p2pJmaEqlist` | `jmaEew` |
   | `cwaEqlist` | `cwaEew` |
   | `kmaEqlist` | `kmaEew` |
   | `cencEqlist` | `ceaEew`、`scEew`、`cqEew`、`fjEew` |
   | `usgsEqlist` | `sa` |

3. **新增：同一地震**。至少要有一個配對來源的預警符合：
   - `report.originUs` 和 `eew.originUs` 都存在，而且相差不超過 60 秒（`EEW_INFORMATION_MAX_ORIGIN_GAP_US = 60_000_000`）。任一邊缺少就不放行。
   - 兩邊都有合法座標（`lat` 為有限值且絕對值不超過 90、`lng` 為有限值）時，大圓距離不超過 150 km（`EEW_INFORMATION_MAX_DISTANCE_KM = 150`，地球半徑 6371 km）。
   - 任一邊沒有座標時只看時間。例如 JMA 震度速報沒有震源。
4. JMA 排除「遠地噴火に関する情報」「その他の情報」（原有）。

**選擇和輸出不變**：
- 候選中取 `time` 最新的一份；
- 輸出 `{index, holdMs}`：速報類 3000，其他 6500；
- 沒有候選時輸出 `null`。

### 修改的檔案

| 檔案 | 改動 |
|---|---|
| `native/station_core/src/camera_focus.rs` | 新增 `eew_information_pairs`、`same_earthquake`、`great_circle_km` 和兩個常數；`eew_information_focus` 改讀 `eews`；新增 3 個測試 |
| `lib/services/native_camera_focus_portable.dart` | 非 Windows 平台的對照實作，同樣的常數和判斷 |
| `lib/widgets/map/eew_information_focus.dart` | 呼叫端改送 `eews` 和各情報的 `originUs`、`lat`、`lng` |
| `test/handoff/eew_information_gate_test.dart` | Dart 對照實作的測試，案例和 Rust 相同。合併時請移到你們的測試目錄 |

### 驗證（在這個環境做的）

- **Rust**：`cargo test --lib camera_focus` 共 12 項全部通過，包含新增的 3 項：
  - `information_needs_a_paired_live_eew_of_the_same_earthquake`：同一地震放行；未配對來源、他處同時刻、舊地震修訂、缺發震時刻都不放行。
  - `gate_boundaries_and_reports_without_coordinates`：60 秒、61 秒的邊界；沒有座標只看時間；外國地震不放行；149 km、151 km 的邊界。
  - `several_live_eews_and_latest_report_wins`：多個預警同時生效；同時刻的阿拉斯加 USGS 被擋下；`holdMs` 不變。
- **Dart**：`flutter test test/handoff/eew_information_gate_test.dart` 3 項通過；三個檔案 `flutter analyze` 沒有問題。
- **沒有驗證的部分**：
  - Windows 的 FFI 實際呼叫路徑。這個環境是 Linux；Windows 生產環境走 `native_camera_focus_io.dart` 的 Rust FFI，輸入是同一份 JSON。
  - 實際報文。請用桌面的實際入口，加上大地震回放（JMA、CWA、CENC 各一）確認聚焦行為。

### 注意

- 編譯 Rust 測試時，這個分支缺少 `test/fixtures/`。我暫時從 `origin/main` 取回 fixtures，並給另外 11 個 main 也沒有的 fixture 放了空的佔位檔，**這些都沒有提交**。
  - 套用前的基準本身就有 16 個測試因 fixture 不符而失敗；
  - 套用 01 之後沒有新增任何失敗。
- 60 秒、150 km 是先定的值。請用實際報文確認：預警早期的發震時刻和震源誤差，以及各來源情報的發震時刻定義。例如 JMA 震度速報給的是檢測時刻。

---

## 02：預警退場規則

### 目的

以我們現有的規則為主，再加入 EQMonitor 的兩點：
- 取消報顯示太短，使用者看不到「已取消」；
- 深發地震的有感範圍廣，應該留久一點。

### 規格

| 情況 | 原本 | 改成 |
|---|---|---|
| 取消報（從收到時起算） | 20 秒 | **180 秒** |
| 深度 ≥150 km（從發震時刻起算） | 照規模計算 | **至少 400 秒**；照規模算出的時間更長時，用照規模算的 |
| 其他情況 | max(M, 3 或警報時 6) × 60 | 不變 |

`timeout()` 和 `duration()` 原本的計算方式不同，這次維持各自原本的方式：
- `timeout()`：`ceil(max(M, min) × 60)`
- `duration()`：`ceil(max(M, min)) × 60`

深發地震的下限兩者都套用。

### 修改的檔案

| 檔案 | 改動 |
|---|---|
| `native/station_core/src/unified_event_policy.rs` | 新增常數 `EEW_CANCELED_DISPLAY_SECONDS`、`EEW_DEEP_MIN_DISPLAY_SECONDS`、`EEW_DEEP_DEPTH_KM` 和 `eew_deep_floor()`；`timeout()` 和 `duration()` 的 EEW 分支套用；新增測試 `eew_lifetime_tests::canceled_and_deep_eew_lifetimes` |
| `lib/models/eew_display_duration.dart` | `eewDisplayDuration()`，對應 Rust 的 `duration()`；同名的 Dart 常數 |
| `lib/providers/quake_provider.dart` | `ActiveEewEvent.timeoutSeconds`，對應 Rust 的 `timeout()` |

兩個檔案（`unified_event_policy.rs`、`quake_provider.dart`）原本是 CRLF 換行，修改檔保留了 CRLF。

### 驗證

- **Rust**：新增的測試通過，涵蓋淺層 M5、M7.2 警報、取消報，以及深度 150 km、149.9 km、400 km、500 km 加 M7.5。
- **Dart**：`flutter analyze` 的問題數和修改前相同，都是原本就有的 40 項，沒有新增。
- **需要 Codex 處理：有 3 個存檔回放測試因為這個改動而失敗**，都在 `saved_replay_tests.rs`：
  - `linked_snapshot_is_strictly_anchored_and_expires_each_window`
  - `indexed_station_replay_projects_one_clock_and_merges_file_tokens`
  - `legacy_import_local_preview_is_read_only_and_checks_index_window`

  原因：測試的 `linked_report` 把所有合成報文設成取消報，用來得到很短的回放時窗（註解寫「last + 30 s」）。`saved_replay.rs` 用 `duration()` 計算回放結束時間，取消報變成 180 秒後，時窗跟著變長。

  請擇一處理：
  - **回放和即時一致**：照新規則重算這些測試的預期值；
  - **回放保留原本的短時窗**：回放計算改用獨立常數。

  我傾向前者，但這會改變存檔回放的時窗長度，請你們判斷。
- **其他可能也寫死了 20 秒的地方**：Dart 的 `lib/services/` 裡還有用到 `eewDisplayDuration` 的回放和收集程式（`history_replay.dart`、`replay_collector.dart`），會自動跟著改。main 上的完整測試套件可能還有寫死 20 秒的斷言，這個分支只有 3 個測試檔，沒辦法確認。
- **深度不明的表示方式**：如果某個來源把不明深度寫成很大的值，會誤套深發規則。請確認各來源的寫法。

---

## 03、04：只有說明，沒有修改檔

### 03：各情報源直接輸出「片段種類」

情報合併照 KEVi 的方式：同一事件的多份電文合成一個地震，每份電文是一個「片段」。各來源需要輸出共通的片段種類：

> 速報／震源／震源・震度／更新／長周期／取消／訂正

- 手機端第一步會在 UI 層用 `UnifiedQuakeData` 現有欄位推斷：`source`、`eventId`、`isCanceled`、`titleText`、`reportNumText`、`sourcePayload` 的 issue 類型等。
- 推斷不準的來源，請在轉換層（`quake_event_adapter.dart`，或重構後的 Rust 轉換）直接輸出片段種類。
- JMA 的對照表見 `ARCHITECTURE_PLAN.md` 第 5-2 節；其他來源的方向見 5-3 節，要照原始報文逐一確認。

### 04：其他情報用統一的列表項目格式

巨大地震注意（南海トラフ臨時情報、北海道・三陸沖後発地震注意情報）、地震の活動状況等、火山情報這類情報：
- 要在桌面和手機的情報列表都顯示；
- 點進去開單獨的詳細頁，不上地圖。

需要轉換層輸出統一的列表項目，至少包含：類型、標題、發布時間、等級（如果有）、取消狀態、詳細內容。現有的來源在 `lib/services/sources/jma_megaquake_advisory_service.dart` 等。
