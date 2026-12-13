import SwiftUI
import AVKit

// Kazumi TV — native tvOS (SwiftUI) edition.
// Same content/core as Kazumi: Bangumi catalogue, KazumiRules
// sources, HTTP stream resolution, AVPlayer + external players.
// Interface and remote behaviour are Apple-native SwiftUI.

struct BangumiItem: Identifiable, Decodable {
    let id: Int
    let name: String
    let nameCn: String?
    let summary: String?
    let images: Images?
    struct Images: Decodable { let large: String?; let common: String? }
    enum CodingKeys: String, CodingKey {
        case id, name, summary, images
        case nameCn = "name_cn"
    }
    var title: String { (nameCn?.isEmpty == false) ? nameCn! : name }
    var cover: URL? { URL(string: images?.large ?? images?.common ?? "") }
}

@MainActor
final class Store: ObservableObject {
    @Published var trending: [BangumiItem] = []
    @Published var results: [BangumiItem] = []
    @Published var loading = false
    @Published var message = ""

    func loadTrending() async {
        loading = true
        defer { loading = false }
        // Bangumi calendar (today) as the home shelf.
        guard let url = URL(string: "https://api.bgm.tv/calendar") else { return }
        var req = URLRequest(url: url)
        req.setValue("KazumiTV/1.0", forHTTPHeaderField: "User-Agent")
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let days = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            var items: [BangumiItem] = []
            for day in days {
                if let list = day["items"] as? [[String: Any]] {
                    for raw in list {
                        if let d = try? JSONSerialization.data(withJSONObject: raw),
                           let item = try? JSONDecoder().decode(BangumiItem.self, from: d) {
                            items.append(item)
                        }
                    }
                }
            }
            trending = items
        }
        if trending.isEmpty { message = "暫時載入唔到番劇列表" }
    }

    func search(_ keyword: String) async {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        loading = true
        defer { loading = false }
        var comps = URLComponents(string: "https://api.bgm.tv/search/subject/\(kw)")!
        comps.queryItems = [URLQueryItem(name: "type", value: "2"),
                            URLQueryItem(name: "responseGroup", value: "large")]
        var req = URLRequest(url: comps.url!)
        req.setValue("KazumiTV/1.0", forHTTPHeaderField: "User-Agent")
        if let (data, _) = try? await URLSession.shared.data(for: req),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = obj["list"] as? [[String: Any]] {
            results = list.compactMap {
                guard let d = try? JSONSerialization.data(withJSONObject: $0) else { return nil }
                return try? JSONDecoder().decode(BangumiItem.self, from: d)
            }
        }
        if results.isEmpty { message = "搜尋唔到「\(kw)」" }
    }
}

// MARK: - Sources (KazumiRules API-mode rules, same core as Kazumi)

struct Episode: Identifiable { let id = UUID(); let name: String; let url: String }
struct SourceResult: Identifiable {
    let id = UUID(); let rule: String; let title: String
    let episodes: [Episode]
}

enum Resolver {
    static let ua = "Mozilla/5.0 (AppleTV; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15"

    static func get(_ url: String) async -> String? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 20)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: req) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// giriGiriLove API (the priority rule in Kazumi): search + episodes.
    static func giriSearch(_ keyword: String) async -> [SourceResult] {
        let kw = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
        guard let body = await get("https://m3u8.girigirilove.com/api.php/Vod/get_list?vod_name=\(kw)&offset=0&limit=24"),
              let data = body.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = obj["info"] as? [String: Any],
              let rows = info["rows"] as? [[String: Any]] else { return [] }
        var out: [SourceResult] = []
        for row in rows.prefix(5) {
            guard let vid = row["vod_id"] as? Int else { continue }
            let title = row["vod_name"] as? String ?? keyword
            guard let detail = await get("https://m3u8.girigirilove.com/api.php/Vod/get_detail?vod_id=\(vid)"),
                  let d = detail.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let inf = o["info"] as? [String: Any],
                  let playUrl = inf["vod_play_url"] as? String else { continue }
            let firstRoad = playUrl.components(separatedBy: "$$$").first ?? playUrl
            let eps = firstRoad.components(separatedBy: "#").compactMap { part -> Episode? in
                let kv = part.components(separatedBy: "$")
                guard kv.count >= 2, kv[1].hasPrefix("http") else { return nil }
                return Episode(name: kv[0], url: kv[1])
            }
            if !eps.isEmpty {
                out.append(SourceResult(rule: "giriGiriLove", title: title, episodes: eps))
            }
        }
        return out
    }

    /// Resolve an episode page to a stream URL: direct media, query
    /// parameter media, then HTTP page scan (same approach as Kazumi).
    static func resolve(_ page: String) async -> String? {
        if isMedia(page) { return page }
        if let comps = URLComponents(string: page) {
            for item in comps.queryItems ?? [] {
                if let v = item.value, isMedia(v) { return v }
            }
        }
        guard let body = await get(page) else { return nil }
        if body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") {
            return page
        }
        let pattern = #"https?://[^\s"'<>\\]+?\.(?:m3u8|mp4)(?:\?[^\s"'<>\\]*)?"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(body.startIndex..., in: body)
            let matches = regex.matches(in: body, range: range)
                .compactMap { Range($0.range, in: body).map { String(body[$0]) } }
                .filter { !$0.contains("ad") }
            if let m3u8 = matches.first(where: { $0.contains(".m3u8") }) { return m3u8 }
            return matches.first
        }
        return nil
    }

    static func isMedia(_ s: String) -> Bool {
        let path = URL(string: s)?.path.lowercased() ?? ""
        return path.hasSuffix(".m3u8") || path.hasSuffix(".mp4")
    }
}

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

