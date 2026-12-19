import SwiftUI
import AVKit
import UIKit

// Suzuhana — native tvOS (SwiftUI) edition.
// Full Apple-native app:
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
        case id, name, summary, images, ratingScore, altTitles
        case titleEn, titleRomaji, titleJa, titleZhTw, summaryEn, summaryJa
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
        ratingScore = try? c.decode(Double.self, forKey: .ratingScore)
        altTitles = (try? c.decode([String].self, forKey: .altTitles)) ?? []
        titleEn = try? c.decode(String.self, forKey: .titleEn)
        titleRomaji = try? c.decode(String.self, forKey: .titleRomaji)
        titleJa = try? c.decode(String.self, forKey: .titleJa)
        titleZhTw = try? c.decode(String.self, forKey: .titleZhTw)
        summaryEn = try? c.decode(String.self, forKey: .summaryEn)
        summaryJa = try? c.decode(String.self, forKey: .summaryJa)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(nameCn, forKey: .nameCn)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(images, forKey: .images)
        try c.encodeIfPresent(airDate, forKey: .airDate)
        try c.encodeIfPresent(ratingScore, forKey: .ratingScore)
        try c.encode(altTitles, forKey: .altTitles)
        try c.encodeIfPresent(titleEn, forKey: .titleEn)
        try c.encodeIfPresent(titleRomaji, forKey: .titleRomaji)
        try c.encodeIfPresent(titleJa, forKey: .titleJa)
        try c.encodeIfPresent(titleZhTw, forKey: .titleZhTw)
        try c.encodeIfPresent(summaryEn, forKey: .summaryEn)
        try c.encodeIfPresent(summaryJa, forKey: .summaryJa)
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
    /// Every known wording of this title, for quick-pick search.
    var allTitles: [String] {
        var out: [String] = []
        func add(_ v: String?) {
            guard let v else { return }
            let t = v.trimmingCharacters(in: .whitespaces)
            if t.count >= 2 && !out.contains(t) { out.append(t) }
        }
        add(titleZhTw)
        if let cn = nameCn {
            add(TitleVariants.traditional(cn))
            add(TitleVariants.simplified(cn))
        }
        add(title); add(name); add(titleJa); add(titleRomaji); add(titleEn)
        for alt in altTitles { add(alt) }
        return out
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
    var position: Double? = nil
}

struct Episode: Identifiable, Hashable {
    let name: String
    let url: String
    var id: String { url + name }
    var number: Int { Self.parseNumber(name) }
    /// First plausible episode number only: "12.5" is a special
    /// (0 = unknown, never synced), a leading year is skipped,
    /// digits are never concatenated across the title.
    static func parseNumber(_ name: String) -> Int {
        let pattern = #"(\d+)(?:\.(\d+))?"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return 0 }
        let ns = name as NSString
        for m in re.matches(in: name, range: NSRange(location: 0, length: ns.length)) {
            guard let v = Int(ns.substring(with: m.range(at: 1))) else { continue }
            if m.range(at: 2).location != NSNotFound { return 0 }
            if v >= 1900 && v <= 2100 { continue }
            if v > 0 && v <= 5000 { return v }
        }
        return 0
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
    var text: String
}

/// Simplified ⇄ Traditional conversion for danmaku text.
enum DanmakuTextConversion: String, Codable, CaseIterable {
    case none, toTraditional, toSimplified

    func convert(_ s: String) -> String {
        switch self {
        case .none: return s
        case .toTraditional: return TitleVariants.traditional(s)
        case .toSimplified: return TitleVariants.simplified(s)
        }
    }

    /// Default follows the app language: Traditional UI converts
    /// Simplified danmaku to Traditional, and vice versa.
    static func defaultFor(_ language: AppLanguage) -> DanmakuTextConversion {
        switch language {
        case .zhHant: return .toTraditional
        case .zhHans: return .toSimplified
        case .en, .ja: return .none
        }
    }
}

// MARK: - Networking helpers

enum Net {
    static let ua = "Mozilla/5.0 (AppleTV; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15"

