import Foundation

// KazumiRules engine for the native app. Rules are bundled as
// rules.json (89 rules from Predidit/KazumiRules, same set the
// Flutter edition ships). Supports:
//  - XPath rules: searchURL @keyword (GET or POST form), searchList /
//    searchName / searchResult, chapterRoads / chapterResult.
//  - API rules: searchApiConfig / chapterApiConfig (JSONPath subset,
//    delimited + nested chapter formats, GET/POST JSON).
//  - useLegacyParser, referer, userAgent per rule.
// XPath subset covers what the 89 rules actually use: //, /, ., *,
// tag, [n], [@attr='v'], [contains(@attr,'v')], text(), @attr, |.

struct SourceRule: Codable {
    var name: String
    var baseURL: String?
    var searchURL: String?
    var searchList: String?
    var searchName: String?
    var searchResult: String?
    var chapterRoads: String?
    var chapterResult: String?
    var usePost: Bool?
    var useLegacyParser: Bool?
    var referer: String?
    var userAgent: String?
    var searchMode: String?
    var chapterMode: String?
    var searchApiConfig: ApiConfig?
    var chapterApiConfig: ApiConfig?
    var deprecated: Bool?

    struct ApiConfig: Codable {
        var request: Request?
        var listPath: String?
        var namePath: String?
        var sourcePath: String?
        var sourceTemplate: String?
        var format: String?
        var roadsPath: String?
        var roadNamePath: String?
        var roadNamesPath: String?
        var roadEpisodesPath: String?
        var roadSeparator: String?
        var episodeSeparator: String?
        var fieldSeparator: String?
        var episodesPath: String?
        var episodeNamePath: String?
        var episodeUrlPath: String?
        var episodePage: EpisodePage?
        struct Request: Codable {
            var method: String?
            var url: String?
            var headers: [String: String]?
            var query: [String: JSONValue]?
            var body: [String: JSONValue]?
            var bodyType: String?
        }
        struct EpisodePage: Codable {
            var url: String?
            var query: [String: JSONValue]?
        }
    }
}

enum JSONValue: Codable {
    case string(String), number(Double), bool(Bool), null
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else { self = .null }
    }
    var text: String {
        switch self {
        case .string(let s): return s
        case .number(let n): return n == n.rounded() ? String(Int(n)) : String(n)
        case .bool(let b): return b ? "true" : "false"
        case .null: return ""
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    var any: Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n == n.rounded() ? Int(n) : n
        case .bool(let b): return b
        case .null: return NSNull()
        }
    }
}

// MARK: - Tiny HTML DOM

final class HNode {
    var tag: String
    var attrs: [String: String] = [:]
    var children: [HNode] = []
    var textParts: [String] = []
    weak var parent: HNode?
    init(tag: String) { self.tag = tag }
    var text: String {
        (textParts + children.map { $0.text }).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func descendants() -> [HNode] {
        children + children.flatMap { $0.descendants() }
    }
}

enum HTMLParser {
    static let voidTags: Set<String> = ["br", "img", "hr", "input", "meta", "link",
                                        "area", "base", "col", "embed", "source", "track", "wbr"]
    static func parse(_ html: String) -> HNode {
        let root = HNode(tag: "#root")
        var stack = [root]
        var i = html.startIndex
        while i < html.endIndex {
            if html[i] == "<" {
                guard let close = html[i...].firstIndex(of: ">") else { break }
                let inside = String(html[html.index(after: i)..<close])
                i = html.index(after: close)
                if inside.hasPrefix("!") || inside.hasPrefix("?") { continue }
                if inside.hasPrefix("/") {
                    let tag = inside.dropFirst()
                        .split(separator: " ").first.map(String.init)?.lowercased() ?? ""
                    while stack.count > 1 {
                        let popped = stack.removeLast()
                        if popped.tag == tag { break }
                    }
                    continue
                }
                let selfClosing = inside.hasSuffix("/")
                let body = selfClosing ? String(inside.dropLast()) : inside
                let parts = body.split(separator: " ", maxSplits: 1)
                guard let first = parts.first else { continue }
                let tag = first.lowercased()
                // Implied closes for common list/table markup.
                if ["li", "p", "tr", "td", "option"].contains(tag),
                   stack.last?.tag == tag { stack.removeLast() }
                let node = HNode(tag: tag)
                node.parent = stack.last
                if parts.count > 1 { node.attrs = parseAttrs(String(parts[1])) }
                stack.last?.children.append(node)
                if tag == "script" || tag == "style" {
                    if let end = html.range(of: "</\(tag)>", options: .caseInsensitive,
                                            range: i..<html.endIndex) {
                        i = end.upperBound
                    }
                    continue
                }
                if !selfClosing && !voidTags.contains(tag) { stack.append(node) }
            } else {
                let next = html[i...].firstIndex(of: "<") ?? html.endIndex
                let text = decodeEntities(String(html[i..<next]))
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    stack.last?.textParts.append(text)
                }
                i = next
            }
        }
        return root
    }

