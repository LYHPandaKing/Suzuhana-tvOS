import Foundation
import AVFoundation
import MediaToolbox

// MARK: - AI live subtitles (experimental prototype)
//
// Goal: on-device listen -> transcribe Japanese -> translate to
// Chinese for raw episodes. Reality check on tvOS today:
//  - The Speech framework is not in the tvOS SDK (deployment
//    target stays tvOS 16; we must not break compatibility), and
//    SpeechAnalyzer needs tvOS 26, so recognition availability
//    is probed at runtime instead of imported.
//  - AVPlayerItemAudioOutput does not exist on tvOS (verified:
//    build #52 compile error), so audio extraction is attempted
//    with an MTAudioProcessingTap on the item's audio mix.
//  - WhisperKit would need a ~0.6 GB model download; later step.
// This prototype does the first verifiable step: tap the
// playing audio, measure signal level, and report exactly
// which stage is available or blocked. It never crashes
// playback: every failure becomes a status string.

enum AISubtitles {
    static func availabilityReport() -> String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var lines: [String] = []
        lines.append("tvOS \(os.majorVersion).\(os.minorVersion)")
        // SpeechAnalyzer (tvOS 26) is a Swift type; probe by name
        // so older SDKs / systems simply report unavailable.
        let speechAnalyzer = NSClassFromString("SpeechAnalyzer") != nil
            || NSClassFromString("Speech.SpeechAnalyzer") != nil
        lines.append(speechAnalyzer
            ? "SpeechAnalyzer：可用"
            : "SpeechAnalyzer：不可用（需要 tvOS 26）")
        let translation = NSClassFromString("TranslationSession") != nil
            || NSClassFromString("Translation.TranslationSession") != nil
        lines.append(translation
            ? "Translation：可用"
            : "Translation：不可用")
        if !speechAnalyzer {
            lines.append("本機辨識未就緒：待 tvOS 26 或 WhisperKit 模型下載")
        }
        return lines.joined(separator: "\n")
    }
}

/// State shared with the audio render thread.
///
/// Lifetime: the tap owns this context. It is handed to
/// MTAudioProcessingTapCreate with `passRetained`, and the
/// tap's finalize callback releases that retain, so the
/// context lives exactly as long as the tap can call back —
/// even if the extractor (or the player item) goes away
/// first. The previous code passed the extractor itself
/// unretained, so detach / dealloc while the audio mix was
/// still installed was a use-after-free, and the counters
/// were plain vars written on the render thread and read on
/// main (data race). All mutable state here is lock-guarded;
/// the lock is held only for counter updates, never while
/// scanning samples.
final class AITapContext {
    private let lock = NSLock()
    private var buffersSeen = 0
    private var peakLevel: Float = 0
    private var isFloat32 = false

    /// Called from the tap's prepare callback with the stream
    /// format; peak scanning only makes sense for Float32.
    func prepare(asbd desc: AudioStreamBasicDescription) {
        let float32 = desc.mFormatID == kAudioFormatLinearPCM
            && (desc.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && desc.mBitsPerChannel == 32
        lock.lock()
        isFloat32 = float32
        lock.unlock()
    }
    /// Count one process callback; returns whether samples
    /// may be scanned as Float32.
    func beginBuffer() -> Bool {
        lock.lock()
        buffersSeen += 1
        let float32 = isFloat32
        lock.unlock()
        return float32
    }
    func recordPeak(_ peak: Float) {
        guard peak.isFinite else { return }
        lock.lock()
        if peak > peakLevel { peakLevel = peak }
        lock.unlock()
    }
    func snapshot() -> (buffers: Int, peak: Float) {
        lock.lock()
        defer { lock.unlock() }
        return (buffersSeen, peakLevel)
    }
}

/// Taps the playing item's audio mix and reports signal level,
/// proving whether stream audio extraction works for the
/// current source (some protected / HLS streams yield no tap
/// callbacks). Recognition hooks onto these buffers later.
///
/// Main-thread only (attach / detach / timer), except the tap
/// callbacks, which touch only the retained AITapContext.
final class AIAudioExtractor {
    var onStatus: ((String) -> Void)?
    private weak var player: AVPlayer?
    private weak var item: AVPlayerItem?
    private var timer: Timer?
    private var tap: MTAudioProcessingTap?
    private var context: AITapContext?
    private var itemObservation: NSKeyValueObservation?
    /// Tap creation failed for this item; do not retry (and
    /// re-report) every second from the report timer.
    private var installFailed = false
    /// Invalidates a queued current-item change after detach.
    private var generation: UInt64 = 0