    static func get(_ url: String, headers: [String: String] = [:]) async -> String? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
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
        var req = URLRequest(url: u, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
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
        var req = URLRequest(url: u, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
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
        // Strict query-value encoding: &, =, + must not
        // inject extra parameters.
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

struct DanmakuSettings: Codable, Equatable {
    var enabled = true
    var bold = true
    var showTop = true
    var showBottom = true
    var showScroll = true
    var area: Double = 0.5          // fraction of screen height
    var speed: Double = 1.0         // multiplier
    var fontSize: Double = 34
    var opacity: Double = 0.9
    var blockedKeywords: [String] = []
    /// Optional so settings saved by older builds still decode;
    /// nil means "not chosen yet" and follows the app language
    /// (see AppStore.resolvedDanmakuSettings).
    var textConversion: DanmakuTextConversion? = nil
    /// Merge repeated danmaku: when the same text floods in
    /// within a short window, keep only one or two copies.
    /// Optional so settings saved by older builds still decode;
    /// nil means on (the readable default).
    var mergeDuplicates: Bool? = nil
    var mergeDuplicatesOn: Bool { mergeDuplicates ?? true }
}

// MARK: - App store (catalogue, favourites, history, settings)

@MainActor
final class AppStore: ObservableObject {
    @Published var days: [CalendarDay] = []
    @Published var seasonItems: [BangumiItem] = []
    @Published var prevSeasonItems: [BangumiItem] = []
    @Published var results: [BangumiItem] = []
    // Load-more paging: season lists start at 18 (6x3) and grow
    // by 30 (5 rows x 6); recent/search start at 30/18, +30.
    @Published var seasonHasMore = false
    @Published var prevSeasonHasMore = false
    @Published var recentExtra: [BangumiItem] = []
    @Published var recentShown = 30
    @Published var recentHasMore = true
    @Published var searchShown = 18
    @Published var searchHasMore = false
    @Published var popularItems: [BangumiItem] = []
    @Published var popularHasMore = false
    private var popularOffset = 0
    private var seasonOffset = 0
    private var prevSeasonOffset = 0
    private var recentOffset = 0
    private var searchOffset = 0
    private var lastFilter: (keyword: String, year: Int?,
                             country: String?, category: String?)?
    @Published var loading = false
    @Published var message = ""

    @Published var favourites: [BangumiItem] = [] { didSet { save(favourites, "favourites") } }
    @Published var history: [HistoryEntry] = [] { didSet { save(history, "history") } }

    // Settings (persisted)
    @Published var danmakuSettings = DanmakuSettings() {
        didSet { save(danmakuSettings, "danmakuSettings") }
    }
    var danmakuOn: Bool { danmakuSettings.enabled }
    /// Settings with the text-conversion default resolved: until
    /// the user picks one explicitly, it follows the app language.
    var resolvedDanmakuSettings: DanmakuSettings {
        var s = danmakuSettings
        if s.textConversion == nil {
            s.textConversion = DanmakuTextConversion.defaultFor(language)
        }
        return s
    }
    @Published var progress: [String: Double] = [:] {
        didSet { save(progress, "progress") }
    }
    /// Total duration per progress key, so continue-watching
    /// progress bars show a real fraction instead of a guess.
    /// Older records have no duration and show text only.
    @Published var progressDurations: [String: Double] = [:] {
        didSet { save(progressDurations, "progressDurations") }
    }
    func progressFraction(bgmId: Int, episodeName: String) -> Double? {
        let key = Self.progressKey(bgmId: bgmId, episodeName: episodeName)
        guard let pos = progress[key], pos > 0,
              let total = progressDurations[key], total > 0 else { return nil }
        return min(1, pos / total)
    }
    /// Completed episodes per anime (Bangumi id -> episode
    /// numbers). Shown on the episode list for every source.
    @Published var watchedEpisodes: [String: [Int]] = [:] {
        didSet { save(watchedEpisodes, "watchedEpisodes") }
    }
    /// When the local record for an anime last changed (epoch),
    /// used to tell which side is newer in a Bangumi conflict.
    @Published var localRecordUpdated: [String: Double] = [:] {
        didSet { save(localRecordUpdated, "localRecordUpdated") }
    }
    func isWatched(bgmId: Int, episodeNumber: Int) -> Bool {
        watchedEpisodes["\(bgmId)"]?.contains(episodeNumber) ?? false
    }
    func watchedMax(bgmId: Int) -> Int {
        watchedEpisodes["\(bgmId)"]?.max() ?? 0
    }
    func markWatched(bgmId: Int, episodeNumber: Int, touch: Bool = true) {
        guard bgmId > 0, episodeNumber > 0 else { return }
        var list = watchedEpisodes["\(bgmId)"] ?? []
        if !list.contains(episodeNumber) {
            list.append(episodeNumber)
            watchedEpisodes["\(bgmId)"] = list.sorted()
        }
        if touch { localRecordUpdated["\(bgmId)"] = Date().timeIntervalSince1970 }
    }
    func setWatched(bgmId: Int, upTo episodeNumber: Int) {
        guard bgmId > 0 else { return }
        let capped = min(max(episodeNumber, 0), 5000)
        watchedEpisodes["\(bgmId)"] = capped > 0 ? Array(1...capped) : []
    }
    func clearHistoryThorough() {
        let ids = Set(history.map { $0.item.id })
        history = []
        for id in ids {
            progress = progress.filter { !$0.key.hasPrefix("\(id)|") }
            progressDurations = progressDurations.filter { !$0.key.hasPrefix("\(id)|") }
        }
    }
    func clearFavouritesThorough() {
        let ids = favourites.map { $0.id }
        favourites = []
        // Tombstones stop Bangumi auto-import resurrecting them.
        var tomb = Set(UserDefaults.standard.array(forKey: "bangumiTombstones") as? [Int] ?? [])
        tomb.formUnion(ids)
        UserDefaults.standard.set(Array(tomb), forKey: "bangumiTombstones")
        for id in ids {
            watchedEpisodes.removeValue(forKey: "\(id)")
            localRecordUpdated.removeValue(forKey: "\(id)")
            progress = progress.filter { !$0.key.hasPrefix("\(id)|") }
            progressDurations = progressDurations.filter { !$0.key.hasPrefix("\(id)|") }
        }
    }
    @Published var defaultPlayer = "ask" { didSet { saveSetting(defaultPlayer, "defaultPlayer") } }
    @Published var playbackRate: Double = 1.0 {
        didSet { saveSetting(playbackRate, "playbackRate") }
    }
    @Published var videoGravity = "aspect" {
        didSet { saveSetting(videoGravity, "videoGravity") }
    }
    @Published var skipEnabled = true {
        didSet { saveSetting(skipEnabled, "skipEnabled") }
    }
    /// External subtitles are off by default; picking a
    /// subtitle in the player turns the track on explicitly.
    @Published var subtitleEnabled = false {
        didSet { saveSetting(subtitleEnabled, "subtitleEnabled") }
    }
    @Published var subtitleFontSize: Double = 40 {
        didSet { saveSetting(subtitleFontSize, "subtitleFontSize") }
    }
    // Dual subtitle tracks: primary (Chinese) + secondary
    // (Japanese), each with its own switch / size / time offset.
    @Published var secondarySubtitleEnabled = false {
        didSet { saveSetting(secondarySubtitleEnabled, "secondarySubtitleEnabled") }
    }
    @Published var secondarySubtitleFontSize: Double = 32 {
        didSet { saveSetting(secondarySubtitleFontSize, "secondarySubtitleFontSize") }
    }
    @Published var subtitleOffset: Double = 0 {
        didSet { saveSetting(subtitleOffset, "subtitleOffset") }
    }
    @Published var secondarySubtitleOffset: Double = 0 {
        didSet { saveSetting(secondarySubtitleOffset, "secondarySubtitleOffset") }
    }
    /// Subtitle Simplified/Traditional conversion, same options as
    /// danmaku; nil = not chosen yet, follows the app language.
    @Published var subtitleConversion: DanmakuTextConversion? = nil {
        didSet { saveSetting(subtitleConversion?.rawValue ?? "", "subtitleConversion") }
    }
    var resolvedSubtitleConversion: DanmakuTextConversion {
        subtitleConversion ?? DanmakuTextConversion.defaultFor(language)
    }
    /// Experimental on-device AI live subtitles (audio extraction
    /// + recognition availability check). Off by default.
    @Published var aiSubtitleEnabled = false {
        didSet { saveSetting(aiSubtitleEnabled, "aiSubtitleEnabled") }
    }
    @Published var language: AppLanguage = .zhHant {
        didSet { L.lang = language; saveSetting(language.rawValue, "language") }
    }
    @Published var enabledRules: Set<String> = Set(RuleStore.priority) {
        didSet { saveSetting(Array(enabledRules), "enabledRules") }
    }
    /// Per-anime episode order: true = newest first (default),
    /// false = oldest first. Keyed by Bangumi id so it applies to
    /// every source of that anime, not just one road.
    @Published var episodeNewestFirst: [String: Bool] = [:] {
        didSet { save(episodeNewestFirst, "episodeNewestFirst") }
    }
    func newestFirst(bgmId: Int) -> Bool {
        episodeNewestFirst["\(bgmId)"] ?? true
    }
    func setNewestFirst(_ value: Bool, bgmId: Int) {
        episodeNewestFirst["\(bgmId)"] = value
    }

    /// Custom search keyword per anime per source rule
    /// ("<bgmId>|<rule>" -> keyword). Some sources index a show
    /// under a different translation; the user can long-press an
    /// unavailable source and set the wording that source uses.
    /// Persisted, so it survives relaunch / power-off.
    @Published var sourceKeywords: [String: String] = [:] {
        didSet { save(sourceKeywords, "sourceKeywords") }
    }
    func sourceKeyword(bgmId: Int, rule: String) -> String? {
        let v = sourceKeywords["\(bgmId)|\(rule)"]
        return (v?.isEmpty == false) ? v : nil
    }
    func setSourceKeyword(_ keyword: String?, bgmId: Int, rule: String) {
        let key = "\(bgmId)|\(rule)"
        if let keyword, !keyword.trimmingCharacters(in: .whitespaces).isEmpty {
            sourceKeywords[key] = keyword.trimmingCharacters(in: .whitespaces)
        } else {
            sourceKeywords[key] = nil
        }
    }

    /// Manual search name typed in the player, per anime, for
    /// danmaku and subtitle search ("<bgmId>|danmaku" /
    /// "<bgmId>|subtitle"). Persisted across relaunch/power-off.
    @Published var playerSearchNames: [String: String] = [:] {
        didSet { save(playerSearchNames, "playerSearchNames") }
    }
    func playerSearchName(bgmId: Int, kind: String) -> String? {
        let v = playerSearchNames["\(bgmId)|\(kind)"]
        return (v?.isEmpty == false) ? v : nil
    }
    func setPlayerSearchName(_ name: String?, bgmId: Int, kind: String) {
        guard bgmId > 0 else { return }
        let key = "\(bgmId)|\(kind)"
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty {
            playerSearchNames[key] = name.trimmingCharacters(in: .whitespaces)
        } else {
            playerSearchNames[key] = nil
        }
    }

    private let defaults = UserDefaults.standard
    private var loaded = false

    init() {
        if let data = defaults.data(forKey: "favourites"),
           let v = try? JSONDecoder().decode([BangumiItem].self, from: data) { favourites = v }
        if let data = defaults.data(forKey: "history"),
           let v = try? JSONDecoder().decode([HistoryEntry].self, from: data) { history = v }
        if let data = defaults.data(forKey: "danmakuSettings"),
           let v = try? JSONDecoder().decode(DanmakuSettings.self, from: data) {
            danmakuSettings = v
        } else if defaults.object(forKey: "danmakuOn") != nil {
            danmakuSettings.enabled = defaults.bool(forKey: "danmakuOn")
        }
        if let data = defaults.data(forKey: "progress"),
           let v = try? JSONDecoder().decode([String: Double].self, from: data) { progress = v }
        if let data = defaults.data(forKey: "progressDurations"),
           let v = try? JSONDecoder().decode([String: Double].self, from: data) {
            progressDurations = v
        }
        if let v = defaults.string(forKey: "defaultPlayer") { defaultPlayer = v }
        if defaults.object(forKey: "playbackRate") != nil {
            playbackRate = defaults.double(forKey: "playbackRate")
        }
        if let v = defaults.string(forKey: "videoGravity") { videoGravity = v }
        if defaults.object(forKey: "skipEnabled") != nil {
            skipEnabled = defaults.bool(forKey: "skipEnabled")
        }
        if defaults.object(forKey: "subtitleEnabled") != nil {
            subtitleEnabled = defaults.bool(forKey: "subtitleEnabled")
        }
        if defaults.object(forKey: "subtitleFontSize") != nil {
            subtitleFontSize = defaults.double(forKey: "subtitleFontSize")
        }
        if defaults.object(forKey: "secondarySubtitleEnabled") != nil {
            secondarySubtitleEnabled = defaults.bool(forKey: "secondarySubtitleEnabled")
        }
        // One-time: external subtitles default to off, including
        // installs that saved the old on-by-default value.
        if !defaults.bool(forKey: "subtitleDefaultOffV1") {
            subtitleEnabled = false
            secondarySubtitleEnabled = false
            defaults.set(false, forKey: "subtitleEnabled")
            defaults.set(false, forKey: "secondarySubtitleEnabled")
            defaults.set(true, forKey: "subtitleDefaultOffV1")
        }
        if defaults.object(forKey: "secondarySubtitleFontSize") != nil {
            secondarySubtitleFontSize = defaults.double(forKey: "secondarySubtitleFontSize")
        }
        subtitleOffset = defaults.double(forKey: "subtitleOffset")
        secondarySubtitleOffset = defaults.double(forKey: "secondarySubtitleOffset")
        if let v = defaults.string(forKey: "subtitleConversion"), !v.isEmpty {
            subtitleConversion = DanmakuTextConversion(rawValue: v)
        }
        aiSubtitleEnabled = defaults.bool(forKey: "aiSubtitleEnabled")
        if let v = defaults.string(forKey: "language"),
           let lang = AppLanguage(rawValue: v) { language = lang }
        L.lang = language
        if let v = defaults.array(forKey: "enabledRules") as? [String] {
            enabledRules = Set(v)
        }
        if let data = defaults.data(forKey: "watchedEpisodes"),
           let v = try? JSONDecoder().decode([String: [Int]].self, from: data) {
            watchedEpisodes = v
        }
        if let data = defaults.data(forKey: "localRecordUpdated"),
           let v = try? JSONDecoder().decode([String: Double].self, from: data) {
            localRecordUpdated = v
        }
        if let data = defaults.data(forKey: "episodeNewestFirst"),
           let v = try? JSONDecoder().decode([String: Bool].self, from: data) {
            episodeNewestFirst = v
        }
        if let data = defaults.data(forKey: "sourceKeywords"),
           let v = try? JSONDecoder().decode([String: String].self, from: data) {
            sourceKeywords = v
        }
        if let data = defaults.data(forKey: "playerSearchNames"),
           let v = try? JSONDecoder().decode([String: String].self, from: data) {
            playerSearchNames = v
        }
        loaded = true
    }

    private var suspendSave = false
    private func save<T: Encodable>(_ value: T, _ key: String) {
        guard loaded, !suspendSave,
              let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
    private func saveSetting(_ value: Any, _ key: String) {
        guard loaded else { return }
        defaults.set(value, forKey: key)
    }

    func isFavourite(_ item: BangumiItem) -> Bool { favourites.contains { $0.id == item.id } }
    func toggleFavourite(_ item: BangumiItem) {
        if isFavourite(item) { favourites.removeAll { $0.id == item.id } }
        else {
            favourites.insert(item, at: 0)
            Task { await BangumiSync.shared.syncFavourite(subjectId: item.id) }
        }
    }
    static func progressKey(bgmId: Int, episodeName: String) -> String {
        "\(bgmId)|\(episodeName)"
    }
    func resumePosition(bgmId: Int, episodeName: String) -> Double {
        progress[Self.progressKey(bgmId: bgmId, episodeName: episodeName)] ?? 0
    }
    private var lastProgressPersist = Date.distantPast
    func saveProgress(bgmId: Int, episodeName: String, seconds: Double, duration: Double) {
        // Called every 5 seconds during playback. Persisting
        // (JSON encode + defaults write) and republishing on
        // every call stalled the main thread and made danmaku
        // visibly stutter; write at most every 30 seconds,
        // always on completion.
        let completing = duration > 0 && seconds >= duration - 10
        let persist = completing
            || Date().timeIntervalSince(lastProgressPersist) >= 30
        if persist { lastProgressPersist = Date() }
        suspendSave = !persist
        defer { suspendSave = false }
        let key = Self.progressKey(bgmId: bgmId, episodeName: episodeName)
        if duration > 0 { progressDurations[key] = duration }
        if duration > 0 && seconds > duration - 30 {
            progress[key] = nil
            progressDurations[key] = nil
        } else if seconds > 5 {
            progress[key] = seconds
        }
        if let idx = history.firstIndex(where: {
            $0.item.id == bgmId && $0.episodeName == episodeName
        }) {
            history[idx].position = progress[key]
        }
        // Leaving within the last 10 seconds counts as having
        // completed the episode: mark it (shown for every
        // source) and sync to Bangumi.
        if duration > 0 && seconds >= duration - 10 {
            let number = Episode.parseNumber(episodeName)
            if number > 0 && !isWatched(bgmId: bgmId, episodeNumber: number) {
                markWatched(bgmId: bgmId, episodeNumber: number)
                Task {
                    await BangumiSync.shared.syncWatched(
                        subjectId: bgmId, episodeNumber: number)
                }
            }
        }
    }
    func recordHistory(item: BangumiItem, episode: Episode, rule: String) {
        let pos = resumePosition(bgmId: item.id, episodeName: episode.name)
        history.removeAll { $0.item.id == item.id && $0.episodeName == episode.name }
        history.insert(HistoryEntry(item: item, episodeName: episode.name,
                                    sourceRule: rule, date: Date(),
                                    position: pos > 0 ? pos : nil), at: 0)
        if history.count > 100 { history = Array(history.prefix(100)) }
        if item.id > 0 {
            localRecordUpdated["\(item.id)"] = Date().timeIntervalSince1970
        }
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
                                       headers: ["User-Agent": "Suzuhana/1.0"]) as? [[String: Any]]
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

    /// Most recently broadcast first: calendar shows are weekly,
    /// so order by how many days ago their broadcast weekday was.
    var recentItems: [BangumiItem] {
        var seen = Set<Int>()
        let calendar = (0...6).flatMap { ago -> [BangumiItem] in
            let dayId = ((todayId - 1 - ago) % 7 + 7) % 7 + 1
            return days.first { $0.id == dayId }?.items ?? []
        }
        return (calendar + recentExtra)
            .filter { seen.insert($0.id).inserted }
    }
    /// Recent updates: Japanese anime only. First 30 shown,
    /// each Load more reveals 30 more, fetching further pages
    /// of currently-airing Japanese anime when the calendar
    /// list runs out.
    func loadMoreRecent() async {
        recentShown += 30
        guard recentShown > recentItems.count, recentHasMore else { return }
        let from = Self.dateString(daysAgo: 120)
        guard let page = await Self.bangumiBrowseResult(
            keyword: "", from: from, to: nil, tags: ["日本"],
            limit: 30, offset: recentOffset) else { return }
        recentOffset += 30
        let known = Set(recentItems.map(\.id))
        let fresh = page.filter { !known.contains($0.id) }
        recentExtra += fresh
        if page.count < 30 { recentHasMore = false }
    }
    static func dateString(daysAgo: Int) -> String {
        let date = Calendar.current.date(
            byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    static func seasonRange(offset: Int) -> (String, String) {
        // Japanese anime seasons: Jan-Mar, Apr-Jun, Jul-Sep, Oct-Dec.
        let cal = Calendar.current
        let now = Date()
        let month = cal.component(.month, from: now)
        let year = cal.component(.year, from: now)
        var startMonth = ((month - 1) / 3) * 3 + 1 + offset * 3
        var startYear = year
        while startMonth < 1 { startMonth += 12; startYear -= 1 }
        while startMonth > 12 { startMonth -= 12; startYear += 1 }
        var endMonth = startMonth + 3
        var endYear = startYear
        if endMonth > 12 { endMonth -= 12; endYear += 1 }
        return (String(format: "%04d-%02d-01", startYear, startMonth),
                String(format: "%04d-%02d-01", endYear, endMonth))
    }

    /// This/last season: every Japanese anime of that Japanese
    /// anime season (Chinese donghua excluded via the 日本
    /// meta tag, verified live), first 18 (6x3), then Load
    /// more adds 30 (5 rows x 6) at a time until exhausted.
    func loadSeason() async {
        guard seasonItems.isEmpty else { return }
        let cur = Self.seasonRange(offset: 0)
        let prev = Self.seasonRange(offset: -1)
        async let a = Self.bangumiBrowse(keyword: "", from: cur.0, to: cur.1,
                                         tags: ["日本"], limit: 18, offset: 0)
        async let b = Self.bangumiBrowse(keyword: "", from: prev.0, to: prev.1,
                                         tags: ["日本"], limit: 18, offset: 0)
        seasonItems = await a
        seasonOffset = seasonItems.count
        seasonHasMore = seasonItems.count >= 18
        let currentIds = Set(seasonItems.map(\.id))
        prevSeasonItems = await b.filter { !currentIds.contains($0.id) }
        prevSeasonOffset = 18
        prevSeasonHasMore = prevSeasonItems.count >= 17
    }
    func loadMoreSeason(previous: Bool) async {
        let range = Self.seasonRange(offset: previous ? -1 : 0)
        let offset = previous ? prevSeasonOffset : seasonOffset
        guard let page = await Self.bangumiBrowseResult(
            keyword: "", from: range.0, to: range.1, tags: ["日本"],
            limit: 30, offset: offset) else { return }
        if previous {
            prevSeasonOffset += 30
            let known = Set(prevSeasonItems.map(\.id))
                .union(seasonItems.map(\.id))
            prevSeasonItems += page.filter { !known.contains($0.id) }
            prevSeasonHasMore = page.count >= 30
        } else {
            seasonOffset += 30
            let known = Set(seasonItems.map(\.id))
            seasonItems += page.filter { !known.contains($0.id) }
            seasonHasMore = page.count >= 30
        }
    }

    /// This season popular: Japanese anime of the current season
    /// sorted by heat (bangumiBrowse sorts by heat), first 30,
    /// Load more adds 30, same mechanism as recent updates.
    func loadPopular() async {
        guard popularItems.isEmpty else { return }
        let range = Self.seasonRange(offset: 0)
        popularItems = await Self.bangumiBrowse(
            keyword: "", from: range.0, to: range.1,
            tags: ["日本"], limit: 30, offset: 0)
        popularOffset = popularItems.count
        popularHasMore = popularItems.count >= 30
    }
    func loadMorePopular() async {
        let range = Self.seasonRange(offset: 0)
        guard let page = await Self.bangumiBrowseResult(
            keyword: "", from: range.0, to: range.1,
            tags: ["日本"], limit: 30, offset: popularOffset) else { return }
        popularOffset += 30
        let known = Set(popularItems.map(\.id))
        popularItems += page.filter { !known.contains($0.id) }
        popularHasMore = page.count >= 30
    }

    /// Bangumi v0 subject search with air-date range + meta tags
    /// (country / category). Verified live: 2025 + 日本 returns
    /// 451 titles. TMDB was not used: it requires an API key.
    static func bangumiBrowse(keyword: String, from: String?, to: String?,
                              tags: [String], limit: Int = 48,
                              offset: Int = 0) async -> [BangumiItem] {
        await bangumiBrowseResult(keyword: keyword, from: from, to: to, tags: tags, limit: limit, offset: offset) ?? []
    }
    /// nil = request failed (distinct from an empty page), so
    /// load-more never advances offset or ends pagination.
    static func bangumiBrowseResult(keyword: String, from: String?, to: String?,
                              tags: [String], limit: Int = 48,
                              offset: Int = 0) async -> [BangumiItem]? {
        var filter: [String: Any] = ["type": [2]]
        var dates: [String] = []
        if let from { dates.append(">=" + from) }
        if let to { dates.append("<" + to) }
        if !dates.isEmpty { filter["air_date"] = dates }
        if !tags.isEmpty { filter["meta_tags"] = tags }
        let body: [String: Any] = ["keyword": keyword, "sort": "heat", "filter": filter]
        guard let obj = await Net.postJSON(
                "https://api.bgm.tv/v0/search/subjects?limit=\(limit)&offset=\(offset)", body: body,
                headers: ["User-Agent": "Suzuhana/1.0"]) as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return nil }
        return list.compactMap { raw in
            var dict = raw
            if let date = raw["date"] { dict["air_date"] = date }
            guard let d = try? JSONSerialization.data(withJSONObject: dict),
                  var item = try? JSONDecoder().decode(BangumiItem.self, from: d)
            else { return nil }
            if let rating = raw["rating"] as? [String: Any] {
                item.ratingScore = (rating["score"] as? NSNumber)?.doubleValue
            }
            item.altTitles = [item.title, item.name].filter { !$0.isEmpty }
            return item
        }
    }

    func filterSearch(keyword: String, year: Int?, country: String?,
                      category: String?) async {
        loading = true
        defer { loading = false }
        var tags: [String] = []
        if let country { tags.append(country) }
        if let category { tags.append(category) }
        lastFilter = (keyword, year, country, category)
        searchShown = 18
        searchOffset = 18
        let found = await Self.bangumiBrowse(
            keyword: TitleVariants.simplified(keyword),
            from: year.map { "\($0)-01-01" },
            to: year.map { "\($0 + 1)-01-01" },
            tags: tags, limit: 18, offset: 0)
        if Task.isCancelled { return }
        results = found
        searchHasMore = results.count >= 18
        message = results.isEmpty ? L.t("noResult") : ""
    }

    /// Search Load more: reveal/fetch 30 more each time; the
    /// button sits after the last row and disappears when
    /// there is nothing more.
    func loadMoreSearch() async {
        searchShown += 30
        if let filter = lastFilter {
            var tags: [String] = []
            if let country = filter.country { tags.append(country) }
            if let category = filter.category { tags.append(category) }
            guard let page = await Self.bangumiBrowseResult(
                keyword: TitleVariants.simplified(filter.keyword),
                from: filter.year.map { "\($0)-01-01" },
                to: filter.year.map { "\($0 + 1)-01-01" },
                tags: tags, limit: 30, offset: searchOffset) else { return }
            searchOffset += 30
            let known = Set(results.map(\.id))
            results += page.filter { !known.contains($0.id) }
            searchHasMore = page.count >= 30
        } else {
            searchHasMore = results.count > searchShown
        }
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
        if Task.isCancelled { return }
        lastFilter = nil
        searchShown = 18
        results = merged
        searchHasMore = results.count > searchShown
        message = results.isEmpty ? "\(L.t("noResult"))「\(kw)」" : ""
    }

    static func bangumiSearch(_ kw: String) async -> [BangumiItem] {
        let url = "https://api.bgm.tv/search/subject/\(Net.enc(kw))?type=2&responseGroup=large"
        guard let obj = await Net.json(url, headers: ["User-Agent": "Suzuhana/1.0"]) as? [String: Any],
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

// MARK: - Stream resolution (HTTP resolver)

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
    static let sourceName = "DanDanPlay（免費代理）"
    static let sourceAddress = "https://danmaku-api.152468.xyz"

    struct AnimeMatch: Identifiable {
        let id: Int
        let title: String
        let episodeCount: Int
    }
    struct EpisodeMatch: Identifiable {
        let id: Int
        let number: Int
        let title: String
    }

    static func search(_ keyword: String) async -> [AnimeMatch] {
        guard let obj = await Net.json(
                "\(base)/search/anime?keyword=\(Net.enc(keyword))") as? [String: Any],
              let animes = obj["animes"] as? [[String: Any]] else { return [] }
        return animes.compactMap { a in
            guard let aid = (a["animeId"] as? NSNumber)?.intValue else { return nil }
            return AnimeMatch(id: aid,
                              title: a["animeTitle"] as? String ?? "",
                              episodeCount: (a["episodeCount"] as? NSNumber)?.intValue ?? 0)
        }
    }

    static func episodes(animeId: Int) async -> [EpisodeMatch] {
        guard let info = await Net.json("\(base)/bangumi/\(animeId)") as? [String: Any],
              let bangumi = info["bangumi"] as? [String: Any],
              let episodes = bangumi["episodes"] as? [[String: Any]] else { return [] }
        return episodes.enumerated().compactMap { idx, ep in
            guard let eid = (ep["episodeId"] as? NSNumber)?.intValue else { return nil }
            return EpisodeMatch(
                id: eid,
                number: Int(ep["episodeNumber"] as? String ?? "") ?? (idx + 1),
                title: ep["episodeTitle"] as? String ?? "")
        }
    }

    static func comments(episodeId: Int) async -> [DanmakuItem] {
        guard let obj = await Net.json(
                "\(base)/comment/\(episodeId)?withRelated=true") as? [String: Any],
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

    static func fetch(title: String, episode: Int) async -> [DanmakuItem] {
        // Auto-match by show title + episode number; try title
        // variants and pick the closest title, not just the first.
        var keywords: [String] = []
        for kw in [TitleVariants.simplified(title), title,
                   TitleVariants.traditional(title)] {
            if !keywords.contains(kw) { keywords.append(kw) }
        }
        for keyword in keywords {
            let matches = await search(keyword)
            let target = TitleVariants.simplified(title)
            let ranked = matches.sorted {
                similarity(TitleVariants.simplified($0.title), target)
                    > similarity(TitleVariants.simplified($1.title), target)
            }
            for candidate in ranked.prefix(3) {
                let eps = await episodes(animeId: candidate.id)
                let match = eps.first { $0.number == episode }
                    ?? (episode >= 1 && episode <= eps.count ? eps[episode - 1] : nil)
                let resolvedId = match?.id ?? candidate.id * 10000 + episode
                let items = await comments(episodeId: resolvedId)
                if !items.isEmpty { return items }
            }
        }
        return []
    }

    private static func similarity(_ a: String, _ b: String) -> Int {
        if a == b { return 1000 }
        var score = 0
        if a.contains(b) || b.contains(a) { score += 500 }
        score += Set(a).intersection(Set(b)).count
        return score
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

/// Opaque page background. Pages used to be transparent, so
/// during a NavigationStack push/pop the previous page's text
/// showed through the new page (transition ghosting). Every
/// root and pushed page now paints solid black first; Lists
/// also hide their own scroll background for the same reason.
struct OpaquePage: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Color.black.ignoresSafeArea())
    }
}

extension View {
    func opaquePage() -> some View { modifier(OpaquePage()) }
}

/// Cover image with a shared in-memory cache: the same cover
/// is never re-fetched (and never flashes back to the
/// placeholder) when a page re-renders, e.g. after switching
/// language. The placeholder carries the title so a missing
/// cover still says which show it is.
struct CachedCoverImage: View {
    let url: URL?
    var title: String = ""
    @State private var image: UIImage?

    private static let cache = NSCache<NSURL, UIImage>()

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Rectangle().fill(Color.gray.opacity(0.3))
                    VStack(spacing: 10) {
                        Image(systemName: "play.tv").font(.largeTitle)
                        if !title.isEmpty {
                            Text(title)
                                .font(.subheadline.bold())
                                .multilineTextAlignment(.center)
                                .lineLimit(3)
                                .padding(.horizontal, 10)
                        }
                    }
                    .foregroundColor(.secondary)
                }
            }
        }
        .task(id: url) { await load() }
    }

    private func load() async {
        guard let url else { image = nil; return }
        if let hit = Self.cache.object(forKey: url as NSURL) {
            image = hit
            return
        }
        // Keep any previous image while loading a new URL so
        // the cover does not flash to the placeholder.
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let loaded = UIImage(data: data) else { return }
        Self.cache.setObject(loaded, forKey: url as NSURL)
        if !Task.isCancelled { image = loaded }
    }
}

/// One selected style everywhere (search filters, timeline
/// days): green with a checkmark when selected, grey when
/// not. Focus stays the system white highlight, so the two
/// states no longer look alike.
struct SelectedChip: View {
    let label: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if selected {
                    Image(systemName: "checkmark").font(.subheadline.bold())
                }
                Text(label).fontWeight(selected ? .bold : .regular)
            }
        }
        .buttonStyle(.bordered)
        .tint(selected ? .green : .gray)
    }
}