    static func parseAttrs(_ s: String) -> [String: String] {
        var attrs: [String: String] = [:]
        let pattern = #"([\w:-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?"#
        for m in Sources.regexMatches(pattern, in: s) where m.count >= 5 {
            attrs[m[1].lowercased()] = decodeEntities(m[2].isEmpty ? (m[3].isEmpty ? m[4] : m[3]) : m[2])
        }
        return attrs
    }

    static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }
}

// MARK: - XPath subset

enum XPath {
    static func eval(_ expr: String, context: HNode) -> [HNode] {
        var out: [HNode] = []
        for part in splitUnion(expr) {
            out.append(contentsOf: evalPath(part.trimmingCharacters(in: .whitespaces),
                                          context: context))
        }
        var seen = Set<ObjectIdentifier>()
        return out.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    private static func splitUnion(_ expr: String) -> [String] {
        var parts: [String] = []
        var depth = 0; var quote: Character?; var current = ""
        for ch in expr {
            if let q = quote { if ch == q { quote = nil } }
            else if ch == "'" || ch == "\"" { quote = ch }
            else if ch == "[" { depth += 1 }
            else if ch == "]" { depth -= 1 }
            if ch == "|" && depth == 0 && quote == nil {
                parts.append(current); current = ""
            } else { current.append(ch) }
        }
        parts.append(current)
        return parts
    }

    private static func steps(_ path: String) -> [(descendant: Bool, step: String)] {
        var result: [(Bool, String)] = []
        var i = path.startIndex
        var descendant = false
        if path.hasPrefix(".//") { descendant = true; i = path.index(i, offsetBy: 3) }
        else if path.hasPrefix("//") { descendant = true; i = path.index(i, offsetBy: 2) }
        else if path.hasPrefix("./") { i = path.index(i, offsetBy: 2) }
        else if path.hasPrefix("/") { i = path.index(after: i) }
        var current = ""
        var depth = 0; var quote: Character?
        func flush() {
            if !current.isEmpty { result.append((descendant, current)); current = "" }
        }
        while i < path.endIndex {
            let ch = path[i]
            if let q = quote { if ch == q { quote = nil }; current.append(ch) }
            else if ch == "'" || ch == "\"" { quote = ch; current.append(ch) }
            else if ch == "[" { depth += 1; current.append(ch) }
            else if ch == "]" { depth -= 1; current.append(ch) }
            else if ch == "/" && depth == 0 {
                flush()
                let next = path.index(after: i)
                if next < path.endIndex && path[next] == "/" {
                    descendant = true; i = next
                } else { descendant = false }
            } else { current.append(ch) }
            i = path.index(after: i)
        }
        flush()
        return result
    }

    private static func evalPath(_ path: String, context: HNode) -> [HNode] {
        if path == "." || path.isEmpty { return [context] }
        var current = [context]
        for (descendant, step) in steps(path) {
            if step == "." { continue }
            if step == ".." {
                current = current.compactMap { $0.parent }
                continue
            }
            if step.hasPrefix("@") || step == "text()" { continue }
            // Parse tag + predicates
            var tag = step
            var predicates: [String] = []
            if let open = step.firstIndex(of: "[") {
                tag = String(step[..<open])
                var rest = step[open...]
                while let o = rest.firstIndex(of: "["),
                      let c = matchingBracket(rest, from: o) {
                    predicates.append(String(rest[rest.index(after: o)..<c]))
                    rest = rest[rest.index(after: c)...]
                }
            }
            tag = tag.lowercased()
            if tag.contains("::") { tag = tag.components(separatedBy: "::").last ?? tag }
            var next: [HNode] = []
            for node in current {
                var candidates = descendant ? node.descendants() : node.children
                if tag != "*" && !tag.isEmpty {
                    candidates = candidates.filter { $0.tag == tag }
                }
                for pred in predicates {
                    candidates = applyPredicate(pred, to: candidates, descendant: descendant)
                }
                next.append(contentsOf: candidates)
            }
            var seen = Set<ObjectIdentifier>()
            current = next.filter { seen.insert(ObjectIdentifier($0)).inserted }
            if current.isEmpty { break }
        }
        return current
    }

    private static func matchingBracket(_ s: Substring, from open: Substring.Index) -> Substring.Index? {
        var depth = 0; var quote: Character?
        var i = open
        while i < s.endIndex {
            let ch = s[i]
            if let q = quote { if ch == q { quote = nil } }
            else if ch == "'" || ch == "\"" { quote = ch }
            else if ch == "[" { depth += 1 }
            else if ch == "]" { depth -= 1; if depth == 0 { return i } }
            i = s.index(after: i)
        }
        return nil
    }

    private static func applyPredicate(_ pred: String, to nodes: [HNode],
                                       descendant: Bool) -> [HNode] {
        let p = pred.trimmingCharacters(in: .whitespaces)
        if let n = Int(p) {
            // [n] is per-parent in XPath.
            var groups: [ObjectIdentifier: [HNode]] = [:]
            var order: [ObjectIdentifier] = []
            for node in nodes {
                let key = node.parent.map { ObjectIdentifier($0) } ?? ObjectIdentifier(node)
                if groups[key] == nil { order.append(key) }
                groups[key, default: []].append(node)
            }
            return order.compactMap { key in
                let g = groups[key] ?? []
                return n >= 1 && n <= g.count ? g[n - 1] : nil
            }
        }
        if p == "last()" {
            return nodes.last.map { [$0] } ?? []
        }
        // contains(@attr,'v') / contains(text(),'v') / contains(.,'v')
        if let m = Sources.regexMatches(
            #"contains\(\s*@?([\w:-]+|\.)\s*,\s*'([^']*)'\s*\)"#, in: p).first, m.count >= 3 {
            return nodes.filter { node in
                let hay = m[1] == "." ? node.text : (node.attrs[m[1].lowercased()] ?? "")
                return hay.contains(m[2])
            }
        }
        if let m = Sources.regexMatches(
            #"contains\(\s*@?([\w:-]+|\.)\s*,\s*"([^"]*)"\s*\)"#, in: p).first, m.count >= 3 {
            return nodes.filter { node in
                let hay = m[1] == "." ? node.text : (node.attrs[m[1].lowercased()] ?? "")
                return hay.contains(m[2])
            }
        }
        // @attr='v' / @attr="v"
        if let m = Sources.regexMatches(#"@([\w:-]+)\s*=\s*'([^']*)'"#, in: p).first, m.count >= 3 {
            return nodes.filter { $0.attrs[m[1].lowercased()] == m[2] }
        }
        if let m = Sources.regexMatches(#"@([\w:-]+)\s*=\s*"([^"]*)""#, in: p).first, m.count >= 3 {
            return nodes.filter { $0.attrs[m[1].lowercased()] == m[2] }
        }
        // @attr existence
        if p.hasPrefix("@") {
            let attr = String(p.dropFirst()).lowercased()
            return nodes.filter { $0.attrs[attr] != nil }
        }
        // position()=n / position()>n etc. — approximate with index.
        if let m = Sources.regexMatches(#"position\(\)\s*(>=|<=|>|<|=)\s*(\d+)"#, in: p).first,
           m.count >= 3, let n = Int(m[2]) {
            return nodes.enumerated().filter { idx, _ in
                switch m[1] {
                case ">": return idx + 1 > n
                case "<": return idx + 1 < n
                case ">=": return idx + 1 >= n
                case "<=": return idx + 1 <= n
                default: return idx + 1 == n
                }
            }.map { $0.element }
        }
        return nodes
    }
}

// MARK: - JSONPath subset ($.a.b[*], $.a[0], $[*])

enum JSONPath {
    static func eval(_ path: String, root: Any?) -> [Any] {
        guard let root, !path.isEmpty else { return [] }
        var current: [Any] = [root]
        var rest = path
        if rest.hasPrefix("$") { rest = String(rest.dropFirst()) }
        while !rest.isEmpty {
            if rest.hasPrefix(".") {
                rest = String(rest.dropFirst())
                let name = String(rest.prefix { $0 != "." && $0 != "[" })
                rest = String(rest.dropFirst(name.count))
                if name == "*" {
                    current = current.flatMap { value -> [Any] in
                        if let d = value as? [String: Any] { return Array(d.values) }
                        if let a = value as? [Any] { return a }
                        return []
                    }
                } else {
                    current = current.compactMap { ($0 as? [String: Any])?[name] }
                }
            } else if rest.hasPrefix("[*]") {
                rest = String(rest.dropFirst(3))
                current = current.flatMap { ($0 as? [Any]) ?? [] }
            } else if rest.hasPrefix("["),
                      let close = rest.firstIndex(of: "]"),
                      let idx = Int(rest[rest.index(after: rest.startIndex)..<close]) {
                rest = String(rest[rest.index(after: close)...])
                current = current.compactMap { value in
                    guard let a = value as? [Any], idx < a.count else { return nil }
                    return a[idx]
                }
            } else { break }
        }
        return current
    }
    static func text(_ value: Any?) -> String {
        switch value {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return ""
        }
    }
}

// MARK: - Rule store + execution

@MainActor
final class RuleStore: ObservableObject {
    static let shared = RuleStore()
    static let priority = ["giriGiriLove", "LMM", "mutefun", "AGE", "TvTFun",
                           "moonci", "mgnacg", "dalvdm", "xfdmnext", "MXdm",
                           "aafun", "akianime", "ezdmw", "7sefun", "sorani",
                           "xfdmneo", "DM84", "baimao"]
    @Published var all: [SourceRule] = []
    @Published var updatedAt: Date?
    @Published var busy = false
    @Published var status = ""
    /// Repo the rules are read/updated from. Shown in rule
    /// settings; editable there (not recommended).
    static let defaultRepoURL = "https://github.com/Predidit/KazumiRules"
    @Published var repoURL: String = UserDefaults.standard.string(forKey: "rulesRepoURL")
        ?? RuleStore.defaultRepoURL {
        didSet { UserDefaults.standard.set(repoURL, forKey: "rulesRepoURL") }
    }
    /// owner/repo parsed from repoURL for the GitHub contents API.
    var repoSlug: String? {
        let trimmed = repoURL.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "https://github.com/", with: "")
            .replacingOccurrences(of: "http://github.com/", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parts = trimmed.split(separator: "/")
        guard parts.count >= 2 else { return nil }
        return "\(parts[0])/\(parts[1])"
    }

    private var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("rules-cache.json")
    }
    init() {
        if let data = try? Data(contentsOf: cacheURL),
           let rules = try? JSONDecoder().decode([SourceRule].self, from: data),
           !rules.isEmpty {
            all = Self.sorted(rules)
        } else if let url = Bundle.main.url(forResource: "rules", withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let rules = try? JSONDecoder().decode([SourceRule].self, from: data) {
            all = Self.sorted(rules)
        }
        let ts = UserDefaults.standard.double(forKey: "rulesUpdatedAt")
        if ts > 0 { updatedAt = Date(timeIntervalSince1970: ts) }
    }
    static func sorted(_ rules: [SourceRule]) -> [SourceRule] {
        rules.sorted { a, b in
            let ia = priority.firstIndex(of: a.name) ?? Int.max
            let ib = priority.firstIndex(of: b.name) ?? Int.max
            if ia != ib { return ia < ib }
            return a.name.lowercased() < b.name.lowercased()
        }
    }
    private func persist(_ rules: [SourceRule]) {
        all = Self.sorted(rules)
        if let data = try? JSONEncoder().encode(rules) {
            try? data.write(to: cacheURL)
        }
        updatedAt = Date()
        UserDefaults.standard.set(updatedAt!.timeIntervalSince1970, forKey: "rulesUpdatedAt")
        SourceCache.shared.clear()
    }
    /// One-tap update from the configured rules repo on GitHub.
    func updateFromGitHub() async {
        busy = true; defer { busy = false }
        status = L.t("updatingRules")
        guard let slug = repoSlug,
              let list = await Net.json(
                "https://api.github.com/repos/\(slug)/contents",
                headers: ["User-Agent": "Suzuhana/1.0"]) as? [[String: Any]] else {
            status = L.t("ruleUpdateFail"); return
        }
        let urls = list.compactMap { entry -> String? in
            guard (entry["name"] as? String)?.hasSuffix(".json") == true else { return nil }
            return entry["download_url"] as? String
        }
        var rules: [SourceRule] = []
        await withTaskGroup(of: SourceRule?.self) { group in
            for url in urls {
                group.addTask {
                    guard let body = await Net.get(url),
                          let data = body.data(using: .utf8) else { return nil }
                    return try? JSONDecoder().decode(SourceRule.self, from: data)
                }
            }
            for await rule in group { if let rule { rules.append(rule) } }
        }
        guard rules.count >= 10 else { status = L.t("ruleUpdateFail"); return }
        persist(rules)
        status = "\(L.t("rulesUpdated")) \(rules.count)"
    }
    /// Import from a pasted URL: a JSON array of rules replaces the
    /// set; a single rule object merges by name.
    func importFromURL(_ urlString: String) async {
        busy = true; defer { busy = false }
        status = L.t("updatingRules")
        guard let body = await Net.get(urlString.trimmingCharacters(in: .whitespaces)),
              let data = body.data(using: .utf8) else {
            status = L.t("ruleUpdateFail"); return
        }
        if let rules = try? JSONDecoder().decode([SourceRule].self, from: data),
           !rules.isEmpty {
            persist(rules)
            status = "\(L.t("rulesUpdated")) \(rules.count)"
        } else if let rule = try? JSONDecoder().decode(SourceRule.self, from: data) {
            var merged = all.filter { $0.name != rule.name }
            merged.append(rule)
            persist(merged)
            status = "\(L.t("rulesUpdated")) \(merged.count)"
        } else {
            status = L.t("ruleUpdateFail")
        }
    }
}

@MainActor
final class SourceCache {
    static let shared = SourceCache()
    private var store: [String: (Date, [SourceResult])] = [:]
    func get(_ key: String) -> [SourceResult]? {
        guard let (date, value) = store[key],
              Date().timeIntervalSince(date) < 1800 else { return nil }
        return value
    }
    func set(_ key: String, _ value: [SourceResult]) { store[key] = (Date(), value) }
    func clear() { store = [:] }
}

enum RuleEngine {
    static func headers(_ rule: SourceRule) -> [String: String] {
        var h: [String: String] = [:]
        if let ua = rule.userAgent, !ua.isEmpty { h["User-Agent"] = ua }
        if let ref = rule.referer, !ref.isEmpty { h["Referer"] = ref }
        return h
    }

    static func absolute(_ href: String, base: String?) -> String {
        if href.hasPrefix("http") { return href }
        guard let base, let b = URL(string: base),
              let u = URL(string: href, relativeTo: b) else { return href }
        return u.absoluteString
    }

    /// Search one rule; returns source results with episode lists.
    static func search(rule: SourceRule, keyword: String) async -> [SourceResult] {
        if rule.searchMode == "api", let config = rule.searchApiConfig {
            return await apiSearch(rule: rule, config: config, keyword: keyword)
        }
        guard let searchURL = rule.searchURL, !searchURL.isEmpty else { return [] }
        let filled = searchURL.replacingOccurrences(
            of: "@keyword", with: Net.enc(keyword))
        let html: String?
        if rule.usePost == true, let comps = URLComponents(string: filled) {
            var post = URLComponents()
            post.scheme = comps.scheme; post.host = comps.host
            post.port = comps.port; post.path = comps.path
            html = await Net.postForm(post.string ?? filled,
                                      fields: comps.queryItems ?? [],
                                      headers: headers(rule))
        } else {
            html = await Net.get(filled, headers: headers(rule))
        }
        guard let html else { return [] }
        let doc = HTMLParser.parse(html)
        let items = XPath.eval(rule.searchList ?? "", context: doc)
        var out: [SourceResult] = []
        for item in items.prefix(6) {
            let nameNode = XPath.eval(rule.searchName ?? "", context: item).first
            let resultNode = XPath.eval(rule.searchResult ?? "", context: item).first
            let title = nameNode?.text ?? ""
            let href = resultNode?.attrs["href"] ?? nameNode?.attrs["href"] ?? ""
            guard !title.isEmpty, !href.isEmpty else { continue }
            let detailURL = absolute(href, base: rule.baseURL)
            let roads = await chapters(rule: rule, source: detailURL)
            for (i, road) in roads.enumerated() where !road.episodes.isEmpty {
                out.append(SourceResult(
                    rule: rule.name, title: title,
                    road: roadName(road.name, index: i, count: roads.count),
                    episodes: road.episodes, legacy: rule.useLegacyParser == true,
                    referer: rule.referer ?? ""))
            }
        }
        return out
    }

    /// Source-given road name if there is one; only fall back to
    /// a numbered label when the source names nothing.
    static func roadName(_ name: String, index: Int, count: Int) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return count > 1 ? "\(L.t("road"))\(index + 1)" : L.t("mainRoad")
    }

    static func chapters(rule: SourceRule, source: String) async
        -> [(name: String, episodes: [Episode])] {
        if rule.chapterMode == "api", let config = rule.chapterApiConfig {
            return await apiChapters(rule: rule, config: config, source: source)
        }
        guard let html = await Net.get(source, headers: headers(rule)) else { return [] }
        let doc = HTMLParser.parse(html)
        let roadNodes = XPath.eval(rule.chapterRoads ?? "", context: doc)
        var roads: [(name: String, episodes: [Episode])] = []
        for road in roadNodes {
            var eps: [Episode] = []
            var seen = Set<String>()
            for node in XPath.eval(rule.chapterResult ?? "", context: road) {
                let href = node.attrs["href"] ?? ""
                let name = node.text
                guard !href.isEmpty, !name.isEmpty, seen.insert(href).inserted
                else { continue }
                eps.append(Episode(name: name,
                                   url: absolute(href, base: rule.baseURL)))
            }
            if !eps.isEmpty { roads.append(("", eps)) }
        }
        // Attach the source site's own road/tab names.
        let names = roadTabNames(doc: doc, count: roads.count)
        if names.count == roads.count {
            roads = zip(names, roads).map { ($0, $1.episodes) }
        }
        return roads
    }

    /// Find road tab labels in a detail page: anchor tabs
    /// (href="#..."), elements classed as tab/source/line, in
    /// document order. Only trusted when the count matches the
    /// number of roads exactly.
    static func roadTabNames(doc: HNode, count: Int) -> [String] {
        guard count > 0 else { return [] }
        let all = doc.descendants()
        func shortText(_ node: HNode) -> String? {
            let text = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= 24,
                  node.children.count <= 2 else { return nil }
            return text
        }
        func collect(_ nodes: [HNode]) -> [String] {
            var out: [String] = []
            for node in nodes {
                if let text = shortText(node), out.last != text {
                    out.append(text)
                }
            }
            return out
        }
        let anchors = collect(all.filter {
            $0.tag == "a" && ($0.attrs["href"] ?? "").hasPrefix("#")
        })
        if anchors.count == count { return anchors }
        let markers = ["tab", "source", "line", "road", "playfrom",
                       "anthology", "playlist"]
        let classed = collect(all.filter { node in
            guard ["a", "li", "span", "div", "button"].contains(node.tag)
            else { return false }
            let cls = ((node.attrs["class"] ?? "") + " "
                       + (node.attrs["id"] ?? "")).lowercased()
            return markers.contains { cls.contains($0) }
                && !cls.contains("list") && !cls.contains("item")
        })
        if classed.count == count { return classed }
        return []
    }

    // MARK: API mode

    static func fill(_ template: String, _ values: [String: String]) -> String {
        var out = template
        for (k, v) in values { out = out.replacingOccurrences(of: "@\(k)", with: v) }
        return out
    }

    static func apiRequest(rule: SourceRule, config: SourceRule.ApiConfig,
                           values: [String: String]) async -> Any? {
        guard let request = config.request, let rawURL = request.url else { return nil }
        var url = fill(rawURL, values)
        var headers = headers(rule)
        for (k, v) in request.headers ?? [:] { headers[k] = fill(v, values) }
        if let query = request.query, !query.isEmpty {
            let pairs = query.map { k, v in
                "\(Net.enc(k))=\(Net.enc(fill(v.text, values)))"
            }.joined(separator: "&")
            url += (url.contains("?") ? "&" : "?") + pairs
        }
        if (request.method ?? "GET").uppercased() == "POST" {
            var body: [String: Any] = [:]
            for (k, v) in request.body ?? [:] {
                if case .string(let s) = v { body[k] = fill(s, values) }
                else { body[k] = v.any }
            }
            return await Net.postJSON(url, body: body, headers: headers)
        }
        return await Net.json(url, headers: headers)
    }

    static func apiSearch(rule: SourceRule, config: SourceRule.ApiConfig,
                          keyword: String) async -> [SourceResult] {
        guard let root = await apiRequest(rule: rule, config: config,
                                          values: ["keyword": keyword])
        else { return [] }
        let list = JSONPath.eval(config.listPath ?? "", root: root)
        var out: [SourceResult] = []
        for item in list.prefix(6) {
            let title = JSONPath.text(JSONPath.eval(config.namePath ?? "", root: item).first)
            let source = JSONPath.text(JSONPath.eval(config.sourcePath ?? "", root: item).first)
            guard !title.isEmpty, !source.isEmpty else { continue }
            if rule.chapterMode == "api", let chapterConfig = rule.chapterApiConfig {
                let roads = await apiChapters(rule: rule, config: chapterConfig,
                                              source: source)
                for (i, road) in roads.enumerated() where !road.episodes.isEmpty {
                    out.append(SourceResult(
                        rule: rule.name, title: title,
                        road: roadName(road.name, index: i, count: roads.count),
                        episodes: road.episodes, legacy: rule.useLegacyParser == true,
                        referer: rule.referer ?? ""))
                }
            } else {
                // API search + XPath chapters: build detail URL.
                let template = config.sourceTemplate ?? ""
                let detail = template.isEmpty ? source
                    : fill(template, ["source": source])
                let roads = await chapters(rule: rule, source: absolute(detail, base: rule.baseURL))
                for (i, road) in roads.enumerated() where !road.episodes.isEmpty {
                    out.append(SourceResult(
                        rule: rule.name, title: title,
                        road: roadName(road.name, index: i, count: roads.count),
                        episodes: road.episodes, legacy: rule.useLegacyParser == true,
                        referer: rule.referer ?? ""))
                }
            }
        }
        return out
    }

    static func apiChapters(rule: SourceRule, config: SourceRule.ApiConfig,
                            source: String) async
        -> [(name: String, episodes: [Episode])] {
        guard let root = await apiRequest(rule: rule, config: config,
                                          values: ["source": source])
        else { return [] }
        if config.format == "delimited" {
            let names = JSONPath.text(JSONPath.eval(config.roadNamesPath ?? "", root: root).first)
                .components(separatedBy: config.roadSeparator ?? "$$$")
            let roadTexts = JSONPath.text(JSONPath.eval(config.roadEpisodesPath ?? "", root: root).first)
                .components(separatedBy: config.roadSeparator ?? "$$$")
            // Road names come from the source itself
            // (e.g. giriGiriLove vod_play_from), never invented.
            return roadTexts.enumerated().map { index, road in
                let eps = road.components(separatedBy: config.episodeSeparator ?? "#")
                    .compactMap { part -> Episode? in
                        let kv = part.components(separatedBy: config.fieldSeparator ?? "$")
                        guard kv.count >= 2, kv[1].hasPrefix("http") else { return nil }
                        var url = kv[1]
                        if let page = config.episodePage, let pageURL = page.url,
                           !pageURL.isEmpty, !Resolver.isMedia(url) {
                            url = fill(pageURL, ["episodeUrl": url, "source": source])
                        }
                        return Episode(name: kv[0], url: url)
                    }
                return (name: index < names.count ? names[index] : "",
                        episodes: eps)
            }.filter { !$0.episodes.isEmpty }
        }
        // Nested format.
        var roadItems = JSONPath.eval(config.roadsPath ?? "", root: root)
        if roadItems.isEmpty { roadItems = [root] }
        var roads: [(name: String, episodes: [Episode])] = []
        for (roadIndex, roadItem) in roadItems.enumerated() {
            var epItems = JSONPath.eval(config.episodesPath ?? "", root: roadItem)
            if epItems.isEmpty, config.episodesPath?.isEmpty ?? true {
                epItems = [roadItem]
            }
            var eps: [Episode] = []
            for (epIndex, epItem) in epItems.enumerated() {
                let name = JSONPath.text(JSONPath.eval(config.episodeNamePath ?? "", root: epItem).first)
                let epURL = JSONPath.text(JSONPath.eval(config.episodeUrlPath ?? "", root: epItem).first)
                var url = epURL
                if let page = config.episodePage, let pageURL = page.url, !pageURL.isEmpty {
                    url = fill(pageURL, [
                        "source": source, "episodeUrl": epURL,
                        "roadIndex": String(roadIndex),
                        "episodeNumber": String(epIndex + 1),
                    ])
                    if let query = page.query, !query.isEmpty {
                        let values = ["source": source, "episodeUrl": epURL,
                                      "roadIndex": String(roadIndex),
                                      "episodeNumber": String(epIndex + 1)]
                        let pairs = query.map { k, v in
                            Net.enc(k) + "=" + Net.enc(fill(v.text, values))
                        }.joined(separator: "&")
                        url += (url.contains("?") ? "&" : "?") + pairs
                    }
                }
                guard !url.isEmpty else { continue }
                // bnl episode path may be a JSON array string of streams.
                if url.hasPrefix("["), let d = url.data(using: .utf8),
                   let arr = try? JSONSerialization.jsonObject(with: d) as? [String],
                   let first = arr.first { url = first }
                eps.append(Episode(
                    name: name.isEmpty ? "\(epIndex + 1)" : name,
                    url: absolute(url, base: rule.baseURL)))
            }
            if !eps.isEmpty {
                let roadName = JSONPath.text(
                    JSONPath.eval(config.roadNamePath ?? "", root: roadItem).first)
                roads.append((roadName, eps))
            }
        }
        return roads
    }
}
