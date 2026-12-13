import SwiftUI
import AVKit
import UIKit

// Kazumi TV — native tvOS (SwiftUI) edition.
// Rebuilt as a full Apple-native app mirroring Kazumi (Flutter):
// 推薦 / 時間表 / 搜尋 / 追番 / 我的, Bangumi catalogue, multi-source
// search (giriGiriLove, bnl, moonci, mgnacg — API-mode KazumiRules),
// HTTP stream resolution, AVPlayer + danmaku overlay, external
// players, favourites + history + settings persisted locally.
// No .searchable (Cangjie composition ate characters); search uses
// a plain TextField + explicit button + debounced live results.
// Each tab owns its NavigationStack(path:) so Menu/back pops one
// level instead of dropping to the tvOS home screen.

// MARK: - Models

struct BangumiItem: Identifiable, Codable, Hashable {
    let id: Int
    let name: String
    var nameCn: String?
    var summary: String?
    var images: Images?
    var airDate: String?
    var ratingScore: Double?
    var altTitles: [String] = []
    var titleEn: String?
    var titleRomaji: String?
    var titleJa: String?
    var titleZhTw: String?
    var summaryEn: String?
    var summaryJa: String?

    struct Images: Codable, Hashable {
        var large: String?
        var common: String?
        var medium: String?
    }
    enum CodingKeys: String, CodingKey {
        case id, name, summary, images
        case nameCn = "name_cn"
        case airDate = "air_date"
    }
    init(id: Int, name: String, nameCn: String? = nil, summary: String? = nil,
         images: Images? = nil, airDate: String? = nil, ratingScore: Double? = nil) {
        self.id = id; self.name = name; self.nameCn = nameCn
        self.summary = summary; self.images = images
        self.airDate = airDate; self.ratingScore = ratingScore
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        nameCn = try? c.decode(String.self, forKey: .nameCn)
        summary = try? c.decode(String.self, forKey: .summary)
        images = try? c.decode(Images.self, forKey: .images)
        airDate = try? c.decode(String.self, forKey: .airDate)
        ratingScore = nil
    }
    var title: String {
        switch L.lang {
        case .ja:
            return titleJa ?? name
        case .en:
            return titleEn ?? titleRomaji ?? name
        case .zhHant:
            if let tw = titleZhTw, !tw.isEmpty { return tw }
            if let cn = nameCn, !cn.isEmpty { return TitleVariants.traditional(cn) }
            return name
        case .zhHans:
            if let cn = nameCn, !cn.isEmpty { return TitleVariants.simplified(cn) }
            return name
        }
    }
    var localizedSummary: String? {
        switch L.lang {
        case .ja: return summaryJa ?? summary
        case .en: return summaryEn ?? summary
        case .zhHant: return summary.map { TitleVariants.traditional($0) }
        case .zhHans: return summary.map { TitleVariants.simplified($0) }
        }
    }
    var cover: URL? {
        URL(string: images?.large ?? images?.common ?? images?.medium ?? "")
    }
}

struct CalendarDay: Identifiable {
    let id: Int          // 1 = Monday … 7 = Sunday (Bangumi)
    let label: String
    var items: [BangumiItem]
}

struct HistoryEntry: Identifiable, Codable {
    var id: String { "\(item.id)-\(episodeName)-\(date.timeIntervalSince1970)" }
    let item: BangumiItem
    let episodeName: String
    let sourceRule: String
    let date: Date
}

struct Episode: Identifiable, Hashable {
    let name: String
    let url: String
    var id: String { url + name }
    var number: Int {
        let digits = name.filter { $0.isNumber }
        return Int(digits) ?? 1
    }
}

struct SourceResult: Identifiable {
    let rule: String
    let title: String
    let road: String
    let episodes: [Episode]
    var legacy: Bool = false
    var referer: String = ""
    var id: String { rule + "|" + title + "|" + road }
}

struct DanmakuItem: Identifiable {
    let id = UUID()
    let time: Double
    let type: Int
    let color: Int
    let text: String
}

// MARK: - Networking helpers

enum Net {
    static let ua = "Mozilla/5.0 (AppleTV; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15"

    static func get(_ url: String, headers: [String: String] = [:]) async -> String? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 8)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse).map({ (200..<400).contains($0.statusCode) }) ?? true
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func json(_ url: String, headers: [String: String] = [:]) async -> Any? {
        guard let body = await get(url, headers: headers),
              let data = body.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func postForm(_ url: String, fields: [URLQueryItem],
                         headers: [String: String] = [:]) async -> String? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        var comps = URLComponents(); comps.queryItems = fields
        req.httpBody = comps.percentEncodedQuery?.data(using: .utf8)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse).map({ (200..<400).contains($0.statusCode) }) ?? true
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func postJSON(_ url: String, body: [String: Any],
                         headers: [String: String] = [:]) async -> Any? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse).map({ (200..<400).contains($0.statusCode) }) ?? true
        else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
    }
}

// MARK: - App store (catalogue, favourites, history, settings)

@MainActor
final class AppStore: ObservableObject {
    @Published var days: [CalendarDay] = []
    @Published var results: [BangumiItem] = []
    @Published var loading = false
    @Published var message = ""

    @Published var favourites: [BangumiItem] = [] { didSet { save(favourites, "favourites") } }
    @Published var history: [HistoryEntry] = [] { didSet { save(history, "history") } }

    // Settings (persisted)
    @Published var danmakuOn = true { didSet { saveSetting(danmakuOn, "danmakuOn") } }
    @Published var defaultPlayer = "ask" { didSet { saveSetting(defaultPlayer, "defaultPlayer") } }
    @Published var language: AppLanguage = .zhHant {
        didSet { L.lang = language; saveSetting(language.rawValue, "language") }
    }
    @Published var enabledRules: Set<String> = Set(RuleStore.priority) {
        didSet { saveSetting(Array(enabledRules), "enabledRules") }
    }

    private let defaults = UserDefaults.standard
    private var loaded = false

