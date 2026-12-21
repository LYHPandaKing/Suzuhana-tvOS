import SwiftUI
import AVKit
import UIKit

/// Stream asset header variants, tried in order until one
/// becomes ready. Sending headers unconditionally broke
/// giriGiriLove (build #80+): its episode link IS the m3u8,
/// so the "referer" handed in was the stream URL itself,
/// and the CDN's hotlink check rejects a Referer that is
/// the .m3u8 (or any non-page) instead of the embedding
/// page. Before headers were added the same link played.
/// Other sources do need the episode page as Referer, so
/// neither "always headers" nor "never headers" is right:
/// variant 0 is the sane primary (page referer + UA, or a
/// plain item when there is no usable page referer), and
/// the player / reload probe fall through the rest on
/// failure instead of showing 🚫.
enum StreamAsset {
    static let variantCount = 5

    /// A referer is only usable when it is a page, never
    /// the media URL itself.
    static func usableReferer(_ referer: String,
                              url: URL) -> String? {
        let ref = referer.trimmingCharacters(in: .whitespaces)
        guard !ref.isEmpty, ref != url.absoluteString,
              !Resolver.isMedia(ref),
              let parsed = URL(string: ref),
              parsed.scheme?.lowercased() == "http"
                || parsed.scheme?.lowercased() == "https",
              parsed.host != nil else { return nil }
        return ref
    }

    static func make(url: URL, referer: String,
                     variant: Int = 0) -> AVPlayerItem {
        let page = usableReferer(referer, url: url)
        func item(_ headers: [String: String]) -> AVPlayerItem {
            if headers.isEmpty { return AVPlayerItem(url: url) }
            let asset = AVURLAsset(url: url, options: [
                "AVURLAssetHTTPHeaderFieldsKey": headers])
            return AVPlayerItem(asset: asset)
        }
        switch variant {
        case 4:
            // Last resort for direct media files: AVPlayer's
            // own network stack fails on some CDNs from the
            // device (giriGiriLove MP4: every header variant
            // failed on Apple TV while the same URL returned
            // 206 to curl and to URLSession in-app). Route
            // the bytes through URLSession via a resource
            // loader instead. HLS keeps the plain item: a
            // playlist proxy would need segment rewriting.
            if url.pathExtension.lowercased() == "m3u8" {
                return item([:])
            }
            return ProxyStreamLoader.makeItem(
                url: url, referer: page)
        case 1:
            // Plain, unless variant 0 already was plain
            // (no usable page referer), then UA only.
            return page == nil
                ? item(["User-Agent": Net.ua]) : item([:])
        case 2:
            return page == nil
                ? item(["Referer": "\(url.scheme ?? "https")://\(url.host ?? "")/"])
                : item(["User-Agent": Net.ua])
        case 3:
            // Origin-only referer (scheme://host/) for CDNs
            // that whitelist the site origin but reject the
            // full page URL / query.
            let originSource = page.flatMap(URL.init(string:)) ?? url
            if let scheme = originSource.scheme,
               let host = originSource.host {
                return item(["User-Agent": Net.ua,
                             "Referer": "\(scheme)://\(host)/"])
            }
            return item([:])
        default:
            if let page {
                return item(["User-Agent": Net.ua,
                             "Referer": page])
            }
            return item([:])
        }
    }
    /// Wait until ready (or failed/timeout) WITHOUT touching
    /// the currently playing item.
    static func waitReady(_ item: AVPlayerItem,
                          timeout: Double = 25) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if item.status == .readyToPlay { return true }
            if item.status == .failed { return false }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return item.status == .readyToPlay
    }
}


/// URLSession-backed byte proxy for direct media files,
/// used only after every direct AVPlayer header variant
/// has failed. AVPlayer asks this loader for byte ranges;
/// each range is fetched with URLSession (the same stack
/// that successfully talks to the source APIs in-app) and
/// handed back, so a CDN that rejects AVPlayer's own
/// requests still plays.
final class ProxyStreamLoader: NSObject,
    AVAssetResourceLoaderDelegate {
    private let originalURL: URL
    private let referer: String?
    private let queue = DispatchQueue(
        label: "suzuhana.proxy-stream")
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    // Written by whichever serve task probes first, read by
    // the others: unsynchronised, that was a data race on a
    // String/Int64 pair across concurrent range fetches.
    private var _contentLength: Int64?
    private var _contentType: String?
    private var contentLength: Int64? {
        get { stateLock.lock(); defer { stateLock.unlock() }
              return _contentLength }
        set { stateLock.lock(); _contentLength = newValue
              stateLock.unlock() }
    }
    private var contentType: String? {
        get { stateLock.lock(); defer { stateLock.unlock() }
              return _contentType }
        set { stateLock.lock(); _contentType = newValue
              stateLock.unlock() }
    }
    /// Loading requests AVFoundation has cancelled. Finishing
    /// or responding to one after cancellation can crash in
    /// AVKit, and the check-then-finish race is real when the
    /// player is dismissed mid-download (return to the
    /// episode list, app dies about a second later).
    private var cancelledIDs: Set<ObjectIdentifier> = []
    private let stateLock = NSLock()
    private func isCancelled(_ id: ObjectIdentifier) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return cancelledIDs.contains(id)
    }

    /// Run `body` on the resource-loader queue. didCancel is
    /// delivered on this same queue, so a respond/finish
    /// executed here can never interleave with cancellation:
    /// the check-then-respond race on the Task executor is
    /// what crashed AVKit about a second after leaving the
    /// player while a range download was in flight.
    private func onLoaderQueue(
        _ id: ObjectIdentifier, _ body: () -> Void) {
        queue.sync {
            if !isCancelled(id) { body() }
        }
    }

    /// Stop every in-flight range fetch. Called when the
    /// player is torn down or the item is replaced, so no
    /// serve task can respond to a request whose asset is
    /// being deallocated.
    func cancelAll() {
        stateLock.lock()
        let pending = Array(tasks.values)
        // Mark every in-flight request cancelled BEFORE
        // cancelling its task. Previously only didCancel
        // marked IDs, so a serve task whose download landed
        // just as the player was torn down still responded
        // to a request whose asset was being deallocated.
        cancelledIDs.formUnion(tasks.keys)
        tasks = [:]
        stateLock.unlock()
        pending.forEach { $0.cancel() }
    }

    static func cancel(item: AVPlayerItem?) {
        guard let item,
              let loader = objc_getAssociatedObject(
                item, &ProxyStreamLoader.assocKey)
                as? ProxyStreamLoader else { return }
        loader.cancelAll()
    }

    private init(url: URL, referer: String?) {
        originalURL = url
        self.referer = referer
    }

    static func makeItem(url: URL, referer: String?)
        -> AVPlayerItem {
        var comps = URLComponents(url: url,
                                  resolvingAgainstBaseURL: false)
        comps?.scheme = "suzuhana-proxy"
        guard let proxyURL = comps?.url else {
            return AVPlayerItem(url: url)
        }
        let asset = AVURLAsset(url: proxyURL)
        let loader = ProxyStreamLoader(url: url,
                                       referer: referer)
        asset.resourceLoader.setDelegate(loader,
                                         queue: loader.queue)
        let item = AVPlayerItem(asset: asset)
        // The resource loader delegate is weak; keep the
        // loader alive for the item's lifetime.
        objc_setAssociatedObject(
            item, &ProxyStreamLoader.assocKey, loader,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return item
    }
    private static var assocKey: UInt8 = 0

    private func request(range: String) -> URLRequest {
        var req = URLRequest(url: originalURL,
                             timeoutInterval: 30)
        req.setValue(range, forHTTPHeaderField: "Range")
        req.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        if let referer {
            req.setValue(referer,
                         forHTTPHeaderField: "Referer")
        }
        return req
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource
            loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let id = ObjectIdentifier(loadingRequest)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.serve(loadingRequest)
            self.queue.async {
                self.stateLock.lock()
                self.tasks[id] = nil
                self.cancelledIDs.remove(id)
                self.stateLock.unlock()
            }
        }
        stateLock.lock(); tasks[id] = task; stateLock.unlock()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let id = ObjectIdentifier(loadingRequest)
        stateLock.lock()
        cancelledIDs.insert(id)
        stateLock.unlock()
        stateLock.lock()
        let pending = tasks.removeValue(forKey: id)
        stateLock.unlock()
        pending?.cancel()
        // serve() checks isCancelled before responding /
        // finishing; touching a cancelled request can crash
        // in AVKit.
    }

    private func serve(
        _ loadingRequest: AVAssetResourceLoadingRequest
    ) async {
        let id = ObjectIdentifier(loadingRequest)
        do {
            if loadingRequest.contentInformationRequest != nil {
                try await fillContentInfo(loadingRequest, id: id)
            }
            if let dataRequest = loadingRequest.dataRequest {
                try await fillData(dataRequest, id: id)
            }
            if !Task.isCancelled {
                onLoaderQueue(id) { loadingRequest.finishLoading() }
            }
        } catch {
            if !Task.isCancelled {
                onLoaderQueue(id) {
                    loadingRequest.finishLoading(with: error)
                }
            }
        }
    }

    private func fillContentInfo(
        _ loadingRequest: AVAssetResourceLoadingRequest,
        id: ObjectIdentifier
    ) async throws {
        if contentLength == nil {
            var probe = request(range: "bytes=0-0")
            probe.httpMethod = "HEAD"
            let (_, response) = try await URLSession.shared
                .data(for: probe)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode)
            else { throw URLError(.badServerResponse) }
            if let range = http.value(
                forHTTPHeaderField: "Content-Range"),
               let total = range.split(separator: "/").last,
               let value = Int64(total), value > 0 {
                contentLength = value
            } else if http.expectedContentLength > 0 {
                contentLength = http.expectedContentLength
            }
            contentType = http.mimeType
        }
        // Writing content info after AVFoundation cancelled
        // the request (player dismissed mid-probe) touched a
        // dead request; respond/finish were guarded, this
        // was not. Same loader-queue guard as respond.
        let type = contentType ?? "video/mp4"
        let length = contentLength
        onLoaderQueue(id) {
            guard let info =
                    loadingRequest.contentInformationRequest
            else { return }
            info.contentType = type
            if let length { info.contentLength = length }
            info.isByteRangeAccessSupported = true
        }
    }

    private func fillData(
        _ dataRequest: AVAssetResourceLoadingDataRequest,
        id: ObjectIdentifier
    ) async throws {
        var offset = max(0, dataRequest.requestedOffset)
        if dataRequest.currentOffset > offset {
            offset = dataRequest.currentOffset
        }
        let end: Int64
        if dataRequest.requestsAllDataToEndOfResource {
            if contentLength == nil {
                // Learn the length first (range probe).
                var probe = request(range: "bytes=0-0")
                probe.httpMethod = "HEAD"
                let (_, response) = try await URLSession.shared
                    .data(for: probe)
                if let http = response as? HTTPURLResponse,
                   let range = http.value(
                       forHTTPHeaderField: "Content-Range"),
                   let total = range.split(separator: "/").last {
                    contentLength = Int64(total)
                }
            }
            end = contentLength ?? (offset + 8_388_608)
        } else {
            end = offset + Int64(dataRequest.requestedLength)
        }
        let chunk: Int64 = 2_097_152
        while offset < end {
            if Task.isCancelled || isCancelled(id) { return }
            let last = min(end, offset + chunk) - 1
            let (data, response) = try await URLSession.shared
                .data(for: request(
                    range: "bytes=\(offset)-\(last)"))
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  !data.isEmpty
            else { throw URLError(.badServerResponse) }
            if http.statusCode == 200, offset > 0 {
                // Server ignored Range and sent the whole
                // file; handing it over at this offset
                // would corrupt playback.
                throw URLError(.badServerResponse)
            }
            if Task.isCancelled || isCancelled(id) { return }
            // Never hand over more than was asked for in this
            // chunk: a server that ignores Range at offset 0
            // returns the whole file, and responding with
            // hundreds of MB at once can crash / OOM.
            let wanted = Int(last - offset + 1)
            let slice = data.count > wanted
                ? data.prefix(wanted) : data
            var delivered = false
            onLoaderQueue(id) {
                dataRequest.respond(with: slice)
                delivered = true
            }
            if !delivered { return }
            offset += Int64(slice.count)
            if Int64(slice.count) < Int64(wanted) {
                break
            }
        }
    }
}

// MARK: - Shared settings controls (Player.swift + Features.swift)
//
// Defined here so both files use one style. The system Toggle
// shows English On/Off on tvOS regardless of app language, so
// switches are custom button rows labelled 開／關 (localised
// below, since L10n.swift has no on/off keys yet).

enum SuzuhanaUIText {
    static var on: String {
        switch L.lang {
        case .zhHant: return "開"
        case .zhHans: return "开"
        case .en: return "On"
        case .ja: return "オン"
        }
    }
    static var off: String {
        switch L.lang {
        case .zhHant: return "關"
        case .zhHans: return "关"
        case .en: return "Off"
        case .ja: return "オフ"
        }
    }
    static var notProvided: String {
        switch L.lang {
        case .zhHant: return "此來源未提供"
        case .zhHans: return "此来源未提供"
        case .en: return "Not provided by this source"
        case .ja: return "このソースでは提供されていません"
        }
    }
    static var dangerZone: String {
        switch L.lang {
        case .zhHant: return "危險操作"
        case .zhHans: return "危险操作"
        case .en: return "Danger zone"
        case .ja: return "危険な操作"
        }
    }
    static var clearSavedNameConfirm: String {
        switch L.lang {
        case .zhHant:
            return "清除後，下次開啟會回復使用預設搜尋名稱。此操作不可復原。"
        case .zhHans:
            return "清除后，下次打开会恢复使用默认搜索名称。此操作不可恢复。"
        case .en:
            return "After clearing, the default search name will be used next time. This cannot be undone."
        case .ja:
            return "消去すると、次回はデフォルトの検索名に戻ります。この操作は取り消せません。"
        }
    }
    static var displaySwitches: String {
        switch L.lang {
        case .zhHant: return "顯示開關"
        case .zhHans: return "显示开关"
        case .en: return "Display switches"
        case .ja: return "表示スイッチ"
        }
    }
    static var displayTypes: String {
        switch L.lang {
        case .zhHant: return "顯示類型"
        case .zhHans: return "显示类型"
        case .en: return "Comment types"
        case .ja: return "コメントの種類"
        }
    }
    static var areaAndSpeed: String {
        switch L.lang {
        case .zhHant: return "顯示區域與速度"
        case .zhHans: return "显示区域与速度"
        case .en: return "Display area & speed"
        case .ja: return "表示エリアと速度"
        }
    }
    static var textAppearance: String {
        switch L.lang {
        case .zhHant: return "文字外觀"
        case .zhHans: return "文字外观"
        case .en: return "Text appearance"
        case .ja: return "文字の見た目"
        }
    }
    static var searchMatch: String {
        switch L.lang {
        case .zhHant: return "搜尋配對"
        case .zhHans: return "搜索匹配"
        case .en: return "Search & match"
        case .ja: return "検索とマッチング"
        }
    }
    static var refresh: String {
        switch L.lang {
        case .zhHant: return "重新整理"
        case .zhHans: return "重新整理"
        case .en: return "Refresh"
        case .ja: return "更新"
        }
    }
    static var menuCloseHint: String {
        switch L.lang {
        case .zhHant: return "按 Menu 只關閉此層，返回播放"
        case .zhHans: return "按 Menu 只关闭此层，返回播放"
        case .en: return "Press Menu to close this layer and return to playback"
        case .ja: return "Menu ボタンでこの画面だけを閉じて再生に戻ります"
        }
    }
    static var resolvingSwitchHint: String {
        switch L.lang {
        case .zhHant: return "解析完成後會自動繼續播放，請稍候。"
        case .zhHans: return "解析完成后会自动继续播放，请稍候。"
        case .en: return "Playback will continue automatically when ready."
        case .ja: return "解析が終わると自動で再生が続きます。"
        }
    }
    static var exportCardHint: String {
        switch L.lang {
        case .zhHant: return "產生備份連結與 QR code，可在另一部裝置匯入。"
        case .zhHans: return "生成备份链接与 QR code，可在另一台设备导入。"
        case .en: return "Create a backup link and QR code to import on another device."
        case .ja: return "バックアップリンクと QR コードを作成し、別のデバイスでインポートできます。"
        }
    }
    static var importCardHint: String {
        switch L.lang {
        case .zhHant: return "貼上匯出連結或備份內容；紀錄會合併，不會覆蓋現有進度。"
        case .zhHans: return "粘贴导出链接或备份内容；记录会合并，不会覆盖现有进度。"
        case .en: return "Paste an export link or backup; records are merged, never overwritten."
        case .ja: return "エクスポートリンクまたはバックアップを貼り付けます。記録は統合され、上書きされません。"
        }
    }
}

