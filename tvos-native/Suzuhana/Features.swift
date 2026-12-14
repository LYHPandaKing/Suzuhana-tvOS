import SwiftUI
import UIKit
import Security
import Network
import Darwin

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
        for encoding in [String.Encoding.utf8, .shiftJIS, .isoLatin1] {
            if let s = String(data: data, encoding: encoding) { return s }
        }
        return nil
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

// MARK: - Player subtitle sheet (QR upload + Jimaku)
//
// Opened from the UIKit transport-bar button, same architecture
// as the danmaku settings / download task sheets.

struct PlayerSubtitleView: View {
    let showTitle: String
    let japaneseTitle: String
    let episode: Int
    let loadedCount: Int
    let onLoad: ([SubtitleCue], String) -> Void
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss
    @StateObject private var server = SubtitleUploadServer()
    @State private var status = ""
    @State private var entries: [Jimaku.Entry] = []
    @State private var files: [Jimaku.FileItem] = []
    @State private var busy = false

    var body: some View {
        List {
            Section(L.t("externalSubtitle")) {
                if loadedCount > 0 {
                    Text("\(L.t("subtitleLoaded"))：\(loadedCount) \(L.t("countUnit"))")
                        .font(.headline)
                }
                Toggle(L.t("subtitleEnabled"), isOn: Binding(
                    get: { store.subtitleEnabled },
                    set: { store.subtitleEnabled = $0 }))
                LabeledContent(L.t("danmakuSize")) {
                    Text("\(Int(store.subtitleFontSize))")
                }
                Button("\(L.t("danmakuSize")) \(L.t("decrease"))") {
                    store.subtitleFontSize = max(24, store.subtitleFontSize - 4)
                }
                .disabled(store.subtitleFontSize <= 24)
                Button("\(L.t("danmakuSize")) \(L.t("increase"))") {
                    store.subtitleFontSize = min(72, store.subtitleFontSize + 4)
                }
                .disabled(store.subtitleFontSize >= 72)
            }
            Section(L.t("subtitleUploadQR")) {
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
            Section("Jimaku") {
                if Jimaku.apiKey == nil {
                    Text(L.t("jimakuNoKey")).foregroundColor(.secondary)
                } else {
                    Button(L.t("jimakuSearch")) {
                        Task { await searchJimaku() }
                    }
                    .disabled(busy)
                    if busy { ProgressView() }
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
                if !status.isEmpty {
                    Text(status).foregroundColor(.secondary)
                }
            }
            Section {
                Button(L.t("close")) { dismiss() }
            }
        }
        .navigationTitle(L.t("externalSubtitle"))
        .onAppear {
            server.onReceive = { name, text in
                let cues = SubtitleParser.parse(text)
                if cues.isEmpty {
                    status = L.t("subtitleParseFail")
                } else {
                    onLoad(cues, name)
                    status = "\(L.t("subtitleLoaded"))：\(name)（\(cues.count) \(L.t("countUnit"))）"
                }
            }
            server.start()
        }
        .onDisappear { server.stop() }
    }

    private func searchJimaku() async {
        busy = true
        defer { busy = false }
        files = []
        let query = japaneseTitle.isEmpty ? showTitle : japaneseTitle
        entries = await Jimaku.search(query)
        if entries.isEmpty && query != showTitle {
            entries = await Jimaku.search(showTitle)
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
            onLoad(cues, file.name)
            status = "\(L.t("subtitleLoaded"))：\(file.name)（\(cues.count) \(L.t("countUnit"))）"
        }
    }
}

// MARK: - Playback settings page (skip / speed / aspect / Jimaku key)

struct PlaybackSettingsView: View {
    @EnvironmentObject var store: AppStore
    @State private var jimakuKeyInput = ""
    @State private var jimakuStatus = ""

    var body: some View {
        List {
            Section(L.t("skipOpeningEnding")) {
                Toggle(L.t("skipEnabled"), isOn: Binding(
                    get: { store.skipEnabled },
                    set: { store.skipEnabled = $0 }))
                Text(L.t("skipHint")).foregroundColor(.secondary)
            }
            Section(L.t("playbackSpeed")) {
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
                Picker(L.t("aspectRatio"), selection: Binding(
                    get: { store.videoGravity },
                    set: { store.videoGravity = $0 })) {
                    Text(L.t("aspectOriginal")).tag("aspect")
                    Text(L.t("aspectFill")).tag("fill")
                    Text(L.t("aspectStretch")).tag("stretch")
                }
                .pickerStyle(.segmented)
            }
            Section(L.t("externalSubtitle")) {
                Toggle(L.t("subtitleEnabled"), isOn: Binding(
                    get: { store.subtitleEnabled },
                    set: { store.subtitleEnabled = $0 }))
                LabeledContent(L.t("danmakuSize")) {
                    Text("\(Int(store.subtitleFontSize))")
                }
                Button("\(L.t("danmakuSize")) \(L.t("decrease"))") {
                    store.subtitleFontSize = max(24, store.subtitleFontSize - 4)
                }
                .disabled(store.subtitleFontSize <= 24)
                Button("\(L.t("danmakuSize")) \(L.t("increase"))") {
                    store.subtitleFontSize = min(72, store.subtitleFontSize + 4)
                }
                .disabled(store.subtitleFontSize >= 72)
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
        }
        .navigationTitle(L.t("playbackSettings"))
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
        List {
            Section(L.t("exportData")) {
                Text("\(L.t("collect"))：\(store.favourites.count) · \(L.t("history"))：\(store.history.count)")
                    .foregroundColor(.secondary)
                Button(L.t("exportData")) {
                    Task { await export() }
                }
                .disabled(busy)
                if busy { ProgressView() }
                if !exportURL.isEmpty {
                    QRCodeView(text: exportURL)
                    Text(exportURL).foregroundColor(.secondary)
                    Text(L.t("exportHint")).foregroundColor(.secondary)
                }
            }
            Section(L.t("importData")) {
                TextField(L.t("importHint"), text: $importInput)
                Button(L.t("import")) {
                    Task { await importData() }
                }
                .disabled(busy
                    || importInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if !status.isEmpty {
                Section {
                    Text(status).foregroundColor(.secondary)
                }
            }
        }
        .navigationTitle(L.t("exportImport"))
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
