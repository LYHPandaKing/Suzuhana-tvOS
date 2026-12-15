import SwiftUI
import AVKit
import UIKit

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
                  Section {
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
                        Button(L.t("clearSavedSearchName"), role: .destructive) {
                            store.setPlayerSearchName(nil, bgmId: animeId,
                                                      kind: "danmaku")
                        }
                    }
                    if !aliasTitles.isEmpty {
                        Text(L.t("aliasTitles")).foregroundColor(.secondary)
                        ForEach(aliasTitles, id: \.self) { title in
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

                Section {
                    Toggle(L.t("danmakuEnabled"), isOn: binding(\.enabled))
                    Toggle(L.t("danmakuMergeDuplicates"), isOn: Binding(
                        get: { store.danmakuSettings.mergeDuplicatesOn },
                        set: { store.danmakuSettings.mergeDuplicates = $0 }))
                    Text(L.t("danmakuMergeHint"))
                        .font(.subheadline).foregroundColor(.secondary)
                    Toggle(L.t("danmakuBold"), isOn: binding(\.bold))
                    Toggle(L.t("danmakuScroll"), isOn: binding(\.showScroll))
                    Toggle(L.t("danmakuTop"), isOn: binding(\.showTop))
                    Toggle(L.t("danmakuBottom"), isOn: binding(\.showBottom))
                }
                Section {
                // One focusable control per List row (multiple
                // Buttons in one row merge into a single focus;
                // Stepper is unavailable on tvOS).
                Picker(L.t("danmakuArea"), selection: binding(\.area)) {
                    Text(L.t("fullScreen")).tag(1.0)
                    Text("3/4").tag(0.75)
                    Text(L.t("halfScreen")).tag(0.5)
                    Text("1/4").tag(0.25)
                    Text("1/8").tag(0.125)
                    Text("1/16").tag(0.0625)
                }
                .pickerStyle(.segmented)
                Picker(L.t("danmakuSpeed"), selection: binding(\.speed)) {
                    Text(L.t("slow")).tag(0.7)
                    Text(L.t("normal")).tag(1.0)
                    Text(L.t("fast")).tag(1.4)
                }
                .pickerStyle(.segmented)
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
                LabeledContent(L.t("danmakuSize")) {
                    Text("\(Int(store.danmakuSettings.fontSize))")
                }
                Button("\(L.t("danmakuSize")) \(L.t("decrease"))") {
                    store.danmakuSettings.fontSize =
                        max(20, store.danmakuSettings.fontSize - 2)
                }
                .disabled(store.danmakuSettings.fontSize <= 20)
                Button("\(L.t("danmakuSize")) \(L.t("increase"))") {
                    store.danmakuSettings.fontSize =
                        min(56, store.danmakuSettings.fontSize + 2)
                }
                .disabled(store.danmakuSettings.fontSize >= 56)
                LabeledContent(L.t("danmakuOpacity")) {
                    Text("\(Int(store.danmakuSettings.opacity * 100))%")
                }
                Button("\(L.t("danmakuOpacity")) \(L.t("decrease"))") {
                    store.danmakuSettings.opacity =
                        max(0.1, store.danmakuSettings.opacity - 0.1)
                }
                .disabled(store.danmakuSettings.opacity <= 0.1)
                Button("\(L.t("danmakuOpacity")) \(L.t("increase"))") {
                    store.danmakuSettings.opacity =
                        min(1.0, store.danmakuSettings.opacity + 0.1)
                }
                .disabled(store.danmakuSettings.opacity >= 1.0)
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

    private var req: PlayRequest { current ?? request }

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
                videoGravity: store.videoGravity,
                sheetContent: { which in AnyView(sheetView(which)) },
                onRateChange: { store.playbackRate = $0 },
                onGravityChange: { store.videoGravity = $0 },
                onDownloadCurrent: {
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
                onPlayerReady: { playerRef = $0 },
                onProgress: { seconds, duration in
                    store.saveProgress(bgmId: req.bgmId,
                                       episodeName: req.episodeName,
                                       seconds: seconds, duration: duration)
                })
            .id(req.id)
            .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 10) {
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
            .padding(.leading, 60).padding(.top, 40)
            .allowsHitTesting(false)
            // Fade together with the built-in floating UI.
            .opacity(controlsVisible ? 1 : 0)
            .animation(.easeInOut(duration: 0.35), value: controlsVisible)
        }
        .onChange(of: store.subtitleConversion) { _ in reconvert() }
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
                MediaInfoView(title: req.title, player: playerRef,
                              streamURL: req.url)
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

    /// Jump to another episode of the same source without
    /// leaving the player.
    private func switchEpisode(_ episode: Episode) async {
        guard episode.name != req.episodeName,
              let stream = await Resolver.resolve(
                episode.url, referer: req.sourceReferer),
              let url = URL(string: stream) else { return }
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
                           sourceReferer: req.sourceReferer)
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

struct MediaInfoView: View {
    let title: String
    let player: AVPlayer?
    var streamURL: URL? = nil
    @Environment(\.dismiss) var dismiss
    @State private var infoText = ""
    @State private var audioOptions: [AVMediaSelectionOption] = []
    @State private var subtitleOptions: [AVMediaSelectionOption] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(L.t("mediaInfo")).font(.largeTitle.bold())
                Text(infoText).font(.headline)
                if !audioOptions.isEmpty {
                    Text(L.t("audioTrack")).font(.title3.bold())
                    ForEach(Array(audioOptions.enumerated()), id: \.offset) { _, opt in
                        Button(opt.displayName) { select(opt, audible: true) }
                    }
                }
                if !subtitleOptions.isEmpty {
                    Text(L.t("subtitleTrack")).font(.title3.bold())
                    Button(L.t("subtitleOff")) { select(nil, audible: false) }
                    ForEach(Array(subtitleOptions.enumerated()), id: \.offset) { _, opt in
                        Button(opt.displayName) { select(opt, audible: false) }
                    }
                }
                Button(L.t("close")) { dismiss() }
            }
            .padding(48)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await refresh() }
    }

    /// Real values from the playing item: presentation size /
    /// video track natural size, track estimated data rate,
    /// format-description codec, access-log observed bitrate,
    /// and (for HLS) the master playlist variant list. Only
    /// lines that were actually measured are shown.
    private func refresh() async {
        var lines = [title]
        guard let item = player?.currentItem else {
            infoText = lines.joined(separator: "\n")
            return
        }
        var resolution = item.presentationSize
        var bitrate: Double = 0
        var codec = ""
        for track in item.tracks {
            guard let assetTrack = track.assetTrack else { continue }
            if assetTrack.mediaType == .video {
                let size = assetTrack.naturalSize
                    .applying(assetTrack.preferredTransform)
                if abs(size.width) > 0 {
                    resolution = CGSize(width: abs(size.width),
                                        height: abs(size.height))
                }
                bitrate = max(bitrate, Double(assetTrack.estimatedDataRate))
                for desc in assetTrack.formatDescriptions {
                    let format = desc as! CMFormatDescription
                    codec = Self.codecName(
                        CMFormatDescriptionGetMediaSubType(format))
                }
            } else if assetTrack.mediaType == .audio {
                bitrate = max(bitrate, Double(assetTrack.estimatedDataRate))
            }
        }
        if resolution.width > 0 {
            lines.append("\(L.t("resolution"))：\(Int(resolution.width))×\(Int(resolution.height))")
        }
        // Access log: what the player actually received.
        if let event = item.accessLog()?.events.last {
            if event.observedBitrate > 0 {
                bitrate = max(bitrate, event.observedBitrate)
            }
            if event.numberOfBytesTransferred > 0 {
                let mb = Double(event.numberOfBytesTransferred) / 1_000_000
                lines.append("\(L.t("fileSize"))：\(String(format: "%.0f", mb)) MB+")
            }
        }
        // HLS master playlist variants (resolution / bandwidth /
        // codecs), when the stream is HLS.
        if let streamURL,
           streamURL.absoluteString.lowercased().contains(".m3u8"),
           let (data, _) = try? await URLSession.shared.data(from: streamURL),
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
                if resolution.width <= 0 {
                    lines.append("\(L.t("resolution"))：\(best.w)×\(best.h)")
                }
                bitrate = max(bitrate, Double(best.bw))
                if codec.isEmpty, !best.codecs.isEmpty {
                    codec = best.codecs
                }
            }
        }
        if !codec.isEmpty {
            lines.append("\(L.t("codec"))：\(codec)")
        }
        let duration = CMTimeGetSeconds(item.duration)
        if bitrate > 0 {
            lines.append("\(L.t("bitrate"))：\(String(format: "%.1f", bitrate / 1_000_000)) Mbps")
            if duration.isFinite, duration > 0,
               !lines.contains(where: { $0.hasPrefix(L.t("fileSize")) }) {
                let mb = bitrate * duration / 8 / 1_000_000
                lines.append("\(L.t("fileSize"))：≈\(String(format: "%.0f", mb)) MB")
            }
        }
        if duration.isFinite, duration > 0 {
            lines.append("\(L.t("duration"))：\(EpisodeListView.mmss(duration))")
        }
        if let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .audible),
           !group.options.isEmpty {
            audioOptions = group.options
            lines.append("\(L.t("audioTrack"))：\(group.options.map(\.displayName).joined(separator: ", "))")
        }
        if let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .legible),
           !group.options.isEmpty {
            subtitleOptions = group.options
            lines.append("\(L.t("subtitleTrack"))：\(group.options.map(\.displayName).joined(separator: ", "))")
        }
        infoText = lines.joined(separator: "\n")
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
    let videoGravity: String
    let sheetContent: (PlayerView.PlayerSheet) -> AnyView
    let onRateChange: (Double) -> Void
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

        func rebuildTransportItems() {
            guard let vc = viewController else { return }
            var items: [UIMenuElement] = []
            // Skip opening/ending: only present inside the
            // AniSkip interval, in the same transport-bar row.
            if let skip = currentSkip {
                items.append(UIAction(
                    title: L.t(skip.isOpening ? "skipOpening" : "skipEnding"),
                    image: UIImage(systemName: "forward.end.fill")) { [weak self] _ in
                    guard let self, let player = self.player else { return }
                    let target = self.adjustedEnd(skip)
                    player.seek(to: CMTime(seconds: target + 0.5,
                                           preferredTimescale: 600),
                                toleranceBefore: .zero, toleranceAfter: .zero)
                    self.currentSkip = nil
                    self.rebuildTransportItems()
                })
            }
            if !episodes.isEmpty {
                items.append(UIAction(title: L.t("episodeList"),
                                      image: UIImage(systemName: "list.bullet")) { [weak self] _ in
                    self?.presentSheet(.episodes)
                })
            }
            items.append(UIAction(title: L.t("mediaInfo"),
                                  image: UIImage(systemName: "info.circle")) { [weak self] _ in
                self?.presentSheet(.info)
            })
            items.append(UIAction(title: L.t("danmakuSettings"),
                                  image: UIImage(systemName: "text.bubble")) { [weak self] _ in
                self?.presentSheet(.danmaku)
            })
            items.append(UIAction(title: L.t("externalSubtitle"),
                                  image: UIImage(systemName: "captions.bubble")) { [weak self] _ in
                self?.presentSheet(.subtitle)
            })
            let rates: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]
            items.append(UIMenu(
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
                }))
            let gravities: [(String, String)] = [
                ("aspect", L.t("aspectOriginal")),
                ("fill", L.t("aspectFill")),
                ("stretch", L.t("aspectStretch")),
            ]
            items.append(UIMenu(
                title: L.t("aspectRatio"),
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
                }))
            // Select downloads the current episode immediately.
            // The system transport bar cannot report a long press
            // on a custom item, so task management is its own
            // item in the same row.
            items.append(UIAction(title: L.t("downloadCurrent"),
                                  image: UIImage(systemName: "arrow.down.circle")) { [weak self] _ in
                self?.onDownloadCurrent()
            })
            items.append(UIAction(title: L.t("downloadTasks"),
                                  image: UIImage(systemName: "list.bullet.rectangle")) { [weak self] _ in
                self?.presentSheet(.downloads)
            })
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
        let item = AVPlayerItem(url: request.url)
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
        coordinator.onGravityChange = onGravityChange
        coordinator.onDownloadCurrent = onDownloadCurrent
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

        // Resume where the user left off.
        if request.resumeTime > 5 {
            let target = CMTime(seconds: request.resumeTime, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                let now = CMTimeGetSeconds(player.currentTime())
                if now.isFinite && now < request.resumeTime - 2 {
                    player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
        }
        coordinator.timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main) { [weak coordinator] time in
            coordinator?.tick(time)
        }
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
        coordinator.onGravityChange = onGravityChange
        coordinator.onDownloadCurrent = onDownloadCurrent
        coordinator.onProgress = onProgress
        if coordinator.playbackRate != playbackRate
            || coordinator.videoGravity != videoGravity {
            coordinator.playbackRate = playbackRate
            coordinator.videoGravity = videoGravity
            coordinator.rebuildTransportItems()
        }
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