    init() {
        if let data = defaults.data(forKey: "favourites"),
           let v = try? JSONDecoder().decode([BangumiItem].self, from: data) { favourites = v }
        if let data = defaults.data(forKey: "history"),
           let v = try? JSONDecoder().decode([HistoryEntry].self, from: data) { history = v }
        if defaults.object(forKey: "danmakuOn") != nil { danmakuOn = defaults.bool(forKey: "danmakuOn") }
        if let v = defaults.string(forKey: "defaultPlayer") { defaultPlayer = v }
        if let v = defaults.string(forKey: "language"),
           let lang = AppLanguage(rawValue: v) { language = lang }
        L.lang = language
        if let v = defaults.array(forKey: "enabledRules") as? [String] {
            enabledRules = Set(v)
        }
        loaded = true
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        guard loaded, let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
    private func saveSetting(_ value: Any, _ key: String) {
        guard loaded else { return }
        defaults.set(value, forKey: key)
    }

    func isFavourite(_ item: BangumiItem) -> Bool { favourites.contains { $0.id == item.id } }
    func toggleFavourite(_ item: BangumiItem) {
        if isFavourite(item) { favourites.removeAll { $0.id == item.id } }
        else { favourites.insert(item, at: 0) }
    }
    func recordHistory(item: BangumiItem, episode: Episode, rule: String) {
        history.removeAll { $0.item.id == item.id && $0.episodeName == episode.name }
        history.insert(HistoryEntry(item: item, episodeName: episode.name,
                                    sourceRule: rule, date: Date()), at: 0)
        if history.count > 100 { history = Array(history.prefix(100)) }
    }

    var todayId: Int {
        // Calendar weekday: 1 = Sunday … 7 = Saturday → Bangumi 1 = Mon … 7 = Sun
        let w = Calendar.current.component(.weekday, from: Date())
        return w == 1 ? 7 : w - 1
    }
    var todayItems: [BangumiItem] { days.first { $0.id == todayId }?.items ?? [] }

    func loadCalendar() async {
        guard days.isEmpty else { return }
        loading = true
        defer { loading = false }
        guard let raw = await Net.json("https://api.bgm.tv/calendar",
                                       headers: ["User-Agent": "KazumiTV/1.0"]) as? [[String: Any]]
        else { message = L.t("loadFail"); return }
        var parsed: [CalendarDay] = []
        for day in raw {
            let weekday = day["weekday"] as? [String: Any]
            let wid = weekday?["id"] as? Int ?? 0
            let label = weekday?["cn"] as? String ?? "星期\(wid)"
            let list = (day["items"] as? [[String: Any]] ?? []).compactMap { decodeItem($0) }
            parsed.append(CalendarDay(id: wid, label: label, items: list))
        }
        days = parsed.sorted { $0.id < $1.id }
        if days.isEmpty { message = L.t("loadFail") }
    }

    /// Multi-language search: Bangumi (Chinese titles; query tried
    /// as typed, simplified and traditional) + Kitsu (free, no key;
    /// English/romaji/Japanese/Chinese titles). Merged + de-duped,
    /// so 繁體 / 简体 / English / 日本語 all find the same show.
    func search(_ keyword: String) async {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { results = []; return }
        loading = true
        defer { loading = false }
        var queries = [kw]
        for variant in [TitleVariants.simplified(kw), TitleVariants.traditional(kw)] {
            if !queries.contains(variant) { queries.append(variant) }
        }
        var merged: [BangumiItem] = []
        var seenTitles = Set<String>()
        func add(_ item: BangumiItem) {
            let key = TitleVariants.simplified(item.title).lowercased()
            if seenTitles.insert(key).inserted { merged.append(item) }
        }
        await withTaskGroup(of: [BangumiItem].self) { group in
            for query in queries {
                group.addTask { await Self.bangumiSearch(query) }
            }
            group.addTask { await Self.kitsuSearch(kw) }
            for await list in group { list.forEach(add) }
        }
        results = merged
        message = results.isEmpty ? "\(L.t("noResult"))「\(kw)」" : ""
    }

    static func bangumiSearch(_ kw: String) async -> [BangumiItem] {
        let url = "https://api.bgm.tv/search/subject/\(Net.enc(kw))?type=2&responseGroup=large"
        guard let obj = await Net.json(url, headers: ["User-Agent": "KazumiTV/1.0"]) as? [String: Any],
              let list = obj["list"] as? [[String: Any]] else { return [] }
        return list.compactMap { raw in
            guard let d = try? JSONSerialization.data(withJSONObject: raw),
                  var item = try? JSONDecoder().decode(BangumiItem.self, from: d)
            else { return nil }
            if let rating = raw["rating"] as? [String: Any] {
                item.ratingScore = (rating["score"] as? NSNumber)?.doubleValue
            }
            item.altTitles = [item.title, item.name].filter { !$0.isEmpty }
            return item
        }
    }

    static func kitsuSearch(_ kw: String) async -> [BangumiItem] {
        let url = "https://kitsu.io/api/edge/anime?filter%5Btext%5D=\(Net.enc(kw))&page%5Blimit%5D=10"
        guard let obj = await Net.json(url, headers: ["Accept": "application/vnd.api+json"]) as? [String: Any],
              let data = obj["data"] as? [[String: Any]] else { return [] }
        return data.compactMap { entry in
            guard let attrs = entry["attributes"] as? [String: Any],
                  let titles = attrs["titles"] as? [String: Any] else { return nil }
            let zh = titles["zh_cn"] as? String
            let en = titles["en"] as? String
            let romaji = titles["en_jp"] as? String
            let ja = titles["ja_jp"] as? String
            let primary = zh ?? en ?? romaji ?? ja ?? ""
            guard !primary.isEmpty else { return nil }
            let poster = (attrs["posterImage"] as? [String: Any])?["large"] as? String
            var item = BangumiItem(
                id: -((entry["id"] as? String).flatMap(Int.init) ?? 0),
                name: ja ?? romaji ?? primary,
                nameCn: zh,
                summary: attrs["synopsis"] as? String,
                images: BangumiItem.Images(large: poster, common: poster, medium: poster),
                airDate: attrs["startDate"] as? String)
            if let rating = (attrs["averageRating"] as? String).flatMap(Double.init) {
                item.ratingScore = rating / 10
            }
            var alts = [zh, en, romaji, ja].compactMap { $0 }
            alts.append(contentsOf: attrs["abbreviatedTitles"] as? [String] ?? [])
            item.altTitles = alts
            item.titleEn = en
            item.titleRomaji = romaji
            item.titleJa = ja
            item.titleZhTw = titles["zh_tw"] as? String
            item.summaryEn = attrs["synopsis"] as? String
            return item
        }
    }

    private func decodeItem(_ raw: [String: Any]) -> BangumiItem? {
        guard let d = try? JSONSerialization.data(withJSONObject: raw),
              var item = try? JSONDecoder().decode(BangumiItem.self, from: d) else { return nil }
        if let rating = raw["rating"] as? [String: Any] {
            item.ratingScore = (rating["score"] as? NSNumber)?.doubleValue
        }
        return item
    }
}

// MARK: - Title matching

enum TitleVariants {
    /// Source sites often name a show differently from Bangumi.
    /// Try: full title, season suffix stripped, punctuation/spaces
    /// removed, leading segment before a colon/dash, Japanese name.
    static func traditional(_ s: String) -> String {
        let mutable = NSMutableString(string: s)
        CFStringTransform(mutable, nil, "Simplified-Traditional" as CFString, false)
        return mutable as String
    }

    static func simplified(_ s: String) -> String {
        let mutable = NSMutableString(string: s)
        CFStringTransform(mutable, nil, "Traditional-Simplified" as CFString, false)
        return mutable as String
    }

