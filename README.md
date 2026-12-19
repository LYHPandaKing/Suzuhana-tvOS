<div align=center>

<h1>Suzuhana</h1>

<img src="tvos-native/Suzuhana/Assets.xcassets/AppIcon.brandassets/App%20Icon%20-%20App%20Store.imagestack/Front.imagestacklayer/Content.imageset/image.png" width=200></img>

<img src="https://img.shields.io/badge/tvOS-16%2B-black?style=for-the-badge&logo=apple"></img>
<img src="https://img.shields.io/badge/Swift-SwiftUI%20%2F%20UIKit-F05138?style=for-the-badge&logo=swift&logoColor=white"></img>

<p>為 Apple TV 而設的原生動畫觀看應用程式。基於自訂規則搜尋多個播放來源，在電視上以遙控器完成搜尋、選集與播放，並支援彈幕、外掛字幕與追番同步。絕贊開發中 (～￣▽￣)～</p>
</div>

## 支持平台

- Apple TV 4K 及其他支援 tvOS 16 或以上的 Apple TV（需要自行簽名側載）

## 功能 / 開發計劃

- [X] 本季新番與最近更新
- [X] 動畫時間表
- [X] 動畫搜尋（分類 / 年份 / 國家篩選，繁簡英多語言搜尋）
- [X] 多播放來源平行搜尋（內置 89 條規則，可逐條開關及更新）
- [X] 來源 / 線路 / 集數分層選擇
- [X] 內置播放器（續播、播放速度、畫面比例、集數切換）
- [X] AniSkip 片頭 / 片尾跳過
- [X] 彈幕顯示與設定（簡繁轉換、合併重複彈幕）
- [X] 外掛字幕雙軌（預設關閉，支援搜尋及 QR 上傳）
- [X] 追番列表與歷史紀錄（匯出 / 匯入）
- [X] Bangumi 帳戶同步
- [X] 下載本集並上傳，QR code 取回檔案
- [X] 繁體中文 / 简体中文 / English / 日本語介面
- [ ] AI 即時字幕（實驗中）
- [ ] 還有更多 (/・ω・＼)

## 下載

通過本頁面 [Releases](https://github.com/LYHPandaKing/Suzuhana-tvOS/releases) 選項卡下載未簽名 IPA，安裝前需自行簽名：

<a href="https://github.com/LYHPandaKing/Suzuhana-tvOS/releases">
  <img src="static/svg/get_it_on_github.svg" alt="Get it on Github" width="200"/>
</a>

## 使用說明

- 所有操作均可使用 Apple TV 遙控器完成，逐層返回，回到主畫面再按返回才會退出至桌面。
- 播放流程：選擇來源 → 線路 / 分類 → 集數 → 內置或外部播放選項，不會自動播放。
- 播放來源規則可在「我的 → 播放來源規則」逐條開關，亦可由 GitHub 更新或以 URL 匯入。
- Bangumi 同步：在「我的 → Bangumi 帳戶」貼上個人 Access Token，追番與觀看進度會自動同步。
- 外掛字幕預設關閉，在播放器內選擇字幕後才會開啟相應軌道。

## Q&A

<details>
<summary>使用者 Q&A</summary>

#### Q: 為甚麼部分播放來源無法播放？

A: 部分來源使用了加密解析或驗證碼，現時未必能夠取得串流。可嘗試其他來源，或在來源清單長按該來源修改搜尋字眼後重新搜尋。

#### Q: 為甚麼安裝 IPA 失敗？

A: Release 提供的 IPA 未經簽名，必須先以自己的證書簽名才可安裝到 Apple TV。

#### Q: 彈幕或字幕搜尋不到正確集數怎麼辦？

A: 可在播放器內手動修改搜尋名稱重新配對，修改會按動畫儲存，下次播放自動沿用。

</details>

## 開發

原生版源碼位於 `tvos-native/Suzuhana/`，以 XcodeGen 產生 Xcode 專案，deployment target 為 tvOS 16。GitHub Actions 的「tvOS build」workflow 只編譯原生版 IPA。

## 免責聲明

本項目基於 GNU 通用公共許可證第 3 版（GPL-3.0）授權。我們不對其適用性、可靠性或準確性作出任何明示或暗示的保證。在法律允許的最大範圍內，作者和貢獻者不承擔任何因使用本軟件而產生的直接、間接、偶然、特殊或後果性的損害賠償責任。

使用本項目需遵守所在地法律法規，不得進行任何侵犯第三方知識產權的行為。因使用本項目而產生的數據和緩存應在 24 小時內清除，超出 24 小時的數據使用需獲得相關權利人的授權。

## 隱私政策

我們不收集任何用戶數據，不使用任何遙測組件。帳戶 Token 與密碼只儲存在裝置的 Keychain 內。

## 致謝

特別感謝 [Kazumi](https://github.com/Predidit/Kazumi) 及其[規則倉庫](https://github.com/Predidit/KazumiRules)，本項目源於 Kazumi 的規則生態。

特別感謝 [彈彈play](https://www.dandanplay.com/)，本項目使用了彈彈play開放平台以提供彈幕交互。

特別感謝 [Bangumi](https://bangumi.tv/)，本項目使用了 Bangumi 開放 API 以提供動畫元數據。
