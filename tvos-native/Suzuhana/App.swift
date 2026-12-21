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

/// Four-language wording for strings that have no L10n.swift
/// entry yet (that file is outside this change). Written
/// Chinese for both Chinese variants, matching the app style.
private func appText(_ zhHant: String, _ zhHans: String,
                     _ en: String, _ ja: String) -> String {
    switch L.lang {
    case .zhHant: return zhHant
    case .zhHans: return zhHans
    case .en: return en
    case .ja: return ja
    }
}

// MARK: - Models

struct BangumiItem: Identifiable, Codable, Hashable {
    let id: Int
    var name: String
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
        // Every other field is optional and length-capped: one
        // malformed or oversized field (persisted data, import,
        // remote catalogue) must not lose the whole record.
        func text(_ key: CodingKeys, limit: Int) -> String? {
            guard let value = try? c.decode(String.self, forKey: key)
            else { return nil }
            return String(value.prefix(limit))
        }
        name = text(.name, limit: 1_000) ?? ""
        nameCn = text(.nameCn, limit: 1_000)
        summary = text(.summary, limit: 20_000)
        images = try? c.decode(Images.self, forKey: .images)
        airDate = text(.airDate, limit: 32)
        if let rating = try? c.decode(Double.self, forKey: .ratingScore),
           rating.isFinite {
            ratingScore = min(max(rating, 0), 10)
        } else {
            ratingScore = nil
        }
        altTitles = ((try? c.decode([String].self, forKey: .altTitles)) ?? [])
            .prefix(50).map { String($0.prefix(500)) }
        titleEn = text(.titleEn, limit: 1_000)
        titleRomaji = text(.titleRomaji, limit: 1_000)
        titleJa = text(.titleJa, limit: 1_000)
        titleZhTw = text(.titleZhTw, limit: 1_000)
        summaryEn = text(.summaryEn, limit: 20_000)
        summaryJa = text(.summaryJa, limit: 20_000)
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
        let raw = images?.large ?? images?.common ?? images?.medium ?? ""
        guard raw.count <= 2_048 else { return nil }
        return URL(string: raw)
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
    /// digits are never concatenated across the title, and a
    /// resolution is never an episode: "1080p 第12集",
    /// "[720P] 12" and "1920x1080 第12集" all parse as 12,
    /// while a bare "第1080集" still parses as 1080.
    static func parseNumber(_ name: String) -> Int {
        let pattern = #"(\d+)(?:\.(\d+))?"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return 0 }
        let ns = name as NSString
        // UTF-16 units, so an emoji or other surrogate pair
        // beside the number can never trap a Character init.
        func unit(at index: Int) -> UInt16? {
            guard index >= 0, index < ns.length else { return nil }
            return ns.character(at: index)
        }
        func isDigit(_ value: UInt16?) -> Bool {
            guard let value else { return false }
            return (48...57).contains(Int(value))
        }
        for m in re.matches(in: name, range: NSRange(location: 0, length: ns.length)) {
            guard let v = Int(ns.substring(with: m.range(at: 1))) else { continue }
            let start = m.range.location
            let end = m.range.location + m.range.length
            // Resolution suffix / dimensions: 1080p, 720P60,
            // 1920x1080 (both halves), 1280×720.
            // p / P
            if let next = unit(at: end), next == 112 || next == 80 {
                continue
            }
            // x / X / × followed by a digit
            if let next = unit(at: end),
               next == 120 || next == 88 || next == 215,
               isDigit(unit(at: end + 1)) {
                continue
            }
            if let prev = unit(at: start - 1),
               prev == 120 || prev == 88 || prev == 215,
               isDigit(unit(at: start - 2)) {
                continue
            }
            // Frame rate after a resolution: 720p60, 1080P24.
            // ("EP12" is safe: the P there follows a letter.)
            if let prev = unit(at: start - 1),
               prev == 112 || prev == 80,
               isDigit(unit(at: start - 2)) {
                continue
            }
            // Explicit frame rate: 24fps, 60FPS.
            if let next = unit(at: end), next == 102 || next == 70,
               let second = unit(at: end + 1),
               second == 112 || second == 80,
               let third = unit(at: end + 2),
               third == 115 || third == 83 {
                continue
            }
            if m.range(at: 2).location != NSNotFound { return 0 }
            if v >= 1900 && v <= 2100 { continue }
            if v > 0 && v <= 10_000 { return v }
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
    /// Hard cap on every response body read through Net
    /// (catalogue, danmaku, source pages, covers, Bangumi
    /// sync). The body is streamed and the transfer is
    /// cancelled the moment the cap is exceeded, so a hostile
    /// or broken endpoint cannot exhaust memory first and be
    /// rejected afterwards.
    static let maxResponseBytes = 8 * 1024 * 1024

    static func fetch(_ request: URLRequest)
        async -> (Data, HTTPURLResponse)? {
        let fetcher = BoundedNetFetcher(limit: maxResponseBytes)
        return await withTaskCancellationHandler(handler: {
            fetcher.cancel()
        }, operation: {
            await fetcher.start(request)
        })
    }

    private static func request(_ url: String, method: String = "GET",
                                headers: [String: String] = [:],
                                body: Data? = nil) -> URLRequest? {
        guard let u = URL(string: url),
              let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.httpMethod = method
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        return req
    }

    static func get(_ url: String, headers: [String: String] = [:]) async -> String? {
        guard let req = request(url, headers: headers),
              let (data, resp) = await fetch(req),
              (200..<300).contains(resp.statusCode)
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
        var comps = URLComponents(); comps.queryItems = fields
        var allHeaders = headers
        allHeaders["Content-Type"] = "application/x-www-form-urlencoded"
        guard let req = request(
                url, method: "POST", headers: allHeaders,
                body: comps.percentEncodedQuery?.data(using: .utf8)),
              let (data, resp) = await fetch(req),
              (200..<300).contains(resp.statusCode)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func postJSON(_ url: String, body: [String: Any],
                         headers: [String: String] = [:]) async -> Any? {
        var allHeaders = headers
        allHeaders["Content-Type"] = "application/json"
        guard let payload = try? JSONSerialization.data(withJSONObject: body),
              let req = request(url, method: "POST",
                                headers: allHeaders, body: payload),
              let (data, resp) = await fetch(req),
              (200..<300).contains(resp.statusCode)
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

/// Streaming fetcher behind Net.fetch: enforces the byte cap
/// while downloading (declared length first, then chunk by
/// chunk), honours task cancellation, and only follows
/// http/https redirects, dropping credentials when a redirect
/// crosses hosts or downgrades https to http.
private final class BoundedNetFetcher: NSObject, URLSessionDataDelegate {
    private let limit: Int
    private let lock = NSLock()
    private var data = Data()
    private var response: HTTPURLResponse?
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse)?, Never>?
    private var finished = false
    private var cancelled = false
    private var task: URLSessionDataTask?
    private var session: URLSession?

    init(limit: Int) { self.limit = limit }

    func start(_ request: URLRequest) async -> (Data, HTTPURLResponse)? {
        await withCheckedContinuation { cont in
            lock.lock()
            if cancelled {
                lock.unlock()
                cont.resume(returning: nil)
                return
            }
            continuation = cont
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = request.timeoutInterval
            config.timeoutIntervalForResource =
                max(30, request.timeoutInterval * 2)
            let session = URLSession(configuration: config,
                                     delegate: self, delegateQueue: nil)
            self.session = session
            let task = session.dataTask(with: request)
            self.task = task
            lock.unlock()
            task.resume()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
        finish(nil)
    }

    private func finish(_ result: (Data, HTTPURLResponse)?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let cont = continuation
        continuation = nil
        let session = self.session
        self.session = nil
        task = nil
        lock.unlock()
        session?.invalidateAndCancel()
        cont?.resume(returning: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(nil)
            return
        }
        if http.expectedContentLength > Int64(limit) {
            completionHandler(.cancel)
            finish(nil)
            return
        }
        lock.lock()
        self.response = http
        data = Data()
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive chunk: Data) {
        lock.lock()
        data.append(chunk)
        let overLimit = data.count > limit
        lock.unlock()
        if overLimit {
            dataTask.cancel()
            finish(nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        let result: (Data, HTTPURLResponse)?
        if error == nil && !cancelled, let response {
            result = (data, response)
        } else {
            result = nil
        }
        lock.unlock()
        finish(result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            // Refuse the redirect; the 3xx response itself is
            // delivered and callers reject non-2xx statuses.
            completionHandler(nil)
            return
        }
        var next = request
        let fromHost = response.url?.host?.lowercased()
        let toHost = url.host?.lowercased()
        let downgrade = response.url?.scheme?.lowercased() == "https"
            && scheme == "http"
        if fromHost != toHost || downgrade {
            next.setValue(nil, forHTTPHeaderField: "Authorization")
            next.setValue(nil, forHTTPHeaderField: "Cookie")
        }
        completionHandler(next)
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

    /// Snap/clamp every numeric field to the values the
    /// settings pickers actually offer, so a stored value
    /// outside the offered set can never leave a picker with
    /// no selection or the overlay with an impossible size.
    mutating func clamp() {
        func snap(_ value: Double, _ allowed: [Double],
                  fallback: Double) -> Double {
            guard value.isFinite else { return fallback }
            return allowed.min(by: { abs($0 - value) < abs($1 - value) })
                ?? fallback
        }
        area = snap(area, [1.0, 0.75, 0.5, 0.25, 0.125, 0.0625],
                    fallback: 0.5)
        speed = snap(speed, [0.7, 1.0, 1.4], fallback: 1.0)
        fontSize = fontSize.isFinite
            ? min(max(fontSize, 20), 56) : 34
        opacity = opacity.isFinite
            ? min(max(opacity, 0.1), 1.0) : 0.9
        var seen = Set<String>()
        blockedKeywords = blockedKeywords.compactMap { keyword in
            let trimmed = keyword.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, trimmed.count <= 100,
                  seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
        if blockedKeywords.count > 200 {
            blockedKeywords = Array(blockedKeywords.prefix(200))
        }
    }
}

extension DanmakuSettings {
    /// Per-field tolerant decoding: one malformed field falls
    /// back to its default instead of discarding every
    /// danmaku setting the user saved.
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? enabled
        bold = (try? c.decode(Bool.self, forKey: .bold)) ?? bold
        showTop = (try? c.decode(Bool.self, forKey: .showTop)) ?? showTop
        showBottom = (try? c.decode(Bool.self, forKey: .showBottom))
            ?? showBottom
        showScroll = (try? c.decode(Bool.self, forKey: .showScroll))
            ?? showScroll
        area = (try? c.decode(Double.self, forKey: .area)) ?? area
        speed = (try? c.decode(Double.self, forKey: .speed)) ?? speed
        fontSize = (try? c.decode(Double.self, forKey: .fontSize))
            ?? fontSize
        opacity = (try? c.decode(Double.self, forKey: .opacity)) ?? opacity
        blockedKeywords = (try? c.decode([String].self,
                                         forKey: .blockedKeywords)) ?? []
        textConversion = try? c.decode(DanmakuTextConversion.self,
                                       forKey: .textConversion)
        mergeDuplicates = try? c.decode(Bool.self,
                                        forKey: .mergeDuplicates)
        clamp()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(bold, forKey: .bold)
        try c.encode(showTop, forKey: .showTop)
        try c.encode(showBottom, forKey: .showBottom)
        try c.encode(showScroll, forKey: .showScroll)
        try c.encode(area, forKey: .area)
        try c.encode(speed, forKey: .speed)
        try c.encode(fontSize, forKey: .fontSize)
        try c.encode(opacity, forKey: .opacity)
        try c.encode(blockedKeywords, forKey: .blockedKeywords)
        try c.encodeIfPresent(textConversion, forKey: .textConversion)
        try c.encodeIfPresent(mergeDuplicates, forKey: .mergeDuplicates)
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, bold, showTop, showBottom, showScroll
        case area, speed, fontSize, opacity, blockedKeywords
        case textConversion, mergeDuplicates
    }
}

// MARK: - App store (catalogue, favourites, history, settings)

@MainActor

/// User-selectable accent theme. Pink (the Suzuhana chick
/// pink) is the default; green stays available. The choice
/// persists and every accent / selected / checkmark /
/// progress colour in the app reads `Color.theme`.
enum ThemeColor: String, CaseIterable {
    case pink, blue, purple, orange, red, green
    nonisolated var color: Color {
        switch self {
        case .pink: return Color(red: 0.98, green: 0.55, blue: 0.72)
        case .blue: return .blue
        case .purple: return .purple
        case .orange: return .orange
        case .red: return .red
        case .green: return .green
        }
    }
    var label: String {
        switch self {
        case .pink: return appText("粉紅", "粉红", "Pink", "ピンク")
        case .blue: return appText("藍色", "蓝色", "Blue", "ブルー")
        case .purple: return appText("紫色", "紫色", "Purple", "パープル")
        case .orange: return appText("橙色", "橙色", "Orange", "オレンジ")
        case .red: return appText("紅色", "红色", "Red", "レッド")
        case .green: return appText("綠色", "绿色", "Green", "グリーン")
        }
    }
    nonisolated static var current: ThemeColor {
        ThemeColor(rawValue: UserDefaults.standard.string(forKey: "themeColor") ?? "") ?? .pink
    }
}
extension Color {
    nonisolated static var theme: Color { ThemeColor.current.color }
}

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
    private var seasonOffset = 0
    private var prevSeasonOffset = 0
    private var recentOffset = 0
    private var searchOffset = 0
    private var lastFilter: (keyword: String, year: Int?,
                             country: String?, category: String?)?
    /// Calendar loading (Recommend / Timeline).
    @Published var loading = false
    @Published var searchLoading = false
    @Published var seasonLoading = false
    /// Failure flags distinct from "loaded but empty", so the
    /// Recommend / Timeline pages can offer a real retry
    /// instead of a blank list.
    @Published var calendarFailed = false
    @Published var seasonFailed = false
    @Published var prevSeasonFailed = false
    private var calendarInFlight = false
    private var seasonInFlight = false
    private var recentInFlight = false
    private var seasonMoreInFlight = false
    private var prevSeasonMoreInFlight = false
    private var searchMoreInFlight = false
    /// Bumped by every catalogue search / clear, so a stale
    /// search can never write results, filter or loading
    /// state over a newer one.
    private var searchGeneration = 0
    @Published var message = ""

    // MARK: Tombstones (deleted favourites stay deleted)
    //
    // Removing a favourite (single toggle or clear-all)
    // records its id here. Every path that could bring it
    // back — Bangumi auto-import, backup import assigning
    // store.favourites / watched / history / progress from
    // Features.swift, periodic upload — is checked against
    // this set on the App/Bangumi side. Only an explicit
    // local action clears a tombstone: re-favouriting, or
    // actually playing the show again (recordHistory /
    // markWatched / saveProgress).

    private var tombstoneCache: Set<Int> = []

    /// Robust read: older or hand-edited defaults may hold
    /// NSNumber or String elements; a strict [Int] cast
    /// failing would silently drop every tombstone and let
    /// deleted favourites resurrect on the next import.
    static func storedTombstoneIds() -> Set<Int> {
        guard let raw = UserDefaults.standard
            .array(forKey: "bangumiTombstones") else { return [] }
        var out = Set<Int>()
        for element in raw {
            if let number = element as? NSNumber {
                out.insert(number.intValue)
            } else if let text = element as? String,
                      let value = Int(text) {
                out.insert(value)
            }
            if out.count >= 10_000 { break }
        }
        return out.filter { $0 != 0 }
    }
    func isTombstoned(_ id: Int) -> Bool { tombstoneCache.contains(id) }
    func tombstonedIds() -> Set<Int> { tombstoneCache }
    private func persistTombstones() {
        defaults.set(Array(tombstoneCache).sorted(),
                     forKey: "bangumiTombstones")
    }
    func addTombstones(_ ids: [Int]) {
        let fresh = ids.filter { $0 != 0 && !tombstoneCache.contains($0) }
        guard !fresh.isEmpty else { return }
        tombstoneCache.formUnion(fresh.prefix(
            max(0, 10_000 - tombstoneCache.count)))
        persistTombstones()
    }
    func clearTombstone(_ id: Int) {
        guard tombstoneCache.remove(id) != nil else { return }
        persistTombstones()
    }
    /// Dictionary guard for import-style assignments: a
    /// tombstoned key that was absent stays absent, and one
    /// that already existed (unfavourited but still watched)
    /// keeps its old value instead of being expanded by an
    /// import or a Bangumi setWatched.
    private func tombstoneGuarded<V>(
        _ new: [String: V], old: [String: V],
        idOf: (String) -> Int?) -> [String: V] {
        guard !tombstoneCache.isEmpty else { return new }
        var out = new
        for key in new.keys {
            guard let id = idOf(key),
                  tombstoneCache.contains(id) else { continue }
            if let oldValue = old[key] {
                out[key] = oldValue
            } else {
                out.removeValue(forKey: key)
            }
        }
        return out
    }
    private static func keySubjectId(_ key: String) -> Int? {
        Int(key.split(separator: "|").first ?? "")
    }

    @Published var favourites: [BangumiItem] = [] {
        didSet {
            // Last line of defence, whoever assigned: no
            // duplicates, no tombstoned (deleted) favourites
            // resurrected by Bangumi import or backup import.
            var seen = Set<Int>()
            let cleaned = favourites.filter {
                $0.id != 0 && !tombstoneCache.contains($0.id)
                    && seen.insert($0.id).inserted
            }
            let capped = Array(cleaned.prefix(5_000))
            if capped.map(\.id) != favourites.map(\.id) {
                favourites = capped
            }
            save(favourites, "favourites")
        }
    }
    @Published var history: [HistoryEntry] = [] {
        didSet {
            var seen = Set<String>()
            let oldKeys = Set(oldValue.map {
                "\($0.item.id)|\($0.episodeName)|\($0.date.timeIntervalSince1970)"
            })
            var cleaned: [HistoryEntry] = []
            var changed = false
            for var entry in history {
                let key = "\(entry.item.id)|\(entry.episodeName)"
                guard entry.item.id != 0,
                      seen.insert(key).inserted else {
                    changed = true
                    continue
                }
                // Imported history for a deleted favourite
                // does not come back; history that already
                // existed locally is kept.
                let fullKey = "\(key)|\(entry.date.timeIntervalSince1970)"
                if tombstoneCache.contains(entry.item.id),
                   !oldKeys.contains(fullKey) {
                    changed = true
                    continue
                }
                if let pos = entry.position,
                   !pos.isFinite || pos < 0 {
                    entry.position = nil
                    changed = true
                }
                cleaned.append(entry)
                if cleaned.count >= 100 {
                    if history.count > cleaned.count {
                        changed = true
                    }
                    break
                }
            }
            if changed {
                history = cleaned
            }
            save(history, "history")
        }
    }

    // Settings (persisted)
    @Published var danmakuSettings = DanmakuSettings() {
        didSet {
            var clamped = danmakuSettings
            clamped.clamp()
            if clamped != danmakuSettings {
                danmakuSettings = clamped
            }
            save(danmakuSettings, "danmakuSettings")
        }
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
        didSet {
            // A single NaN/infinite value would make the
            // whole dictionary fail to encode and silently
            // stop progress persisting at all.
            let sanitized = progress.filter {
                $0.value.isFinite && $0.value > 0
                    && $0.value <= 86_400
            }
            let guarded = tombstoneGuarded(
                sanitized, old: oldValue, idOf: Self.keySubjectId)
            if guarded != progress { progress = guarded }
            save(progress, "progress")
        }
    }
    /// Total duration per progress key, so continue-watching
    /// progress bars show a real fraction instead of a guess.
    /// Older records have no duration and show text only.
    @Published var progressDurations: [String: Double] = [:] {
        didSet {
            let sanitized = progressDurations.filter {
                $0.value.isFinite && $0.value > 0
                    && $0.value <= 86_400
            }
            let guarded = tombstoneGuarded(
                sanitized, old: oldValue,
                idOf: Self.keySubjectId)
            if guarded != progressDurations {
                progressDurations = guarded
            }
            save(progressDurations, "progressDurations")
        }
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
        didSet {
            let guarded = tombstoneGuarded(
                watchedEpisodes, old: oldValue,
                idOf: { Int($0) })
            if guarded != watchedEpisodes {
                watchedEpisodes = guarded
            }
            save(watchedEpisodes, "watchedEpisodes")
        }
    }
    /// When the local record for an anime last changed (epoch),
    /// used to tell which side is newer in a Bangumi conflict.
    @Published var localRecordUpdated: [String: Double] = [:] {
        didSet {
            let guarded = tombstoneGuarded(
                localRecordUpdated, old: oldValue,
                idOf: { Int($0) })
            if guarded != localRecordUpdated {
                localRecordUpdated = guarded
            }
            save(localRecordUpdated, "localRecordUpdated")
        }
    }
    func isWatched(bgmId: Int, episodeNumber: Int) -> Bool {
        watchedEpisodes["\(bgmId)"]?.contains(episodeNumber) ?? false
    }
    func watchedMax(bgmId: Int) -> Int {
        watchedEpisodes["\(bgmId)"]?.max() ?? 0
    }
    func markWatched(bgmId: Int, episodeNumber: Int, touch: Bool = true) {
        guard bgmId > 0, (1...10_000).contains(episodeNumber) else { return }
        // Completing an episode is explicit local engagement:
        // the show is being watched again, so it may be
        // favourited / synced again.
        clearTombstone(bgmId)
        var list = watchedEpisodes["\(bgmId)"] ?? []
        if !list.contains(episodeNumber) {
            list.append(episodeNumber)
            watchedEpisodes["\(bgmId)"] = list.sorted()
        }
        if touch { localRecordUpdated["\(bgmId)"] = Date().timeIntervalSince1970 }
    }
    /// Apply a Bangumi ep_status ("watched up to N") without
    /// rewriting a non-continuous local record: existing
    /// episodes are never deleted and gaps are never filled
    /// in as watched. A fresh record becomes 1...N; an
    /// existing {1, 3} with N = 5 becomes {1, 3, 5}.
    /// `preservingExisting: false` is only for the user's
    /// explicit conflict choice to overwrite local with the
    /// Bangumi record, where the record really is replaced.
    func setWatched(bgmId: Int, upTo episodeNumber: Int,
                    preservingExisting: Bool = true) {
        guard bgmId > 0 else { return }
        let capped = min(max(episodeNumber, 0), 10_000)
        let key = "\(bgmId)"
        if !preservingExisting {
            watchedEpisodes[key] = capped > 0 ? Array(1...capped) : []
            return
        }
        guard capped > 0 else { return }
        let existing = (watchedEpisodes[key] ?? [])
            .filter { (1...10_000).contains($0) }
        if existing.isEmpty {
            watchedEpisodes[key] = Array(1...capped)
        } else if !existing.contains(capped) {
            watchedEpisodes[key] = (existing + [capped]).sorted()
        }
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
        // Tombstones first, so no assignment below (or any
        // later Bangumi / backup import) can resurrect them.
        addTombstones(ids)
        favourites = []
        for id in ids {
            watchedEpisodes.removeValue(forKey: "\(id)")
            localRecordUpdated.removeValue(forKey: "\(id)")
            progress = progress.filter { !$0.key.hasPrefix("\(id)|") }
            progressDurations = progressDurations.filter { !$0.key.hasPrefix("\(id)|") }
        }
    }
    // MARK: Setting value clamping
    //
    // Every persisted setting is validated on the way in
    // (init) and on every change (didSet): a stored value
    // outside the offered set must never leave a segmented
    // picker with no selection or playback with an
    // impossible rate / size / offset.

    static func clampedSetting(_ value: Double,
                               _ range: ClosedRange<Double>,
                               fallback: Double) -> Double {
        value.isFinite
            ? min(max(value, range.lowerBound), range.upperBound)
            : fallback
    }
    static func snappedPlaybackRate(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        let allowed = [0.75, 1.0, 1.25, 1.5, 2.0]
        return allowed.min(by: { abs($0 - value) < abs($1 - value) })
            ?? 1.0
    }
    static func snappedTouchBoostRate(_ value: Double) -> Double {
        guard value.isFinite else { return 2.0 }
        let allowed = [1.25, 1.5, 2.0, 2.5, 3.0]
        return allowed.min(by: { abs($0 - value) < abs($1 - value) })
            ?? 2.0
    }
    static func validatedDefaultPlayer(_ value: String) -> String {
        let allowed = ["ask", "internal"]
            + ExternalPlayer.all.map(\.id)
        return allowed.contains(value) ? value : "ask"
    }
    static func validatedVideoGravity(_ value: String) -> String {
        ["aspect", "fill", "stretch"].contains(value) ? value : "aspect"
    }
    static func sanitizedEnabledRules(_ rules: Set<String>) -> Set<String> {
        let valid = rules.filter { !$0.isEmpty && $0.count <= 128 }
        guard valid.count > 1_000 else { return valid }
        let priority = Dictionary(
            RuleStore.priority.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        return Set(valid.sorted {
            (priority[$0] ?? Int.max, $0) < (priority[$1] ?? Int.max, $1)
        }.prefix(1_000))
    }

    @Published var defaultPlayer = "ask" {
        didSet {
            let valid = Self.validatedDefaultPlayer(defaultPlayer)
            if valid != defaultPlayer { defaultPlayer = valid }
            saveSetting(defaultPlayer, "defaultPlayer")
        }
    }
    @Published var playbackRate: Double = 1.0 {
        didSet {
            let snapped = Self.snappedPlaybackRate(playbackRate)
            if snapped != playbackRate { playbackRate = snapped }
            saveSetting(playbackRate, "playbackRate")
        }
    }
    /// Speed while a finger rests lightly on the remote
    /// touch surface during playback (default 2x, persisted
    /// across relaunch / power-off like playbackRate).
    @Published var touchBoostRate: Double = 2.0 {
        didSet {
            let snapped = Self.snappedTouchBoostRate(touchBoostRate)
            if snapped != touchBoostRate { touchBoostRate = snapped }
            saveSetting(touchBoostRate, "touchBoostRate")
        }
    }
    @Published var videoGravity = "aspect" {
        didSet {
            let valid = Self.validatedVideoGravity(videoGravity)
            if valid != videoGravity { videoGravity = valid }
            saveSetting(videoGravity, "videoGravity")
        }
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
        didSet {
            let clamped = Self.clampedSetting(
                subtitleFontSize, 24...72, fallback: 40)
            if clamped != subtitleFontSize {
                subtitleFontSize = clamped
            }
            saveSetting(subtitleFontSize, "subtitleFontSize")
        }
    }
    // Dual subtitle tracks: primary (Chinese) + secondary
    // (Japanese), each with its own switch / size / time offset.
    @Published var secondarySubtitleEnabled = false {
        didSet { saveSetting(secondarySubtitleEnabled, "secondarySubtitleEnabled") }
    }
    @Published var secondarySubtitleFontSize: Double = 32 {
        didSet {
            let clamped = Self.clampedSetting(
                secondarySubtitleFontSize, 20...64, fallback: 32)
            if clamped != secondarySubtitleFontSize {
                secondarySubtitleFontSize = clamped
            }
            saveSetting(secondarySubtitleFontSize,
                        "secondarySubtitleFontSize")
        }
    }
    @Published var subtitleOffset: Double = 0 {
        didSet {
            let clamped = Self.clampedSetting(
                subtitleOffset, -30...30, fallback: 0)
            if clamped != subtitleOffset { subtitleOffset = clamped }
            saveSetting(subtitleOffset, "subtitleOffset")
        }
    }
    @Published var secondarySubtitleOffset: Double = 0 {
        didSet {
            let clamped = Self.clampedSetting(
                secondarySubtitleOffset, -30...30, fallback: 0)
            if clamped != secondarySubtitleOffset {
                secondarySubtitleOffset = clamped
            }
            saveSetting(secondarySubtitleOffset,
                        "secondarySubtitleOffset")
        }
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
    @Published var themeColor: ThemeColor = .pink {
        didSet { saveSetting(themeColor.rawValue, "themeColor") }
    }
    @Published var language: AppLanguage = .zhHant {
        didSet { L.lang = language; saveSetting(language.rawValue, "language") }
    }
    @Published var enabledRules: Set<String> = Set(RuleStore.priority) {
        didSet {
            let sanitized = Self.sanitizedEnabledRules(enabledRules)
            if sanitized != enabledRules { enabledRules = sanitized }
            saveSetting(Array(enabledRules).sorted(), "enabledRules")
        }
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
            sourceKeywords[key] = String(
                keyword.trimmingCharacters(in: .whitespaces).prefix(200))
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
            playerSearchNames[key] = String(
                name.trimmingCharacters(in: .whitespaces).prefix(200))
        } else {
            playerSearchNames[key] = nil
        }
    }

    private let defaults = UserDefaults.standard
    private var loaded = false

    /// Per-item tolerant array decoding: each element is
    /// decoded on its own, so one malformed record in
    /// favourites/history loses only itself, never the
    /// whole list.
    private static func decodeArray<T: Decodable>(
        _ type: T.Type, from data: Data?, limit: Int) -> [T] {
        guard let data, data.count <= 16 * 1024 * 1024,
              let raw = (try? JSONSerialization.jsonObject(with: data))
                as? [Any] else { return [] }
        var out: [T] = []
        for element in raw.prefix(limit) {
            guard let wrapped = try? JSONSerialization.data(
                    withJSONObject: [element]),
                  let decoded = try? JSONDecoder().decode(
                    [T].self, from: wrapped),
                  let first = decoded.first else { continue }
            out.append(first)
        }
        return out
    }

    /// Per-entry tolerant dictionary decoding, same idea:
    /// one malformed value loses only its own entry.
    private static func decodeDict<V: Decodable>(
        _ type: V.Type, from data: Data?, limit: Int) -> [String: V] {
        guard let data, data.count <= 16 * 1024 * 1024,
              let raw = (try? JSONSerialization.jsonObject(with: data))
                as? [String: Any] else { return [:] }
        var out: [String: V] = [:]
        for (key, element) in raw {
            if out.count >= limit { break }
            guard let wrapped = try? JSONSerialization.data(
                    withJSONObject: [element]),
                  let decoded = try? JSONDecoder().decode(
                    [V].self, from: wrapped),
                  let first = decoded.first else { continue }
            out[key] = first
        }
        return out
    }

    init() {
        // Tombstones first: persisted favourites are filtered
        // against them below, so a favourite resurrected by
        // an older build disappears again on launch.
        tombstoneCache = Self.storedTombstoneIds()

        var seenFav = Set<Int>()
        favourites = Self.decodeArray(
            BangumiItem.self, from: defaults.data(forKey: "favourites"),
            limit: 5_000).filter {
                $0.id != 0 && !tombstoneCache.contains($0.id)
                    && seenFav.insert($0.id).inserted
            }
        var seenHistory = Set<String>()
        history = Self.decodeArray(
            HistoryEntry.self, from: defaults.data(forKey: "history"),
            limit: 1_000).compactMap { entry in
                var entry = entry
                guard entry.item.id != 0,
                      seenHistory.insert(
                        "\(entry.item.id)|\(entry.episodeName)").inserted
                else { return nil }
                if let pos = entry.position,
                   !pos.isFinite || pos < 0 {
                    entry.position = nil
                }
                return entry
            }
        if history.count > 100 {
            history = Array(history.prefix(100))
        }
        if let data = defaults.data(forKey: "danmakuSettings"),
           let v = try? JSONDecoder().decode(DanmakuSettings.self, from: data) {
            danmakuSettings = v
        } else if defaults.object(forKey: "danmakuOn") != nil {
            danmakuSettings.enabled = defaults.bool(forKey: "danmakuOn")
        }
        danmakuSettings.clamp()
        progress = Self.decodeDict(
            Double.self, from: defaults.data(forKey: "progress"),
            limit: 20_000).filter {
                Self.keySubjectId($0.key) != nil
                    && $0.value.isFinite
                    && $0.value > 0 && $0.value <= 86_400
            }
        progressDurations = Self.decodeDict(
            Double.self, from: defaults.data(forKey: "progressDurations"),
            limit: 20_000).filter {
                Self.keySubjectId($0.key) != nil
                    && $0.value.isFinite
                    && $0.value > 0 && $0.value <= 86_400
            }
        if let v = defaults.string(forKey: "defaultPlayer") {
            defaultPlayer = Self.validatedDefaultPlayer(v)
        }
        if defaults.object(forKey: "playbackRate") != nil {
            playbackRate = Self.snappedPlaybackRate(
                defaults.double(forKey: "playbackRate"))
        }
        if defaults.object(forKey: "touchBoostRate") != nil {
            touchBoostRate = Self.snappedTouchBoostRate(
                defaults.double(forKey: "touchBoostRate"))
        }
        if let v = defaults.string(forKey: "videoGravity") {
            videoGravity = Self.validatedVideoGravity(v)
        }
        if defaults.object(forKey: "skipEnabled") != nil {
            skipEnabled = defaults.bool(forKey: "skipEnabled")
        }
        if defaults.object(forKey: "subtitleEnabled") != nil {
            subtitleEnabled = defaults.bool(forKey: "subtitleEnabled")
        }
        if defaults.object(forKey: "subtitleFontSize") != nil {
            subtitleFontSize = Self.clampedSetting(
                defaults.double(forKey: "subtitleFontSize"),
                24...72, fallback: 40)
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
            secondarySubtitleFontSize = Self.clampedSetting(
                defaults.double(forKey: "secondarySubtitleFontSize"),
                20...64, fallback: 32)
        }
        subtitleOffset = Self.clampedSetting(
            defaults.double(forKey: "subtitleOffset"),
            -30...30, fallback: 0)
        secondarySubtitleOffset = Self.clampedSetting(
            defaults.double(forKey: "secondarySubtitleOffset"),
            -30...30, fallback: 0)
        if let v = defaults.string(forKey: "subtitleConversion"), !v.isEmpty {
            subtitleConversion = DanmakuTextConversion(rawValue: v)
        }
        aiSubtitleEnabled = defaults.bool(forKey: "aiSubtitleEnabled")
        if let v = defaults.string(forKey: "themeColor"),
           let t = ThemeColor(rawValue: v) { themeColor = t }
        if let v = defaults.string(forKey: "language"),
           let lang = AppLanguage(rawValue: v) { language = lang }
        L.lang = language
        if let raw = defaults.array(forKey: "enabledRules") {
            // Per-element: non-string entries are dropped,
            // the rest survive. An explicitly empty list
            // (all rules off) stays empty.
            enabledRules = Self.sanitizedEnabledRules(
                Set(raw.compactMap { $0 as? String }))
        }
        watchedEpisodes = Self.decodeDict(
            [Int].self, from: defaults.data(forKey: "watchedEpisodes"),
            limit: 5_000).reduce(into: [String: [Int]]()) { out, pair in
                guard let id = Int(pair.key), id > 0 else { return }
                let valid = Array(Set(pair.value.filter {
                    (1...10_000).contains($0)
                }).sorted().prefix(10_000))
                if !valid.isEmpty { out[pair.key] = valid }
            }
        let now = Date().timeIntervalSince1970
        localRecordUpdated = Self.decodeDict(
            Double.self, from: defaults.data(forKey: "localRecordUpdated"),
            limit: 5_000).reduce(into: [String: Double]()) { out, pair in
                guard let id = Int(pair.key), id > 0,
                      pair.value.isFinite, pair.value > 0 else { return }
                // A future timestamp would win every Bangumi
                // conflict forever; clamp it to now.
                out[pair.key] = min(pair.value, now)
            }
        episodeNewestFirst = Self.decodeDict(
            Bool.self, from: defaults.data(forKey: "episodeNewestFirst"),
            limit: 5_000).filter { (Int($0.key) ?? 0) > 0 }
        func sanitizedNames(_ key: String) -> [String: String] {
            Self.decodeDict(
                String.self, from: defaults.data(forKey: key),
                limit: 5_000).reduce(into: [String: String]()) {
                    out, pair in
                    let value = pair.value
                        .trimmingCharacters(in: .whitespaces)
                    guard pair.key.contains("|"), !value.isEmpty
                    else { return }
                    out[pair.key] = String(value.prefix(200))
                }
        }
        sourceKeywords = sanitizedNames("sourceKeywords")
        playerSearchNames = sanitizedNames("playerSearchNames")
        loaded = true
        // Persist the clamped/validated scalar settings so
        // the stored values themselves are back in range.
        save(danmakuSettings, "danmakuSettings")
        saveSetting(defaultPlayer, "defaultPlayer")
        saveSetting(playbackRate, "playbackRate")
        saveSetting(touchBoostRate, "touchBoostRate")
        saveSetting(videoGravity, "videoGravity")
        saveSetting(subtitleFontSize, "subtitleFontSize")
        saveSetting(secondarySubtitleFontSize,
                    "secondarySubtitleFontSize")
        saveSetting(subtitleOffset, "subtitleOffset")
        saveSetting(secondarySubtitleOffset, "secondarySubtitleOffset")
        saveSetting(Array(enabledRules).sorted(), "enabledRules")
        persistTombstones()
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
        if isFavourite(item) {
            // Tombstone first: Bangumi auto-import and backup
            // import must not resurrect a removed favourite.
            addTombstones([item.id])
            favourites.removeAll { $0.id == item.id }
        } else {
            // Explicit re-favourite clears the tombstone.
            clearTombstone(item.id)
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
        guard bgmId > 0, seconds.isFinite, duration.isFinite else { return }
        // Actually playing the show again is explicit local
        // engagement, like recordHistory below.
        clearTombstone(bgmId)
        // Called every 5 seconds during playback. Persisting
        // (JSON encode + defaults write) and republishing on
        // every call stalled the main thread and made danmaku
        // visibly stutter; write at most every 30 seconds,
        // always on completion.
        // Completion needs a plausible episode length and a
        // position genuinely at the end; a bogus short
        // duration from an unloaded/proxy item must never
        // mark an episode watched minutes in.
        let completing = duration >= 180
            && seconds >= duration - 10
            && seconds >= duration * 0.85
        let persist = completing
            || Date().timeIntervalSince(lastProgressPersist) >= 30
        if persist { lastProgressPersist = Date() }
        suspendSave = !persist
        defer { suspendSave = false }
        let key = Self.progressKey(bgmId: bgmId, episodeName: episodeName)
        if duration > 0 {
            progressDurations[key] = max(
                progressDurations[key] ?? 0, duration)
        }
        if duration >= 180 && seconds > duration - 30
            && seconds >= duration * 0.85 {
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
        if completing {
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
        if item.id > 0 { clearTombstone(item.id) }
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
        guard days.isEmpty, !calendarInFlight else { return }
        calendarInFlight = true
        loading = true
        defer {
            calendarInFlight = false
            loading = false
        }
        guard let raw = await Net.json("https://api.bgm.tv/calendar",
                                       headers: ["User-Agent": "Suzuhana/1.0"]) as? [[String: Any]]
        else { calendarFailed = true; return }
        var parsed: [CalendarDay] = []
        for day in raw {
            let weekday = day["weekday"] as? [String: Any]
            let wid = (weekday?["id"] as? NSNumber)?.intValue ?? 0
            guard (1...7).contains(wid) else { continue }
            let label = weekday?["cn"] as? String ?? "星期\(wid)"
            let list = (day["items"] as? [[String: Any]] ?? [])
                .compactMap { decodeItem($0) }
            parsed.append(CalendarDay(id: wid, label: label, items: list))
        }
        var seenDays = Set<Int>()
        days = parsed
            .filter { seenDays.insert($0.id).inserted }
            .sorted { $0.id < $1.id }
        calendarFailed = days.isEmpty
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
        guard !recentInFlight else { return }
        recentShown += 30
        guard recentShown > recentItems.count, recentHasMore else { return }
        recentInFlight = true
        defer { recentInFlight = false }
        let from = Self.dateString(daysAgo: 120)
        // nil = failed: offset and hasMore stay put, so the
        // Load more button remains as a retry.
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
        // Fetch whichever list is still missing, so a retry
        // after a partial failure (this season loaded, last
        // season failed, or vice versa) only redoes the
        // failed half instead of being blocked entirely.
        guard seasonItems.isEmpty || prevSeasonItems.isEmpty,
              !seasonInFlight else { return }
        seasonInFlight = true
        seasonLoading = true
        defer {
            seasonInFlight = false
            seasonLoading = false
        }
        let cur = Self.seasonRange(offset: 0)
        let prev = Self.seasonRange(offset: -1)
        if seasonItems.isEmpty {
            if let page = await Self.bangumiBrowseResult(
                keyword: "", from: cur.0, to: cur.1,
                tags: ["日本"], limit: 18, offset: 0) {
                seasonItems = page
                seasonOffset = page.count
                seasonHasMore = page.count >= 18
                seasonFailed = false
            } else {
                seasonFailed = true
            }
        }
        if prevSeasonItems.isEmpty {
            if let page = await Self.bangumiBrowseResult(
                keyword: "", from: prev.0, to: prev.1,
                tags: ["日本"], limit: 18, offset: 0) {
                let currentIds = Set(seasonItems.map(\.id))
                prevSeasonItems = page.filter {
                    !currentIds.contains($0.id)
                }
                prevSeasonOffset = 18
                prevSeasonHasMore = prevSeasonItems.count >= 17
                prevSeasonFailed = false
            } else {
                prevSeasonFailed = true
            }
        }
    }
    func loadMoreSeason(previous: Bool) async {
        if previous {
            guard prevSeasonHasMore, !prevSeasonMoreInFlight
            else { return }
            prevSeasonMoreInFlight = true
        } else {
            guard seasonHasMore, !seasonMoreInFlight else { return }
            seasonMoreInFlight = true
        }
        defer {
            if previous { prevSeasonMoreInFlight = false }
            else { seasonMoreInFlight = false }
        }
        let range = Self.seasonRange(offset: previous ? -1 : 0)
        let offset = previous ? prevSeasonOffset : seasonOffset
        // nil = failed: offset/hasMore unchanged, button
        // stays as a retry.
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

    /// Clear every piece of search state, not just the
    /// results: a leftover hasMore kept the Load more
    /// button alive over an empty grid, and a leftover
    /// lastFilter made it fetch the cleared filter again.
    /// Bumping the generation also invalidates any search
    /// still in flight.
    func clearSearch() {
        searchGeneration += 1
        results = []
        message = ""
        searchHasMore = false
        searchShown = 18
        searchOffset = 0
        lastFilter = nil
        searchLoading = false
    }

    func filterSearch(keyword: String, year: Int?, country: String?,
                      category: String?) async {
        searchGeneration += 1
        let generation = searchGeneration
        searchLoading = true
        defer {
            if generation == searchGeneration {
                searchLoading = false
            }
        }
        var tags: [String] = []
        if let country { tags.append(country) }
        if let category { tags.append(category) }
        lastFilter = (keyword, year, country, category)
        searchShown = 18
        searchOffset = 18
        searchHasMore = false
        let found = await Self.bangumiBrowse(
            keyword: TitleVariants.simplified(keyword),
            from: year.map { "\($0)-01-01" },
            to: year.map { "\($0 + 1)-01-01" },
            tags: tags, limit: 18, offset: 0)
        guard !Task.isCancelled,
              generation == searchGeneration else { return }
        results = found
        searchHasMore = results.count >= 18
        message = results.isEmpty ? L.t("noResult") : ""
    }

    /// Search Load more: reveal/fetch 30 more each time; the
    /// button sits after the last row and disappears when
    /// there is nothing more.
    func loadMoreSearch() async {
        guard searchHasMore, !searchMoreInFlight else { return }
        searchMoreInFlight = true
        defer { searchMoreInFlight = false }
        let generation = searchGeneration
        searchShown += 30
        if let filter = lastFilter {
            var tags: [String] = []
            if let country = filter.country { tags.append(country) }
            if let category = filter.category { tags.append(category) }
            guard let page = await Self.bangumiBrowseResult(
                keyword: TitleVariants.simplified(filter.keyword),
                from: filter.year.map { "\($0)-01-01" },
                to: filter.year.map { "\($0 + 1)-01-01" },
                tags: tags, limit: 30, offset: searchOffset) else {
                // Failed: hasMore/offset unchanged, button
                // remains as a retry.
                return
            }
            // Cleared or re-searched while fetching: the
            // page belongs to the old search, discard it.
            guard generation == searchGeneration else { return }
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
        guard !kw.isEmpty else { clearSearch(); return }
        searchGeneration += 1
        let generation = searchGeneration
        searchLoading = true
        searchHasMore = false
        defer {
            if generation == searchGeneration {
                searchLoading = false
            }
        }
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
        guard !Task.isCancelled,
              generation == searchGeneration else { return }
        lastFilter = nil
        searchShown = 18
        searchOffset = 0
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
    /// Label that says when the player is not installed, so
    /// a saved default whose app was removed still shows as
    /// the current selection instead of a blank picker.
    var selectionLabel: String {
        installed ? name
            : "\(name)（\(appText("未安裝", "未安装", "not installed", "未インストール"))）"
    }
    /// Installed players, plus the saved default even when
    /// it is no longer installed: a Picker/dialog selection
    /// value must always exist among its options.
    static func selectable(defaultId: String) -> [ExternalPlayer] {
        all.filter { $0.installed || $0.id == defaultId }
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
        ZStack {
            Color.black.ignoresSafeArea()
            content
        }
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
    /// Which URL the shown image belongs to. A cover for a
    /// different URL is a different show's cover: it is
    /// cleared immediately, and a failed load never leaves
    /// the previous show's artwork on screen.
    @State private var loadedURL: URL?

    private static let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 200
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    var body: some View {
        Group {
            if let image, loadedURL == url {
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
        guard let url else {
            image = nil
            loadedURL = nil
            return
        }
        if let hit = Self.cache.object(forKey: url as NSURL) {
            image = hit
            loadedURL = url
            return
        }
        // Different cover than the one shown: clear the old
        // image now instead of keeping it during the load
        // (and forever if the load then fails).
        if loadedURL != url {
            image = nil
            loadedURL = nil
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = await Net.fetch(request),
              (200..<300).contains(response.statusCode),
              let loaded = UIImage(data: data) else {
            if !Task.isCancelled, loadedURL != url {
                image = nil
                loadedURL = nil
            }
            return
        }
        Self.cache.setObject(loaded, forKey: url as NSURL,
                             cost: data.count)
        if !Task.isCancelled {
            image = loaded
            loadedURL = url
        }
    }
}

/// Empty state with a real way back. A button that does
/// nothing looks focusable but strands the user; this one
/// actually pops the page.
struct EmptyStateView: View {
    let message: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(message).foregroundColor(.secondary)
            Button(L.t("back")) { dismiss() }
                .buttonStyle(.card)
        }
    }
}

/// One selected style everywhere (search filters, timeline
/// days): green with a checkmark when selected, grey when
/// not. Focus stays the system white highlight, so the two
/// states no longer look alike.
struct SelectedChip: View {
    let label: String
    let selected: Bool
    /// Fixed label width for rows that must stay uniform
    /// (timeline weekdays): every chip is the same size
    /// whether selected or not.
    var fixedWidth: CGFloat? = nil
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                // The checkmark space is always reserved
                // (invisible when unselected) and the label
                // weight never changes, so selecting a chip
                // cannot widen it. Without this the timeline
                // row overflowed and SwiftUI compressed the
                // first weekday chips until 星期一／二 wrapped
                // onto two lines.
                Image(systemName: "checkmark")
                    .font(.subheadline.bold())
                    .opacity(selected ? 1 : 0)
                Text(label)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(width: fixedWidth)
        }
        .buttonStyle(.bordered)
        .tint(selected ? Color.theme : .gray)
    }
}

struct MarqueeText: View {
    let text: String
    var fontSize: CGFloat = 25
    var weight: Font.Weight = .semibold
    var height: CGFloat = 40
    var body: some View {
        // Identity includes the text and metrics: when a
        // reused cell gets a different title (language
        // switch, re-sort, grid reuse) the inner view is
        // recreated and scrolling restarts from zero
        // instead of carrying the old title's offset and
        // overflow into the new one.
        MarqueeInner(text: text, fontSize: fontSize,
                     weight: weight, height: height)
            .id("\(text)\u{1}\(fontSize)\u{1}\(height)\u{1}\(weight)")
    }
}

private struct MarqueeInner: View {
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
                .onAppear { restart(width: geo.size.width) }
                .onChange(of: geo.size.width) { newWidth in
                    restart(width: newWidth)
                }
        }
        .frame(height: height)
        .clipped()
    }

    private func restart(width: CGFloat) {
        // Reset without animation first, then start the
        // scroll for the current text/width.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { offset = 0 }
        let uiWeight: UIFont.Weight = weight == .bold ? .bold
            : weight == .semibold ? .semibold : .regular
        let textWidth = (text as NSString).size(
            withAttributes: [.font: UIFont.systemFont(
                ofSize: fontSize, weight: uiWeight)]).width
        let overflow = textWidth - width
        guard overflow > 0, width > 0 else { return }
        withAnimation(.linear(duration: Double(overflow) / 30)
            .delay(1).repeatForever(autoreverses: true)) {
            offset = -overflow
        }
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
                        .tint(.theme)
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
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 28), count: 6), spacing: 32) {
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

/// Global cap on concurrent source-rule searches, shared by
/// every detail page and single-rule re-search: enabling all
/// 89 rules (or opening several shows) must not fire 89
/// simultaneous searches at the network. FIFO by ticket so
/// priority rules, queued first, run first. Polling instead
/// of continuations keeps cancellation/deadline handling
/// simple and deadlock-free.
actor SourceSearchGate {
    static let shared = SourceSearchGate()
    private let limit = 6
    private var active = 0
    private var queue: [UUID] = []

    func enqueue(_ ticket: UUID) {
        if !queue.contains(ticket) { queue.append(ticket) }
    }
    func tryAcquire(_ ticket: UUID) -> Bool {
        if !queue.contains(ticket) { queue.append(ticket) }
        guard let index = queue.firstIndex(of: ticket),
              index < max(0, limit - active) else { return false }
        queue.remove(at: index)
        active += 1
        return true
    }
    func abandon(_ ticket: UUID) {
        queue.removeAll { $0 == ticket }
    }
    func release() {
        active = max(0, active - 1)
    }
}

/// Result box for one rule search running unstructured: the
/// UI waits only until the overall deadline (or
/// cancellation), while the underlying search — which
/// RuleEngine cannot cancel mid-request — keeps holding its
/// gate slot until it really finishes, so the global
/// concurrency cap is never exceeded in reality.
private final class SourceSearchBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: [SourceResult]?
    func set(_ value: [SourceResult]) {
        lock.lock()
        if result == nil { result = value }
        lock.unlock()
    }
    func value() -> [SourceResult]? {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}


/// Full synopsis sheet. The synopsis is split into
/// focusable paragraphs: on tvOS a ScrollView only scrolls
/// when focus moves, so one long Text with a single Close
/// button below the fold could not be scrolled with the
/// remote at all. Moving down paragraph by paragraph
/// scrolls the page; Close sits after the last paragraph
/// (and Menu exits from anywhere).
struct FullSummaryView: View {
    let item: BangumiItem
    let note: String
    let onClose: () -> Void
    @FocusState private var focusedParagraph: Int?

    /// Paragraphs as written, with very long ones split at
    /// sentence ends so each focus step moves a readable
    /// amount instead of a whole screen at once.
    var paragraphs: [String] {
        let raw = item.localizedSummary ?? ""
        var out: [String] = []
        for block in raw.components(separatedBy: "\n") {
            let text = block.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { continue }
            if text.count <= 320 { out.append(text); continue }
            var chunk = ""
            for ch in text {
                chunk.append(ch)
                if chunk.count >= 280
                    && "。！？.!?".contains(ch) {
                    out.append(chunk)
                    chunk = ""
                }
            }
            if !chunk.isEmpty { out.append(chunk) }
        }
        return out.isEmpty ? [raw] : out
    }

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 40) {
                CachedCoverImage(url: item.cover, title: item.title)
                    .frame(width: 280, height: 373)
                    .clipped()
                    .cornerRadius(16)
                VStack(alignment: .leading, spacing: 20) {
                    Text(item.title).font(.largeTitle.bold())
                    Text("\(L.t("fullSummary")) · \(note)")
                        .font(.title3.bold())
                        .foregroundColor(.secondary)
                    ForEach(Array(paragraphs.enumerated()),
                            id: \.offset) { index, paragraph in
                        Text(paragraph)
                            .font(.body)
                            .frame(maxWidth: .infinity,
                                   alignment: .leading)
                            .padding(16)
                            .background(
                                RoundedRectangle(cornerRadius: 16)
                                    .fill(Color.white.opacity(
                                        focusedParagraph == index
                                            ? 0.14 : 0)))
                            .focusable()
                            .focused($focusedParagraph,
                                     equals: index)
                    }
                    Button(L.t("close")) { onClose() }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusSection()
            }
            .padding(48)
            .frame(maxWidth: 1500)
            .background(Color.white.opacity(0.08))
            .cornerRadius(24)
            .padding(48)
            .frame(maxWidth: .infinity)
        }
        .opaquePage()
        .onAppear {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 150_000_000)
                if focusedParagraph == nil {
                    focusedParagraph = 0
                }
            }
        }
        .onExitCommand { onClose() }
    }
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
    @State private var logoDebug = ""
    /// Source-search generation + task: a newer search
    /// (manual keyword, single-rule re-search) cancels and
    /// supersedes the previous one, whose late results,
    /// finished-rule marks and loading flag are discarded.
    @State private var sourceGeneration = 0
    @State private var sourceTask: Task<Void, Never>?
    @FocusState private var startWatchFocused: Bool
    @State private var didSetInitialFocus = false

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
                        .task(id: "\(shown.id)-\(L.lang.rawValue)-\(shown.titleRomaji ?? "")-\(shown.titleJa ?? "")") {
                            // Retry: one transient failure must
                            // not leave the page logoless.
                            for attempt in 0..<3 {
                                if attempt > 0 {
                                    try? await Task.sleep(
                                        nanoseconds: 3_000_000_000)
                                }
                                if Task.isCancelled { return }
                                logoURL = await AnimeLogo.fetch(
                                    bgmId: shown.id,
                                    titles: [shown.name, shown.titleJa,
                                             shown.titleRomaji, shown.titleEn]
                                        .compactMap { $0 } + aliasTitles)
                                logoDebug = AnimeLogo.debugLog
                                if logoURL != nil { return }
                            }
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
                            .focused($startWatchFocused)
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
                        startLoadSources(keyword: manualKeyword)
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
            if !Task.isCancelled {
                startLoadSources(keyword: nil)
            }
        }
        .onAppear {
            // Initial focus is 開始觀看, once only: returning
            // from the source/episode pages must restore the
            // previous focus, not jump back here.
            guard !didSetInitialFocus else { return }
            didSetInitialFocus = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 150_000_000)
                startWatchFocused = true
            }
        }
        .sheet(isPresented: $showFullSummary) {
            FullSummaryView(item: shown, note: summaryNote) {
                showFullSummary = false
            }
        }
        .sheet(item: Binding(
            get: { editingRule.map { EditingRule(name: $0) } },
            set: { editingRule = $0?.name })) { editing in
            SourceKeywordEditView(
                item: shown, rule: editing.name, aliases: aliasTitles,
                current: store.sourceKeyword(bgmId: item.id, rule: editing.name) ?? ""
            ) { keyword in
                editingRule = nil
                startResearchRule(editing.name, keyword: keyword)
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
                    EmptyStateView(message: L.t("noSource"))
                        .padding(48)
                        .frame(maxWidth: .infinity,
                               maxHeight: .infinity,
                               alignment: .topLeading)
                        .opaquePage()
                }
            }
        }
    }

    func loadDetail() async {
        guard item.id > 0, let obj = await Net.json("https://api.bgm.tv/v0/subjects/\(item.id)",
                                       headers: ["User-Agent": "Suzuhana/1.0"]) as? [String: Any]
        else { return }
        var merged = item
        // Bangumi's original name (often kana) is the
        // wording Kitsu matching and logo lookup need;
        // stale records may carry only the Chinese title.
        if let n = obj["name"] as? String, !n.isEmpty {
            merged.name = n
            if merged.titleJa == nil { merged.titleJa = n }
        }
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
        if let date = obj["date"] as? String, !date.isEmpty {
            merged.airDate = date
        }
        // Fill en/romaji/ja titles + English synopsis from
        // Kitsu, but only from a verified match: the first
        // Kitsu result for a Japanese title is often a
        // different season or a similarly named show, and
        // borrowing its titles/synopsis would mislabel this
        // page and poison source-search keywords.
        if merged.titleEn == nil || merged.titleRomaji == nil
            || merged.titleJa == nil || merged.summaryEn == nil {
            let candidates = await AppStore.kitsuSearch(merged.name)
            if let found = candidates.first(where: {
                Self.kitsuMatches($0, merged)
            }) {
                if merged.titleEn == nil {
                    merged.titleEn = found.titleEn
                }
                if merged.titleRomaji == nil {
                    merged.titleRomaji = found.titleRomaji
                }
                if merged.titleJa == nil {
                    merged.titleJa = found.titleJa
                }
                if merged.titleZhTw == nil {
                    merged.titleZhTw = found.titleZhTw
                }
                if merged.summaryEn == nil {
                    merged.summaryEn = found.summaryEn
                }
                for alt in found.altTitles
                where !merged.altTitles.contains(alt)
                    && merged.altTitles.count < 50 {
                    merged.altTitles.append(alt)
                }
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

    /// Exact-title verification for a Kitsu candidate:
    /// some known wording of this show must match some
    /// known wording of the candidate exactly (ignoring
    /// case, punctuation, spacing and 繁/簡), and the air
    /// years must agree within a year when both are known.
    static func kitsuMatches(_ candidate: BangumiItem,
                             _ item: BangumiItem) -> Bool {
        func normalized(_ value: String) -> String {
            TitleVariants.simplified(value).lowercased()
                .filter { $0.isLetter || $0.isNumber }
        }
        func titles(of value: BangumiItem) -> Set<String> {
            var out = Set<String>()
            for title in [value.name, value.nameCn, value.title,
                          value.titleJa, value.titleRomaji,
                          value.titleEn, value.titleZhTw]
                .compactMap({ $0 }) + value.altTitles {
                let key = normalized(title)
                if key.count >= 2 { out.insert(key) }
            }
            return out
        }
        guard !titles(of: candidate)
            .isDisjoint(with: titles(of: item)) else { return false }
        func year(_ date: String?) -> Int? {
            guard let date, date.count >= 4 else { return nil }
            return Int(date.prefix(4))
        }
        if let itemYear = year(item.airDate),
           let candidateYear = year(candidate.airDate),
           abs(itemYear - candidateYear) > 1 {
            return false
        }
        return true
    }

    /// Start a full source search, cancelling and
    /// superseding any search already running.
    func startLoadSources(keyword: String?) {
        sourceTask?.cancel()
        sourceGeneration += 1
        let generation = sourceGeneration
        sourceTask = Task {
            await loadSources(keyword: keyword,
                              generation: generation)
        }
    }

    /// Save (or clear) one source's custom keyword and
    /// re-search just that source, superseding any search
    /// already running. The keyword is saved synchronously
    /// in call order; only the search is generation-guarded.
    func startResearchRule(_ ruleName: String, keyword: String?) {
        store.setSourceKeyword(keyword, bgmId: item.id, rule: ruleName)
        sourceTask?.cancel()
        sourceGeneration += 1
        let generation = sourceGeneration
        sourceTask = Task {
            await researchRule(ruleName, keyword: keyword,
                               generation: generation)
        }
    }

    /// Search one rule under the global concurrency cap and
    /// the overall deadline. `finished` is false when the
    /// deadline or cancellation cut the wait short, so the
    /// caller does not mark the rule unavailable or cache a
    /// partial result as if the search had completed.
    static func searchRuleLimited(rule: SourceRule, variants: [String],
                           ticket: UUID, deadline: Date)
        async -> (results: [SourceResult], finished: Bool) {
        var acquired = false
        while !Task.isCancelled && Date() < deadline {
            if await SourceSearchGate.shared.tryAcquire(ticket) {
                acquired = true
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard acquired else {
            await SourceSearchGate.shared.abandon(ticket)
            return ([], false)
        }
        let box = SourceSearchBox()
        Task {
            var found: [SourceResult] = []
            for variant in variants {
                if Date() >= deadline { break }
                found = await RuleEngine.search(
                    rule: rule, keyword: variant)
                if !found.isEmpty { break }
            }
            await SourceSearchGate.shared.release()
            box.set(found)
        }
        while !Task.isCancelled && Date() < deadline {
            if let value = box.value() { return (value, true) }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if let value = box.value() { return (value, true) }
        return ([], false)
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

    func loadSources(keyword: String?, generation: Int) async {
        guard generation == sourceGeneration else { return }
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
        // Overall deadline for the whole search, however many
        // rules are enabled; results stream in as each rule
        // finishes, priority rules first. A rule with a saved
        // custom keyword for this anime is searched with that
        // wording only.
        let deadline = Date().addingTimeInterval(60)
        var tickets: [String: UUID] = [:]
        for rule in rules {
            let ticket = UUID()
            tickets[rule.name] = ticket
            await SourceSearchGate.shared.enqueue(ticket)
        }
        // Superseded while queueing: abandon every ticket,
        // or they would block the FIFO gate for all later
        // searches.
        guard !Task.isCancelled,
              generation == sourceGeneration else {
            for ticket in tickets.values {
                await SourceSearchGate.shared.abandon(ticket)
            }
            return
        }
        var seen = Set<String>()
        var allFinished = true
        await withTaskGroup(
            of: (String, [SourceResult], Bool).self) { group in
            for rule in rules {
                let custom = store.sourceKeyword(bgmId: item.id, rule: rule.name)
                let ruleVariants = custom.map { kw in
                    [TitleVariants.simplified(kw), kw]
                        .reduce(into: [String]()) { acc, v in
                            if !acc.contains(v) { acc.append(v) }
                        }
                } ?? variants
                let ticket = tickets[rule.name] ?? UUID()
                group.addTask {
                    let outcome = await Self.searchRuleLimited(
                        rule: rule, variants: ruleVariants,
                        ticket: ticket, deadline: deadline)
                    return (rule.name, outcome.results,
                            outcome.finished)
                }
            }
            for await (ruleName, results, finished) in group {
                // Superseded search: discard everything,
                // including its loading/status/cache writes.
                guard generation == sourceGeneration else { continue }
                if finished {
                    finishedRules.insert(ruleName)
                } else {
                    allFinished = false
                }
                let fresh = results.filter { seen.insert($0.id).inserted }
                if !fresh.isEmpty {
                    sources = (sources + fresh)
                        .sorted { (order[$0.rule] ?? 999) < (order[$1.rule] ?? 999) }
                }
            }
        }
        guard generation == sourceGeneration else { return }
        loadingSources = false
        // Only a complete search is cached; a deadline-cut
        // partial result must not suppress the remaining
        // rules for the cache lifetime.
        if allFinished && !sources.isEmpty {
            SourceCache.shared.set(cacheKey, sources)
        }
        status = sources.isEmpty ? L.t("noSource") : ""
    }

    /// Re-search just one source with its (already saved)
    /// custom keyword, under the same concurrency cap,
    /// deadline and generation guard as a full search.
    func researchRule(_ ruleName: String, keyword: String?,
                      generation: Int) async {
        guard generation == sourceGeneration,
              let rule = RuleStore.shared.all.first(
                where: { $0.name == ruleName })
        else { return }
        sources.removeAll { $0.rule == ruleName }
        finishedRules.remove(ruleName)
        loadingSources = true
        let variants: [String]
        if let keyword, !keyword.isEmpty {
            variants = [TitleVariants.simplified(keyword), keyword]
                .reduce(into: [String]()) { acc, v in
                    if !acc.contains(v) { acc.append(v) }
                }
        } else {
            variants = Array(TitleVariants.make(title: item.title, name: item.name).prefix(4))
        }
        let ticket = UUID()
        await SourceSearchGate.shared.enqueue(ticket)
        let outcome = await Self.searchRuleLimited(
            rule: rule, variants: variants, ticket: ticket,
            deadline: Date().addingTimeInterval(60))
        guard generation == sourceGeneration else { return }
        loadingSources = false
        let order = Dictionary(RuleStore.shared.all.enumerated()
            .map { ($0.element.name, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        let known = Set(sources.map(\.id))
        sources = (sources + outcome.results.filter {
            !known.contains($0.id)
        }).sorted { (order[$0.rule] ?? 999) < (order[$1.rule] ?? 999) }
        if outcome.finished {
            finishedRules.insert(ruleName)
            SourceCache.shared.set(
                sourcesCacheKey(keyword: nil), sources)
        }
        status = sources.isEmpty ? L.t("noSource") : ""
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
                    EmptyStateView(message: L.t("noSource"))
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
                if roads.isEmpty {
                    EmptyStateView(message: L.t("noSource"))
                }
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
                                        .font(.subheadline).foregroundColor(.theme)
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
        .onChange(of: playing?.id) { id in
            // Player dismissed: put focus back on an episode
            // row. If focus restoration lands on the tab bar
            // instead, the next Menu press used to suspend
            // the app from the episode list.
            if id == nil {
                let restore = focusedEpisode
                    ?? sortedEpisodes.first?.id
                focusedEpisode = nil
                Task { @MainActor in
                    try? await Task.sleep(
                        nanoseconds: 250_000_000)
                    focusedEpisode = restore
                }
            }
        }
        .confirmationDialog(L.t("choosePlayer"), isPresented: Binding(
            get: { picker != nil },
            set: { if !$0 { picker = nil } })) {
            Button(L.t("internalDanmaku")) {
                if let picker { startInternal(picker) }
            }
            ForEach(ExternalPlayer.selectable(
                defaultId: store.defaultPlayer)) { player in
                Button(player.selectionLabel) {
                    guard let picker,
                          let u = player.url(picker.stream) else {
                        status = appText(
                            "未能開啟外部播放器，請選擇其他播放方式。",
                            "未能打开外部播放器，请选择其他播放方式。",
                            "The external player could not be opened. Choose another player.",
                            "外部プレーヤーを開けませんでした。別の再生方法を選んでください。")
                        return
                    }
                    Task { @MainActor in
                        let opened = await UIApplication.shared.open(u)
                        if !opened {
                            status = appText(
                                "未能開啟外部播放器，請選擇其他播放方式。",
                                "未能打开外部播放器，请选择其他播放方式。",
                                "The external player could not be opened. Choose another player.",
                                "外部プレーヤーを開けませんでした。別の再生方法を選んでください。")
                        }
                    }
                }
                .disabled(!player.installed)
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
                    ProgressView(value: fraction).tint(.theme)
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
        // Clamp: Int(hugeFinite) traps.
        let total = Int(min(max(seconds.isFinite ? seconds : 0, 0),
                            359_999))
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
                // A failed open falls back to the picker
                // instead of silently doing nothing.
                let opened = await UIApplication.shared.open(u)
                if !opened { picker = choice }
            } else {
                picker = choice
            }
        }
    }

    func startInternal(_ choice: (episode: Episode, rule: String, stream: String, referer: String)) {
        guard let url = URL(string: choice.stream) else {
            status = L.t("resolveFail")
            return
        }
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


// MARK: - Exit (Menu) routing
//
// Root cause of "back drops to the tvOS home screen from
// anywhere": onExitCommand is delivered through the focus
// chain. When a page has no focusable element (or focus
// restoration after the player lands nowhere), focus sits
// on the top tab bar, which is OUTSIDE every tab's
// NavigationStack, so no page handler ever sees Menu and
// the system suspends the app. It was never a crash.
//
// Defence in depth:
// 1. Every page keeps a focusable element (audited; empty
//    states have a real back button).
// 2. Each tab root registers its navigation path here and
//    ContentView puts an onExitCommand on the TabView
//    itself, so Menu pressed while focus is on the tab bar
//    still pops one level instead of exiting.
// 3. Only the home (Recommend) root may exit the app;
//    Menu at any other tab root returns to the home tab.
final class ExitRouter {
    static let shared = ExitRouter()
    var paths: [Int: Binding<NavigationPath>] = [:]
    /// Set by ContentView: switch to the home tab.
    var goHome: () -> Void = {}
    private init() {}

    /// Returns true when the exit was handled here.
    func handle(tab: Int, uploadsActive: Bool,
                showWarning: () -> Void) -> Bool {
        if var path = paths[tab], !path.wrappedValue.isEmpty {
            path.wrappedValue.removeLast()
            return true
        }
        if tab != 0 {
            goHome()
            return true
        }
        if uploadsActive {
            showWarning()
        } else {
            RootExitWarning.suspendApp()
        }
        return true
    }
}

struct RootExitWarning: ViewModifier {
    @Binding var path: NavigationPath
    var tab: Int = 0
    @EnvironmentObject var uploads: UploadStore
    @State private var showWarning = false
    func body(content: Content) -> some View {
        content
            .onAppear {
                ExitRouter.shared.paths[tab] = $path
            }
            .onExitCommand {
                _ = ExitRouter.shared.handle(
                    tab: tab,
                    uploadsActive: uploads.activeCount > 0) {
                    showWarning = true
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
                    if (store.loading && store.days.isEmpty && tab == 1)
                        || (store.seasonLoading
                            && store.seasonItems.isEmpty && tab == 0) {
                        ProgressView(L.t("loading"))
                    }
                    if tab == 1 && store.calendarFailed
                        && store.days.isEmpty {
                        Text(L.t("loadFail"))
                            .foregroundColor(.secondary)
                        Button(L.t("retry")) {
                            Task { await store.loadCalendar() }
                        }
                    }
                    if tab == 0 {
                        if store.seasonFailed
                            && store.seasonItems.isEmpty {
                            Text(L.t("loadFail"))
                                .foregroundColor(.secondary)
                            Button(L.t("retry")) {
                                Task { await store.loadSeason() }
                            }
                        }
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
                        if store.prevSeasonFailed
                            && store.prevSeasonItems.isEmpty {
                            Text(L.t("loadFail"))
                                .foregroundColor(.secondary)
                            Button(L.t("retry")) {
                                Task { await store.loadSeason() }
                            }
                        }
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
                .focusSection()
                .padding(40)
            }
            .opaquePage()
            .modifier(RootExitWarning(path: $path, tab: 0))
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

    /// Weekday label in the app language and written
    /// Chinese, not the simplified label from the API.
    func dayLabel(_ day: CalendarDay) -> String {
        let zhHant = ["星期一", "星期二", "星期三", "星期四",
                      "星期五", "星期六", "星期日"]
        let zhHans = ["星期一", "星期二", "星期三", "星期四",
                      "星期五", "星期六", "星期日"]
        let en = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
        let ja = ["月曜", "火曜", "水曜", "木曜", "金曜", "土曜", "日曜"]
        guard (1...7).contains(day.id) else { return day.label }
        switch L.lang {
        case .zhHant: return zhHant[day.id - 1]
        case .zhHans: return zhHans[day.id - 1]
        case .en: return en[day.id - 1]
        case .ja: return ja[day.id - 1]
        }
    }
    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    HStack(alignment: .firstTextBaseline, spacing: 24) {
                        Text(L.t("timeline")).font(.largeTitle.bold())
                        if let day = store.days.first(where: {
                            $0.id == (selectedDay ?? store.todayId)
                        }) {
                            Text("\(dayLabel(day)) · \(day.items.count) \(L.t("titlesUnit"))")
                                .font(.title3)
                                .foregroundColor(.secondary)
                        }
                    }
                    // Seven equal-width day buttons spanning
                    // the full content width: no overflow,
                    // no wrapping, selected day filled,
                    // today marked with a dot under the label.
                    HStack(spacing: 16) {
                        ForEach(store.days) { day in
                            let selected = (selectedDay ?? store.todayId) == day.id
                            Button {
                                selectedDay = day.id
                            } label: {
                                VStack(spacing: 6) {
                                    Text(dayLabel(day))
                                        .font(.headline)
                                        .lineLimit(1)
                                    Circle()
                                        .fill(day.id == store.todayId
                                              ? Color.theme : Color.clear)
                                        .frame(width: 8, height: 8)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(selected
                                            ? Color.theme.opacity(0.85)
                                            : Color.white.opacity(0.10))
                                .cornerRadius(16)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                    .focusSection()
                    if store.loading && store.days.isEmpty { ProgressView(L.t("loading")) }
                    if store.calendarFailed && store.days.isEmpty {
                        Text(L.t("loadFail"))
                            .foregroundColor(.secondary)
                        Button(L.t("retry")) {
                            Task { await store.loadCalendar() }
                        }
                    }
                    ItemGrid(items: store.days.first {
                        $0.id == (selectedDay ?? store.todayId)
                    }?.items ?? [])
                }
                .focusSection()
                .padding(.horizontal, 80)
                .padding(.vertical, 40)
            }
            .opaquePage()
            .modifier(RootExitWarning(path: $path, tab: 1))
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

    // Bangumi meta_tags values (simplified, as the API
    // expects); display labels are localized separately
    // below and never sent to the API.
    let countries = ["日本", "中国", "欧美", "韩国"]
    let categories = ["科幻", "喜剧", "恋爱", "动作", "奇幻", "日常",
                      "悬疑", "校园", "冒险", "战斗", "治愈", "机战"]

    func filterLabel(_ tag: String) -> String {
        switch tag {
        case "日本":
            return appText("日本", "日本", "Japan", "日本")
        case "中国":
            return appText("中國", "中国", "China", "中国")
        case "欧美":
            return appText("歐美", "欧美", "Europe & US", "欧米")
        case "韩国":
            return appText("韓國", "韩国", "South Korea", "韓国")
        case "科幻":
            return appText("科幻", "科幻", "Sci-Fi", "SF")
        case "喜剧":
            return appText("喜劇", "喜剧", "Comedy", "コメディ")
        case "恋爱":
            return appText("戀愛", "恋爱", "Romance", "恋愛")
        case "动作":
            return appText("動作", "动作", "Action", "アクション")
        case "奇幻":
            return appText("奇幻", "奇幻", "Fantasy", "ファンタジー")
        case "日常":
            return appText("日常", "日常", "Slice of Life", "日常")
        case "悬疑":
            return appText("懸疑", "悬疑", "Mystery", "ミステリー")
        case "校园":
            return appText("校園", "校园", "School", "学園")
        case "冒险":
            return appText("冒險", "冒险", "Adventure", "冒険")
        case "战斗":
            return appText("戰鬥", "战斗", "Battle", "バトル")
        case "治愈":
            return appText("治癒", "治愈", "Healing", "癒し")
        case "机战":
            return appText("機戰", "机战", "Mecha", "ロボット")
        default:
            return tag
        }
    }
    var years: [Int] {
        let current = Calendar.current.component(.year, from: Date())
        return Array(stride(from: current, through: 2000, by: -1))
    }
    var hasFilter: Bool { year != nil || country != nil || category != nil }

    var selectedSummary: String {
        [year.map { "\($0)" } ?? L.t("all"),
         country.map { filterLabel($0) } ?? L.t("all"),
         category.map { filterLabel($0) } ?? L.t("all")]
            .joined(separator: " · ")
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
                                // Results, hasMore, filter and
                                // loading all clear together.
                                store.clearSearch()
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
                            chip(filterLabel(c), selected: country == c) {
                                country = c; applyNow()
                            }
                        }
                    }
                    filterRow(title: L.t("category")) {
                        chip(L.t("all"), selected: category == nil) {
                            category = nil; applyNow()
                        }
                        ForEach(categories, id: \.self) { c in
                            chip(filterLabel(c), selected: category == c) {
                                category = c; applyNow()
                            }
                        }
                    }
                    // Selected conditions + live result count,
                    // in place of the old Apply button.
                    HStack(spacing: 32) {
                        Text("\(L.t("selectedFilters"))：\(selectedSummary)")
                            .font(.headline)
                        if store.searchLoading {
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
                .focusSection()
                .padding(40)
            }
            .opaquePage()
            .modifier(RootExitWarning(path: $path, tab: 2))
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
                store.clearSearch()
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
                                            .tint(.theme)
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
                            .focusable()
                    } else {
                        ItemGrid(items: store.favourites, showProgress: true)
                    }
                    Text(L.t("history")).font(.title2.bold()).padding(.top, 16)
                    if store.history.isEmpty {
                        Text(L.t("noHistory")).foregroundColor(.secondary)
                            .focusable()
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
                                            .tint(.theme)
                                            .frame(maxWidth: 560)
                                    }
                                }
                                Spacer()
                                if (entry.position ?? 0) > 5 {
                                    Label(L.t("continueWatching"),
                                          systemImage: "play.fill")
                                        .font(.subheadline)
                                        .foregroundColor(.theme)
                                }
                            }
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(.card)
                    }
                }
                .focusSection()
                .padding(48)
            }
            .opaquePage()
            .modifier(RootExitWarning(path: $path, tab: 3))
            .navigationDestination(for: BangumiItem.self) { DetailView(item: $0) }
        }
    }
}

/// "Mine" tab, laid out like the Apple TV Settings app:
/// a standard grouped List whose rows are plain
/// NavigationLinks / Buttons with a Label and, where a
/// setting has a current value, that value on the right
/// (the chevron is the system's). No custom chips or
/// small buttons, so every row gets the standard tvOS
/// focus magnification and focus moves row to row, up
/// to the tab bar included. Single-choice settings
/// (language, default player) push a checkmark list
/// instead of stacking options inline.
struct MyView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var uploads: UploadStore
    @State private var path = NavigationPath()
    /// Which destructive clear is awaiting confirmation:
    /// "history" or "favourites".
    @State private var confirmClear: String?

    /// Current default-player choice as shown on the row:
    /// ask / built-in / the external player's own name
    /// (with its not-installed note when applicable).
    private var defaultPlayerLabel: String {
        switch store.defaultPlayer {
        case "ask": return L.t("askEach")
        case "internal": return L.t("internal")
        default:
            return ExternalPlayer.all
                .first { $0.id == store.defaultPlayer }?
                .selectionLabel ?? L.t("askEach")
        }
    }

    /// Standard settings row: Label on the left, current
    /// value in secondary colour on the right.
    private func valueRow(title: String, systemImage: String,
                          value: String) -> some View {
        HStack {
            Label(title, systemImage: systemImage)
            Spacer()
            Text(value).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Section group in the ScrollView layout: header
    /// text above a stack of card rows.
    @ViewBuilder
    private func group<Content: View>(_ title: String? = nil,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title {
                Text(title).font(.headline)
                    .foregroundColor(.secondary)
            }
            content()
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            // ScrollView + LazyVStack, NOT a grouped List:
            // in a TabView the tvOS tab bar hides when a
            // List scrolls down and List focus cannot move
            // above its first row (the in-page title and
            // section header are not focusable), so the
            // top menu never came back. The other four
            // tabs are ScrollViews and return to the tab
            // bar fine; Mine now matches them, with
            // focusSection so up from the first row
            // reaches the tab bar.
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 36) {

                group {
                    Text(L.t("mine")).font(.largeTitle.bold())
                }
                group(L.t("general")) {
                    NavigationLink(value: "language") {
                        valueRow(title: L.t("language"),
                                 systemImage: "globe",
                                 value: store.language.label)
                    }
                    NavigationLink(value: "theme") {
                        valueRow(title: appText("主題色", "主题色", "Theme colour", "テーマカラー"),
                                 systemImage: "paintpalette",
                                 value: store.themeColor.label)
                    }
                }
                group(L.t("playback")) {
                    NavigationLink(value: "danmaku") {
                        Label(L.t("danmakuSettings"), systemImage: "text.bubble").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    NavigationLink(value: "playbackSettings") {
                        Label(L.t("playbackSettings"),
                              systemImage: "play.rectangle.on.rectangle").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    NavigationLink(value: "defaultPlayer") {
                        valueRow(title: L.t("defaultPlayer"),
                                 systemImage: "play.tv",
                                 value: defaultPlayerLabel)
                    }
                }
                group {
                    NavigationLink(value: "uploads") {
                        valueRow(title: L.t("myUploads"),
                                 systemImage: "qrcode",
                                 value: "\(uploads.totalCount)")
                    }
                    if uploads.busy || !uploads.status.isEmpty {
                        Text(uploads.status).foregroundColor(.secondary)
                    }
                    NavigationLink(value: "bangumi") {
                        Label(L.t("bangumiAccount"),
                              systemImage: "person.crop.circle.badge.checkmark").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    NavigationLink(value: "rules") {
                        valueRow(title: L.t("ruleSettings"),
                                 systemImage: "list.bullet.rectangle",
                                 value: "\(RuleStore.shared.all.count)")
                    }
                }
                group(L.t("data")) {
                    NavigationLink(value: "exportImport") {
                        Label(L.t("exportImport"),
                              systemImage: "square.and.arrow.up.on.square").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    NavigationLink(value: "crashReport") {
                        Label(L.t("crashReportTitle"),
                              systemImage: "exclamationmark.triangle").frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                // Destructive actions live in their own group,
                // away from everyday rows, and always confirm.
                group(L.t("dangerZone")) {
                    Button(role: .destructive) {
                        confirmClear = "history"
                    } label: {
                        valueRow(title: L.t("clearHistory"),
                                 systemImage: "trash",
                                 value: "\(store.history.count)")
                    }
                    .disabled(store.history.isEmpty)
                    Button(role: .destructive) {
                        confirmClear = "favourites"
                    } label: {
                        valueRow(title: L.t("clearFav"),
                                 systemImage: "trash",
                                 value: "\(store.favourites.count)")
                    }
                    .disabled(store.favourites.isEmpty)
                }
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 40)
                .focusSection()
            }
            .buttonStyle(.card)
            .opaquePage()
            .modifier(RootExitWarning(path: $path, tab: 4))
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
                case "language": LanguageSettingsView()
                case "theme": ThemeSettingsView()
                case "defaultPlayer": DefaultPlayerSettingsView()
                case "uploads": UploadsView()
                case "danmaku": DanmakuSettingsView()
                case "bangumi": BangumiAccountView()
                case "playbackSettings": PlaybackSettingsView()
                case "exportImport": ExportImportView()
                case "crashReport": CrashReportView()
                default: RulesView()
                }
            }
        }
    }
}

/// One checkmark row of a single-choice settings list.
/// A plain Button in a grouped List, so it takes the
/// standard tvOS focus treatment; the checkmark space
/// is always reserved so labels never shift.
private struct CheckmarkRow: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Image(systemName: "checkmark")
                    .opacity(selected ? 1 : 0)
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Language picker pushed from Mine > General. Picking
/// a language applies it in place (labels switch on
/// this page too) and stays here, like tvOS Settings;
/// Menu returns to Mine, whose row shows the new value.
struct ThemeSettingsView: View {
    @EnvironmentObject var store: AppStore
    var body: some View {
        List {
            Section {
                Text(appText("主題色", "主题色", "Theme colour", "テーマカラー"))
                    .font(.largeTitle.bold())
            }
            Section {
                ForEach(ThemeColor.allCases, id: \.rawValue) { theme in
                    Button {
                        store.themeColor = theme
                    } label: {
                        HStack(spacing: 24) {
                            Circle().fill(theme.color)
                                .frame(width: 44, height: 44)
                            Text(theme.label)
                            Spacer()
                            Image(systemName: "checkmark")
                                .foregroundColor(theme.color)
                                .opacity(store.themeColor == theme ? 1 : 0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityAddTraits(store.themeColor == theme ? .isSelected : [])
                }
            }
        }
        .opaquePage()
        .toolbar(.hidden, for: .navigationBar)
    }
}

struct LanguageSettingsView: View {
    @EnvironmentObject var store: AppStore
    var body: some View {
        List {
            Section {
                Text(L.t("language")).font(.largeTitle.bold())
            }
            Section {
                ForEach(AppLanguage.allCases, id: \.rawValue) { lang in
                    CheckmarkRow(title: lang.label,
                                 selected: store.language == lang) {
                        store.language = lang
                    }
                }
            }
        }
        .listStyle(.grouped)
        .opaquePage()
        .toolbar(.hidden, for: .navigationBar)
    }
}

/// Default-player picker pushed from Mine > Playback:
/// ask each time, the built-in player, or an installed
/// external player. The saved default stays listed
/// (marked not installed) even if its app was removed,
/// so the current selection is never blank.
struct DefaultPlayerSettingsView: View {
    @EnvironmentObject var store: AppStore
    var body: some View {
        List {
            Section {
                Text(L.t("defaultPlayer")).font(.largeTitle.bold())
            }
            Section {
                CheckmarkRow(title: L.t("askEach"),
                             selected: store.defaultPlayer == "ask") {
                    store.defaultPlayer = "ask"
                }
                CheckmarkRow(title: L.t("internal"),
                             selected: store.defaultPlayer == "internal") {
                    store.defaultPlayer = "internal"
                }
            }
            // Hidden entirely when no external player is
            // installed (and none is the saved default),
            // rather than showing an empty group.
            if !ExternalPlayer.selectable(
                defaultId: store.defaultPlayer).isEmpty {
                Section(L.t("externalPlayer")) {
                    ForEach(ExternalPlayer.selectable(
                        defaultId: store.defaultPlayer)) { player in
                        CheckmarkRow(
                            title: player.selectionLabel,
                            selected: store.defaultPlayer == player.id) {
                            store.defaultPlayer = player.id
                        }
                    }
                }
            }
        }
        .listStyle(.grouped)
        .opaquePage()
        .toolbar(.hidden, for: .navigationBar)
    }
}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}

/// Manual entry for the crash record (My > Data), so it
/// can be found even if the launch alert was missed or
/// no report was captured. Shows the full report and
/// the last breadcrumb either way.
struct CrashReportView: View {
    @State private var report: String?
    @State private var sessionLog: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text(L.t("crashReportTitle"))
                    .font(.largeTitle.bold())
                Text(L.t("crashReportHint"))
                    .foregroundColor(.secondary)
                // Always a focusable back button: with no
                // report this page previously had nothing
                // focusable, focus sat on the tab bar, and
                // Menu suspended the app instead of popping.
                Button(L.t("back")) { dismiss() }
                if let report {
                    chunks(report)
                } else {
                    Text(L.t("crashReportNone"))
                        .foregroundColor(.secondary)
                        .focusable()
                }
                if let sessionLog {
                    // Recent sessions' breadcrumbs (kept
                    // across launches, newest last), so the
                    // trail before an exit is still here
                    // after relaunching.
                    chunks(sessionLog)
                }
                if report != nil || sessionLog != nil {
                    Button(role: .destructive) {
                        CrashReporter.clearAll()
                        report = nil
                        sessionLog = nil
                    } label: {
                        Label(L.t("crashReportDismiss"),
                              systemImage: "trash")
                    }
                }
            }
            .padding(48)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .opaquePage()
        .toolbar(.hidden, for: .navigationBar)
        .onExitCommand { dismiss() }
        .onAppear {
            report = CrashReporter.pendingReport()
            sessionLog = CrashReporter.sessionLog()
        }
    }
    /// Focusable chunks so the remote can scroll long text.
    @ViewBuilder
    private func chunks(_ text: String) -> some View {
        ForEach(Array(text
            .components(separatedBy: "\n")
            .chunked(into: 12).enumerated()),
            id: \.offset) { _, lines in
            Text(lines.joined(separator: "\n"))
                .font(.system(.callout, design: .monospaced))
                .focusable()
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
    /// Filter membership snapshotted when the filter is
    /// picked (or the rule set changes), not recomputed on
    /// every toggle: in the enabled-only list, turning a
    /// rule off used to delete its row from under the focus
    /// immediately. The row now stays, showing its new
    /// state, until the filter is picked again.
    @State private var membershipSnapshot: Set<String> = []
    @State private var confirmEnableAll = false

    func refreshMembership() {
        membershipSnapshot = Set(rules.all.filter { rule in
            switch ruleFilter {
            case 1: return store.enabledRules.contains(rule.name)
            case 2: return !store.enabledRules.contains(rule.name)
            default: return true
            }
        }.map(\.name))
    }

    var displayedRules: [SourceRule] {
        let order = Dictionary(orderSnapshot.enumerated()
            .map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        return rules.all
            .filter { membershipSnapshot.contains($0.name) }
            .sorted {
                let a = order[$0.name] ?? 999
                let b = order[$1.name] ?? 999
                if a != b { return a < b }
                return $0.name < $1.name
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
                    confirmEnableAll = true
                }
                .disabled(rules.all.allSatisfy {
                    store.enabledRules.contains($0.name)
                })
                Button(L.t("priorityOnly")) {
                    store.enabledRules = Set(RuleStore.priority)
                    refreshMembership()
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
                                    .foregroundColor(.theme)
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
        .confirmationDialog(
            L.t("enableAll"),
            isPresented: $confirmEnableAll,
            titleVisibility: .visible) {
            Button(L.t("enableAll")) {
                store.enabledRules = Set(rules.all.map { $0.name })
                refreshMembership()
            }
            Button(L.t("cancel"), role: .cancel) {}
        } message: {
            Text(appText(
                "將開啟全部 \(rules.all.count) 條來源規則。來源搜尋會更慢，亦會向更多網站發出請求。確定要全部開啟嗎？",
                "将开启全部 \(rules.all.count) 条来源规则。来源搜索会更慢，亦会向更多网站发出请求。确定要全部开启吗？",
                "This enables all \(rules.all.count) source rules. Source searches will be slower and will query more sites. Enable them all?",
                "全 \(rules.all.count) 件のソースルールを有効にします。検索が遅くなり、より多くのサイトへ問い合わせます。すべて有効にしますか？"))
        }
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
            refreshMembership()
        }
        .onChange(of: ruleFilter) { _ in
            refreshMembership()
        }
        .onChange(of: rules.all.map(\.name)) { _ in
            // Rule set updated/imported: re-snapshot order
            // and membership for the new set.
            orderSnapshot = rules.all
                .sorted {
                    let a = store.enabledRules.contains($0.name)
                    let b = store.enabledRules.contains($1.name)
                    if a != b { return a }
                    return $0.name < $1.name
                }
                .map(\.name)
            refreshMembership()
        }
    }
}

struct ContentView: View {
    @StateObject private var store = AppStore()
    @StateObject private var uploads = UploadStore()
    @ObservedObject private var bangumi = BangumiSync.shared
    @State private var selectedTab = 0
    @State private var crashReport: String?
    @State private var showExitWarning = false
    var body: some View {
        // Exit handler on the TabView itself: when focus is
        // on the top tab bar (page below has nothing
        // focusable, or focus restoration after the player
        // landed nowhere), Menu never reaches any page's
        // onExitCommand and the system would suspend the
        // app from any level. This handler pops one level
        // instead; only the home root may exit. When focus
        // is inside a page, that page's nearer handler wins.
        // Deliberately no .id(store.language): that rebuilt
        // the whole TabView on every language change, resetting
        // the selected tab and focus and flashing covers back
        // to placeholders. Views observe the store, so labels
        // still switch language in place, on the same page.
        TabView(selection: $selectedTab) {
            RecommendView()
                .background(Color.black.ignoresSafeArea())
                .tabItem { Label(L.t("recommend"), systemImage: "play.tv") }
                .tag(0)
            TimelineView()
                .background(Color.black.ignoresSafeArea())
                .tabItem { Label(L.t("timeline"), systemImage: "calendar") }
                .tag(1)
            SearchView()
                .background(Color.black.ignoresSafeArea())
                .tabItem { Label(L.t("search"), systemImage: "magnifyingglass") }
                .tag(2)
            CollectView()
                .background(Color.black.ignoresSafeArea())
                .tabItem { Label(L.t("collect"), systemImage: "heart") }
                .tag(3)
            MyView()
                .background(Color.black.ignoresSafeArea())
                .tabItem { Label(L.t("mine"), systemImage: "person.crop.circle") }
                .tag(4)
        }
        .background(Color.black.ignoresSafeArea())
        .tint(store.themeColor.color)
        .onExitCommand {
            _ = ExitRouter.shared.handle(
                tab: selectedTab,
                uploadsActive: uploads.activeCount > 0) {
                showExitWarning = true
            }
        }
        .confirmationDialog(L.t("exitInterruptTitle"),
                            isPresented: $showExitWarning,
                            titleVisibility: .visible) {
            Button(L.t("exitAnyway"), role: .destructive) {
                RootExitWarning.suspendApp()
            }
            Button(L.t("stayHere"), role: .cancel) {}
        } message: {
            Text(L.t("exitInterruptMessage"))
        }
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
        .onAppear {
            ExitRouter.shared.goHome = { selectedTab = 0 }
            // Previous run crashed: show what was captured
            // (signal/exception, breadcrumb, backtrace) so it
            // can be photographed and reported.
            crashReport = CrashReporter.pendingReport()
        }
        .task {
            // Re-check after launch settles: an alert set
            // during the first onAppear can be swallowed
            // while the TabView is still being presented.
            // The same record is also under My > Data.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if crashReport == nil {
                crashReport = CrashReporter.pendingReport()
            }
        }
        .alert(L.t("crashReportTitle"),
               isPresented: Binding(
                get: { crashReport != nil },
                set: { if !$0 { crashReport = nil } })) {
            Button(L.t("crashReportDismiss")) {
                CrashReporter.clearReport()
                crashReport = nil
            }
        } message: {
            Text(String((crashReport ?? "").prefix(1800)))
        }
    }
}

@main
struct SuzuhanaApp: App {
    init() {
        // First thing: capture uncaught exceptions and fatal
        // signals to a file shown on next launch.
        CrashReporter.install()
    }
    var body: some Scene {
        WindowGroup { ContentView().preferredColorScheme(.dark) }
    }
}