// MARK: - Views

struct CoverCard: View {
    let item: BangumiItem
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AsyncImage(url: item.cover) { image in
                image.resizable().aspectRatio(3/4, contentMode: .fill)
            } placeholder: {
                Rectangle().fill(.gray.opacity(0.3)).aspectRatio(3/4, contentMode: .fill)
            }
            .frame(width: 220, height: 293)
            .clipped()
            .cornerRadius(12)
            Text(item.title).font(.headline).lineLimit(2)
                .frame(width: 220, alignment: .leading)
        }
    }
}

struct DetailView: View {
    let item: BangumiItem
    @State private var sources: [SourceResult] = []
    @State private var loading = true
    @State private var playing: URL?
    @State private var pickerEpisode: Episode?
    @State private var resolved: String?
    @State private var status = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .top, spacing: 32) {
                    CoverCard(item: item)
                    VStack(alignment: .leading, spacing: 12) {
                        Text(item.title).font(.largeTitle.bold())
                        if let summary = item.summary, !summary.isEmpty {
                            Text(summary).font(.body).lineLimit(8)
                        }
                    }
                }
                if loading { ProgressView("搜尋播放來源…") }
                if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
                ForEach(sources) { source in
                    VStack(alignment: .leading, spacing: 12) {
                        Text("\(source.rule) · \(source.title)").font(.title3.bold())
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 16)],
                                  alignment: .leading, spacing: 16) {
                            ForEach(source.episodes) { ep in
                                Button(ep.name) { Task { await play(ep) } }
                            }
                        }
                    }
                }
            }
            .padding(48)
        }
        .task {
            var found: [SourceResult] = []
            for candidate in titleCandidates {
                found = await Resolver.giriSearch(candidate)
                if !found.isEmpty { break }
            }
            sources = found
            loading = false
            if sources.isEmpty { status = "暫時搵唔到播放來源" }
        }
        .fullScreenCover(item: Binding(
            get: { playing.map { PlayItem(url: $0) } },
            set: { playing = $0?.url })) { item in
            PlayerView(url: item.url)
        }
        .confirmationDialog("選擇播放器", isPresented: Binding(
            get: { pickerEpisode != nil },
            set: { if !$0 { pickerEpisode = nil } })) {
            Button("Kazumi TV 內置") {
                if let resolved { playing = URL(string: resolved) }
            }
            ForEach(ExternalPlayer.all.filter(\.installed)) { player in
                Button(player.name) {
                    if let resolved, let u = player.url(resolved) {
                        UIApplication.shared.open(u)
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(resolved ?? "")
        }
    }

    var titleCandidates: [String] {
        var list = [item.title]
        // Strip season suffixes the source site may not use.
        let stripped = item.title
            .replacingOccurrences(of: " 第三季", with: "")
            .replacingOccurrences(of: " 第二季", with: "")
            .replacingOccurrences(of: " 第四季", with: "")
            .replacingOccurrences(of: " 第五季", with: "")
        if stripped != item.title { list.append(stripped) }
        if item.name != item.title { list.append(item.name) }
        return list
    }

    func play(_ ep: Episode) async {
        status = "解析中…"
        if let stream = await Resolver.resolve(ep.url) {
            resolved = stream
            status = ""
            pickerEpisode = ep
        } else {
            status = "解析唔到串流地址"
        }
    }
}

struct PlayItem: Identifiable { let url: URL; var id: String { url.absoluteString } }

struct PlayerView: View {
    let url: URL
    var body: some View {
        VideoPlayer(player: AVPlayer(url: url))
            .ignoresSafeArea()
            .onAppear { }
    }
}

struct ContentView: View {
    @StateObject private var store = Store()
    @State private var query = ""
    var body: some View {
        TabView {
            NavigationStack {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 32)],
                              spacing: 32) {
                        ForEach(store.trending) { item in
                            NavigationLink(value: item.id) { CoverCard(item: item) }
                                .buttonStyle(.card)
                        }
                    }
                    .padding(48)
                    if store.loading { ProgressView() }
                    if !store.message.isEmpty { Text(store.message) }
                }
                .navigationDestination(for: Int.self) { id in
                    if let item = store.trending.first(where: { $0.id == id })
                        ?? store.results.first(where: { $0.id == id }) {
                        DetailView(item: item)
                    }
                }
            }
            .tabItem { Label("推薦", systemImage: "play.tv") }
            .task { if store.trending.isEmpty { await store.loadTrending() } }

            NavigationStack {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 32)],
                              spacing: 32) {
                        ForEach(store.results) { item in
                            NavigationLink(value: item.id) { CoverCard(item: item) }
                                .buttonStyle(.card)
                        }
                    }
                    .padding(48)
                    if store.loading { ProgressView() }
                }
                .searchable(text: $query, prompt: "搜索番剧名称")
                .onSubmit(of: .search) { Task { await store.search(query) } }
                .onChange(of: query) { _, newValue in
                    // Live search: tvOS keyboard submit is unreliable
                    // and Cangjie composition eats characters, so
                    // search as text settles instead of on submit.
                    Task {
                        try? await Task.sleep(nanoseconds: 800_000_000)
                        if query == newValue && !newValue.isEmpty {
                            await store.search(newValue)
                        }
                    }
                }
                .navigationDestination(for: Int.self) { id in
                    if let item = store.results.first(where: { $0.id == id }) {
                        DetailView(item: item)
                    }
                }
            }
            .tabItem { Label("搜尋", systemImage: "magnifyingglass") }
        }
    }
}

@main
struct KazumiNativeApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