    static func make(title: String, name: String) -> [String] {
        var out: [String] = []
        func add(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.count >= 2 && !out.contains(t) { out.append(t) }
        }
        add(title)
        var stripped = title
        for suffix in [" 第六季", " 第五季", " 第四季", " 第三季", " 第二季", " 第一季",
                       "第6季", "第5季", "第4季", "第3季", "第2季", "第1季",
                       " Season 2", " Season 3", " 2nd Season", " 3rd Season"] {
            stripped = stripped.replacingOccurrences(of: suffix, with: "")
        }
        // Trailing roman/arabic season markers e.g. "… II", "… 2"
        stripped = stripped.replacingOccurrences(
            of: #"\s+(II|III|IV|2|3|4)$"#, with: "", options: .regularExpression)
        add(stripped)
        let noPunct = stripped.components(separatedBy: CharacterSet(charactersIn: "：:・·-—~～!！?？,，.。'\"「」『』【】()（）[] "))
            .filter { !$0.isEmpty }.joined()
        add(noPunct)
        if let cut = stripped.firstIndex(where: { "：:—~～".contains($0) }) {
            add(String(stripped[..<cut]))
        }
        if name != title { add(name) }
        // Most source sites index simplified Chinese.
        let simplified = out.map { Self.simplified($0) }
        for v in simplified { add(v) }
        return out
    }
}

// MARK: - Sources (API-mode KazumiRules, verified live 2026-12-13)
//
// giriGiriLove: search + detail APIs, episodes are direct m3u8.
// bnl (bangumi.nl): search + series APIs, episode path is m3u8.
// moonci: suggest API + detail page episode links (MacCMS play pages).
// mgnacg: suggest API + /media/<id>.html episode links (MacCMS).
// huazidm needs captcha, sorani unreachable — not included.

enum Sources {
    static func search(rule: String, keyword: String) async -> [SourceResult] {
        switch rule {
        case "giriGiriLove": return await giri(keyword)
        case "bnl": return await bnl(keyword)
        case "moonci": return await macCMS(
            rule: "moonci", keyword: keyword,
            suggest: "https://www.moonci.com/index.php/ajax/suggest?mid=1&wd=",
            detail: { "https://www.moonci.com/anime/\($0).html" },
            base: "https://www.moonci.com",
            episodePattern: #"href="(/anime/\d+/play/(\d+)-\d+\.html)"[^>]*>([^<]+)</a>"#)
        case "mgnacg": return await macCMS(
            rule: "mgnacg", keyword: keyword,
            suggest: "https://www.mgnacg.com/index.php/ajax/suggest?mid=1&wd=",
            detail: { "https://www.mgnacg.com/media/\($0).html" },
            base: "https://www.mgnacg.com",
            episodePattern: #"href="(/bangumi/\d+-(\d+)-\d+/)"[^>]*>([^<]+)</a>"#)
        default: return []
        }
    }

    static func giri(_ keyword: String) async -> [SourceResult] {
        guard let obj = await Net.json(
                "https://m3u8.girigirilove.com/api.php/Vod/get_list?vod_name=\(Net.enc(keyword))&offset=0&limit=24") as? [String: Any],
              let info = obj["info"] as? [String: Any],
              let rows = info["rows"] as? [[String: Any]] else { return [] }
        var out: [SourceResult] = []
        for row in rows.prefix(6) {
            guard let vid = (row["vod_id"] as? NSNumber)?.intValue else { continue }
            let title = row["vod_name"] as? String ?? keyword
            guard let detail = await Net.json(
                    "https://m3u8.girigirilove.com/api.php/Vod/get_detail?vod_id=\(vid)") as? [String: Any],
                  let inf = detail["info"] as? [String: Any],
                  let playUrl = inf["vod_play_url"] as? String else { continue }
            let roadNames = (inf["vod_play_from"] as? String ?? "")
                .components(separatedBy: "$$$")
            for (i, road) in playUrl.components(separatedBy: "$$$").enumerated() {
                let eps = road.components(separatedBy: "#").compactMap { part -> Episode? in
                    let kv = part.components(separatedBy: "$")
                    guard kv.count >= 2, kv[1].hasPrefix("http") else { return nil }
                    return Episode(name: kv[0], url: kv[1])
                }
                if !eps.isEmpty {
                    out.append(SourceResult(
                        rule: "giriGiriLove", title: title,
                        road: i < roadNames.count && !roadNames[i].isEmpty ? roadNames[i] : "線路\(i + 1)",
                        episodes: eps))
                }
            }
        }
        return out
    }

    static func bnl(_ keyword: String) async -> [SourceResult] {
        let headers = ["x-bangumi-app": "client"]
        guard let obj = await Net.json(
                "https://bangumi.nl/api/animes/search?keyword=\(Net.enc(keyword))&page=1",
                headers: headers) as? [String: Any],
              let data = obj["data"] as? [String: Any],
              let list = data["list"] as? [[String: Any]] else { return [] }
        var out: [SourceResult] = []
        for row in list.prefix(6) {
            guard let aid = row["id"] as? String else { continue }
            let title = (row["title_cn"] as? String) ?? (row["title_jp"] as? String) ?? keyword
            guard let detail = await Net.json(
                    "https://bangumi.nl/api/series/by-anime/\(aid)",
                    headers: headers) as? [String: Any],
                  let epsRaw = detail["data"] as? [[String: Any]] else { continue }
            var eps: [Episode] = []
            for ep in epsRaw {
                let sort = (ep["sort"] as? NSNumber)?.intValue ?? (eps.count + 1)
                var stream: String?
                if let pathJson = ep["path"] as? String,
                   let d = pathJson.data(using: .utf8),
                   let paths = try? JSONSerialization.jsonObject(with: d) as? [String],
                   let first = paths.first {
                    stream = first.hasPrefix("http") ? first : "https://bangumi.nl/" + first
                }
                if let stream {
                    eps.append(Episode(name: "第\(sort)話", url: stream))
                }
            }
            if !eps.isEmpty {
                out.append(SourceResult(rule: "bnl", title: title, road: "主線", episodes: eps))
            }
        }
        return out
    }

    /// MacCMS suggest API → detail page → episode play-page links,
    /// grouped into roads by the road number inside each link.
    static func macCMS(rule: String, keyword: String, suggest: String,
                       detail: (String) -> String, base: String,
                       episodePattern: String) async -> [SourceResult] {
        guard let obj = await Net.json(suggest + Net.enc(keyword)) as? [String: Any],
              let list = obj["list"] as? [[String: Any]] else { return [] }
        var out: [SourceResult] = []
        for row in list.prefix(5) {
            guard let vid = (row["id"] as? NSNumber)?.intValue else { continue }
            let title = row["name"] as? String ?? keyword
            guard let html = await Net.get(detail("\(vid)")) else { continue }
            var roads: [String: [Episode]] = [:]
            var seen = Set<String>()
            for match in regexMatches(episodePattern, in: html) where match.count >= 4 {
                let href = match[1], road = match[2]
                let name = match[3].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, seen.insert(href).inserted else { continue }
                roads[road, default: []].append(
                    Episode(name: name, url: href.hasPrefix("http") ? href : base + href))
            }
            for road in roads.keys.sorted() {
                if let eps = roads[road], !eps.isEmpty {
                    out.append(SourceResult(rule: rule, title: title,
                                            road: "線路\(road)", episodes: eps))
                }
            }
        }
        return out
    }

    static func regexMatches(_ pattern: String, in text: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { m in
            (0..<m.numberOfRanges).map { i in
                Range(m.range(at: i), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }
}

// MARK: - Stream resolution (same approach as Kazumi HTTP resolver)

enum Resolver {
    static func isMedia(_ s: String) -> Bool {
        let path = URL(string: s)?.path.lowercased() ?? ""
        return path.hasSuffix(".m3u8") || path.hasSuffix(".mp4")
    }

    static func resolve(_ page: String, depth: Int = 0, referer: String = "") async -> String? {
        if isMedia(page) { return page }
        if let comps = URLComponents(string: page) {
            for item in comps.queryItems ?? [] {
                if let v = item.value, isMedia(v) { return v }
            }
        }
        guard depth < 3, let body = await Net.get(page, headers: referer.isEmpty ? [:] : ["Referer": referer]) else { return nil }
        if body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") {
            return page
        }
        // MacCMS player_aaaa (encrypt 1 = URL-encoded, 2 = base64+URL-encoded)
        if let segment = body.components(separatedBy: "player_aaaa=").dropFirst().first {
            let head = String(segment.prefix(4000))
            let encrypt = Sources.regexMatches(#""encrypt"\s*:\s*(\d)"#, in: head)
                .first.flatMap { Int($0[1]) } ?? 0
            if let raw = Sources.regexMatches(#""url"\s*:\s*"([^"]+)""#, in: head).first?[1] {
                var decoded = raw.replacingOccurrences(of: "\\/", with: "/")
                if encrypt == 2, let d = Data(base64Encoded: decoded),
                   let s = String(data: d, encoding: .utf8) { decoded = s }
                if encrypt >= 1 { decoded = decoded.removingPercentEncoding ?? decoded }
                if decoded.hasPrefix("http"), let stream = await resolve(decoded, depth: depth + 1, referer: referer) {
                    return stream
                }
            }
        }
        let unescaped = body
            .replacingOccurrences(of: "\\/", with: "/")
            .replacingOccurrences(of: "&amp;", with: "&")
        let media = Sources.regexMatches(
            #"https?://[^\s"'<>\\]+?\.(?:m3u8|mp4)(?:\?[^\s"'<>\\]*)?"#, in: unescaped)
            .map { $0[0] }
            .filter { !$0.lowercased().contains("ad") }
        if let m3u8 = media.first(where: { $0.contains(".m3u8") }) { return m3u8 }
        if let first = media.first { return first }
        // Follow player iframe
        if let src = Sources.regexMatches(#"<iframe[^>]+src="([^"]+)""#, in: unescaped).first?[1] {
            let absolute = src.hasPrefix("http") ? src
                : (URL(string: src, relativeTo: URL(string: page))?.absoluteString ?? src)
            return await resolve(absolute, depth: depth + 1, referer: referer)
        }
        return nil
    }
}

// MARK: - Danmaku (DanDanPlay, same endpoints as Flutter danmaku_api.dart;
// unauthenticated requests may be rejected — then count is 0, no crash)

enum Danmaku {
    // Official DanDanPlay API needs signed credentials (403 without).
    // The uosc_danmaku project's public proxy serves the same API
    // free without an account (verified live 2026-12-13: search,
    // episode list and 7304 comments for Frieren ep.1).
    static let base = "https://danmaku-api.152468.xyz/api/v2"

    static func fetch(title: String, episode: Int) async -> [DanmakuItem] {
        var animeId: Int?
        for keyword in [TitleVariants.simplified(title), title] {
            guard let obj = await Net.json(
                    "\(base)/search/anime?keyword=\(Net.enc(keyword))") as? [String: Any],
                  let animes = obj["animes"] as? [[String: Any]],
                  let first = animes.first,
                  let aid = (first["animeId"] as? NSNumber)?.intValue else { continue }
            animeId = aid
            break
        }
        guard let animeId else { return [] }
        var episodeId: Int?
        if let info = await Net.json("\(base)/bangumi/\(animeId)") as? [String: Any],
           let bangumi = info["bangumi"] as? [String: Any],
           let episodes = bangumi["episodes"] as? [[String: Any]] {
            let match = episodes.first {
                Int($0["episodeNumber"] as? String ?? "") == episode
            } ?? (episode >= 1 && episode <= episodes.count ? episodes[episode - 1] : nil)
            episodeId = (match?["episodeId"] as? NSNumber)?.intValue
        }
        let resolvedId = episodeId ?? animeId * 10000 + episode
        guard let obj = await Net.json(
                "\(base)/comment/\(resolvedId)?withRelated=true") as? [String: Any],
              let comments = obj["comments"] as? [[String: Any]] else { return [] }
        return comments.compactMap { c in
            guard let text = c["m"] as? String,
                  let p = c["p"] as? String else { return nil }
            let parts = p.components(separatedBy: ",")
            guard parts.count >= 3, let t = Double(parts[0]) else { return nil }
            return DanmakuItem(time: t, type: Int(parts[1]) ?? 1,
                               color: Int(parts[2]) ?? 0, text: text)
        }.sorted { $0.time < $1.time }
    }
}

// MARK: - External players

struct ExternalPlayer: Identifiable {
    let id: String; let name: String; let scheme: String
    func url(_ media: String) -> URL? {
        let enc = media.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? media
        switch id {
        case "infuse": return URL(string: "infuse://x-callback-url/play?url=\(enc)")
        case "vlc": return URL(string: "vlc-x-callback://x-callback-url/stream?url=\(enc)")
        case "vidhub": return URL(string: "open-vidhub://x-callback-url/open?url=\(enc)")
        case "senplayer": return URL(string: "senplayer://x-callback-url/play?url=\(enc)")
        default: return URL(string: "\(scheme)://x-callback-url/play?url=\(enc)")
        }
    }
    static let all = [
        ExternalPlayer(id: "infuse", name: "Infuse", scheme: "infuse"),
        ExternalPlayer(id: "vlc", name: "VLC", scheme: "vlc-x-callback"),
        ExternalPlayer(id: "vidhub", name: "VidHub", scheme: "open-vidhub"),
        ExternalPlayer(id: "senplayer", name: "SenPlayer", scheme: "senplayer"),
        ExternalPlayer(id: "outplayer", name: "OutPlayer", scheme: "outplayer"),
        ExternalPlayer(id: "fileball", name: "Fileball", scheme: "fileball"),
        ExternalPlayer(id: "hamhub", name: "HamHub", scheme: "hamhub"),
    ]
    var installed: Bool {
        guard let u = URL(string: "\(scheme)://x-callback-url") else { return false }
        return UIApplication.shared.canOpenURL(u)
    }
}

// MARK: - Shared views

struct CoverCard: View {
    let item: BangumiItem
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            AsyncImage(url: item.cover) { image in
                image.resizable().aspectRatio(3 / 4, contentMode: .fill)
            } placeholder: {
                ZStack {
                    Rectangle().fill(Color.gray.opacity(0.3))
                    Image(systemName: "play.tv").font(.largeTitle)
                }.aspectRatio(3 / 4, contentMode: .fill)
            }
            .frame(width: 240, height: 320)
            .clipped()
            LinearGradient(colors: [.clear, .black.opacity(0.85)],
                           startPoint: .center, endPoint: .bottom)
                .frame(width: 240, height: 320)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.headline).foregroundColor(.white)
                    .lineLimit(2)
                if let score = item.ratingScore, score > 0 {
                    Text(String(format: "★ %.1f", score))
                        .font(.subheadline.bold()).foregroundColor(.orange)
                }
            }
            .padding(14)
            .frame(width: 240, alignment: .leading)
        }
        .frame(width: 240, height: 320)
        .cornerRadius(16)
        .shadow(color: .black.opacity(0.5), radius: 12, y: 6)
    }
}

struct ItemGrid: View {
    let items: [BangumiItem]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 36)], spacing: 32) {
            ForEach(items) { item in
                NavigationLink(value: item) { CoverCard(item: item) }
                    .buttonStyle(.card)
            }
        }
    }
}

