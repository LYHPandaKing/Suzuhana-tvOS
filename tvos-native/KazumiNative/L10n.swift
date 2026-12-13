import Foundation

enum AppLanguage: String, CaseIterable {
    case zhHant, zhHans, en
    var label: String {
        switch self {
        case .zhHant: return "繁體中文"
        case .zhHans: return "简体中文"
        case .en: return "English"
        }
    }
}

enum L {
    static var lang: AppLanguage = .zhHant
    static func t(_ key: String) -> String {
        table[key]?[lang] ?? table[key]?[.zhHant] ?? key
    }
    static let table: [String: [AppLanguage: String]] = [
        "recommend": [.zhHant: "推薦", .zhHans: "推荐", .en: "Recommend"],
        "timeline": [.zhHant: "時間表", .zhHans: "时间表", .en: "Schedule"],
        "search": [.zhHant: "搜尋", .zhHans: "搜索", .en: "Search"],
        "collect": [.zhHant: "追番", .zhHans: "追番", .en: "My List"],
        "mine": [.zhHant: "我的", .zhHans: "我的", .en: "Mine"],
        "today": [.zhHant: "今日更新", .zhHans: "今日更新", .en: "Today"],
        "loading": [.zhHant: "載入中…", .zhHans: "加载中…", .en: "Loading…"],
        "reload": [.zhHant: "重新載入", .zhHans: "重新加载", .en: "Reload"],
        "loadFail": [.zhHant: "暫時載入唔到番劇列表，請檢查網絡", .zhHans: "暂时加载不到番剧列表，请检查网络", .en: "Could not load the catalogue. Check your network."],
        "searchHint": [.zhHant: "輸入番劇名稱", .zhHans: "输入番剧名称", .en: "Enter anime title"],
        "searching": [.zhHant: "搜尋中…", .zhHans: "搜索中…", .en: "Searching…"],
        "clear": [.zhHant: "清除", .zhHans: "清除", .en: "Clear"],
        "noResult": [.zhHant: "搜尋唔到", .zhHans: "搜索不到", .en: "No results for"],
        "noFav": [.zhHant: "未有追番。喺動畫資料頁按「追番」加入。", .zhHans: "未有追番。在动画资料页按「追番」加入。", .en: "No favourites yet. Add one from an anime page."],
        "history": [.zhHant: "觀看歷史", .zhHans: "观看历史", .en: "Watch history"],
        "noHistory": [.zhHant: "未有觀看記錄。", .zhHans: "未有观看记录。", .en: "No watch history yet."],
        "playback": [.zhHant: "播放", .zhHans: "播放", .en: "Playback"],
        "danmaku": [.zhHant: "彈幕", .zhHans: "弹幕", .en: "Danmaku"],
        "defaultPlayer": [.zhHant: "預設播放器", .zhHans: "默认播放器", .en: "Default player"],
        "askEach": [.zhHant: "每次詢問", .zhHans: "每次询问", .en: "Ask each time"],
        "internal": [.zhHant: "Kazumi TV 內置", .zhHans: "Kazumi TV 内置", .en: "Kazumi TV built-in"],
        "sources": [.zhHant: "播放來源", .zhHans: "播放来源", .en: "Sources"],
        "data": [.zhHant: "資料", .zhHans: "资料", .en: "Data"],
        "clearHistory": [.zhHant: "清除觀看歷史", .zhHans: "清除观看历史", .en: "Clear watch history"],
        "clearFav": [.zhHant: "清除追番", .zhHans: "清除追番", .en: "Clear favourites"],
        "language": [.zhHant: "語言", .zhHans: "语言", .en: "Language"],
        "about": [.zhHant: "Kazumi TV 原生版 · 資料來自 Bangumi，來源來自 KazumiRules 規則（89 條）。追番、歷史同設定只存喺呢部 Apple TV。", .zhHans: "Kazumi TV 原生版 · 资料来自 Bangumi，来源来自 KazumiRules 规则（89 条）。追番、历史和设置只存在这台 Apple TV。", .en: "Kazumi TV native · Catalogue from Bangumi, sources from 89 KazumiRules. Favourites, history and settings stay on this Apple TV."],
        "startWatch": [.zhHant: "開始觀看", .zhHans: "开始观看", .en: "Watch"],
        "fav": [.zhHant: "追番", .zhHans: "追番", .en: "Favourite"],
        "faved": [.zhHant: "已追番", .zhHans: "已追番", .en: "Favourited"],
        "pickSourceBelow": [.zhHant: "請喺下面揀一個播放來源", .zhHans: "请在下面选一个播放来源", .en: "Pick a source below"],
        "searchingSources": [.zhHant: "搜尋各來源中…", .zhHans: "搜索各来源中…", .en: "Searching sources…"],
        "resolving": [.zhHant: "解析串流中…", .zhHans: "解析串流中…", .en: "Resolving stream…"],
        "backSources": [.zhHant: "返回來源清單", .zhHans: "返回来源清单", .en: "Back to sources"],
        "pickEpisode": [.zhHant: "揀一集開始播放", .zhHans: "选一集开始播放", .en: "Pick an episode"],
        "episodes": [.zhHant: "集", .zhHans: "集", .en: "episodes"],
        "road": [.zhHant: "線路", .zhHans: "线路", .en: "Road"],
        "mainRoad": [.zhHant: "主線", .zhHans: "主线", .en: "Main"],
        "changeKeyword": [.zhHant: "搵唔到啱嘅？改關鍵字再搜尋來源", .zhHans: "找不到合适的？改关键字再搜索来源", .en: "Not found? Change the keyword and search sources again"],
        "keywordHint": [.zhHant: "輸入來源站用嘅名稱", .zhHans: "输入来源站用的名称", .en: "Name used on source sites"],
        "researchSources": [.zhHant: "重新搜尋來源", .zhHans: "重新搜索来源", .en: "Search sources again"],
        "noSource": [.zhHant: "暫時搵唔到播放來源，可以試下改關鍵字（例如簡體名或去掉季數）再搜尋。", .zhHans: "暂时找不到播放来源，可以试下改关键字（例如简体名或去掉季数）再搜索。", .en: "No source found yet. Try another keyword (e.g. simplified name or without season)."],
        "resolveFail": [.zhHant: "解析唔到串流地址，試下其他來源或集數。", .zhHans: "解析不到串流地址，试下其他来源或集数。", .en: "Could not resolve the stream. Try another source or episode."],
        "choosePlayer": [.zhHant: "選擇播放器", .zhHans: "选择播放器", .en: "Choose player"],
        "internalDanmaku": [.zhHant: "Kazumi TV 內置（彈幕）", .zhHans: "Kazumi TV 内置（弹幕）", .en: "Kazumi TV built-in (danmaku)"],
        "cancel": [.zhHant: "取消", .zhHans: "取消", .en: "Cancel"],
        "danmakuCount": [.zhHant: "彈幕", .zhHans: "弹幕", .en: "Danmaku"],
        "countUnit": [.zhHant: "條", .zhHans: "条", .en: "comments"],
        "uploadToStorage": [.zhHant: "下載並上傳到 Storage.to", .zhHans: "下载并上传到 Storage.to", .en: "Download & upload to Storage.to"],
        "myUploads": [.zhHant: "我的上傳", .zhHans: "我的上传", .en: "My uploads"],
        "noUploads": [.zhHant: "未有上傳。揀集數後可下載並上傳到 Storage.to，之後喺呢度掃 QR code 下載。", .zhHans: "未有上传。选集数后可下载并上传到 Storage.to，之后在这里扫 QR code 下载。", .en: "No uploads yet. Pick an episode and upload it to Storage.to, then scan the QR code here to download."],
        "expires": [.zhHant: "到期日", .zhHans: "到期日", .en: "Expires"],
        "unknown": [.zhHant: "未知", .zhHans: "未知", .en: "unknown"],
        "downloading": [.zhHant: "下載影片中", .zhHans: "下载影片中", .en: "Downloading video"],
        "uploading": [.zhHant: "上傳到 Storage.to 中", .zhHans: "上传到 Storage.to 中", .en: "Uploading to Storage.to"],
        "uploadDone": [.zhHant: "上傳完成，去「我的 → 我的上傳」掃 QR code 下載（免費連結約 3 日到期）。", .zhHans: "上传完成，去「我的 → 我的上传」扫 QR code 下载（免费链接约 3 日到期）。", .en: "Upload complete. Scan the QR code in Mine → My uploads (free link expires in ~3 days)."],
        "uploadFail": [.zhHant: "下載／上傳失敗", .zhHans: "下载／上传失败", .en: "Download/upload failed"],
        "ruleToggles": [.zhHant: "規則開關（預設開優先 18 條，其餘可自行開啟；開得越多搜尋越耐）", .zhHans: "规则开关（默认开优先 18 条，其余可自行开启；开得越多搜索越久）", .en: "Rule toggles (priority 18 on by default; more rules = slower search)"],
        "enableAll": [.zhHant: "全部開啟", .zhHans: "全部开启", .en: "Enable all"],
        "priorityOnly": [.zhHant: "只開優先 18 條", .zhHans: "只开优先 18 条", .en: "Priority 18 only"],
    ]
}
