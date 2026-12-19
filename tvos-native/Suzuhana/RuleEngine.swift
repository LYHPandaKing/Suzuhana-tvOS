import Foundation
import Darwin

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
    // Remaining KazumiRules fields. They must round-trip
    // through the on-device cache: dropping them on persist
    // silently rewrote every updated rule into a reduced copy.
    var type: String?
    var version: String?
    var api: String?
    var muliSources: Bool?
    var useWebview: Bool?
    var useNativePlayer: Bool?
    var adBlocker: Bool?
    var antiCrawlerConfig: AntiCrawlerConfig?

    struct AntiCrawlerConfig: Codable {
        var enabled: Bool?
        var captchaType: Int?
        var captchaImage: String?
        var captchaInput: String?
        var captchaButton: String?
        var captchaDetectType: Int?
        var captchaDetectValue: String?
        var captchaScript: String?
    }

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
    case array([JSONValue]), object([String: JSONValue])
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) {
            // A magnitude JSON can write but Double cannot hold
            // (1e999) must not become infinity: encoding it back
            // would fail, and converting it to Int would crash.
            self = v.isFinite ? .number(v) : .null
        }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else if let v = try? c.decode([String: JSONValue].self) {
            self = .object(v)
        }
        else { self = .null }
    }
    /// Integer text only inside the exactly-representable
    /// range; Int(1e100) traps, so large magnitudes keep their
    /// decimal spelling instead.
    private static func numberText(_ n: Double) -> String {
        guard n.isFinite else { return "" }
        if n == n.rounded() && abs(n) <= 9_007_199_254_740_992 {
            return String(Int64(n))
        }
        return String(n)
    }
    var text: String {
        switch self {
        case .string(let s): return s
        case .number(let n): return Self.numberText(n)
        case .bool(let b): return b ? "true" : "false"
        case .null, .array, .object: return ""
        }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v):
            if v.isFinite { try c.encode(v) } else { try c.encodeNil() }
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
    var any: Any {
        switch self {
        case .string(let s): return s
        case .number(let n):
            if n.isFinite && n == n.rounded()
                && abs(n) <= 9_007_199_254_740_992 {
                return Int64(n)
            }
            return n.isFinite ? n : NSNull()
        case .bool(let b): return b
        case .null: return NSNull()
        case .array(let v): return v.map { $0.any }
        case .object(let v): return v.mapValues { $0.any }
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
    /// Iterative, not recursive: a hostile page nested tens of
    /// thousands of elements deep must not overflow the stack
    /// here (the parser also caps depth; this is the second
    /// line of defence). Order matches the original recursive
    /// definition: own text first, then each child in turn.
    var text: String {
        var parts: [String] = []
        var stack: [HNode] = [self]
        var visited = 0
        while let node = stack.popLast() {
            visited += 1
            if visited > 100_000 { break }
            parts.append(contentsOf: node.textParts)
            for child in node.children.reversed() {
                stack.append(child)
            }
        }
        return parts.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// Pre-order descendants, iteratively (see `text`).
    func descendants() -> [HNode] {
        var out: [HNode] = []
        var stack: [HNode] = Array(children.reversed())
        while let node = stack.popLast() {
            out.append(node)
            if out.count >= 100_000 { break }
            for child in node.children.reversed() {
                stack.append(child)
            }
        }
        return out
    }
}

enum HTMLParser {
    static let voidTags: Set<String> = ["br", "img", "hr", "input", "meta", "link",
                                        "area", "base", "col", "embed", "source", "track", "wbr"]
    /// Bounds for hostile markup: nesting deeper than this is
    /// flattened (children become siblings) and parsing stops
    /// at the node cap, so a crafted page cannot exhaust the
    /// stack or memory. Real search/detail pages sit far below
    /// both limits.
    static let maxDepth = 256
    static let maxNodes = 60_000

    static func parse(_ html: String) -> HNode {
        let root = HNode(tag: "#root")
        var stack = [root]
        var nodeCount = 0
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
                    // Only unwind to a tag that is actually open;
                    // an unmatched close must not pop the stack
                    // back to the root and lose the document.
                    if let index = stack.lastIndex(where: { $0.tag == tag }),
                       index > 0 {
                        stack.removeLast(stack.count - index)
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
                   stack.count > 1, stack.last?.tag == tag {
                    stack.removeLast()
                }
                nodeCount += 1
                if nodeCount > maxNodes { break }
                let node = HNode(tag: tag)
                node.parent = stack.last
                if parts.count > 1 {
                    // Attribute text is bounded before the regex
                    // scan; real tags are far shorter than this.
                    node.attrs = parseAttrs(
                        String(parts[1].prefix(8_192)))
                }
                stack.last?.children.append(node)
                if tag == "script" || tag == "style" {
                    if let end = html.range(of: "</\(tag)>", options: .caseInsensitive,
                                            range: i..<html.endIndex) {
                        i = end.upperBound
                    }
                    continue
                }
                if !selfClosing && !voidTags.contains(tag)
                    && stack.count < maxDepth {
                    stack.append(node)
                }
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
            if attrs.count >= 64 { break }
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
    /// Rule-supplied expressions are bounded so a crafted rule
    /// cannot turn evaluation into unbounded work.
    static let maxExpressionLength = 4_096
    static let maxResults = 20_000

    static func eval(_ expr: String, context: HNode) -> [HNode] {
        guard expr.count <= maxExpressionLength else { return [] }
        var out: [HNode] = []
        for part in splitUnion(expr).prefix(16) {
            out.append(contentsOf: evalPath(part.trimmingCharacters(in: .whitespaces),
                                          context: context))
            if out.count >= maxResults { break }
        }
        var seen = Set<ObjectIdentifier>()
        return Array(out.filter {
            seen.insert(ObjectIdentifier($0)).inserted
        }.prefix(maxResults))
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
        for (descendant, step) in steps(path).prefix(64) {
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
            current = Array(next.filter {
                seen.insert(ObjectIdentifier($0)).inserted
            }.prefix(maxResults))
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
        guard let root, !path.isEmpty, path.count <= 1_024 else { return [] }
        var current: [Any] = [root]
        var rest = path
        if rest.hasPrefix("$") { rest = String(rest.dropFirst()) }
        var steps = 0
        while !rest.isEmpty {
            steps += 1
            if steps > 128 || current.isEmpty { break }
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
                current = current.flatMap { value -> [Any] in
                    if let a = value as? [Any] { return a }
                    if let d = value as? [String: Any] { return Array(d.values) }
                    return []
                }
            } else if rest.hasPrefix("["),
                      let close = rest.firstIndex(of: "]"),
                      let idx = Int(rest[rest.index(after: rest.startIndex)..<close]) {
                rest = String(rest[rest.index(after: close)...])
                // A negative index is invalid here, not
                // from-the-end: indexing with it would trap.
                guard idx >= 0 else { return [] }
                current = current.compactMap { value in
                    guard let a = value as? [Any], idx < a.count else { return nil }
                    return a[idx]
                }
            } else { break }
            // Wildcard steps can multiply the working set;
            // bound it instead of following a crafted path
            // into exponential blow-up.
            if current.count > 10_000 {
                current = Array(current.prefix(10_000))
            }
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

// MARK: - Bounded, public-network-only fetching for rule URLs
//
// Rule files are remote-supplied configuration: every URL and
// header in them is untrusted. All rule-driven requests go
// through here instead of Net, so that:
//  - only http/https URLs on public hosts are fetched (no
//    loopback, private, link-local, CGNAT, documentation or
//    otherwise non-global addresses, whether written as a
//    literal, an obfuscated numeric host, a local hostname, a
//    name resolving to such an address, or a redirect target);
//  - only whitelisted headers are sent, with no control
//    characters, and credential-like headers are dropped when
//    a redirect crosses hosts or downgrades to http;
//  - responses are capped while streaming, not after the whole
//    body has already been downloaded into memory.
// DNS is checked before connecting and again on every redirect
// hop. A name could still be rebound between the check and the
// connection (URLSession resolves independently); pinning the
// checked address would break TLS name validation, so that
// residual window is accepted and noted rather than hidden.

enum RuleNet {
    static let maxResponseBytes = 8 * 1024 * 1024
    static let maxRequestBodyBytes = 256 * 1024

    private static let canonicalHeaders: [String: String] = [
        "accept": "Accept",
        "accept-language": "Accept-Language",
        "apikey": "apikey",
        "authorization": "Authorization",
        "connect-protocol-version": "Connect-Protocol-Version",
        "content-type": "Content-Type",
        "origin": "Origin",
        "referer": "Referer",
        "user-agent": "User-Agent",
        "x-api-key": "X-Api-Key",
        "x-bangumi-app": "x-bangumi-app",
        "x-requested-with": "X-Requested-With",
    ]
    private static let sensitiveHeaders: Set<String> = [
        "Authorization", "apikey", "X-Api-Key",
    ]

    /// Whitelist filter applied to every rule-supplied header
    /// set, whatever the caller assembled. Host, Cookie,
    /// Content-Length and friends can never be set by a rule.
    static func sanitizedHeaders(
        _ headers: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for (name, value) in headers {
            let key = name.lowercased()
                .trimmingCharacters(in: .whitespaces)
            guard let canonical = canonicalHeaders[key],
                  value.count <= 2_048,
                  value.unicodeScalars.allSatisfy({
                      $0.value >= 0x20 && $0.value != 0x7F
                  }) else { continue }
            out[canonical] = value
        }
        return out
    }

    /// Strict percent-encoding for values a rule template
    /// substitutes into a URL: nothing in the value can break
    /// out into extra path segments or query parameters.
    static func enc(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(
            withAllowedCharacters: allowed) ?? ""
    }

    // MARK: Host validation

    static func validatedURL(_ string: String) -> URL? {
        let trimmed = string.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard trimmed.count <= 8_192,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !host.isEmpty,
              !host.contains("%") else { return nil }
        if let port = url.port, !(1...65_535).contains(port) {
            return nil
        }
        guard isPublicHost(host) else { return nil }
        return url
    }

    static func isPublicHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasSuffix(".") { host = String(host.dropLast()) }
        guard !host.isEmpty, host.count <= 253 else { return false }
        if host.contains(":") {
            guard let bytes = ipv6Bytes(host) else { return false }
            return isPublicIPv6(bytes)
        }
        if isNumericHost(host) {
            // Only the canonical dotted quad is accepted, so
            // 2130706433, 0x7f000001, 0177.0.0.1 and 127.1
            // cannot slip a loopback past a parser difference.
            guard let bytes = canonicalIPv4(host) else { return false }
            return isPublicIPv4(bytes)
        }
        // A public rule host is a dotted name; a bare label
        // (router, nas, localhost) is a local-network name.
        guard host.contains(".") else { return false }
        let localSuffixes = [".localhost", ".local", ".internal",
                             ".lan", ".home", ".corp", ".intranet",
                             ".invalid", ".test", ".example"]
        if localSuffixes.contains(where: { host.hasSuffix($0) }) {
            return false
        }
        for label in host.split(separator: ".",
                                omittingEmptySubsequences: false) {
            guard !label.isEmpty, label.count <= 63,
                  !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.allSatisfy({
                      $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_"
                  }) else { return false }
        }
        return true
    }

    private static func isNumericHost(_ host: String) -> Bool {
        host.split(separator: ".", omittingEmptySubsequences: false)
            .allSatisfy { part in
                if part.hasPrefix("0x") {
                    return part.count > 2 && part.dropFirst(2)
                        .allSatisfy { $0.isHexDigit }
                }
                return !part.isEmpty && part.allSatisfy { $0.isNumber }
            }
    }

    private static func canonicalIPv4(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".",
                               omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        for part in parts {
            guard part.count <= 3,
                  part.count == 1 || !part.hasPrefix("0"),
                  let value = UInt8(part) else { return nil }
            bytes.append(value)
        }
        return bytes
    }

    private static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        let ok = host.withCString {
            inet_pton(AF_INET6, $0, &address) == 1
        }
        guard ok else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    /// `allowBenchmarkRange` is only for DNS answers: proxy
    /// setups using fake-IP DNS answer public names from
    /// 198.18.0.0/15 and intercept the connection themselves.
    /// A rule naming that range literally is still refused.
    static func isPublicIPv4(_ bytes: [UInt8],
                             allowBenchmarkRange: Bool = false) -> Bool {
        guard bytes.count == 4 else { return false }
        let a = bytes[0], b = bytes[1], c = bytes[2]
        if a == 0 || a == 10 || a == 127 { return false }
        if a == 100 && (64...127).contains(b) { return false }
        if a == 169 && b == 254 { return false }
        if a == 172 && (16...31).contains(b) { return false }
        if a == 192 && b == 0 { return false }
        if a == 192 && b == 88 && c == 99 { return false }
        if a == 192 && b == 168 { return false }
        if a == 198 && (b == 18 || b == 19) {
            return allowBenchmarkRange
        }
        if a == 198 && b == 51 && c == 100 { return false }
        if a == 203 && b == 0 && c == 113 { return false }
        if a >= 224 { return false }
        return true
    }

    static func isPublicIPv6(_ bytes: [UInt8],
                             allowBenchmarkRange: Bool = false) -> Bool {
        guard bytes.count == 16 else { return false }
        // IPv4-mapped / compatible and NAT64 forms are judged
        // by the IPv4 address they embed.
        if bytes[0..<10].allSatisfy({ $0 == 0 })
            && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return isPublicIPv4(Array(bytes[12..<16]),
                                allowBenchmarkRange: allowBenchmarkRange)
        }
        if bytes[0..<12].allSatisfy({ $0 == 0 }) {
            return isPublicIPv4(Array(bytes[12..<16]),
                                allowBenchmarkRange: allowBenchmarkRange)
        }
        if bytes[0] == 0x00 && bytes[1] == 0x64
            && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy({ $0 == 0 }) {
            return isPublicIPv4(Array(bytes[12..<16]),
                                allowBenchmarkRange: allowBenchmarkRange)
        }
        if bytes[0] == 0xFF { return false }              // multicast
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            return false                                  // link-local
        }
        if (bytes[0] & 0xFE) == 0xFC { return false }    // unique-local
        if bytes[0] == 0x20 && bytes[1] == 0x01
            && bytes[2] == 0x0D && bytes[3] == 0xB8 {
            return false                                  // documentation
        }
        if bytes[0] == 0x20 && bytes[1] == 0x01
            && bytes[2] == 0x00 && bytes[3] == 0x00 {
            return false                                  // Teredo
        }
        if bytes[0] == 0x20 && bytes[1] == 0x02 {
            return false                                  // 6to4
        }
        // Everything else must be global unicast 2000::/3.
        return (bytes[0] & 0xE0) == 0x20
    }

    // MARK: DNS check

    private static var dnsCache: [String: (Date, Bool)] = [:]
    private static let dnsLock = NSLock()

    static func resolvesToPublicAddress(host: String) async -> Bool {
        if host.contains(":") || isNumericHost(host) {
            return isPublicHost(host)
        }
        dnsLock.lock()
        if let (date, ok) = dnsCache[host],
           Date().timeIntervalSince(date) < 60 {
            dnsLock.unlock()
            return ok
        }
        dnsLock.unlock()
        let ok = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: resolve(host))
            }
        }
        dnsLock.lock()
        if dnsCache.count > 512 { dnsCache = [:] }
        dnsCache[host] = (Date(), ok)
        dnsLock.unlock()
        return ok
    }

    /// Every answer must be public: if a name returns both a
    /// public and a private address, URLSession might pick
    /// either, so the name is refused outright.
    private static func resolve(_ host: String) -> Bool {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC,
                             ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil,
                             ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0,
              let first = result else { return false }
        defer { freeaddrinfo(first) }
        var current: UnsafeMutablePointer<addrinfo>? = first
        var sawAddress = false
        while let info = current {
            if let address = info.pointee.ai_addr {
                if info.pointee.ai_family == AF_INET {
                    sawAddress = true
                    var sin = address.withMemoryRebound(
                        to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    let bytes = withUnsafeBytes(of: &sin.sin_addr) {
                        Array($0)
                    }
                    if !isPublicIPv4(bytes, allowBenchmarkRange: true) {
                        return false
                    }
                } else if info.pointee.ai_family == AF_INET6 {
                    sawAddress = true
                    var sin6 = address.withMemoryRebound(
                        to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                    let bytes = withUnsafeBytes(of: &sin6.sin6_addr) {
                        Array($0)
                    }
                    if !isPublicIPv6(bytes, allowBenchmarkRange: true) {
                        return false
                    }
                }
            }
            current = info.pointee.ai_next
        }
        return sawAddress
    }

    // MARK: Fetching

    private final class FetchDelegate: NSObject, URLSessionDataDelegate {
        private struct State {
            var data = Data()
            var response: HTTPURLResponse?
            var limit: Int
            var continuation:
                CheckedContinuation<(Data, HTTPURLResponse)?, Never>
        }
        private var states: [Int: State] = [:]
        private let lock = NSLock()

        func register(
            task: URLSessionDataTask, limit: Int,
            continuation:
                CheckedContinuation<(Data, HTTPURLResponse)?, Never>) {
            lock.lock()
            states[task.taskIdentifier] = State(
                limit: limit, continuation: continuation)
            lock.unlock()
        }

        private func finish(task: URLSessionTask,
                            result: (Data, HTTPURLResponse)?) {
            lock.lock()
            let state = states.removeValue(forKey: task.taskIdentifier)
            lock.unlock()
            state?.continuation.resume(returning: result)
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void) {
            // Redirects are followed manually in `data` so each
            // hop is re-validated before it is requested.
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler:
                @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                return
            }
            lock.lock()
            states[dataTask.taskIdentifier]?.response = http
            let limit = states[dataTask.taskIdentifier]?.limit ?? 0
            lock.unlock()
            if http.expectedContentLength > Int64(limit) {
                completionHandler(.cancel)
            } else {
                completionHandler(.allow)
            }
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive data: Data) {
            lock.lock()
            let overLimit = states[dataTask.taskIdentifier].map {
                $0.data.count + data.count > $0.limit
            } ?? true
            if !overLimit {
                states[dataTask.taskIdentifier]?.data.append(data)
            }
            lock.unlock()
            if overLimit { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didCompleteWithError error: Error?) {
            lock.lock()
            let state = states[task.taskIdentifier]
            lock.unlock()
            if error != nil {
                finish(task: task, result: nil)
            } else if let state, let response = state.response {
                finish(task: task, result: (state.data, response))
            } else {
                finish(task: task, result: nil)
            }
        }
    }

    private static let fetchDelegate = FetchDelegate()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config,
                          delegate: RuleNet.fetchDelegate, delegateQueue: nil)
    }()

    static func data(_ urlString: String, method: String = "GET",
                     headers: [String: String] = [:],
                     body: Data? = nil,
                     maxBytes: Int = maxResponseBytes) async -> Data? {
        let upperMethod = method.uppercased()
        guard upperMethod == "GET" || upperMethod == "POST",
              (body?.count ?? 0) <= maxRequestBodyBytes else { return nil }
        var currentURL = urlString
        var currentMethod = upperMethod
        var currentBody = body
        var currentHeaders = sanitizedHeaders(headers)
        for hop in 0...5 {
            guard let url = validatedURL(currentURL),
                  let host = url.host?.lowercased(),
                  await resolvesToPublicAddress(host: host) else {
                return nil
            }
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.httpMethod = currentMethod
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            if currentHeaders["User-Agent"] == nil {
                request.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
            }
            for (name, value) in currentHeaders {
                request.setValue(value, forHTTPHeaderField: name)
            }
            request.httpBody = currentBody
            let result: (Data, HTTPURLResponse)? =
                await withCheckedContinuation { continuation in
                    let task = session.dataTask(with: request)
                    fetchDelegate.register(task: task, limit: maxBytes,
                                           continuation: continuation)
                    task.resume()
                }
            guard let (data, http) = result else { return nil }
            if [301, 302, 303, 307, 308].contains(http.statusCode),
               let location = http.value(
                   forHTTPHeaderField: "Location"),
               !location.isEmpty {
                guard hop < 5,
                      let next = URL(string: location, relativeTo: url)?
                          .absoluteString,
                      let nextURL = validatedURL(next),
                      let nextHost = nextURL.host?.lowercased()
                else { return nil }
                if nextHost != host
                    || (url.scheme?.lowercased() == "https"
                        && nextURL.scheme?.lowercased() == "http") {
                    for name in sensitiveHeaders {
                        currentHeaders.removeValue(forKey: name)
                    }
                }
                if http.statusCode == 303
                    || ((http.statusCode == 301 || http.statusCode == 302)
                        && currentMethod == "POST") {
                    currentMethod = "GET"
                    currentBody = nil
                    currentHeaders.removeValue(forKey: "Content-Type")
                }
                currentURL = next
                continue
            }
            guard (200..<400).contains(http.statusCode) else { return nil }
            return data
        }
        return nil
    }

    static func text(_ urlString: String,
                     headers: [String: String] = [:],
                     maxBytes: Int = maxResponseBytes) async -> String? {
        guard let data = await data(urlString, headers: headers,
                                    maxBytes: maxBytes) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func postForm(_ urlString: String,
                         fields: [URLQueryItem],
                         headers: [String: String] = [:]) async -> String? {
        let body = fields.map {
            "\(enc($0.name))=\(enc($0.value ?? ""))"
        }.joined(separator: "&")
        var allHeaders = headers
        if sanitizedHeaders(allHeaders)["Content-Type"] == nil {
            allHeaders["Content-Type"] =
                "application/x-www-form-urlencoded"
        }
        guard let data = await data(urlString, method: "POST",
                                    headers: allHeaders,
                                    body: body.data(using: .utf8))
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func json(_ urlString: String,
                     headers: [String: String] = [:]) async -> Any? {
        guard let data = await data(urlString, headers: headers),
              jsonNestingWithinLimit(data) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func postJSON(_ urlString: String, body: [String: Any],
                         headers: [String: String] = [:]) async -> Any? {
        guard let bodyData = try? JSONSerialization.data(
                withJSONObject: body) else { return nil }
        var allHeaders = headers
        if sanitizedHeaders(allHeaders)["Content-Type"] == nil {
            allHeaders["Content-Type"] = "application/json"
        }
        guard let data = await data(urlString, method: "POST",
                                    headers: allHeaders, body: bodyData),
              jsonNestingWithinLimit(data) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// Deeply nested JSON is refused before any parser sees it,
    /// so neither JSONSerialization nor the recursive JSONValue
    /// decoder can be driven into stack exhaustion by a crafted
    /// response or rule file.
    static func jsonNestingWithinLimit(_ data: Data,
                                       limit: Int = 128) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped { escaped = false }
                else if byte == 0x5C { escaped = true }
                else if byte == 0x22 { inString = false }
                continue
            }
            switch byte {
            case 0x22: inString = true
            case 0x7B, 0x5B:
                depth += 1
                if depth > limit { return false }
            case 0x7D, 0x5D:
                depth -= 1
                if depth < 0 { return false }
            default: break
            }
        }
        return true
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
    /// owner/repo parsed from repoURL for the GitHub contents
    /// API. Strictly validated: the slug is interpolated into
    /// an api.github.com URL, so it must be exactly two plain
    /// path components from a github.com address (or bare
    /// owner/repo), never carrying a query, fragment, userinfo
    /// or extra segments that could redirect the request.
    var repoSlug: String? {
        var trimmed = repoURL.trimmingCharacters(in: .whitespaces)
        if trimmed.contains("://") {
            guard let url = URL(string: trimmed),
                  url.scheme?.lowercased() == "https",
                  url.host?.lowercased() == "github.com",
                  url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil else { return nil }
            trimmed = url.path
        }
        trimmed = trimmed.trimmingCharacters(
            in: CharacterSet(charactersIn: "/"))
        if trimmed.hasSuffix(".git") {
            trimmed = String(trimmed.dropLast(4))
        }
        let parts = trimmed.split(separator: "/",
                                  omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let allowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "-._"))
        for part in parts {
            guard !part.isEmpty, part.count <= 100,
                  part != ".", part != "..",
                  part.unicodeScalars.allSatisfy({
                      allowed.contains($0)
                  }) else { return nil }
        }
        return "\(parts[0])/\(parts[1])"
    }

    private var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("rules-cache.json")
    }

    /// First rule wins per name; blank or overlong names are
    /// dropped and the set is capped. `all` therefore always
    /// has unique names, which the source list relies on when
    /// building name-keyed dictionaries and row identities —
    /// a duplicated name in an imported set must not crash it.
    static func deduplicated(_ rules: [SourceRule]) -> [SourceRule] {
        var seen = Set<String>()
        var out: [SourceRule] = []
        for var rule in rules {
            let name = rule.name.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.count <= 128,
                  seen.insert(name).inserted else { continue }
            rule.name = name
            out.append(rule)
            if out.count >= 1_000 { break }
        }
        return out
    }

    private static func decodeRules(_ data: Data) -> [SourceRule]? {
        guard data.count <= 8 * 1024 * 1024,
              RuleNet.jsonNestingWithinLimit(data, limit: 64),
              let rules = try? JSONDecoder().decode(
                  [SourceRule].self, from: data) else { return nil }
        let cleaned = deduplicated(rules)
        return cleaned.isEmpty ? nil : cleaned
    }

    init() {
        if let data = try? Data(contentsOf: cacheURL),
           let rules = Self.decodeRules(data) {
            all = Self.sorted(rules)
        } else if let url = Bundle.main.url(forResource: "rules", withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let rules = Self.decodeRules(data) {
            all = Self.sorted(rules)
        }
        let ts = UserDefaults.standard.double(forKey: "rulesUpdatedAt")
        if ts > 0 { updatedAt = Date(timeIntervalSince1970: ts) }
    }
    static func sorted(_ rules: [SourceRule]) -> [SourceRule] {
        deduplicated(rules).sorted { a, b in
            let ia = priority.firstIndex(of: a.name) ?? Int.max
            let ib = priority.firstIndex(of: b.name) ?? Int.max
            if ia != ib { return ia < ib }
            return a.name.lowercased() < b.name.lowercased()
        }
    }
    /// Replace the rule set only with a non-empty, deduplicated
    /// set that encodes cleanly; the cache write is atomic so
    /// an interrupted write cannot leave a torn file that the
    /// next launch would silently fall back from.
    @discardableResult
    private func persist(_ rules: [SourceRule]) -> Bool {
        let cleaned = Self.deduplicated(rules)
        guard !cleaned.isEmpty,
              let data = try? JSONEncoder().encode(cleaned) else {
            return false
        }
        if let old = try? Data(contentsOf: cacheURL), !old.isEmpty {
            try? old.write(to: cacheURL.appendingPathExtension("bak"),
                           options: .atomic)
        }
        all = Self.sorted(cleaned)
        try? data.write(to: cacheURL, options: .atomic)
        updatedAt = Date()
        UserDefaults.standard.set(updatedAt!.timeIntervalSince1970, forKey: "rulesUpdatedAt")
        SourceCache.shared.clear()
        return true
    }
    /// One-tap update from the configured rules repo on GitHub.
    /// The whole set is replaced only when the listing and
    /// nearly every rule file arrive intact; a partial download
    /// (rate limit, dropped connections) keeps the current set
    /// instead of persisting a truncated one.
    func updateFromGitHub() async {
        busy = true; defer { busy = false }
        status = L.t("updatingRules")
        guard let slug = repoSlug,
              let listData = await RuleNet.data(
                  "https://api.github.com/repos/\(slug)/contents",
                  headers: ["User-Agent": "Suzuhana/1.0",
                            "Accept": "application/vnd.github+json"],
                  maxBytes: 2 * 1024 * 1024),
              RuleNet.jsonNestingWithinLimit(listData, limit: 64),
              let list = (try? JSONSerialization.jsonObject(
                  with: listData)) as? [[String: Any]] else {
            status = L.t("ruleUpdateFail"); return
        }
        // Only rule files served by GitHub itself are fetched,
        // whatever download_url values the listing contains.
        let urls = list.prefix(500).compactMap { entry -> String? in
            guard (entry["name"] as? String)?.hasSuffix(".json") == true,
                  let raw = entry["download_url"] as? String,
                  let url = RuleNet.validatedURL(raw),
                  url.scheme?.lowercased() == "https",
                  let host = url.host?.lowercased(),
                  host == "raw.githubusercontent.com"
                    || host == "github.com" else { return nil }
            return raw
        }.sorted()
        guard urls.count >= 10 else {
            status = L.t("ruleUpdateFail"); return
        }
        var fetched: [(Int, SourceRule)] = []
        var index = 0
        while index < urls.count {
            let chunk = Array(urls[index..<min(index + 8, urls.count)])
            let base = index
            await withTaskGroup(of: (Int, SourceRule?).self) { group in
                for (offset, url) in chunk.enumerated() {
                    group.addTask {
                        guard let data = await RuleNet.data(
                                url, maxBytes: 1024 * 1024),
                              RuleNet.jsonNestingWithinLimit(
                                  data, limit: 64),
                              let rule = try? JSONDecoder().decode(
                                  SourceRule.self, from: data)
                        else { return (base + offset, nil) }
                        return (base + offset, rule)
                    }
                }
                for await (position, rule) in group {
                    if let rule { fetched.append((position, rule)) }
                }
            }
            index += chunk.count
        }
        let rules = Self.deduplicated(
            fetched.sorted { $0.0 < $1.0 }.map { $0.1 })
        // Require a near-complete fetch, and never let an
        // update shrink a healthy set to a fraction of itself.
        guard fetched.count * 5 >= urls.count * 4,
              rules.count >= 10,
              all.count < 20 || rules.count * 2 >= all.count,
              persist(rules) else {
            status = L.t("ruleUpdateFail"); return
        }
        status = "\(L.t("rulesUpdated")) \(rules.count)"
    }
    /// Import from a pasted URL: a JSON array of rules replaces
    /// the set; a single rule object merges by name. The URL
    /// itself is held to the same public-network rule as every
    /// rule-driven request, and the body is size-capped.
    func importFromURL(_ urlString: String) async {
        busy = true; defer { busy = false }
        status = L.t("updatingRules")
        guard let data = await RuleNet.data(
                urlString.trimmingCharacters(in: .whitespaces),
                maxBytes: 4 * 1024 * 1024),
              RuleNet.jsonNestingWithinLimit(data, limit: 64) else {
            status = L.t("ruleUpdateFail"); return
        }
        if let rules = Self.decodeRules(data) {
            // A pasted URL must not silently shrink a healthy
            // set to a handful of rules; single-rule import
            // below merges instead.
            guard rules.count >= 10,
                  all.count < 20 || rules.count * 2 >= all.count else {
                status = L.t("ruleUpdateFail"); return
            }
            if persist(rules) {
                status = "\(L.t("rulesUpdated")) \(all.count)"
            } else {
                status = L.t("ruleUpdateFail")
            }
        } else if let rule = try? JSONDecoder().decode(
                SourceRule.self, from: data),
                  !rule.name.trimmingCharacters(
                      in: .whitespaces).isEmpty {
            var merged = all.filter {
                $0.name != rule.name.trimmingCharacters(in: .whitespaces)
            }
            merged.append(rule)
            if persist(merged) {
                status = "\(L.t("rulesUpdated")) \(all.count)"
            } else {
                status = L.t("ruleUpdateFail")
            }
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
    func set(_ key: String, _ value: [SourceResult]) {
        // An empty result is usually a transient failure;
        // caching it would suppress the source for 30 minutes.
        guard !value.isEmpty else { return }
        if store.count >= 200, store[key] == nil,
           let oldest = store.min(by: { $0.value.0 < $1.value.0 })?.key {
            store.removeValue(forKey: oldest)
        }
        store[key] = (Date(), value)
    }
    func clear() { store = [:] }
}

enum RuleEngine {
    static func headers(_ rule: SourceRule) -> [String: String] {
        var h: [String: String] = [:]
        if let ua = rule.userAgent, !ua.isEmpty { h["User-Agent"] = ua }
        // A referer is only sent when it is itself a public
        // http/https URL; anything else is dropped rather than
        // leaked to the search host as a header value.
        if let ref = rule.referer, !ref.isEmpty,
           RuleNet.validatedURL(ref) != nil {
            h["Referer"] = ref
        }
        return RuleNet.sanitizedHeaders(h)
    }

    static func safeReferer(_ rule: SourceRule) -> String {
        headers(rule)["Referer"] ?? ""
    }

    static func absolute(_ href: String, base: String?) -> String {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = URL(string: trimmed)?.scheme?.lowercased(),
           !scheme.isEmpty {
            return trimmed
        }
        guard let base, let b = URL(string: base) else { return trimmed }
        if trimmed.hasPrefix("//") {
            let scheme = b.scheme?.lowercased() ?? "https"
            return "\(scheme):\(trimmed)"
        }
        if let u = URL(string: trimmed, relativeTo: b) {
            return u.absoluteString
        }
        let encoded = trimmed.replacingOccurrences(of: " ", with: "%20")
        return URL(string: encoded, relativeTo: b)?.absoluteString
            ?? trimmed
    }

    /// Episode and detail links come from remote pages: only
    /// public http/https links are handed on for resolution or
    /// playback, so a crafted page cannot aim the player or
    /// resolver at a local-network address.
    static func isPublicLink(_ urlString: String) -> Bool {
        RuleNet.validatedURL(urlString) != nil
    }

    /// Search one rule; returns source results with episode lists.
    static func search(rule: SourceRule, keyword: String) async -> [SourceResult] {
        if rule.searchMode == "api", let config = rule.searchApiConfig {
            return await apiSearch(rule: rule, config: config, keyword: keyword)
        }
        guard let searchURL = rule.searchURL, !searchURL.isEmpty else { return [] }
        let filled = searchURL.replacingOccurrences(
            of: "@keyword", with: RuleNet.enc(keyword))
        let html: String?
        if rule.usePost == true, let comps = URLComponents(string: filled) {
            var post = URLComponents()
            post.scheme = comps.scheme; post.host = comps.host
            post.port = comps.port; post.path = comps.path
            html = await RuleNet.postForm(post.string ?? filled,
                                      fields: comps.queryItems ?? [],
                                      headers: headers(rule))
        } else {
            html = await RuleNet.text(filled, headers: headers(rule))
        }
        guard let html else { return [] }
        let doc = HTMLParser.parse(html)
        let items = XPath.eval(rule.searchList ?? "", context: doc)
        var out: [SourceResult] = []
        for item in items.prefix(6) {
            let nameNode = XPath.eval(rule.searchName ?? "", context: item).first
            let resultNode = XPath.eval(rule.searchResult ?? "", context: item).first
            let title = String((nameNode?.text ?? "").prefix(512))
            let href = resultNode?.attrs["href"] ?? nameNode?.attrs["href"] ?? ""
            guard !title.isEmpty, !href.isEmpty else { continue }
            let detailURL = absolute(href, base: rule.baseURL)
            guard isPublicLink(detailURL) else { continue }
            let roads = await chapters(rule: rule, source: detailURL)
            for (i, road) in roads.enumerated() where !road.episodes.isEmpty {
                out.append(SourceResult(
                    rule: rule.name, title: title,
                    road: roadName(road.name, index: i, count: roads.count),
                    episodes: road.episodes, legacy: rule.useLegacyParser == true,
                    referer: safeReferer(rule)))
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
        guard let html = await RuleNet.text(source, headers: headers(rule)) else { return [] }
        let doc = HTMLParser.parse(html)
        let roadNodes = XPath.eval(rule.chapterRoads ?? "", context: doc)
        var roads: [(name: String, episodes: [Episode])] = []
        for road in roadNodes.prefix(64) {
            var eps: [Episode] = []
            var seen = Set<String>()
            for node in XPath.eval(rule.chapterResult ?? "", context: road) {
                let href = node.attrs["href"] ?? ""
                let name = String(node.text.prefix(512))
                let episodeURL = absolute(href, base: rule.baseURL)
                guard !href.isEmpty, !name.isEmpty,
                      isPublicLink(episodeURL),
                      seen.insert(episodeURL).inserted
                else { continue }
                eps.append(Episode(name: name, url: episodeURL))
                if eps.count >= 10_000 { break }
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

    /// Single-pass placeholder substitution: a substituted
    /// value containing "@source" or similar is never
    /// re-scanned, so remote data cannot trigger a second
    /// round of replacement.
    static func fill(_ template: String, _ values: [String: String]) -> String {
        var out = ""
        var rest = Substring(template)
        while let at = rest.firstIndex(of: "@") {
            out += rest[..<at]
            let tail = rest[rest.index(after: at)...]
            let name = tail.prefix {
                $0.isLetter || $0.isNumber || $0 == "_"
            }
            if let value = values[String(name)], !name.isEmpty {
                out += value
                rest = tail.dropFirst(name.count)
            } else {
                out += "@"
                rest = tail
            }
        }
        out += rest
        return out
    }

    static func apiRequest(rule: SourceRule, config: SourceRule.ApiConfig,
                           values: [String: String]) async -> Any? {
        guard let request = config.request, let rawURL = request.url,
              rawURL.count <= 8_192 else { return nil }
        // Values substituted into the URL itself are encoded so
        // a keyword or remote-supplied source id cannot inject
        // path segments, a query string or a different host.
        var urlValues = values
        for key in ["keyword", "source"] {
            if let value = urlValues[key] {
                urlValues[key] = RuleNet.enc(value)
            }
        }
        var url = fill(rawURL, urlValues)
        var headers = headers(rule)
        for (k, v) in request.headers ?? [:] { headers[k] = fill(v, values) }
        headers = RuleNet.sanitizedHeaders(headers)
        if let query = request.query, !query.isEmpty {
            let pairs = query.sorted { $0.key < $1.key }.map { k, v in
                "\(RuleNet.enc(k))=\(RuleNet.enc(fill(v.text, values)))"
            }.joined(separator: "&")
            url += (url.contains("?") ? "&" : "?") + pairs
        }
        let method = (request.method ?? "GET").uppercased()
        if method == "POST" {
            var body: [String: Any] = [:]
            for (k, v) in request.body ?? [:] {
                if case .string(let s) = v { body[k] = fill(s, values) }
                else { body[k] = v.any }
            }
            return await RuleNet.postJSON(url, body: body, headers: headers)
        }
        guard method == "GET" else { return nil }
        return await RuleNet.json(url, headers: headers)
    }

    static func apiSearch(rule: SourceRule, config: SourceRule.ApiConfig,
                          keyword: String) async -> [SourceResult] {
        guard let root = await apiRequest(rule: rule, config: config,
                                          values: ["keyword": keyword])
        else { return [] }
        let list = JSONPath.eval(config.listPath ?? "", root: root)
        var out: [SourceResult] = []
        for item in list.prefix(6) {
            let title = String(JSONPath.text(
                JSONPath.eval(config.namePath ?? "", root: item).first
            ).prefix(512))
            let source = JSONPath.text(JSONPath.eval(config.sourcePath ?? "", root: item).first)
            guard !title.isEmpty, !source.isEmpty,
                  source.count <= 2_048 else { continue }
            if rule.chapterMode == "api", let chapterConfig = rule.chapterApiConfig {
                let roads = await apiChapters(rule: rule, config: chapterConfig,
                                              source: source)
                for (i, road) in roads.enumerated() where !road.episodes.isEmpty {
                    out.append(SourceResult(
                        rule: rule.name, title: title,
                        road: roadName(road.name, index: i, count: roads.count),
                        episodes: road.episodes, legacy: rule.useLegacyParser == true,
                        referer: safeReferer(rule)))
                }
            } else {
                // API search + XPath chapters: build detail URL.
                let template = config.sourceTemplate ?? ""
                let detail = template.isEmpty ? source
                    : fill(template, ["source": RuleNet.enc(source)])
                let detailURL = absolute(detail, base: rule.baseURL)
                guard isPublicLink(detailURL) else { continue }
                let roads = await chapters(rule: rule, source: detailURL)
                for (i, road) in roads.enumerated() where !road.episodes.isEmpty {
                    out.append(SourceResult(
                        rule: rule.name, title: title,
                        road: roadName(road.name, index: i, count: roads.count),
                        episodes: road.episodes, legacy: rule.useLegacyParser == true,
                        referer: safeReferer(rule)))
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
            func separator(_ value: String?, _ fallback: String) -> String {
                guard let value, !value.isEmpty, value.count <= 16
                else { return fallback }
                return value
            }
            let roadSeparator = separator(config.roadSeparator, "$$$")
            let episodeSeparator = separator(config.episodeSeparator, "#")
            let fieldSeparator = separator(config.fieldSeparator, "$")
            let names = JSONPath.text(JSONPath.eval(config.roadNamesPath ?? "", root: root).first)
                .components(separatedBy: roadSeparator)
            let roadTexts = JSONPath.text(JSONPath.eval(config.roadEpisodesPath ?? "", root: root).first)
                .components(separatedBy: roadSeparator)
            // Road names come from the source itself
            // (e.g. giriGiriLove vod_play_from), never invented.
            return roadTexts.prefix(64).enumerated().map { index, road in
                let eps = road.components(separatedBy: episodeSeparator)
                    .prefix(10_000)
                    .compactMap { part -> Episode? in
                        let kv = part.components(separatedBy: fieldSeparator)
                        guard kv.count >= 2, kv[1].count <= 8_192,
                              isPublicLink(kv[1]) else { return nil }
                        var url = kv[1]
                        if let page = config.episodePage, let pageURL = page.url,
                           !pageURL.isEmpty, !Resolver.isMedia(url) {
                            let values = ["episodeUrl": url,
                                          "source": source]
                            url = fill(pageURL, [
                                "episodeUrl": RuleNet.enc(url),
                                "source": RuleNet.enc(source),
                            ])
                            if let query = page.query, !query.isEmpty {
                                let pairs = query
                                    .sorted { $0.key < $1.key }
                                    .map { k, v in
                                        RuleNet.enc(k) + "="
                                            + RuleNet.enc(
                                                fill(v.text, values))
                                    }.joined(separator: "&")
                                url += (url.contains("?") ? "&" : "?")
                                    + pairs
                            }
                        }
                        guard isPublicLink(url) else { return nil }
                        return Episode(
                            name: String(kv[0].prefix(512)), url: url)
                    }
                return (name: index < names.count
                            ? String(names[index].prefix(512)) : "",
                        episodes: eps)
            }.filter { !$0.episodes.isEmpty }
        }
        // Nested format.
        var roadItems = JSONPath.eval(config.roadsPath ?? "", root: root)
        if roadItems.isEmpty { roadItems = [root] }
        var roads: [(name: String, episodes: [Episode])] = []
        for (roadIndex, roadItem) in roadItems.prefix(64).enumerated() {
            var epItems = JSONPath.eval(config.episodesPath ?? "", root: roadItem)
            if epItems.isEmpty, config.episodesPath?.isEmpty ?? true {
                epItems = [roadItem]
            }
            var eps: [Episode] = []
            for (epIndex, epItem) in epItems.prefix(10_000).enumerated() {
                let name = String(JSONPath.text(
                    JSONPath.eval(config.episodeNamePath ?? "", root: epItem).first
                ).prefix(512))
                let epURL = JSONPath.text(JSONPath.eval(config.episodeUrlPath ?? "", root: epItem).first)
                guard epURL.count <= 8_192 else { continue }
                var url = epURL
                if let page = config.episodePage, let pageURL = page.url, !pageURL.isEmpty {
                    url = fill(pageURL, [
                        "source": RuleNet.enc(source),
                        "episodeUrl": RuleNet.enc(epURL),
                        "roadIndex": String(roadIndex),
                        "episodeNumber": String(epIndex + 1),
                    ])
                    if let query = page.query, !query.isEmpty {
                        let values = ["source": source, "episodeUrl": epURL,
                                      "roadIndex": String(roadIndex),
                                      "episodeNumber": String(epIndex + 1)]
                        let pairs = query.sorted { $0.key < $1.key }
                            .map { k, v in
                                RuleNet.enc(k) + "="
                                    + RuleNet.enc(fill(v.text, values))
                            }.joined(separator: "&")
                        url += (url.contains("?") ? "&" : "?") + pairs
                    }
                }
                guard !url.isEmpty, url.count <= 8_192 else { continue }
                // bnl episode path may be a JSON array string of streams.
                if url.hasPrefix("["), let d = url.data(using: .utf8),
                   RuleNet.jsonNestingWithinLimit(d, limit: 16),
                   let arr = try? JSONSerialization.jsonObject(with: d) as? [String],
                   let first = arr.first { url = first }
                let episodeURL = absolute(url, base: rule.baseURL)
                guard isPublicLink(episodeURL) else { continue }
                eps.append(Episode(
                    name: name.isEmpty ? "\(epIndex + 1)" : name,
                    url: episodeURL))
            }
            if !eps.isEmpty {
                let roadName = String(JSONPath.text(
                    JSONPath.eval(config.roadNamePath ?? "", root: roadItem).first
                ).prefix(512))
                roads.append((roadName, eps))
            }
        }
        return roads
    }
}
