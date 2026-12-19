import SwiftUI
import UIKit
import Security
import Network
import Darwin
import Compression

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

enum AniSkip {
    private static var cache: [String: Int] {
        get {
            (UserDefaults.standard.dictionary(forKey: "malIdCache") as? [String: Int]) ?? [:]
        }
        set { UserDefaults.standard.set(newValue, forKey: "malIdCache") }
    }

    static func malId(bgmId: Int, japaneseTitle: String,
                      showTitle: String) async -> Int? {
        let key = "\(bgmId)"
        if bgmId > 0, let cached = cache[key] { return cached > 0 ? cached : nil }
        let query = japaneseTitle.isEmpty ? showTitle : japaneseTitle
        var found: Int?
        // Kitsu -> ani.zip mappings.
        if let obj = await Net.json(
            "https://kitsu.io/api/edge/anime?filter%5Btext%5D=\(Net.enc(query))&page%5Blimit%5D=5",
            headers: ["Accept": "application/vnd.api+json"]) as? [String: Any],
           let data = obj["data"] as? [[String: Any]], !data.isEmpty {
            let pick = data.first { entry in
                let titles = (entry["attributes"] as? [String: Any])?["titles"]
                    as? [String: Any]
                return (titles?["ja_jp"] as? String) == query
                    || (titles?["en_jp"] as? String) == query
            } ?? data[0]
            if let kitsuId = pick["id"] as? String,
               let map = await Net.json(
                "https://api.ani.zip/mappings?kitsu_id=\(kitsuId)") as? [String: Any],
               let mappings = map["mappings"] as? [String: Any] {
                if let mal = mappings["mal_id"] as? Int { found = mal }
                else if let mal = (mappings["mal_id"] as? String).flatMap(Int.init) {
                    found = mal
                }
            }
        }
        // Fallback: Jikan (MyAnimeList) title search.
        if found == nil,
           let obj = await Net.json(
            "https://api.jikan.moe/v4/anime?q=\(Net.enc(query))&limit=5")
            as? [String: Any],
           let data = obj["data"] as? [[String: Any]], !data.isEmpty {
            let pick = data.first {
                ($0["title_japanese"] as? String) == query
            } ?? data[0]
            found = pick["mal_id"] as? Int
        }
        if bgmId > 0 {
            var c = cache
            c[key] = found ?? 0
            cache = c
        }
        return found
    }

    static func skipTimes(malId: Int, episode: Int) async -> [SkipInterval] {
        let url = "https://api.aniskip.com/v2/skip-times/\(malId)/\(episode)"
            + "?types%5B%5D=op&types%5B%5D=ed"
            + "&types%5B%5D=mixed-op&types%5B%5D=mixed-ed&episodeLength=0"
        guard let obj = await Net.json(url) as? [String: Any],
              (obj["found"] as? Bool) == true,
              let results = obj["results"] as? [[String: Any]] else { return [] }
        return results.compactMap { r in
            guard let interval = r["interval"] as? [String: Any],
                  let start = (interval["startTime"] as? NSNumber)?.doubleValue,
                  let end = (interval["endTime"] as? NSNumber)?.doubleValue,
                  end > start else { return nil }
            let type = r["skipType"] as? String ?? ""
            return SkipInterval(
                start: start, end: end,
                isOpening: type.contains("op"),
                episodeLength: (r["episodeLength"] as? NSNumber)?.doubleValue ?? 0)
        }.sorted { $0.start < $1.start }
    }

    static func fetch(bgmId: Int, japaneseTitle: String, showTitle: String,
                      episode: Int) async -> [SkipInterval] {
        guard episode > 0,
              let mal = await malId(bgmId: bgmId,
                                    japaneseTitle: japaneseTitle,
                                    showTitle: showTitle) else { return [] }
        return await skipTimes(malId: mal, episode: episode)
    }
}