// MARK: - Player (AVPlayer + danmaku overlay)

struct PlayRequest: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    let bgmId: Int
    let episode: Int
    var showTitle: String = ""
    var stream: String = ""
    var referer: String = ""
}

struct PlayerView: View {
    let request: PlayRequest
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var uploads: UploadStore
    @Environment(\.dismiss) var dismiss
    @State private var player: AVPlayer?
    @State private var showInfo = false
    @State private var infoText = ""
    @State private var audioOptions: [AVMediaSelectionOption] = []
    @State private var subtitleOptions: [AVMediaSelectionOption] = []
    @State private var danmaku: [DanmakuItem] = []
    @State private var now: Double = 0
    @State private var showCount = true
    private let ticker = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player).ignoresSafeArea()
            } else {
                Color.black.ignoresSafeArea()
                ProgressView()
            }
            if store.danmakuOn {
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        ForEach(visibleDanmaku) { item in
                            Text(item.text)
                                .font(.system(size: 34, weight: .bold))
                                .foregroundColor(color(item.color))
                                .shadow(color: .black, radius: 2, x: 1, y: 1)
                                .lineLimit(1)
                                .offset(x: xOffset(item, width: geo.size.width),
                                        y: yOffset(item, height: geo.size.height))
                        }
                        if showCount {
                            Text("\(L.t("danmakuCount")) \(danmaku.count) \(L.t("countUnit"))")
                                .font(.headline).foregroundColor(.white)
                                .shadow(color: .black, radius: 2)
                                .padding(.leading, 60).padding(.top, 40)
                        }
                    }
                }
                .allowsHitTesting(false)
            }
            VStack {
                HStack(spacing: 20) {
                    Spacer()
                    Button {
                        showInfo.toggle()
                        if showInfo { refreshInfo() }
                    } label: { Label(L.t("mediaInfo"), systemImage: "info.circle") }
                    Button {
                        Task {
                            await uploads.downloadAndUpload(
                                stream: request.stream.isEmpty ? request.url.absoluteString : request.stream,
                                title: request.title, referer: request.referer)
                        }
                    } label: { Label(L.t("uploadToStorage"), systemImage: "icloud.and.arrow.up") }
                    .disabled(uploads.busy)
                }
                if uploads.busy || !uploads.status.isEmpty {
                    Text(uploads.status).foregroundColor(.white)
                        .shadow(color: .black, radius: 2)
                }
                if showInfo {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(infoText).font(.headline).foregroundColor(.white)
                        if !audioOptions.isEmpty {
                            Text(L.t("audioTrack")).font(.subheadline).foregroundColor(.secondary)
                            HStack(spacing: 16) {
                                ForEach(Array(audioOptions.enumerated()), id: \.offset) { _, opt in
                                    Button(opt.displayName) { select(opt, audible: true) }
                                }
                            }
                        }
                        if !subtitleOptions.isEmpty {
                            Text(L.t("subtitleTrack")).font(.subheadline).foregroundColor(.secondary)
                            HStack(spacing: 16) {
                                Button(L.t("subtitleOff")) { select(nil, audible: false) }
                                ForEach(Array(subtitleOptions.enumerated()), id: \.offset) { _, opt in
                                    Button(opt.displayName) { select(opt, audible: false) }
                                }
                            }
                        }
                    }
                    .padding(28)
                    .background(Color.black.opacity(0.75))
                    .cornerRadius(16)
                    .frame(maxWidth: 1100, alignment: .leading)
                }
                Spacer()
            }
            .padding(48)
        }
        .onAppear {
            let p = AVPlayer(url: request.url)
            player = p
            p.play()
        }
        .onDisappear { player?.pause() }
        .onExitCommand { dismiss() }
        .onReceive(ticker) { _ in
            if let player {
                let t = CMTimeGetSeconds(player.currentTime())
                if t.isFinite { now = t }
            }
        }
        .task {
            if store.danmakuOn {
                danmaku = await Danmaku.fetch(title: request.showTitle, episode: request.episode)
            }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            showCount = false
        }
    }

    private func refreshInfo() {
        guard let item = player?.currentItem else { infoText = L.t("unknown"); return }
        let size = item.presentationSize
        var lines = ["\(request.title)"]
        lines.append("\(L.t("resolution")): \(size.width > 0 ? "\(Int(size.width))×\(Int(size.height))" : L.t("unknown"))")
        if let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .audible) {
            audioOptions = group.options
            lines.append("\(L.t("audioTrack")): \(group.options.map(\.displayName).joined(separator: ", "))")
        } else {
            lines.append("\(L.t("audioTrack")): \(L.t("unknown"))")
        }
        if let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .legible) {
            subtitleOptions = group.options
            lines.append("\(L.t("subtitleTrack")): \(group.options.isEmpty ? L.t("none") : group.options.map(\.displayName).joined(separator: ", "))")
        } else {
            lines.append("\(L.t("subtitleTrack")): \(L.t("none"))")
        }
        infoText = lines.joined(separator: "\n")
    }
    private func select(_ option: AVMediaSelectionOption?, audible: Bool) {
        guard let item = player?.currentItem,
              let group = item.asset.mediaSelectionGroup(
                forMediaCharacteristic: audible ? .audible : .legible) else { return }
        item.select(option, in: group)
    }

    private var visibleDanmaku: [DanmakuItem] {
        danmaku.filter { now - $0.time >= 0 && now - $0.time < 9 }
            .prefix(40).map { $0 }
    }
    private func xOffset(_ item: DanmakuItem, width: CGFloat) -> CGFloat {
        if item.type == 4 || item.type == 5 { return width / 2 - 200 }
        let progress = (now - item.time) / 9
        return width - CGFloat(progress) * (width + 500)
    }
    private func yOffset(_ item: DanmakuItem, height: CGFloat) -> CGFloat {
        let lane = CGFloat(abs(item.text.hashValue) % 10)
        if item.type == 4 { return height - 140 - lane * 46 }
        return 70 + lane * 46
    }
    private func color(_ rgb: Int) -> Color {
        rgb == 0 ? .white : Color(
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255)
    }
}

