# 預警／地震情報列表／地震情報：拆分架構規劃（草案）

> 這份文件只規劃架構，不改 UI。UI 一律沿用現有的：
> - 統一 UI 預警卡片＋地震情報列表的組合；
> - 單獨顯示時用 Android 彈出浮窗那套 UI；
> - 海嘯用地震列表裡現有的海嘯卡改造。
>
> 實作前請先確認第八節的問題。

## 〇、參考來源說明

| 參考 | 實際內容 | 這次用到的部分 |
|---|---|---|
| ingen084/kyoshin-monitor-observation-points | 只有強震モニタ觀測點的資料和打包工具（C#），**沒有任何情報顯示或切換邏輯** | 無 |
| ingen084/KyoshinEewViewerIngen（KEVi，同一位作者的主程式） | 情報「什麼時候顯示、怎麼切換」的邏輯都在這裡 | 第三、四節的拆分方式和切換規則 |
| YumNumm/EQMonitor（eqm，Flutter） | 首頁是地圖加一張可拖曳的底部面板：上面依序疊預警卡，下面是地震履歷列表；詳情是獨立頁面，自帶地圖 | 預警存活規則、「預警卡疊在列表上方」的組合方式 |
| NERV | 閉源，看不到程式碼 | 只能參考公開行為：預警時地圖保持可見、卡片在地圖上 |

所以「情報的顯示與切換邏輯」改為參考 KEVi，並非 kyoshin-monitor-observation-points。

## 一、現在混在一起的地方

| 位置 | 混了什麼 |
|---|---|
| `QuakeProvider._unifiedEvents` | EEW（`isEew`）和各種情報放在同一個串列：JMA 情報、火山、CENC、WHEWS 報告等 |
| `QuakeProvider.unifiedDisplayEvents` | 再把使用者選中的歷史情報（`historyInfoDisplayEvent`）、ShakeMap、DYFI 插進同一串 |
| `_currentUnifiedIndex`、`_unifiedCarouselIndices`、`mobileEewCarousel` | 輪播索引同時指向 EEW 和情報，所以要用 `eewOnly` 這類旗標過濾 |
| `mobileEewDisplayEvent`、`mobileCameraDisplayEvent`、`setMobileCameraInfoFocus`、`setCameraSourceFocus` | 「卡片顯示哪一個」和「地圖鏡頭跟哪一個」互相牽動，鏡頭策略會反過來決定卡片 |
| `AlertModule._buildStackedUnifiedView` | 同一個元件依序排 EEW 和情報頁，每 5 秒翻頁 |
| `EqlistPanel` | 列表本身是乾淨的（`historyBySource`），但點選後走 `selectHistoryEvent`，把情報塞回上面那串統一事件 |
| `main_screen._buildRightInfoDrawer` | 把各種資訊頁放進同一個輪播：本地預估、CMT、火山、LPGM、巨大地震注意、NIED、S-net、海嘯 |

結果是：
- 「現在有沒有預警」「列表有哪些地震」「地圖正在畫哪一個情報」這三件事，沒有各自的狀態來源；
- 任何一個變動，都要靠旗標和索引去避開另外兩個。

## 二、目標：分成三層，加一個切換器