    func attach(to player: AVPlayer) {
        detach()
        generation &+= 1
        let gen = generation
        self.player = player
        // Follow reload / episode changes: a tap left on the
        // old item reports on audio nobody is hearing, and
        // the new item would never be tapped.
        itemObservation = player.observe(\.currentItem, options: [.new]) {
            [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == gen,
                      let player = self.player,
                      player.currentItem !== self.item else { return }
                self.detachTap()
                self.context = AITapContext()
                self.item = player.currentItem
                if let item = self.item { self.installTap(on: item) }
            }
        }
        context = AITapContext()
        item = player.currentItem
        if let item {
            installTap(on: item)
            onStatus?("AI 字幕實驗：抽取音訊中…\n"
                + AISubtitles.availabilityReport())
        } else {
            onStatus?("AI 字幕實驗：未有播放項目\n"
                + AISubtitles.availabilityReport())
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) {
            [weak self] _ in self?.report()
        }
    }

    func detach() {
        generation &+= 1
        timer?.invalidate()
        timer = nil
        itemObservation?.invalidate()
        itemObservation = nil
        detachTap()
        context = nil
        item = nil
        player = nil
    }

    /// Remove our tap from the item, then drop our reference.
    /// Order matters for tidiness, not safety: the context is
    /// retained by the tap itself until finalize, so a render
    /// callback racing this detach still writes to live,
    /// lock-guarded state that nobody reads afterwards.
    private func detachTap() {
        if let item, tap != nil { item.audioMix = nil }
        tap = nil
        installFailed = false
    }

    deinit {
        timer?.invalidate()
        itemObservation?.invalidate()
        if let item, tap != nil { item.audioMix = nil }
    }

    private func installTap(on item: AVPlayerItem) {
        // The audio track may not be loaded yet for HLS; retry
        // from the report timer until a track appears.
        guard tap == nil, !installFailed, let context else { return }
        let tracks = item.asset.tracks(withMediaType: .audio)
        guard let track = tracks.first else { return }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            // Retained by the tap; released in finalize below.
            clientInfo: Unmanaged.passRetained(context).toOpaque(),
            init: { _, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { tap in
                let storage = MTAudioProcessingTapGetStorage(tap)
                Unmanaged<AITapContext>.fromOpaque(storage).release()
            },
            prepare: { tap, _, processingFormat in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let context = Unmanaged<AITapContext>
                    .fromOpaque(storage).takeUnretainedValue()
                context.prepare(asbd: processingFormat.pointee)
            },
            unprepare: { _ in },
            process: { tap, numberFrames, _, bufferListInOut,
                       numberFramesOut, _ in
                numberFramesOut.pointee = numberFrames
                let storage = MTAudioProcessingTapGetStorage(tap)
                let context = Unmanaged<AITapContext>
                    .fromOpaque(storage).takeUnretainedValue()
                guard context.beginBuffer() else { return }
                let buffers = UnsafeMutableAudioBufferListPointer(
                    bufferListInOut)
                var peak: Float = 0
                for buffer in buffers {
                    guard let data = buffer.mData,
                          buffer.mDataByteSize >= 4 else { continue }
                    let count = Int(buffer.mDataByteSize) / 4
                    let samples = data.assumingMemoryBound(to: Float.self)
                    for i in 0..<count {
                        let level = abs(samples[i])
                        if level.isFinite, level > peak { peak = level }
                    }
                }
                context.recordPeak(peak)
            })
        // Classic Unmanaged out-parameter: the macos-15 SDK
        // (Xcode 16) does not have the newer Swift overlay
        // signature the xcode-27 runner accepted.
        var created: Unmanaged<MTAudioProcessingTap>?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &created)
        guard status == noErr, let createdTap = created?.takeRetainedValue() else {
            // Creation failed: init/finalize never ran, so the
            // retain handed over above is still ours to drop.
            Unmanaged.passUnretained(context).release()
            installFailed = true
            onStatus?("AI 字幕實驗：音訊 tap 建立失敗（\(status)）\n"
                + AISubtitles.availabilityReport())
            return
        }
        tap = createdTap
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = createdTap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        item.audioMix = mix
    }

    private func report() {
        if let item, tap == nil { installTap(on: item) }
        let state = context?.snapshot() ?? (buffers: 0, peak: Float(0))
        let signal: String
        if item == nil {
            signal = "音訊抽取：未有播放項目"
        } else if installFailed {
            signal = "音訊抽取：tap 建立失敗"
        } else if tap == nil {
            signal = "音訊抽取：未找到音軌（串流載入中或受保護）"
        } else if state.buffers == 0 {
            signal = "音訊抽取：tap 已掛載，暫未收到音訊（HLS 可能不經 audio mix）"
        } else if state.peak > 0.01 {
            signal = "音訊抽取：有訊號（峰值 \(String(format: "%.2f", state.peak))）"
        } else {
            signal = "音訊抽取：收到音訊但無訊號"
        }
        onStatus?("AI 字幕實驗：\(signal)\n"
            + AISubtitles.availabilityReport())
    }
}
