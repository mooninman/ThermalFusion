# ThermalFusion（iPadOS 雙鏡頭熱成像融合 App）

專為 **USB-C InfiRay 熱成像儀（如 `T2-Search` `1514:0001`）＋ iPad 內建鏡頭** 打造的 **iPadOS 17+ 原生 SwiftUI App**，參考 FLIR MSX 與 InfiRay 設計。

## 核心功能
- **雙鏡頭即時融合（`AVCaptureMultiCamSession`）**：同時讀取外接 UVC 熱成像儀與 iPad 後置廣角鏡頭（若裝置不支援 MultiCam，自動降級為單鏡頭模式）。
- **5 種顯示模式**：
  - `MSX 輪廓`：參考 FLIR MSX，用 Core Image `CIEdges` 抽取 iPad 實景邊緣輪廓疊在熱成像上，畫面超清晰。
  - `疊加融合`：可調透明度 Alpha Blend 疊加實景與熱成像。
  - `純熱像` / `純實景` / `畫中畫（PiP）`。
- **6 種專業熱成像偽彩色盤**：鐵紅（Ironbow）、彩虹（Rainbow）、白熱、黑熱、熔岩、原始。
- **視差校正（自動記憶）**：X/Y 偏移、**實景縮放（`0.8×–4.0×`，預設 `2.0×` 對應 `T2-Search` 長焦視角）**、旋轉（`0°/90°/180°/270°`）、水平鏡像、邊緣強度／透明度。
- **自動溫度解碼**：若偵測到 InfiRay `256×384` 上下雙幀原始溫度矩陣，會即時換算 `raw / 64.0 - 273.15` °C，標出 **最高溫（紅）、最低溫（藍）、中心十字準心、手指點擊任意位置測溫（黃）**。
- **一鍵拍照**：將融合後的畫面儲存至 iPad 相簿。

---

## 免 Mac 打包 `.ipa`（3 步驟）

1. 在 GitHub 建立一個新倉庫（公開或私有皆可），把整個 `ThermalFusion` 資料夾（含 `.github/workflows/build-ipa.yml`）上傳並 push 到 `main` 分支。
2. 到倉庫的 **Actions** 頁面，等待 **`Build iPadOS IPA`** 工作流跑完（約 2～3 分鐘）。
3. 點進該次執行結果，在 **Artifacts** 下載 **`ThermalFusion-ipa`**（解壓後即是 **`ThermalFusion.ipa`**）。

## Windows 安裝到 iPad
- 使用免費的 **Sideloadly** 或 **SideStore**（搭配免費 Apple ID）將 `ThermalFusion.ipa` 安裝到 iPad。
- 首次打開前往 iPad **設定 → 一般 → VPN 與裝置管理** 信任開發者憑證即可使用。