```
                 ┌──────────────── 資料來源（現有，不動） ────────────────┐
                 │  ForegroundFeedBindings / WHEWS / JMA / CENC / USGS…    │
                 └──────────┬───────────────────┬──────────────┬──────────┘
                            │                   │              │
                  isEew / 搖晃檢測             情報電文         海嘯電文
                            ▼                   ▼              ▼
             ┌──────────────────┐  ┌─────────────────────┐  ┌──────────────┐
             │ A. 預警層         │  │ B. 地震事件庫         │  │ D. 海嘯層     │
             │ ActiveAlerts      │  │ EarthquakeEvents     │  │ TsunamiState │
             │ 只放「還活著」的   │  │ 依事件 ID 分組，     │  │ 目前生效的   │
             │ EEW 和搖晃檢測     │  │ 每組有多份電文；     │  │ 海嘯報       │
             │                    │  │ 永遠不放 EEW         │  │              │
             └─────────┬─────────┘  └──────────┬──────────┘  └──────┬───────┘
                       │                       │                    │
                       │            ┌──────────▼──────────┐         │
                       │            │ C. 情報顯示           │         │
                       │            │ SelectedEarthquake   │         │
                       │            │ 地圖正在畫哪一個事件   │         │
                       │            └──────────┬──────────┘         │
                       ▼                       ▼                    ▼
             ┌───────────────────────────────────────────────────────────┐
             │ E. 顯示模式切換器 DisplayModeController                     │
             │ 模式：即時（預警）／情報／海嘯                               │
             │ 由事件觸發切換，每一種觸發都有自己的開關                      │
             └──────────────────────────┬────────────────────────────────┘
                                        ▼
             ┌───────────────────────────────────────────────────────────┐
             │ F. 一張共用地圖：圖層和鏡頭由目前的模式提供                    │
             └───────────────────────────────────────────────────────────┘
```

### A. 預警層 `ActiveAlerts`（EEW＋搖晃檢測）

- **內容**：只放目前還有效的 EEW。每個事件只留最新一報，另外記下報數和最終報旗標。搖晃檢測放在同一層的另一個欄位。
- **退場規則**：照 EQMonitor 的 `checkMarkAsEventEnded`，數字可再調：
  - 收到最後一報超過 1 小時：結束。
  - 取消報：收到後 180 秒結束。
  - 顯示時窗，從發震時刻（或到達時刻）起算：
    - M≥6 或警報：360 秒；
    - 深度 <150 km 或深度不明：250 秒；
    - 其他：400 秒。
  - 時窗過後：
    - 非最終報：直接結束；
    - 最終報：收到後 30 秒結束。
- **排序**：
  - 警報優先，其次最大預估震度，最後是時間；
  - 現有的 `NativeMobileEewPopup.select` 已經有一套選擇規則，可以統一成同一個來源。
- **結束的 EEW 直接消失**，不轉進情報列表，也不做「預警記錄」。
- **這一層的消費者**：
  - 統一 UI 預警卡片（組合模式）；
  - 彈出浮窗（`MobileEewCardHost`）；
  - 通知和語音（現有流程不動）；
  - 切換器。

### B. 地震事件庫 `EarthquakeEvents`（＝地震情報列表）

- **單位**：一個地震（事件 ID）。不是一份電文。
- **分組方式**：照 KEVi 的 `EarthquakeWatchService`，同一事件 ID 的電文合併成一個 `EarthquakeEvent`：
  - 內有多份電文：震度速報、震源、震源・震度、各地震度、長週期地震動、訂正、取消。
  - 新事件插到最前面；
  - 舊事件來了新電文，就更新那一組，並標記「剛更新」。
- **沒有事件 ID 的來源**：例如部分國際目錄，沿用現有的 `_matchingHistoryInformation` 比對規則（來源、時間、位置）當作分組鍵。
- **列表 UI**：直接用現有的 `EqlistPanel`／`_EqCard` 的行樣式。
- **不放進來的東西**：
  - EEW（不論是否已結束）；
  - ShakeMap／DYFI 這類附屬產品：掛在所屬事件底下當附件，不再當成獨立的一列。

### C. 情報顯示 `SelectedEarthquake`（地圖上畫的那一個）

只存一個值：目前選中的事件 ID。選擇規則照 KEVi 的 `EarthquakeSeries`：

1. 啟動時，或切換資料來源後，選列表第一個（最新的）。
2. 任何事件有新電文（新事件或更新）時，自動選中那個事件，並畫到地圖上。
3. 使用者在列表點別的事件，就選那個；直到下一筆新電文進來，才再被規則 2 帶走。
   - 這一點可以再加一個「手動選擇後鎖定 N 分鐘」的設定。
4. 選中的事件被取消報作廢時，回到規則 1。

