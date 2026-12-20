import SwiftUI
import UIKit
import Security
import Darwin
import Compression
import ImageIO

// MARK: - Bounded networking (Features only)
//
// Every response read in this file goes through FeatureNet:
// bodies are accumulated by a delegate and the transfer is
// cancelled as soon as a per-call byte cap is exceeded, so a
// hostile or broken endpoint cannot grow memory without
// limit. Redirects must stay on public HTTPS hosts, and an
// Authorization header is stripped when a redirect leaves the
// credential host(s) the caller named. (Net in App.swift has
// no cap yet; that is outside this file.)

enum FeatureNet {
    /// Strict query-value encoding (Net.enc leaves &, =, +
    /// etc. intact, which lets a title inject extra parameters).
    static func enc(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed)
            ?? value
    }

    static func normalizedTitle(_ value: String) -> String {
        value.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }

    /// Exact match after case/punctuation/space normalisation.
    /// Deliberately no fuzzy or first-result fallback: a wrong
    /// show's logo/skip times are worse than none.
    static func exactTitleMatch(candidates: [String],
                                queries: [String]) -> Bool {
        let wanted = Set(queries.map(normalizedTitle).filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return false }
        return candidates.contains {
            wanted.contains(normalizedTitle($0))
        }
    }

    // MARK: Host validation

    private static func ipv4Bytes(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [UInt8] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  part.allSatisfy({ $0.isNumber }),
                  let value = UInt8(part) else { return nil }
            out.append(value)
        }
        return out
    }

    private static func isPrivateIPv4(_ b: [UInt8]) -> Bool {
        guard b.count >= 4 else { return true }
        switch (b[0], b[1]) {
        case (0, _), (10, _), (127, _): return true
        case (169, 254): return true                    // link-local
        case (172, 16...31): return true
        case (192, 168): return true
        case (198, 18...19): return true               // benchmarking
        default:
            if b[0] == 192 && b[1] == 0 && (b[2] == 0 || b[2] == 2) {
                return true                            // special / TEST-NET-1
            }
            if b[0] == 198 && b[1] == 51 && b[2] == 100 { return true }
            if b[0] == 203 && b[1] == 0 && b[2] == 113 { return true }
            return b[0] >= 224                         // multicast / reserved
        }
    }

    private static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var text = host.lowercased()
        if text.hasPrefix("[") && text.hasSuffix("]") {
            text = String(text.dropFirst().dropLast())
        }
        guard text.contains(":") else { return nil }
        // IPv4-mapped tail, e.g. ::ffff:127.0.0.1
        if let lastColon = text.lastIndex(of: ":"),
           let v4 = ipv4Bytes(String(text[text.index(after: lastColon)...])) {
            let head = String(text[..<lastColon])
            let mapped = v4.map { String(format: "%02x", $0) }
            text = head + ":" + mapped[0] + mapped[1]
                + ":" + mapped[2] + mapped[3]
        }
        let halves = text.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }
        func groups(_ part: String) -> [UInt16]? {
            if part.isEmpty { return [] }
            var out: [UInt16] = []
            for piece in part.split(separator: ":") {
                guard piece.count <= 4,
                      let value = UInt16(piece, radix: 16) else { return nil }
                out.append(value)
            }
            return out
        }
        guard let left = groups(halves[0]) else { return nil }
        var all: [UInt16]
        if halves.count == 2 {
            guard let right = groups(halves[1]),
                  left.count + right.count < 8 else { return nil }
            all = left + Array(repeating: 0,
                               count: 8 - left.count - right.count) + right
        } else {
            guard left.count == 8 else { return nil }
            all = left
        }
        return all.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xff)] }
    }

    private static func isPrivateIPv6(_ b: [UInt8]) -> Bool {
        guard b.count == 16 else { return true }
        if b.allSatisfy({ $0 == 0 }) { return true }               // ::
        if b.dropLast().allSatisfy({ $0 == 0 }) && b[15] == 1 {
            return true                                            // ::1
        }
        if b[0] == 0xfe && (b[1] & 0xc0) == 0x80 { return true }  // fe80::/10
        if (b[0] & 0xfe) == 0xfc { return true }                  // fc00::/7
        if b[0] == 0xff { return true }                           // multicast
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8 {
            return true                                            // documentation
        }
        // IPv4-mapped ::ffff:a.b.c.d inherits the IPv4 verdict.
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {
            return isPrivateIPv4(Array(b[12..<16]))
        }
        return false
    }

    /// True when the host is a literal private/reserved address,
    /// a loopback name, or a numeric form that could smuggle one
    /// (2130706433, 0x7f000001, 0177.0.0.1).
    static func isPrivateOrLocalHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasSuffix(".") { host = String(host.dropLast()) }
        if host.isEmpty || host == "localhost"
            || host.hasSuffix(".localhost") || host.hasSuffix(".local")
            || host.hasSuffix(".internal") || host.hasSuffix(".home.arpa") {
            return true
        }
        if let v4 = ipv4Bytes(host) { return isPrivateIPv4(v4) }
        if host.contains(":") {
            guard let v6 = ipv6Bytes(host) else { return true }
            return isPrivateIPv6(v6)
        }
        // Single numeric/hex label or dotted numeric shorthand is
        // an address in disguise, never a public hostname here.
        let labels = host.split(separator: ".")
        if labels.allSatisfy({ label in
            !label.isEmpty && label.allSatisfy {
                $0.isNumber || $0 == "x" || ("a"..."f").contains($0)
            }
        }) { return true }
        return false
    }

    /// HTTPS URL with no embedded credentials and a host that is
    /// not a private/local literal. Does not resolve DNS.
    static func isPublicHTTPS(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host, !host.isEmpty else { return false }
        return !isPrivateOrLocalHost(host)
    }

    /// As above, plus every DNS answer must be a public address.
    /// Blocking; call off the main actor. A check-then-connect
    /// race (rebinding between this lookup and URLSession's own)
    /// remains possible and cannot be closed without pinning.
    static func resolvesToPublicHTTPS(_ url: URL) -> Bool {
        guard isPublicHTTPS(url), let host = url.host else { return false }
        if ipv4Bytes(host) != nil || host.contains(":") { return true }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "443", &hints, &result) == 0,
              let first = result else { return false }
        defer { freeaddrinfo(result) }
        var sawAddress = false
        var node: UnsafeMutablePointer<addrinfo>? = first
        while let current = node {
            if let addr = current.pointee.ai_addr {
                switch Int32(addr.pointee.sa_family) {
                case AF_INET:
                    sawAddress = true
                    let bytes = addr.withMemoryRebound(
                        to: sockaddr_in.self, capacity: 1) { pointer in
                        withUnsafeBytes(of: pointer.pointee.sin_addr) {
                            Array($0.prefix(4))
                        }
                    }
                    if bytes.count == 4 && isPrivateIPv4(bytes) {
                        return false
                    }
                case AF_INET6:
                    sawAddress = true
                    let bytes = addr.withMemoryRebound(
                        to: sockaddr_in6.self, capacity: 1) { pointer in
                        withUnsafeBytes(of: pointer.pointee.sin6_addr) {
                            Array($0.prefix(16))
                        }
                    }
                    if bytes.count == 16 && isPrivateIPv6(bytes) {
                        return false
                    }
                default:
                    break
                }
            }
            node = current.pointee.ai_next
        }
        return sawAddress
    }

    static func host(_ host: String, isWithin domains: [String]) -> Bool {
        let lowered = host.lowercased()
        return domains.contains {
            lowered == $0 || lowered.hasSuffix("." + $0)
        }
    }

    // MARK: Fetch

    static func fetch(_ request: URLRequest, maxBytes: Int,
                      credentialHosts: [String] = [])
        async -> (Data, HTTPURLResponse)? {
        let fetcher = BoundedFetcher(maxBytes: maxBytes,
                                     credentialHosts: credentialHosts)
        return await withTaskCancellationHandler(handler: {
            fetcher.cancel()
        }, operation: {
            await fetcher.start(request)
        })
    }

    /// JSON with a byte cap. `reachable` separates "the service
    /// answered but had no match" (safe to negative-cache) from
    /// a network failure (must not be cached as no-match).
    static func json(_ urlString: String,
                     headers: [String: String] = [:],
                     maxBytes: Int = 2_000_000)
        async -> (value: Any?, reachable: Bool) {
        guard let url = URL(string: urlString), isPublicHTTPS(url)
        else { return (nil, false) }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let (data, response) = await fetch(request,
                                                 maxBytes: maxBytes)
        else { return (nil, false) }
        guard (200..<300).contains(response.statusCode) else {
            // A 404 from a mapping service is a definitive
            // no-match; 5xx / rate limits are not.
            return (nil, response.statusCode == 404)
        }
        guard let value = try? JSONSerialization.jsonObject(with: data)
        else { return (nil, false) }
        return (value, true)
    }
}

