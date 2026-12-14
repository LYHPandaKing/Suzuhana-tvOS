import Foundation
import AVFoundation

// MARK: - AI live subtitles (experimental prototype)
//
// Goal: on-device listen -> transcribe Japanese -> translate to
// Chinese for raw episodes. Reality check on tvOS today:
//  - The Speech framework is not in the tvOS SDK (deployment
//    target stays tvOS 16; we must not break compatibility), and
//    SpeechAnalyzer needs tvOS 26, so recognition availability
//    is probed at runtime instead of imported.
//  - WhisperKit would need a ~0.6 GB model download plus audio
//    extraction from the HLS stream; that is a later step.
// This prototype therefore does the first verifiable step:
// attach an AVPlayerItemAudioOutput to the playing item, pull
// PCM sample buffers and measure signal level, and report
// exactly which stage is available or blocked. It never
// crashes playback: every failure becomes a status string.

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

/// Pulls PCM audio from the playing AVPlayerItem and reports
/// signal level, proving whether stream audio extraction works
/// for the current source (some protected streams yield
/// silence). Recognition hooks onto these buffers later.
final class AIAudioExtractor {
    private var output: AVPlayerItemAudioOutput?
    private weak var item: AVPlayerItem?
    private var timer: Timer?
    var onStatus: ((String) -> Void)?
    private var buffersSeen = 0
    private var peakLevel: Float = 0

    func attach(to player: AVPlayer) {
        detach()
        guard let item = player.currentItem else {
            onStatus?("AI 字幕實驗：未有播放項目")
            return
        }
        self.item = item
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let output = AVPlayerItemAudioOutput(audioSettings: settings)
        item.add(output)
        self.output = output
        buffersSeen = 0
        peakLevel = 0
        onStatus?("AI 字幕實驗：抽取音訊中…\n"
            + AISubtitles.availabilityReport())
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) {
            [weak self] _ in self?.poll()
        }
    }

    func detach() {
        timer?.invalidate()
        timer = nil
        if let output, let item { item.remove(output) }
        output = nil
        item = nil
    }

    private func poll() {
        guard let output, let item else { return }
        let now = item.currentTime()
        guard now.isNumeric else { return }
        // Ask for buffers a little behind the playhead.
        let hostTime = CMTime(seconds: max(0, CMTimeGetSeconds(now) - 1),
                              preferredTimescale: 600)
        guard let buffer = output.copySampleBuffer(
            forItemTime: hostTime, itemTimeForDisplay: nil)
        else { return }
        buffersSeen += 1
        if let block = CMSampleBufferGetDataBuffer(buffer) {
            var length = 0
            var pointer: UnsafeMutablePointer<Int8>?
            if CMBlockBufferGetDataPointer(
                block, atOffset: 0, lengthAtOffsetOut: nil,
                totalLengthOut: &length, dataPointerOut: &pointer)
                == kCMBlockBufferNoErr, let pointer, length > 1 {
                let samples = UnsafeRawPointer(pointer)
                    .assumingMemoryBound(to: Int16.self)
                var peak: Int32 = 0
                for i in 0..<(length / 2) {
                    peak = max(peak, abs(Int32(samples[i])))
                }
                peakLevel = max(peakLevel, Float(peak) / 32768)
            }
        }
        let signal = peakLevel > 0.01
            ? "音訊抽取：有訊號（峰值 \(String(format: "%.2f", peakLevel))）"
            : "音訊抽取：暫未有訊號（來源可能受保護或未載入）"
        onStatus?("AI 字幕實驗：\(signal)\n"
            + AISubtitles.availabilityReport())
    }
}
