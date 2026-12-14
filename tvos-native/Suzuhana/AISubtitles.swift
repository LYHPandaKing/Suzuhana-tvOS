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

/// Taps the playing item's audio mix and reports signal level,
/// proving whether stream audio extraction works for the
/// current source (some protected / HLS streams yield no tap
/// callbacks). Recognition hooks onto these buffers later.
final class AIAudioExtractor {
    var onStatus: ((String) -> Void)?
    private weak var item: AVPlayerItem?
    private var timer: Timer?
    private var tap: MTAudioProcessingTap?
    // Written from the audio render thread, read on main.
    fileprivate var buffersSeen = 0
    fileprivate var peakLevel: Float = 0

    func attach(to player: AVPlayer) {
        detach()
        guard let item = player.currentItem else {
            onStatus?("AI 字幕實驗：未有播放項目")
            return
        }
        self.item = item
        buffersSeen = 0
        peakLevel = 0
        installTap(on: item)
        onStatus?("AI 字幕實驗：抽取音訊中…\n"
            + AISubtitles.availabilityReport())
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) {
            [weak self] _ in self?.report()
        }
    }

    func detach() {
        timer?.invalidate()
        timer = nil
        if let item { item.audioMix = nil }
        tap = nil
        item = nil
    }

    private func installTap(on item: AVPlayerItem) {
        // The audio track may not be loaded yet for HLS; retry
        // from the report timer until a track appears.
        guard tap == nil else { return }
        let tracks = item.asset.tracks(withMediaType: .audio)
        guard let track = tracks.first else { return }
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(self).toOpaque(),
            init: { _, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { _ in },
            prepare: { _, _, _ in },
            unprepare: { _ in },
            process: { tap, numberFrames, _, bufferListInOut,
                       numberFramesOut, _ in
                numberFramesOut.pointee = numberFrames
                let storage = MTAudioProcessingTapGetStorage(tap)
                let extractor = Unmanaged<AIAudioExtractor>
                    .fromOpaque(storage).takeUnretainedValue()
                extractor.buffersSeen += 1
                let buffers = UnsafeMutableAudioBufferListPointer(
                    bufferListInOut)
                for buffer in buffers {
                    guard let data = buffer.mData else { continue }
                    let count = Int(buffer.mDataByteSize) / 4
                    let samples = data.assumingMemoryBound(to: Float.self)
                    var peak: Float = 0
                    for i in 0..<count {
                        peak = max(peak, abs(samples[i]))
                    }
                    if peak > extractor.peakLevel {
                        extractor.peakLevel = peak
                    }
                }
            })
        // Classic Unmanaged out-parameter: the macos-15 SDK
        // (Xcode 16) does not have the newer Swift overlay
        // signature the xcode-27 runner accepted.
        var created: Unmanaged<MTAudioProcessingTap>?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &created)
        guard status == noErr, let createdTap = created?.takeRetainedValue() else {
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
        let signal: String
        if tap == nil {
            signal = "音訊抽取：未找到音軌（串流載入中或受保護）"
        } else if buffersSeen == 0 {
            signal = "音訊抽取：tap 已掛載，暫未收到音訊（HLS 可能不經 audio mix）"
        } else if peakLevel > 0.01 {
            signal = "音訊抽取：有訊號（峰值 \(String(format: "%.2f", peakLevel))）"
        } else {
            signal = "音訊抽取：收到音訊但無訊號"
        }
        onStatus?("AI 字幕實驗：\(signal)\n"
            + AISubtitles.availabilityReport())
    }
}