struct MarqueeText: View {
    let text: String
    var fontSize: CGFloat = 25
    var weight: Font.Weight = .semibold
    var height: CGFloat = 40
    @State private var offset: CGFloat = 0
    var body: some View {
        GeometryReader { geo in
            Text(text)
                .font(.system(size: fontSize, weight: weight))
                .lineLimit(1).fixedSize()
                .frame(height: geo.size.height, alignment: .center)
                .offset(x: offset)
                .onAppear {
                    // Scroll only when the text is wider than its row.
                    let uiWeight: UIFont.Weight = weight == .bold ? .bold
                        : weight == .semibold ? .semibold : .regular
                    let width = (text as NSString).size(
                        withAttributes: [.font: UIFont.systemFont(ofSize: fontSize, weight: uiWeight)]).width
                    let overflow = width - geo.size.width
                    guard overflow > 0 else { return }
                    withAnimation(.linear(duration: Double(overflow) / 30)
                        .delay(1).repeatForever(autoreverses: true)) {
                        offset = -overflow
                    }
                }
        }
        .frame(height: height)
        .clipped()
    }
}

struct CoverCard: View {
    let item: BangumiItem
    /// Continue-watching progress under the title (favourites
    /// grid); off on catalogue grids.
    var showProgress = false
    @EnvironmentObject var store: AppStore