// MARK: - Detail

struct DetailView: View {
    let item: BangumiItem
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var uploads: UploadStore
    @State private var detail: BangumiItem?
    @State private var score: Double?
    @State private var dateText = ""
    @State private var tags: [String] = []
    @State private var sources: [SourceResult] = []
    @State private var loadingSources = true
    @State private var status = ""
    @State private var manualKeyword = ""
    @State private var picker: (episode: Episode, rule: String, stream: String, referer: String)?
    @State private var playing: PlayRequest?
    @State private var resolving = false
    @State private var selectedSource: SourceResult?
    @State private var selectedRule: String?
    @Environment(\.dismiss) private var dismissDetail

    var shown: BangumiItem { detail ?? item }
    var groupedRules: [String] {
        var seen: [String] = []
        for src in sources where !seen.contains(src.rule) { seen.append(src.rule) }
        return seen
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                HStack(alignment: .top, spacing: 36) {
                    CoverCard(item: shown)
                    VStack(alignment: .leading, spacing: 14) {
                        Text(shown.title).font(.largeTitle.bold())
                        if shown.name != shown.title {
                            Text(shown.name).font(.title3).foregroundColor(.secondary)
                        }
                        HStack(spacing: 24) {
                            if let score, score > 0 {
                                Text(String(format: "★ %.1f", score)).foregroundColor(.orange)
                            }
                            if !dateText.isEmpty { Text(dateText) }
                        }.font(.headline)
                        if !tags.isEmpty {
                            Text(tags.prefix(8).joined(separator: " · "))
                                .font(.subheadline).foregroundColor(.secondary)
                        }
                        if let summary = shown.localizedSummary, !summary.isEmpty {
                            Text(summary).font(.body).lineLimit(10)
                        }
                        HStack(spacing: 24) {
                            Button {
                                // Go to source selection; never auto-play.
                                selectedSource = nil; selectedRule = nil
                                status = sources.isEmpty ? status : L.t("pickSourceBelow")
                            } label: {
                                Label(L.t("startWatch"), systemImage: "play.fill")
                            }
                            .disabled(sources.isEmpty || resolving)
                            Button {
                                store.toggleFavourite(shown)
                            } label: {
                                Label(store.isFavourite(shown) ? L.t("faved") : L.t("fav"),
                                      systemImage: store.isFavourite(shown) ? "heart.fill" : "heart")
                            }
                        }
                    }
                }

                Divider()
                Text(L.t("sources")).font(.title2.bold())
                if loadingSources { ProgressView(L.t("searchingSources")) }
                if !status.isEmpty { Text(status).foregroundColor(.secondary) }
                if resolving { ProgressView(L.t("resolving")) }

                if let source = selectedSource {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 24) {
                            Button { selectedSource = nil } label: {
                                Label(L.t("backRoads"), systemImage: "chevron.left")
                            }
                            Text("\(source.rule) · \(source.title) · \(source.road)（\(source.episodes.count) \(L.t("episodes"))）")
                                .font(.title3.bold())
                        }
                        Text(L.t("pickEpisode")).foregroundColor(.secondary)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)],
                                  alignment: .leading, spacing: 16) {
                            ForEach(source.episodes) { ep in
                                Button(ep.name) { Task { await play(ep, rule: source.rule, referer: source.referer) } }
                                    .disabled(resolving)
                            }
                        }
                    }
                } else if let rule = selectedRule {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 24) {
                            Button { selectedRule = nil } label: {
                                Label(L.t("backSources"), systemImage: "chevron.left")
                            }
                            Text(rule).font(.title3.bold())
                        }
                        Text(L.t("pickRoad")).foregroundColor(.secondary)
                        ForEach(sources.filter { $0.rule == rule }) { source in
                            Button { selectedSource = source; status = "" } label: {
                                HStack(spacing: 24) {
                                    Image(systemName: "list.bullet.rectangle")
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(source.title).font(.headline)
                                        Text("\(source.road) · \(source.episodes.count) \(L.t("episodes"))")
                                            .font(.subheadline).foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                }.padding(.vertical, 8)
                            }.buttonStyle(.card)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(groupedRules, id: \.self) { rule in
                            let group = sources.filter { $0.rule == rule }
                            Button { selectedRule = rule; status = "" } label: {
                                HStack(spacing: 24) {
                                    Image(systemName: "play.rectangle.on.rectangle")
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(rule).font(.headline)
                                        Text("\(group.count) \(L.t("roads")) · \(group.first?.title ?? "")")
                                            .font(.subheadline).foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                }.padding(.vertical, 8)
                            }.buttonStyle(.card)
                        }
                    }
                }

                Divider()
                Text(L.t("changeKeyword")).font(.title3.bold())
                HStack(spacing: 24) {
                    TextField(L.t("keywordHint"), text: $manualKeyword)
                        .frame(maxWidth: 700)
                    Button(L.t("researchSources")) {
                        Task { await loadSources(keyword: manualKeyword) }
                    }
                    .disabled(manualKeyword.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .padding(48)
        }
        .background(
            AsyncImage(url: shown.cover) { image in
                image.resizable().aspectRatio(contentMode: .fill)
                    .blur(radius: 60).opacity(0.35)
            } placeholder: { Color.black }
            .ignoresSafeArea()
        )
        .task {
            manualKeyword = item.title
            await loadDetail()
            await loadSources(keyword: nil)
        }
        .onExitCommand {
            if selectedSource != nil { selectedSource = nil }
            else if selectedRule != nil { selectedRule = nil }
            else { dismissDetail() }
        }
        .fullScreenCover(item: $playing) { req in
            PlayerView(request: req).environmentObject(store).environmentObject(uploads)
        }
        .confirmationDialog(L.t("choosePlayer"), isPresented: Binding(
            get: { picker != nil },
            set: { if !$0 { picker = nil } })) {
            Button(L.t("internalDanmaku")) {
                if let picker { startInternal(picker) }
            }
            ForEach(ExternalPlayer.all.filter(\.installed)) { player in
                Button(player.name) {
                    if let picker, let u = player.url(picker.stream) {
                        UIApplication.shared.open(u)
                    }
                }
            }
            Button(L.t("uploadToStorage")) {
                if let picker {
                    Task {
                        await uploads.downloadAndUpload(
                            stream: picker.stream,
                            title: "\(shown.title) \(picker.episode.name)",
                            referer: picker.referer)
                    }
                }
            }
            Button(L.t("cancel"), role: .cancel) {}
        } message: {
            Text(picker?.stream ?? "")
        }
    }

    func loadDetail() async {
        guard item.id > 0, let obj = await Net.json("https://api.bgm.tv/v0/subjects/\(item.id)",
                                       headers: ["User-Agent": "KazumiTV/1.0"]) as? [String: Any]
        else { return }
        var merged = item
        if let s = obj["summary"] as? String, !s.isEmpty { merged.summary = s }
        if let n = obj["name_cn"] as? String, !n.isEmpty { merged.nameCn = n }
        if let images = obj["images"] as? [String: Any] {
            merged.images = BangumiItem.Images(
                large: images["large"] as? String,
                common: images["common"] as? String,
                medium: images["medium"] as? String)
        }
        // 台灣譯名 sometimes in Bangumi infobox aliases.
        if let infobox = obj["infobox"] as? [[String: Any]] {
            for entry in infobox where (entry["key"] as? String)?.contains("别名") == true {
                if let values = entry["value"] as? [[String: Any]] {
                    for v in values {
                        let k = v["k"] as? String ?? ""
                        if k.contains("台") || k.contains("繁") {
                            merged.titleZhTw = v["v"] as? String
                        }
                    }
                }
            }
        }
        // Fill en/romaji/ja titles + English synopsis from Kitsu.
        if merged.titleEn == nil,
           let found = await AppStore.kitsuSearch(merged.name).first {
            merged.titleEn = found.titleEn
            merged.titleRomaji = found.titleRomaji
            merged.titleJa = found.titleJa
            if merged.titleZhTw == nil { merged.titleZhTw = found.titleZhTw }
            merged.summaryEn = found.summaryEn
        }
        detail = merged
        dateText = (obj["date"] as? String) ?? item.airDate ?? ""
        if let rating = obj["rating"] as? [String: Any] {
            score = (rating["score"] as? NSNumber)?.doubleValue
        }
        if let rawTags = obj["tags"] as? [[String: Any]] {
            tags = rawTags.compactMap { $0["name"] as? String }
        }
    }

    func loadSources(keyword: String?) async {
        selectedSource = nil
        selectedRule = nil
        let cacheKey = "\(item.id)|\(keyword ?? item.title)|\(store.enabledRules.sorted().joined(separator: ","))"
        if let cached = SourceCache.shared.get(cacheKey) {
            sources = cached
            loadingSources = false
            status = cached.isEmpty ? L.t("noSource") : ""
            return
        }
        loadingSources = true
        status = ""
        sources = []
        defer { loadingSources = false }
        var variants = keyword.map { [TitleVariants.simplified($0), $0] }
            ?? TitleVariants.make(title: item.title, name: item.name)
        if keyword == nil {
            for alt in item.altTitles {
                let simp = TitleVariants.simplified(alt)
                if !variants.contains(simp) { variants.append(simp) }
            }
        }
        // First pass: most likely variants only, so first results
        // land in seconds instead of after every variant × rule.
        variants = Array(variants.prefix(4))
        let rules = RuleStore.shared.all.filter { store.enabledRules.contains($0.name) }
        let order = Dictionary(uniqueKeysWithValues:
            RuleStore.shared.all.enumerated().map { ($0.element.name, $0.offset) })
        var seen = Set<String>()
        // Stream results in as each rule finishes; priority rules
        // are first in `rules` and all run in parallel (8s timeout).
        await withTaskGroup(of: [SourceResult].self) { group in
            for rule in rules {
                group.addTask {
                    for variant in variants {
                        let results = await RuleEngine.search(rule: rule, keyword: variant)
                        if !results.isEmpty { return results }
                    }
                    return []
                }
            }
            for await results in group {
                let fresh = results.filter { seen.insert($0.id).inserted }
                if !fresh.isEmpty {
                    sources = (sources + fresh)
                        .sorted { (order[$0.rule] ?? 999) < (order[$1.rule] ?? 999) }
                }
            }
        }
        SourceCache.shared.set(cacheKey, sources)
        if sources.isEmpty { status = L.t("noSource") }
    }

    func play(_ ep: Episode, rule: String, referer: String = "") async {
        resolving = true
        status = ""
        defer { resolving = false }
        guard let stream = await Resolver.resolve(ep.url, referer: referer) else {
            status = L.t("resolveFail")
            return
        }
        store.recordHistory(item: shown, episode: ep, rule: rule)
        let choice = (episode: ep, rule: rule, stream: stream, referer: referer)
        switch store.defaultPlayer {
        case "internal":
            startInternal(choice)
        case "ask":
            picker = choice
        default:
            if let player = ExternalPlayer.all.first(where: { $0.id == store.defaultPlayer }),
               player.installed, let u = player.url(stream) {
                _ = await UIApplication.shared.open(u)
            } else {
                picker = choice
            }
        }
    }

    func startInternal(_ choice: (episode: Episode, rule: String, stream: String, referer: String)) {
        guard let url = URL(string: choice.stream) else { return }
        playing = PlayRequest(url: url,
                              title: "\(shown.title) \(choice.episode.name)",
                              bgmId: item.id,
                              episode: choice.episode.number,
                              showTitle: shown.title,
                              stream: choice.stream, referer: choice.referer)
    }
}