/// One focusable switch row: title on the left, 開／關 pill on
/// the right. Replaces Toggle (English On/Off) everywhere in
/// the player / playback / subtitle settings.
struct OnOffRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 20) {
                Text(title)
                Spacer()
                Text(isOn ? SuzuhanaUIText.on : SuzuhanaUIText.off)
                    .font(.headline.bold())
                    .foregroundColor(isOn ? .black : .secondary)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 8)
                    .background(
                        Capsule().fill(isOn
                            ? Color.theme
                            : Color.white.opacity(0.14)))
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.card)
        .accessibilityLabel(
            "\(title)：\(isOn ? SuzuhanaUIText.on : SuzuhanaUIText.off)")
    }
}

/// Numeric setting on one line: label, − button, current
/// value, + button (and an optional reset button). The − / +
/// buttons use the card style inside an HStack focus section
/// so each stays independently focusable on tvOS instead of
/// merging into one List-row focus; the value itself is plain
/// text. Left/right on the remote moves between − and +.
struct ValueAdjustRow: View {
    let title: String
    let valueText: String
    var decreaseLabel: String
    var increaseLabel: String
    var canDecrease = true
    var canIncrease = true
    var resetLabel: String? = nil
    let onDecrease: () -> Void
    let onIncrease: () -> Void
    var onReset: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 24) {
            Text(title)
            Spacer()
            Button {
                onDecrease()
            } label: {
                Image(systemName: "minus")
                    .font(.headline.bold())
                    .frame(minWidth: 72)
            }
            .buttonStyle(.card)
            .disabled(!canDecrease)
            .accessibilityLabel("\(title) \(decreaseLabel)")
            Text(valueText)
                .font(.headline.monospacedDigit())
                .frame(minWidth: 110)
                .accessibilityLabel("\(title)：\(valueText)")
            Button {
                onIncrease()
            } label: {
                Image(systemName: "plus")
                    .font(.headline.bold())
                    .frame(minWidth: 72)
            }
            .buttonStyle(.card)
            .disabled(!canIncrease)
            .accessibilityLabel("\(title) \(increaseLabel)")
            if let resetLabel, let onReset {
                Button(resetLabel) { onReset() }
                    .buttonStyle(.card)
                    .accessibilityLabel("\(title) \(resetLabel)")
            }
        }
        .padding(.vertical, 4)
        .focusSection()
    }
}

/// Alias wordings with duplicates removed (trimmed,
/// case-insensitive, first occurrence kept), optionally
/// excluding the main title already shown as the default.
func dedupedAliasTitles(_ titles: [String],
                        excluding excluded: [String] = []) -> [String] {
    var seen = Set(excluded.map {
        $0.trimmingCharacters(in: .whitespaces).lowercased()
    }.filter { !$0.isEmpty })
    var out: [String] = []
    for title in titles {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        let key = trimmed.lowercased()
        guard !trimmed.isEmpty, !seen.contains(key) else { continue }
        seen.insert(key)
        out.append(trimmed)
    }
    return out
}

// MARK: - Danmaku settings (shared by app settings page and player)

struct DanmakuSettingsView: View {
    @EnvironmentObject var store: AppStore
    // In-player extras
    var inPlayer = false
    var danmakuCount = 0
    var initialKeyword = ""
    var initialEpisode = 0
    var animeId = 0
    var aliasTitles: [String] = []
    var onRematch: (([DanmakuItem]) -> Void)? = nil

    @State private var newKeyword = ""
    @State private var rematchKeyword = ""
    @State private var matches: [Danmaku.AnimeMatch] = []
    @State private var episodeMatches: [Danmaku.EpisodeMatch] = []
    @State private var rematchStatus = ""
    @State private var busy = false
    @State private var confirmClearSavedName = false

    /// Aliases de-duplicated, without repeating the main title.
    private var dedupedAliases: [String] {
        dedupedAliasTitles(aliasTitles, excluding: [initialKeyword])
    }

    private func binding<T>(_ keyPath: WritableKeyPath<DanmakuSettings, T>) -> Binding<T> {
        Binding(get: { store.danmakuSettings[keyPath: keyPath] },
                set: { store.danmakuSettings[keyPath: keyPath] = $0 })
    }

    /// Same shared AppStore settings as the app settings page, so
    /// changing conversion in the player persists everywhere.
    private var conversionBinding: Binding<DanmakuTextConversion> {
        Binding(
            get: { store.danmakuSettings.textConversion
                ?? DanmakuTextConversion.defaultFor(store.language) },
            set: { store.danmakuSettings.textConversion = $0 })
    }

    var body: some View {
        List {
            Section {
                Text(L.t("danmakuSettings")).font(.largeTitle.bold())
            }
                if inPlayer {
                  Section(SuzuhanaUIText.searchMatch) {
                    // Search / re-match first, then display settings.
                    Text("\(L.t("danmakuLoaded")): \(danmakuCount) \(L.t("countUnit"))")
                        .font(.headline)
                    Text(L.t("rematchDanmaku")).font(.headline)
                    TextField(L.t("danmakuSearchHint"), text: $rematchKeyword)
                    Button(L.t("search")) {
                        // Remember this wording for this anime.
                        store.setPlayerSearchName(rematchKeyword,
                                                  bgmId: animeId,
                                                  kind: "danmaku")
                        Task { await searchRematch() }
                    }
                    .disabled(busy || rematchKeyword.trimmingCharacters(in: .whitespaces).isEmpty)
                    if busy { ProgressView() }
                    if store.playerSearchName(bgmId: animeId, kind: "danmaku") != nil {
                        Text("\(L.t("savedSearchName"))：\(store.playerSearchName(bgmId: animeId, kind: "danmaku") ?? "")")
                            .foregroundColor(.secondary)
                    }
                    if !dedupedAliases.isEmpty {
                        Text(L.t("aliasTitles")).foregroundColor(.secondary)
                        ForEach(dedupedAliases, id: \.self) { title in
                            Button(title) {
                                rematchKeyword = title
                                store.setPlayerSearchName(title,
                                                          bgmId: animeId,
                                                          kind: "danmaku")
                                Task { await searchRematch() }
                            }
                            .buttonStyle(.card)
                            .disabled(busy)
                        }
                    }
                    if !rematchStatus.isEmpty {
                        Text(rematchStatus).foregroundColor(.secondary)
                    }
                    if !matches.isEmpty && episodeMatches.isEmpty {
                        Text(L.t("pickDanmakuAnime")).foregroundColor(.secondary)
                        ForEach(matches) { match in
                            Button {
                                Task { await pickAnime(match) }
                            } label: {
                                HStack {
                                    Text(match.title)
                                    Spacer()
                                    Text("\(match.episodeCount) \(L.t("episodes"))")
                                        .foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.card)
                        }
                    }
                    if !episodeMatches.isEmpty {
                        Text(L.t("pickDanmakuEpisode")).foregroundColor(.secondary)
                        Button(store.newestFirst(bgmId: animeId)
                               ? L.t("sortNewestFirst") : L.t("sortOldestFirst")) {
                            store.setNewestFirst(
                                !store.newestFirst(bgmId: animeId), bgmId: animeId)
                        }
                        // Vertical list, long titles marquee-scroll.
                        ForEach(sortedEpisodeMatches) { ep in
                                Button {
                                    Task { await pickEpisode(ep) }
                                } label: {
                                    HStack(spacing: 16) {
                                        MarqueeText(
                                            text: ep.title.isEmpty
                                                ? "\(ep.number)" : ep.title,
                                            fontSize: 28,
                                            weight: ep.number == initialEpisode
                                                ? .bold : .regular,
                                            height: 42)
                                            .frame(maxWidth: .infinity,
                                                   alignment: .leading)
                                        if ep.number == initialEpisode {
                                            Image(systemName: "checkmark")
                                                .foregroundColor(.theme)
                                        }
                                    }
                                    .padding(.vertical, 4)
                                }
                                .buttonStyle(.card)
                                .disabled(busy)
                        }
                    }
                  }
                }

                Section(SuzuhanaUIText.displaySwitches) {
                    OnOffRow(title: L.t("danmakuEnabled"),
                             isOn: binding(\.enabled))
                    OnOffRow(title: L.t("danmakuMergeDuplicates"),
                             isOn: Binding(
                                get: { store.danmakuSettings.mergeDuplicatesOn },
                                set: { store.danmakuSettings.mergeDuplicates = $0 }))
                    Text(L.t("danmakuMergeHint"))
                        .font(.subheadline).foregroundColor(.secondary)
                    OnOffRow(title: L.t("danmakuBold"),
                             isOn: binding(\.bold))
                    Text(SuzuhanaUIText.displayTypes)
                        .font(.headline).foregroundColor(.secondary)
                    OnOffRow(title: L.t("danmakuScroll"),
                             isOn: binding(\.showScroll))
                    OnOffRow(title: L.t("danmakuTop"),
                             isOn: binding(\.showTop))
                    OnOffRow(title: L.t("danmakuBottom"),
                             isOn: binding(\.showBottom))
                }
                Section(SuzuhanaUIText.areaAndSpeed) {
                    // Segmented pickers hide their label on
                    // tvOS, so each row is labelled in text
                    // directly above the control.
                    Text(L.t("danmakuArea")).font(.headline)
                    Picker(L.t("danmakuArea"), selection: binding(\.area)) {
                        Text(L.t("fullScreen")).tag(1.0)
                        Text("3/4").tag(0.75)
                        Text(L.t("halfScreen")).tag(0.5)
                        Text("1/4").tag(0.25)
                        Text("1/8").tag(0.125)
                        Text("1/16").tag(0.0625)
                    }
                    .pickerStyle(.segmented)
                    Text(L.t("danmakuSpeed")).font(.headline)
                    Picker(L.t("danmakuSpeed"), selection: binding(\.speed)) {
                        Text(L.t("slow")).tag(0.7)
                        Text(L.t("normal")).tag(1.0)
                        Text(L.t("fast")).tag(1.4)
                    }
                    .pickerStyle(.segmented)
                }
                Section(SuzuhanaUIText.textAppearance) {
                    Text(L.t("danmakuConversion")).font(.headline)
                    Picker(L.t("danmakuConversion"),
                           selection: conversionBinding) {
                        Text(L.t("conversionNone"))
                            .tag(DanmakuTextConversion.none)
                        Text(L.t("conversionToTraditional"))
                            .tag(DanmakuTextConversion.toTraditional)
                        Text(L.t("conversionToSimplified"))
                            .tag(DanmakuTextConversion.toSimplified)
                    }
                    .pickerStyle(.segmented)
                    ValueAdjustRow(
                        title: L.t("danmakuSize"),
                        valueText: "\(Int(store.danmakuSettings.fontSize))",
                        decreaseLabel: L.t("decrease"),
                        increaseLabel: L.t("increase"),
                        canDecrease: store.danmakuSettings.fontSize > 20,
                        canIncrease: store.danmakuSettings.fontSize < 56,
                        onDecrease: {
                            store.danmakuSettings.fontSize =
                                max(20, store.danmakuSettings.fontSize - 2)
                        },
                        onIncrease: {
                            store.danmakuSettings.fontSize =
                                min(56, store.danmakuSettings.fontSize + 2)
                        })
                    ValueAdjustRow(
                        title: L.t("danmakuOpacity"),
                        valueText: "\(Int(store.danmakuSettings.opacity * 100))%",
                        decreaseLabel: L.t("decrease"),
                        increaseLabel: L.t("increase"),
                        canDecrease: store.danmakuSettings.opacity > 0.1,
                        canIncrease: store.danmakuSettings.opacity < 1.0,
                        onDecrease: {
                            store.danmakuSettings.opacity =
                                max(0.1, store.danmakuSettings.opacity - 0.1)
                        },
                        onIncrease: {
                            store.danmakuSettings.opacity =
                                min(1.0, store.danmakuSettings.opacity + 0.1)
                        })
                }
                Section(L.t("blockedKeywords")) {
                TextField(L.t("addKeyword"), text: $newKeyword)
                Button(L.t("add")) {
                    let kw = newKeyword.trimmingCharacters(in: .whitespaces)
                    if !kw.isEmpty && !store.danmakuSettings.blockedKeywords.contains(kw) {
                        store.danmakuSettings.blockedKeywords.append(kw)
                    }
                    newKeyword = ""
                }
                .disabled(newKeyword.trimmingCharacters(in: .whitespaces).isEmpty)
                ForEach(store.danmakuSettings.blockedKeywords, id: \.self) { kw in
                    Button(role: .destructive) {
                        store.danmakuSettings.blockedKeywords.removeAll { $0 == kw }
                    } label: {
                        Label("\(L.t("delete"))：\(kw)", systemImage: "trash")
                    }
                }

                }
                Section(L.t("danmakuSource")) {
                    Text("\(Danmaku.sourceName)\n\(Danmaku.sourceAddress)")
                        .foregroundColor(.secondary)
                }
                // Destructive actions live in their own group
                // at the very bottom, away from everyday
                // controls, and always ask first.
                if inPlayer,
                   store.playerSearchName(bgmId: animeId,
                                          kind: "danmaku") != nil {
                    Section(SuzuhanaUIText.dangerZone) {
                        Button(L.t("clearSavedSearchName"),
                               role: .destructive) {
                            confirmClearSavedName = true
                        }
                    }
                }
        }
        .confirmationDialog(L.t("clearSavedSearchName"),
                            isPresented: $confirmClearSavedName,
                            titleVisibility: .visible) {
            Button(L.t("clearSavedSearchName"), role: .destructive) {
                store.setPlayerSearchName(nil, bgmId: animeId,
                                          kind: "danmaku")
            }
            Button(L.t("cancel"), role: .cancel) {}
        } message: {
            Text(SuzuhanaUIText.clearSavedNameConfirm)
        }
        .toolbar(.hidden, for: .navigationBar) // no floating grey title overlay
        .onAppear {
            // Inherit current show title + episode; prefill and
            // search automatically so nothing needs retyping.
            if inPlayer && rematchKeyword.isEmpty {
                // Saved wording for this anime wins over the
                // catalogue title.
                rematchKeyword = store.playerSearchName(
                    bgmId: animeId, kind: "danmaku") ?? initialKeyword
                if !rematchKeyword.isEmpty {
                    Task { await searchRematch() }
                }
            }
        }
    }

    private var sortedEpisodeMatches: [Danmaku.EpisodeMatch] {
        episodeMatches.sorted {
            store.newestFirst(bgmId: animeId)
                ? $0.number > $1.number : $0.number < $1.number
        }
    }

    private func searchRematch() async {
        busy = true
        defer { busy = false }
        episodeMatches = []
        matches = await Danmaku.search(rematchKeyword)
        if matches.isEmpty {
            matches = await Danmaku.search(TitleVariants.simplified(rematchKeyword))
        }
        rematchStatus = matches.isEmpty ? L.t("noDanmakuMatch") : ""
    }
    private func pickAnime(_ match: Danmaku.AnimeMatch) async {
        busy = true
        defer { busy = false }
        episodeMatches = await Danmaku.episodes(animeId: match.id)
        rematchStatus = episodeMatches.isEmpty ? L.t("noDanmakuMatch") : ""
    }
    private func pickEpisode(_ ep: Danmaku.EpisodeMatch) async {
        busy = true
        defer { busy = false }
        let items = await Danmaku.comments(episodeId: ep.id)
        if items.isEmpty {
            rematchStatus = L.t("noDanmakuMatch")
        } else {
            onRematch?(items)
            rematchStatus = "\(L.t("danmakuLoaded")): \(items.count) \(L.t("countUnit"))"
        }
    }
}

// MARK: - 60fps danmaku overlay (Core Animation display link + draw)
//
// Layout rules (the user's own settings are never changed):
// - Constant pixel velocity for every scrolling comment, so a
//   long comment can never catch up and overlap a short one
//   ahead of it (the old fixed-duration model did exactly that).
// - A lane is only reused once the previous comment's tail has
//   entered plus a clear gap, so neighbours stay readable as
//   separate comments.
// - Lane count comes from the real display area / font size.
//   When every lane is busy the comment is dropped instead of
//   being folded onto an occupied lane (the old modulo fold
//   stacked many lanes onto one row: unreadable overlap).
// - Optional merge of repeated text flooding in at once.
// Performance: filtering/conversion/measuring happens once per
// load or settings change (guarded against redundant updates),
// text widths are cached, and draw() binary-searches the
// visible window instead of scanning thousands of past items
// every frame.

final class DanmakuOverlayView: UIView {
    weak var player: AVPlayer?
    var settings = DanmakuSettings() {
        didSet { if settings != oldValue { refilter() } }
    }
    var items: [DanmakuItem] = [] {
        didSet {
            // SwiftUI updates call this on every store change
            // (progress saving etc.); re-filtering thousands of
            // comments there was the periodic stutter.
            if items.count != oldValue.count
                || items.first?.id != oldValue.first?.id
                || items.last?.id != oldValue.last?.id {
                refilter()
            }
        }
    }
    private var visible: [DanmakuItem] = []
    private var lanes: [UUID: Int] = [:]
    private var widths: [UUID: CGFloat] = [:]
    private var link: CADisplayLink?
    private var laidOutSize: CGSize = .zero
    private let shadow: NSShadow = {
        let s = NSShadow()
        s.shadowColor = UIColor.black.withAlphaComponent(0.9)
        s.shadowOffset = CGSize(width: 1, height: 1)
        s.shadowBlurRadius = 2
        return s
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isOpaque = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            link?.invalidate()
            let displayLink = CADisplayLink(target: self, selector: #selector(tick))
            displayLink.preferredFramesPerSecond = 60
            displayLink.add(to: .main, forMode: .common)
            link = displayLink
        } else {
            link?.invalidate()
            link = nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != laidOutSize, bounds.width > 0 {
            laidOutSize = bounds.size
            refilter()
        }
    }

    @objc private func tick() {
        if settings.enabled { setNeedsDisplay() }
    }

    /// CADisplayLink retains its target, so overlay+link is
    /// a cycle until invalidated. didMoveToWindow(nil) does
    /// it, but dismantle calls this explicitly so teardown
    /// never depends on window-removal ordering.
    func stop() {
        link?.invalidate()
        link = nil
    }

    private var screenWidth: CGFloat { max(bounds.width, 1920) }
    private var screenHeight: CGFloat { max(bounds.height, 1080) }
    private var lineHeight: CGFloat { CGFloat(settings.fontSize) * 1.35 }
    private var maxLanes: Int {
        max(1, Int(screenHeight * CGFloat(settings.area) / lineHeight))
    }
    /// Constant velocity (points/second) for scrolling comments.
    private var velocity: CGFloat {
        (screenWidth + 360) / CGFloat(9.0 / max(settings.speed, 0.1))
    }

    private func refilter() {
        let blocked = settings.blockedKeywords
        let conversion = settings.textConversion ?? .none
        var kept: [DanmakuItem] = []
        kept.reserveCapacity(items.count)
        // Merge repeated text: same wording within a 5-second
        // window keeps at most two copies.
        var recentByText: [String: [Double]] = [:]
        for item in items {
            switch item.type {
            case 4: if !settings.showBottom { continue }
            case 5: if !settings.showTop { continue }
            default: if !settings.showScroll { continue }
            }
            var converted = item
            converted.text = conversion.convert(item.text)
            if blocked.contains(where: {
                item.text.contains($0) || converted.text.contains($0)
            }) { continue }
            if settings.mergeDuplicatesOn {
                let key = Self.mergeKey(converted.text)
                var times = (recentByText[key] ?? [])
                    .filter { item.time - $0 < 5 }
                if times.count >= 2 { continue }
                times.append(item.time)
                recentByText[key] = times
            }
            kept.append(converted)
        }
        visible = kept.sorted { $0.time < $1.time }
        assignLanes()
    }

    private static func mergeKey(_ text: String) -> String {
        // Ignore spacing/punctuation and collapse repeated
        // characters so "www" / "ｗｗｗ" style floods merge too.
        var out = ""
        var last: Character?
        for ch in text.lowercased() where ch.isLetter || ch.isNumber {
            if ch != last { out.append(ch) }
            last = ch
        }
        return out.isEmpty ? text : out
    }

    private func assignLanes() {
        lanes = [:]
        widths = [:]
        let font = font()
        let v = velocity
        let gap = max(70, CGFloat(settings.fontSize) * 2)
        let laneCount = maxLanes
        var scrollFreeAt = [Double](repeating: -1, count: laneCount)
        var bottomFreeAt = [Double](repeating: -1, count: laneCount)
        for item in visible {
            let textWidth = (item.text as NSString)
                .size(withAttributes: [.font: font]).width
            widths[item.id] = textWidth
            switch item.type {
            case 5:
                // Top-fixed shares lanes with scrolling comments
                // so the two never draw over each other.
                guard let lane = scrollFreeAt.firstIndex(
                    where: { $0 <= item.time }) else { continue }
                scrollFreeAt[lane] = item.time + 4
                lanes[item.id] = lane
            case 4:
                guard let lane = bottomFreeAt.firstIndex(
                    where: { $0 <= item.time }) else { continue }
                bottomFreeAt[lane] = item.time + 4
                lanes[item.id] = lane
            default:
                guard let lane = scrollFreeAt.firstIndex(
                    where: { $0 <= item.time }) else { continue }
                // Free once the tail is in plus a clear gap.
                scrollFreeAt[lane] = item.time
                    + Double(textWidth + gap) / Double(v)
                lanes[item.id] = lane
            }
        }
    }

    private func font() -> UIFont {
        settings.bold
            ? .boldSystemFont(ofSize: CGFloat(settings.fontSize))
            : .systemFont(ofSize: CGFloat(settings.fontSize))
    }

    override func draw(_ rect: CGRect) {
        guard settings.enabled, let player, !visible.isEmpty else { return }
        let now = CMTimeGetSeconds(player.currentTime())
        guard now.isFinite, now >= 0 else { return }
        let font = font()
        let v = velocity
        let maxLife = Double(screenWidth + 1200) / Double(v)
        // Binary search: first item that could still be alive.
        var lo = 0, hi = visible.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if visible[mid].time < now - maxLife { lo = mid + 1 } else { hi = mid }
        }
        var drawn = 0
        var index = lo
        while index < visible.count {
            let item = visible[index]
            index += 1
            if item.time > now { break }
            guard let lane = lanes[item.id] else { continue }
            if drawn >= 60 { break }
            let age = now - item.time
            let textWidth = widths[item.id] ?? 0
            let x: CGFloat
            let y: CGFloat
            if item.type == 5 {
                if age > 4 { continue }
                x = (bounds.width - textWidth) / 2
                y = 40 + CGFloat(lane) * lineHeight
            } else if item.type == 4 {
                if age > 4 { continue }
                x = (bounds.width - textWidth) / 2
                y = bounds.height - 60 - CGFloat(lane + 1) * lineHeight
            } else {
                x = bounds.width - CGFloat(age) * v
                if x + textWidth < 0 { continue }
                y = 40 + CGFloat(lane) * lineHeight
            }
            let rgb = item.color
            let color = (rgb == 0 ? UIColor.white : UIColor(
                red: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: 1))
                .withAlphaComponent(CGFloat(settings.opacity))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: color, .shadow: shadow,
            ]
            (item.text as NSString).draw(at: CGPoint(x: x, y: y),
                                         withAttributes: attrs)
            drawn += 1
        }
    }
}

