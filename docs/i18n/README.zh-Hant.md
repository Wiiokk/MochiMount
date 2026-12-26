<p align="center">
  <img src="../images/icon.png" width="96" height="96" alt="">
</p>
<h1 align="center">MochiMount</h1>
<p align="center"><strong>直接在 Finder 使用 123 雲端硬碟。</strong></p>
<p align="center">
  <a href="https://github.com/Wiiokk/MochiMount/releases/tag/v1.0">下載 v1.0</a> ·
  <a href="../v1.0.md">更新說明</a> ·
  <a href="../../CHANGELOG.md">版本沿革</a> ·
  <a href="../../LICENSE">MIT</a>
</p>

[English](../../README.md) · [简体中文](README.zh-Hans.md) · **繁體中文** · [日本語](README.ja.md) · [한국어](README.ko.md) · [Deutsch](README.de.md) · [Français](README.fr.md) · [Español](README.es.md) · [Português (Brasil)](README.pt-BR.md)

用熟悉的 Mac App 打開雲端檔案，出門前把整個專案保留在電腦上。上傳重要檔案後，還能從雲端重新讀取，確認內容和原始檔相同。

MochiMount 使用 WebDAV 和 Apple 的 File Provider 架構，將 **123云盘** 加入 Finder 側邊欄。需要時才下載檔案，傳輸進度可在選單列查看。支援搭載 **Apple 晶片並執行 macOS 14 或以上版本** 的 Mac，無須 Rosetta、核心驅動程式或額外的系統常駐程式。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../images/v1/zh-Hant-dark.png">
  <img src="../images/v1/zh-Hant-light.png" width="960" alt="MochiMount 範例畫面，顯示影片上傳進度、兩筆已完成的下載與本機儲存空間">
</picture>

## 先用小資料夾試試

1. 從 [v1.0 發布頁面](https://github.com/Wiiokk/MochiMount/releases/tag/v1.0)將 `MochiMount-v1.0-arm64.zip` 和 `SHA256SUMS.txt` 下載到同一個資料夾。在「終端機」進入該資料夾，執行下列指令，確認結果為 `OK`。

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. 解壓縮，將 App 移入 `/Applications` 或 `~/Applications` 再開啟。**此版本採用本機簽署，尚未通過 Apple 公證。** macOS 可能阻止開啟。如果無法確認來源，請保留系統安全性設定，先檢閱原始碼再自行建置。
3. 在「連線管理」選擇「獲取 App 密碼」，到 [123 雲端硬碟的 WebDAV 管理頁面](https://www.123pan.com/thirdPartyMount/?source_page=tool)僅授予測試資料夾所需的權限。輸入該頁面顯示的帳號和 **App 密碼**。預設位址為 `https://webdav.123pan.cn/webdav`。App 密碼會存入登入鑰匙圈。
4. 點選「測試並儲存」，到「我的雲端硬碟」選擇「啟用 Finder 位置」。依照 Finder 提示啟用延伸功能，在側邊欄開啟 **123云盘**，試著拷貝一個小檔案。上傳需要寫入權限。

升級前請等 App 和 Finder 都完成傳輸，再結束舊版並於原位置取代 App。保留 Finder 位置和鑰匙圈。若系統要求重新授權，請核對帳號與授權資料夾。兩者都相同才能選擇「仍是原目錄」。無法確認時請取消。

## 在 Finder 操作

| 需求 | 做法 |
| --- | --- |
| 離線作業 | 按住 Control 鍵點一下檔案，選擇「長期保留」或「保留到指定日期…」，等下載完再離線。「取消長期保留」會讓檔案回到一般快取管理。 |
| 釋出磁碟空間 | 選擇「釋放 Finder 本機副本」或 Finder 的「移除下載項目」。可在「本機儲存」查看最近上傳的檔案。預設閒置 24 小時後申請釋出暫存的下載項目，實際時間由 macOS 決定。 |
| 檢查整個專案 | 從「傳輸佇列」→「上傳批次」查看進度。上傳資料夾時勾選「儲存本機 SHA-256」，保留來源清單，之後即可執行「整包核對」。 |
| 預防誤改 | 先使用「只讀模式」。有寫入權限的資料夾可選擇「開啟刪除保護（7 天）」。受保護的項目可在「最近刪除」查看，保留期間會佔用雲端空間。 |
| 登入時在背景啟動 | 在「設定」開啟「登入 Mac 時啟動 MochiMount」和「登入時隱藏主視窗」。「開啟 MochiMount 時啟用 Finder 位置」可另外設定。 |

**刪除檔案可能會同步刪除雲端與其他裝置的檔案。** 只想騰出空間時，請移除下載項目。跨磁碟區拖移有時只會製作拷貝，原位置的檔案仍會繼續同步。重要資料請另外備份。

## 上傳完成了嗎？

- **佇列空白**代表這次檢查沒有已知的待辦工作。Finder 佇列可能同時包含上傳與下載。
- 「上傳時大小一致」表示上傳時伺服器回報的位元組數符合預期。「重新核對雲端」會重新讀取檔案資訊。
- 「驗證雲端副本」會重新下載完整檔案。有原始檔的 SHA-256 且比對相符，才會顯示「內容已驗證」。若缺少原始雜湊值，可自行比對。驗證 1 GB 的檔案會額外下載約 1 GB。

網路中斷時請保留原始檔。若伺服器能確認版本與資料範圍，App 內的下載可從中斷處繼續。重新上傳會再次傳送完整檔案。Finder 自行安排傳輸，重試前請先核對目的地。

## 1.0 的更新內容

如果「關於 MochiMount」仍顯示組建版本 41，請下載目前的安裝檔。確認對方提前關閉安全連線時，App 會稍候再自動檢查連線。檢查僅讀取目錄資訊。憑證錯誤與原因不明的 TLS 失敗仍需手動核對。

**組建版本 42** 在「同步問題」分開顯示 Finder 佇列、待核對項目與歷史紀錄。檢查不完整時會保留「未知」狀態並自動重查。只有在識別資訊相符時，才會修復舊資料夾的關聯。確認原始檔與目的地後，選擇「清除」可封存所選問題與相符的先前重試紀錄。遭拒的寫入不會因此標示為上傳成功。

主程式、選單列、Finder 操作和提示均依照 macOS 的偏好語言顯示。上方的 9 種語言選項包含繁體與簡體中文，找不到相符的語言時採用英文。Finder 位置名稱固定為 **123云盘**。

## 從原始碼建置

在 Apple 晶片的 Mac 上準備近期的 Swift 工具鏈、macOS SDK 和 Python 3。

```sh
git clone https://github.com/Wiiokk/MochiMount.git
cd MochiMount
git switch --detach v1.0
bash Scripts/test.sh
bash Scripts/test-localizations.sh
bash Scripts/build-app.sh
```

完整的 App 位於 `dist/v1.0/MochiMount.app`。測試 Finder 整合時請執行此 App。單獨執行 Swift 程式無法載入內含的延伸功能與語言資源。

MochiMount 是獨立開放原始碼專案。帳號需具備 123 雲端硬碟的 WebDAV 存取權，服務與權限由供應商管理。MIT 授權條款允許修改及商業使用，須保留著作權和授權聲明。

[參與開發](../../CONTRIBUTING.md) · [回報安全性問題](../../SECURITY.md) · [MIT 授權條款](../../LICENSE)