// MARK: - Tabs

struct RecommendView: View {
    @EnvironmentObject var store: AppStore
    @State private var path = NavigationPath()
    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    Text(L.t("today")).font(.largeTitle.bold())
                    if store.loading && store.days.isEmpty { ProgressView(L.t("loading")) }
                    if !store.message.isEmpty && store.days.isEmpty {
                        Text(store.message).foregroundColor(.secondary)
                        Button(L.t("reload")) { Task { await store.loadCalendar() } }
                    }
                    ItemGrid(items: store.todayItems)
                    ForEach(store.days.filter { $0.id != store.todayId }) { day in
                        Text(day.label).font(.title2.bold()).padding(.top, 16)
                        ItemGrid(items: Array(day.items.prefix(12)))
                    }
                }
                .padding(48)
            }
            .navigationDestination(for: BangumiItem.self) { DetailView(item: $0) }
        }
        .task { await store.loadCalendar() }
    }
}

struct TimelineView: View {
    @EnvironmentObject var store: AppStore
    @State private var path = NavigationPath()
    @State private var selectedDay: Int?
    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    Text(L.t("timeline")).font(.largeTitle.bold())
                    HStack(spacing: 16) {
                        ForEach(store.days) { day in
                            Button(day.label) { selectedDay = day.id }
                                .buttonStyle(.bordered)
                                .tint((selectedDay ?? store.todayId) == day.id ? .green : .gray)
                        }
                    }
                    if store.loading && store.days.isEmpty { ProgressView(L.t("loading")) }
                    ItemGrid(items: store.days.first {
                        $0.id == (selectedDay ?? store.todayId)
                    }?.items ?? [])
                }
                .padding(48)
            }
            .navigationDestination(for: BangumiItem.self) { DetailView(item: $0) }
        }
        .task { await store.loadCalendar() }
    }
}