    private var latestEntry: HistoryEntry? {
        store.history.first { $0.item.id == item.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CachedCoverImage(url: item.cover, title: item.title)
                .frame(width: 220, height: 293)
                .clipped()
                .cornerRadius(14)
                .shadow(color: .black.opacity(0.5), radius: 10, y: 5)
            MarqueeText(text: item.title)
                .frame(width: 220, alignment: .leading)
            if showProgress, let entry = latestEntry {
                if let fraction = store.progressFraction(
                    bgmId: item.id, episodeName: entry.episodeName) {
                    ProgressView(value: fraction)
                        .tint(.green)
                        .frame(width: 220)
                }
                Text("\(L.t("continueWatching")) · \(entry.episodeName)")
                    .font(.subheadline).foregroundColor(.secondary)
                    .lineLimit(1)
            } else if showProgress, store.watchedMax(bgmId: item.id) > 0 {
                Text("\(L.t("watchedEpisodes")) \(store.watchedMax(bgmId: item.id)) \(L.t("episodes"))")
                    .font(.subheadline).foregroundColor(.secondary)
                    .lineLimit(1)
            } else if let score = item.ratingScore, score > 0 {
                Text(String(format: "★ %.1f", score))
                    .font(.subheadline.bold()).foregroundColor(.orange)
            } else {
                Text(" ").font(.subheadline)
            }
        }
        .frame(width: 220, alignment: .leading)
    }
}

/// Full-width Load more row placed after the last grid row;
/// disappears when there is nothing more to load.
struct LoadMoreButton: View {
    /// Returns the item id focus should land on after loading
    /// (first newly loaded item, else last item before loading),
    /// so focus does not jump back to the top of the page.
    let action: () async -> Int?
    var focus: FocusState<Int?>.Binding? = nil
    @State private var busy = false
    var body: some View {
        Button {
            guard !busy else { return }
            busy = true
            Task {
                let anchor = await action()
                busy = false
                if let anchor, let focus {
                    // Let the grid lay out the new rows first,
                    // then move focus to the anchor cell.
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    focus.wrappedValue = anchor
                }
            }
        } label: {
            HStack(spacing: 16) {
                // Fixed-size slot so the button does not change
                // size (and lose focus) while loading.
                ZStack {
                    if busy { ProgressView() }
                    else { Image(systemName: "chevron.down") }
                }
                .frame(width: 36, height: 36)
                Text(L.t("loadMore")).font(.headline)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
        .buttonStyle(.card)
    }
}

struct ItemGrid: View {
    let items: [BangumiItem]
    var focus: FocusState<Int?>.Binding? = nil
    var showProgress = false
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 232), spacing: 28)], spacing: 28) {
            ForEach(items) { item in
                NavigationLink(value: item) {
                    CoverCard(item: item, showProgress: showProgress)
                }
                    .buttonStyle(.card)
                    .modifier(GridFocus(focus: focus, id: item.id))
            }
        }
    }
}

struct GridFocus: ViewModifier {
    var focus: FocusState<Int?>.Binding?
    let id: Int
    func body(content: Content) -> some View {
        if let focus {
            content.focused(focus, equals: id)
        } else {
            content
        }
    }
}

// MARK: - Player request (player itself in Player.swift)

struct PlayRequest: Identifiable {
    var id = UUID()
    var url: URL
    let title: String
    let bgmId: Int
    let episode: Int
    var showTitle: String = ""
    var stream: String = ""
    var referer: String = ""
    var episodeName: String = ""
    var episodeTitle: String = ""
    var resumeTime: Double = 0
    var japaneseTitle: String = ""
    var rule: String = ""
    var road: String = ""
    var romajiTitle: String = ""
    var englishTitle: String = ""
    /// Every wording of this title, offered as quick picks in
    /// the player's danmaku / subtitle search.
    var aliasTitles: [String] = []
    /// Same-source episode list, so the player can jump to
    /// another episode without leaving playback.
    var episodes: [Episode] = []
    var sourceReferer: String = ""
    /// Episode page URL, re-resolved by in-player reload when
    /// the stream link expires (🚫) without leaving playback.
    var episodePageURL: String = ""
    /// Verified-ready item from safe reload, reused as-is.
    var preloadedItem: AVPlayerItem? = nil
}

// MARK: - Detail

