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
                if inPlayer {
                  Section {
                    // Search / re-match first, then display settings.
                    Text("\(L.t("danmakuLoaded")): \(danmakuCount) \(L.t("countUnit"))")
                        .font(.headline)
                    Text(L.t("rematchDanmaku")).font(.headline)
                    TextField(L.t("danmakuSearchHint"), text: $rematchKeyword)
                    Button(L.t("search")) {
                        Task { await searchRematch() }
                    }
                    .disabled(busy || rematchKeyword.trimmingCharacters(in: .whitespaces).isEmpty)
                    if busy { ProgressView() }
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
        .navigationTitle(L.t("danmakuSettings"))
        .onAppear {
            // Inherit current show title + episode; prefill and
            // search automatically so nothing needs retyping.
            if inPlayer && rematchKeyword.isEmpty && !initialKeyword.isEmpty {
                rematchKeyword = initialKeyword
                Task { await searchRematch() }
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

final class DanmakuOverlayView: UIView {
    weak var player: AVPlayer?
    var settings = DanmakuSettings() { didSet { refilter() } }
    var items: [DanmakuItem] = [] { didSet { refilter() } }
    private var visible: [DanmakuItem] = []
    private var lanes: [UUID: Int] = [:]
    private var link: CADisplayLink?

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

    @objc private func tick() { setNeedsDisplay() }

    private func refilter() {
        let blocked = settings.blockedKeywords
        // Convert once here (on load / settings change), never per
        // frame in draw(). Originals stay in `items`, so switching
        // conversion in the player re-converts from the source text.
        let conversion = settings.textConversion ?? .none
        visible = items.compactMap { item in
            switch item.type {
            case 4: if !settings.showBottom { return nil }
            case 5: if !settings.showTop { return nil }
            default: if !settings.showScroll { return nil }
            }
            var converted = item
            converted.text = conversion.convert(item.text)
            // Blocked keywords match either script.
            if blocked.contains(where: {
                item.text.contains($0) || converted.text.contains($0)
            }) { return nil }
            return converted
        }
        assignLanes()
    }

    /// Greedy lane assignment so scrolling comments in one lane
    /// never overlap: a lane frees once the previous comment's
    /// tail has fully entered the screen.
    private func assignLanes() {
        lanes = [:]
        let width = max(bounds.width, 1920)
        let font = font()
        let duration = 9.0 / max(settings.speed, 0.1)
        var laneFreeAt: [Double] = []
        for item in visible where item.type != 4 && item.type != 5 {
            let textWidth = (item.text as NSString)
                .size(withAttributes: [.font: font]).width
            let enterTime = duration * Double(textWidth) / Double(width + textWidth)
            var lane = laneFreeAt.firstIndex { $0 <= item.time } ?? laneFreeAt.count
            if lane >= 24 { lane = laneFreeAt.indices.min(by: { laneFreeAt[$0] < laneFreeAt[$1] }) ?? 0 }
            if lane == laneFreeAt.count { laneFreeAt.append(0) }
            laneFreeAt[lane] = item.time + enterTime + 0.3
            lanes[item.id] = lane
        }
    }

    private func font() -> UIFont {
        settings.bold
            ? .boldSystemFont(ofSize: CGFloat(settings.fontSize))
            : .systemFont(ofSize: CGFloat(settings.fontSize))
    }

    override func draw(_ rect: CGRect) {
        guard settings.enabled, let player else { return }
        let now = CMTimeGetSeconds(player.currentTime())
        guard now.isFinite, now >= 0 else { return }
        let font = font()
        let lineHeight = CGFloat(settings.fontSize) * 1.35
        let areaHeight = bounds.height * CGFloat(settings.area)
        let maxLanes = max(1, Int(areaHeight / lineHeight))
        let duration = 9.0 / max(settings.speed, 0.1)
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.9)
        shadow.shadowOffset = CGSize(width: 1, height: 1)
        shadow.shadowBlurRadius = 2

        var drawn = 0
        for item in visible {
            let age = now - item.time
            let isFixed = item.type == 4 || item.type == 5
            let life = isFixed ? 4.0 : duration
            if age < 0 { break }              // sorted by time
            if age > life { continue }
            if drawn >= 60 { break }
            let rgb = item.color
            let color = (rgb == 0 ? UIColor.white : UIColor(
                red: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: 1))
                .withAlphaComponent(CGFloat(settings.opacity))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: color, .shadow: shadow,
            ]
            let text = item.text as NSString
            let size = text.size(withAttributes: attrs)
            let lane = (lanes[item.id] ?? 0) % maxLanes
            let x: CGFloat
            let y: CGFloat
            if item.type == 5 {
                x = (bounds.width - size.width) / 2
                y = 40 + CGFloat(lane) * lineHeight
            } else if item.type == 4 {
                x = (bounds.width - size.width) / 2
                y = bounds.height - 60 - CGFloat(lane + 1) * lineHeight
            } else {
                let progress = CGFloat(age / duration)
                x = bounds.width - progress * (bounds.width + size.width)
                y = 40 + CGFloat(lane) * lineHeight
            }
            text.draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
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
    @State private var danmaku: [DanmakuItem] = []
    /// Mirrors the system transport-bar visibility: title, resume
    /// position and download progress appear/disappear with it.
    @State private var controlsVisible = true
    @State private var sheet: PlayerSheet?
    @State private var playerRef: AVPlayer?
    @State private var skipIntervals: [SkipInterval] = []
    @State private var subtitleCues: [SubtitleCue] = []
    @State private var subtitleName = ""
    @State private var secondaryCues: [SubtitleCue] = []
    @State private var secondaryName = ""
    @State private var aiStatus = ""

    /// Conversion is applied from the original cues, so changing
    /// the setting re-converts both tracks immediately.
    private func converted(_ cues: [SubtitleCue]) -> [SubtitleCue] {
        let conversion = store.resolvedSubtitleConversion
        guard conversion != .none else { return cues }
        return cues.map {
            SubtitleCue(start: $0.start, end: $0.end,
                        text: conversion.convert($0.text))
        }
    }

    enum PlayerSheet: Int, Identifiable {
        case info, danmaku, downloads, subtitle
        var id: Int { rawValue }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            PlayerControllerView(
                request: request,
                danmaku: danmaku,
                settings: store.resolvedDanmakuSettings,
                skipIntervals: store.skipEnabled ? skipIntervals : [],
                subtitleCues: converted(subtitleCues),
                subtitleEnabled: store.subtitleEnabled,
                subtitleFontSize: store.subtitleFontSize,
                subtitleOffset: store.subtitleOffset,
                secondaryCues: converted(secondaryCues),
                secondaryEnabled: store.secondarySubtitleEnabled,
                secondaryFontSize: store.secondarySubtitleFontSize,
                secondaryOffset: store.secondarySubtitleOffset,
                aiEnabled: store.aiSubtitleEnabled,
                onAIStatus: { aiStatus = $0 },
                playbackRate: store.playbackRate,
                videoGravity: store.videoGravity,
                onInfo: { sheet = .info },
                onDanmakuSettings: { sheet = .danmaku },
                onSubtitle: { sheet = .subtitle },
                onRateChange: { store.playbackRate = $0 },
                onGravityChange: { store.videoGravity = $0 },
                onDownloadCurrent: {
                    uploads.enqueue(stream: request.stream,
                                    title: "\(request.showTitle) \(request.episodeName)",
                                    referer: request.referer,
                                    sourceName: request.rule,
                                    showTitle: request.showTitle,
                                    episodeName: request.episodeName,
                                    episodeNumber: request.episode,
                                    roadName: request.road,
                                    romajiTitle: request.romajiTitle)
                },
                onUpload: { sheet = .downloads },
                onMenuExit: {
                    // Controls already hidden: this Menu press exits
                    // playback only (back to the episode list), so no
                    // download warning here. The warning belongs to
                    // leaving the app from a tab root (RootExitWarning).
                    dismiss()
                },
                onControlsVisibility: { controlsVisible = $0 },
                onPlayerReady: { playerRef = $0 },
                onProgress: { seconds, duration in
                    store.saveProgress(bgmId: request.bgmId,
                                       episodeName: request.episodeName,
                                       seconds: seconds, duration: duration)
                })
            .ignoresSafeArea()

            if controlsVisible {
            VStack(alignment: .leading, spacing: 10) {
                    Text(L.t("nowPlaying"))
                        .font(.subheadline).foregroundColor(.white.opacity(0.8))
                        .shadow(color: .black, radius: 2)
                    Text(request.showTitle.isEmpty ? request.title : request.showTitle)
                        .font(.title2.bold()).foregroundColor(.white)
                        .shadow(color: .black, radius: 2)
                    Text(request.episodeTitle.isEmpty
                         || request.episodeTitle == request.showTitle
                         ? request.episodeName
                         : "\(request.episodeName) · \(request.episodeTitle)")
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
                if request.resumeTime > 5 {
                    Text("\(L.t("resumeAt")) \(EpisodeListView.mmss(request.resumeTime))")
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
            }
        }
        .sheet(item: $sheet) { which in
            switch which {
            case .info:
                MediaInfoView(title: request.title, player: playerRef)
            case .danmaku:
                DanmakuSettingsView(inPlayer: true, danmakuCount: danmaku.count,
                                    initialKeyword: request.showTitle,
                                    initialEpisode: request.episode,
                                    animeId: request.bgmId) { items in
                    danmaku = items
                }
                .environmentObject(store)
            case .downloads:
                DownloadTasksView(inSheet: true).environmentObject(uploads)
            case .subtitle:
                PlayerSubtitleView(
                    showTitle: request.showTitle,
                    japaneseTitle: request.japaneseTitle,
                    episode: request.episode,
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
                }
                .environmentObject(store)
            }
        }
        .task {
            if store.danmakuOn {
                danmaku = await Danmaku.fetch(title: request.showTitle,
                                              episode: request.episode)
            }
            if store.skipEnabled {
                skipIntervals = await AniSkip.fetch(
                    bgmId: request.bgmId,
                    japaneseTitle: request.japaneseTitle,
                    showTitle: request.showTitle,
                    episode: request.episode)
            }
        }
    }
}

struct MediaInfoView: View {
    let title: String
    let player: AVPlayer?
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
        .onAppear { refresh() }
    }

    private func refresh() {
        guard let item = player?.currentItem else { infoText = L.t("unknown"); return }
        let size = item.presentationSize
        var lines = [title]
        lines.append("\(L.t("resolution")): \(size.width > 0 ? "\(Int(size.width))×\(Int(size.height))" : L.t("unknown"))")
        if let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .audible) {
            audioOptions = group.options
            lines.append("\(L.t("audioTrack")): \(group.options.map(\.displayName).joined(separator: ", "))")
        } else {
            lines.append("\(L.t("audioTrack")): \(L.t("unknown"))")
        }
        if let group = item.asset.mediaSelectionGroup(forMediaCharacteristic: .legible) {
            subtitleOptions = group.options
            lines.append("\(L.t("subtitleTrack")): \(group.options.isEmpty ? L.t("none") : group.options.map(\.displayName).joined(separator: ", "))")
        } else {
            lines.append("\(L.t("subtitleTrack")): \(L.t("none"))")
        }
        infoText = lines.joined(separator: "\n")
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
    let onInfo: () -> Void
    let onDanmakuSettings: () -> Void
    let onSubtitle: () -> Void
    let onRateChange: (Double) -> Void
    let onGravityChange: (String) -> Void
    let onDownloadCurrent: () -> Void
    let onUpload: () -> Void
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
        var subtitleCues: [SubtitleCue] = []
        var subtitleEnabled = true
        var subtitleFontSize: Double = 40
        var subtitleOffset: Double = 0
        var secondaryCues: [SubtitleCue] = []
        var secondaryEnabled = true
        var secondaryFontSize: Double = 32
        var secondaryOffset: Double = 0
        var onAIStatus: (String) -> Void = { _ in }
        var playbackRate: Double = 1.0
        var videoGravity = "aspect"
        var currentSkip: SkipInterval?
        private var tickCount = 0

        var onInfo: () -> Void = {}
        var onDanmakuSettings: () -> Void = {}
        var onSubtitle: () -> Void = {}
        var onRateChange: (Double) -> Void = { _ in }
        var onGravityChange: (String) -> Void = { _ in }
        var onDownloadCurrent: () -> Void = {}
        var onUpload: () -> Void = {}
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
                // Positive offset delays subtitles.
                let effective = seconds - offset
                let cue = cues.last {
                    effective >= $0.start && effective <= $0.end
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
            items.append(UIAction(title: L.t("mediaInfo"),
                                  image: UIImage(systemName: "info.circle")) { [weak self] _ in
                self?.onInfo()
            })
            items.append(UIAction(title: L.t("danmakuSettings"),
                                  image: UIImage(systemName: "text.bubble")) { [weak self] _ in
                self?.onDanmakuSettings()
            })
            items.append(UIAction(title: L.t("externalSubtitle"),
                                  image: UIImage(systemName: "captions.bubble")) { [weak self] _ in
                self?.onSubtitle()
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
                self?.onUpload()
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
        let titleMeta = AVMutableMetadataItem()
        titleMeta.identifier = .commonIdentifierTitle
        titleMeta.value = (request.showTitle.isEmpty
            ? request.title : request.showTitle) as NSString
        let subtitleMeta = AVMutableMetadataItem()
        subtitleMeta.identifier = .iTunesMetadataTrackSubTitle
        subtitleMeta.value = request.episodeName as NSString
        item.externalMetadata = [titleMeta, subtitleMeta]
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
        coordinator.onInfo = onInfo
        coordinator.onDanmakuSettings = onDanmakuSettings
        coordinator.onSubtitle = onSubtitle
        coordinator.onRateChange = onRateChange
        coordinator.onGravityChange = onGravityChange
        coordinator.onDownloadCurrent = onDownloadCurrent
        coordinator.onUpload = onUpload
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
        coordinator.onInfo = onInfo
        coordinator.onDanmakuSettings = onDanmakuSettings
        coordinator.onSubtitle = onSubtitle
        coordinator.onRateChange = onRateChange
        coordinator.onGravityChange = onGravityChange
        coordinator.onDownloadCurrent = onDownloadCurrent
        coordinator.onUpload = onUpload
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