struct SearchView: View {
    @EnvironmentObject var store: AppStore
    @State private var path = NavigationPath()
    @State private var query = ""
    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    Text(L.t("search")).font(.largeTitle.bold())
                    HStack(spacing: 24) {
                        TextField(L.t("searchHint"), text: $query)
                            .frame(maxWidth: 800)
                            .onSubmit { Task { await store.search(query) } }
                        Button(L.t("search")) { Task { await store.search(query) } }
                            .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
                        if !query.isEmpty {
                            Button(L.t("clear")) { query = ""; store.results = []; store.message = "" }
                        }
                    }
                    if store.loading { ProgressView(L.t("searching")) }
                    if !store.message.isEmpty {
                        Text(store.message).foregroundColor(.secondary)
                    }
                    ItemGrid(items: store.results)
                }
                .padding(48)
            }
            .navigationDestination(for: BangumiItem.self) { DetailView(item: $0) }
        }
        // Debounced live results without .searchable (which ate
        // Cangjie composition characters on tvOS).
        .onChange(of: query) { newValue in
            Task {
                try? await Task.sleep(nanoseconds: 900_000_000)
                if query == newValue && !newValue.trimmingCharacters(in: .whitespaces).isEmpty {
                    await store.search(newValue)
                }
            }
        }
    }
}