// MARK: - AVPlayerViewController wrapper (system transport bar)

struct PlayerView: View {
    let request: PlayRequest
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var uploads: UploadStore
    @Environment(\.dismiss) var dismiss
    /// Current episode; switching via the in-player episode
    /// list replaces this and rebuilds the player controller.
    @State private var current: PlayRequest?
    @State private var danmaku: [DanmakuItem] = []
    /// Mirrors the system transport-bar visibility: title, resume
    /// position and download progress fade in/out together with
    /// the built-in floating UI, same animation, no abrupt cut.
    @State private var controlsVisible = true
    @State private var playerRef: AVPlayer?
    @State private var skipIntervals: [SkipInterval] = []
    @State private var subtitleCues: [SubtitleCue] = []
    @State private var subtitleName = ""
    @State private var secondaryCues: [SubtitleCue] = []
    @State private var secondaryName = ""
    @State private var aiStatus = ""
    /// Converted cues are cached: converting thousands of cues
    /// on every body evaluation (progress saving republishes
    /// every few seconds) stalled the main thread.
    @State private var convertedPrimary: [SubtitleCue] = []
    @State private var convertedSecondary: [SubtitleCue] = []
    /// Episode switch in progress: shown as a labelled overlay
    /// instead of a silent black screen while resolving.
    @State private var resolvingEpisodeName = ""
    @State private var resolveFailed = false
    @State private var playbackFailed = false
    @State private var switchGeneration = 0
    /// Bumped on every episode switch / exit. Danmaku and
    /// AniSkip loads capture it and drop their result if it
    /// changed, so a slow load for the previous episode can
    /// never overwrite the current episode's data.
    @State private var loadGeneration = 0
    /// Which request `playerRef` belongs to. After an episode
    /// switch the old player is still referenced until the new
    /// controller reports ready; flushing progress or reading
    /// a position from it would write the old episode's time
    /// into the new episode.
    @State private var playerRefID: UUID?
    @State private var reloading = false
    @State private var confirmCancelDownload = false
    @State private var logoURL: URL?
    @State private var showDebugInfo = false
    /// Effective rate while touch-boosting (nil = not boosting).
    @State private var boostRateShown: Double?
    @State private var logoDebug = ""
    @State private var debugRows: [(String, String)] = []
    @State private var debugError = ""

    private var req: PlayRequest { current ?? request }

    /// Active download of THIS episode from THIS source, if
    /// any (queued / downloading / uploading), matched
    /// strictly (see DownloadTask.matchesIdentity) so a
    /// download started from the episode list counts too,
    /// but another road's download never does.
    private var activeCurrentDownload: DownloadTask? {
        uploads.tasks.first { task in
            task.isActive && task.matchesIdentity(
                sourceName: req.rule, showTitle: req.showTitle,
                episodeName: req.episodeName,
                episodeNumber: req.episode, roadName: req.road,
                stream: req.stream)
        }
    }

    /// Write the current position out immediately on exit /
    /// episode switch instead of waiting for the periodic
    /// save (which only persists every 30 s): leaving within
    /// that window used to lose the last stretch, and the
    /// completion mark could be missed entirely.
    private func flushProgress() {
        guard let player = playerRef, playerRefID == req.id
        else { return }
        let seconds = CMTimeGetSeconds(player.currentTime())
        guard seconds.isFinite, seconds > 0 else { return }
        // Duration 0 here on purpose: an untrusted duration
        // at exit (proxy MP4 reporting a short bogus length)
        // marked episodes completed minutes in. The periodic
        // tick saves the stable duration; exit only needs
        // the position.
        store.saveProgress(bgmId: req.bgmId,
                           episodeName: req.episodeName,
                           seconds: seconds, duration: 0)
        // saveProgress throttles persistence; reassigning the
        // dictionaries forces their didSet save right now.
        store.progress = store.progress
        store.progressDurations = store.progressDurations
        store.history = store.history
    }

    /// Load danmaku for the current episode if enabled and
    /// none is loaded yet. Called on entry and again when
    /// danmaku is switched on mid-playback (transport toggle
    /// or settings sheet), which previously left the overlay
    /// empty until the episode was re-entered.
    private func loadDanmakuIfNeeded() async {
        guard store.danmakuOn, danmaku.isEmpty else { return }
        let generation = loadGeneration
        let target = req
        // Saved wording for this anime wins.
        let keyword = store.playerSearchName(
            bgmId: target.bgmId, kind: "danmaku") ?? target.showTitle
        var items = await Danmaku.fetch(title: keyword,
                                        episode: target.episode)
        if items.isEmpty, keyword != target.showTitle {
            items = await Danmaku.fetch(title: target.showTitle,
                                        episode: target.episode)
        }
        guard generation == loadGeneration,
              req.id == target.id, store.danmakuOn,
              danmaku.isEmpty else { return }
        danmaku = items
    }

    private func reconvert() {
        let conversion = store.resolvedSubtitleConversion
        func map(_ cues: [SubtitleCue]) -> [SubtitleCue] {
            guard conversion != .none else { return cues }
            return cues.map {
                SubtitleCue(start: $0.start, end: $0.end,
                            text: conversion.convert($0.text))
            }
        }
        convertedPrimary = map(subtitleCues)
        convertedSecondary = map(secondaryCues)
    }

