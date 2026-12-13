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

    enum PlayerSheet: Int, Identifiable {
        case info, danmaku, downloads
        var id: Int { rawValue }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            PlayerControllerView(
                request: request,
                danmaku: danmaku,
                settings: store.resolvedDanmakuSettings,
                onInfo: { sheet = .info },
                onDanmakuSettings: { sheet = .danmaku },
                onDownloadCurrent: {
                    uploads.enqueue(stream: request.stream,
                                    title: "\(request.showTitle) \(request.episodeName)",
                                    referer: request.referer)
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
            }
        }
        .task {
            if store.danmakuOn {
                danmaku = await Danmaku.fetch(title: request.showTitle,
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
    let onInfo: () -> Void
    let onDanmakuSettings: () -> Void
    let onDownloadCurrent: () -> Void
    let onUpload: () -> Void
    let onMenuExit: () -> Void
    let onControlsVisibility: (Bool) -> Void
    let onPlayerReady: (AVPlayer) -> Void
    let onProgress: (Double, Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var player: AVPlayer?
        var overlay: DanmakuOverlayView?
        var timeObserver: Any?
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
        context.coordinator.player = player
        let vc = SuzuhanaPlayerViewController()
        vc.onMenuExit = onMenuExit
        vc.onControlsVisibility = onControlsVisibility
        vc.player = player
        vc.showsPlaybackControls = true

        // Custom buttons in the system transport bar, same row and
        // style as the CC / audio-track buttons.
        let info = UIAction(title: L.t("mediaInfo"),
                            image: UIImage(systemName: "info.circle")) { _ in onInfo() }
        let danmakuAction = UIAction(title: L.t("danmakuSettings"),
                                     image: UIImage(systemName: "text.bubble")) { _ in
            onDanmakuSettings()
        }
        // Select downloads the current episode immediately.
        // The system transport bar cannot report a long press on
        // a custom item, so task management is its own item in
        // the same row.
        let downloadCurrent = UIAction(title: L.t("downloadCurrent"),
                              image: UIImage(systemName: "arrow.down.circle")) { _ in
            onDownloadCurrent()
        }
        let upload = UIAction(title: L.t("downloadTasks"),
                              image: UIImage(systemName: "list.bullet.rectangle")) { _ in
            onUpload()
        }
        vc.transportBarCustomMenuItems = [info, danmakuAction, downloadCurrent, upload]

        let overlay = DanmakuOverlayView()
        overlay.player = player
        overlay.settings = settings
        overlay.items = danmaku
        if let host = vc.contentOverlayView {
            overlay.frame = host.bounds
            overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(overlay)
        }
        context.coordinator.overlay = overlay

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
        // Save progress every 5 seconds.
        let progress = onProgress
        context.coordinator.timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 5, preferredTimescale: 600),
            queue: .main) { time in
            let seconds = CMTimeGetSeconds(time)
            let duration = CMTimeGetSeconds(player.currentItem?.duration ?? .zero)
            if seconds.isFinite {
                progress(seconds, duration.isFinite ? duration : 0)
            }
        }
        onPlayerReady(player)
        player.play()
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        context.coordinator.overlay?.settings = settings
        context.coordinator.overlay?.items = danmaku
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