struct CollectView: View {
    @EnvironmentObject var store: AppStore
    @State private var path = NavigationPath()
    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    Text(L.t("collect")).font(.largeTitle.bold())
                    if store.favourites.isEmpty {
                        Text(L.t("noFav"))
                            .foregroundColor(.secondary)
                    } else {
                        ItemGrid(items: store.favourites)
                    }
                    Text(L.t("history")).font(.title2.bold()).padding(.top, 16)
                    if store.history.isEmpty {
                        Text(L.t("noHistory")).foregroundColor(.secondary)
                    }
                    ForEach(store.history) { entry in
                        NavigationLink(value: entry.item) {
                            HStack(spacing: 24) {
                                AsyncImage(url: entry.item.cover) { image in
                                    image.resizable().aspectRatio(3 / 4, contentMode: .fill)
                                } placeholder: {
                                    Rectangle().fill(Color.gray.opacity(0.3))
                                }
                                .frame(width: 90, height: 120).clipped().cornerRadius(8)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(entry.item.title).font(.headline)
                                    Text("\(entry.sourceRule) · \(entry.episodeName)")
                                        .font(.subheadline).foregroundColor(.secondary)
                                    Text(entry.date, style: .date)
                                        .font(.subheadline).foregroundColor(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(.card)
                    }
                }
                .padding(48)
            }
            .navigationDestination(for: BangumiItem.self) { DetailView(item: $0) }
        }
    }
}

struct MyView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var uploads: UploadStore
    @State private var path = NavigationPath()
    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    Text(L.t("mine")).font(.largeTitle.bold())

                    Text(L.t("language")).font(.title2.bold())
                    HStack(spacing: 16) {
                        ForEach(AppLanguage.allCases, id: \.rawValue) { lang in
                            Button(lang.label) { store.language = lang }
                                .buttonStyle(.bordered)
                                .tint(store.language == lang ? .green : .gray)
                        }
                    }

                    Text(L.t("playback")).font(.title2.bold()).padding(.top, 12)
                    Toggle(L.t("danmaku"), isOn: $store.danmakuOn)
                        .frame(maxWidth: 700)
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L.t("defaultPlayer")).font(.headline)
                        HStack(spacing: 16) {
                            playerButton(L.t("askEach"), id: "ask")
                            playerButton(L.t("internal"), id: "internal")
                            ForEach(ExternalPlayer.all.filter(\.installed)) { player in
                                playerButton(player.name, id: player.id)
                            }
                        }
                    }

                    NavigationLink(value: "uploads") {
                        Label("\(L.t("myUploads")) (\(uploads.records.count))",
                              systemImage: "qrcode")
                    }
                    .buttonStyle(.card)
                    if uploads.busy || !uploads.status.isEmpty {
                        Text(uploads.status).foregroundColor(.secondary)
                    }

                    NavigationLink(value: "rules") {
                        Label("\(L.t("ruleSettings")) (\(RuleStore.shared.all.count))",
                              systemImage: "list.bullet.rectangle")
                    }
                    .buttonStyle(.card)

                    Text(L.t("data")).font(.title2.bold()).padding(.top, 12)
                    HStack(spacing: 24) {
                        Button(L.t("clearHistory"), role: .destructive) { store.history = [] }
                        Button(L.t("clearFav"), role: .destructive) { store.favourites = [] }
                    }
                    Text(L.t("about"))
                        .font(.subheadline).foregroundColor(.secondary)
                }
                .padding(48)
            }
            .navigationDestination(for: BangumiItem.self) { DetailView(item: $0) }
            .navigationDestination(for: String.self) { route in
                if route == "uploads" { UploadsView() } else { RulesView() }
            }
        }
    }

    func playerButton(_ label: String, id: String) -> some View {
        Button(label) { store.defaultPlayer = id }
            .buttonStyle(.bordered)
            .tint(store.defaultPlayer == id ? .green : .gray)
    }
}

struct RulesView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject var rules = RuleStore.shared
    @Environment(\.dismiss) var dismiss
    @State private var importURL = ""
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text(L.t("ruleSettings")).font(.largeTitle.bold())
                if let updated = rules.updatedAt {
                    Text("\(L.t("lastUpdated")): \(updated.formatted(date: .abbreviated, time: .shortened)) · \(rules.all.count)")
                        .foregroundColor(.secondary)
                }
                HStack(spacing: 24) {
                    Button(L.t("updateRulesGitHub")) {
                        Task { await rules.updateFromGitHub() }
                    }.disabled(rules.busy)
                    if rules.busy { ProgressView() }
                }
                if !rules.status.isEmpty {
                    Text(rules.status).foregroundColor(.secondary)
                }
                Text(L.t("importRuleURL")).font(.headline)
                HStack(spacing: 24) {
                    TextField("https://…/rule.json", text: $importURL)
                        .frame(maxWidth: 900)
                    Button(L.t("import")) {
                        Task { await rules.importFromURL(importURL) }
                    }.disabled(rules.busy || importURL.isEmpty)
                }
                Text(L.t("ruleToggles")).foregroundColor(.secondary)
                HStack(spacing: 24) {
                    Button(L.t("enableAll")) {
                        store.enabledRules = Set(rules.all.map { $0.name })
                    }
                    Button(L.t("priorityOnly")) {
                        store.enabledRules = Set(RuleStore.priority)
                    }
                }
                ForEach(rules.all, id: \.name) { rule in
                    Toggle(rule.name, isOn: Binding(
                        get: { store.enabledRules.contains(rule.name) },
                        set: { on in
                            if on { store.enabledRules.insert(rule.name) }
                            else { store.enabledRules.remove(rule.name) }
                        }))
                        .frame(maxWidth: 700)
                }
            }
            .padding(48)
        }
        .onExitCommand { dismiss() }
    }
}

struct ContentView: View {
    @StateObject private var store = AppStore()
    @StateObject private var uploads = UploadStore()
    var body: some View {
        TabView {
            RecommendView()
                .tabItem { Label(L.t("recommend"), systemImage: "play.tv") }
            TimelineView()
                .tabItem { Label(L.t("timeline"), systemImage: "calendar") }
            SearchView()
                .tabItem { Label(L.t("search"), systemImage: "magnifyingglass") }
            CollectView()
                .tabItem { Label(L.t("collect"), systemImage: "heart") }
            MyView()
                .tabItem { Label(L.t("mine"), systemImage: "person.crop.circle") }
        }
        .environmentObject(store)
        .environmentObject(uploads)
        .id(store.language.rawValue)
    }
}

@main
struct KazumiNativeApp: App {
    var body: some Scene {
        WindowGroup { ContentView().preferredColorScheme(.dark) }
    }
}
