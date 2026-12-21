# 手機端改版：目前狀態

## 目前狀態

- **兩輪 UI 改版都已撤回**（commit `d30b1ff`）：
  - `lib/` 和 `test/` 現在和還原基準 `d700dad` 完全相同；
  - 手機 UI 回到原本的樣子。
- **下一步是架構拆分**，不是 UI 改版。規劃見 [`ARCHITECTURE_PLAN.md`](ARCHITECTURE_PLAN.md)，確認後才開始實作。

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