// MARK: - Title logo (clearlogo)
//
// Free, no key: title -> Kitsu -> api.ani.zip/mappings ->
// images[Clearlogo] (TVDB artwork republished by ani.zip;
// verified live 2026-12-19, Frieren). ani.zip carries one
// logo with no language tag (usually the Japanese logo).
// AniList/Kitsu/Bangumi themselves have cover/banner only,
// no clearlogo. Language-specific logos need a key:
// TMDB /tv/{id}/images logos carry iso_639_1, fanart.tv
// hdtvlogo carries lang; both keys are free but personal,
// so they are optional settings stored in the Keychain.
// With a key, the logo follows the app language
// (zh -> en -> ja, en -> ja -> zh, ja -> en -> zh);
// without one, the ani.zip logo is the fallback. No logo
// at all means text only, no empty space reserved.

enum AnimeLogo {
    private static func keychain(_ service: String) -> String? {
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
    private static func setKeychain(_ service: String, _ value: String?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "apiKey",
        ]
        SecItemDelete(query as CFDictionary)
        guard let value, !value.isEmpty,
              let data = value.data(using: .utf8) else { return }
        var attrs = query
        attrs[kSecValueData as String] = data
        SecItemAdd(attrs as CFDictionary, nil)
    }
    static var tmdbKey: String? {
        get { keychain("com.suzuhana.tv.tmdb") }
        set { setKeychain("com.suzuhana.tv.tmdb", newValue) }
    }
    static var fanartKey: String? {
        get { keychain("com.suzuhana.tv.fanart") }
        set { setKeychain("com.suzuhana.tv.fanart", newValue) }
    }

    private static var langPrefs: [String] {
        switch L.lang {
        case .zhHant, .zhHans: return ["zh", "en", "ja"]
        case .en: return ["en", "ja", "zh"]
        case .ja: return ["ja", "en", "zh"]
        }
    }