    enum PlayerSheet: Int, Identifiable {
        case danmaku, downloads, subtitle, episodes
        var id: Int { rawValue }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            PlayerControllerView(
                request: req,
                danmaku: danmaku,
                settings: store.resolvedDanmakuSettings,
                skipIntervals: store.skipEnabled ? skipIntervals : [],
                subtitleCues: convertedPrimary,
                subtitleEnabled: store.subtitleEnabled,
                subtitleFontSize: store.subtitleFontSize,
                subtitleOffset: store.subtitleOffset,
                secondaryCues: convertedSecondary,
                secondaryEnabled: store.secondarySubtitleEnabled,
                secondaryFontSize: store.secondarySubtitleFontSize,
                secondaryOffset: store.secondarySubtitleOffset,
                aiEnabled: store.aiSubtitleEnabled,
                onAIStatus: { aiStatus = $0 },
                playbackRate: store.playbackRate,
                touchBoostRate: store.touchBoostRate,
                language: store.language,
                currentDownloadActive: activeCurrentDownload != nil,
                debugInfoOn: showDebugInfo,
                videoGravity: store.videoGravity,
                sheetContent: { which in AnyView(sheetView(which)) },
                onRateChange: { store.playbackRate = $0 },
                onDanmakuToggle: { store.danmakuSettings.enabled = $0 },
                onReload: { Task { await reloadStream() } },
                onToggleDebugInfo: { showDebugInfo.toggle() },
                onBoostChange: { active, rate in
                    boostRateShown = active ? rate : nil
                },
                onPlaybackFailed: { playbackFailed = true },
                onGravityChange: { store.videoGravity = $0 },
                onDownloadCurrent: {
                    // Already downloading this episode from this
                    // source: the menu item reads as a red
                    // "cancel" and asks again before cancelling.
                    if activeCurrentDownload != nil {
                        confirmCancelDownload = true
                        return
                    }
                    uploads.enqueue(stream: req.stream,
                                    title: "\(req.showTitle) \(req.episodeName)",
                                    referer: req.referer,
                                    sourceName: req.rule,
                                    showTitle: req.showTitle,
                                    episodeName: req.episodeName,
                                    episodeNumber: req.episode,
                                    roadName: req.road,
                                    romajiTitle: req.romajiTitle,
                                    englishTitle: req.englishTitle,
                                    japaneseTitle: req.japaneseTitle,
                                    episodePageURL: req.episodePageURL,
                                    sourceReferer: req.sourceReferer,
                                    episodeTitle: req.episodeTitle,
                                    bgmId: req.bgmId)
                },
                onMenuExit: {
                    // Controls already hidden: this Menu press exits
                    // playback only (back to the episode list), so no
                    // download warning here. The warning belongs to
                    // leaving the app from a tab root (RootExitWarning).
                    dismiss()
                },
                onControlsVisibility: { visible in
                    withAnimation(.easeInOut(duration: 0.35)) {
                        controlsVisible = visible
                    }
                },
                onPlayerReady: { [requestID = req.id] p in
                    DispatchQueue.main.async {
                        playerRef = p
                        playerRefID = requestID
                        playbackFailed = false
                    }
                },
                onProgress: { [target = req] seconds, duration in
                    // Captured, not re-read: a late tick from the
                    // previous episode's player must save against
                    // that episode, not the one just switched to.
                    store.saveProgress(bgmId: target.bgmId,
                                       episodeName: target.episodeName,
                                       seconds: seconds, duration: duration)
                })
            .id(req.id)
            .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 18) {
                    AnimeLogoView(url: logoURL, height: 120, maxWidth: 520)
                    VStack(alignment: .leading, spacing: 6) {
                    Text(L.t("nowPlaying"))
                        .font(.subheadline).foregroundColor(.white.opacity(0.8))
                        .shadow(color: .black, radius: 2)
                    Text(req.showTitle.isEmpty ? req.title : req.showTitle)
                        .font(.title2.bold()).foregroundColor(.white)
                        .shadow(color: .black, radius: 2)
                    Text(req.episodeTitle.isEmpty
                         || req.episodeTitle == req.showTitle
                         ? req.episodeName
                         : "\(req.episodeName) · \(req.episodeTitle)")
                        .font(.headline).foregroundColor(.white)
                        .shadow(color: .black, radius: 2)
                    }
                    }
                if store.danmakuOn {
                    Text("\(L.t("danmakuCount")) \(danmaku.count) \(L.t("countUnit"))")
                        .font(.headline).foregroundColor(.white)
                        .shadow(color: .black, radius: 2)
                }
                if !subtitleName.isEmpty || !secondaryName.isEmpty {
                    Text("\(L.t("externalSubtitle"))：\([subtitleName, secondaryName].filter { !$0.isEmpty }.joined(separator: " + "))")
                        .font(.headline).foregroundColor(.white)
                        .shadow(color: .black, radius: 2)
                }
                if req.resumeTime > 5 {
                    Text("\(L.t("resumeAt")) \(EpisodeListView.mmss(req.resumeTime))")
                        .font(.headline).foregroundColor(.white)
                        .shadow(color: .black, radius: 2)
                }
                if uploads.totalCount > 0 {
                    Text("\(L.t("downloadTaskCount"))：\(uploads.totalCount) · \(L.t("downloadingCount"))：\(uploads.activeCount)"
                         + (uploads.overallPercent.map {
                             " · \(L.t("overallProgress")) \($0)%"
                           } ?? ""))
                        .font(.headline).foregroundColor(.white)
                        .shadow(color: .black, radius: 2)
                    if let pct = uploads.overallPercent {
                        ProgressView(value: Double(pct), total: 100)
                            .frame(width: 520)
                    }
                }
            }
            .padding(.horizontal, 28).padding(.vertical, 20)
            .background(
                RoundedRectangle(cornerRadius: 20)
                    .fill(Color.black.opacity(0.45))
                    .shadow(color: .black.opacity(0.5),
                            radius: 12, x: 0, y: 4))
            .padding(.leading, 48).padding(.top, 36)
            .task(id: "\(req.bgmId)-\(L.lang.rawValue)") {
                for attempt in 0..<3 {
                    if attempt > 0 {
                        try? await Task.sleep(
                            nanoseconds: 3_000_000_000)
                    }
                    if Task.isCancelled { return }
                    logoURL = await AnimeLogo.fetch(
                        bgmId: req.bgmId,
                        titles: [req.japaneseTitle, req.romajiTitle,
                                 req.englishTitle]
                            + req.aliasTitles + [req.showTitle])
                    logoDebug = AnimeLogo.debugLog
                    if logoURL != nil { return }
                }
            }
            .allowsHitTesting(false)
            // Fade together with the built-in floating UI.
            .opacity(controlsVisible ? 1 : 0)
            .animation(.easeInOut(duration: 0.35), value: controlsVisible)

            if showDebugInfo {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(L.t("debugInfo"))
                            .font(.system(size: 26, weight: .bold))
                            .foregroundColor(.white)
                        Spacer()
                        Circle().fill(Color.theme)
                            .frame(width: 9, height: 9)
                        Text(L.t("debugEverySecond"))
                            .font(.system(size: 16))
                            .foregroundColor(.white.opacity(0.85))
                    }
                    ForEach(Array(debugRows.enumerated()),
                            id: \.offset) { _, row in
                        HStack(alignment: .firstTextBaseline,
                               spacing: 16) {
                            Text(row.0)
                                .foregroundColor(.white.opacity(0.75))
                            Spacer(minLength: 16)
                            Text(row.1)
                                .foregroundColor(.white)
                                .multilineTextAlignment(.trailing)
                                .lineLimit(1)
                        }
                        .font(.system(size: 20))
                    }
                    if !debugError.isEmpty {
                        Text(debugError)
                            .font(.system(size: 16))
                            .foregroundColor(.red)
                            .lineLimit(2)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
                .frame(width: 440, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 16)
                        .fill(Color.black.opacity(0.55))
                        .shadow(color: .black.opacity(0.5),
                                radius: 12, x: 0, y: 4))
                .padding(.trailing, 48).padding(.top, 36)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: .topTrailing)
                .allowsHitTesting(false)
            }
            if let boost = boostRateShown {
                Text("\(L.t("boostPlaying")) \(String(format: "%.2g×", boost))")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 28).padding(.vertical, 12)
                    .background(Capsule().fill(Color.black.opacity(0.55)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .top)
                    .padding(.top, 40)
                    .allowsHitTesting(false)
            }
            if !resolvingEpisodeName.isEmpty || resolveFailed || playbackFailed {
                VStack(spacing: 18) {
                    if playbackFailed && resolvingEpisodeName.isEmpty {
                        Image(systemName: "arrow.clockwise.circle")
                            .font(.system(size: 54))
                        Text(L.t("playbackFailedHint"))
                            .font(.title3.bold())
                            .multilineTextAlignment(.center)
                    } else if resolveFailed {
                        Text(L.t("resolveFail"))
                            .font(.title3.bold())
                            .multilineTextAlignment(.center)
                    } else {
                        ProgressView()
                            .scaleEffect(1.6)
                        Text(L.t("resolving"))
                            .font(.title3.bold())
                        Text(resolvingEpisodeName)
                            .font(.headline)
                            .foregroundColor(.white.opacity(0.85))
                        Text(SuzuhanaUIText.resolvingSwitchHint)
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.7))
                    }
                }
                .foregroundColor(.white)
                .padding(.horizontal, 48).padding(.vertical, 36)
                .background(
                    RoundedRectangle(cornerRadius: 24)
                        .fill(Color.black.opacity(0.72)))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
            }
        }
        .onChange(of: store.subtitleConversion) { _ in reconvert() }
        .onChange(of: store.danmakuOn) { on in
            if on { Task { await loadDanmakuIfNeeded() } }
        }
        .task(id: "\(showDebugInfo)-\(req.id.uuidString)") {
            // Clear first: reopening the card or switching
            // episode must never show the previous episode's
            // measurements while the first snapshot is taken.
            debugRows = []
            debugError = ""
            guard showDebugInfo else { return }
            while !Task.isCancelled {
                if playerRefID == req.id {
                    let snap = DebugInfoSnapshot.make(
                        player: playerRef, streamURL: req.url)
                    debugRows = snap.rows + [("Logo", logoURL?.host ?? logoDebug)]
                    debugError = snap.error
                } else {
                    debugRows = []
                    debugError = ""
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .onDisappear {
            flushProgress()
            // Invalidate any in-flight reload/switch/load so it
            // cannot swap a new item in and start audio
            // after the player has been dismissed.
            switchGeneration += 1
            loadGeneration += 1
            reloading = false
            CrashReporter.breadcrumb("player view disappear")
            playerRef?.pause()
            // Release our strong reference; dismantle keeps
            // the player alive briefly on its own so AVKit
            // can cancel loading requests in order.
            playerRef = nil
            playerRefID = nil
        }
        .confirmationDialog(
            L.t("cancelDownloadCurrentConfirm"),
            isPresented: $confirmCancelDownload,
            titleVisibility: .visible) {
            Button(L.t("cancelDownloadCurrent"),
                   role: .destructive) {
                if let task = activeCurrentDownload {
                    uploads.cancel(task.id)
                }
            }
            Button(L.t("no"), role: .cancel) {}
        }
        .task(id: req.id) {
            danmaku = []
            skipIntervals = []
            let generation = loadGeneration
            let target = req
            await loadDanmakuIfNeeded()
            if store.skipEnabled {
                let intervals = await AniSkip.fetch(
                    bgmId: target.bgmId,
                    japaneseTitle: target.japaneseTitle,
                    showTitle: target.showTitle,
                    episode: target.episode)
                // A switch during the fetch must not let the
                // previous episode's intervals land here.
                guard generation == loadGeneration,
                      req.id == target.id else { return }
                skipIntervals = intervals
            }
        }
    }

    /// Player sheets are presented by UIKit from the player
    /// view controller itself (see Coordinator.presentSheet).
    /// SwiftUI .sheet over the AVPlayerViewController stacked
    /// translucent copies of previous sheets on tvOS (episode
    /// rows under media info, duplicated lists), so it is not
    /// used here.
    @ViewBuilder
    private func sheetView(_ which: PlayerSheet) -> some View {
        switch which {

            case .episodes:
                PlayerEpisodeListView(request: req) { episode in
                    Task { await switchEpisode(episode) }
                }
                .environmentObject(store)
            case .danmaku:
                DanmakuSettingsView(inPlayer: true, danmakuCount: danmaku.count,
                                    initialKeyword: req.showTitle,
                                    initialEpisode: req.episode,
                                    animeId: req.bgmId,
                                    aliasTitles: req.aliasTitles) { [sheetID = req.id] items in
                    if req.id == sheetID { danmaku = items }
                }
                .environmentObject(store)
            case .downloads:
                DownloadTasksView(inSheet: true).environmentObject(uploads)
            case .subtitle:
                PlayerSubtitleView(
                    showTitle: req.showTitle,
                    japaneseTitle: req.japaneseTitle,
                    episode: req.episode,
                    animeId: req.bgmId,
                    aliasTitles: req.aliasTitles,
                    primaryCount: subtitleCues.count,
                    secondaryCount: secondaryCues.count,
                    aiStatus: aiStatus) { [sheetID = req.id] track, cues, name in
                    guard req.id == sheetID else { return }
                    switch track {
                    case .primary:
                        subtitleCues = cues
                        subtitleName = name
                        store.subtitleEnabled = true
                    case .secondary:
                        secondaryCues = cues
                        secondaryName = name
                        store.secondarySubtitleEnabled = true
                    }
                    reconvert()
                }
                .environmentObject(store)
        }
    }

    /// Reload as a brand-new visit, exactly like entering
    /// playback from the episode list the first time:
    /// re-search the same source (no SourceCache, no URL
    /// cache), re-read its roads/episodes, re-resolve the
    /// same episode to a freshly issued stream link, then
    /// swap it into the SAME player at the same position.
    ///
    /// The old reload only re-resolved `episodePageURL`.
    /// For API sources such as giriGiriLove that URL *is*
    /// the old stream itself, so nothing was re-fetched
    /// from the source; and it waited for an AVPlayerItem
    /// that was never attached to a player to become
    /// ready, which never happens, so it timed out after
    /// ~25s and reported failure while the old video kept
    /// playing behind the overlay.
    private func reloadStream() async {
        guard !reloading else { return }
        reloading = true
        defer { reloading = false }
        let ownPlayer = playerRefID == req.id ? playerRef : nil
        let position = ownPlayer.map {
            CMTimeGetSeconds($0.currentTime())
        } ?? req.resumeTime
        let wasPlaying = (ownPlayer?.rate ?? 0) > 0
            || ownPlayer?.timeControlStatus == .waitingToPlayAtSpecifiedRate
        switchGeneration += 1
        let generation = switchGeneration
        // One overall deadline for the whole reload (search +
        // resolve + probe + swap). Each stage used to have its
        // own generous timeout, so a slow source could leave
        // the resolving overlay up for minutes.
        let deadline = Date().addingTimeInterval(60)
        func remaining() -> Double { deadline.timeIntervalSinceNow }
        resolvingEpisodeName = req.episodeName
        resolveFailed = false
        func fail() async {
            guard generation == switchGeneration else { return }
            resolvingEpisodeName = ""
            resolveFailed = true
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if generation == switchGeneration { resolveFailed = false }
        }
        // 1) Fresh visit to the source: same rule, same
        //    wording order as first entry (custom keyword,
        //    then title variants), bypassing every cache.
        var fresh: (episode: Episode, referer: String,
                    episodes: [Episode], road: String)?
        if let rule = RuleStore.shared.all.first(
            where: { $0.name == req.rule }) {
            var keywords: [String] = []
            func addKeyword(_ k: String?) {
                guard let k, !k.isEmpty else { return }
                for v in [TitleVariants.simplified(k), k]
                where !keywords.contains(v) { keywords.append(v) }
            }
            addKeyword(store.sourceKeyword(bgmId: req.bgmId,
                                           rule: req.rule))
            addKeyword(req.episodeTitle)
            for v in TitleVariants.make(title: req.showTitle,
                                        name: req.japaneseTitle) {
                addKeyword(v)
            }
            for alias in req.aliasTitles.prefix(3) { addKeyword(alias) }
            search: for keyword in keywords.prefix(8) {
                if remaining() <= 15 { break }
                let results = await RuleEngine.search(
                    rule: rule, keyword: keyword)
                guard generation == switchGeneration else { return }
                // The road must be the same road: another road
                // of the same show is a different line (other
                // subtitles / cut), and silently swapping to it
                // changed what the user was watching. The
                // episode must match by name, not just number.
                let ranked = results.compactMap {
                    result -> (Int, SourceResult, Episode)? in
                    guard req.road.isEmpty
                            || result.road == req.road else { return nil }
                    let ep = req.episodeName.isEmpty
                        ? result.episodes.first(
                            where: { $0.number == req.episode })
                        : result.episodes.first(
                            where: { $0.name == req.episodeName })
                    guard let ep else { return nil }
                    var score = 0
                    if result.title == req.episodeTitle { score += 4 }
                    if result.road == req.road { score += 2 }
                    return (score, result, ep)
                }.sorted { $0.0 > $1.0 }
                if let best = ranked.first {
                    fresh = (best.2, best.1.referer,
                             best.1.episodes, best.1.road)
                    break search
                }
            }
        }
        // Fallback only for page-based sources: a fresh,
        // uncached visit to the episode page itself. A
        // media URL is never reused as its own "reload".
        if fresh == nil {
            let page = req.episodePageURL
            if !page.isEmpty, !Resolver.isMedia(page) {
                fresh = (Episode(name: req.episodeName, url: page),
                         req.sourceReferer, req.episodes, req.road)
            }
        }
        guard let fresh, remaining() > 12 else { await fail(); return }
        // 2) Re-resolve the freshly obtained episode link,
        //    same call as first entry.
        guard let stream = await Resolver.resolve(
                fresh.episode.url, referer: fresh.referer),
              let url = URL(string: stream) else {
            await fail(); return
        }
        guard generation == switchGeneration else { return }
        // 3) Verify on a throwaway player (an item only
        //    loads once attached to a player). The working
        //    playback is untouched until this succeeds.
        let assetReferer = fresh.referer.isEmpty
            ? fresh.episode.url : fresh.referer
        guard remaining() > 12 else { await fail(); return }
        // Probe header variants in order: a variant the CDN
        // rejects fails fast, the next one may play. Only a
        // verified-ready item is swapped in.
        var item: AVPlayerItem?
        let probe = AVPlayer()
        probe.isMuted = true
        for variant in 0..<StreamAsset.variantCount {
            guard remaining() > 12 else { break }
            let candidate = StreamAsset.make(
                url: url, referer: assetReferer, variant: variant)
            ProxyStreamLoader.cancel(item: probe.currentItem)
            probe.replaceCurrentItem(with: candidate)
            if await StreamAsset.waitReady(
                candidate, timeout: min(10, remaining() - 10)) {
                item = candidate
                break
            }
            guard generation == switchGeneration else {
                probe.replaceCurrentItem(with: nil); return
            }
        }
        guard generation == switchGeneration else {
            probe.replaceCurrentItem(with: nil); return
        }
        guard let item else {
            probe.replaceCurrentItem(with: nil)
            await fail(); return
        }
        if position.isFinite && position > 5 {
            let sought = await item.seek(
                to: CMTime(seconds: position, preferredTimescale: 600),
                toleranceBefore: CMTime(seconds: 2, preferredTimescale: 600),
                toleranceAfter: CMTime(seconds: 2, preferredTimescale: 600))
            if !sought {
                _ = await item.seek(
                    to: CMTime(seconds: position,
                               preferredTimescale: 600),
                    toleranceBefore: CMTime(seconds: 5,
                                            preferredTimescale: 600),
                    toleranceAfter: CMTime(seconds: 5,
                                           preferredTimescale: 600))
            }
        }
        probe.replaceCurrentItem(with: nil)
        // Exiting during the probe/seek bumps the generation
        // (onDisappear): never swap into (and play from) a
        // dismissed player.
        guard generation == switchGeneration else { return }
        // 4) Swap into the same player: danmaku, subtitles,
        //    transport bar and position all stay. Roll back
        //    to the old item if the new one dies on swap.
        var next = req
        next.url = url
        next.stream = stream
        next.referer = fresh.referer
        next.sourceReferer = fresh.referer
        next.episodePageURL = fresh.episode.url
        next.episodes = fresh.episodes
        next.road = fresh.road
        next.resumeTime = position.isFinite && position > 5
            ? position : req.resumeTime
        next.preloadedItem = nil
        resolvingEpisodeName = ""
        if let player = ownPlayer {
            let oldItem = player.currentItem
            // Stop the old item's proxy fetches before the
            // swap; rollback re-attaches it and AVFoundation
            // issues fresh loading requests then.
            ProxyStreamLoader.cancel(item: oldItem)
            player.replaceCurrentItem(with: item)
            if wasPlaying { player.play() }
            let swappedReady = await StreamAsset.waitReady(
                item, timeout: max(3, min(10, remaining())))
            guard generation == switchGeneration else { return }
            if !swappedReady, let oldItem {
                player.replaceCurrentItem(with: oldItem)
                if position.isFinite && position > 5 {
                    _ = await oldItem.seek(
                        to: CMTime(seconds: position,
                                   preferredTimescale: 600),
                        toleranceBefore: CMTime(seconds: 2,
                                                preferredTimescale: 600),
                        toleranceAfter: CMTime(seconds: 2,
                                               preferredTimescale: 600))
                }
                if wasPlaying { player.play() }
                await fail(); return
            }
            if wasPlaying {
                player.rate = Float(store.playbackRate)
            }
        } else {
            next.preloadedItem = item
        }
        playbackFailed = false
        resolveFailed = false
        current = next
    }

    /// Jump to another episode of the same source without
    /// leaving the player.
    private func switchEpisode(_ episode: Episode) async {
        guard episode.name != req.episodeName else { return }
        // Same road only: the episode must come from the
        // current road's list (a stale sheet after a reload
        // must not jump to another line's episode).
        guard req.episodes.contains(where: {
            $0.name == episode.name && $0.url == episode.url
        }) else { return }
        // Persist where the old episode was left before moving.
        flushProgress()
        switchGeneration += 1
        let generation = switchGeneration
        resolvingEpisodeName = episode.name
        resolveFailed = false
        playbackFailed = false
        func fail() async {
            guard generation == switchGeneration else { return }
            resolvingEpisodeName = ""
            resolveFailed = true
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if generation == switchGeneration { resolveFailed = false }
        }
        // Overall deadline: a resolve that drags past it is
        // reported as failed instead of leaving the overlay up
        // (and a late success must not switch episodes after
        // the user has given up / moved on).
        let deadline = Date().addingTimeInterval(45)
        guard let stream = await Resolver.resolve(
                episode.url, referer: req.sourceReferer),
              let url = URL(string: stream),
              Date() < deadline else {
            await fail()
            return
        }
        guard generation == switchGeneration else { return }
        resolvingEpisodeName = ""
        let next = PlayRequest(url: url,
                           title: "\(req.showTitle) \(episode.name)",
                           bgmId: req.bgmId,
                           episode: episode.number,
                           showTitle: req.showTitle,
                           stream: stream,
                           referer: req.referer,
                           episodeName: episode.name,
                           episodeTitle: req.episodeTitle,
                           resumeTime: store.resumePosition(
                               bgmId: req.bgmId, episodeName: episode.name),
                           japaneseTitle: req.japaneseTitle,
                           rule: req.rule,
                           road: req.road,
                           romajiTitle: req.romajiTitle,
                           englishTitle: req.englishTitle,
                           aliasTitles: req.aliasTitles,
                           episodes: req.episodes,
                           sourceReferer: req.sourceReferer,
                           episodePageURL: episode.url)
        subtitleCues = []
        subtitleName = ""
        secondaryCues = []
        secondaryName = ""
        reconvert()
        // Invalidate the old episode's in-flight danmaku /
        // AniSkip loads and clear its data before the new
        // controller renders, so nothing from the old episode
        // shows (or lands) on the new one.
        loadGeneration += 1
        danmaku = []
        skipIntervals = []
        current = next
    }
}

/// In-player episode list (same source), opened from the UIKit
/// transport-bar "集數" button like every other player sheet.
struct PlayerEpisodeListView: View {
    let request: PlayRequest
    let onPick: (Episode) -> Void
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss
    @State private var resolvingName = ""

    private var sortedEpisodes: [Episode] {
        store.newestFirst(bgmId: request.bgmId)
            ? Array(request.episodes.reversed()) : request.episodes
    }

    var body: some View {
        List {
            Section {
                Text(L.t("episodeList")).font(.largeTitle.bold())
                Text("\(request.rule) · \(request.road)")
                    .foregroundColor(.secondary)
            }
            Section {
                Button(store.newestFirst(bgmId: request.bgmId)
                       ? L.t("sortNewestFirst") : L.t("sortOldestFirst")) {
                    store.setNewestFirst(
                        !store.newestFirst(bgmId: request.bgmId),
                        bgmId: request.bgmId)
                }
                ForEach(sortedEpisodes) { ep in
                    Button {
                        resolvingName = ep.name
                        dismiss()
                        onPick(ep)
                    } label: {
                        HStack(spacing: 16) {
                            MarqueeText(text: ep.name, fontSize: 28,
                                        weight: ep.name == request.episodeName
                                            ? .bold : .regular,
                                        height: 42)
                                .frame(maxWidth: .infinity,
                                       alignment: .leading)
                            if ep.name == request.episodeName {
                                Image(systemName: "play.fill")
                                    .foregroundColor(.theme)
                            } else if store.isWatched(
                                bgmId: request.bgmId,
                                episodeNumber: ep.number) {
                                Label(L.t("completed"),
                                      systemImage: "checkmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundColor(.theme)
                            }
                            if resolvingName == ep.name {
                                ProgressView()
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.card)
                }
            }
            Section {
                Button(L.t("close")) { dismiss() }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }
}

/// Debug overlay snapshot (YouTube "Stats for nerds"
/// style): measured AVPlayerItem values only, refreshed
/// once a second while the card is shown. Replaces the
/// old full-screen media-info page.
enum DebugInfoSnapshot {
    static func make(player: AVPlayer?, streamURL: URL?)
        -> (rows: [(String, String)], error: String) {
        let dash = "—"
        guard let player, let item = player.currentItem else {
            return ([(L.t("debugStatus"), dash)], "")
        }
        func mmss(_ v: Double) -> String {
            v.isFinite && v >= 0 ? EpisodeListView.mmss(v) : dash
        }
        let status: String
        switch item.status {
        case .readyToPlay: status = "readyToPlay"
        case .failed: status = "failed"
        default: status = "unknown"
        }
        let playState: String
        switch player.timeControlStatus {
        case .playing: playState = L.t("debugPlaying")
        case .paused: playState = L.t("debugPaused")
        case .waitingToPlayAtSpecifiedRate:
            playState = L.t("debugWaiting")
        @unknown default: playState = dash
        }
        let rate: String = {
            var text = String(format: "%.2f", player.rate)
            if text.hasSuffix("0") { text.removeLast() }
            return text + "×"
        }()
        let now = CMTimeGetSeconds(item.currentTime())
        var duration = CMTimeGetSeconds(item.duration)
        if !duration.isFinite || duration <= 0 {
            duration = CMTimeGetSeconds(item.asset.duration)
        }
        var size = item.presentationSize
        var fps: Float = 0
        var videoCodec = ""
        var audioCodec = ""
        var assetTracks = item.tracks.compactMap(\.assetTrack)
        if assetTracks.isEmpty { assetTracks = item.asset.tracks }
        for track in assetTracks {
            let codec = track.formatDescriptions.first
                .flatMap { raw -> String? in
                    guard CFGetTypeID(raw as CFTypeRef)
                            == CMFormatDescriptionGetTypeID()
                    else { return nil }
                    // Bitcast the CFTypeRef (a pointer), never
                    // the Any existential itself: bitcasting
                    // Any reinterprets its container and
                    // crashes/garbage-reads on device.
                    let fd = unsafeBitCast(
                        raw as CFTypeRef,
                        to: CMFormatDescription.self)
                    return codecName(
                        CMFormatDescriptionGetMediaSubType(fd))
                } ?? ""
            if track.mediaType == .video {
                let natural = track.naturalSize
                    .applying(track.preferredTransform)
                if abs(natural.width) > 0 {
                    size = CGSize(width: abs(natural.width),
                                  height: abs(natural.height))
                }
                fps = max(fps, track.nominalFrameRate)
                if videoCodec.isEmpty { videoCodec = codec }
            } else if track.mediaType == .audio,
                      audioCodec.isEmpty {
                audioCodec = codec
                if let raw = track.formatDescriptions.first,
                   CFGetTypeID(raw as CFTypeRef)
                       == CMFormatDescriptionGetTypeID(),
                   let fd = unsafeBitCast(
                       raw as CFTypeRef,
                       to: CMFormatDescription.self) as CMFormatDescription?,
                   let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(
                       fd)?.pointee,
                   asbd.mSampleRate > 0 {
                    let khz = asbd.mSampleRate / 1000
                    audioCodec += String(
                        format: " %.0fkHz %dch", khz,
                        asbd.mChannelsPerFrame)
                }
            }
        }
        let resolution = size.width > 0 && size.width.isFinite
            && size.height.isFinite
            ? "\(Int(min(size.width, 100_000))) × \(Int(min(size.height, 100_000)))"
                + (fps > 0 ? String(format: " · %.2f fps", fps) : "")
            : dash
        let codecs = [videoCodec, audioCodec]
            .filter { !$0.isEmpty }.joined(separator: " / ")
        let event = item.accessLog()?.events.last
        // Buffered range covering (or just ahead of) now,
        // merged with downloaded MB into one compact line.
        var aheadSeconds: Int?
        let ranges = item.loadedTimeRanges.map { v -> (Double, Double) in
            let r = v.timeRangeValue
            let a = CMTimeGetSeconds(r.start)
            return (a, a + CMTimeGetSeconds(r.duration))
        }.filter { $0.1.isFinite }
        if let r = ranges.first(where: { now >= $0.0 - 1 && now <= $0.1 })
            ?? ranges.first(where: { $0.0 > now }) {
            // Clamp: a bogus huge loaded range would trap Int().
            aheadSeconds = Int(min(max(0, r.1 - now), 86_400).rounded())
        }
        var bufferParts: [String] = []
        if let aheadSeconds {
            bufferParts.append(
                "\(L.t("debugAhead")) \(aheadSeconds)\(L.t("debugSeconds"))")
        }
        if let event, event.numberOfBytesTransferred > 0 {
            bufferParts.append(String(
                format: "%.1f MB",
                Double(event.numberOfBytesTransferred) / 1_000_000))
        }
        let bufferLine = bufferParts.isEmpty
            ? dash : bufferParts.joined(separator: " · ")
        var bitrateParts: [String] = []
        if let v = event?.observedBitrate, v > 0 {
            bitrateParts.append(String(
                format: "%@ %.1f", L.t("debugObservedShort"),
                v / 1_000_000))
        }
        if let v = event?.indicatedBitrate, v > 0 {
            bitrateParts.append(String(
                format: "%@ %.2f", L.t("debugIndicatedShort"),
                v / 1_000_000))
        }
        let bitrate = bitrateParts.isEmpty
            ? dash
            : bitrateParts.joined(separator: " · ") + " Mbps"
        var stalls = dash
        if let event {
            stalls = "\(event.numberOfStalls) \(L.t("debugTimes"))"
            if event.startupTime > 0 {
                stalls += String(format: " · %@ %.2f%@",
                                 L.t("debugStartup"),
                                 event.startupTime,
                                 L.t("debugSeconds"))
            }
        }
        let rows: [(String, String)] = [
            (L.t("debugStatus"),
             status == "readyToPlay"
                ? "\(playState) · \(rate)"
                : "\(status) · \(playState) · \(rate)"),
            (L.t("debugPosition"),
             "\(mmss(now)) / \(mmss(duration))"),
            (L.t("debugPicture"), resolution),
            (L.t("codec"), codecs.isEmpty ? dash : codecs),
            (L.t("debugBitrate"), bitrate),
            (L.t("debugBuffer"), bufferLine),
            (L.t("debugStalls"), stalls),
            (L.t("debugHost"), streamURL?.host ?? dash),
        ]
        var error = ""
        if let err = item.error {
            let ns = err as NSError
            error = "\(err.localizedDescription)"
                + " [\(ns.domain) \(ns.code)]"
        }
        if let e = item.errorLog()?.events.last {
            let log = "[\(e.errorDomain) \(e.errorStatusCode)]"
                + (e.errorComment.map { " \($0)" } ?? "")
            error = error.isEmpty ? log : "\(error) \(log)"
        }
        return (rows, error)
    }

    private static func codecName(_ subtype: UInt32) -> String {
        let bytes = [UInt8((subtype >> 24) & 0xFF),
                     UInt8((subtype >> 16) & 0xFF),
                     UInt8((subtype >> 8) & 0xFF),
                     UInt8(subtype & 0xFF)]
        let code = String(bytes: bytes, encoding: .ascii) ?? ""
        switch code {
        case "avc1", "h264": return "H.264"
        case "hvc1", "hev1": return "H.265/HEVC"
        case "mp4a": return "AAC"
        default: return code
        }
    }
}

struct PlayerControllerView: UIViewControllerRepresentable {
    let request: PlayRequest
    let danmaku: [DanmakuItem]
    let settings: DanmakuSettings
    let skipIntervals: [SkipInterval]
    let subtitleCues: [SubtitleCue]
    let subtitleEnabled: Bool
    let subtitleFontSize: Double
    let subtitleOffset: Double
    let secondaryCues: [SubtitleCue]
    let secondaryEnabled: Bool
    let secondaryFontSize: Double
    let secondaryOffset: Double
    let aiEnabled: Bool
    let onAIStatus: (String) -> Void
    let playbackRate: Double
    let touchBoostRate: Double
    let language: AppLanguage
    let currentDownloadActive: Bool
    let debugInfoOn: Bool
    let videoGravity: String
    let sheetContent: (PlayerView.PlayerSheet) -> AnyView
    let onRateChange: (Double) -> Void
    let onDanmakuToggle: (Bool) -> Void
    let onReload: () -> Void
    let onToggleDebugInfo: () -> Void
    let onBoostChange: (Bool, Double) -> Void
    let onPlaybackFailed: () -> Void
    let onGravityChange: (String) -> Void
    let onDownloadCurrent: () -> Void
    let onMenuExit: () -> Void
    let onControlsVisibility: (Bool) -> Void
    let onPlayerReady: (AVPlayer) -> Void
    let onProgress: (Double, Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// All player buttons live in the UIKit transport bar
    /// (transportBarCustomMenuItems), same row / same architecture
    /// as media info, danmaku and downloads, appearing and
    /// disappearing with the floating system UI. No SwiftUI
    /// floating layer is added for skip / subtitle / speed /
    /// aspect; the subtitle text itself is a UIKit label in the
    /// content overlay, like the danmaku overlay.
    final class Coordinator {
        var player: AVPlayer?
        var overlay: DanmakuOverlayView?
        var subtitleLabel: UILabel?
        var secondaryLabel: UILabel?
        var aiLabel: UILabel?
        var aiExtractor: AIAudioExtractor?
        var aiEnabled = false
        var timeObserver: Any?
        weak var viewController: SuzuhanaPlayerViewController?

        var skipIntervals: [SkipInterval] = []
        var episodes: [Episode] = []
        var subtitleCues: [SubtitleCue] = []
        var subtitleEnabled = false
        var subtitleFontSize: Double = 40
        var subtitleOffset: Double = 0
        var secondaryCues: [SubtitleCue] = []
        var secondaryEnabled = false
        var secondaryFontSize: Double = 32
        var secondaryOffset: Double = 0
        var onAIStatus: (String) -> Void = { _ in }
        var playbackRate: Double = 1.0
        var touchBoostRate: Double = 2.0
        var onBoostChange: (Bool, Double) -> Void = { _, _ in }
        /// Finger resting on the touch surface: playback (and
        /// danmaku, which is drawn from player.currentTime, so
        /// it advances in lock-step) runs at the boost rate
        /// until the finger lifts / presses / swipes.
        private(set) var boostActive = false
        private var boostEffectiveRate: Double = 2.0

        func startBoost() {
            guard let player, player.rate > 0, !boostActive
            else { return }
            boostEffectiveRate = max(playbackRate, touchBoostRate)
            boostActive = true
            player.rate = Float(boostEffectiveRate)
            onBoostChange(true, boostEffectiveRate)
        }
        func endBoost() {
            guard boostActive else { return }
            boostActive = false
            // Restore the configured rate; never un-pause.
            if let player, player.rate > 0 {
                player.rate = Float(playbackRate)
            }
            onBoostChange(false, playbackRate)
        }
        var danmakuEnabled = true
        var onDanmakuToggle: (Bool) -> Void = { _ in }
        var onReload: () -> Void = {}
        var onToggleDebugInfo: () -> Void = {}
        var debugInfoOn = false
        var onPlaybackFailed: () -> Void = {}
        var itemObservers: [NSKeyValueObservation] = []
        var notificationObservers: [NSObjectProtocol] = []
        /// Set in dismantle: late KVO/notification/tick
        /// deliveries after teardown must not touch the
        /// player, swap items, or report failure to a
        /// dismissed view.
        var tornDown = false

        deinit {
            // Safety net if dismantle was ever skipped:
            // KVO/notification observers and the periodic
            // time observer must not outlive the coordinator.
            itemObservers.forEach { $0.invalidate() }
            notificationObservers.forEach {
                NotificationCenter.default.removeObserver($0)
            }
            if let timeObserver, let player {
                player.removeTimeObserver(timeObserver)
            }
        }
        weak var observedItem: AVPlayerItem?
        /// Header-variant fallback for the current stream:
        /// on failure the next variant is swapped in at the
        /// same position before any 🚫 prompt is shown.
        var streamURL: URL?
        var streamReferer = ""
        var headerVariant = 0
        var fallbackPosition: Double = 0

        func tryNextHeaderVariant(failedItem: AVPlayerItem) -> Bool {
            guard !tornDown, let player, let streamURL,
                  player.currentItem === failedItem,
                  headerVariant + 1 < StreamAsset.variantCount
            else { return false }
            headerVariant += 1
            let position = resumeTarget ?? fallbackPosition
            let next = StreamAsset.make(
                url: streamURL, referer: streamReferer,
                variant: headerVariant)
            ProxyStreamLoader.cancel(item: player.currentItem)
            player.replaceCurrentItem(with: next)
            observeCurrentItem()
            if position > 5 {
                resumeTarget = position
                resumeGuardUntil = Date().addingTimeInterval(45)
                Task { @MainActor [weak self] in
                    guard await StreamAsset.waitReady(next, timeout: 20),
                          self?.player?.currentItem === next
                    else { return }
                    _ = await next.seek(
                        to: CMTime(seconds: position,
                                   preferredTimescale: 600),
                        toleranceBefore: CMTime(seconds: 2,
                                                preferredTimescale: 600),
                        toleranceAfter: CMTime(seconds: 2,
                                               preferredTimescale: 600))
                    self?.player?.play()
                }
            } else {
                player.play()
            }
            return true
        }

        /// (Re)attach failure observers to the player's
        /// current item; in-place reload swaps the item
        /// without rebuilding the controller.
        func observeCurrentItem() {
            guard let item = player?.currentItem,
                  item !== observedItem else { return }
            observedItem = item
            itemObservers.forEach { $0.invalidate() }
            notificationObservers.forEach {
                NotificationCenter.default.removeObserver($0)
            }
            itemObservers = [
                item.observe(\.status, options: [.new]) {
                    [weak self] item, _ in
                    if item.status == .failed {
                        DispatchQueue.main.async {
                            guard let self, !self.tornDown else { return }
                            if !self.tryNextHeaderVariant(
                                failedItem: item) {
                                self.onPlaybackFailed()
                            }
                        }
                    }
                }
            ]
            notificationObservers = [
                NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemFailedToPlayToEndTime,
                    object: item, queue: .main) { [weak self] _ in
                    guard let self, !self.tornDown else { return }
                    // Only fall through header variants when
                    // playback never really started; a failure
                    // deep into the episode is the reload
                    // prompt's job, at the saved position.
                    let seconds = CMTimeGetSeconds(item.currentTime())
                    if seconds.isFinite, seconds < 5,
                       self.tryNextHeaderVariant(failedItem: item) {
                        return
                    }
                    self.onPlaybackFailed()
                }
            ]
        }
        var videoGravity = "aspect"
        var currentSkip: SkipInterval?
        private var tickCount = 0

        var sheetContent: ((PlayerView.PlayerSheet) -> AnyView)?
        private var presentingSheet = false

        /// Present exactly one opaque full-screen sheet from
        /// the player VC. Any existing sheet is dismissed
        /// first; repeated taps while presenting are ignored,
        /// so sheets can never stack or show through each
        /// other.
        func presentSheet(_ which: PlayerView.PlayerSheet) {
            CrashReporter.breadcrumb("present sheet \(which)")
            guard !tornDown, let vc = viewController, !presentingSheet,
                  let content = sheetContent else { return }
            if let presented = vc.presentedViewController {
                presentingSheet = true
                presented.dismiss(animated: false) { [weak self] in
                    self?.presentingSheet = false
                    self?.presentSheet(which)
                }
                return
            }
            presentingSheet = true
            let host = PlayerSheetHostingController(
                rootView: AnyView(
                    content(which)
                        .frame(maxWidth: .infinity,
                               maxHeight: .infinity)
                        .background(Color.black)))
            host.modalPresentationStyle = .fullScreen
            host.view.backgroundColor = .black
            vc.present(host, animated: true) { [weak self] in
                self?.presentingSheet = false
            }
        }
        var onRateChange: (Double) -> Void = { _ in }
        var onGravityChange: (String) -> Void = { _ in }
        var onDownloadCurrent: () -> Void = {}
        var currentDownloadActive = false
        /// Value the built transport menu currently shows.
        var builtDownloadActive: Bool?
        var onProgress: (Double, Double) -> Void = { _, _ in }
        /// Last values actually pushed to the player. SwiftUI
        /// updates this controller on every store publish
        /// (progress saves, download progress…); re-setting
        /// `player.rate` each time stomped on rate changes the
        /// system/user made in between and could hiccup
        /// playback, so only real changes are applied.
        private var appliedRate: Double?
        private var appliedGravity: String?
        private var appliedSubtitleFontSize: Double?
        private var appliedSecondaryFontSize: Double?
        var language: AppLanguage?
        /// Resume seek still pending/failed: progress must not
        /// be saved from near the start over the saved resume
        /// position until the seek lands (or the guard lapses).
        var resumeTarget: Double?
        var resumeGuardUntil: Date?
        /// Duration only counts once the same value (±2 s)
        /// has been seen for at least 10 s. A proxy MP4 with
        /// moov at the end can report a bogus short duration
        /// early on; trusting it marked an episode watched
        /// at 3:00 of 24:00 (position >= duration - 10).
        private var durationCandidate: Double = 0
        private var durationCandidateSince = Date.distantPast
        private(set) var stableDuration: Double = 0
        func noteDuration(_ value: Double) -> Double {
            guard value.isFinite, value > 0 else {
                return stableDuration
            }
            if abs(value - durationCandidate) <= 2 {
                if Date().timeIntervalSince(durationCandidateSince) >= 10 {
                    stableDuration = value
                }
            } else {
                durationCandidate = value
                durationCandidateSince = Date()
                if stableDuration > 0,
                   abs(value - stableDuration) > 30 {
                    stableDuration = 0
                }
            }
            return stableDuration
        }

        func applyPlaybackSettings() {
            guard let player, let vc = viewController else { return }
            if appliedRate != playbackRate {
                appliedRate = playbackRate
                player.defaultRate = Float(playbackRate)
                if player.rate > 0 { player.rate = Float(playbackRate) }
            }
            if appliedGravity != videoGravity {
                appliedGravity = videoGravity
                switch videoGravity {
                case "fill": vc.videoGravity = .resizeAspectFill
                case "stretch": vc.videoGravity = .resize
                default: vc.videoGravity = .resizeAspect
                }
            }
            if appliedSubtitleFontSize != subtitleFontSize {
                appliedSubtitleFontSize = subtitleFontSize
                subtitleLabel?.font = .boldSystemFont(
                    ofSize: CGFloat(subtitleFontSize))
            }
            if !subtitleEnabled { subtitleLabel?.text = nil }
            if appliedSecondaryFontSize != secondaryFontSize {
                appliedSecondaryFontSize = secondaryFontSize
                secondaryLabel?.font = .boldSystemFont(
                    ofSize: CGFloat(secondaryFontSize))
            }
            if !secondaryEnabled { secondaryLabel?.text = nil }
            aiLabel?.isHidden = !aiEnabled
            // AI experiment: attach/detach audio extraction with
            // the toggle; failures only change the status text.
            if aiEnabled, aiExtractor == nil {
                let extractor = AIAudioExtractor()
                extractor.onStatus = { [weak self] status in
                    self?.aiLabel?.text = status
                    self?.onAIStatus(status)
                }
                extractor.attach(to: player)
                aiExtractor = extractor
            } else if !aiEnabled, let extractor = aiExtractor {
                extractor.detach()
                aiExtractor = nil
                aiLabel?.text = nil
            }
        }

        private func updateLabel(_ label: UILabel?, cues: [SubtitleCue],
                                 enabled: Bool, offset: Double,
                                 seconds: Double) {
            guard let label else { return }
            if enabled, !cues.isEmpty {
                // Positive offset delays subtitles. Binary
                // search instead of scanning every cue per tick.
                let effective = seconds - offset
                var lo = 0, hi = cues.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if cues[mid].start <= effective { lo = mid + 1 }
                    else { hi = mid }
                }
                // Overlapping cues (dialogue + sign/song line)
                // all show, in start order, de-duplicated;
                // picking only the latest dropped the others.
                var texts: [String] = []
                var i = lo - 1
                while i >= 0, lo - i <= 32 {
                    let cue = cues[i]
                    if effective >= cue.start, effective <= cue.end,
                       !cue.text.isEmpty, !texts.contains(cue.text) {
                        texts.insert(cue.text, at: 0)
                    }
                    i -= 1
                }
                let text = texts.isEmpty ? nil
                    : texts.suffix(4).joined(separator: "\n")
                if label.text != text { label.text = text }
            } else if label.text != nil {
                label.text = nil
            }
        }

        /// Transport-bar item with a text title (shown as the
        /// item's label / discoverability title, so icon-only
        /// buttons are never a guessing game) in the same row
        /// as every other player control.
        private func transportAction(
            title: String, systemImage: String,
            destructive: Bool = false,
            handler: @escaping () -> Void) -> UIAction {
            let action = UIAction(
                title: title,
                image: UIImage(systemName: systemImage),
                attributes: destructive ? [.destructive] : []) {
                _ in handler()
            }
            action.discoverabilityTitle = title
            lastImageNames[ObjectIdentifier(action)] = systemImage
            return action
        }

        // Transport items are built exactly once and then
        // mutated in place. Reassigning
        // transportBarCustomMenuItems after an action
        // (danmaku toggle, speed, aspect, download flip)
        // rebuilt the bar and AVKit reset remote focus to
        // the first item (episodes) every time. UIAction
        // title/image/state/attributes are mutable, so the
        // same objects stay in the bar and focus stays on
        // the item the user just used. The skip action is
        // always present but hidden outside its interval,
        // for the same reason.
        private var transportBuilt = false
        private var skipAction: UIAction?
        private var episodesAction: UIAction?
        private var danmakuAction: UIAction?
        private var subtitleAction: UIAction?
        private var reloadAction: UIAction?
        private var infoAction: UIAction?
        private var danmakuSettingsAction: UIAction?
        private var speedActions: [(Double, UIAction)] = []
        private var aspectActions: [(String, UIAction)] = []
        private var downloadCurrentAction: UIAction?
        private var downloadTasksAction: UIAction?

        private func setTitle(_ action: UIAction?, _ title: String) {
            guard let action, action.title != title else { return }
            action.title = title
            action.discoverabilityTitle = title
        }
        /// Image name currently on each action, so refreshes
        /// only touch the image when it actually changes
        /// (re-setting it on every store publish rebuilt the
        /// transport item's appearance for nothing).
        private var lastImageNames: [ObjectIdentifier: String] = [:]
        private func setImage(_ action: UIAction?, _ name: String) {
            guard let action,
                  lastImageNames[ObjectIdentifier(action)] != name
            else { return }
            lastImageNames[ObjectIdentifier(action)] = name
            action.image = UIImage(systemName: name)
        }
        private func setState(_ action: UIAction?, _ on: Bool) {
            guard let action else { return }
            let state: UIMenuElement.State = on ? .on : .off
            if action.state != state { action.state = state }
        }
        private func setAttributes(_ action: UIAction?,
                                   _ attrs: UIMenuElement.Attributes) {
            guard let action, action.attributes != attrs else { return }
            action.attributes = attrs
        }

        /// Reflect current state on the already-built items
        /// without touching the bar itself.
        func refreshTransportState() {
            guard transportBuilt else { return }
            if let skip = currentSkip {
                setTitle(skipAction, L.t(skip.isOpening
                    ? "skipOpening" : "skipEnding"))
                setAttributes(skipAction, [])
            } else {
                setAttributes(skipAction, [.hidden])
            }
            setAttributes(episodesAction,
                          episodes.isEmpty ? [.hidden] : [])
            setTitle(episodesAction, L.t("episodeList"))
            setTitle(subtitleAction, L.t("externalSubtitle"))
            setTitle(reloadAction, L.t("reloadStream"))
            setTitle(danmakuSettingsAction, L.t("danmakuSettings"))
            setTitle(downloadTasksAction, L.t("downloadTasks"))
            for (value, action) in aspectActions {
                setTitle(action, L.t(value == "fill"
                    ? "aspectFill"
                    : value == "stretch"
                        ? "aspectStretch" : "aspectOriginal"))
            }
            setTitle(danmakuAction,
                     "\(L.t("danmaku")) \(L.t(danmakuEnabled ? "on" : "off"))")
            setImage(danmakuAction, danmakuEnabled
                ? "text.bubble.fill" : "text.bubble")
            setTitle(infoAction,
                     "\(L.t("mediaInfo")) \(L.t(debugInfoOn ? "on" : "off"))")
            setState(infoAction, debugInfoOn)
            for (rate, action) in speedActions {
                setState(action, rate == playbackRate)
            }
            for (value, action) in aspectActions {
                setState(action, value == videoGravity)
            }
            setTitle(downloadCurrentAction, L.t(currentDownloadActive
                ? "cancelDownloadCurrent" : "downloadCurrent"))
            setImage(downloadCurrentAction, currentDownloadActive
                ? "xmark.circle" : "arrow.down.to.line")
            setAttributes(downloadCurrentAction,
                          currentDownloadActive ? [.destructive] : [])
            builtDownloadActive = currentDownloadActive
        }

        func rebuildTransportItems(force: Bool = false) {
            guard let vc = viewController else { return }
            if transportBuilt, !force {
                refreshTransportState()
                return
            }
            transportBuilt = true
            lastImageNames = [:]
            // Skip opening/ending: present from the start,
            // hidden until inside the AniSkip interval.
            let skip = transportAction(
                title: L.t("skipOpening"),
                systemImage: "forward.end.fill") { [weak self] in
                guard let self, let player = self.player,
                      let current = self.currentSkip else { return }
                let target = self.adjustedEnd(current)
                player.seek(to: CMTime(seconds: target + 0.5,
                                       preferredTimescale: 600),
                            toleranceBefore: .zero, toleranceAfter: .zero)
                self.currentSkip = nil
                self.refreshTransportState()
            }
            skip.attributes = [.hidden]
            skipAction = skip
            // Top level kept to four distinct icons (the old
            // row had three near-identical speech bubbles and
            // two list icons): episodes, danmaku on/off,
            // subtitles, and a More menu holding the rest
            // (reload included) with full text labels. Same
            // UIKit row.
            let episodesItem = transportAction(
                title: L.t("episodeList"),
                systemImage: "list.number") { [weak self] in
                self?.presentSheet(.episodes)
            }
            episodesAction = episodesItem
            let danmakuItem = transportAction(
                title: "\(L.t("danmaku")) \(L.t(danmakuEnabled ? "on" : "off"))",
                systemImage: danmakuEnabled
                    ? "text.bubble.fill" : "text.bubble") { [weak self] in
                guard let self else { return }
                self.danmakuEnabled.toggle()
                self.onDanmakuToggle(self.danmakuEnabled)
                if var s = self.overlay?.settings {
                    s.enabled = self.danmakuEnabled
                    self.overlay?.settings = s
                }
                self.overlay?.setNeedsDisplay()
                self.refreshTransportState()
            }
            danmakuAction = danmakuItem
            let subtitleItem = transportAction(
                title: L.t("externalSubtitle"),
                systemImage: "captions.bubble") { [weak self] in
                self?.presentSheet(.subtitle)
            }
            subtitleAction = subtitleItem
            let rates: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]
            speedActions = rates.map { rate in
                (rate, UIAction(title: rateLabel(rate),
                                state: rate == playbackRate ? .on : .off) {
                    [weak self] _ in
                    guard let self else { return }
                    self.endBoost()
                    self.playbackRate = rate
                    self.onRateChange(rate)
                    self.applyPlaybackSettings()
                    self.refreshTransportState()
                })
            }
            // Submenu titles carry no current value: UIMenu
            // titles are immutable, so a value baked in at
            // build time would go stale. The checkmark on
            // the chosen child shows the current value.
            let speedMenu = UIMenu(
                title: L.t("playbackSpeed"),
                image: UIImage(systemName: "gauge.with.dots.needle.50percent"),
                children: speedActions.map(\.1))
            let gravities: [(String, String)] = [
                ("aspect", L.t("aspectOriginal")),
                ("fill", L.t("aspectFill")),
                ("stretch", L.t("aspectStretch")),
            ]
            aspectActions = gravities.map { value, label in
                (value, UIAction(title: label,
                                 state: value == videoGravity ? .on : .off) {
                    [weak self] _ in
                    guard let self else { return }
                    self.videoGravity = value
                    self.onGravityChange(value)
                    self.applyPlaybackSettings()
                    self.refreshTransportState()
                })
            }
            let aspectMenu = UIMenu(
                title: L.t("aspectRatio"),
                image: UIImage(systemName: "aspectratio"),
                children: aspectActions.map(\.1))
            // Download this episode + download tasks merged
            // into one Download submenu. While this episode
            // from this source is downloading, the first item
            // turns red and reads "cancel download of this
            // episode" (the handler then asks to confirm).
            let downloadCurrent = transportAction(
                title: L.t(currentDownloadActive
                    ? "cancelDownloadCurrent" : "downloadCurrent"),
                systemImage: currentDownloadActive
                    ? "xmark.circle" : "arrow.down.to.line",
                destructive: currentDownloadActive) { [weak self] in
                self?.onDownloadCurrent()
            }
            downloadCurrentAction = downloadCurrent
            let downloadTasks = transportAction(
                title: L.t("downloadTasks"),
                systemImage: "tray.full") { [weak self] in
                self?.presentSheet(.downloads)
            }
            downloadTasksAction = downloadTasks
            let downloadMenu = UIMenu(
                title: L.t("download"),
                image: UIImage(systemName: "arrow.down.to.line"),
                children: [downloadCurrent, downloadTasks])
            let reload = transportAction(
                title: L.t("reloadStream"),
                systemImage: "arrow.clockwise.circle") { [weak self] in
                self?.onReload()
            }
            reloadAction = reload
            // Media info is now the top-right debug overlay,
            // toggled here; no full-screen page, no sheet.
            let info = transportAction(
                title: "\(L.t("mediaInfo")) \(L.t(debugInfoOn ? "on" : "off"))",
                systemImage: "info.circle") { [weak self] in
                guard let self else { return }
                self.debugInfoOn.toggle()
                self.onToggleDebugInfo()
                self.refreshTransportState()
            }
            info.state = debugInfoOn ? .on : .off
            infoAction = info
            let danmakuSettings = transportAction(
                title: L.t("danmakuSettings"),
                systemImage: "slider.horizontal.3") { [weak self] in
                self?.presentSheet(.danmaku)
            }
            danmakuSettingsAction = danmakuSettings
            let more = UIMenu(
                title: L.t("more"),
                image: UIImage(systemName: "ellipsis.circle"),
                children: [
                    reload,
                    info,
                    danmakuSettings,
                    speedMenu,
                    aspectMenu,
                    downloadMenu,
                ])
            vc.transportBarCustomMenuItems = [
                skip, episodesItem, danmakuItem, subtitleItem, more,
            ]
            refreshTransportState()
        }

        private func rateLabel(_ rate: Double) -> String {
            rate == 1.0 ? "1×" : String(format: "%.2g×", rate)
        }

        /// Episode-length correction: sources cut differently, so
        /// shift the ending interval by the length difference
        /// (opening stays anchored at the start).
        private func adjusted(_ skip: SkipInterval) -> SkipInterval {
            guard !skip.isOpening, skip.episodeLength > 0,
                  let duration = player?.currentItem?.duration,
                  duration.isNumeric else { return skip }
            let seconds = CMTimeGetSeconds(duration)
            guard seconds.isFinite, seconds > 0 else { return skip }
            let diff = seconds - skip.episodeLength
            guard abs(diff) < 180 else { return skip }
            return SkipInterval(start: skip.start + diff,
                                end: skip.end + diff,
                                isOpening: skip.isOpening,
                                episodeLength: skip.episodeLength)
        }
        private func adjustedEnd(_ skip: SkipInterval) -> Double {
            adjusted(skip).end
        }

        func tick(_ time: CMTime) {
            guard !tornDown, let player else { return }
            if boostActive, player.rate > 0,
               abs(Double(player.rate) - boostEffectiveRate) > 0.01 {
                player.rate = Float(boostEffectiveRate)
            }
            let seconds = CMTimeGetSeconds(time)
            guard seconds.isFinite else { return }
            // Progress saving every 5 seconds (10 x 0.5s ticks).
            // Resume guard evaluated every tick, so it clears
            // as soon as the seek lands.
            var resumeBlocked = false
            if let target = resumeTarget {
                if seconds >= target - 10
                    || (resumeGuardUntil.map { Date() > $0 } ?? true) {
                    resumeTarget = nil
                    resumeGuardUntil = nil
                } else {
                    resumeBlocked = true
                }
            }
            let rawDuration = CMTimeGetSeconds(
                player.currentItem?.duration ?? .zero)
            let trustedDuration = noteDuration(rawDuration)
            tickCount += 1
            if tickCount % 10 == 0 {
                if !resumeBlocked {
                    onProgress(seconds, trustedDuration)
                }
            }
            // Skip button appears/disappears with the interval.
            let active = skipIntervals.map(adjusted).first {
                seconds >= $0.start && seconds < $0.end - 1
            }
            if active != currentSkip {
                currentSkip = active
                refreshTransportState()
            }
            // Dual external subtitle lines (UIKit label overlays,
            // primary Chinese below, secondary Japanese above).
            updateLabel(subtitleLabel, cues: subtitleCues,
                        enabled: subtitleEnabled,
                        offset: subtitleOffset, seconds: seconds)
            updateLabel(secondaryLabel, cues: secondaryCues,
                        enabled: secondaryEnabled,
                        offset: secondaryOffset, seconds: seconds)
        }
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        CrashReporter.breadcrumb("player make")
        let item = request.preloadedItem ?? StreamAsset.make(url: request.url, referer: request.referer.isEmpty ? request.episodePageURL : request.referer)
        let player = AVPlayer(playerItem: item)
        let coordinator = context.coordinator
        coordinator.player = player
        coordinator.skipIntervals = skipIntervals
        coordinator.subtitleCues = subtitleCues
        coordinator.subtitleEnabled = subtitleEnabled
        coordinator.subtitleFontSize = subtitleFontSize
        coordinator.subtitleOffset = subtitleOffset
        coordinator.secondaryCues = secondaryCues
        coordinator.secondaryEnabled = secondaryEnabled
        coordinator.secondaryFontSize = secondaryFontSize
        coordinator.secondaryOffset = secondaryOffset
        coordinator.aiEnabled = aiEnabled
        coordinator.onAIStatus = onAIStatus
        coordinator.playbackRate = playbackRate
        coordinator.touchBoostRate = touchBoostRate
        coordinator.onBoostChange = onBoostChange
        coordinator.language = language
        coordinator.videoGravity = videoGravity
        coordinator.sheetContent = sheetContent
        coordinator.episodes = request.episodes
        coordinator.onRateChange = onRateChange
        coordinator.onDanmakuToggle = onDanmakuToggle
        coordinator.onReload = onReload
        coordinator.onToggleDebugInfo = onToggleDebugInfo
        coordinator.debugInfoOn = debugInfoOn
        coordinator.onPlaybackFailed = onPlaybackFailed
        coordinator.danmakuEnabled = settings.enabled
        coordinator.onGravityChange = onGravityChange
        coordinator.onDownloadCurrent = onDownloadCurrent
        coordinator.currentDownloadActive = currentDownloadActive
        coordinator.onProgress = onProgress

        coordinator.streamURL = request.url
        coordinator.streamReferer = request.referer.isEmpty
            ? request.episodePageURL : request.referer
        coordinator.headerVariant = 0
        coordinator.fallbackPosition = request.resumeTime
        let vc = SuzuhanaPlayerViewController()
        vc.onMenuExit = onMenuExit
        vc.onControlsVisibility = onControlsVisibility
        vc.onBoostStart = { [weak coordinator] in
            coordinator?.startBoost()
        }
        vc.onBoostEnd = { [weak coordinator] in
            coordinator?.endBoost()
        }
        vc.player = player
        vc.showsPlaybackControls = true
        coordinator.viewController = vc
        coordinator.rebuildTransportItems()
        coordinator.applyPlaybackSettings()

        let overlay = DanmakuOverlayView()
        overlay.player = player
        overlay.settings = settings
        overlay.items = danmaku
        if let host = vc.contentOverlayView {
            overlay.frame = host.bounds
            overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(overlay)

            let label = UILabel()
            label.numberOfLines = 0
            label.textAlignment = .center
            label.textColor = .white
            label.font = .boldSystemFont(ofSize: CGFloat(subtitleFontSize))
            label.shadowColor = .black
            label.shadowOffset = CGSize(width: 2, height: 2)
            label.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(
                    equalTo: host.leadingAnchor, constant: 120),
                label.trailingAnchor.constraint(
                    equalTo: host.trailingAnchor, constant: -120),
                label.bottomAnchor.constraint(
                    equalTo: host.bottomAnchor, constant: -70),
            ])
            coordinator.subtitleLabel = label

            // Secondary (Japanese) line above the primary line,
            // AI experiment status above that. All UIKit labels
            // in the same content overlay as danmaku/subtitles.
            func makeLabel(size: Double, color: UIColor) -> UILabel {
                let l = UILabel()
                l.numberOfLines = 0
                l.textAlignment = .center
                l.textColor = color
                l.font = .boldSystemFont(ofSize: CGFloat(size))
                l.shadowColor = .black
                l.shadowOffset = CGSize(width: 2, height: 2)
                l.translatesAutoresizingMaskIntoConstraints = false
                host.addSubview(l)
                NSLayoutConstraint.activate([
                    l.leadingAnchor.constraint(
                        equalTo: host.leadingAnchor, constant: 120),
                    l.trailingAnchor.constraint(
                        equalTo: host.trailingAnchor, constant: -120),
                ])
                return l
            }
            let secondary = makeLabel(size: secondaryFontSize,
                                      color: UIColor(white: 1, alpha: 0.92))
            secondary.bottomAnchor.constraint(
                equalTo: label.topAnchor, constant: -8).isActive = true
            coordinator.secondaryLabel = secondary
            let ai = makeLabel(size: 26,
                               color: UIColor(red: 1, green: 0.85,
                                              blue: 0.6, alpha: 0.95))
            ai.bottomAnchor.constraint(
                equalTo: secondary.topAnchor, constant: -8).isActive = true
            ai.isHidden = !aiEnabled
            coordinator.aiLabel = ai
        }
        coordinator.overlay = overlay

        // Resume only once ready: seeking an unloaded item
        // with zero tolerance could fail the item outright.
        // The seek result is verified and retried with growing
        // tolerance; until it lands, the coordinator blocks
        // progress saving so playback from the start cannot
        // overwrite the saved resume position.
        if request.resumeTime > 5 {
            coordinator.resumeTarget = request.resumeTime
            coordinator.resumeGuardUntil =
                Date().addingTimeInterval(45)
            let resume = request.resumeTime
            Task { @MainActor [weak coordinator] in
                guard await StreamAsset.waitReady(item, timeout: 25)
                else {
                    // A header-variant fallback may have swapped
                    // in a new item that still needs this resume
                    // target; only clear when ours is current.
                    if coordinator?.player?.currentItem === item {
                        coordinator?.resumeTarget = nil
                        coordinator?.resumeGuardUntil = nil
                    }
                    return
                }
                // A shorter cut than the saved position was
                // taken from: land before the end instead of
                // seeking past it and failing every retry.
                var effective = resume
                let duration = CMTimeGetSeconds(item.duration)
                if duration.isFinite, duration > 30 {
                    effective = min(resume, duration - 15)
                }
                coordinator?.resumeTarget = effective
                let target = CMTime(seconds: effective,
                                    preferredTimescale: 600)
                for tolerance in [2.0, 5.0] {
                    if Task.isCancelled { break }
                    let ok = await item.seek(
                        to: target,
                        toleranceBefore: CMTime(
                            seconds: tolerance, preferredTimescale: 600),
                        toleranceAfter: CMTime(
                            seconds: tolerance, preferredTimescale: 600))
                    let now = CMTimeGetSeconds(item.currentTime())
                    if ok, now.isFinite, abs(now - effective) <= 10 {
                        break
                    }
                }
            }
        }
        coordinator.timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main) { [weak coordinator] time in
            coordinator?.tick(time)
        }
        // Expired link / 🚫: surface a reload prompt instead
        // of a dead player. Stall alone is transient
        // buffering, not failure.
        coordinator.observeCurrentItem()
        onPlayerReady(player)
        player.play()
        coordinator.applyPlaybackSettings()
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.overlay?.settings = settings
        coordinator.overlay?.items = danmaku
        coordinator.skipIntervals = skipIntervals
        coordinator.subtitleCues = subtitleCues
        coordinator.subtitleEnabled = subtitleEnabled
        coordinator.subtitleFontSize = subtitleFontSize
        coordinator.subtitleOffset = subtitleOffset
        coordinator.secondaryCues = secondaryCues
        coordinator.secondaryEnabled = secondaryEnabled
        coordinator.secondaryFontSize = secondaryFontSize
        coordinator.secondaryOffset = secondaryOffset
        coordinator.aiEnabled = aiEnabled
        coordinator.onAIStatus = onAIStatus
        coordinator.sheetContent = sheetContent
        coordinator.episodes = request.episodes
        coordinator.onRateChange = onRateChange
        coordinator.onDanmakuToggle = onDanmakuToggle
        coordinator.onReload = onReload
        coordinator.onToggleDebugInfo = onToggleDebugInfo
        coordinator.debugInfoOn = debugInfoOn
        coordinator.onPlaybackFailed = onPlaybackFailed
        coordinator.onGravityChange = onGravityChange
        coordinator.onDownloadCurrent = onDownloadCurrent
        coordinator.currentDownloadActive = currentDownloadActive
        coordinator.onProgress = onProgress
        // State changes update the existing transport items
        // in place. Reassigning transportBarCustomMenuItems
        // rebuilt the bar and reset remote focus to the
        // first item (episodes) after every action.
        coordinator.danmakuEnabled = settings.enabled
        coordinator.playbackRate = playbackRate
        coordinator.touchBoostRate = touchBoostRate
        coordinator.onBoostChange = onBoostChange
        coordinator.videoGravity = videoGravity
        if coordinator.language != language {
            coordinator.language = language
            coordinator.rebuildTransportItems(force: true)
        }
        if coordinator.streamURL != request.url {
            coordinator.streamURL = request.url
            coordinator.streamReferer = request.referer.isEmpty
                ? request.episodePageURL : request.referer
            coordinator.headerVariant = 0
            coordinator.fallbackPosition = request.resumeTime
        }
        coordinator.refreshTransportState()
        coordinator.observeCurrentItem()
        coordinator.applyPlaybackSettings()
        if let vc = vc as? SuzuhanaPlayerViewController {
            vc.onMenuExit = onMenuExit
            vc.onControlsVisibility = onControlsVisibility
            vc.onBoostStart = { [weak coordinator] in
                coordinator?.startBoost()
            }
            vc.onBoostEnd = { [weak coordinator] in
                coordinator?.endBoost()
            }
        }
    }

    static func dismantleUIViewController(_ vc: AVPlayerViewController,
                                          coordinator: Coordinator) {
        CrashReporter.breadcrumb("player dismantle start")
        coordinator.tornDown = true
        // Last position out before teardown (episode switch or
        // exit); onProgress is bound to this episode.
        if let player = coordinator.player {
            let seconds = CMTimeGetSeconds(player.currentTime())
            if seconds.isFinite, seconds > 0,
               coordinator.resumeTarget == nil {
                coordinator.onProgress(
                    seconds, coordinator.stableDuration)
            }
        }
        if let observer = coordinator.timeObserver {
            coordinator.player?.removeTimeObserver(observer)
            coordinator.timeObserver = nil
        }
        coordinator.itemObservers.forEach { $0.invalidate() }
        coordinator.itemObservers = []
        coordinator.notificationObservers.forEach {
            NotificationCenter.default.removeObserver($0)
        }
        coordinator.notificationObservers = []
        coordinator.observedItem = nil
        coordinator.aiExtractor?.detach()
        coordinator.aiExtractor = nil
        coordinator.endBoost()
        coordinator.overlay?.stop()
        coordinator.overlay?.removeFromSuperview()
        coordinator.overlay = nil
        coordinator.subtitleLabel = nil
        coordinator.secondaryLabel = nil
        coordinator.aiLabel = nil
        coordinator.sheetContent = nil
        let player = coordinator.player
        player?.pause()
        ProxyStreamLoader.cancel(item: player?.currentItem)
        // Detach the player from the view controller while
        // we still hold it, so AVKit cancels its loading
        // requests against a live item instead of the item
        // deallocating under in-flight requests (the crash
        // about a second after returning to the episode
        // list). Then keep player/item alive briefly.
        if let playerVC = vc as? SuzuhanaPlayerViewController {
            playerVC.onMenuExit = nil
            playerVC.onControlsVisibility = nil
            playerVC.onBoostStart = nil
            playerVC.onBoostEnd = nil
            playerVC.teardown()
        }
        vc.transportBarCustomMenuItems = []
        vc.player = nil
        coordinator.viewController = nil
        coordinator.player = nil
        if let player {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                ProxyStreamLoader.cancel(item: player.currentItem)
                player.replaceCurrentItem(with: nil)
                CrashReporter.breadcrumb(
                    "player teardown grace elapsed")
            }
        }
        CrashReporter.breadcrumb("player dismantle end")
    }
}