enum DetailRoute: Hashable {
    case sources
    case roads(String)
    case episodes(String)   // SourceResult.id
}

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
    @State private var showFullSummary = false
    /// Rules whose search has finished (with or without results),
    /// so finished-but-empty rules can be listed as unavailable
    /// while the rest are still searching.
    @State private var finishedRules: Set<String> = []
    @State private var editingRule: String?
    /// Unavailable sources start folded away; one row expands
    /// them instead of forcing a scroll past every dead rule.
    @State private var showUnavailable = false
    @State private var logoURL: URL?

    var shown: BangumiItem { detail ?? item }
    var groupedRules: [String] {
        var seen: [String] = []
        for src in sources where !seen.contains(src.rule) { seen.append(src.rule) }
        return seen
    }
    /// Enabled rules that finished searching with no result —
    /// unreachable, or the show is indexed under other wording.
    var unavailableRules: [String] {
        RuleStore.shared.all.map(\.name).filter {
            store.enabledRules.contains($0)
                && finishedRules.contains($0)
                && !groupedRules.contains($0)
        }
    }
    /// Every known wording of this title (繁／簡／台譯／日文／
    /// 羅馬拼音／英文／別名), offered as quick picks when
    /// editing a source's search keyword.
    var aliasTitles: [String] {
        var out: [String] = []
        func add(_ v: String?) {
            guard let v else { return }
            let t = v.trimmingCharacters(in: .whitespaces)
            if t.count >= 2 && !out.contains(t) { out.append(t) }
        }
        add(shown.titleZhTw)
        if let cn = shown.nameCn {
            add(TitleVariants.traditional(cn))
            add(TitleVariants.simplified(cn))
        }
        add(shown.title)
        add(shown.name)
        add(shown.titleJa)
        add(shown.titleRomaji)
        add(shown.titleEn)
        for alt in shown.altTitles { add(alt) }
        for alt in item.altTitles { add(alt) }
        return out
    }

    /// Says plainly whether the synopsis follows the interface
    /// language or is the untranslated original (Bangumi
    /// summaries are usually Japanese; character conversion
    /// alone does not make them Chinese).
    var summaryNote: String {
        let raw = shown.summary ?? ""
        let hasKana = raw.unicodeScalars.contains {
            (0x3040...0x30FF).contains(Int($0.value))
        }
        switch L.lang {
        case .en:
            return (shown.summaryEn?.isEmpty == false)
                ? L.t("summaryTranslated") : L.t("summaryOriginal")
        case .ja:
            return L.t("summaryTranslated")
        case .zhHant, .zhHans:
            return hasKana ? L.t("summaryOriginal")
                           : L.t("summaryTranslated")
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                HStack(alignment: .top, spacing: 36) {
                    CoverCard(item: shown)
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .center, spacing: 20) {
                            AnimeLogoView(url: logoURL, height: 150, maxWidth: 620)
                            Text(shown.title).font(.largeTitle.bold())
                        }
                        .task(id: "\(shown.id)-\(L.lang.rawValue)") {
                            logoURL = await AnimeLogo.fetch(
                                bgmId: shown.id,
                                japaneseTitle: shown.titleJa ?? shown.name,
                                showTitle: shown.title)
                        }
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
                            // Focusable introduction: select to expand
                            // the full text in a scrollable sheet.
                            Button {
                                showFullSummary = true
                            } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("\(L.t("summaryLabel")) · \(summaryNote)")
                                        .font(.subheadline.bold())
                                        .foregroundColor(.secondary)
                                    Text(summary).font(.body).lineLimit(6)
                                        .multilineTextAlignment(.leading)
                                    Text(L.t("expandSummary"))
                                        .font(.subheadline).foregroundColor(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.card)
                        }
                        HStack(spacing: 24) {
                            NavigationLink(value: DetailRoute.sources) {
                                Label(L.t("startWatch"), systemImage: "play.fill")
                            }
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
                // Change-keyword sits at the top of the source
                // section, not after every unavailable source.
                Text(L.t("changeKeyword")).font(.title3.bold())
                HStack(spacing: 24) {
                    TextField(L.t("keywordHint"), text: $manualKeyword)
                        .frame(maxWidth: 700)
                    Button(L.t("researchSources")) {
                        Task { await loadSources(keyword: manualKeyword) }
                    }
                    .disabled(manualKeyword.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if loadingSources {
                    ProgressView(L.t("searchingSources"))
                }
                // Available sources first: results appear here as
                // each rule returns — visible and focusable
                // directly, same card style as the rest of the app.
                if !groupedRules.isEmpty {
                    Text("\(L.t("availableSources")) (\(groupedRules.count))")
                        .font(.title3.bold())
                } else if !loadingSources && sources.isEmpty {
                    Text(status.isEmpty ? L.t("noSource") : status)
                        .foregroundColor(.secondary)
                }
                ForEach(groupedRules, id: \.self) { rule in
                    let group = sources.filter { $0.rule == rule }
                    NavigationLink(value: DetailRoute.roads(rule)) {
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
                    }
                    .buttonStyle(.card)
                    .contextMenu {
                        Button(L.t("editSourceKeyword")) { editingRule = rule }
                    }
                }
                // Then unavailable sources (unreachable, or no
                // result for the current wording). Long-press —
                // or select — to change that source's keyword.
                if !unavailableRules.isEmpty {
                    Button {
                        showUnavailable.toggle()
                    } label: {
                        HStack(spacing: 20) {
                            Text("\(L.t("unavailableSources")) (\(unavailableRules.count))")
                                .font(.title3.bold())
                            Spacer()
                            Text(showUnavailable ? L.t("hideUnavailable")
                                                 : L.t("showUnavailable"))
                                .font(.headline).foregroundColor(.secondary)
                            Image(systemName: showUnavailable
                                  ? "chevron.up" : "chevron.down")
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.card)
                    if showUnavailable {
                    Text(L.t("unavailableHint"))
                        .font(.subheadline).foregroundColor(.secondary)
                    ForEach(unavailableRules, id: \.self) { rule in
                        Button {
                            editingRule = rule
                        } label: {
                            HStack(spacing: 24) {
                                Image(systemName: "play.rectangle.on.rectangle")
                                    .foregroundColor(.secondary)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(rule).font(.headline)
                                        .foregroundColor(.secondary)
                                    Text(store.sourceKeyword(bgmId: item.id, rule: rule)
                                         .map { "\(L.t("customKeyword"))：\($0)" }
                                         ?? L.t("noResultForSource"))
                                        .font(.subheadline).foregroundColor(.secondary)
                                }
                                Spacer()
                                Image(systemName: "pencil")
                                    .foregroundColor(.secondary)
                            }.padding(.vertical, 8)
                        }
                        .buttonStyle(.card)
                        .contextMenu {
                            Button(L.t("editSourceKeyword")) { editingRule = rule }
                        }
                    }
                    }
                }
            }
            .padding(40)
        }
        // Solid black under the blurred cover: the cover alone
        // is translucent and let the previous page ghost
        // through during transitions.
        .background(
            ZStack {
                Color.black
                CachedCoverImage(url: shown.cover)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .blur(radius: 60).opacity(0.35)
            }
            .ignoresSafeArea()
        )
        .task {
            manualKeyword = item.title
            await loadDetail()
            await loadSources(keyword: nil)
        }
        .sheet(isPresented: $showFullSummary) {
            // Centred card with the cover, on a solid
            // background (was text in the top-left of a
            // mostly empty black page).
            ScrollView {
                HStack(alignment: .top, spacing: 40) {
                    CachedCoverImage(url: shown.cover, title: shown.title)
                        .frame(width: 280, height: 373)
                        .clipped()
                        .cornerRadius(16)
                    VStack(alignment: .leading, spacing: 20) {
                        Text(shown.title).font(.largeTitle.bold())
                        Text("\(L.t("fullSummary")) · \(summaryNote)")
                            .font(.title3.bold())
                            .foregroundColor(.secondary)
                        Text(shown.localizedSummary ?? "")
                            .font(.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button(L.t("close")) { showFullSummary = false }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(48)
                .frame(maxWidth: 1500)
                .background(Color.white.opacity(0.08))
                .cornerRadius(24)
                .padding(48)
                .frame(maxWidth: .infinity)
            }
            .opaquePage()
            .onExitCommand { showFullSummary = false }
        }
        .sheet(item: Binding(
            get: { editingRule.map { EditingRule(name: $0) } },
            set: { editingRule = $0?.name })) { editing in
            SourceKeywordEditView(
                item: shown, rule: editing.name, aliases: aliasTitles,
                current: store.sourceKeyword(bgmId: item.id, rule: editing.name) ?? ""
            ) { keyword in
                editingRule = nil
                Task { await researchRule(editing.name, keyword: keyword) }
            }
        }
        .navigationDestination(for: DetailRoute.self) { route in
            switch route {
            case .sources:
                SourceListView(item: shown, sources: $sources,
                               loading: $loadingSources,
                               unavailable: unavailableRules,
                               customKeyword: { rule in
                                   store.sourceKeyword(bgmId: item.id, rule: rule)
                               },
                               onEditKeyword: { rule in editingRule = rule })
            case .roads(let rule):
                RoadListView(rule: rule, sources: $sources)
            case .episodes(let sourceId):
                if let source = sources.first(where: { $0.id == sourceId }) {
                    EpisodeListView(item: shown, source: source)
                } else {
                    Button(L.t("noSource")) {}
                }
            }
        }
    }

    func loadDetail() async {
        guard item.id > 0, let obj = await Net.json("https://api.bgm.tv/v0/subjects/\(item.id)",
                                       headers: ["User-Agent": "Suzuhana/1.0"]) as? [String: Any]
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
        // 台灣譯名 sometimes in Bangumi infobox aliases; keep
        // every alias as a quick-pick wording for source search.
        if let infobox = obj["infobox"] as? [[String: Any]] {
            for entry in infobox where (entry["key"] as? String)?.contains("别名") == true {
                if let values = entry["value"] as? [[String: Any]] {
                    for v in values {
                        let k = v["k"] as? String ?? ""
                        if k.contains("台") || k.contains("繁") {
                            merged.titleZhTw = v["v"] as? String
                        }
                        if let alias = v["v"] as? String,
                           !merged.altTitles.contains(alias) {
                            merged.altTitles.append(alias)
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
            for alt in found.altTitles where !merged.altTitles.contains(alt) {
                merged.altTitles.append(alt)
            }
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

    /// Cache key includes this anime's custom per-source
    /// keywords, so changing one never serves stale results.
    func sourcesCacheKey(keyword: String?) -> String {
        let custom = store.sourceKeywords
            .filter { $0.key.hasPrefix("\(item.id)|") }
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        return "\(item.id)|\(keyword ?? item.title)|\(store.enabledRules.sorted().joined(separator: ","))|\(custom)"
    }

    func loadSources(keyword: String?) async {
        let cacheKey = sourcesCacheKey(keyword: keyword)
        if let cached = SourceCache.shared.get(cacheKey) {
            sources = cached
            finishedRules = store.enabledRules
            loadingSources = false
            status = cached.isEmpty ? L.t("noSource") : ""
            return
        }
        loadingSources = true
        status = ""
        sources = []
        finishedRules = []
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
        let order = Dictionary(RuleStore.shared.all.enumerated()
            .map { ($0.element.name, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        // Stream results in as each rule finishes; priority rules
        // are first in `rules` and all run in parallel (8s timeout).
        // A rule with a saved custom keyword for this anime is
        // searched with that wording only.
        await withTaskGroup(of: (String, [SourceResult]).self) { group in
            for rule in rules {
                let custom = store.sourceKeyword(bgmId: item.id, rule: rule.name)
                let ruleVariants = custom.map { kw in
                    [TitleVariants.simplified(kw), kw]
                        .reduce(into: [String]()) { acc, v in
                            if !acc.contains(v) { acc.append(v) }
                        }
                } ?? variants
                group.addTask {
                    for variant in ruleVariants {
                        let results = await RuleEngine.search(rule: rule, keyword: variant)
                        if !results.isEmpty { return (rule.name, results) }
                    }
                    return (rule.name, [])
                }
            }
            for await (ruleName, results) in group {
                finishedRules.insert(ruleName)
                let fresh = results.filter { seen.insert($0.id).inserted }
                if !fresh.isEmpty {
                    sources = (sources + fresh)
                        .sorted { (order[$0.rule] ?? 999) < (order[$1.rule] ?? 999) }
                }
            }
        }
        if !sources.isEmpty { SourceCache.shared.set(cacheKey, sources) }
        if sources.isEmpty { status = L.t("noSource") }
    }

    /// Save (or clear, when nil) one source's custom keyword for
    /// this anime and re-search just that source with it.
    func researchRule(_ ruleName: String, keyword: String?) async {
        store.setSourceKeyword(keyword, bgmId: item.id, rule: ruleName)
        guard let rule = RuleStore.shared.all.first(where: { $0.name == ruleName })
        else { return }
        sources.removeAll { $0.rule == ruleName }
        finishedRules.remove(ruleName)
        loadingSources = true
        defer { loadingSources = false }
        let variants: [String]
        if let keyword, !keyword.isEmpty {
            variants = [TitleVariants.simplified(keyword), keyword]
                .reduce(into: [String]()) { acc, v in
                    if !acc.contains(v) { acc.append(v) }
                }
        } else {
            variants = Array(TitleVariants.make(title: item.title, name: item.name).prefix(4))
        }
        var found: [SourceResult] = []
        for variant in variants {
            found = await RuleEngine.search(rule: rule, keyword: variant)
            if !found.isEmpty { break }
        }
        let order = Dictionary(RuleStore.shared.all.enumerated()
            .map { ($0.element.name, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        let known = Set(sources.map(\.id))
        sources = (sources + found.filter { !known.contains($0.id) })
            .sorted { (order[$0.rule] ?? 999) < (order[$1.rule] ?? 999) }
        finishedRules.insert(ruleName)
        status = sources.isEmpty ? L.t("noSource") : ""
        SourceCache.shared.set(sourcesCacheKey(keyword: nil), sources)
    }

}


// MARK: - Source / road / episode pages (separate pushed pages so
// focus and scroll position never jump back to the top)

struct EditingRule: Identifiable {
    let name: String
    var id: String { name }
}

/// Change one source's search keyword for this anime: manual
/// input on top, every known title wording below as quick picks
/// (each its own row/button). Saving persists per anime+source
/// and re-searches that source.
struct SourceKeywordEditView: View {
    let item: BangumiItem
    let rule: String
    let aliases: [String]
    let current: String
    let onSave: (String?) -> Void
    @State private var keyword = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("\(L.t("editSourceKeyword")) · \(rule)")
                    .font(.largeTitle.bold())
                Text(item.title).font(.title3).foregroundColor(.secondary)
                Text(L.t("editSourceKeywordHint"))
                    .font(.subheadline).foregroundColor(.secondary)
                TextField(L.t("keywordHint"), text: $keyword)
                    .frame(maxWidth: 900)
                Button(L.t("saveAndResearch")) {
                    onSave(keyword)
                }
                .disabled(keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                if !current.isEmpty {
                    Button(L.t("clearCustomKeyword"), role: .destructive) {
                        onSave(nil)
                    }
                }
                if !aliases.isEmpty {
                    Divider()
                    Text(L.t("aliasTitles")).font(.title3.bold())
                    ForEach(aliases, id: \.self) { alias in
                        Button {
                            keyword = alias
                            onSave(alias)
                        } label: {
                            HStack(spacing: 20) {
                                Image(systemName: "text.magnifyingglass")
                                Text(alias).font(.headline)
                                Spacer()
                                if alias == current {
                                    Image(systemName: "checkmark")
                                }
                            }.padding(.vertical, 6)
                        }
                        .buttonStyle(.card)
                    }
                }
                Divider()
                Button(L.t("close")) { dismiss() }
            }
            .padding(48)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .opaquePage()
        .onAppear { keyword = current }
        .onExitCommand { dismiss() }
    }
}

struct SourceListView: View {
    let item: BangumiItem
    @Binding var sources: [SourceResult]
    @Binding var loading: Bool
    var unavailable: [String] = []
    var customKeyword: (String) -> String? = { _ in nil }
    var onEditKeyword: (String) -> Void = { _ in }
    @FocusState private var focusedRule: String?
    @State private var showUnavailable = false

    var groupedRules: [String] {
        var seen: [String] = []
        for src in sources where !seen.contains(src.rule) { seen.append(src.rule) }
        return seen
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(L.t("sourceList")).font(.largeTitle.bold())
                Text(item.title).font(.title3).foregroundColor(.secondary)
                if loading { ProgressView(L.t("searchingSources")) }
                if !groupedRules.isEmpty {
                    Text("\(L.t("availableSources")) (\(groupedRules.count))")
                        .font(.title3.bold())
                } else if !loading && sources.isEmpty {
                    Button(L.t("noSource")) {}
                }
                ForEach(groupedRules, id: \.self) { rule in
                    let group = sources.filter { $0.rule == rule }
                    NavigationLink(value: DetailRoute.roads(rule)) {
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
                    }
                    .buttonStyle(.card)
                    .focused($focusedRule, equals: rule)
                    .contextMenu {
                        Button(L.t("editSourceKeyword")) { onEditKeyword(rule) }
                    }
                }
                if !unavailable.isEmpty {
                    Button {
                        showUnavailable.toggle()
                    } label: {
                        HStack(spacing: 20) {
                            Text("\(L.t("unavailableSources")) (\(unavailable.count))")
                                .font(.title3.bold())
                            Spacer()
                            Text(showUnavailable ? L.t("hideUnavailable")
                                                 : L.t("showUnavailable"))
                                .font(.headline).foregroundColor(.secondary)
                            Image(systemName: showUnavailable
                                  ? "chevron.up" : "chevron.down")
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.card)
                    if showUnavailable {
                    Text(L.t("unavailableHint"))
                        .font(.subheadline).foregroundColor(.secondary)
                    ForEach(unavailable, id: \.self) { rule in
                        Button {
                            onEditKeyword(rule)
                        } label: {
                            HStack(spacing: 24) {
                                Image(systemName: "play.rectangle.on.rectangle")
                                    .foregroundColor(.secondary)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(rule).font(.headline)
                                        .foregroundColor(.secondary)
                                    Text(customKeyword(rule)
                                         .map { "\(L.t("customKeyword"))：\($0)" }
                                         ?? L.t("noResultForSource"))
                                        .font(.subheadline).foregroundColor(.secondary)
                                }
                                Spacer()
                                Image(systemName: "pencil")
                                    .foregroundColor(.secondary)
                            }.padding(.vertical, 8)
                        }
                        .buttonStyle(.card)
                        .focused($focusedRule, equals: rule)
                        .contextMenu {
                            Button(L.t("editSourceKeyword")) { onEditKeyword(rule) }
                        }
                    }
                    }
                }
            }
            .padding(48)
        }
        .opaquePage()
        .onAppear {
            if focusedRule == nil { focusedRule = groupedRules.first }
        }
        .onChange(of: groupedRules) { rules in
            if focusedRule == nil { focusedRule = rules.first }
        }
    }
}

struct RoadListView: View {
    let rule: String
    @Binding var sources: [SourceResult]
    @FocusState private var focusedId: String?

    var roads: [SourceResult] { sources.filter { $0.rule == rule } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(rule).font(.largeTitle.bold())
                Text(L.t("pickRoad")).foregroundColor(.secondary)
                if roads.isEmpty { Button(L.t("noSource")) {} }
                ForEach(roads) { source in
                    NavigationLink(value: DetailRoute.episodes(source.id)) {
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
                    }
                    .buttonStyle(.card)
                    .focused($focusedId, equals: source.id)
                }
            }
            .padding(48)
        }
        .opaquePage()
        .onAppear {
            if focusedId == nil { focusedId = roads.first?.id }
        }
    }
}

struct EpisodeListView: View {
    let item: BangumiItem
    let source: SourceResult
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var uploads: UploadStore
    @State private var picker: (episode: Episode, rule: String, stream: String, referer: String)?
    @State private var playing: PlayRequest?
    @State private var resolving = false
    @State private var status = ""
    @State private var resumeAsk: Episode?
    @State private var pendingResume: Double = 0
    @State private var downloadAsk: Episode?
    @FocusState private var focusedEpisode: String?
    @FocusState private var cancelFocused: Bool
    /// In-flight stream resolution, so Menu can cancel it.
    @State private var resolveTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    /// Source order is oldest -> newest; newest-first reverses it.
    /// The preference is per anime (all its sources), default
    /// newest at the top.
    var sortedEpisodes: [Episode] {
        store.newestFirst(bgmId: item.id)
            ? Array(source.episodes.reversed()) : source.episodes
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("\(source.rule) · \(source.road)").font(.largeTitle.bold())
                Text(source.title).font(.title3).foregroundColor(.secondary)
                HStack(spacing: 24) {
                    Text(L.t("pickEpisode")).foregroundColor(.secondary)
                    Button(store.newestFirst(bgmId: item.id)
                           ? L.t("sortNewestFirst") : L.t("sortOldestFirst")) {
                        store.setNewestFirst(!store.newestFirst(bgmId: item.id),
                                             bgmId: item.id)
                    }
                    .buttonStyle(.bordered)
                }
                // Fixed-height status row: inserting/removing it
                // used to shift the whole list (visible jump).
                HStack(spacing: 16) {
                    if resolving { ProgressView() }
                    Text(resolving ? L.t("resolving") : status)
                        .foregroundColor(.secondary)
                }
                .frame(height: 44, alignment: .leading)
                HStack(alignment: .top, spacing: 40) {
                // Vertical list: long episode titles marquee-scroll
                // instead of stretching grid cells.
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(sortedEpisodes) { ep in
                        let pos = store.resumePosition(bgmId: item.id, episodeName: ep.name)
                        Button {
                            guard !resolving else { return }
                            if pos > 5 {
                                resumeAsk = ep
                            } else {
                                startResolving { await play(ep, resume: 0) }
                            }
                        } label: {
                            HStack(spacing: 20) {
                                MarqueeText(text: ep.name, fontSize: 30,
                                            weight: .regular, height: 44)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if store.isWatched(bgmId: item.id,
                                                   episodeNumber: ep.number) {
                                    Label(L.t("completed"),
                                          systemImage: "checkmark.circle.fill")
                                        .font(.subheadline).foregroundColor(.green)
                                } else if pos > 0 {
                                    Text("\(L.t("watchedTo")) \(Self.mmss(pos))")
                                        .font(.subheadline).foregroundColor(.secondary)
                                }
                                Image(systemName: "play.fill")
                                    .foregroundColor(.secondary)
                            }
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.card)
                        // Not .disabled while resolving: disabling
                        // greyed every episode cell for a moment
                        // (the reported flash). The action guards.
                        .focused($focusedEpisode, equals: ep.id)
                        .contextMenu {
                            Button(L.t("downloadEpisode")) {
                                downloadAsk = ep
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                episodeInfoCard
                    .frame(width: 460)
                }
            }
            .padding(48)
        }
        .opaquePage()
        .overlay {
            // Resolving is a full-screen opaque state with
            // words and a cancel affordance, not a bare
            // spinner on black.
            if resolving {
                ZStack {
                    Color.black.opacity(0.94).ignoresSafeArea()
                    VStack(spacing: 28) {
                        ProgressView().scaleEffect(1.6)
                        Text(L.t("resolving")).font(.title2.bold())
                        Text("\(item.title) · \(source.rule)")
                            .font(.headline).foregroundColor(.secondary)
                        Text(L.t("resolvingCancelHint"))
                            .foregroundColor(.secondary)
                        Button(L.t("cancel")) { cancelResolving() }
                            .focused($cancelFocused)
                    }
                    .padding(56)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(24)
                }
            }
        }
        .onChange(of: resolving) { active in
            if active {
                cancelFocused = true
            } else {
                // Focus was on the overlay's cancel button;
                // hand it back to the episode that was focused.
                let restore = focusedEpisode ?? sortedEpisodes.first?.id
                focusedEpisode = nil
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    focusedEpisode = restore
                }
            }
        }
        .onExitCommand {
            // Menu: close a dialog first, then cancel an
            // in-flight resolve, otherwise pop one level.
            if playing != nil {
                return
            } else if resumeAsk != nil {
                resumeAsk = nil
            } else if downloadAsk != nil {
                downloadAsk = nil
            } else if picker != nil {
                picker = nil
            } else if resolving {
                cancelResolving()
            } else {
                dismiss()
            }
        }
        .onAppear {
            if focusedEpisode == nil { focusedEpisode = sortedEpisodes.first?.id }
        }
        .confirmationDialog(
            downloadAsk.map {
                "\(L.t("downloadConfirmPrefix"))「\(item.title) \($0.name)」？"
            } ?? "",
            isPresented: Binding(
                get: { downloadAsk != nil },
                set: { if !$0 { downloadAsk = nil } }),
            titleVisibility: .visible) {
            if let ep = downloadAsk {
                Button(L.t("yes")) {
                    downloadAsk = nil
                    startResolving { await download(ep) }
                }
                Button(L.t("no"), role: .cancel) { downloadAsk = nil }
            }
        }
        .confirmationDialog(L.t("resumePrompt"), isPresented: Binding(
            get: { resumeAsk != nil },
            set: { if !$0 { resumeAsk = nil } })) {
            if let ep = resumeAsk {
                let pos = store.resumePosition(bgmId: item.id, episodeName: ep.name)
                Button("\(L.t("resumeContinue")) \(Self.mmss(pos))") {
                    resumeAsk = nil
                    startResolving { await play(ep, resume: pos) }
                }
                Button(L.t("fromStart")) {
                    resumeAsk = nil
                    startResolving { await play(ep, resume: 0) }
                }
            }
            Button(L.t("cancel"), role: .cancel) { resumeAsk = nil }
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
            Button(L.t("cancel"), role: .cancel) {}
        } message: {
            Text(picker?.stream ?? "")
        }
    }

    /// Right-hand column: show / source / resume information
    /// beside the episode list instead of empty space.
    var episodeInfoCard: some View {
        let watched = source.episodes.filter {
            store.isWatched(bgmId: item.id, episodeNumber: $0.number)
        }.count
        let resume = source.episodes.compactMap { ep -> (Episode, Double)? in
            let pos = store.resumePosition(bgmId: item.id,
                                           episodeName: ep.name)
            return pos > 5 ? (ep, pos) : nil
        }.last
        return VStack(alignment: .leading, spacing: 18) {
            CachedCoverImage(url: item.cover, title: item.title)
                .frame(width: 220, height: 293)
                .clipped()
                .cornerRadius(14)
            Text(item.title).font(.title3.bold())
            Text(L.t("showInfo")).font(.headline)
                .foregroundColor(.secondary)
            infoRow(L.t("currentSource"),
                    "\(source.rule) · \(source.road)")
            infoRow(L.t("totalEpisodes"), "\(source.episodes.count)")
            infoRow(L.t("watchedEpisodes"), "\(watched)")
            Text(L.t("resumeInfo")).font(.headline)
                .foregroundColor(.secondary)
            if let resume {
                Text("\(resume.0.name) · \(L.t("watchedTo")) \(Self.mmss(resume.1))")
                if let fraction = store.progressFraction(
                    bgmId: item.id, episodeName: resume.0.name) {
                    ProgressView(value: fraction).tint(.green)
                }
            } else {
                Text(L.t("noResumeInfo")).foregroundColor(.secondary)
            }
            Text(L.t("longPressDownloadHint"))
                .font(.subheadline).foregroundColor(.secondary)
        }
        .padding(32)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.08))
        .cornerRadius(20)
    }

    func infoRow(_ label: String, _ value: String) -> some View {
        HStack(spacing: 16) {
            Text(label).foregroundColor(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    func startResolving(_ work: @escaping () async -> Void) {
        resolveTask?.cancel()
        resolveTask = Task { await work() }
    }

    func cancelResolving() {
        resolveTask?.cancel()
        resolveTask = nil
        resolving = false
        status = L.t("resolveCancelled")
    }

    static func mmss(_ seconds: Double) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    func download(_ ep: Episode) async {
        resolving = true
        status = ""
        defer { resolving = false }
        guard let stream = await Resolver.resolve(ep.url, referer: source.referer) else {
            status = Task.isCancelled ? L.t("resolveCancelled")
                                      : L.t("resolveFail")
            return
        }
        if Task.isCancelled { status = L.t("resolveCancelled"); return }
        uploads.enqueue(stream: stream,
                        title: "\(item.title) \(ep.name)",
                        referer: source.referer,
                        sourceName: source.rule,
                        showTitle: item.title,
                        episodeName: ep.name,
                        episodeNumber: ep.number,
                        roadName: source.road,
                        romajiTitle: item.titleRomaji ?? "",
                        englishTitle: item.titleEn ?? "",
                        japaneseTitle: item.name)
        status = "\(L.t("downloadQueued"))：\(item.title) \(ep.name)"
    }

    func play(_ ep: Episode, resume: Double) async {
        resolving = true
        status = ""
        defer { resolving = false }
        guard let stream = await Resolver.resolve(ep.url, referer: source.referer) else {
            status = Task.isCancelled ? L.t("resolveCancelled")
                                      : L.t("resolveFail")
            return
        }
        if Task.isCancelled { status = L.t("resolveCancelled"); return }
        store.recordHistory(item: item, episode: ep, rule: source.rule)
        let choice = (episode: ep, rule: source.rule, stream: stream, referer: source.referer)
        pendingResume = resume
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
                              title: "\(item.title) \(choice.episode.name)",
                              bgmId: item.id,
                              episode: choice.episode.number,
                              showTitle: item.title,
                              stream: choice.stream, referer: choice.referer,
                              episodeName: choice.episode.name,
                              episodeTitle: source.title,
                              resumeTime: pendingResume,
                              japaneseTitle: item.name,
                              rule: choice.rule,
                              road: source.road,
                              romajiTitle: item.titleRomaji ?? "",
                              englishTitle: item.titleEn ?? "",
                              aliasTitles: item.allTitles,
                              episodes: source.episodes,
                              sourceReferer: source.referer,
                              episodePageURL: choice.episode.url)
    }
}


// MARK: - Root exit warning
//
// Attached ONLY to the home (Recommend) tab root. The exit
// warning may appear only there: Menu on a pushed page pops
// one navigation level, and Menu at any other tab root keeps
// the system behaviour. The handler checks the navigation
// path itself, so it stays correct even though the root view
// remains in the hierarchy under a pushed page (which is how
// the warning used to surface from other pages).
struct RootExitWarning: ViewModifier {
    @Binding var path: NavigationPath
    @EnvironmentObject var uploads: UploadStore
    @State private var showWarning = false
    func body(content: Content) -> some View {
        content
            .onExitCommand {
                if !path.isEmpty {
                    path.removeLast()
                } else if uploads.activeCount > 0 {
                    showWarning = true
                } else {
                    Self.suspendApp()
                }
            }
            .confirmationDialog(L.t("exitInterruptTitle"),
                                isPresented: $showWarning,
                                titleVisibility: .visible) {
                Button(L.t("exitAnyway"), role: .destructive) {
                    Self.suspendApp()
                }
                Button(L.t("stayHere"), role: .cancel) {}
            } message: {
                Text(L.t("exitInterruptMessage"))
            }
    }
    static func suspendApp() {
        _ = UIApplication.shared.perform(Selector(("suspend")))
    }
}

// MARK: - Tabs

struct RecommendView: View {
    @EnvironmentObject var store: AppStore
    @State private var path = NavigationPath()
    @State private var tab = 0
    @FocusState private var gridFocus: Int?
    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    // Page title follows the selected segment.
                    Text(tab == 0 ? L.t("thisSeason")
                                  : L.t("recentUpdates"))
                        .font(.largeTitle.bold())
                    Picker("", selection: $tab) {
                        Text(L.t("thisSeason")).tag(0)
                        Text(L.t("recentUpdates")).tag(1)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 1080)
                    if store.loading && store.days.isEmpty { ProgressView(L.t("loading")) }
                    if !store.message.isEmpty && store.days.isEmpty && tab == 1 {
                        Text(store.message).foregroundColor(.secondary)
                        Button(L.t("reload")) { Task { await store.loadCalendar() } }
                    }
                    if tab == 0 {
                        ItemGrid(items: store.seasonItems, focus: $gridFocus)
                        if store.seasonHasMore {
                            LoadMoreButton(action: {
                                let old = store.seasonItems.count
                                await store.loadMoreSeason(previous: false)
                                return store.seasonItems.indices.contains(old)
                                    ? store.seasonItems[old].id
                                    : store.seasonItems.last?.id
                            }, focus: $gridFocus)
                        }
                        Text(L.t("prevSeason")).font(.title2.bold()).padding(.top, 16)
                        ItemGrid(items: store.prevSeasonItems, focus: $gridFocus)
                        if store.prevSeasonHasMore {
                            LoadMoreButton(action: {
                                let old = store.prevSeasonItems.count
                                await store.loadMoreSeason(previous: true)
                                return store.prevSeasonItems.indices.contains(old)
                                    ? store.prevSeasonItems[old].id
                                    : store.prevSeasonItems.last?.id
                            }, focus: $gridFocus)
                        }
                    } else {
                        ItemGrid(items: Array(store.recentItems.prefix(store.recentShown)),
                                 focus: $gridFocus)
                        if store.recentShown < store.recentItems.count
                            || store.recentHasMore {
                            LoadMoreButton(action: {
                                let old = min(store.recentShown,
                                              store.recentItems.count)
                                await store.loadMoreRecent()
                                let shown = Array(store.recentItems
                                    .prefix(store.recentShown))
                                return shown.indices.contains(old)
                                    ? shown[old].id : shown.last?.id
                            }, focus: $gridFocus)
                        }
                    }
                }
                .padding(40)
            }
            .opaquePage()
            .modifier(RootExitWarning(path: $path))
            .navigationDestination(for: BangumiItem.self) { DetailView(item: $0) }
        }
        .task {
            await store.loadCalendar()
            await store.loadSeason()
        }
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
                            SelectedChip(
                                label: day.label,
                                selected: (selectedDay ?? store.todayId) == day.id
                            ) { selectedDay = day.id }
                        }
                    }
                    if store.loading && store.days.isEmpty { ProgressView(L.t("loading")) }
                    ItemGrid(items: store.days.first {
                        $0.id == (selectedDay ?? store.todayId)
                    }?.items ?? [])
                }
                .padding(48)
            }
            .opaquePage()
            .modifier(RootExitWarning(path: $path))
            .navigationDestination(for: BangumiItem.self) { DetailView(item: $0) }
        }
        .task { await store.loadCalendar() }
    }
}

struct SearchView: View {
    @EnvironmentObject var store: AppStore
    @State private var path = NavigationPath()
    @State private var query = ""
    @State private var year: Int?
    @State private var country: String?
    @State private var category: String?
    @FocusState private var gridFocus: Int?
    /// Latest search; picking another filter cancels the
    /// previous one instead of racing it.
    @State private var searchTask: Task<Void, Never>?

    let countries = ["日本", "中国", "欧美", "韩国"]
    let categories = ["科幻", "喜剧", "恋爱", "动作", "奇幻", "日常",
                      "悬疑", "校园", "冒险", "战斗", "治愈", "机战"]
    var years: [Int] {
        let current = Calendar.current.component(.year, from: Date())
        return Array(stride(from: current, through: 2000, by: -1))
    }
    var hasFilter: Bool { year != nil || country != nil || category != nil }

    var selectedSummary: String {
        [year.map { "\($0)" } ?? L.t("all"),
         country ?? L.t("all"),
         category ?? L.t("all")].joined(separator: " · ")
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text(L.t("search")).font(.largeTitle.bold())
                    Text(L.t("filterInstantHint"))
                        .foregroundColor(.secondary)
                    HStack(spacing: 24) {
                        TextField(L.t("searchHint"), text: $query)
                            .frame(maxWidth: 800)
                            .onSubmit { applyNow() }
                        Button(L.t("search")) { applyNow() }
                            .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty && !hasFilter)
                        if !query.isEmpty || hasFilter {
                            Button(L.t("clear")) {
                                searchTask?.cancel()
                                query = ""; year = nil; country = nil; category = nil
                                store.results = []; store.message = ""
                            }
                        }
                    }

                    Text(L.t("filter")).font(.title3.bold())
                    filterRow(title: L.t("year")) {
                        chip(L.t("all"), selected: year == nil) {
                            year = nil; applyNow()
                        }
                        ForEach(years, id: \.self) { y in
                            chip("\(y)", selected: year == y) {
                                year = y; applyNow()
                            }
                        }
                    }
                    filterRow(title: L.t("country"), showMore: false) {
                        chip(L.t("all"), selected: country == nil) {
                            country = nil; applyNow()
                        }
                        ForEach(countries, id: \.self) { c in
                            chip(c, selected: country == c) {
                                country = c; applyNow()
                            }
                        }
                    }
                    filterRow(title: L.t("category")) {
                        chip(L.t("all"), selected: category == nil) {
                            category = nil; applyNow()
                        }
                        ForEach(categories, id: \.self) { c in
                            chip(c, selected: category == c) {
                                category = c; applyNow()
                            }
                        }
                    }
                    // Selected conditions + live result count,
                    // in place of the old Apply button.
                    HStack(spacing: 32) {
                        Text("\(L.t("selectedFilters"))：\(selectedSummary)")
                            .font(.headline)
                        if store.loading {
                            ProgressView()
                        } else if !store.results.isEmpty {
                            Text("\(L.t("resultCount")) \(store.results.count)\(store.searchHasMore ? "+" : "") \(L.t("titlesUnit"))")
                                .font(.headline)
                                .foregroundColor(.secondary)
                        }
                    }

                    if !store.message.isEmpty {
                        Text(store.message).foregroundColor(.secondary)
                    }
                    ItemGrid(items: Array(store.results.prefix(store.searchShown)),
                             focus: $gridFocus)
                    if store.searchHasMore {
                        LoadMoreButton(action: {
                            let old = min(store.searchShown, store.results.count)
                            await store.loadMoreSearch()
                            let shown = Array(store.results
                                .prefix(store.searchShown))
                            return shown.indices.contains(old)
                                ? shown[old].id : shown.last?.id
                        }, focus: $gridFocus)
                    }
                }
                .padding(40)
            }
            .opaquePage()
            .modifier(RootExitWarning(path: $path))
            .navigationDestination(for: BangumiItem.self) { DetailView(item: $0) }
        }
        .onChange(of: query) { newValue in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 900_000_000)
                if query == newValue
                    && !newValue.trimmingCharacters(in: .whitespaces).isEmpty {
                    applyNow()
                }
            }
        }
    }

    /// Instant apply: every filter pick (and the search
    /// button) runs immediately, cancelling any search still
    /// in flight. With no filter and no keyword there is
    /// nothing to search, so results simply clear.
    func applyNow() {
        searchTask?.cancel()
        let keyword = query
        let pickedYear = year
        let pickedCountry = country
        let pickedCategory = category
        searchTask = Task { @MainActor in
            if pickedYear != nil || pickedCountry != nil
                || pickedCategory != nil {
                await store.filterSearch(keyword: keyword,
                                         year: pickedYear,
                                         country: pickedCountry,
                                         category: pickedCategory)
            } else if !keyword.trimmingCharacters(in: .whitespaces).isEmpty {
                await store.search(keyword)
            } else {
                store.results = []
                store.message = ""
            }
        }
    }

    func runSearch() async { applyNow() }

    @ViewBuilder
    func filterRow<Content: View>(title: String, showMore: Bool = true,
                                  @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                Text(title).font(.headline)
                Spacer()
                if showMore {
                    // The row scrolls sideways; say so instead
                    // of letting it look cut off.
                    Label(L.t("moreHint"), systemImage: "chevron.right")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) { content() }.padding(.vertical, 6)
            }
        }
    }

    func chip(_ label: String, selected: Bool,
              action: @escaping () -> Void) -> some View {
        SelectedChip(label: label, selected: selected, action: action)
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
                    if let entry = store.history.first(where: {
                        ($0.position ?? 0) > 5
                    }) {
                        Text(L.t("continueWatching")).font(.title2.bold())
                        NavigationLink(value: entry.item) {
                            HStack(spacing: 28) {
                                CachedCoverImage(url: entry.item.cover,
                                                 title: entry.item.title)
                                    .frame(width: 110, height: 147)
                                    .clipped().cornerRadius(10)
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(entry.item.title).font(.title3.bold())
                                    Text("\(entry.episodeName) · \(entry.sourceRule)")
                                        .foregroundColor(.secondary)
                                    if let pos = entry.position, pos > 0 {
                                        Text("\(L.t("watchedTo")) \(EpisodeListView.mmss(pos))")
                                            .foregroundColor(.secondary)
                                    }
                                    if let fraction = store.progressFraction(
                                        bgmId: entry.item.id,
                                        episodeName: entry.episodeName) {
                                        ProgressView(value: fraction)
                                            .tint(.green)
                                            .frame(maxWidth: 720)
                                    }
                                }
                                Spacer()
                                Image(systemName: "play.circle.fill")
                                    .font(.largeTitle)
                            }
                            .padding(.vertical, 10)
                        }
                        .buttonStyle(.card)
                    }
                    if store.favourites.isEmpty {
                        Text(L.t("noFav"))
                            .foregroundColor(.secondary)
                    } else {
                        ItemGrid(items: store.favourites, showProgress: true)
                    }
                    Text(L.t("history")).font(.title2.bold()).padding(.top, 16)
                    if store.history.isEmpty {
                        Text(L.t("noHistory")).foregroundColor(.secondary)
                    }
                    if store.favourites.isEmpty && store.history.isEmpty {
                        Button(L.t("reload")) { Task { await store.loadCalendar() } }
                    }
                    ForEach(store.history) { entry in
                        NavigationLink(value: entry.item) {
                            HStack(spacing: 24) {
                                CachedCoverImage(url: entry.item.cover,
                                                 title: entry.item.title)
                                    .frame(width: 90, height: 120)
                                    .clipped().cornerRadius(8)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(entry.item.title).font(.headline)
                                    Text("\(entry.sourceRule) · \(entry.episodeName)")
                                        .font(.subheadline).foregroundColor(.secondary)
                                    HStack(spacing: 16) {
                                        Text(entry.date, style: .date)
                                        if let pos = entry.position, pos > 0 {
                                            Text("\(L.t("watchedTo")) \(EpisodeListView.mmss(pos))")
                                        }
                                    }
                                    .font(.subheadline).foregroundColor(.secondary)
                                    if let fraction = store.progressFraction(
                                        bgmId: entry.item.id,
                                        episodeName: entry.episodeName) {
                                        ProgressView(value: fraction)
                                            .tint(.green)
                                            .frame(maxWidth: 560)
                                    }
                                }
                                Spacer()
                                if (entry.position ?? 0) > 5 {
                                    Label(L.t("continueWatching"),
                                          systemImage: "play.fill")
                                        .font(.subheadline)
                                        .foregroundColor(.green)
                                }
                            }
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(.card)
                    }
                }
                .padding(48)
            }
            .opaquePage()
            .modifier(RootExitWarning(path: $path))
            .navigationDestination(for: BangumiItem.self) { DetailView(item: $0) }
        }
    }
}

