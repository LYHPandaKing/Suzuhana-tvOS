import SwiftUI
import AVKit
import UIKit

/// Stream asset WITH headers. AVPlayerItem(url:) sent no
/// Referer/User-Agent, so re-resolved signed links that check
/// them failed (🚫) even though the page resolver succeeded.
enum StreamAsset {
    static func make(url: URL, referer: String) -> AVPlayerItem {
        var headers = ["User-Agent": Net.ua]
        if !referer.isEmpty { headers["Referer"] = referer }
        let asset = AVURLAsset(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": headers])
        return AVPlayerItem(asset: asset)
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
                            ? Color.green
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
                                                .foregroundColor(.green)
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
    @State private var reloading = false
    @State private var confirmCancelDownload = false
    @State private var logoURL: URL?

    private var req: PlayRequest { current ?? request }

    /// Active download of THIS episode from THIS source, if
    /// any (queued / downloading / uploading). Matched by
    /// stream link, or source + show + episode (+ road when
    /// both sides name one), so a download started from the
    /// episode list counts too, not only from the player.
    private var activeCurrentDownload: DownloadTask? {
        uploads.tasks.first { task in
            guard task.isActive else { return false }
            if !req.stream.isEmpty, task.stream == req.stream {
                return true
            }
            guard (task.sourceName ?? "") == req.rule,
                  !req.rule.isEmpty else { return false }
            let sameShow = (task.showTitle ?? "") == req.showTitle
                || (task.showTitle ?? "").isEmpty
                || req.showTitle.isEmpty
            let sameEpisode: Bool
            if let n = task.episodeNumber, n > 0, req.episode > 0 {
                sameEpisode = n == req.episode
            } else {
                sameEpisode = (task.episodeName ?? "") == req.episodeName
                    && !req.episodeName.isEmpty
            }
            let sameRoad = (task.roadName ?? "") == req.road
                || (task.roadName ?? "").isEmpty || req.road.isEmpty
            return sameShow && sameEpisode && sameRoad
        }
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
        case info, danmaku, downloads, subtitle, episodes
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
                currentDownloadActive: activeCurrentDownload != nil,
                videoGravity: store.videoGravity,
                sheetContent: { which in AnyView(sheetView(which)) },
                onRateChange: { store.playbackRate = $0 },
                onDanmakuToggle: { store.danmakuSettings.enabled = $0 },
                onReload: { Task { await reloadStream() } },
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
                                    japaneseTitle: req.japaneseTitle)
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
                onPlayerReady: { p in DispatchQueue.main.async { playerRef = p; playbackFailed = false } },
                onProgress: { seconds, duration in
                    store.saveProgress(bgmId: req.bgmId,
                                       episodeName: req.episodeName,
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
            .task(id: req.bgmId) {
                logoURL = await AnimeLogo.fetch(
                    bgmId: req.bgmId, japaneseTitle: req.japaneseTitle,
                    showTitle: req.showTitle)
            }
            .allowsHitTesting(false)
            // Fade together with the built-in floating UI.
            .opacity(controlsVisible ? 1 : 0)
            .animation(.easeInOut(duration: 0.35), value: controlsVisible)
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
            if store.danmakuOn {
                // Saved wording for this anime wins.
                let keyword = store.playerSearchName(
                    bgmId: req.bgmId, kind: "danmaku") ?? req.showTitle
                danmaku = await Danmaku.fetch(title: keyword,
                                              episode: req.episode)
                if danmaku.isEmpty, keyword != req.showTitle {
                    danmaku = await Danmaku.fetch(title: req.showTitle,
                                                  episode: req.episode)
                }
            }
            if store.skipEnabled {
                skipIntervals = await AniSkip.fetch(
                    bgmId: req.bgmId,
                    japaneseTitle: req.japaneseTitle,
                    showTitle: req.showTitle,
                    episode: req.episode)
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

            case .info:
                MediaInfoView(
                    title: req.title,
                    subtitle: [req.showTitle, req.episodeName,
                               req.rule, req.road]
                        .filter { !$0.isEmpty }
                        .joined(separator: " · "),
                    player: playerRef,
                    streamURL: req.url, referer: req.referer,
                    danmakuCount: danmaku.count,
                    downloadSummary: uploads.totalCount > 0
                        ? "\(L.t("downloadingCount"))：\(uploads.activeCount) / \(uploads.totalCount)"
                            + (uploads.overallPercent.map { " · \($0)%" } ?? "")
                        : nil)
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
                                    aliasTitles: req.aliasTitles) { items in
                    danmaku = items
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
                    aiStatus: aiStatus) { track, cues, name in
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
        let position = playerRef.map {
            CMTimeGetSeconds($0.currentTime())
        } ?? req.resumeTime
        let wasPlaying = (playerRef?.rate ?? 0) > 0
            || playerRef?.timeControlStatus == .waitingToPlayAtSpecifiedRate
        switchGeneration += 1
        let generation = switchGeneration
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
                let results = await RuleEngine.search(
                    rule: rule, keyword: keyword)
                guard generation == switchGeneration else { return }
                // Best match: same source title, same road,
                // and it must contain this episode.
                let ranked = results.compactMap {
                    result -> (Int, SourceResult, Episode)? in
                    guard let ep = result.episodes.first(
                        where: { $0.name == req.episodeName })
                        ?? result.episodes.first(
                            where: { $0.number == req.episode })
                    else { return nil }
                    var score = 0
                    if result.title == req.episodeTitle { score += 4 }
                    if result.road == req.road { score += 2 }
                    if ep.name == req.episodeName { score += 1 }
                    return (score, result, ep)
                }.sorted { $0.0 > $1.0 }
                if let best = ranked.first, best.0 >= 3 {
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
        guard let fresh else { await fail(); return }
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
        let item = StreamAsset.make(url: url, referer: assetReferer)
        let probe = AVPlayer(playerItem: item)
        probe.isMuted = true
        let ready = await StreamAsset.waitReady(item, timeout: 20)
        guard generation == switchGeneration else {
            probe.replaceCurrentItem(with: nil); return
        }
        guard ready else {
            probe.replaceCurrentItem(with: nil)
            await fail(); return
        }
        if position.isFinite && position > 5 {
            _ = await item.seek(
                to: CMTime(seconds: position, preferredTimescale: 600),
                toleranceBefore: CMTime(seconds: 2, preferredTimescale: 600),
                toleranceAfter: CMTime(seconds: 2, preferredTimescale: 600))
        }
        probe.replaceCurrentItem(with: nil)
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
        if let player = playerRef {
            let oldItem = player.currentItem
            player.replaceCurrentItem(with: item)
            if wasPlaying { player.play() }
            let swappedReady = await StreamAsset.waitReady(
                item, timeout: 10)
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
        switchGeneration += 1
        let generation = switchGeneration
        resolvingEpisodeName = episode.name
        resolveFailed = false
        playbackFailed = false
        guard let stream = await Resolver.resolve(
                episode.url, referer: req.sourceReferer),
              let url = URL(string: stream) else {
            guard generation == switchGeneration else { return }
            resolvingEpisodeName = ""
            resolveFailed = true
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if generation == switchGeneration { resolveFailed = false }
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
                                    .foregroundColor(.green)
                            } else if store.isWatched(
                                bgmId: request.bgmId,
                                episodeNumber: ep.number) {
                                Label(L.t("completed"),
                                      systemImage: "checkmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundColor(.green)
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

/// Video information as value cards (mockup-5). Every card is
/// always present: a measured value when the source provides
/// one, otherwise 「此來源未提供」 — never a blank page.
struct MediaInfoView: View {
    let title: String
    var subtitle: String = ""
    let player: AVPlayer?
    var streamURL: URL? = nil
    var referer: String = ""
    var danmakuCount: Int? = nil
    var downloadSummary: String? = nil
    @Environment(\.dismiss) var dismiss
    @State private var resolution: String?
    @State private var codec: String?
    @State private var bitrate: String?
    @State private var durationText: String?
    @State private var fileSize: String?
    @State private var loading = true
    @State private var audioOptions: [AVMediaSelectionOption] = []
    @State private var subtitleOptions: [AVMediaSelectionOption] = []
    @State private var debugRows: [(String, String)] = []
    @State private var trackRows: [String] = []
    @State private var errorRows: [String] = []

    private var cards: [(label: String, value: String?)] {
        var list: [(String, String?)] = [
            (L.t("resolution"), resolution),
            (L.t("codec"), codec),
            (L.t("bitrate"), bitrate),
            (L.t("duration"), durationText),
            (L.t("fileSize"), fileSize),
        ]
        if let danmakuCount {
            list.append((L.t("danmakuCount"),
                         "\(danmakuCount) \(L.t("countUnit"))"))
        }
        if let downloadSummary {
            list.append((L.t("downloadTasks"), downloadSummary))
        }
        return list
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L.t("mediaInfo")).font(.largeTitle.bold())
                    Text(subtitle.isEmpty ? title : subtitle)
                        .font(.headline)
                        .foregroundColor(.secondary)
                    if loading {
                        HStack(spacing: 16) {
                            ProgressView()
                            Text(L.t("loading"))
                                .foregroundColor(.secondary)
                        }
                    }
                }
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 28),
                              GridItem(.flexible(), spacing: 28)],
                    spacing: 28) {
                    ForEach(Array(cards.enumerated()), id: \.offset) { _, card in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(card.label)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            Text(card.value ?? SuzuhanaUIText.notProvided)
                                .font(.title3.bold())
                                .foregroundColor(card.value == nil
                                    ? .secondary : .primary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(28)
                        .background(
                            RoundedRectangle(cornerRadius: 20)
                                .fill(Color.white.opacity(0.08)))
                    }
                }
                if !audioOptions.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(L.t("audioTrack")).font(.title3.bold())
                        ForEach(Array(audioOptions.enumerated()),
                                id: \.offset) { _, opt in
                            Button(opt.displayName) {
                                select(opt, audible: true)
                            }
                            .buttonStyle(.card)
                        }
                    }
                }
                if !subtitleOptions.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(L.t("subtitleTrack")).font(.title3.bold())
                        Button(L.t("subtitleOff")) {
                            select(nil, audible: false)
                        }
                        .buttonStyle(.card)
                        ForEach(Array(subtitleOptions.enumerated()),
                                id: \.offset) { _, opt in
                            Button(opt.displayName) {
                                select(opt, audible: false)
                            }
                            .buttonStyle(.card)
                        }
                    }
                }
                if !debugRows.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("除錯資訊（AVPlayerItem 元資料）")
                            .font(.title3.bold())
                        ForEach(Array(debugRows.enumerated()),
                                id: \.offset) { _, row in
                            HStack(alignment: .top, spacing: 24) {
                                Text(row.0)
                                    .foregroundColor(.secondary)
                                    .frame(width: 420, alignment: .leading)
                                Text(row.1)
                                    .frame(maxWidth: .infinity,
                                           alignment: .leading)
                            }
                            .font(.body)
                        }
                        Text("Safari 網頁檢視器需連接 Mac 開發工具排查，app 內無法開啟；此頁即時顯示 AVPlayerViewController／AVPlayerItem 元資料、存取與錯誤紀錄。")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
                if !trackRows.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("軌道詳情").font(.title3.bold())
                        ForEach(Array(trackRows.enumerated()),
                                id: \.offset) { _, row in
                            Text(row).font(.body)
                        }
                    }
                }
                if !errorRows.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("錯誤紀錄").font(.title3.bold())
                        ForEach(Array(errorRows.enumerated()),
                                id: \.offset) { _, row in
                            Text(row).font(.body)
                                .foregroundColor(.red)
                        }
                    }
                }
                HStack(spacing: 28) {
                    Button(L.t("close")) { dismiss() }
                        .buttonStyle(.card)
                    Button(SuzuhanaUIText.refresh) {
                        Task { await refresh() }
                    }
                    .buttonStyle(.card)
                    Text(SuzuhanaUIText.menuCloseHint)
                        .foregroundColor(.secondary)
                }
                .focusSection()
            }
            .padding(64)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await refresh() }
    }

    /// Real values from the playing item: presentation size /
    /// video track natural size, track estimated data rates,
    /// format-description codecs (video / audio), access-log
    /// observed bitrate, and (for HLS) the master playlist
    /// variant list. Anything still unknown stays nil and the
    /// card shows 「此來源未提供」.
    private func refresh() async {
        loading = true
        defer { loading = false }
        // playerRef was set during makeUIViewController and
        // SwiftUI dropped that state write, so player was nil
        // and every card showed 「此來源未提供」 with no debug
        // section. Fall back to loading the stream asset
        // directly (with headers) so info always appears.
        let item: AVPlayerItem
        if let current = player?.currentItem {
            item = current
        } else if let streamURL {
            item = StreamAsset.make(url: streamURL, referer: referer)
            _ = await StreamAsset.waitReady(item, timeout: 15)
        } else {
            debugRows = [("項目狀態", "無播放項目")]
            return
        }
        _ = try? await item.asset.load(.duration)
        _ = try? await item.asset.loadTracks(withMediaType: .video)
        _ = try? await item.asset.loadTracks(withMediaType: .audio)
        if item.presentationSize.width <= 0 {
            _ = await StreamAsset.waitReady(item, timeout: 10)
        }
        var size = item.presentationSize
        var videoBitrate: Double = 0
        var audioBitrate: Double = 0
        var videoCodec = ""
        var audioCodec = ""
        var assetTracks = item.tracks.compactMap(\.assetTrack)
        if assetTracks.isEmpty {
            assetTracks = item.asset.tracks
        }
        for assetTrack in assetTracks {
            let trackCodec = assetTrack.formatDescriptions.first.map {
                Self.codecName(CMFormatDescriptionGetMediaSubType(
                    $0 as! CMFormatDescription))
            } ?? ""
            if assetTrack.mediaType == .video {
                let natural = assetTrack.naturalSize
                    .applying(assetTrack.preferredTransform)
                if abs(natural.width) > 0 {
                    size = CGSize(width: abs(natural.width),
                                  height: abs(natural.height))
                }
                videoBitrate = max(videoBitrate,
                                   Double(assetTrack.estimatedDataRate))
                if videoCodec.isEmpty { videoCodec = trackCodec }
            } else if assetTrack.mediaType == .audio {
                audioBitrate = max(audioBitrate,
                                   Double(assetTrack.estimatedDataRate))
                if audioCodec.isEmpty { audioCodec = trackCodec }
            }
        }
        var totalBitrate = videoBitrate + audioBitrate
        var transferredMB: Double?
        if let event = item.accessLog()?.events.last {
            if event.observedBitrate > 0 {
                totalBitrate = max(totalBitrate, event.observedBitrate)
            }
            if event.numberOfBytesTransferred > 0 {
                transferredMB = Double(event.numberOfBytesTransferred)
                    / 1_000_000
            }
        }
        // HLS master playlist variants (resolution / bandwidth /
        // codecs), when the stream is HLS.
        if let streamURL,
           streamURL.absoluteString.lowercased().contains(".m3u8"),
           let (data, _) = try? await URLSession.shared.data(
               for: { var r = URLRequest(url: streamURL)
                      r.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
                      if !referer.isEmpty {
                          r.setValue(referer, forHTTPHeaderField: "Referer")
                      }
                      return r }()),
           let playlist = String(data: data, encoding: .utf8) {
            var best: (w: Int, h: Int, bw: Int, codecs: String)?
            for line in playlist.components(separatedBy: .newlines)
            where line.hasPrefix("#EXT-X-STREAM-INF") {
                let bw = Self.intAttribute("BANDWIDTH", in: line)
                let res = Self.stringAttribute("RESOLUTION", in: line)
                let parts = res.split(separator: "x").compactMap { Int($0) }
                let codecs = Self.stringAttribute("CODECS", in: line)
                if parts.count == 2, bw >= (best?.bw ?? 0) {
                    best = (parts[0], parts[1], bw, codecs)
                }
            }
            if let best {
                if size.width <= 0 {
                    size = CGSize(width: best.w, height: best.h)
                }
                totalBitrate = max(totalBitrate, Double(best.bw))
                if videoCodec.isEmpty, !best.codecs.isEmpty {
                    videoCodec = best.codecs
                }
            }
        }
        resolution = size.width > 0
            ? "\(Int(size.width)) × \(Int(size.height))" : nil
        let codecParts = [videoCodec, audioCodec].filter { !$0.isEmpty }
        codec = codecParts.isEmpty ? nil : codecParts.joined(separator: " / ")
        var duration = CMTimeGetSeconds(item.duration)
        if !duration.isFinite || duration <= 0 {
            duration = CMTimeGetSeconds(item.asset.duration)
        }
        durationText = duration.isFinite && duration > 0
            ? EpisodeListView.mmss(duration) : nil
        bitrate = totalBitrate > 0
            ? String(format: "%.1f Mbps", totalBitrate / 1_000_000) : nil
        if let transferredMB {
            fileSize = String(format: "%.0f MB+", transferredMB)
        } else if totalBitrate > 0, duration.isFinite, duration > 0 {
            fileSize = String(
                format: "≈%.0f MB", totalBitrate * duration / 8 / 1_000_000)
        } else {
            fileSize = nil
        }
        if let group = item.asset.mediaSelectionGroup(
            forMediaCharacteristic: .audible), !group.options.isEmpty {
            audioOptions = group.options
        }
        if let group = item.asset.mediaSelectionGroup(
            forMediaCharacteristic: .legible), !group.options.isEmpty {
            subtitleOptions = group.options
        }
        collectDebug(item: item, assetTracks: assetTracks)
    }

    /// AVPlayerViewController / AVPlayerItem debug metadata:
    /// playback state, buffered/seekable ranges, access log
    /// (bitrates, bytes, segments, stalls), error log, and
    /// per-track format descriptions. All measured values.
    private func collectDebug(item: AVPlayerItem,
                              assetTracks: [AVAssetTrack]) {
        var rows: [(String, String)] = []
        func add(_ label: String, _ value: String) {
            if !value.isEmpty { rows.append((label, value)) }
        }
        let statusText: String
        switch item.status {
        case .readyToPlay: statusText = "readyToPlay"
        case .failed: statusText = "failed"
        default: statusText = "unknown"
        }
        add("項目狀態", statusText)
        if let err = item.error {
            add("項目錯誤", "\(err.localizedDescription)")
        }
        if let player {
            let tcs: String
            switch player.timeControlStatus {
            case .playing: tcs = "playing"
            case .paused: tcs = "paused"
            case .waitingToPlayAtSpecifiedRate:
                tcs = "waiting（\(player.reasonForWaitingToPlay?.rawValue ?? "-")）"
            @unknown default: tcs = "-"
            }
            add("播放狀態", "\(tcs)・rate \(player.rate)")
            if player.currentItem?.preferredPeakBitRate ?? 0 > 0 {
                add("峰值碼率上限", String(
                    format: "%.1f Mbps",
                    (player.currentItem?.preferredPeakBitRate ?? 0) / 1_000_000))
            }
        }
        add("可持續播放", item.isPlaybackLikelyToKeepUp ? "是" : "否")
        add("緩衝", "empty=\(item.isPlaybackBufferEmpty) full=\(item.isPlaybackBufferFull)")
        let now = CMTimeGetSeconds(item.currentTime())
        if now.isFinite {
            add("目前位置", EpisodeListView.mmss(now))
        }
        func ranges(_ list: [NSValue]) -> String {
            list.map { v in
                let r = v.timeRangeValue
                let a = CMTimeGetSeconds(r.start)
                let b = a + CMTimeGetSeconds(r.duration)
                return String(format: "%.0f–%.0fs", a, b)
            }.joined(separator: "、")
        }
        add("已緩衝範圍", ranges(item.loadedTimeRanges))
        add("可搜尋範圍", ranges(item.seekableTimeRanges))
        if let host = streamURL?.host {
            add("串流主機", host)
        }
        if let event = item.accessLog()?.events.last {
            if event.observedBitrate > 0 {
                add("實測碼率", String(format: "%.2f Mbps",
                                       event.observedBitrate / 1_000_000))
            }
            if event.indicatedBitrate > 0 {
                add("指示碼率", String(format: "%.2f Mbps",
                                       event.indicatedBitrate / 1_000_000))
            }
            if event.switchBitrate > 0 {
                add("切換碼率", String(format: "%.2f Mbps",
                                       event.switchBitrate / 1_000_000))
            }
            if event.numberOfBytesTransferred > 0 {
                add("已傳輸", String(
                    format: "%.1f MB",
                    Double(event.numberOfBytesTransferred) / 1_000_000))
            }
            if event.numberOfSegmentsDownloaded > 0 {
                add("已下載片段", "\(event.numberOfSegmentsDownloaded)")
            }
            add("卡頓次數", "\(event.numberOfStalls)")
            if event.startupTime > 0 {
                add("啟動時間", String(format: "%.2fs", event.startupTime))
            }
            if event.durationWatched > 0 {
                add("已觀看", String(format: "%.0fs", event.durationWatched))
            }
        }
        let metaCount = item.asset.commonMetadata.count
            + item.asset.metadata.count
        add("資產元資料", "\(metaCount) 項")
        debugRows = rows

        var tracks: [String] = []
        for t in assetTracks {
            var parts = ["\(t.mediaType.rawValue) #\(t.trackID)"]
            if t.mediaType == .video {
                let n = t.naturalSize.applying(t.preferredTransform)
                parts.append("\(Int(abs(n.width)))×\(Int(abs(n.height)))")
                if t.nominalFrameRate > 0 {
                    parts.append(String(format: "%.2f fps",
                                        t.nominalFrameRate))
                }
            }
            if t.estimatedDataRate > 0 {
                parts.append(String(format: "%.2f Mbps",
                                    Double(t.estimatedDataRate) / 1_000_000))
            }
            for fd in t.formatDescriptions {
                let desc = fd as! CMFormatDescription
                var codec = Self.codecName(
                    CMFormatDescriptionGetMediaSubType(desc))
                if t.mediaType == .video {
                    let d = CMVideoFormatDescriptionGetDimensions(desc)
                    if d.width > 0 { codec += " \(d.width)×\(d.height)" }
                } else if t.mediaType == .audio,
                          let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                    codec += " \(Int(asbd.mSampleRate))Hz \(asbd.mChannelsPerFrame)ch"
                }
                if !codec.isEmpty { parts.append(codec) }
            }
            if !t.isEnabled { parts.append("（未啟用）") }
            tracks.append(parts.joined(separator: "・"))
        }
        if !audioOptions.isEmpty {
            tracks.append("音軌選項 \(audioOptions.count) 條："
                + audioOptions.map(\.displayName).joined(separator: "、"))
        }
        if !subtitleOptions.isEmpty {
            tracks.append("字幕軌選項 \(subtitleOptions.count) 條："
                + subtitleOptions.map(\.displayName).joined(separator: "、"))
        }
        trackRows = tracks

        errorRows = (item.errorLog()?.events ?? []).suffix(5).map { e in
            var line = ""
            if let date = e.date { line += "\(date) " }
            line += "[\(e.errorDomain) \(e.errorStatusCode)]"
            if let comment = e.errorComment, !comment.isEmpty {
                line += " \(comment)"
            }
            return line
        }
    }

    private static func codecName(_ subtype: UInt32) -> String {
        let bytes = [UInt8((subtype >> 24) & 0xFF), UInt8((subtype >> 16) & 0xFF),
                     UInt8((subtype >> 8) & 0xFF), UInt8(subtype & 0xFF)]
        let code = String(bytes: bytes, encoding: .ascii) ?? ""
        switch code {
        case "avc1", "h264": return "H.264"
        case "hvc1", "hev1": return "H.265/HEVC"
        case "mp4a": return "AAC"
        default: return code
        }
    }
    private static func intAttribute(_ name: String, in line: String) -> Int {
        Int(stringAttribute(name, in: line)) ?? 0
    }
    private static func stringAttribute(_ name: String, in line: String) -> String {
        guard let range = line.range(of: name + "=") else { return "" }
        let rest = line[range.upperBound...]
        if rest.hasPrefix("\"") {
            return String(rest.dropFirst().prefix { $0 != "\"" })
        }
        return String(rest.prefix { $0 != "," })
    }
    private func select(_ option: AVMediaSelectionOption?, audible: Bool) {
        guard let item = player?.currentItem,
              let group = item.asset.mediaSelectionGroup(
                forMediaCharacteristic: audible ? .audible : .legible) else { return }
        item.select(option, in: group)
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
    let currentDownloadActive: Bool
    let videoGravity: String
    let sheetContent: (PlayerView.PlayerSheet) -> AnyView
    let onRateChange: (Double) -> Void
    let onDanmakuToggle: (Bool) -> Void
    let onReload: () -> Void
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
        var danmakuEnabled = true
        var onDanmakuToggle: (Bool) -> Void = { _ in }
        var onReload: () -> Void = {}
        var onPlaybackFailed: () -> Void = {}
        var itemObservers: [NSKeyValueObservation] = []
        var notificationObservers: [NSObjectProtocol] = []
        weak var observedItem: AVPlayerItem?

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
                            self?.onPlaybackFailed()
                        }
                    }
                }
            ]
            notificationObservers = [
                NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemFailedToPlayToEndTime,
                    object: item, queue: .main) { [weak self] _ in
                    self?.onPlaybackFailed()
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
            guard let vc = viewController, !presentingSheet,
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

        func applyPlaybackSettings() {
            guard let player, let vc = viewController else { return }
            player.defaultRate = Float(playbackRate)
            if player.rate > 0 { player.rate = Float(playbackRate) }
            switch videoGravity {
            case "fill": vc.videoGravity = .resizeAspectFill
            case "stretch": vc.videoGravity = .resize
            default: vc.videoGravity = .resizeAspect
            }
            subtitleLabel?.font = .boldSystemFont(
                ofSize: CGFloat(subtitleFontSize))
            if !subtitleEnabled { subtitleLabel?.text = nil }
            secondaryLabel?.font = .boldSystemFont(
                ofSize: CGFloat(secondaryFontSize))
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
                var cue: SubtitleCue?
                if lo > 0 {
                    // Walk back a few for overlapping cues.
                    for i in stride(from: lo - 1,
                                    through: max(0, lo - 4), by: -1)
                    where effective <= cues[i].end {
                        cue = cues[i]
                        break
                    }
                }
                if label.text != cue?.text { label.text = cue?.text }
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
            return action
        }

        func rebuildTransportItems() {
            guard let vc = viewController else { return }
            var items: [UIMenuElement] = []
            // Skip opening/ending: only present inside the
            // AniSkip interval, in the same transport-bar row.
            if let skip = currentSkip {
                items.append(transportAction(
                    title: L.t(skip.isOpening ? "skipOpening" : "skipEnding"),
                    systemImage: "forward.end.fill") { [weak self] in
                    guard let self, let player = self.player else { return }
                    let target = self.adjustedEnd(skip)
                    player.seek(to: CMTime(seconds: target + 0.5,
                                           preferredTimescale: 600),
                                toleranceBefore: .zero, toleranceAfter: .zero)
                    self.currentSkip = nil
                    self.rebuildTransportItems()
                })
            }
            // Top level kept to four distinct icons (the old
            // row had three near-identical speech bubbles and
            // two list icons): episodes, danmaku on/off,
            // subtitles, and a More menu holding the rest
            // (reload included) with full text labels. Same
            // UIKit row.
            if !episodes.isEmpty {
                items.append(transportAction(
                    title: L.t("episodeList"),
                    systemImage: "list.number") { [weak self] in
                    self?.presentSheet(.episodes)
                })
            }
            items.append(transportAction(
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
                self.rebuildTransportItems()
            })
            items.append(transportAction(
                title: L.t("externalSubtitle"),
                systemImage: "captions.bubble") { [weak self] in
                self?.presentSheet(.subtitle)
            })
            let rates: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]
            let speedMenu = UIMenu(
                title: "\(L.t("playbackSpeed")) \(rateLabel(playbackRate))",
                image: UIImage(systemName: "gauge.with.dots.needle.50percent"),
                children: rates.map { rate in
                    UIAction(title: rateLabel(rate),
                             state: rate == playbackRate ? .on : .off) { [weak self] _ in
                        guard let self else { return }
                        self.playbackRate = rate
                        self.onRateChange(rate)
                        self.applyPlaybackSettings()
                        self.rebuildTransportItems()
                    }
                })
            let gravities: [(String, String)] = [
                ("aspect", L.t("aspectOriginal")),
                ("fill", L.t("aspectFill")),
                ("stretch", L.t("aspectStretch")),
            ]
            let aspectMenu = UIMenu(
                title: "\(L.t("aspectRatio")) \(gravities.first { $0.0 == videoGravity }?.1 ?? "")",
                image: UIImage(systemName: "aspectratio"),
                children: gravities.map { value, label in
                    UIAction(title: label,
                             state: value == videoGravity ? .on : .off) { [weak self] _ in
                        guard let self else { return }
                        self.videoGravity = value
                        self.onGravityChange(value)
                        self.applyPlaybackSettings()
                        self.rebuildTransportItems()
                    }
                })
            // Download this episode + download tasks merged
            // into one Download submenu. While this episode
            // from this source is downloading, the first item
            // turns red and reads "cancel download of this
            // episode" (the handler then asks to confirm).
            let downloadMenu = UIMenu(
                title: L.t("download"),
                image: UIImage(systemName: "arrow.down.to.line"),
                children: [
                    transportAction(
                        title: L.t(currentDownloadActive
                            ? "cancelDownloadCurrent"
                            : "downloadCurrent"),
                        systemImage: currentDownloadActive
                            ? "xmark.circle" : "arrow.down.to.line",
                        destructive: currentDownloadActive) {
                        [weak self] in
                        self?.onDownloadCurrent()
                    },
                    transportAction(
                        title: L.t("downloadTasks"),
                        systemImage: "tray.full") { [weak self] in
                        self?.presentSheet(.downloads)
                    },
                ])
            let more = UIMenu(
                title: L.t("more"),
                image: UIImage(systemName: "ellipsis.circle"),
                children: [
                    transportAction(
                        title: L.t("reloadStream"),
                        systemImage: "arrow.clockwise.circle") {
                        [weak self] in
                        self?.onReload()
                    },
                    transportAction(
                        title: L.t("mediaInfo"),
                        systemImage: "info.circle") { [weak self] in
                        self?.presentSheet(.info)
                    },
                    transportAction(
                        title: L.t("danmakuSettings"),
                        systemImage: "slider.horizontal.3") { [weak self] in
                        self?.presentSheet(.danmaku)
                    },
                    speedMenu,
                    aspectMenu,
                    downloadMenu,
                ])
            items.append(more)
            builtDownloadActive = currentDownloadActive
            vc.transportBarCustomMenuItems = items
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
            guard let player else { return }
            let seconds = CMTimeGetSeconds(time)
            guard seconds.isFinite else { return }
            // Progress saving every 5 seconds (10 x 0.5s ticks).
            tickCount += 1
            if tickCount % 10 == 0 {
                let duration = CMTimeGetSeconds(
                    player.currentItem?.duration ?? .zero)
                onProgress(seconds, duration.isFinite ? duration : 0)
            }
            // Skip button appears/disappears with the interval.
            let active = skipIntervals.map(adjusted).first {
                seconds >= $0.start && seconds < $0.end - 1
            }
            if active != currentSkip {
                currentSkip = active
                rebuildTransportItems()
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
        coordinator.videoGravity = videoGravity
        coordinator.sheetContent = sheetContent
        coordinator.episodes = request.episodes
        coordinator.onRateChange = onRateChange
        coordinator.onDanmakuToggle = onDanmakuToggle
        coordinator.onReload = onReload
        coordinator.onPlaybackFailed = onPlaybackFailed
        coordinator.danmakuEnabled = settings.enabled
        coordinator.onGravityChange = onGravityChange
        coordinator.onDownloadCurrent = onDownloadCurrent
        coordinator.currentDownloadActive = currentDownloadActive
        coordinator.onProgress = onProgress

        let vc = SuzuhanaPlayerViewController()
        vc.onMenuExit = onMenuExit
        vc.onControlsVisibility = onControlsVisibility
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
        if request.resumeTime > 5 {
            let target = CMTime(seconds: request.resumeTime,
                                preferredTimescale: 600)
            Task { @MainActor in
                if await StreamAsset.waitReady(item, timeout: 25) {
                    await item.seek(to: target, toleranceBefore: .zero,
                                    toleranceAfter: .zero)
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
        coordinator.onPlaybackFailed = onPlaybackFailed
        coordinator.onGravityChange = onGravityChange
        coordinator.onDownloadCurrent = onDownloadCurrent
        coordinator.currentDownloadActive = currentDownloadActive
        coordinator.onProgress = onProgress
        if coordinator.danmakuEnabled != settings.enabled {
            coordinator.danmakuEnabled = settings.enabled
            coordinator.rebuildTransportItems()
        }
        if coordinator.playbackRate != playbackRate
            || coordinator.videoGravity != videoGravity {
            coordinator.playbackRate = playbackRate
            coordinator.videoGravity = videoGravity
            coordinator.rebuildTransportItems()
        }
        // Download started/finished/cancelled: the Download
        // submenu label (download vs red cancel) must follow
        // without waiting for another rebuild trigger, but
        // rebuilding on every SwiftUI update would disturb
        // an open menu, so only rebuild on an actual flip.
        if coordinator.builtDownloadActive != currentDownloadActive {
            coordinator.rebuildTransportItems()
        }
        coordinator.observeCurrentItem()
        coordinator.applyPlaybackSettings()
        if let vc = vc as? SuzuhanaPlayerViewController {
            vc.onMenuExit = onMenuExit
            vc.onControlsVisibility = onControlsVisibility
        }
    }

    static func dismantleUIViewController(_ vc: AVPlayerViewController,
                                          coordinator: Coordinator) {
        if let observer = coordinator.timeObserver {
            coordinator.player?.removeTimeObserver(observer)
        }
        coordinator.itemObservers.forEach { $0.invalidate() }
        coordinator.notificationObservers.forEach {
            NotificationCenter.default.removeObserver($0)
        }
        coordinator.aiExtractor?.detach()
        coordinator.player?.pause()
    }
}


/// AVPlayerViewController with correct Menu (back) behaviour:
/// while the transport bar is floating, Menu only hides it;
/// Menu again (controls hidden) exits playback. Visibility is
/// reported so title / resume / download overlays follow the
/// same floating UI. There is no public API for transport-bar
/// visibility, so it is tracked from remote presses plus an
/// auto-hide timer matching the system behaviour.
final class SuzuhanaPlayerViewController: AVPlayerViewController {
    var onMenuExit: (() -> Void)?
    var onControlsVisibility: ((Bool) -> Void)?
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

    private func noteInteraction() {
        controlsVisible = true
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) {
            [weak self] _ in
            guard let self else { return }
            if self.player?.rate == 0 {
                // Paused: system keeps controls up; check again later.
                self.noteInteraction()
            } else {
                self.controlsVisible = false
            }
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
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

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        noteInteraction()
        super.touchesBegan(touches, with: event)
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
