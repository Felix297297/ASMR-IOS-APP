# ASMR Sleep — iOS ASMR 睡眠專用播放器

專為 DLsite 下載的本地 ASMR 作品設計的原生 iOS (SwiftUI + AVFoundation) 睡眠專用播放器，內建 GitHub Actions 自動編譯 `.ipa` 流程。

---

## 主要功能

- **DLsite 資料夾自動識別**
  - 支援直接匯入整個資料夾結構：
    ```text
    [社團名] 或 ［社團名］/
      └── 作品名/
            ├── 01_mp3/          (MP3 音軌)
            ├── 02_flac/         (FLAC / WAV 無損音軌)
            ├── 03_SEcut/        (無效果音版本)
            ├── 04_字幕視頻/      (多版本字幕 MP4，例如 chapter01.mp4 / chapter01_Japanese.mp4)
            └── cover.jpg        (560×420 4:3 封面)
    ```
  - 自動從檔名提取乾淨標題（例如 `track01_莉子還想玩.mp3` → `莉子還想玩`），忽略雜亂的 ID3 標籤。
  - 自動配對音軌與字幕影片（支援多語系／雙語字幕版本）。
- **主頁與社團瀏覽**
  - 最上方提供即時搜尋列、**白天 / 黑夜模式切換**、以及 **新增資料夾** 按鈕。
  - 搜尋列下方切換 **作品**（按加入時間排序，採用原生 4:3 `560×420` 雙欄封面卡片）與 **社團**（一層一層瀏覽社團及其作品）。
- **嚴格順序播放 + 隨機播整部作品**
  - 作品內永遠按照 `1 → 2 → 3` 順序播放，不會打亂劇情。
  - 支援 **隨機播放作品**（隨機挑選整部作品從第 1 軌順序播完，再自動跳到下一部隨機作品）。
- **靜音字幕影片 + 高音質音軌精準同步**
  - 底部膠囊迷你播放器，點按展開全螢幕播放介面。
  - **左下角按鈕**：點一下將中間封面切換為字幕影片；**按住**可切換不同字幕影片版本（如預設版／日文版／雙語版）。
  - 播放影片時，**點一下影片**會於右下角顯示放大全螢幕按鈕，亦支援**直接打橫手機**自動進入橫向全螢幕。
  - **右下角按鈕**：隨時無縫切換 **FLAC / MP3 / SEcut** 音軌，不中斷播放位置。
  - 底層使用 `AVMutableComposition` 將「MP4 視訊軌（完全移除原本較低音質的音訊軌）」與「FLAC / MP3 / SEcut 高音質音訊軌」合併成單一同步時鐘播放，確保零誤差精準同步，並支援鎖屏背景繼續播放無損音訊。
- **睡眠定時器**
  - 支援 15 / 30 / 45 / 60 / 90 分鐘、本音軌結束後、本作品結束後自動停止，最後 5 秒柔和淡出音量。

---

## 如何透過 GitHub 自動生成 `.ipa` 檔案

1. 在 GitHub 建立一個新的 Repository（公開或私人皆可）。
2. 在本專案資料夾執行以下指令推送到 GitHub：
   ```bash
   git init
   git add .
   git commit -m "Initial commit: ASMR Sleep iOS app"
   git branch -M main
   git remote add origin https://github.com/Felix297297/ASMR-IOS-APP.git
   git push -u origin main
   ```
3. 打開 GitHub 網頁 → 點選上方 **Actions** 分頁 → 等待 **Build iOS IPA** 工作流程跑完（約 2～4 分鐘）。
4. 點進該次成功的執行紀錄 → 在最下方 **Artifacts** 下載 `ASMRSleep-IPA` → 解壓即可得到 `ASMRSleep.ipa`！
   - 若你推送標籤（例如 `git tag v1.0.0 && git push origin v1.0.0`），還會自動建立 GitHub Release 並附上 `ASMRSleep.ipa`。

---

## 如何安裝 `.ipa` 到 iPhone 與匯入作品

### 安裝 `.ipa`
可使用以下任一常見簽名／側載工具安裝 `ASMRSleep.ipa`：
- **SideStore / AltStore**（推薦，免越獄）
- **Sideloadly**（Windows / macOS 直接經 USB 傳到 iPhone）
- **TrollStore**（支援對應 iOS 版本永久安裝）

### 匯入 DLsite 資料夾（兩種方式都支援）
1. **App 內「新增資料夾」按鈕**：點擊右上角資料夾圖示，直接從 iOS「檔案」App 選取你的 ASMR 資料夾（支援原位讀取，不會重複佔用儲存空間）。
2. **直接拖入本機 App 資料夾**：用電腦（iTunes / Apple Devices / Finder）或 iOS「檔案」App，將資料夾放入 `我的 iPhone → ASMR Sleep → Works`，回到 App 下拉重新整理即可自動掃描。