地圖要畫的內容（震央、各地震度、長週期、ShakeMap 附件）都從選中的那一個 `EarthquakeEvent` 取。它和預警層、輪播完全無關。

### D. 海嘯層 `TsunamiState`

- **狀態**：目前已經有獨立入口（`_handleTsunamiEvent`），也有現成的 UI（`JmaTsunamiListCard`）。只需要把「目前生效的海嘯報」整理成單一狀態：等級、區域、更新時間。
- **對切換器的觸發**：照 KEVi，**發布、升級、更新**時觸發；**降級、解除**時不觸發。

### E. 顯示模式切換器 `DisplayModeController`

KEVi 的做法：每一種系列（即時、地震情報、海嘯）是獨立的分頁，由「事件觸發 → 切換動作」來切換分頁，每一種觸發都有自己的設定開關。對應到我們：

| 觸發事件 | 切到 | 設定開關（建議預設） |
|---|---|---|
| 預警第一報 | 即時（預警） | 開 |
| 搖晃檢測 | 即時 | 開 |
| 地震情報新增或更新（速報、震源、詳細、震源更新、LPGM） | 情報（同時規則 C-2 選中該事件） | 開 |
| 海嘯發布、升級、更新 | 海嘯 | 開 |
| 海嘯降級、解除 | 不切換 | — |

另外兩條規則：
- **預警期間的保護**：預警層有東西時，情報觸發只更新 C，不把畫面從即時切走。
  - KEVi 本身沒有這條保護，是靠分頁隔開的；我們的組合 UI 同畫面會同時出現，所以要加。
- **預警全部結束後**：自動回到「情報」模式，顯示 C 選中的事件。等於「預設顯示最上面的情報」。

### F. 一張共用地圖

照 KEVi 的 `MapDisplayParameter`：每一種模式各自提供圖層、鏡頭和邊距，地圖只看目前模式的參數，不再由鏡頭策略反推卡片該顯示哪一個。

| 模式 | 地圖內容 |
|---|---|
| 即時 | 測站、P/S 波圓、預警震央，鏡頭照現有策略 |
| 情報 | C 選中事件的震央和各地震度 |
| 海嘯 | 海嘯區域 |

情報模式一定有地圖。

## 三、預警的呈現（UI 不改，只說明資料從哪來）

| 情境 | UI | 資料 |
|---|---|---|
| 組合模式：預警卡在上、地震情報列表在下 | 現有統一 UI 預警卡片＋`EqlistPanel` | 上半部只讀 A，下半部只讀 B，點選時寫 C |
| 單獨顯示預警（例如收起列表、應用外） | 彈出浮窗 UI：`MobileEewCardPresentation.frame()`／`MobileEewCardWindow` | 只讀 A |
| 海嘯 | 現有 `JmaTsunamiListCard` 改造 | 只讀 D |

輪播只在 A 裡面轉，也就是多個預警事件之間：

- 不再有「EEW 和情報混著翻頁」，所以不需要 `eewOnly`、`mobileEewCarousel` 這類旗標；
- 不加左右〈〉箭頭；
- 浮窗目前只顯示一個加 `otherCount`，要改的就是這一點，換成在 A 的多個事件之間輪播；
- 切換方式：自動輪播或滑動手勢，請見第八節第 2 點。

## 四、對應到現有程式碼

| 現有 | 拆分後 |
|---|---|
| `_unifiedEvents` 裡 `isEew == true` 的項目 | A |
| `_unifiedEvents` 裡的情報項目 | B（依事件 ID 分組） |
| `historyBySource`（列表資料） | B 的輸入之一 |
| `selectHistoryEvent`、`_selectedHistoryInfo`、`historyInfoDisplayEvent`、`selectedInformationMapEvent` | C |
| `unifiedDisplayEvents`（把選中情報插進統一串） | 刪除。UI 改成分別讀 A、C |
| `shakeMapInfoDisplayEvent`、`dyfiInfoDisplayEvent` | B 裡事件的附件 |
| `_currentUnifiedIndex`、`_unifiedCarouselIndices`、`configureMobileEewCarousel` | A 自己的輪播索引 |
| `mobileEewDisplayEvent`、`mobileCameraDisplayEvent`、`setMobileCameraInfoFocus` | 刪除。卡片讀 A，鏡頭讀 F |
| `AlertModule._buildStackedUnifiedView`（EEW 加情報頁） | 只排 A；情報由列表和地圖負責 |
| `_buildRightInfoDrawer` 的各頁 | 依性質分配，見下方 |
| `MobileEewCardHost._selected`／`otherCount` | 讀 A 的排序結果，加上輪播 |