struct MyView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var uploads: UploadStore
    @State private var path = NavigationPath()
    /// Which destructive clear is awaiting confirmation:
    /// "history" or "favourites".
    @State private var confirmClear: String?
    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    Text(L.t("mine")).font(.largeTitle.bold())
                }
                Section(L.t("general")) {
                    Picker(L.t("language"), selection: Binding(
                        get: { store.language },
                        set: { store.language = $0 })) {
                        ForEach(AppLanguage.allCases, id: \.rawValue) { lang in
                            Text(lang.label).tag(lang)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                Section(L.t("playback")) {
                    NavigationLink(value: "danmaku") {
                        Label(L.t("danmakuSettings"), systemImage: "text.bubble")
                    }
                    NavigationLink(value: "playbackSettings") {
                        Label(L.t("playbackSettings"),
                              systemImage: "play.rectangle.on.rectangle")
                    }
                    Picker(L.t("defaultPlayer"), selection: Binding(
                        get: { store.defaultPlayer },
                        set: { store.defaultPlayer = $0 })) {
                        Text(L.t("askEach")).tag("ask")
                        Text(L.t("internal")).tag("internal")
                        ForEach(ExternalPlayer.all.filter(\.installed)) { player in
                            Text(player.name).tag(player.id)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    NavigationLink(value: "uploads") {
                        Label("\(L.t("myUploads")) (\(uploads.totalCount))",
                              systemImage: "qrcode")
                    }
                    if uploads.busy || !uploads.status.isEmpty {
                        Text(uploads.status).foregroundColor(.secondary)
                    }
                    NavigationLink(value: "bangumi") {
                        Label(L.t("bangumiAccount"),
                              systemImage: "person.crop.circle.badge.checkmark")
                    }
                    NavigationLink(value: "rules") {
                        Label("\(L.t("ruleSettings")) (\(RuleStore.shared.all.count))",
                              systemImage: "list.bullet.rectangle")
                    }
                }
                Section(L.t("data")) {
                    NavigationLink(value: "exportImport") {
                        Label(L.t("exportImport"),
                              systemImage: "square.and.arrow.up.on.square")
                    }
                }
                // Destructive actions live in their own group,
                // away from everyday rows, and always confirm.
                Section(L.t("dangerZone")) {
                    Button(role: .destructive) {
                        confirmClear = "history"
                    } label: {
                        Label("\(L.t("clearHistory")) (\(store.history.count))",
                              systemImage: "trash")
                    }
                    .disabled(store.history.isEmpty)
                    Button(role: .destructive) {
                        confirmClear = "favourites"
                    } label: {
                        Label("\(L.t("clearFav")) (\(store.favourites.count))",
                              systemImage: "trash")
                    }
                    .disabled(store.favourites.isEmpty)
                }
            }
            .opaquePage()
            .modifier(RootExitWarning(path: $path))
            .toolbar(.hidden, for: .navigationBar) // no floating grey title overlay
            .confirmationDialog(
                confirmClear == "history" ? L.t("clearHistory")
                                          : L.t("clearFav"),
                isPresented: Binding(
                    get: { confirmClear != nil },
                    set: { if !$0 { confirmClear = nil } }),
                titleVisibility: .visible) {
                Button(L.t("confirmClear"), role: .destructive) {
                    if confirmClear == "history" {
                        store.clearHistoryThorough()
                    } else {
                        store.clearFavouritesThorough()
                    }
                    confirmClear = nil
                }
                Button(L.t("cancel"), role: .cancel) { confirmClear = nil }
            } message: {
                Text(confirmClear == "history"
                     ? L.t("clearHistoryConfirm")
                     : L.t("clearFavConfirm"))
            }
            .navigationDestination(for: BangumiItem.self) { DetailView(item: $0) }
            .navigationDestination(for: String.self) { route in
                switch route {
                case "uploads": UploadsView()
                case "danmaku": DanmakuSettingsView()
                case "bangumi": BangumiAccountView()
                case "playbackSettings": PlaybackSettingsView()
                case "exportImport": ExportImportView()
                default: RulesView()
                }
            }
        }
    }
}

struct RulesView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject var rules = RuleStore.shared
    @State private var importURL = ""
    @State private var repoInput = ""
    @State private var showRepoAdvanced = false
    /// 0 = all, 1 = enabled only, 2 = disabled only.
    @State private var ruleFilter = 0
    /// Enabled-first order snapshotted on entry, so toggling a
    /// rule does not make its row jump away under the focus.
    @State private var orderSnapshot: [String] = []

    var displayedRules: [SourceRule] {
        let order = Dictionary(orderSnapshot.enumerated()
            .map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        return rules.all
            .filter { rule in
                switch ruleFilter {
                case 1: return store.enabledRules.contains(rule.name)
                case 2: return !store.enabledRules.contains(rule.name)
                default: return true
                }
            }
            .sorted {
                (order[$0.name] ?? 999) < (order[$1.name] ?? 999)
            }
    }

    var body: some View {
        List {
            Section {
                Text(L.t("ruleSettings")).font(.largeTitle.bold())
                Text("\(L.t("enabledCount")) \(rules.all.filter { store.enabledRules.contains($0.name) }.count) / \(rules.all.count)")
                    .font(.headline).foregroundColor(.secondary)
            }
            Section(L.t("ruleRepo")) {
                // Current source shown once; updating is the
                // main action, changing the URL is advanced.
                LabeledContent(L.t("ruleRepoCurrent")) {
                    Text(rules.repoURL)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.trailing)
                }
                Button(L.t("updateRulesGitHub")) {
                    Task { await rules.updateFromGitHub() }
                }.disabled(rules.busy)
                if rules.busy { ProgressView() }
                if let updated = rules.updatedAt {
                    Text("\(L.t("lastUpdated")): \(updated.formatted(date: .abbreviated, time: .shortened)) · \(rules.all.count)")
                        .foregroundColor(.secondary)
                }
                if !rules.status.isEmpty {
                    Text(rules.status).foregroundColor(.secondary)
                }
                Button {
                    showRepoAdvanced.toggle()
                } label: {
                    HStack(spacing: 16) {
                        Text("\(L.t("advancedSettings")) · \(L.t("changeRepoURL"))")
                        Spacer()
                        Image(systemName: showRepoAdvanced
                              ? "chevron.up" : "chevron.down")
                            .foregroundColor(.secondary)
                    }
                }
                if showRepoAdvanced {
                    TextField(L.t("repoURLHint"), text: $repoInput)
                    // Each action is its own List row: multiple
                    // Buttons in one tvOS List row merge into a
                    // single focus.
                    Button(L.t("save")) {
                        let value = repoInput.trimmingCharacters(in: .whitespaces)
                        if !value.isEmpty {
                            rules.repoURL = value
                            repoInput = ""
                        }
                    }
                    .disabled(repoInput.trimmingCharacters(in: .whitespaces).isEmpty
                              || repoInput == rules.repoURL)
                    Button(L.t("resetDefault")) {
                        rules.repoURL = RuleStore.defaultRepoURL
                        repoInput = ""
                    }
                    Text(L.t("ruleRepoNotRecommended"))
                        .font(.subheadline).foregroundColor(.secondary)
                }
            }
            Section(L.t("importRuleURL")) {
                TextField("https://…/rule.json", text: $importURL)
                Button(L.t("import")) {
                    Task { await rules.importFromURL(importURL) }
                }.disabled(rules.busy || importURL.isEmpty)
            }
            Section {
                Text(L.t("ruleToggles"))
                    .font(.subheadline).foregroundColor(.secondary)
                Picker("", selection: $ruleFilter) {
                    Text(L.t("ruleFilterAll")).tag(0)
                    Text(L.t("ruleFilterOn")).tag(1)
                    Text(L.t("ruleFilterOff")).tag(2)
                }
                .pickerStyle(.segmented)
                Button(L.t("enableAll")) {
                    store.enabledRules = Set(rules.all.map { $0.name })
                }
                Button(L.t("priorityOnly")) {
                    store.enabledRules = Set(RuleStore.priority)
                }
                ForEach(displayedRules, id: \.name) { rule in
                    // 開／關 in words instead of the system
                    // Toggle's On/Off, same selected language
                    // as the rest of the app.
                    Button {
                        if store.enabledRules.contains(rule.name) {
                            store.enabledRules.remove(rule.name)
                        } else {
                            store.enabledRules.insert(rule.name)
                        }
                    } label: {
                        HStack(spacing: 20) {
                            Text(rule.name)
                            Spacer()
                            if store.enabledRules.contains(rule.name) {
                                Label(L.t("on"),
                                      systemImage: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                            } else {
                                Label(L.t("off"), systemImage: "circle")
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .opaquePage()
        .toolbar(.hidden, for: .navigationBar) // no floating grey title overlay
        .onAppear {
            if orderSnapshot.isEmpty {
                orderSnapshot = rules.all
                    .sorted {
                        let a = store.enabledRules.contains($0.name)
                        let b = store.enabledRules.contains($1.name)
                        if a != b { return a }
                        return $0.name < $1.name
                    }
                    .map(\.name)
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var store = AppStore()
    @StateObject private var uploads = UploadStore()
    @ObservedObject private var bangumi = BangumiSync.shared
    @State private var selectedTab = 0
    var body: some View {
        // No exit handler here: Menu must pop one navigation
        // level at a time on every page, and the download
        // exit warning appears only at the home tab root
        // (RootExitWarning, attached to RecommendView only).
        // Deliberately no .id(store.language): that rebuilt
        // the whole TabView on every language change, resetting
        // the selected tab and focus and flashing covers back
        // to placeholders. Views observe the store, so labels
        // still switch language in place, on the same page.
        TabView(selection: $selectedTab) {
            RecommendView()
                .tabItem { Label(L.t("recommend"), systemImage: "play.tv") }
                .tag(0)
            TimelineView()
                .tabItem { Label(L.t("timeline"), systemImage: "calendar") }
                .tag(1)
            SearchView()
                .tabItem { Label(L.t("search"), systemImage: "magnifyingglass") }
                .tag(2)
            CollectView()
                .tabItem { Label(L.t("collect"), systemImage: "heart") }
                .tag(3)
            MyView()
                .tabItem { Label(L.t("mine"), systemImage: "person.crop.circle") }
                .tag(4)
        }
        .background(Color.black.ignoresSafeArea())
        .environmentObject(store)
        .environmentObject(uploads)
        .task {
            // Every launch: import Bangumi records (conflicts
            // prompt, naming the newer side), then keep
            // uploading completed records periodically.
            await BangumiSync.shared.importOnLaunch(store: store)
            await BangumiSync.shared.periodicUpload(store: store)
        }
        .fullScreenCover(item: Binding(
            get: { bangumi.conflicts.first },
            set: { _ in })) { conflict in
            BangumiConflictView(conflict: conflict)
                .environmentObject(store)
        }
    }
}

@main
struct SuzuhanaApp: App {
    var body: some Scene {
        WindowGroup { ContentView().preferredColorScheme(.dark) }
    }
}