/// AVPlayerViewController with correct Menu (back) behaviour:
/// while the transport bar is floating, Menu only hides it;
/// Menu again (controls hidden) exits playback. Visibility is
/// reported so title / resume / download overlays follow the
/// same floating UI. There is no public API for transport-bar
/// visibility, so it is tracked from remote presses plus an
/// auto-hide timer matching the system behaviour.
final class SuzuhanaPlayerViewController: AVPlayerViewController,
    UIGestureRecognizerDelegate {
    var onMenuExit: (() -> Void)?
    var onControlsVisibility: ((Bool) -> Void)?
    var onBoostStart: (() -> Void)?
    var onBoostEnd: (() -> Void)?
    /// Resting-finger detection: a touch that stays put for
    /// a short delay with no press and no swipe is a light
    /// rest on the touch surface. Swipes (focus/scrub) and
    /// presses (click) cancel it, so normal remote use never
    /// triggers the boost by accident.
    private var boostPending: DispatchWorkItem?
    private var boostTouchStart: CGPoint?
    private var boostTouchActive = false
    private var pressDown = false
    private var boostRecognizer: UILongPressGestureRecognizer?

    override func viewDidLoad() {
        super.viewDidLoad()
        // AVPlayerViewController's own subviews / recognizers
        // swallow the remote's indirect touches, so the
        // subclass touchesBegan below often never fires and
        // touch-boost did nothing. A long-press recognizer on
        // the controller's view receives the resting finger
        // regardless; it must not cancel touches or block the
        // system's own recognizers (focus / scrub / click).
        // Root cause of touch-boost never firing: gesture
        // recognizers default to allowedTouchTypes [.direct],
        // and Siri Remote touches are .indirect, so the
        // recognizer silently received nothing. tvOS pan /
        // long-press recognizers must opt into indirect
        // touches explicitly (WWDC16 session 210).
        let recognizer = makeBoostRecognizer()
        view.addGestureRecognizer(recognizer)
        boostRecognizer = recognizer
        // Also on the content overlay: indirect touches are
        // delivered to the focused view, and the overlay sits
        // in that hierarchy above the video.
        if let overlay = contentOverlayView {
            overlay.addGestureRecognizer(makeBoostRecognizer())
        }
        let pan = UIPanGestureRecognizer(
            target: self, action: #selector(boostPan(_:)))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        pan.allowedPressTypes = []
        pan.cancelsTouchesInView = false
        pan.delegate = self
        view.addGestureRecognizer(pan)
    }

    private func makeBoostRecognizer() -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer(
            target: self, action: #selector(boostGesture(_:)))
        recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        recognizer.allowedPressTypes = []
        recognizer.minimumPressDuration = 0.35
        // Indirect-touch locations map the small touch
        // surface onto the whole screen, so a resting finger
        // drifts hundreds of points; a tight movement limit
        // cancelled the boost before it started.
        recognizer.allowableMovement = 1_000
        recognizer.cancelsTouchesInView = false
        recognizer.delegate = self
        return recognizer
    }

    @objc private func boostPan(_ recognizer: UIPanGestureRecognizer) {
        // Diagnostic + fallback: a resting finger that drifts
        // slightly begins a pan; report it so the user can see
        // whether indirect touches reach the player at all.
        if recognizer.state == .began {
        } else if recognizer.state == .ended
                    || recognizer.state == .cancelled {
            if !boostTouchActive {
            }
        }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        touch.type == .indirect
    }

    @objc private func boostGesture(
        _ recognizer: UILongPressGestureRecognizer) {
        switch recognizer.state {
        case .began:
            guard !boostTouchActive,
                  presentedViewController == nil, !pressDown,
                  player?.rate ?? 0 > 0 else { return }
            cancelBoostPending()
            boostTouchActive = true
            onBoostStart?()
            suppressControlsForBoost()
        case .changed:
            // A real swipe (focus / scrub) ends the boost;
            // small resting drift does not.
            let translation = recognizer.location(in: view)
            if let start = boostTouchStart {
                let dx = translation.x - start.x
                let dy = translation.y - start.y
                if (dx * dx + dy * dy).squareRoot() > 700 {
                    endBoostTouch()
                }
            } else {
                boostTouchStart = translation
            }
        case .ended, .cancelled, .failed:
            endBoostTouch()
        default:
            break
        }
    }

    private func cancelBoostPending() {
        boostPending?.cancel()
        boostPending = nil
        boostTouchStart = nil
    }
    private func endBoostTouch() {
        cancelBoostPending()
        if boostTouchActive {
            boostTouchActive = false
            onBoostEnd?()
            restoreControlsAfterBoost()
        }
    }
    /// The resting finger itself wakes AVKit's transport bar,
    /// so during touch-boost the floating UI (progress bar /
    /// transport row / title overlay) floated up over the
    /// video. Suppress playback controls for the whole boost;
    /// only the top boost-rate capsule (a separate SwiftUI
    /// overlay, not tied to controlsVisible) stays.
    private func suppressControlsForBoost() {
        hideTimer?.invalidate()
        hideTimer = nil
        showsPlaybackControls = false
        controlsVisible = false
    }
    private func restoreControlsAfterBoost() {
        // Re-enabling shows the bar again; mirror that and
        // restart the auto-hide so Menu behaviour stays in
        // sync (first Menu hides, second exits). Skipped
        // while tearing down / disappearing, where reviving
        // controls on a dying player is pointless.
        guard viewIfLoaded?.window != nil,
              presentedViewController == nil else {
            showsPlaybackControls = true
            return
        }
        showsPlaybackControls = true
        noteInteraction()
    }
    private(set) var controlsVisible = true {
        didSet {
            if oldValue != controlsVisible {
                onControlsVisibility?(controlsVisible)
            }
        }
    }
    private var hideTimer: Timer?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        noteInteraction()
    }

    /// Called from dismantle: no timer, pending boost work
    /// or gesture may outlive the player.
    func teardown() {
        endBoostTouch()
        boostPending?.cancel()
        boostPending = nil
        hideTimer?.invalidate()
        hideTimer = nil
        view.gestureRecognizers?.forEach {
            view.removeGestureRecognizer($0)
        }
        contentOverlayView?.gestureRecognizers?.forEach {
            contentOverlayView?.removeGestureRecognizer($0)
        }
    }

    deinit {
        hideTimer?.invalidate()
        boostPending?.cancel()
    }

    override func viewWillDisappear(_ animated: Bool) {
        endBoostTouch()
        super.viewWillDisappear(animated)
        // No timer may outlive the player: the paused re-check
        // loop otherwise kept rescheduling after exit.
        hideTimer?.invalidate()
        hideTimer = nil
    }

    private func noteInteraction() {
        controlsVisible = true
        scheduleHide()
    }

    private func scheduleHide() {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) {
            [weak self] _ in
            guard let self else { return }
            if self.presentedViewController != nil
                || self.player?.timeControlStatus == .paused {
                // A sheet is up (controls must still be visible
                // when it closes, or the next Menu press would
                // exit instead of hiding) or playback is paused
                // (the system keeps controls up): check again.
                self.scheduleHide()
            } else {
                self.controlsVisible = false
            }
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressDown = true
        // Any real press (click / arrows / menu) is not a
        // light rest: cancel/end the boost first.
        endBoostTouch()
        // A sheet is presented above the player: Menu belongs
        // to that sheet (one layer back), never to playback.
        if presentedViewController != nil {
            super.pressesBegan(presses, with: event)
            return
        }
        for press in presses where press.type == .menu {
            if controlsVisible {
                // First Menu press: only collapse the floating UI.
                controlsVisible = false
                hideTimer?.invalidate()
                hideTimer = nil
                super.pressesBegan(presses, with: event)
            } else {
                // Controls already hidden: exit playback.
                onMenuExit?()
            }
            return
        }
        noteInteraction()
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressDown = false
        super.pressesEnded(presses, with: event)
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressDown = false
        super.pressesCancelled(presses, with: event)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        noteInteraction()
        super.touchesBegan(touches, with: event)
        guard presentedViewController == nil, !pressDown,
              player?.rate ?? 0 > 0,
              let touch = touches.first,
              touch.type == .indirect else { return }
        cancelBoostPending()
        boostTouchStart = touch.location(in: view)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.presentedViewController == nil,
                  self.player?.rate ?? 0 > 0 else { return }
            self.boostTouchActive = true
            self.onBoostStart?()
            self.suppressControlsForBoost()
        }
        boostPending = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.35, execute: work)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        guard let start = boostTouchStart,
              let touch = touches.first else { return }
        let now = touch.location(in: view)
        let dx = now.x - start.x, dy = now.y - start.y
        let distance = (dx * dx + dy * dy).squareRoot()
        // A swipe is focus/scrub navigation, not a rest.
        if boostTouchActive {
            if distance > 700 { endBoostTouch() }
        } else if distance > 400 {
            cancelBoostPending()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        endBoostTouch()
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        endBoostTouch()
        super.touchesCancelled(touches, with: event)
    }
}

/// Opaque full-screen host for player sheets. Menu dismisses
/// exactly this layer and returns to playback; inner sheets
/// presented by the content receive Menu first.
final class PlayerSheetHostingController: UIHostingController<AnyView> {
    override func pressesBegan(_ presses: Set<UIPress>,
                               with event: UIPressesEvent?) {
        if presentedViewController == nil,
           presses.contains(where: { $0.type == .menu }) {
            dismiss(animated: true)
            return
        }
        super.pressesBegan(presses, with: event)
    }
}