`_buildRightInfoDrawer` 各頁的分配：

| 頁面 | 歸屬 | 顯示方式 |
|---|---|---|
| 本地預估 | A | 預警附屬 |
| CMT、LPGM | C | 選中事件的附屬 |
| 海嘯 | D | — |
| 火山、巨大地震注意 | 另立的「其他情報」 | 不進地震事件庫 |
| NIED、S-net | 即時模式的測站資料 | — |

## 五、放在哪裡（AGENTS.md 與禁區）

- AGENTS.md 要求業務邏輯放在 Rust。A 的退場規則、排序，以及 B 的分組，最終都應該在 Rust 核心。
- 但 `lib/services/`、`lib/core/`、`native/` 目前由 Codex 重構中，不能動。
- 因此分兩步：
  1. **這個分支**：在 UI 層新增唯讀的整理器，例如 `lib/providers/feeds/` 或 `lib/state/`。它從現有的 `QuakeProvider` 讀資料，產出 A、B、C、D 和切換器狀態。
     - 不改資料管線，不改桌面行為；
     - 每條規則都有單元測試。
  2. **Codex 重構完成後**：把 A 的退場和排序、B 的分組搬進 Rust，Dart 層只保留轉接。
     - 介面不變，所以 UI 不用再改。
- `QuakeProvider` 現有的統一事件串和輪播先保留給桌面用；手機端改讀新的整理器。
  - 等桌面確認也要拆的時候，再刪舊路徑。

## 六、建議的實作順序（每步一個 commit，可以分開挑選合併）

1. 新增 A `ActiveAlerts`：退場規則和排序，附單元測試。不接任何 UI。
2. 新增 B `EarthquakeEvents`：依事件 ID 分組，附單元測試。
3. 新增 C `SelectedEarthquake`：規則 C-1 到 C-4，附單元測試。
4. 新增 D 和 E：觸發表和設定開關，附單元測試。
5. 手機端組合 UI 改讀 A、B、C（UI 外觀不變）。
6. 浮窗改讀 A，加入多事件輪播（無〈〉）。
7. 地圖改由 F 的模式參數驅動，情報模式畫 C。

每一步完成都照 AGENTS.md 回報：改了哪些檔案、改了什麼、怎麼驗證。

## 七、不做的事

- 不重新設計任何 UI。
- 不新增「預警記錄」或其他原本不屬於情報列表的內容。
- 不改 `lib/services/`、`lib/core/`、`native/`。
- 不改桌面（Windows）版面和行為。

## 八、需要你決定的問題

1. **手動選擇的情報要不要鎖定**：使用者在列表點了舊地震後，新情報進來時：
   - 照 KEVi 直接跳到新的；
   - 或者手動選擇後鎖定一段時間？
2. **預警輪播的切換方式**：不用〈〉的前提下，要哪一種？
   - 自動輪播（間隔幾秒）；
   - 只靠左右滑動；
   - 兩者都要。
3. **預警期間的保護**：預警還活著時，情報觸發要不要只更新列表和選擇，不切走畫面？規劃中預設為「要」。
4. **其他情報放哪裡**：火山、巨大地震注意這類不是單一地震的情報，要不要另外放一個小區塊？還是維持現在右側資訊頁的形式？
5. **預警退場時間**：直接用 EQMonitor 的數字嗎？還是要沿用我們現有的過期設定？