    static func fetch(bgmId: Int, japaneseTitle: String,
                      showTitle: String) async -> URL? {
        let cacheKey = "logoCache"
        let entryKey = "\(bgmId)-\(L.lang.rawValue)-\(tmdbKey == nil ? 0 : 1)\(fanartKey == nil ? 0 : 1)"
        var cache = (UserDefaults.standard.dictionary(forKey: cacheKey)
                     as? [String: String]) ?? [:]
        if bgmId > 0, let hit = cache[entryKey] {
            return hit.isEmpty ? nil : URL(string: hit)
        }
        let query = japaneseTitle.isEmpty ? showTitle : japaneseTitle
        var found: String?
        if !query.isEmpty,
           let obj = await Net.json(
            "https://kitsu.io/api/edge/anime?filter%5Btext%5D=\(Net.enc(query))&page%5Blimit%5D=5",
            headers: ["Accept": "application/vnd.api+json"]) as? [String: Any],
           let data = obj["data"] as? [[String: Any]], !data.isEmpty {
            let pick = data.first { entry in
                let titles = (entry["attributes"] as? [String: Any])?["titles"]
                    as? [String: Any]
                return (titles?["ja_jp"] as? String) == query
                    || (titles?["en_jp"] as? String) == query
                    || (titles?["en"] as? String) == query
            } ?? data[0]
            if let kitsuId = pick["id"] as? String,
               let map = await Net.json(
                "https://api.ani.zip/mappings?kitsu_id=\(kitsuId)")
                as? [String: Any] {
                let mappings = map["mappings"] as? [String: Any] ?? [:]
                // Language-specific logo via optional TMDB key.
                if found == nil, let key = tmdbKey,
                   let tmdbId = (mappings["themoviedb_id"] as? String)
                    ?? (mappings["themoviedb_id"] as? Int).map(String.init),
                   let imgs = await Net.json(
                    "https://api.themoviedb.org/3/tv/\(tmdbId)/images?api_key=\(key)&include_image_language=zh,en,ja,null")
                    as? [String: Any],
                   let logos = imgs["logos"] as? [[String: Any]] {
                    for lang in langPrefs + [""] {
                        let pool = logos.filter {
                            (($0["iso_639_1"] as? String) ?? "") == lang
                        }.sorted {
                            (($0["vote_average"] as? NSNumber)?.doubleValue ?? 0)
                                > (($1["vote_average"] as? NSNumber)?.doubleValue ?? 0)
                        }
                        if let path = pool.first?["file_path"] as? String {
                            found = "https://image.tmdb.org/t/p/w500\(path)"
                            break
                        }
                    }
                }
                // Language-specific logo via optional fanart.tv key.
                if found == nil, let key = fanartKey,
                   let tvdbId = (mappings["thetvdb_id"] as? Int).map(String.init)
                    ?? (mappings["thetvdb_id"] as? String),
                   let art = await Net.json(
                    "https://webservice.fanart.tv/v3/tv/\(tvdbId)?api_key=\(key)")
                    as? [String: Any] {
                    let logos = ((art["hdtvlogo"] as? [[String: Any]]) ?? [])
                        + ((art["clearlogo"] as? [[String: Any]]) ?? [])
                    for lang in langPrefs + [""] {
                        if let hit = logos.first(where: {
                            (($0["lang"] as? String) ?? "") == lang
                        }), let url = hit["url"] as? String {
                            found = url
                            break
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
        if bgmId > 0 {
            cache[entryKey] = found ?? ""
            UserDefaults.standard.set(cache, forKey: cacheKey)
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
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let loaded = UIImage(data: data) else { return }
        let trimmed = await Task.detached(priority: .userInitiated) {
            Self.trimTransparentMargins(loaded)
        }.value
        Self.cache.setObject(trimmed, forKey: url as NSURL)
        if !Task.isCancelled { image = trimmed }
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
    static func parse(_ raw: String) -> [SubtitleCue] {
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
        var out = s
        while let open = out.firstIndex(of: "<"),
              let close = out[open...].firstIndex(of: ">") {
            out.removeSubrange(open...close)
        }
        while let open = out.firstIndex(of: "{"),
              let close = out[open...].firstIndex(of: "}") {
            out.removeSubrange(open...close)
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
            let text = stripTags(lines[(timeIndex + 1)...].joined(separator: "\n"))
            if !text.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: text))
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func parseASS(_ raw: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        for line in raw.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n").map(String.init) {
            guard line.hasPrefix("Dialogue:") else { continue }
            let fields = line.dropFirst("Dialogue:".count)
                .split(separator: ",", maxSplits: 9,
                       omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 10,
                  let start = time(fields[1]),
                  let end = time(fields[2]) else { continue }
            let text = stripTags(fields[9])
            if !text.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: text))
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

    private static func request(_ path: String) async -> Any? {
        guard let key = apiKey, let url = URL(string: "https://jimaku.cc\(path)")
        else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(key, forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func search(_ query: String) async -> [Entry] {
        guard let list = await request(
            "/api/entries/search?query=\(Net.enc(query))") as? [[String: Any]]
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
        guard let key = apiKey, let url = URL(string: full) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue(key, forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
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
    private static var lastRequest = Date.distantPast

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
        let wait = 12 - Date().timeIntervalSince(lastRequest)
        if wait > 0 {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
        lastRequest = Date()
        let sep = path.contains("?") ? "&" : "?"
        guard let url = URL(string: "https://api.assrt.net/v1\(path)\(sep)token=\(Net.enc(token))")
        else { return (nil, L.t("assrtNoResult")) }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req)
        else { return (nil, L.t("assrtNoResult")) }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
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
            "/sub/search?q=\(Net.enc(query))&cnt=20")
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
        guard let url = URL(string: file.url) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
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

    static func entries(_ data: Data) -> [Entry] {
        let bytes = [UInt8](data)
        func u16(_ i: Int) -> Int {
            i + 1 < bytes.count ? Int(bytes[i]) | Int(bytes[i + 1]) << 8 : 0
        }
        func u32(_ i: Int) -> Int {
            i + 3 < bytes.count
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
        var offset = u32(eocd + 16)
        var out: [Entry] = []
        for _ in 0..<count {
            guard offset + 46 <= bytes.count,
                  bytes[offset] == 0x50, bytes[offset + 1] == 0x4B,
                  bytes[offset + 2] == 0x01, bytes[offset + 3] == 0x02
            else { break }
            let method = u16(offset + 10)
            let compressedSize = u32(offset + 20)
            let uncompressedSize = u32(offset + 24)
            let nameLength = u16(offset + 28)
            let extraLength = u16(offset + 30)
            let commentLength = u16(offset + 32)
            let localOffset = u32(offset + 42)
            let nameStart = offset + 46
            let nameData = Data(bytes[nameStart..<min(bytes.count, nameStart + nameLength)])
            let name = SubtitleParser.decode(nameData) ?? ""
            offset = nameStart + nameLength + extraLength + commentLength
            // Local header: skip to the compressed payload.
            guard localOffset + 30 <= bytes.count,
                  bytes[localOffset] == 0x50, bytes[localOffset + 1] == 0x4B
            else { continue }
            let localName = u16(localOffset + 26)
            let localExtra = u16(localOffset + 28)
            let payloadStart = localOffset + 30 + localName + localExtra
            let payloadEnd = min(bytes.count, payloadStart + compressedSize)
            guard payloadStart < payloadEnd else { continue }
            let payload = Data(bytes[payloadStart..<payloadEnd])
            let content: Data?
            if method == 0 {
                content = payload
            } else if method == 8, uncompressedSize > 0,
                      uncompressedSize < 20_000_000 {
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
            if let content, !name.hasSuffix("/") {
                out.append(Entry(name: name, data: content))
            }
        }
        return out
    }
}

// MARK: - Local subtitle upload server (QR code -> phone -> Apple TV)
//
// A tiny one-page HTTP server on the LAN. The player shows a QR
// code for http://<apple-tv-ip>:8787/ ; the phone opens it and
// uploads an .srt/.ass/.vtt file (or pastes subtitle text).

@MainActor
final class SubtitleUploadServer: ObservableObject {
    @Published var urlString = ""
    @Published var status = ""
    var onReceive: ((String, String) -> Void)?   // (filename, text)
    private var listener: NWListener?

    func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params, on: 8787)
            self.listener = listener
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        let ip = Self.localIP() ?? "apple-tv.local"
                        self.urlString = "http://\(ip):8787/"
                    case .failed:
                        self.status = L.t("subtitleServerFail")
                    default:
                        break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: .main)
        } catch {
            status = L.t("subtitleServerFail")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        urlString = ""
    }

    nonisolated static func localIP() -> String? {
        var address: String?
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else {
            return nil
        }
        defer { freeifaddrs(interfaces) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let flags = Int32(current.pointee.ifa_flags)
            if (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                               &host, socklen_t(host.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    address = String(cString: host)
                    if String(cString: current.pointee.ifa_name) == "en0" {
                        break
                    }
                }
            }
            pointer = current.pointee.ifa_next
        }
        return address
    }

    nonisolated private func handle(_ connection: NWConnection) {
        connection.start(queue: .main)
        var buffer = Data()
        func receiveMore() {
            connection.receive(minimumIncompleteLength: 1,
                               maximumLength: 1_048_576) { [weak self] data, _, isComplete, _ in
                guard let self else { connection.cancel(); return }
                if let data { buffer.append(data) }
                if self.isCompleteRequest(buffer) || isComplete {
                    self.respond(connection, request: buffer)
                } else {
                    receiveMore()
                }
            }
        }
        receiveMore()
    }

    nonisolated private func isCompleteRequest(_ data: Data) -> Bool {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
            return false
        }
        let header = String(data: data[..<headerEnd.lowerBound],
                            encoding: .utf8) ?? ""
        if header.hasPrefix("GET ") { return true }
        for line in header.split(separator: "\r\n") {
            if line.lowercased().hasPrefix("content-length:"),
               let length = Int(line.split(separator: ":").last?
                    .trimmingCharacters(in: .whitespaces) ?? "") {
                return data.count - headerEnd.upperBound >= length
            }
        }
        return true
    }

    nonisolated private func respond(_ connection: NWConnection, request: Data) {
        let headerEnd = request.range(of: Data("\r\n\r\n".utf8))
        let header = headerEnd.map {
            String(data: request[..<$0.lowerBound], encoding: .utf8) ?? ""
        } ?? ""
        var page = Self.formPage
        if header.hasPrefix("POST"), let headerEnd {
            let body = request[headerEnd.upperBound...]
            if let (name, text) = Self.parseUpload(header: header, body: Data(body)),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Task { @MainActor in
                    self.onReceive?(name, text)
                    self.status = "\(L.t("subtitleLoaded"))：\(name)"
                }
                page = Self.donePage
            }
        }
        let body = Data(page.utf8)
        var response = Data(("HTTP/1.1 200 OK\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n").utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    nonisolated private static func parseUpload(header: String,
                                    body: Data) -> (String, String)? {
        // multipart/form-data file field
        if let boundaryRange = header.range(of: "boundary=") {
            let boundary = String(header[boundaryRange.upperBound...]
                .split(separator: "\r").first ?? "")
                .trimmingCharacters(in: .whitespaces)
            guard !boundary.isEmpty,
                  let text = SubtitleParser.decode(body) else { return nil }
            for part in text.components(separatedBy: "--\(boundary)") {
                guard part.contains("filename="),
                      let split = part.range(of: "\r\n\r\n") else { continue }
                let partHeader = String(part[..<split.lowerBound])
                var content = String(part[split.upperBound...])
                if content.hasSuffix("\r\n") { content = String(content.dropLast(2)) }
                var filename = "subtitle.srt"
                if let nameRange = partHeader.range(of: "filename=\""),
                   let end = partHeader[nameRange.upperBound...].firstIndex(of: "\"") {
                    let raw = String(partHeader[nameRange.upperBound..<end])
                    if !raw.isEmpty { filename = raw }
                }
                if !content.isEmpty { return (filename, content) }
            }
            return nil
        }
        // urlencoded pasted text
        if let text = String(data: body, encoding: .utf8) {
            for field in text.split(separator: "&") {
                let pair = field.split(separator: "=", maxSplits: 1).map(String.init)
                if pair.count == 2, pair[0] == "text" {
                    let decoded = pair[1]
                        .replacingOccurrences(of: "+", with: " ")
                        .removingPercentEncoding ?? pair[1]
                    return ("subtitle.srt", decoded)
                }
            }
        }
        return nil
    }

    nonisolated private static let formPage = """
    <!doctype html><html lang="zh-Hant"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <title>Suzuhana 外掛字幕</title></head>
    <body style="font-family:sans-serif;padding:24px">
    <h2>Suzuhana 外掛字幕</h2>
    <form method="post" action="/upload" enctype="multipart/form-data">
    <p><input type="file" name="file" accept=".srt,.ass,.vtt"></p>
    <p><button type="submit" style="font-size:20px;padding:10px 28px">上傳字幕</button></p>
    </form>
    <form method="post" action="/upload">
    <p>或貼上字幕文字：</p>
    <p><textarea name="text" rows="10" style="width:100%"></textarea></p>
    <p><button type="submit" style="font-size:20px;padding:10px 28px">送出</button></p>
    </form></body></html>
    """
    nonisolated private static let donePage = """
    <!doctype html><html lang="zh-Hant"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <title>Suzuhana</title></head>
    <body style="font-family:sans-serif;padding:24px">
    <h2>字幕已載入，可以返回電視觀看。</h2></body></html>
    """
}

// MARK: - Player subtitle sheet (dual tracks + ASSRT + Jimaku + QR)
//
// Opened from the UIKit transport-bar button, same architecture
// as the danmaku settings / download task sheets. Primary track
// is Chinese (ASSRT / upload), secondary is Japanese (Jimaku /
// upload); each has its own switch, size and time offset, and
// both follow the shared Simplified/Traditional conversion.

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
            onDecrease: { offset = max(-30, offset - 0.5) },
            onIncrease: { offset = min(30, offset + 0.5) },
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
    @StateObject private var server = SubtitleUploadServer()
    @State private var status = ""
    @State private var uploadToSecondary = false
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
            Section(L.t("subtitleUploadQR")) {
                Text(L.t("subtitleUploadTarget")).font(.headline)
                Picker(L.t("subtitleUploadTarget"),
                       selection: $uploadToSecondary) {
                    Text(L.t("subtitlePrimary")).tag(false)
                    Text(L.t("subtitleSecondary")).tag(true)
                }
                .pickerStyle(.segmented)
                Text(L.t("subtitleUploadHint"))
                    .foregroundColor(.secondary)
                if !server.urlString.isEmpty {
                    QRCodeView(text: server.urlString)
                    Text(server.urlString).foregroundColor(.secondary)
                } else if server.status.isEmpty {
                    ProgressView()
                }
                if !server.status.isEmpty {
                    Text(server.status).foregroundColor(.secondary)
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
            server.onReceive = { name, text in
                let cues = SubtitleParser.parse(text)
                if cues.isEmpty {
                    status = L.t("subtitleParseFail")
                } else {
                    load(uploadToSecondary ? .secondary : .primary, cues, name)
                }
            }
            server.start()
        }
        .onDisappear { server.stop() }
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
// Import: paste a link (or the JSON itself); records are merged,
// never silently overwritten — newer local progress wins, and
// favourites/history are unioned.

struct ExportData: Codable {
    var version = 1
    var exportedAt: Double
    var favourites: [BangumiItem]
    var history: [HistoryEntry]
    var watchedEpisodes: [String: [Int]]
    var progress: [String: Double]
}

struct ExportImportView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var uploads: UploadStore
    @State private var exportURL = ""
    @State private var importInput = ""
    @State private var status = ""
    @State private var busy = false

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
                    Text("\(L.t("collect"))：\(store.favourites.count) · \(L.t("history"))：\(store.history.count)")
                        .foregroundColor(.secondary)
                    Button(L.t("exportData")) {
                        Task { await export() }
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
    }

    private func export() async {
        busy = true
        defer { busy = false }
        let data = ExportData(
            exportedAt: Date().timeIntervalSince1970,
            favourites: store.favourites,
            history: store.history,
            watchedEpisodes: store.watchedEpisodes,
            progress: store.progress)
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
            jsonData = Data(input.utf8)
        } else if let url = URL(string: input),
                  let (data, resp) = try? await URLSession.shared.data(from: url),
                  (resp as? HTTPURLResponse)?.statusCode == 200 {
            jsonData = data
        }
        guard let jsonData,
              let imported = try? JSONDecoder().decode(ExportData.self,
                                                       from: jsonData) else {
            status = L.t("importFail")
            return
        }
        // Merge, never overwrite: favourites unioned by id,
        // history unioned keeping the newest entry per episode,
        // watched episodes unioned, progress keeps the furthest.
        var favIds = Set(store.favourites.map(\.id))
        var addedFav = 0
        for item in imported.favourites where !favIds.contains(item.id) {
            store.favourites.append(item)
            favIds.insert(item.id)
            addedFav += 1
        }
        var historyKeys = Set(store.history.map {
            "\($0.item.id)|\($0.episodeName)"
        })
        var addedHistory = 0
        for entry in imported.history {
            let key = "\(entry.item.id)|\(entry.episodeName)"
            if !historyKeys.contains(key) {
                store.history.append(entry)
                historyKeys.insert(key)
                addedHistory += 1
            }
        }
        store.history.sort { $0.date > $1.date }
        if store.history.count > 100 {
            store.history = Array(store.history.prefix(100))
        }
        for (id, episodes) in imported.watchedEpisodes {
            let merged = Set(store.watchedEpisodes[id] ?? []).union(episodes)
            store.watchedEpisodes[id] = merged.sorted()
        }
        for (key, seconds) in imported.progress {
            if seconds > (store.progress[key] ?? 0) {
                store.progress[key] = seconds
            }
        }
        status = "\(L.t("importDone"))：\(L.t("collect")) +\(addedFav) · \(L.t("history")) +\(addedHistory)"
        importInput = ""
    }
}
