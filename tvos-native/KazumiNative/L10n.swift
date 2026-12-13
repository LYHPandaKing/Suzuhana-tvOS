import Foundation

enum AppLanguage: String, CaseIterable {
    case zhHant, zhHans, en, ja
    var label: String {
        switch self {
        case .zhHant: return "繁體中文"
        case .zhHans: return "简体中文"
        case .en: return "English"
        case .ja: return "日本語"
        }
    }
}

enum L {
    static var lang: AppLanguage = .zhHant
    static func t(_ key: String) -> String {
        table[key]?[lang] ?? table[key]?[.zhHant] ?? key
    }
    static let table: [String: [AppLanguage: String]] = [
        "recommend": [.zhHant: "推薦", .zhHans: "推荐", .en: "Recommend", .ja: "おすすめ"],
        "timeline": [.zhHant: "時間表", .zhHans: "时间表", .en: "Schedule", .ja: "スケジュール"],
        "search": [.zhHant: "搜尋", .zhHans: "搜索", .en: "Search", .ja: "検索"],
        "collect": [.zhHant: "追番", .zhHans: "追番", .en: "My List", .ja: "マイリスト"],
        "mine": [.zhHant: "我的", .zhHans: "我的", .en: "Mine", .ja: "マイページ"],
        "today": [.zhHant: "今日更新", .zhHans: "今日更新", .en: "Today", .ja: "今日の更新"],
        "loading": [.zhHant: "載入中…", .zhHans: "加载中…", .en: "Loading…", .ja: "読み込み中…"],
        "reload": [.zhHant: "重新載入", .zhHans: "重新加载", .en: "Reload", .ja: "再読み込み"],
        "loadFail": [.zhHant: "暫時載入唔到番劇列表，請檢查網絡", .zhHans: "暂时加载不到番剧列表，请检查网络", .en: "Could not load the catalogue. Check your network.", .ja: "カタログを読み込めません。ネットワークを確認してください。"],
        "searchHint": [.zhHant: "輸入番劇名稱", .zhHans: "输入番剧名称", .en: "Enter anime title", .ja: "アニメタイトルを入力"],
        "searching": [.zhHant: "搜尋中…", .zhHans: "搜索中…", .en: "Searching…", .ja: "検索中…"],
        "clear": [.zhHant: "清除", .zhHans: "清除", .en: "Clear", .ja: "クリア"],
        "noResult": [.zhHant: "搜尋唔到", .zhHans: "搜索不到", .en: "No results for", .ja: "結果なし"],
        "noFav": [.zhHant: "未有追番。喺動畫資料頁按「追番」加入。", .zhHans: "未有追番。在动画资料页按「追番」加入。", .en: "No favourites yet. Add one from an anime page.", .ja: "お気に入りはまだありません。アニメページから追加してください。"],
        "history": [.zhHant: "觀看歷史", .zhHans: "观看历史", .en: "Watch history", .ja: "視聴履歴"],
        "noHistory": [.zhHant: "未有觀看記錄。", .zhHans: "未有观看记录。", .en: "No watch history yet.", .ja: "視聴履歴はまだありません。"],
        "playback": [.zhHant: "播放", .zhHans: "播放", .en: "Playback", .ja: "再生"],
        "danmaku": [.zhHant: "彈幕", .zhHans: "弹幕", .en: "Danmaku", .ja: "弾幕"],
        "defaultPlayer": [.zhHant: "預設播放器", .zhHans: "默认播放器", .en: "Default player", .ja: "デフォルトプレーヤー"],
        "askEach": [.zhHant: "每次詢問", .zhHans: "每次询问", .en: "Ask each time", .ja: "毎回確認"],
        "internal": [.zhHant: "Kazumi TV 內置", .zhHans: "Kazumi TV 内置", .en: "Kazumi TV built-in", .ja: "Kazumi TV 内蔵"],
        "sources": [.zhHant: "播放來源", .zhHans: "播放来源", .en: "Sources", .ja: "再生ソース"],
        "data": [.zhHant: "資料", .zhHans: "资料", .en: "Data", .ja: "データ"],
        "clearHistory": [.zhHant: "清除觀看歷史", .zhHans: "清除观看历史", .en: "Clear watch history", .ja: "視聴履歴を消去"],
        "clearFav": [.zhHant: "清除追番", .zhHans: "清除追番", .en: "Clear favourites", .ja: "お気に入りを消去"],
        "language": [.zhHant: "語言", .zhHans: "语言", .en: "Language", .ja: "言語"],
        "about": [.zhHant: "Kazumi TV 原生版 · 資料來自 Bangumi，來源來自 KazumiRules 規則（89 條）。追番、歷史同設定只存喺呢部 Apple TV。", .zhHans: "Kazumi TV 原生版 · 资料来自 Bangumi，来源来自 KazumiRules 规则（89 条）。追番、历史和设置只存在这台 Apple TV。", .en: "Kazumi TV native · Catalogue from Bangumi, sources from 89 KazumiRules. Favourites, history and settings stay on this Apple TV.", .ja: "Kazumi TV ネイティブ版 · カタログは Bangumi、ソースは KazumiRules 89 ルール。お気に入り・履歴・設定はこの Apple TV 内に保存されます。"],
        "startWatch": [.zhHant: "開始觀看", .zhHans: "开始观看", .en: "Watch", .ja: "再生"],
        "fav": [.zhHant: "追番", .zhHans: "追番", .en: "Favourite", .ja: "お気に入り"],
        "faved": [.zhHant: "已追番", .zhHans: "已追番", .en: "Favourited", .ja: "お気に入り済み"],
        "pickSourceBelow": [.zhHant: "請喺下面揀一個播放來源", .zhHans: "请在下面选一个播放来源", .en: "Pick a source below", .ja: "下からソースを選んでください"],
        "searchingSources": [.zhHant: "搜尋各來源中…", .zhHans: "搜索各来源中…", .en: "Searching sources…", .ja: "ソース検索中…"],
        "resolving": [.zhHant: "解析串流中…", .zhHans: "解析串流中…", .en: "Resolving stream…", .ja: "ストリーム解析中…"],
        "backSources": [.zhHant: "返回來源清單", .zhHans: "返回来源清单", .en: "Back to sources", .ja: "ソース一覧に戻る"],
        "pickEpisode": [.zhHant: "揀一集開始播放", .zhHans: "选一集开始播放", .en: "Pick an episode", .ja: "エピソードを選んでください"],
        "episodes": [.zhHant: "集", .zhHans: "集", .en: "episodes", .ja: "話"],
        "road": [.zhHant: "線路", .zhHans: "线路", .en: "Road", .ja: "回線"],
        "mainRoad": [.zhHant: "主線", .zhHans: "主线", .en: "Main", .ja: "メイン"],
        "changeKeyword": [.zhHant: "搵唔到啱嘅？改關鍵字再搜尋來源", .zhHans: "找不到合适的？改关键字再搜索来源", .en: "Not found? Change the keyword and search sources again", .ja: "見つからない場合はキーワードを変えて再検索"],
        "keywordHint": [.zhHant: "輸入來源站用嘅名稱", .zhHans: "输入来源站用的名称", .en: "Name used on source sites", .ja: "ソースサイトでの名称"],
        "researchSources": [.zhHant: "重新搜尋來源", .zhHans: "重新搜索来源", .en: "Search sources again", .ja: "ソースを再検索"],
        "noSource": [.zhHant: "暫時搵唔到播放來源，可以試下改關鍵字（例如簡體名或去掉季數）再搜尋。", .zhHans: "暂时找不到播放来源，可以试下改关键字（例如简体名或去掉季数）再搜索。", .en: "No source found yet. Try another keyword (e.g. simplified name or without season).", .ja: "ソースが見つかりません。別のキーワード（簡体字名やシーズンなし）をお試しください。"],
        "resolveFail": [.zhHant: "解析唔到串流地址，試下其他來源或集數。", .zhHans: "解析不到串流地址，试下其他来源或集数。", .en: "Could not resolve the stream. Try another source or episode.", .ja: "ストリームを解析できませんでした。別のソースやエピソードをお試しください。"],
        "choosePlayer": [.zhHant: "選擇播放器", .zhHans: "选择播放器", .en: "Choose player", .ja: "プレーヤーを選択"],
        "internalDanmaku": [.zhHant: "Kazumi TV 內置（彈幕）", .zhHans: "Kazumi TV 内置（弹幕）", .en: "Kazumi TV built-in (danmaku)", .ja: "Kazumi TV 内蔵（弾幕）"],
        "cancel": [.zhHant: "取消", .zhHans: "取消", .en: "Cancel", .ja: "キャンセル"],
        "danmakuCount": [.zhHant: "彈幕", .zhHans: "弹幕", .en: "Danmaku", .ja: "弾幕"],
        "countUnit": [.zhHant: "條", .zhHans: "条", .en: "comments", .ja: "件"],
        "uploadToStorage": [.zhHant: "下載並上傳到 Storage.to", .zhHans: "下载并上传到 Storage.to", .en: "Download & upload to Storage.to", .ja: "ダウンロードして Storage.to にアップロード"],
        "myUploads": [.zhHant: "我的上傳", .zhHans: "我的上传", .en: "My uploads", .ja: "マイアップロード"],
        "noUploads": [.zhHant: "未有上傳。揀集數後可下載並上傳到 Storage.to，之後喺呢度掃 QR code 下載。", .zhHans: "未有上传。选集数后可下载并上传到 Storage.to，之后在这里扫 QR code 下载。", .en: "No uploads yet. Pick an episode and upload it to Storage.to, then scan the QR code here to download.", .ja: "アップロードはまだありません。エピソードを選んで Storage.to にアップロードすると、ここで QR コードをスキャンしてダウンロードできます。"],
        "expires": [.zhHant: "到期日", .zhHans: "到期日", .en: "Expires", .ja: "有効期限"],
        "unknown": [.zhHant: "未知", .zhHans: "未知", .en: "unknown", .ja: "不明"],
        "downloading": [.zhHant: "下載影片中", .zhHans: "下载影片中", .en: "Downloading video", .ja: "動画ダウンロード中"],
        "uploading": [.zhHant: "上傳到 Storage.to 中", .zhHans: "上传到 Storage.to 中", .en: "Uploading to Storage.to", .ja: "Storage.to にアップロード中"],
        "uploadDone": [.zhHant: "上傳完成，去「我的 → 我的上傳」掃 QR code 下載（免費連結約 3 日到期）。", .zhHans: "上传完成，去「我的 → 我的上传」扫 QR code 下载（免费链接约 3 日到期）。", .en: "Upload complete. Scan the QR code in Mine → My uploads (free link expires in ~3 days).", .ja: "アップロード完了。「マイページ → マイアップロード」で QR コードをスキャンしてください（無料リンクは約3日有効）。"],
        "uploadFail": [.zhHant: "下載／上傳失敗", .zhHans: "下载／上传失败", .en: "Download/upload failed", .ja: "ダウンロード／アップロード失敗"],
        "ruleToggles": [.zhHant: "規則開關（預設開優先 18 條，其餘可自行開啟；開得越多搜尋越耐）", .zhHans: "规则开关（默认开优先 18 条，其余可自行开启；开得越多搜索越久）", .en: "Rule toggles (priority 18 on by default; more rules = slower search)", .ja: "ルール切替（優先18件がデフォルト有効。有効が多いほど検索に時間がかかります）"],
        "enableAll": [.zhHant: "全部開啟", .zhHans: "全部开启", .en: "Enable all", .ja: "すべて有効"],
        "mediaInfo": [.zhHant: "影片資訊", .zhHans: "影片信息", .en: "Media info", .ja: "メディア情報"],
        "resolution": [.zhHant: "解像度", .zhHans: "分辨率", .en: "Resolution", .ja: "解像度"],
        "audioTrack": [.zhHant: "音軌", .zhHans: "音轨", .en: "Audio", .ja: "音声"],
        "subtitleTrack": [.zhHant: "字幕", .zhHans: "字幕", .en: "Subtitles", .ja: "字幕"],
        "subtitleOff": [.zhHant: "關閉", .zhHans: "关闭", .en: "Off", .ja: "オフ"],
        "none": [.zhHant: "無", .zhHans: "无", .en: "None", .ja: "なし"],
        "pickRoad": [.zhHant: "揀線路／分類", .zhHans: "选线路／分类", .en: "Pick a road / category", .ja: "回線／カテゴリを選択"],
        "backRoads": [.zhHant: "返回線路清單", .zhHans: "返回线路清单", .en: "Back to roads", .ja: "回線一覧に戻る"],
        "roads": [.zhHant: "條線路／分類", .zhHans: "条线路／分类", .en: "roads", .ja: "回線"],
        "ruleSettings": [.zhHant: "規則設定", .zhHans: "规则设置", .en: "Rule settings", .ja: "ルール設定"],
        "updateRulesGitHub": [.zhHant: "一鍵從 GitHub 更新規則", .zhHans: "一键从 GitHub 更新规则", .en: "Update rules from GitHub", .ja: "GitHub からルールを更新"],
        "updatingRules": [.zhHant: "更新規則中…", .zhHans: "更新规则中…", .en: "Updating rules…", .ja: "ルール更新中…"],
        "rulesUpdated": [.zhHant: "規則已更新，總數", .zhHans: "规则已更新，总数", .en: "Rules updated, total", .ja: "ルール更新完了、合計"],
        "ruleUpdateFail": [.zhHant: "規則更新失敗，請檢查網絡或網址", .zhHans: "规则更新失败，请检查网络或网址", .en: "Rule update failed. Check network or URL.", .ja: "ルール更新に失敗しました。ネットワークまたは URL を確認してください。"],
        "importRuleURL": [.zhHant: "由網址匯入規則 JSON", .zhHans: "由网址导入规则 JSON", .en: "Import rule JSON from URL", .ja: "URL からルール JSON をインポート"],
        "import": [.zhHant: "匯入", .zhHans: "导入", .en: "Import", .ja: "インポート"],
        "lastUpdated": [.zhHant: "上次更新", .zhHans: "上次更新", .en: "Last updated", .ja: "最終更新"],
        "priorityOnly": [.zhHant: "只開優先 18 條", .zhHans: "只开优先 18 条", .en: "Priority 18 only", .ja: "優先18件のみ"],
    ]
}