private final class BoundedFetcher: NSObject, URLSessionDataDelegate {
    private let maxBytes: Int
    private let credentialHosts: [String]
    private let lock = NSLock()
    private var data = Data()
    private var response: HTTPURLResponse?
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse)?, Never>?
    private var finished = false
    private var cancelled = false
    private var task: URLSessionDataTask?
    private var session: URLSession?

    init(maxBytes: Int, credentialHosts: [String]) {
        self.maxBytes = maxBytes
        self.credentialHosts = credentialHosts
    }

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
            config.timeoutIntervalForResource = max(30, request.timeoutInterval * 2)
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
        if http.expectedContentLength > Int64(maxBytes) {
            completionHandler(.cancel)
            finish(nil)
            return
        }
        lock.lock()
        self.response = http
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive chunk: Data) {
        lock.lock()
        data.append(chunk)
        let overLimit = data.count > maxBytes
        lock.unlock()
        if overLimit {
            dataTask.cancel()
            finish(nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        lock.lock()
        let result: (Data, HTTPURLResponse)? =
            (error == nil && !cancelled)
                ? response.map { (data, $0) } : nil
        lock.unlock()
        finish(result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, FeatureNet.isPublicHTTPS(url),
              let host = url.host else {
            // Refuse the redirect; the 3xx response is delivered
            // instead and callers reject non-200 statuses.
            completionHandler(nil)
            return
        }
        var next = request
        if !FeatureNet.host(host, isWithin: credentialHosts) {
            next.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(next)
    }
}

/// Negative-cache expiry shared by the logo / AniSkip lookups:
/// a no-match is remembered for a week, not forever, and a
/// network failure is never stored as a no-match.
enum LookupCache {
    static let negativeTTL: TimeInterval = 7 * 24 * 3600
    static let positiveTTL: TimeInterval = 90 * 24 * 3600

    static func read(_ key: String, entry: String) -> (value: String, fresh: Bool)? {
        let values = (UserDefaults.standard.dictionary(forKey: key)
                      as? [String: String]) ?? [:]
        let expiries = (UserDefaults.standard.dictionary(forKey: key + "Expiry")
                        as? [String: Double]) ?? [:]
        guard let value = values[entry] else { return nil }
        let expiry = expiries[entry] ?? 0
        return (value, expiry > Date().timeIntervalSince1970)
    }

    static func remove(_ key: String, entry: String) {
        var values = (UserDefaults.standard.dictionary(forKey: key)
                      as? [String: String]) ?? [:]
        var expiries = (UserDefaults.standard.dictionary(forKey: key + "Expiry")
                        as? [String: Double]) ?? [:]
        values[entry] = nil
        expiries[entry] = nil
        UserDefaults.standard.set(values, forKey: key)
        UserDefaults.standard.set(expiries, forKey: key + "Expiry")
    }

    static func write(_ key: String, entry: String, value: String,
                      ttl: TimeInterval) {
        var values = (UserDefaults.standard.dictionary(forKey: key)
                      as? [String: String]) ?? [:]
        var expiries = (UserDefaults.standard.dictionary(forKey: key + "Expiry")
                        as? [String: Double]) ?? [:]
        values[entry] = value
        expiries[entry] = Date().timeIntervalSince1970 + ttl
        let now = Date().timeIntervalSince1970
        for k in expiries.filter({ $0.value <= now }).keys {
            values[k] = nil; expiries[k] = nil
        }
        while values.count > 500,
              let oldest = expiries.min(by: { $0.value < $1.value })?.key {
            values[oldest] = nil; expiries[oldest] = nil
        }
        UserDefaults.standard.set(values, forKey: key)
        UserDefaults.standard.set(expiries, forKey: key + "Expiry")
    }
}

// MARK: - AniSkip (opening / ending skip times)
//
// AniSkip (api.aniskip.com/v2) is free and needs no key, but it is
// keyed by MyAnimeList id while the catalogue here is Bangumi.
// Mapping chain (verified live 2026-12-14):
//   title -> Kitsu search -> kitsu id
//         -> api.ani.zip/mappings?kitsu_id=… -> mappings.mal_id
//   fallback: Jikan search by title -> mal_id
// If nothing maps, no skip button is shown.

struct SkipInterval: Equatable {
    let start: Double
    let end: Double
    let isOpening: Bool
    let episodeLength: Double
}


/// Title-logo keys (Keychain) + language preference order.
enum AnimeLogo {
    private static let service = "com.suzuhana.tv.logo"
    static var langPrefs: [String] {
        switch L.lang {
        case .zhHant, .zhHans: return ["zh", "en", "ja"]
        case .en: return ["en", "ja", "zh"]
        case .ja: return ["ja", "en", "zh"]
        }
    }
    static var tmdbKey: String? {
        get { read("tmdb") } set { write("tmdb", newValue) }
    }
    static var fanartKey: String? {
        get { read("fanart") } set { write("fanart", newValue) }
    }
    /// `titles` is every known wording of the show (Japanese,
    /// romaji, English, Chinese, aliases), best first. Passing
    /// only the Japanese + localised titles lost most logos:
    /// Bangumi writes the Japanese title in kanji (女子落語)
    /// while Kitsu's ja_jp is kana (じょしらく), so an exact
    /// match never happens, whereas the romaji wording
    /// (Joshiraku) matches Kitsu exactly.
    static func fetch(bgmId: Int, titles: [String]) async -> URL? {
        await AniSkip.fetchLogo(bgmId: bgmId, titles: titles)
    }
    private static func read(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    private static func write(_ account: String, _ value: String?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        guard let value, !value.isEmpty,
              let data = value.data(using: .utf8) else {
            SecItemDelete(query as CFDictionary); return
        }
        if SecItemUpdate(query as CFDictionary,
                         [kSecValueData as String: data] as CFDictionary)
            == errSecSuccess { return }
        var attrs = query
        attrs[kSecValueData as String] = data
        SecItemAdd(attrs as CFDictionary, nil)
    }
}

enum AniSkip {
    /// Kitsu candidate titles for exact matching.
    static func kitsuTitles(_ entry: [String: Any]) -> [String] {
        let attributes = entry["attributes"] as? [String: Any] ?? [:]
        var titles: [String] = []
        if let dict = attributes["titles"] as? [String: Any] {
            titles += dict.values.compactMap { $0 as? String }
        }
        if let canonical = attributes["canonicalTitle"] as? String {
            titles.append(canonical)
        }
        if let abbreviated = attributes["abbreviatedTitles"] as? [String] {
            titles += abbreviated
        }
        return titles
    }

    static func malId(bgmId: Int, japaneseTitle: String,
                      showTitle: String) async -> Int? {
        let key = "\(bgmId)"
        if bgmId > 0, let hit = LookupCache.read("malIdCacheV2", entry: key),
           hit.fresh {
            let cached = Int(hit.value) ?? 0
            return cached > 0 ? cached : nil
        }
        let queries = [japaneseTitle, showTitle]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var uniqueQueries: [String] = []
        for query in queries where !uniqueQueries.contains(query) {
            uniqueQueries.append(query)
        }
        guard !uniqueQueries.isEmpty else { return nil }
        var found: Int?
        var sawResponse = false
        var sawFailure = false
        // Kitsu -> ani.zip mappings. Only an exact (normalised)
        // title match is accepted; never the first result.
        for query in uniqueQueries where found == nil {
            let (obj, reachable) = await FeatureNet.json(
                "https://kitsu.io/api/edge/anime?filter%5Btext%5D=\(FeatureNet.enc(query))&page%5Blimit%5D=5",
                headers: ["Accept": "application/vnd.api+json"])
            sawResponse = sawResponse || reachable
            sawFailure = sawFailure || !reachable
            guard let obj = obj as? [String: Any],
                  let data = obj["data"] as? [[String: Any]] else { continue }
            guard let pick = data.first(where: {
                FeatureNet.exactTitleMatch(candidates: kitsuTitles($0),
                                           queries: uniqueQueries)
            }), let kitsuId = pick["id"] as? String,
                  kitsuId.allSatisfy({ $0.isNumber }) else { continue }
            let (mapObj, mapReachable) = await FeatureNet.json(
                "https://api.ani.zip/mappings?kitsu_id=\(kitsuId)")
            sawResponse = sawResponse || mapReachable
            sawFailure = sawFailure || !mapReachable
            guard let map = mapObj as? [String: Any],
                  let mappings = map["mappings"] as? [String: Any]
            else { continue }
            if let mal = mappings["mal_id"] as? Int, mal > 0 { found = mal }
            else if let mal = (mappings["mal_id"] as? String).flatMap(Int.init),
                    mal > 0 { found = mal }
        }
        // Fallback: Jikan (MyAnimeList) title search, same rule.
        for query in uniqueQueries where found == nil {
            let (obj, reachable) = await FeatureNet.json(
                "https://api.jikan.moe/v4/anime?q=\(FeatureNet.enc(query))&limit=5")
            sawResponse = sawResponse || reachable
            sawFailure = sawFailure || !reachable
            guard let obj = obj as? [String: Any],
                  let data = obj["data"] as? [[String: Any]] else { continue }
            let pick = data.first { entry in
                var titles = [entry["title"] as? String,
                              entry["title_english"] as? String,
                              entry["title_japanese"] as? String]
                    .compactMap { $0 }
                titles += (entry["title_synonyms"] as? [String]) ?? []
                return FeatureNet.exactTitleMatch(candidates: titles,
                                                  queries: uniqueQueries)
            }
            if let mal = pick?["mal_id"] as? Int, mal > 0 { found = mal }
        }
        if bgmId > 0 {
            if let found {
                LookupCache.write("malIdCacheV2", entry: key,
                                  value: "\(found)",
                                  ttl: LookupCache.positiveTTL)
            } else if sawResponse && !sawFailure {
                // Definitive no-match only; a network failure
                // must not poison the cache.
                LookupCache.write("malIdCacheV2", entry: key, value: "0",
                                  ttl: LookupCache.negativeTTL)
            }
        }
        return found
    }

    static func skipTimes(malId: Int, episode: Int) async -> [SkipInterval] {
        guard malId > 0, episode > 0 else { return [] }
        let url = "https://api.aniskip.com/v2/skip-times/\(malId)/\(episode)"
            + "?types%5B%5D=op&types%5B%5D=ed"
            + "&types%5B%5D=mixed-op&types%5B%5D=mixed-ed&episodeLength=0"
        let (obj, _) = await FeatureNet.json(url, maxBytes: 1_000_000)
        guard let obj = obj as? [String: Any],
              (obj["found"] as? Bool) == true,
              let results = obj["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { r in
            guard let interval = r["interval"] as? [String: Any],
                  let start = (interval["startTime"] as? NSNumber)?.doubleValue,
                  let end = (interval["endTime"] as? NSNumber)?.doubleValue,
                  start.isFinite, end.isFinite,
                  start >= 0, end > start, end < 24 * 3600 else { return nil }
            let type = r["skipType"] as? String ?? ""
            return SkipInterval(
                start: start, end: end,
                isOpening: type.contains("op"),
                episodeLength: (r["episodeLength"] as? NSNumber)?.doubleValue ?? 0)
        }.sorted { $0.start < $1.start }
    }

    static func fetch(bgmId: Int, japaneseTitle: String,
                      showTitle: String, episode: Int) async -> [SkipInterval] {
        guard let mal = await malId(bgmId: bgmId,
                                    japaneseTitle: japaneseTitle,
                                    showTitle: showTitle) else { return [] }
        return await skipTimes(malId: mal, episode: episode)
    }

    /// True only when the logo URL actually downloads as an
    /// image right now.
    static func logoImageLoads(_ urlString: String) async -> Bool {
        guard let url = URL(string: urlString),
              FeatureNet.isPublicHTTPS(url) else { return false }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = await FeatureNet.fetch(
                request, maxBytes: 5_000_000),
              (200..<300).contains(response.statusCode),
              UIImage(data: data) != nil else { return false }
        return true
    }

    static func fetchLogo(bgmId: Int, titles: [String]) async -> URL? {
        // V3: V2 entries were poisoned by the exact-match-only
        // regression below (a week-long negative cache for
        // shows whose logo exists), so they must not be read.
        let cacheKey = "logoCacheV6"
        let entryKey = "\(bgmId)-\(L.lang.rawValue)-\(AnimeLogo.tmdbKey == nil ? 0 : 1)\(AnimeLogo.fanartKey == nil ? 0 : 1)"
        if bgmId > 0, let hit = LookupCache.read(cacheKey, entry: entryKey),
           hit.fresh, !hit.value.isEmpty {
            // A cached URL that no longer loads must not be
            // trusted for 90 days: that is how the logo
            // stayed missing across builds. Verify, and drop
            // the entry if it is dead.
            if await Self.logoImageLoads(hit.value) {
                return URL(string: hit.value)
            }
            LookupCache.remove(cacheKey, entry: entryKey)
        }
        var uniqueQueries: [String] = []
        for title in titles {
            let query = title.trimmingCharacters(in: .whitespaces)
            if query.count >= 2 && !uniqueQueries.contains(query) {
                uniqueQueries.append(query)
            }
        }
        uniqueQueries = Array(uniqueQueries.prefix(8))
        // The wording that actually matches Kitsu is often
        // Bangumi's original name (kana, e.g. じょしらく),
        // which stale history/favourite records may not
        // carry: their titles are all Chinese, Kitsu text
        // search returns nothing for those, and the empty
        // result was negative-cached. Ask Bangumi for the
        // original name and put it first.
        var sawFailureEarly = false
        if bgmId > 0 {
            let (bgmObj, bgmReachable) = await FeatureNet.json(
                "https://api.bgm.tv/v0/subjects/\(bgmId)",
                headers: ["User-Agent": "Suzuhana/1.0 (tvOS)"])
            if !bgmReachable { sawFailureEarly = true }
            if let bgm = bgmObj as? [String: Any],
               let original = bgm["name"] as? String,
               original.count >= 2,
               !uniqueQueries.contains(original) {
                uniqueQueries.insert(original, at: 0)
            }
        }
        var found: String?
        var sawResponse = false
        var sawFailure = sawFailureEarly
        // Resolve the Kitsu id. Exact (normalised) title match
        // across every known wording wins, then a containment
        // match, then Kitsu's own top hit for the first query
        // that returned anything. Exact-only matching (the
        // build #87-#90 audit change) silently dropped most
        // logos: Bangumi's Japanese title is kanji while
        // Kitsu's ja_jp is kana for many shows, and the
        // localised Chinese title matches nothing on Kitsu.
        // AniSkip keeps exact-only, where a wrong show would
        // skip the wrong seconds; a logo only decorates.
        var kitsuId: String?
        var containmentId: String?
        for query in uniqueQueries where kitsuId == nil {
            let (obj, reachable) = await FeatureNet.json(
                "https://kitsu.io/api/edge/anime?filter%5Btext%5D=\(FeatureNet.enc(query))&page%5Blimit%5D=5",
                headers: ["Accept": "application/vnd.api+json"])
            sawResponse = sawResponse || reachable
            sawFailure = sawFailure || !reachable
            guard let obj = obj as? [String: Any],
                  let data = obj["data"] as? [[String: Any]],
                  !data.isEmpty else { continue }
            func validId(_ entry: [String: Any]) -> String? {
                guard let id = entry["id"] as? String,
                      !id.isEmpty, id.allSatisfy({ $0.isNumber })
                else { return nil }
                return id
            }
            if let pick = data.first(where: {
                FeatureNet.exactTitleMatch(
                    candidates: AniSkip.kitsuTitles($0),
                    queries: uniqueQueries)
            }) {
                kitsuId = validId(pick)
                continue
            }
            if containmentId == nil {
                let wanted = uniqueQueries
                    .map(FeatureNet.normalizedTitle)
                    .filter { $0.count >= 4 }
                containmentId = data.first(where: { entry in
                    AniSkip.kitsuTitles(entry).contains { candidate in
                        let norm = FeatureNet.normalizedTitle(candidate)
                        return norm.count >= 4 && wanted.contains {
                            norm.contains($0) || $0.contains(norm)
                        }
                    }
                }).flatMap(validId)
            }
        }
        // No top-hit fallback: Kitsu's first result for a
        // Chinese wording is an unrelated show, and caching
        // its (missing/dead) logo poisoned the real one.
        kitsuId = kitsuId ?? containmentId
        // Fallback chain when Kitsu has nothing (e.g. only
        // Chinese wording and Bangumi unreachable): Jikan
        // title search -> mal_id -> ani.zip mappings by
        // mal_id (verified live: mappings?mal_id=12679
        // returns the same Clearlogo).
        var malIdForLogo: Int?
        if kitsuId == nil {
            for query in uniqueQueries where malIdForLogo == nil {
                let (obj, reachable) = await FeatureNet.json(
                    "https://api.jikan.moe/v4/anime?q=\(FeatureNet.enc(query))&limit=5")
                sawResponse = sawResponse || reachable
                sawFailure = sawFailure || !reachable
                guard let obj = obj as? [String: Any],
                      let data = obj["data"] as? [[String: Any]]
                else { continue }
                if let pick = data.first(where: { entry in
                    var titles = [entry["title"] as? String,
                                  entry["title_english"] as? String,
                                  entry["title_japanese"] as? String]
                        .compactMap { $0 }
                    titles += (entry["title_synonyms"] as? [String]) ?? []
                    return FeatureNet.exactTitleMatch(
                        candidates: titles, queries: uniqueQueries)
                }),
                   let mal = pick["mal_id"] as? Int, mal > 0 {
                    malIdForLogo = mal
                }
            }
        }
        if kitsuId != nil || malIdForLogo != nil {
            let mappingURL = kitsuId.map {
                "https://api.ani.zip/mappings?kitsu_id=\($0)"
            } ?? "https://api.ani.zip/mappings?mal_id=\(malIdForLogo ?? 0)"
            let (mapObj, mapReachable) = await FeatureNet.json(mappingURL)
            sawResponse = sawResponse || mapReachable
            sawFailure = sawFailure || !mapReachable
            if let map = mapObj as? [String: Any] {
            let mappings = map["mappings"] as? [String: Any] ?? [:]
            // Language-specific logo via optional TMDB key. The
            // key goes only to api.themoviedb.org (fixed host).
            let tmdbId: String = (mappings["themoviedb_id"] as? String)
                ?? (mappings["themoviedb_id"] as? Int).map(String.init) ?? ""
            if found == nil, let key = AnimeLogo.tmdbKey,
               !tmdbId.isEmpty, tmdbId.allSatisfy({ $0.isNumber }) {
                let (imgsObj, imgsReachable) = await FeatureNet.json(
                    "https://api.themoviedb.org/3/tv/\(tmdbId)/images?api_key=\(FeatureNet.enc(key))&include_image_language=zh,en,ja,null")
                sawResponse = sawResponse || imgsReachable
                sawFailure = sawFailure || !imgsReachable
                if let imgs = imgsObj as? [String: Any],
                   let logos = imgs["logos"] as? [[String: Any]] {
                    for lang in AnimeLogo.langPrefs + [""] {
                        let pool = logos.filter {
                            (($0["iso_639_1"] as? String) ?? "") == lang
                        }.sorted {
                            (($0["vote_average"] as? NSNumber)?.doubleValue ?? 0)
                                > (($1["vote_average"] as? NSNumber)?.doubleValue ?? 0)
                        }
                        if let path = pool.first?["file_path"] as? String,
                           path.hasPrefix("/"), !path.contains("..") {
                            found = "https://image.tmdb.org/t/p/w500\(path)"
                            break
                        }
                    }
                }
            }
            // Language-specific logo via optional fanart.tv key.
            // The key goes only to webservice.fanart.tv.
            if found == nil, let key = AnimeLogo.fanartKey,
               let tvdbId = (mappings["thetvdb_id"] as? Int).map(String.init)
                ?? (mappings["thetvdb_id"] as? String),
               !tvdbId.isEmpty, tvdbId.allSatisfy({ $0.isNumber }) {
                let (artObj, artReachable) = await FeatureNet.json(
                    "https://webservice.fanart.tv/v3/tv/\(tvdbId)?api_key=\(FeatureNet.enc(key))")
                sawResponse = sawResponse || artReachable
                sawFailure = sawFailure || !artReachable
                if let art = artObj as? [String: Any] {
                    let logos = ((art["hdtvlogo"] as? [[String: Any]]) ?? [])
                        + ((art["clearlogo"] as? [[String: Any]]) ?? [])
                    for lang in AnimeLogo.langPrefs + [""] {
                        if let hit = logos.first(where: {
                            (($0["lang"] as? String) ?? "") == lang
                        }), let url = hit["url"] as? String {
                            found = url
                            break
                        }
                    }
                }
            }
            // Free fallback: ani.zip clearlogo.
            if found == nil,
               let images = map["images"] as? [[String: Any]] {
                found = images.first {
                    ($0["coverType"] as? String) == "Clearlogo"
                }?["url"] as? String
            }
            }
        }
        // Only public HTTPS logo URLs are used or cached.
        if let candidate = found,
           let url = URL(string: candidate),
           !FeatureNet.isPublicHTTPS(url) {
            found = nil
        }
        if let candidate = found,
           !(await Self.logoImageLoads(candidate)) {
            found = nil
        }
        if bgmId > 0 {
            if let found {
                LookupCache.write(cacheKey, entry: entryKey, value: found,
                                  ttl: LookupCache.positiveTTL)
            }
            // Never negative-cache a logo: a transient
            // Bangumi/Kitsu failure (or a record whose
            // original name was missing that day) poisoned
            // the cache for a week and the logo simply
            // never appeared. Re-asking is cheap.
            _ = sawResponse; _ = sawFailure
        }
        return found.flatMap(URL.init(string:))
    }
}

/// Actual title logo, slightly larger than the title text,
/// never focusable; renders nothing (no reserved space)
/// when the show has no logo.
///
/// Clearlogo artwork usually carries wide transparent
/// margins (verified 2026-12-19, Joshiraku: 800x310 image,
/// artwork only the middle 540px), and a maxWidth frame
/// centres the letterboxed image inside the full width, so
/// both together left big empty gaps either side of the
/// logo. The image is therefore downloaded, trimmed to its
/// alpha bounding box, and laid out at its real aspect
/// ratio with an exact frame: no reserved width, the title
/// sits right beside the artwork.
struct AnimeLogoView: View {
    let url: URL?
    var height: CGFloat = 76
    var maxWidth: CGFloat = 320
    @State private var image: UIImage?

    private static let cache = NSCache<NSURL, UIImage>()

    var body: some View {
        Group {
            if let image, image.size.height > 0 {
                let aspect = image.size.width / image.size.height
                let width = min(maxWidth, height * aspect)
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: width, height: width / aspect)
                    .shadow(color: .black.opacity(0.6), radius: 4, y: 2)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: url) { await load() }
    }

    private func load() async {
        guard let url else { image = nil; return }
        if let hit = Self.cache.object(forKey: url as NSURL) {
            image = hit
            return
        }
        guard FeatureNet.isPublicHTTPS(url) else { return }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = await FeatureNet.fetch(
                request, maxBytes: 5_000_000),
              (200..<300).contains(response.statusCode),
              Self.dimensionsAreSane(data),
              let loaded = UIImage(data: data) else { return }
        let trimmed = await Task.detached(priority: .userInitiated) {
            Self.trimTransparentMargins(loaded)
        }.value
        Self.cache.setObject(trimmed, forKey: url as NSURL)
        if !Task.isCancelled { image = trimmed }
    }

    /// Reject decompression bombs before decoding: the byte
    /// cap alone does not bound pixel dimensions, and trimming
    /// allocates width x height x 4 bytes.
    private static func dimensionsAreSane(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as NSDictionary?,
              let width = (properties[kCGImagePropertyPixelWidth]
                           as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight]
                            as? NSNumber)?.intValue else { return false }
        return width > 0 && height > 0 && width <= 4096 && height <= 4096
            && width * height <= 16_000_000
    }

    /// Crop away fully transparent margins (alpha bounding
    /// box, keeping a 2px breathing edge). Logos without an
    /// alpha channel, or fully opaque / fully transparent
    /// ones, come back unchanged.
    private static func trimTransparentMargins(_ image: UIImage) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let width = cg.width
        let height = cg.height
        guard width > 0, height > 0,
              let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data else { return image }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = pixels.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = y * width * 4
            for x in 0..<width where bytes[row + x * 4 + 3] > 8 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return image }
        let pad = 2
        let rect = CGRect(
            x: max(0, minX - pad), y: max(0, minY - pad),
            width: min(width, maxX + pad + 1) - max(0, minX - pad),
            height: min(height, maxY + pad + 1) - max(0, minY - pad))
        guard rect.width < CGFloat(width) || rect.height < CGFloat(height),
              let cropped = cg.cropping(to: rect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale,
                       orientation: image.imageOrientation)
    }
}

// MARK: - External subtitles (srt / ass / vtt parsing)

struct SubtitleCue: Equatable {
    let start: Double
    let end: Double
    let text: String
}

enum SubtitleParser {
    /// Hard caps so a hostile subtitle file cannot exhaust
    /// memory or stall the overlay with millions of cues.
    static let maxInputCharacters = 5_000_000
    static let maxCues = 30_000

    static func parse(_ raw: String) -> [SubtitleCue] {
        guard raw.count <= maxInputCharacters else { return [] }
        if raw.contains("[Events]") || raw.contains("Dialogue:") {
            return parseASS(raw)
        }
        return parseSRT(raw)
    }

    static func decode(_ data: Data) -> String? {
        // Chinese subtitle packs are often GB18030 / Big5 encoded.
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.big5.rawValue)))
        for encoding in [String.Encoding.utf8, gb, big5, .shiftJIS, .isoLatin1] {
            if let s = String(data: data, encoding: encoding),
               !s.contains("\u{FFFD}") { return s }
        }
        return String(data: data, encoding: .utf8)
    }

    private static func time(_ s: String) -> Double? {
        let cleaned = s.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ":").map(String.init)
        guard parts.count >= 2, let sec = Double(parts[parts.count - 1]),
              let min = Double(parts[parts.count - 2]) else { return nil }
        var total = min * 60 + sec
        if parts.count >= 3, let hour = Double(parts[parts.count - 3]) {
            total += hour * 3600
        }
        return total
    }

    private static func stripTags(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var skip: Character? = nil
        for ch in s.prefix(10000) {
            if let close = skip {
                if ch == close { skip = nil }
            } else if ch == "<" { skip = ">" }
            else if ch == "{" { skip = "}" }
            else { out.append(ch) }
        }
        return out.replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseSRT(_ raw: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let blocks = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n").map(String.init)
            guard let timeIndex = lines.firstIndex(where: { $0.contains("-->") })
            else { continue }
            let sides = lines[timeIndex].components(separatedBy: "-->")
            guard sides.count == 2,
                  let start = time(sides[0]),
                  let end = time(String(sides[1].split(separator: " ").first ?? ""))
            else { continue }
            // dropFirst, not lines[(timeIndex + 1)...]: a block
            // whose last line is the time line made that range
            // start past the end and trapped (app to desktop).
            let text = stripTags(
                lines.dropFirst(timeIndex + 1).joined(separator: "\n"))
            if !text.isEmpty, start.isFinite, end.isFinite,
               start >= 0, end >= start, end < 24 * 3600 {
                cues.append(SubtitleCue(start: start, end: end, text: text))
                if cues.count >= maxCues { break }
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func parseASS(_ raw: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var startIdx = 1, endIdx = 2, textIdx = 9
        for line in raw.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n").map(String.init) {
            if line.hasPrefix("Format:") {
                let cols = line.dropFirst("Format:".count)
                    .split(separator: ",").map {
                        $0.trimmingCharacters(in: .whitespaces).lowercased()
                    }
                if let i = cols.firstIndex(of: "start") { startIdx = i }
                if let i = cols.firstIndex(of: "end") { endIdx = i }
                if let i = cols.firstIndex(of: "text") { textIdx = i }
                continue
            }
            guard line.hasPrefix("Dialogue:") else { continue }
            let fields = line.dropFirst("Dialogue:".count)
                .split(separator: ",", maxSplits: max(textIdx, 9),
                       omittingEmptySubsequences: false).map(String.init)
            guard fields.count > max(startIdx, endIdx, textIdx),
                  let start = time(fields[startIdx]),
                  let end = time(fields[endIdx]) else { continue }
            let text = stripTags(fields[textIdx])
            if !text.isEmpty, start.isFinite, end.isFinite,
               start >= 0, end >= start, end < 24 * 3600 {
                cues.append(SubtitleCue(start: start, end: end, text: text))
                if cues.count >= maxCues { break }
            }
        }
        return cues.sorted { $0.start < $1.start }
    }
}

// MARK: - Jimaku (Japanese subtitles, optional free API key)

enum Jimaku {
    struct Entry: Identifiable {
        let id: Int
        let name: String
    }
    struct FileItem: Identifiable {
        let name: String
        let url: String
        var id: String { url + name }
    }

    private static let service = "com.suzuhana.tv.jimaku"

    static var apiKey: String? {
        get {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: "apiKey",
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                  let data = item as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: "apiKey",
            ]
            SecItemDelete(query as CFDictionary)
            guard let newValue, !newValue.isEmpty,
                  let data = newValue.data(using: .utf8) else { return }
            var attrs = query
            attrs[kSecValueData as String] = data
            SecItemAdd(attrs as CFDictionary, nil)
        }
    }

    /// The API key is only ever sent to jimaku.cc itself
    /// (including subdomains). File URLs returned by the API
    /// may point at a CDN: those are fetched over public HTTPS
    /// WITHOUT the key, and redirects leaving jimaku.cc have
    /// the Authorization header stripped by FeatureNet.
    private static let credentialHosts = ["jimaku.cc"]

    private static func request(_ path: String) async -> Any? {
        guard let key = apiKey, let url = URL(string: "https://jimaku.cc\(path)")
        else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(key, forHTTPHeaderField: "Authorization")
        guard let (data, resp) = await FeatureNet.fetch(
                req, maxBytes: 2_000_000,
                credentialHosts: credentialHosts),
              resp.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func search(_ query: String) async -> [Entry] {
        guard let list = await request(
            "/api/entries/search?query=\(FeatureNet.enc(query))") as? [[String: Any]]
        else { return [] }
        return list.compactMap { raw in
            guard let id = raw["id"] as? Int else { return nil }
            let name = (raw["japanese_name"] as? String)
                ?? (raw["english_name"] as? String)
                ?? (raw["name"] as? String) ?? "\(id)"
            return Entry(id: id, name: name)
        }
    }

    static func files(entryId: Int, episode: Int) async -> [FileItem] {
        guard let list = await request(
            "/api/entries/\(entryId)/files?episode=\(episode)") as? [[String: Any]]
        else { return [] }
        return list.compactMap { raw in
            guard let name = raw["name"] as? String,
                  let url = raw["url"] as? String else { return nil }
            return FileItem(name: name, url: url)
        }
    }

    static func download(_ file: FileItem) async -> String? {
        let full = file.url.hasPrefix("http")
            ? file.url : "https://jimaku.cc\(file.url)"
        guard let url = URL(string: full),
              FeatureNet.isPublicHTTPS(url),
              let host = url.host else { return nil }
        // Refuse hosts resolving into the LAN, even when the
        // API response (or a compromised mirror) suggests one.
        let publicHost = await Task.detached(priority: .userInitiated) {
            FeatureNet.resolvesToPublicHTTPS(url)
        }.value
        guard publicHost else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        if let key = apiKey,
           FeatureNet.host(host, isWithin: credentialHosts) {
            req.setValue(key, forHTTPHeaderField: "Authorization")
        }
        guard let (data, resp) = await FeatureNet.fetch(
                req, maxBytes: 5_000_000,
                credentialHosts: credentialHosts),
              resp.statusCode == 200 else { return nil }
        return SubtitleParser.decode(data)
    }
}


// MARK: - ASSRT (Chinese subtitles, free token)
//
// api.assrt.net/v1: GET /sub/search?token=…&q=… and
// GET /sub/detail?token=…&id=… . Free accounts are rate-limited
// (about 5 requests/minute), so searches try the show title
// first and only fall back to variants when empty, and API
// error codes are surfaced instead of failing silently.
// Detail returns a file list; packs are usually zip (extracted
// locally) and occasionally rar (reported, not extracted).

enum ASSRT {
    struct Entry: Identifiable {
        let id: Int
        let name: String
        let language: String
    }
    struct FileItem: Identifiable {
        let name: String
        let url: String
        var id: String { url + name }
    }

    private static let service = "com.suzuhana.tv.assrt"

    /// Serialises the free-quota pacing. Each caller reserves
    /// the next 12-second slot before suspending, so concurrent
    /// searches queue instead of all reading the same
    /// last-request time and firing together (the old static
    /// Date was also a data race).
    private actor Pacer {
        private var nextSlot = Date.distantPast
        func waitTurn() async {
            let now = Date()
            let slot = max(now, nextSlot)
            nextSlot = slot.addingTimeInterval(12)
            let delay = slot.timeIntervalSince(now)
            if delay > 0 {
                try? await Task.sleep(
                    nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }
    private static let pacer = Pacer()

    static var token: String? {
        get {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: "token",
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                  let data = item as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: "token",
            ]
            SecItemDelete(query as CFDictionary)
            guard let newValue, !newValue.isEmpty,
                  let data = newValue.data(using: .utf8) else { return }
            var attrs = query
            attrs[kSecValueData as String] = data
            SecItemAdd(attrs as CFDictionary, nil)
        }
    }

    /// One API call with client-side pacing for the free quota.
    private static func request(_ path: String) async -> ([String: Any]?, String?) {
        guard let token else { return (nil, L.t("assrtNoToken")) }
        await pacer.waitTurn()
        guard !Task.isCancelled else { return (nil, L.t("assrtNoResult")) }
        let sep = path.contains("?") ? "&" : "?"
        // The ASSRT API only accepts the token as a query
        // parameter; it goes solely to api.assrt.net (fixed
        // host) and redirects must stay on public HTTPS.
        guard let url = URL(string: "https://api.assrt.net/v1\(path)\(sep)token=\(FeatureNet.enc(token))")
        else { return (nil, L.t("assrtNoResult")) }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = await FeatureNet.fetch(
                req, maxBytes: 2_000_000)
        else { return (nil, L.t("assrtNoResult")) }
        let code = resp.statusCode
        if code == 429 { return (nil, "ASSRT: HTTP 429") }
        guard let obj = (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any] else {
            return (nil, "ASSRT: HTTP \(code)")
        }
        // status 0 = ok; 20001 invalid token, others quota/limit.
        if let status = (obj["status"] as? NSNumber)?.intValue, status != 0 {
            return (nil, "ASSRT: \(status)")
        }
        return (obj, nil)
    }

    private static func subs(_ obj: [String: Any]) -> [[String: Any]] {
        if let sub = obj["sub"] as? [String: Any],
           let list = sub["subs"] as? [[String: Any]] { return list }
        if let list = obj["subs"] as? [[String: Any]] { return list }
        return []
    }

    static func search(_ query: String) async -> ([Entry], String?) {
        let (obj, error) = await request(
            "/sub/search?q=\(FeatureNet.enc(query))&cnt=20")
        guard let obj else { return ([], error) }
        let entries = subs(obj).compactMap { raw -> Entry? in
            guard let id = (raw["id"] as? NSNumber)?.intValue else { return nil }
            let name = (raw["native_name"] as? String)
                ?? (raw["videoname"] as? String)
                ?? (raw["title"] as? String) ?? "\(id)"
            var language = ""
            if let lang = raw["lang"] as? [String: Any] {
                language = (lang["desc"] as? String) ?? ""
            }
            return Entry(id: id, name: name, language: language)
        }
        return (entries, entries.isEmpty ? L.t("assrtNoResult") : nil)
    }

    static func files(entryId: Int) async -> ([FileItem], String?) {
        let (obj, error) = await request("/sub/detail?id=\(entryId)")
        guard let obj else { return ([], error) }
        var out: [FileItem] = []
        for raw in subs(obj) {
            if let list = raw["filelist"] as? [[String: Any]] {
                for f in list {
                    if let name = (f["f"] as? String) ?? (f["filename"] as? String),
                       let url = f["url"] as? String {
                        out.append(FileItem(name: name, url: url))
                    }
                }
            }
            if out.isEmpty, let url = raw["url"] as? String {
                let name = (raw["filename"] as? String)
                    ?? (raw["native_name"] as? String) ?? "subtitle.zip"
                out.append(FileItem(name: name, url: url))
            }
        }
        return (out, out.isEmpty ? L.t("assrtNoResult") : nil)
    }

    static func download(_ file: FileItem) async -> Data? {
        // File URLs come from the API response: public HTTPS
        // only, no LAN targets, bounded body (subtitle packs).
        guard let url = URL(string: file.url),
              FeatureNet.isPublicHTTPS(url) else { return nil }
        let publicHost = await Task.detached(priority: .userInitiated) {
            FeatureNet.resolvesToPublicHTTPS(url)
        }.value
        guard publicHost else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = await FeatureNet.fetch(
                req, maxBytes: 25_000_000),
              resp.statusCode == 200 else { return nil }
        return data
    }
}

// MARK: - Minimal zip reader (stored + deflate)
//
// Subtitle packs from ASSRT are zip archives of srt/ass files.
// No third-party unzip library: parse the central directory and
// inflate with the system Compression framework (raw DEFLATE).

enum ZipReader {
    struct Entry {
        let name: String
        let data: Data
    }

    static func isZip(_ data: Data) -> Bool {
        data.count > 4 && data[0] == 0x50 && data[1] == 0x4B
    }
    static func isRar(_ data: Data) -> Bool {
        data.count > 4 && data[0] == 0x52 && data[1] == 0x61
            && data[2] == 0x72 && data[3] == 0x21
    }

    /// Total uncompressed cap across the whole pack, plus
    /// per-entry and entry-count caps. Declared sizes are
    /// checked before anything is inflated, so a zip bomb is
    /// rejected from its central directory alone. Only
    /// subtitle files are extracted at all.
    static let maxTotalUncompressed = 20_000_000
    static let maxEntryUncompressed = 5_000_000
    static let maxEntries = 200

    static func entries(_ data: Data) -> [Entry] {
        guard data.count <= 25_000_000 else { return [] }
        let bytes = [UInt8](data)
        func u16(_ i: Int) -> Int {
            i >= 0 && i + 1 < bytes.count
                ? Int(bytes[i]) | Int(bytes[i + 1]) << 8 : 0
        }
        func u32(_ i: Int) -> Int {
            i >= 0 && i + 3 < bytes.count
                ? Int(bytes[i]) | Int(bytes[i + 1]) << 8
                    | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24 : 0
        }
        // Find End Of Central Directory (signature PK\x05\x06).
        var eocd = -1
        var i = max(0, bytes.count - 22 - 65536)
        while i + 22 <= bytes.count {
            if bytes[i] == 0x50 && bytes[i + 1] == 0x4B
                && bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06 {
                eocd = i
            }
            i += 1
        }
        guard eocd >= 0 else { return [] }
        let count = u16(eocd + 10)
        guard count <= maxEntries else { return [] }
        var offset = u32(eocd + 16)
        var out: [Entry] = []
        var totalUncompressed = 0
        for _ in 0..<count {
            guard offset >= 0, offset + 46 <= bytes.count,
                  bytes[offset] == 0x50, bytes[offset + 1] == 0x4B,
                  bytes[offset + 2] == 0x01, bytes[offset + 3] == 0x02
            else { return [] }
            let method = u16(offset + 10)
            let compressedSize = u32(offset + 20)
            let uncompressedSize = u32(offset + 24)
            let nameLength = u16(offset + 28)
            let extraLength = u16(offset + 30)
            let commentLength = u16(offset + 32)
            let localOffset = u32(offset + 42)
            let nameStart = offset + 46
            guard nameLength > 0, nameLength <= 1024,
                  nameStart + nameLength <= bytes.count else { return [] }
            let nameData = Data(bytes[nameStart..<(nameStart + nameLength)])
            let name = SubtitleParser.decode(nameData) ?? ""
            offset = nameStart + nameLength + extraLength + commentLength
            guard offset <= bytes.count else { return [] }
            if name.hasSuffix("/") { continue }
            let lower = name.lowercased()
            guard lower.hasSuffix(".srt") || lower.hasSuffix(".ass")
                    || lower.hasSuffix(".vtt") || lower.hasSuffix(".ssa")
            else { continue }
            // Zip64 sentinel sizes (0xFFFFFFFF) exceed these caps
            // and are rejected here rather than misread.
            guard uncompressedSize <= maxEntryUncompressed,
                  compressedSize <= data.count else { return [] }
            totalUncompressed += uncompressedSize
            guard totalUncompressed <= maxTotalUncompressed else {
                return []
            }
            // Local header: skip to the compressed payload.
            guard localOffset >= 0, localOffset + 30 <= bytes.count,
                  bytes[localOffset] == 0x50, bytes[localOffset + 1] == 0x4B,
                  bytes[localOffset + 2] == 0x03,
                  bytes[localOffset + 3] == 0x04
            else { return [] }
            let localName = u16(localOffset + 26)
            let localExtra = u16(localOffset + 28)
            let payloadStart = localOffset + 30 + localName + localExtra
            guard payloadStart >= 0,
                  payloadStart + compressedSize <= bytes.count
            else { return [] }
            let payload = Data(bytes[payloadStart..<(payloadStart + compressedSize)])
            let content: Data?
            if method == 0 {
                content = compressedSize == uncompressedSize ? payload : nil
            } else if method == 8, uncompressedSize > 0 {
                var buffer = Data(count: uncompressedSize)
                let written = buffer.withUnsafeMutableBytes { dst -> Int in
                    guard let dstBase = dst.baseAddress else { return 0 }
                    return payload.withUnsafeBytes { src -> Int in
                        guard let srcBase = src.baseAddress else { return 0 }
                        return compression_decode_buffer(
                            dstBase.assumingMemoryBound(to: UInt8.self),
                            uncompressedSize,
                            srcBase.assumingMemoryBound(to: UInt8.self),
                            payload.count, nil, COMPRESSION_ZLIB)
                    }
                }
                content = written == uncompressedSize ? buffer : nil
            } else {
                content = nil
            }
            guard let content else { return [] }
            out.append(Entry(name: name, data: content))
        }
        return out
    }
}

// MARK: - Player subtitle sheet (dual tracks + ASSRT + Jimaku)
//
// Opened from the UIKit transport-bar button, same architecture
// as the danmaku settings / download task sheets. Primary track
// is Chinese (ASSRT), secondary is Japanese (Jimaku); each has
// its own switch, size and time offset, and both follow the
// shared Simplified/Traditional conversion. There is no LAN
// upload server: subtitles come only from the ASSRT / Jimaku
// APIs.

enum SubtitleTrack {
    case primary, secondary
}

/// One subtitle track's controls, shared by the player
/// subtitle sheet and the playback settings page: 開／關 row,
/// then size and time offset each on a single −／value／＋
/// line (offset also has a reset button on the same line).
struct SubtitleTrackControls: View {
    let showTitle: String
    @Binding var enabled: Bool
    @Binding var fontSize: Double
    @Binding var offset: Double
    let minSize: Double
    let maxSize: Double

    var body: some View {
        OnOffRow(title: showTitle, isOn: $enabled)
        ValueAdjustRow(
            title: L.t("danmakuSize"),
            valueText: "\(Int(fontSize))",
            decreaseLabel: L.t("decrease"),
            increaseLabel: L.t("increase"),
            canDecrease: fontSize > minSize,
            canIncrease: fontSize < maxSize,
            onDecrease: { fontSize = max(minSize, fontSize - 4) },
            onIncrease: { fontSize = min(maxSize, fontSize + 4) })
        ValueAdjustRow(
            title: L.t("subtitleOffset"),
            valueText: String(format: "%+.1fs", offset),
            decreaseLabel: L.t("subtitleOffsetEarlier"),
            increaseLabel: L.t("subtitleOffsetLater"),
            canDecrease: offset > -30,
            canIncrease: offset < 30,
            resetLabel: L.t("subtitleOffsetReset"),
            onDecrease: { offset = max(-30, offset - 0.1) },
            onIncrease: { offset = min(30, offset + 0.1) },
            onReset: { offset = 0 })
    }
}

struct PlayerSubtitleView: View {
    let showTitle: String
    let japaneseTitle: String
    let episode: Int
    var animeId = 0
    var aliasTitles: [String] = []
    let primaryCount: Int
    let secondaryCount: Int
    let aiStatus: String
    let onLoad: (SubtitleTrack, [SubtitleCue], String) -> Void
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss
    @State private var status = ""
    @State private var entries: [Jimaku.Entry] = []
    @State private var files: [Jimaku.FileItem] = []
    @State private var assrtEntries: [ASSRT.Entry] = []
    @State private var assrtFiles: [ASSRT.FileItem] = []
    @State private var packFiles: [(name: String, cues: [SubtitleCue])] = []
    @State private var busy = false
    @State private var keyword = ""
    @State private var searchedKeyword = ""
    @State private var confirmClearSavedName = false
    @State private var tmdbKeyInput = ""
    @State private var fanartKeyInput = ""
    @State private var logoStatus = ""

    /// Aliases de-duplicated, without repeating the main title.
    private var dedupedAliases: [String] {
        dedupedAliasTitles(aliasTitles, excluding: [showTitle])
    }


    private var conversionBinding: Binding<DanmakuTextConversion> {
        Binding(get: { store.resolvedSubtitleConversion },
                set: { store.subtitleConversion = $0 })
    }

    var body: some View {
        List {
            Section {
                Text(L.t("externalSubtitle")).font(.largeTitle.bold())
            }
            // Search first, like danmaku re-matching: type a
            // name or tap any known wording of this title, then
            // search Chinese (ASSRT) or Japanese (Jimaku). The
            // wording is saved per anime across relaunches.
            Section(L.t("subtitleSearch")) {
                TextField(L.t("subtitleSearchHint"), text: $keyword)
                Button(L.t("subtitleSearchBoth")) {
                    saveKeyword()
                    Task { await searchASSRT() }
                }
                .disabled(busy || keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                Button(L.t("jimakuSearch")) {
                    saveKeyword()
                    Task { await searchJimaku() }
                }
                .disabled(busy || keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                if busy { ProgressView() }
                if !status.isEmpty {
                    Text(status).foregroundColor(.secondary)
                }
                if let saved = store.playerSearchName(bgmId: animeId,
                                                      kind: "subtitle") {
                    Text("\(L.t("savedSearchName"))：\(saved)")
                        .foregroundColor(.secondary)
                }
                if !dedupedAliases.isEmpty {
                    Text(L.t("aliasTitles")).foregroundColor(.secondary)
                    ForEach(dedupedAliases, id: \.self) { title in
                        Button(title) {
                            keyword = title
                            saveKeyword()
                            Task { await searchASSRT() }
                        }
                        .buttonStyle(.card)
                        .disabled(busy)
                    }
                }
            }
            Section(L.t("subtitlePrimary")) {
                if primaryCount > 0 {
                    Text("\(L.t("subtitleLoaded"))：\(primaryCount) \(L.t("countUnit"))")
                        .font(.headline)
                }
                SubtitleTrackControls(
                    showTitle: L.t("subtitleShowPrimary"),
                    enabled: Binding(
                        get: { store.subtitleEnabled },
                        set: { store.subtitleEnabled = $0 }),
                    fontSize: Binding(
                        get: { store.subtitleFontSize },
                        set: { store.subtitleFontSize = $0 }),
                    offset: Binding(
                        get: { store.subtitleOffset },
                        set: { store.subtitleOffset = $0 }),
                    minSize: 24, maxSize: 72)
            }
            Section(L.t("subtitleSecondary")) {
                if secondaryCount > 0 {
                    Text("\(L.t("subtitleLoaded"))：\(secondaryCount) \(L.t("countUnit"))")
                        .font(.headline)
                }
                SubtitleTrackControls(
                    showTitle: L.t("subtitleShowSecondary"),
                    enabled: Binding(
                        get: { store.secondarySubtitleEnabled },
                        set: { store.secondarySubtitleEnabled = $0 }),
                    fontSize: Binding(
                        get: { store.secondarySubtitleFontSize },
                        set: { store.secondarySubtitleFontSize = $0 }),
                    offset: Binding(
                        get: { store.secondarySubtitleOffset },
                        set: { store.secondarySubtitleOffset = $0 }),
                    minSize: 20, maxSize: 64)
            }
            Section(L.t("subtitleConversion")) {
                Text(L.t("subtitleConversion")).font(.headline)
                Picker(L.t("subtitleConversion"), selection: conversionBinding) {
                    Text(L.t("conversionNone")).tag(DanmakuTextConversion.none)
                    Text(L.t("conversionToTraditional"))
                        .tag(DanmakuTextConversion.toTraditional)
                    Text(L.t("conversionToSimplified"))
                        .tag(DanmakuTextConversion.toSimplified)
                }
                .pickerStyle(.segmented)
            }
            Section("ASSRT") {
                if ASSRT.token == nil {
                    Text(L.t("assrtNoToken")).foregroundColor(.secondary)
                } else {
                    ForEach(assrtEntries) { entry in
                        Button(entry.language.isEmpty
                               ? entry.name : "\(entry.name)（\(entry.language)）") {
                            Task { await loadASSRTFiles(entry) }
                        }
                        .buttonStyle(.card)
                        .disabled(busy)
                    }
                    if !assrtFiles.isEmpty {
                        Text(L.t("assrtPickFile")).foregroundColor(.secondary)
                    }
                    ForEach(assrtFiles) { file in
                        Button(file.name) {
                            Task { await downloadASSRT(file) }
                        }
                        .buttonStyle(.card)
                        .disabled(busy)
                    }
                    if !packFiles.isEmpty {
                        Text(L.t("assrtPickFile")).foregroundColor(.secondary)
                    }
                    ForEach(Array(packFiles.enumerated()), id: \.offset) { _, pack in
                        Button(pack.name) {
                            load(.primary, pack.cues, pack.name)
                        }
                        .buttonStyle(.card)
                        .disabled(busy)
                    }
                }
            }
            Section("Jimaku") {
                if Jimaku.apiKey == nil {
                    Text(L.t("jimakuNoKey")).foregroundColor(.secondary)
                } else {
                    ForEach(entries) { entry in
                        Button(entry.name) {
                            Task { await loadFiles(entry) }
                        }
                        .buttonStyle(.card)
                        .disabled(busy)
                    }
                    ForEach(files) { file in
                        Button(file.name) {
                            Task { await downloadJimaku(file) }
                        }
                        .buttonStyle(.card)
                        .disabled(busy)
                    }
                }
            }
            Section(L.t("titleLogo")) {
                Text(L.t("titleLogoHint")).foregroundColor(.secondary)
                if AnimeLogo.tmdbKey != nil {
                    Text("TMDB: \(L.t("ruleLoggedIn"))").foregroundColor(.secondary)
                    Button(L.t("delete"), role: .destructive) {
                        AnimeLogo.tmdbKey = nil; logoStatus = ""
                    }
                }
                SecureField("TMDB API Key", text: $tmdbKeyInput)
                Button(L.t("save")) {
                    let v = tmdbKeyInput.trimmingCharacters(in: .whitespaces)
                    if !v.isEmpty { AnimeLogo.tmdbKey = v; tmdbKeyInput = ""; logoStatus = L.t("save") }
                }.disabled(tmdbKeyInput.trimmingCharacters(in: .whitespaces).isEmpty)
                if AnimeLogo.fanartKey != nil {
                    Text("fanart.tv: \(L.t("ruleLoggedIn"))").foregroundColor(.secondary)
                    Button(L.t("delete"), role: .destructive) {
                        AnimeLogo.fanartKey = nil; logoStatus = ""
                    }
                }
                SecureField("fanart.tv API Key", text: $fanartKeyInput)
                Button(L.t("save")) {
                    let v = fanartKeyInput.trimmingCharacters(in: .whitespaces)
                    if !v.isEmpty { AnimeLogo.fanartKey = v; fanartKeyInput = ""; logoStatus = L.t("save") }
                }.disabled(fanartKeyInput.trimmingCharacters(in: .whitespaces).isEmpty)
                if !logoStatus.isEmpty { Text(logoStatus).foregroundColor(.secondary) }
            }
            Section(L.t("aiSubtitle")) {
                OnOffRow(title: L.t("aiSubtitleEnabled"),
                         isOn: Binding(
                            get: { store.aiSubtitleEnabled },
                            set: { store.aiSubtitleEnabled = $0 }))
                Text(L.t("aiSubtitleHint")).foregroundColor(.secondary)
                if store.aiSubtitleEnabled {
                    Text(aiStatus.isEmpty
                         ? AISubtitles.availabilityReport() : aiStatus)
                        .foregroundColor(.secondary)
                }
            }
            // Destructive actions in their own group at the
            // bottom, away from everyday controls, with a
            // confirmation before anything is cleared.
            if store.playerSearchName(bgmId: animeId,
                                      kind: "subtitle") != nil {
                Section(SuzuhanaUIText.dangerZone) {
                    Button(L.t("clearSavedSearchName"),
                           role: .destructive) {
                        confirmClearSavedName = true
                    }
                }
            }
            Section {
                Button(L.t("close")) { dismiss() }
            }
        }
        .confirmationDialog(L.t("clearSavedSearchName"),
                            isPresented: $confirmClearSavedName,
                            titleVisibility: .visible) {
            Button(L.t("clearSavedSearchName"), role: .destructive) {
                store.setPlayerSearchName(nil, bgmId: animeId,
                                          kind: "subtitle")
            }
            Button(L.t("cancel"), role: .cancel) {}
        } message: {
            Text(SuzuhanaUIText.clearSavedNameConfirm)
        }
        .toolbar(.hidden, for: .navigationBar) // no floating grey title overlay
        .onAppear {
            if keyword.isEmpty {
                keyword = store.playerSearchName(bgmId: animeId,
                                                 kind: "subtitle")
                    ?? showTitle
                if ASSRT.token != nil, !keyword.isEmpty {
                    Task { await searchASSRT() }
                }
            }
        }
    }

    private func load(_ track: SubtitleTrack, _ cues: [SubtitleCue],
                      _ name: String) {
        onLoad(track, cues, name)
        status = "\(L.t("subtitleLoaded"))：\(name)（\(cues.count) \(L.t("countUnit"))）"
    }

    // ASSRT: Chinese primary track. Title variants are tried in
    // order (show title, simplified, Japanese) but pacing inside
    // ASSRT.request keeps the free quota; episode number is used
    // to rank pack files, the user still picks the exact file.
    private func saveKeyword() {
        store.setPlayerSearchName(keyword, bgmId: animeId,
                                  kind: "subtitle")
    }

    private func searchASSRT() async {
        let query = keyword.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }
        if ASSRT.token == nil {
            status = L.t("assrtNoToken")
            return
        }
        busy = true
        defer { busy = false }
        assrtFiles = []
        packFiles = []
        searchedKeyword = query
        var (found, error) = await ASSRT.search(query)
        if found.isEmpty {
            let simplified = TitleVariants.simplified(query)
            if simplified != query {
                (found, error) = await ASSRT.search(simplified)
            }
        }
        assrtEntries = found
        status = found.isEmpty ? (error ?? L.t("assrtNoResult")) : ""
    }

    private func loadASSRTFiles(_ entry: ASSRT.Entry) async {
        busy = true
        defer { busy = false }
        packFiles = []
        let (found, error) = await ASSRT.files(entryId: entry.id)
        assrtFiles = found
        status = found.isEmpty ? (error ?? L.t("assrtNoResult")) : ""
    }

    private func downloadASSRT(_ file: ASSRT.FileItem) async {
        busy = true
        defer { busy = false }
        guard let data = await ASSRT.download(file) else {
            status = L.t("subtitleParseFail")
            return
        }
        if ZipReader.isRar(data) {
            status = L.t("assrtRarUnsupported")
            return
        }
        if ZipReader.isZip(data) {
            let subtitles = ZipReader.entries(data).filter {
                let lower = $0.name.lowercased()
                return lower.hasSuffix(".srt") || lower.hasSuffix(".ass")
                    || lower.hasSuffix(".vtt") || lower.hasSuffix(".ssa")
            }
            let parsed: [(name: String, cues: [SubtitleCue])] =
                subtitles.compactMap { entry in
                    guard let text = SubtitleParser.decode(entry.data)
                    else { return nil }
                    let cues = SubtitleParser.parse(text)
                    return cues.isEmpty ? nil : (entry.name, cues)
                }
            // Files naming this episode first.
            packFiles = parsed.sorted {
                episodeScore($0.name) > episodeScore($1.name)
            }
            if packFiles.count == 1, let only = packFiles.first {
                load(.primary, only.cues, only.name)
                packFiles = []
            } else if packFiles.isEmpty {
                status = L.t("subtitleParseFail")
            } else {
                status = L.t("assrtPickFile")
            }
            return
        }
        guard let text = SubtitleParser.decode(data) else {
            status = L.t("subtitleParseFail")
            return
        }
        let cues = SubtitleParser.parse(text)
        if cues.isEmpty {
            status = L.t("subtitleParseFail")
        } else {
            load(.primary, cues, file.name)
        }
    }

    private func episodeScore(_ name: String) -> Int {
        guard episode > 0 else { return 0 }
        let padded = String(format: "%02d", episode)
        var score = 0
        if name.contains(padded) { score += 2 }
        if name.contains("\(episode)") { score += 1 }
        if name.contains("第\(episode)") || name.contains("\(episode)話")
            || name.contains("\(episode)话") || name.contains("\(episode)集") {
            score += 3
        }
        return score
    }

    private func searchJimaku() async {
        let query = keyword.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }
        if Jimaku.apiKey == nil {
            status = L.t("jimakuNoKey")
            return
        }
        busy = true
        defer { busy = false }
        files = []
        searchedKeyword = query
        entries = await Jimaku.search(query)
        if entries.isEmpty && !japaneseTitle.isEmpty
            && query != japaneseTitle {
            entries = await Jimaku.search(japaneseTitle)
        }
        status = entries.isEmpty ? L.t("noDanmakuMatch") : ""
    }

    private func loadFiles(_ entry: Jimaku.Entry) async {
        busy = true
        defer { busy = false }
        files = await Jimaku.files(entryId: entry.id, episode: episode)
        status = files.isEmpty ? L.t("noDanmakuMatch") : ""
    }

    private func downloadJimaku(_ file: Jimaku.FileItem) async {
        busy = true
        defer { busy = false }
        guard let text = await Jimaku.download(file) else {
            status = L.t("subtitleParseFail")
            return
        }
        let cues = SubtitleParser.parse(text)
        if cues.isEmpty {
            status = L.t("subtitleParseFail")
        } else {
            load(.secondary, cues, file.name)
        }
    }
}

// MARK: - Playback settings page (skip / speed / aspect / subtitles)

struct PlaybackSettingsView: View {
    @EnvironmentObject var store: AppStore
    @State private var jimakuKeyInput = ""
    @State private var jimakuStatus = ""
    @State private var assrtTokenInput = ""
    @State private var assrtStatus = ""
    @State private var tmdbKeyInput = ""
    @State private var fanartKeyInput = ""
    @State private var logoStatus = ""

    private var conversionBinding: Binding<DanmakuTextConversion> {
        Binding(get: { store.resolvedSubtitleConversion },
                set: { store.subtitleConversion = $0 })
    }

    var body: some View {
        List {
            Section {
                Text(L.t("playbackSettings")).font(.largeTitle.bold())
            }
            Section(L.t("skipOpeningEnding")) {
                OnOffRow(title: L.t("skipEnabled"),
                         isOn: Binding(
                            get: { store.skipEnabled },
                            set: { store.skipEnabled = $0 }))
                Text(L.t("skipHint")).foregroundColor(.secondary)
            }
            Section(L.t("playbackSpeed")) {
                Text(L.t("playbackSpeed")).font(.headline)
                Picker(L.t("playbackSpeed"), selection: Binding(
                    get: { store.playbackRate },
                    set: { store.playbackRate = $0 })) {
                    Text("0.75×").tag(0.75)
                    Text("1×").tag(1.0)
                    Text("1.25×").tag(1.25)
                    Text("1.5×").tag(1.5)
                    Text("2×").tag(2.0)
                }
                .pickerStyle(.segmented)
            }
            Section(L.t("touchBoostRate")) {
                Text(L.t("touchBoostRate")).font(.headline)
                Picker(L.t("touchBoostRate"), selection: Binding(
                    get: { store.touchBoostRate },
                    set: { store.touchBoostRate = $0 })) {
                    Text("1.25×").tag(1.25)
                    Text("1.5×").tag(1.5)
                    Text("2×").tag(2.0)
                    Text("2.5×").tag(2.5)
                    Text("3×").tag(3.0)
                }
                .pickerStyle(.segmented)
                Text(L.t("touchBoostHint")).foregroundColor(.secondary)
            }
            Section(L.t("aspectRatio")) {
                Text(L.t("aspectRatio")).font(.headline)
                Picker(L.t("aspectRatio"), selection: Binding(
                    get: { store.videoGravity },
                    set: { store.videoGravity = $0 })) {
                    Text(L.t("aspectOriginal")).tag("aspect")
                    Text(L.t("aspectFill")).tag("fill")
                    Text(L.t("aspectStretch")).tag("stretch")
                }
                .pickerStyle(.segmented)
            }
            Section(L.t("subtitlePrimary")) {
                SubtitleTrackControls(
                    showTitle: L.t("subtitleShowPrimary"),
                    enabled: Binding(
                        get: { store.subtitleEnabled },
                        set: { store.subtitleEnabled = $0 }),
                    fontSize: Binding(
                        get: { store.subtitleFontSize },
                        set: { store.subtitleFontSize = $0 }),
                    offset: Binding(
                        get: { store.subtitleOffset },
                        set: { store.subtitleOffset = $0 }),
                    minSize: 24, maxSize: 72)
            }
            Section(L.t("subtitleSecondary")) {
                SubtitleTrackControls(
                    showTitle: L.t("subtitleShowSecondary"),
                    enabled: Binding(
                        get: { store.secondarySubtitleEnabled },
                        set: { store.secondarySubtitleEnabled = $0 }),
                    fontSize: Binding(
                        get: { store.secondarySubtitleFontSize },
                        set: { store.secondarySubtitleFontSize = $0 }),
                    offset: Binding(
                        get: { store.secondarySubtitleOffset },
                        set: { store.secondarySubtitleOffset = $0 }),
                    minSize: 20, maxSize: 64)
            }
            Section(L.t("subtitleConversion")) {
                Text(L.t("subtitleConversion")).font(.headline)
                Picker(L.t("subtitleConversion"), selection: conversionBinding) {
                    Text(L.t("conversionNone")).tag(DanmakuTextConversion.none)
                    Text(L.t("conversionToTraditional"))
                        .tag(DanmakuTextConversion.toTraditional)
                    Text(L.t("conversionToSimplified"))
                        .tag(DanmakuTextConversion.toSimplified)
                }
                .pickerStyle(.segmented)
            }
            Section("ASSRT") {
                Text(L.t("assrtHint")).foregroundColor(.secondary)
                if ASSRT.token != nil {
                    Text(L.t("ruleLoggedIn")).foregroundColor(.secondary)
                    Button(L.t("delete"), role: .destructive) {
                        ASSRT.token = nil
                        assrtStatus = ""
                    }
                }
                SecureField("Token", text: $assrtTokenInput)
                Button(L.t("save")) {
                    let value = assrtTokenInput.trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty {
                        ASSRT.token = value
                        assrtTokenInput = ""
                        assrtStatus = L.t("save")
                    }
                }
                .disabled(assrtTokenInput.trimmingCharacters(in: .whitespaces).isEmpty)
                if !assrtStatus.isEmpty {
                    Text(assrtStatus).foregroundColor(.secondary)
                }
            }
            Section("Jimaku") {
                Text(L.t("jimakuHint")).foregroundColor(.secondary)
                if Jimaku.apiKey != nil {
                    Text(L.t("ruleLoggedIn")).foregroundColor(.secondary)
                    Button(L.t("delete"), role: .destructive) {
                        Jimaku.apiKey = nil
                        jimakuStatus = ""
                    }
                }
                SecureField("API Key", text: $jimakuKeyInput)
                Button(L.t("save")) {
                    let value = jimakuKeyInput.trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty {
                        Jimaku.apiKey = value
                        jimakuKeyInput = ""
                        jimakuStatus = L.t("save")
                    }
                }
                .disabled(jimakuKeyInput.trimmingCharacters(in: .whitespaces).isEmpty)
                if !jimakuStatus.isEmpty {
                    Text(jimakuStatus).foregroundColor(.secondary)
                }
            }
            Section(L.t("aiSubtitle")) {
                OnOffRow(title: L.t("aiSubtitleEnabled"),
                         isOn: Binding(
                            get: { store.aiSubtitleEnabled },
                            set: { store.aiSubtitleEnabled = $0 }))
                Text(L.t("aiSubtitleHint")).foregroundColor(.secondary)
                if store.aiSubtitleEnabled {
                    Text(AISubtitles.availabilityReport())
                        .foregroundColor(.secondary)
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar) // no floating grey title overlay
    }
}

// MARK: - Export / import favourites + history
//
// Export: the JSON is uploaded anonymously to Storage.to (same
// service as episode downloads) and shown as a QR code / link.
// That link is plaintext and public to anyone who has it, so
// exporting requires an explicit confirmation after a warning.
// Import: paste a public HTTPS link (or the JSON itself);
// private/LAN addresses are refused and the body is capped.
// Records are merged, never silently overwritten — favourites
// and watched episodes are unioned, history keeps the newest
// entry per episode, progress keeps the furthest position
// together with its duration, and per-anime update timestamps
// keep the newest value.

struct ExportData: Codable {
    var version = 2
    var exportedAt: Double
    var favourites: [BangumiItem]
    var history: [HistoryEntry]
    var watchedEpisodes: [String: [Int]]
    var progress: [String: Double]
    /// Optional so version-1 backups still decode.
    var progressDurations: [String: Double]? = nil
    var localRecordUpdated: [String: Double]? = nil
}

struct ExportImportView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var uploads: UploadStore
    @State private var exportURL = ""
    @State private var importInput = ""
    @State private var status = ""
    @State private var busy = false
    @State private var confirmExport = false

    /// Import size cap, for both pasted JSON and fetched links.
    private static let maxImportBytes = 5_000_000

    var body: some View {
        // Two separate cards so the export button / QR and
        // the import field can never be confused with each
        // other (they used to sandwich each other in one list).
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                Text(L.t("exportImport")).font(.largeTitle.bold())

                VStack(alignment: .leading, spacing: 20) {
                    Text(L.t("exportData")).font(.title2.bold())
                    Text(SuzuhanaUIText.exportCardHint)
                        .foregroundColor(.secondary)
                    Text(L.t("exportPublicWarning"))
                        .foregroundColor(.orange)
                    Text("\(L.t("collect"))：\(store.favourites.count) · \(L.t("history"))：\(store.history.count)")
                        .foregroundColor(.secondary)
                    Button(L.t("exportData")) {
                        confirmExport = true
                    }
                    .buttonStyle(.card)
                    .disabled(busy)
                    if busy { ProgressView() }
                    if !exportURL.isEmpty {
                        QRCodeView(text: exportURL)
                        Text(exportURL).foregroundColor(.secondary)
                        Text(L.t("exportHint"))
                            .foregroundColor(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(36)
                .background(
                    RoundedRectangle(cornerRadius: 24)
                        .fill(Color.white.opacity(0.08)))

                VStack(alignment: .leading, spacing: 20) {
                    Text(L.t("importData")).font(.title2.bold())
                    Text(SuzuhanaUIText.importCardHint)
                        .foregroundColor(.secondary)
                    TextField(L.t("importHint"), text: $importInput)
                    Button(L.t("import")) {
                        Task { await importData() }
                    }
                    .buttonStyle(.card)
                    .disabled(busy
                        || importInput.trimmingCharacters(
                            in: .whitespaces).isEmpty)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(36)
                .background(
                    RoundedRectangle(cornerRadius: 24)
                        .fill(Color.white.opacity(0.08)))

                if !status.isEmpty {
                    Text(status).foregroundColor(.secondary)
                }
            }
            .padding(64)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toolbar(.hidden, for: .navigationBar) // no floating grey title overlay
        .confirmationDialog(L.t("exportData"),
                            isPresented: $confirmExport,
                            titleVisibility: .visible) {
            Button(L.t("exportData")) {
                Task { await export() }
            }
            Button(L.t("cancel"), role: .cancel) {}
        } message: {
            Text(L.t("exportPublicWarning"))
        }
    }

    private func export() async {
        busy = true
        defer { busy = false }
        let data = ExportData(
            exportedAt: Date().timeIntervalSince1970,
            favourites: store.favourites,
            history: store.history,
            watchedEpisodes: store.watchedEpisodes,
            progress: store.progress,
            progressDurations: store.progressDurations,
            localRecordUpdated: store.localRecordUpdated)
        guard let json = try? JSONEncoder().encode(data) else {
            status = L.t("exportFail")
            return
        }
        do {
            let record = try await uploads.uploadData(
                json, filename: "suzuhana-backup.json",
                title: L.t("exportData"))
            exportURL = record.url
            status = L.t("exportDone")
        } catch {
            status = "\(L.t("exportFail"))：\(error.localizedDescription)"
        }
    }

    private func importData() async {
        busy = true
        defer { busy = false }
        let input = importInput.trimmingCharacters(in: .whitespacesAndNewlines)
        var jsonData: Data?
        if input.hasPrefix("{") {
            guard input.utf8.count <= Self.maxImportBytes else {
                status = L.t("importFail")
                return
            }
            jsonData = Data(input.utf8)
        } else if let url = URL(string: input) {
            // Public HTTPS only: no http, no credentials in the
            // URL, no private/loopback/link-local hosts, and no
            // hostname resolving into the LAN.
            guard FeatureNet.isPublicHTTPS(url) else {
                status = L.t("importHTTPSOnly")
                return
            }
            let publicHost = await Task.detached(priority: .userInitiated) {
                FeatureNet.resolvesToPublicHTTPS(url)
            }.value
            guard publicHost else {
                status = L.t("importHTTPSOnly")
                return
            }
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
            if let (data, response) = await FeatureNet.fetch(
                request, maxBytes: Self.maxImportBytes),
               response.statusCode == 200 {
                jsonData = data
            }
        }
        guard let jsonData,
              let imported = try? JSONDecoder().decode(ExportData.self,
                                                       from: jsonData),
              imported.favourites.count <= 5_000,
              imported.history.count <= 5_000,
              imported.watchedEpisodes.count <= 5_000,
              imported.progress.count <= 20_000 else {
            status = L.t("importFail")
            return
        }
        merge(imported)
        importInput = ""
    }

    /// Merge into local copies and assign each store property
    /// once, so persistence (didSet) runs once per property
    /// instead of once per imported record. All imported
    /// numbers are range-checked; future timestamps are clamped
    /// to now so a crafted backup cannot win every future
    /// Bangumi conflict.
    private func merge(_ imported: ExportData) {
        let now = Date().timeIntervalSince1970

        var favourites = store.favourites
        var favIds = Set(favourites.map(\.id))
        var addedFav = 0
        for item in imported.favourites
        where item.id > 0 && !favIds.contains(item.id) {
            favourites.append(item)
            favIds.insert(item.id)
            addedFav += 1
        }
        if addedFav > 0 { store.favourites = favourites }

        var historyByKey: [String: HistoryEntry] = [:]
        for entry in store.history {
            historyByKey["\(entry.item.id)|\(entry.episodeName)"] = entry
        }
        var addedHistory = 0
        for entry in imported.history
        where entry.item.id > 0
            && entry.date.timeIntervalSince1970 <= now + 7 * 24 * 3600 {
            let key = "\(entry.item.id)|\(entry.episodeName)"
            if let existing = historyByKey[key] {
                if entry.date > existing.date {
                    historyByKey[key] = entry
                }
            } else {
                historyByKey[key] = entry
                addedHistory += 1
            }
        }
        store.history = Array(historyByKey.values
            .sorted { $0.date > $1.date }.prefix(100))

        var watched = store.watchedEpisodes
        for (id, episodes) in imported.watchedEpisodes
        where (Int(id) ?? 0) > 0 {
            let valid = episodes.filter { $0 > 0 && $0 <= 10_000 }
            guard !valid.isEmpty else { continue }
            watched[id] = Array(Set(watched[id] ?? []).union(valid)
                .sorted().prefix(2_000))
        }
        store.watchedEpisodes = watched

        var progress = store.progress
        var durations = store.progressDurations
        let importedDurations = imported.progressDurations ?? [:]
        for (key, seconds) in imported.progress
        where seconds.isFinite && seconds >= 0 && seconds < 24 * 3600 {
            if seconds > (progress[key] ?? 0) {
                progress[key] = seconds
                if let duration = importedDurations[key],
                   duration.isFinite, duration > 0,
                   duration < 24 * 3600 {
                    durations[key] = duration
                }
            } else if durations[key] == nil,
                      let duration = importedDurations[key],
                      duration.isFinite, duration > 0,
                      duration < 24 * 3600 {
                durations[key] = duration
            }
        }
        // Durations for keys whose progress was already local.
        for (key, duration) in importedDurations
        where durations[key] == nil && progress[key] != nil
            && duration.isFinite && duration > 0 && duration < 24 * 3600 {
            durations[key] = duration
        }
        store.progress = progress
        store.progressDurations = durations

        if let timestamps = imported.localRecordUpdated {
            var updated = store.localRecordUpdated
            for (id, stamp) in timestamps
            where (Int(id) ?? 0) > 0 && stamp.isFinite && stamp > 0 {
                let clamped = min(stamp, now)
                if clamped > (updated[id] ?? 0) {
                    updated[id] = clamped
                }
            }
            store.localRecordUpdated = updated
        }

        status = "\(L.t("importDone"))：\(L.t("collect")) +\(addedFav) · \(L.t("history")) +\(addedHistory)"
    }
}
