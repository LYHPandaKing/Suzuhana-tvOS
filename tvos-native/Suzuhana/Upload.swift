import Foundation
import SwiftUI
import CoreImage.CIFilterBuiltins
import AVFoundation

// Download an episode (mp4 directly, m3u8 by fetching segments and
// concatenating into .ts) and upload it anonymously to storage.to
// (documented public API, verified live 2026-12-13):
//   POST /api/upload/init -> PUT presigned URL(s) -> POST /api/upload/confirm
// Anonymous files expire after ~3 days; confirm returns expires_at.
// Only episodes the user explicitly picks are downloaded/uploaded.

struct UploadRecord: Identifiable, Codable {
    var id: String { url }
    let title: String
    let url: String
    let expiresAt: String
    let date: Date
}

/// One download-then-upload job. Persisted so failed/interrupted
/// jobs survive relaunch and can be retried by long-press.
struct DownloadTask: Identifiable, Codable {
    enum State: String, Codable {
        case queued, downloading, uploading, done, failed, cancelled
    }
    var id: String = UUID().uuidString
    var title: String
    var stream: String
    var referer: String = ""
    var state: State = .queued
    /// 0...1 across download (first half) + upload (second half).
    var progress: Double = 0
    var message: String = ""
    var url: String? = nil
    var expiresAt: String? = nil
    var date: Date = Date()
    // Download metadata (optional so old saved tasks decode).
    var sourceName: String? = nil
    var showTitle: String? = nil
    var episodeName: String? = nil
    var episodeNumber: Int? = nil
    var roadName: String? = nil
    var romajiTitle: String? = nil
    var englishTitle: String? = nil
    var japaneseTitle: String? = nil
    var fileName: String? = nil

    /// "[Source] Romaji Title - 01 [road]" file naming.
    var fileBaseName: String {
        let source = Self.sanitized(sourceName ?? "")
        // Romaji first, then English, then the Japanese title.
        // Never transliterate a Chinese title into pinyin.
        var romaji = (romajiTitle ?? "").trimmingCharacters(in: .whitespaces)
        if romaji.isEmpty {
            romaji = (englishTitle ?? "").trimmingCharacters(in: .whitespaces)
        }
        if romaji.isEmpty {
            romaji = (japaneseTitle ?? "").trimmingCharacters(in: .whitespaces)
        }
        if romaji.isEmpty {
            romaji = Self.romanized(showTitle ?? title)
        }
        romaji = Self.sanitized(romaji)
        let ep = episodeNumber.map { String(format: "%02d", $0) }
            ?? Self.sanitized(episodeName ?? "")
        let road = Self.sanitized(roadName ?? "")
        var name = ""
        if !source.isEmpty { name += "[\(source)] " }
        name += romaji.isEmpty ? Self.sanitized(title) : romaji
        if !ep.isEmpty { name += " - \(ep)" }
        if !road.isEmpty { name += " [\(road)]" }
        return name
    }
    var displayTitle: String {
        let show = showTitle ?? ""
        let ep = episodeName ?? ""
        if !show.isEmpty {
            return ep.isEmpty ? show : "\(show) \(ep)"
        }
        return title
    }
    static func sanitized(_ text: String) -> String {
        text.components(separatedBy: CharacterSet(
                charactersIn: "/\\:*?\"<>|[]"))
            .joined(separator: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
    /// Kana -> Latin fallback, only for Japanese text. A
    /// Chinese title is kept as-is instead of becoming pinyin.
    static func romanized(_ text: String) -> String {
        let hasKana = text.unicodeScalars.contains {
            (0x3040...0x30FF).contains(Int($0.value))
        }
        guard hasKana else { return text }
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil,
                          "Any-Latin; Latin-ASCII" as CFString, false)
        return mutable as String
    }
    /// "2026-12-17 20:00" in local time, from the raw ISO
    /// timestamp Storage.to returns.
    static func formattedExpiry(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = iso.date(from: raw)
        if date == nil {
            iso.formatOptions = [.withInternetDateTime]
            date = iso.date(from: raw)
        }
        guard let date else { return raw }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }
    var isActive: Bool { state == .queued || state == .downloading || state == .uploading }
    var percent: Int { Int((min(max(progress, 0), 1) * 100).rounded()) }
}

@MainActor
final class UploadStore: ObservableObject {
    @Published var records: [UploadRecord] = [] { didSet { saveRecords() } }
    @Published var tasks: [DownloadTask] = [] { didSet { saveTasks() } }
    @Published var status = ""
    private var loaded = false
    private var running: [String: Task<Void, Never>] = [:]

    var busy: Bool { activeCount > 0 }
    var activeCount: Int { tasks.filter(\.isActive).count }
    var totalCount: Int { tasks.count }
    /// Overall progress across all active tasks (queued count as 0).
    var overallPercent: Int? {
        let active = tasks.filter(\.isActive)
        guard !active.isEmpty else { return nil }
        let avg = active.reduce(0.0) { $0 + $1.progress } / Double(active.count)
        return Int((avg * 100).rounded())
    }
    var progressPercent: Int? { overallPercent }

    init() {
        if let data = UserDefaults.standard.data(forKey: "uploads"),
           let v = try? JSONDecoder().decode([UploadRecord].self, from: data) {
            records = v
        }
        if let data = UserDefaults.standard.data(forKey: "downloadTasks"),
           let v = try? JSONDecoder().decode([DownloadTask].self, from: data) {
            // Anything mid-flight when the app exited was interrupted.
            tasks = v.map { task in
                var t = task
                if t.isActive {
                    t.state = .failed
                    t.message = L.t("taskFailed")
                }
                return t
            }
        }
        loaded = true
        pruneExpired()
    }
    /// Completed tasks past their expiry date are deleted
    /// automatically (the storage.to link is dead by then).
    func pruneExpired() {
        let now = Date()
        func expired(_ text: String?) -> Bool {
            guard let text, !text.isEmpty,
                  let date = Self.parseDate(text) else { return false }
            return date < now
        }
        let keptTasks = tasks.filter { !($0.state == .done && expired($0.expiresAt)) }
        if keptTasks.count != tasks.count { tasks = keptTasks }
        let keptRecords = records.filter { !expired($0.expiresAt) }
        if keptRecords.count != records.count { records = keptRecords }
    }
    static func parseDate(_ text: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: text) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: text) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"] {
            f.dateFormat = format
            if let d = f.date(from: text) { return d }
        }
        return nil
    }
    /// Remove a stopped (cancelled/failed) task from the record.
    func clear(_ id: String) {
        running[id]?.cancel()
        running[id] = nil
        tasks.removeAll { $0.id == id && !$0.isActive }
    }
    private func saveRecords() {
        guard loaded, let data = try? JSONEncoder().encode(records) else { return }
        UserDefaults.standard.set(data, forKey: "uploads")
    }
    private func saveTasks() {
        guard loaded, let data = try? JSONEncoder().encode(tasks) else { return }
        UserDefaults.standard.set(data, forKey: "downloadTasks")
    }

    @discardableResult
    func enqueue(stream: String, title: String, referer: String,
                 sourceName: String = "", showTitle: String = "",
                 episodeName: String = "", episodeNumber: Int = 0,
                 roadName: String = "", romajiTitle: String = "",
                 englishTitle: String = "", japaneseTitle: String = "")
        -> DownloadTask {
        var task = DownloadTask(title: title, stream: stream, referer: referer)
        task.sourceName = sourceName.isEmpty ? nil : sourceName
        task.showTitle = showTitle.isEmpty ? nil : showTitle
        task.episodeName = episodeName.isEmpty ? nil : episodeName
        task.episodeNumber = episodeNumber > 0 ? episodeNumber : nil
        task.roadName = roadName.isEmpty ? nil : roadName
        task.romajiTitle = romajiTitle.isEmpty ? nil : romajiTitle
        task.englishTitle = englishTitle.isEmpty ? nil : englishTitle
        task.japaneseTitle = japaneseTitle.isEmpty ? nil : japaneseTitle
        tasks.insert(task, at: 0)
        status = "\(L.t("downloadQueued"))：\(title)"
        pump()
        return task
    }

    /// Legacy entry point: now just enqueues a task.
    func downloadAndUpload(stream: String, title: String, referer: String) async {
        enqueue(stream: stream, title: title, referer: referer)
    }

    /// Upload small data (e.g. backup JSON) to Storage.to and
    /// return its record; used by export/import.
    func uploadData(_ data: Data, filename: String,
                    title: String) async throws -> UploadRecord {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(filename)
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let record = try await Self.upload(
            file: file, filename: filename,
            contentType: "application/json", title: title)
        records.insert(record, at: 0)
        return record
    }

    func cancel(_ id: String) {
        running[id]?.cancel()
        running[id] = nil
        update(id) { t in
            if t.isActive {
                t.state = .cancelled
                t.message = L.t("taskCancelled")
            }
        }
        pump()
    }

    func retry(_ id: String) {
        update(id) { t in
            t.state = .queued
            t.progress = 0
            t.message = ""
            t.url = nil
            t.expiresAt = nil
        }
        pump()
    }

    private func update(_ id: String, _ change: (inout DownloadTask) -> Void) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        var copy = tasks
        change(&copy[idx])
        tasks = copy
    }

    /// Run one task at a time so several downloads do not fight
    /// over bandwidth; the rest stay queued with their own rows.
    private func pump() {
        guard running.isEmpty,
              let next = tasks.last(where: { $0.state == .queued }) else { return }
        let id = next.id
        running[id] = Task { [weak self] in
            await self?.run(id)
            await MainActor.run { [weak self] in
                self?.running[id] = nil
                self?.pump()
            }
        }
    }

    private func run(_ id: String) async {
        guard let task = tasks.first(where: { $0.id == id }) else { return }
        do {
            update(id) { t in
                t.state = .downloading
                t.progress = 0
                t.message = "\(L.t("downloading")) 0%"
            }
            let (file, filename, contentType) = try await Self.download(
                stream: task.stream, title: task.fileBaseName,
                referer: task.referer,
                onConverting: { [weak self] in
                    Task { @MainActor in
                        self?.update(id) { t in
                            t.message = L.t("convertingMp4")
                        }
                    }
                }
            ) { [weak self] fraction in
                Task { @MainActor in
                    self?.update(id) { t in
                        guard t.state == .downloading else { return }
                        t.progress = fraction * 0.5
                        t.message = "\(L.t("downloading")) \(Int((fraction * 100).rounded()))%"
                    }
                }
            }
            defer { try? FileManager.default.removeItem(at: file) }
            if Task.isCancelled { throw CancellationError() }
            update(id) { t in
                t.state = .uploading
                t.progress = 0.5
                t.message = "\(L.t("uploading")) 0%"
            }
            let record = try await Self.upload(
                file: file, filename: filename,
                contentType: contentType, title: task.title) { [weak self] fraction in
                Task { @MainActor in
                    self?.update(id) { t in
                        guard t.state == .uploading else { return }
                        t.progress = 0.5 + fraction * 0.5
                        t.message = "\(L.t("uploading")) \(Int((fraction * 100).rounded()))%"
                    }
                }
            }
            if Task.isCancelled { throw CancellationError() }
            records.insert(record, at: 0)
            update(id) { t in
                t.state = .done
                t.progress = 1
                t.fileName = filename
                t.url = record.url
                t.expiresAt = record.expiresAt
                t.message = L.t("taskDone")
            }
            status = L.t("uploadDone")
        } catch is CancellationError {
            update(id) { t in
                if t.state != .cancelled {
                    t.state = .cancelled
                    t.message = L.t("taskCancelled")
                }
            }
        } catch {
            if Task.isCancelled {
                update(id) { t in
                    t.state = .cancelled
                    t.message = L.t("taskCancelled")
                }
            } else {
                update(id) { t in
                    t.state = .failed
                    t.message = "\(L.t("uploadFail"))：\(error.localizedDescription)"
                }
                status = "\(L.t("uploadFail"))：\(error.localizedDescription)"
            }
        }
    }

    // MARK: Download

    enum UploadError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            switch self { case .message(let m): return m }
        }
    }

    static func download(stream: String, title: String, referer: String,
                         onConverting: @escaping () -> Void = {},
                         progress: @escaping (Double) -> Void) async throws
        -> (URL, String, String) {
        let safeTitle = title.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|"))
            .joined(separator: " ")
        let tmp = FileManager.default.temporaryDirectory
        var headers: [String: String] = [:]
        if !referer.isEmpty { headers["Referer"] = referer }

        if stream.lowercased().contains(".m3u8") {
            // Resolve variant playlist, then fetch segments in order.
            var playlistURL = stream
            var playlist = try await fetchText(playlistURL, headers: headers)
            if playlist.contains("#EXT-X-STREAM-INF") {
                let variants = playlist.components(separatedBy: .newlines)
                    .filter { !$0.isEmpty && !$0.hasPrefix("#") }
                if let best = variants.last {
                    playlistURL = absolute(best, base: playlistURL)
                    playlist = try await fetchText(playlistURL, headers: headers)
                }
            }
            if playlist.contains("#EXT-X-KEY") && !playlist.contains("METHOD=NONE") {
                throw UploadError.message("串流有加密（EXT-X-KEY），無法合併下載")
            }
            let segments = playlist.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            guard !segments.isEmpty else {
                throw UploadError.message("m3u8 內沒有分片")
            }
            let out = tmp.appendingPathComponent("\(safeTitle).ts")
            FileManager.default.createFile(atPath: out.path, contents: nil)
            let handle = try FileHandle(forWritingTo: out)
            defer { try? handle.close() }
            for (i, segment) in segments.enumerated() {
                if Task.isCancelled { throw CancellationError() }
                let url = absolute(segment, base: playlistURL)
                let data = try await fetchData(url, headers: headers) { fraction in
                    progress((Double(i) + fraction) / Double(segments.count))
                }
                try handle.write(contentsOf: data)
                progress(Double(i + 1) / Double(segments.count))
            }
            try? handle.close()
            // Remux TS -> MP4 (passthrough, no re-encode) before
            // upload. MKV muxing is not available on tvOS, so MP4
            // is the target; if remux fails keep the .ts.
            onConverting()
            if let mp4 = await remuxToMP4(out, baseName: safeTitle) {
                try? FileManager.default.removeItem(at: out)
                return (mp4, "\(safeTitle).mp4", "video/mp4")
            }
            return (out, "\(safeTitle).ts", "video/mp2t")
        }

        let ext = URL(string: stream)?.pathExtension.lowercased() ?? "mp4"
        let out = tmp.appendingPathComponent("\(safeTitle).\(ext.isEmpty ? "mp4" : ext)")
        let data = try await fetchData(stream, headers: headers, progress: progress)
        try data.write(to: out)
        progress(1)
        if ext != "mp4" {
            onConverting()
            if let mp4 = await remuxToMP4(out, baseName: safeTitle) {
                try? FileManager.default.removeItem(at: out)
                return (mp4, "\(safeTitle).mp4", "video/mp4")
            }
        }
        return (out, out.lastPathComponent, ext == "mkv" ? "video/x-matroska" : "video/mp4")
    }

    /// Passthrough remux to MP4 via AVAssetExportSession.
    /// Returns nil when the codecs/container cannot be muxed
    /// into MP4 on tvOS (caller keeps the original file).
    static func remuxToMP4(_ file: URL, baseName: String) async -> URL? {
        let asset = AVURLAsset(url: file)
        guard let session = AVAssetExportSession(
                asset: asset, presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mp4) else { return nil }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(baseName).mp4")
        try? FileManager.default.removeItem(at: out)
        session.outputURL = out
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { cont.resume() }
        }
        guard session.status == .completed,
              FileManager.default.fileExists(atPath: out.path) else {
            try? FileManager.default.removeItem(at: out)
            return nil
        }
        return out
    }

    static func absolute(_ href: String, base: String) -> String {
        if href.hasPrefix("http") { return href }
        return URL(string: href, relativeTo: URL(string: base))?.absoluteString ?? href
    }

    static func fetchText(_ url: String, headers: [String: String]) async throws -> String {
        let data = try await fetchData(url, headers: headers)
        guard let text = String(data: data, encoding: .utf8) else {
            throw UploadError.message("播放清單不是文字")
        }
        return text
    }

    static func fetchData(_ url: String, headers: [String: String],
                          progress: ((Double) -> Void)? = nil) async throws -> Data {
        guard let u = URL(string: url) else { throw UploadError.message("URL 無效") }
        var req = URLRequest(url: u, timeoutInterval: 3600)
        req.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let delegate = TransferProgressDelegate()
        delegate.onDownload = progress
        let session = URLSession(configuration: .default, delegate: delegate,
                                 delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (fileURL, resp) = try await session.download(for: req)
        let data = try Data(contentsOf: fileURL)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UploadError.message("HTTP \(http.statusCode)")
        }
        progress?(1)
        return data
    }

    // MARK: storage.to anonymous upload

    static var visitorToken: String {
        let key = "storageVisitorToken"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let token = UUID().uuidString
        UserDefaults.standard.set(token, forKey: key)
        return token
    }

    static func apiJSON(_ path: String, body: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://storage.to/api\(path)")!,
                             timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(visitorToken, forHTTPHeaderField: "X-Visitor-Token")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UploadError.message(obj["error"] as? String ?? "storage.to HTTP \(http.statusCode)")
        }
        return obj
    }

    static func upload(file: URL, filename: String, contentType: String,
                       title: String,
                       progress: @escaping (Double) -> Void = { _ in })
        async throws -> UploadRecord {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size]
            as? NSNumber)?.intValue ?? 0
        guard size > 0 else { throw UploadError.message("檔案是空的") }
        let initResp = try await apiJSON("/upload/init", body: [
            "filename": filename, "content_type": contentType, "size": size,
        ])
        guard let r2Key = initResp["r2_key"] as? String else {
            throw UploadError.message("storage.to init 沒有 r2_key")
        }
        if (initResp["type"] as? String) == "multipart" {
            try await uploadMultipart(file: file, initResp: initResp, progress: progress)
        } else if let uploadURL = initResp["upload_url"] as? String,
                  let url = URL(string: uploadURL) {
            var req = URLRequest(url: url, timeoutInterval: 3600)
            req.httpMethod = "PUT"
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            let delegate = TransferProgressDelegate()
            delegate.onUpload = progress
            let session = URLSession(configuration: .default, delegate: delegate,
                                     delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            let (_, resp) = try await session.upload(for: req, fromFile: file)
            progress(1)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw UploadError.message("PUT HTTP \(http.statusCode)")
            }
        } else {
            throw UploadError.message("storage.to init 回應不完整")
        }
        let confirm = try await apiJSON("/upload/confirm", body: [
            "filename": filename, "size": size,
            "content_type": contentType, "r2_key": r2Key,
        ])
        guard let fileObj = confirm["file"] as? [String: Any],
              let url = fileObj["url"] as? String else {
            throw UploadError.message("storage.to confirm 沒有連結")
        }
        return UploadRecord(title: title, url: url,
                            expiresAt: fileObj["expires_at"] as? String ?? "",
                            date: Date())
    }

    static func uploadMultipart(file: URL, initResp: [String: Any],
                                progress: @escaping (Double) -> Void = { _ in }) async throws {
        guard let uploadId = initResp["upload_id"] as? String,
              let partSize = (initResp["part_size"] as? NSNumber)?.intValue,
              let totalParts = (initResp["total_parts"] as? NSNumber)?.intValue
        else { throw UploadError.message("multipart 資料不完整") }
        var urls: [Int: String] = [:]
        if let initial = initResp["initial_urls"] as? [String: Any] {
            for (k, v) in initial { if let n = Int(k), let s = v as? String { urls[n] = s } }
        }
        if urls.count < totalParts {
            let missing = (1...totalParts).filter { urls[$0] == nil }
            let resp = try await apiJSON("/upload/parts", body: [
                "upload_id": uploadId, "part_numbers": missing,
            ])
            for entry in resp["part_urls"] as? [[String: Any]] ?? [] {
                if let n = (entry["partNumber"] as? NSNumber)?.intValue,
                   let s = entry["url"] as? String { urls[n] = s }
            }
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var parts: [[String: Any]] = []
        for part in 1...totalParts {
            if Task.isCancelled { throw CancellationError() }
            guard let urlString = urls[part], let url = URL(string: urlString) else {
                throw UploadError.message("沒有第 \(part) 部分上傳連結")
            }
            let chunk = try handle.read(upToCount: partSize) ?? Data()
            var req = URLRequest(url: url, timeoutInterval: 3600)
            req.httpMethod = "PUT"
            let delegate = TransferProgressDelegate()
            delegate.onUpload = { fraction in
                progress((Double(part - 1) + fraction) / Double(totalParts))
            }
            let session = URLSession(configuration: .default, delegate: delegate,
                                     delegateQueue: nil)
            let (_, resp) = try await session.upload(for: req, from: chunk)
            session.finishTasksAndInvalidate()
            progress(Double(part) / Double(totalParts))
            guard let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let etag = http.value(forHTTPHeaderField: "ETag") else {
                throw UploadError.message("multipart 第 \(part) 部分失敗")
            }
            parts.append(["partNumber": part, "etag": etag])
        }
        _ = try await apiJSON("/upload/complete-multipart", body: [
            "upload_id": uploadId, "parts": parts,
        ])
    }
}

/// Byte-level transfer progress for download/upload percentages.
final class TransferProgressDelegate: NSObject, URLSessionTaskDelegate,
                                      URLSessionDownloadDelegate {
    var onDownload: ((Double) -> Void)?
    var onUpload: ((Double) -> Void)?
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onDownload?(min(1, Double(totalBytesWritten)
                        / Double(totalBytesExpectedToWrite)))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        onUpload?(min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
    }
}

// MARK: - QR + uploads page

struct QRCodeView: View {
    let text: String
    var body: some View {
        if let image = Self.make(text) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .frame(width: 260, height: 260)
                .background(Color.white)
                .cornerRadius(12)
        }
    }
    static func make(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// Download task list shared by the player sheet and
/// Mine -> My uploads. Completed task: select to show QR code.
/// Failed/cancelled: long-press to retry. Running: long-press
/// to cancel.
struct DownloadTasksView: View {
    @EnvironmentObject var uploads: UploadStore
    @Environment(\.dismiss) var dismiss
    /// True when presented as a player sheet (shows a Close row
    /// so focus always has somewhere to land); false when pushed
    /// from Mine, where Menu pops back to Mine.
    var inSheet = false
    @State private var qrTask: DownloadTask?

    var body: some View {
        List {
            Section {
                Text(L.t("downloadTasks")).font(.largeTitle.bold())
            }
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    Text("\(L.t("downloadTaskCount"))：\(uploads.totalCount) · \(L.t("downloadingCount"))：\(uploads.activeCount)"
                         + (uploads.overallPercent.map { " · \(L.t("overallProgress")) \($0)%" } ?? ""))
                        .font(.headline).foregroundColor(.secondary)
                    if let pct = uploads.overallPercent {
                        ProgressView(value: Double(pct), total: 100)
                    }
                }
                .padding(.vertical, 10)
            }
            if uploads.tasks.isEmpty {
                Section {
                    VStack(spacing: 20) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 72))
                            .foregroundColor(.secondary)
                        Text(L.t("downloadEmptyTitle"))
                            .font(.title2.bold())
                        Text(L.t("downloadEmptyHint"))
                            .font(.headline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 1100)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                }
            }
            Section {
                ForEach(uploads.tasks) { task in
                    Button {
                        if task.state == .done, task.url != nil {
                            qrTask = task
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 16) {
                                Image(systemName: icon(task.state))
                                Text(task.displayTitle).font(.headline)
                                    .multilineTextAlignment(.leading)
                                Spacer()
                                Text("\(task.percent)%").font(.headline)
                            }
                            if let source = task.sourceName, !source.isEmpty {
                                Text("\(L.t("sources"))：\(source)"
                                     + ((task.roadName?.isEmpty == false)
                                        ? " · \(task.roadName!)" : ""))
                                    .font(.subheadline).foregroundColor(.secondary)
                            }
                            Text("\(L.t("fileName"))：\(task.fileName ?? task.fileBaseName)")
                                .font(.subheadline).foregroundColor(.secondary)
                            ProgressView(value: task.progress, total: 1)
                            Text(task.message.isEmpty ? stateLabel(task.state) : task.message)
                                .font(.subheadline).foregroundColor(.secondary)
                            if let expires = DownloadTask.formattedExpiry(task.expiresAt) {
                                Text("\(L.t("expires"))：\(expires)")
                                    .font(.subheadline).foregroundColor(.secondary)
                            }
                        }
                        .padding(.vertical, 14)
                    }
                    .listRowBackground(
                        RoundedRectangle(cornerRadius: 18)
                            .fill(Color.white.opacity(0.08))
                            .padding(.vertical, 4))
                    .contextMenu {
                        if task.isActive {
                            Button(L.t("cancelDownload"), role: .destructive) {
                                uploads.cancel(task.id)
                            }
                        }
                        if task.state == .failed || task.state == .cancelled {
                            Button(L.t("retry")) {
                                uploads.retry(task.id)
                            }
                            Button(L.t("clearTask"), role: .destructive) {
                                uploads.clear(task.id)
                            }
                        }
                        if task.state == .done {
                            if task.url != nil {
                                Button("QR code") { qrTask = task }
                            }
                            // Manual removal, e.g. a completed task
                            // past expiry that was not auto-pruned.
                            Button(L.t("removeTask"), role: .destructive) {
                                uploads.clear(task.id)
                            }
                        }
                    }
                }
            }
            Section {
                // Always present and focusable: with an empty
                // list there was nothing to focus, and Menu
                // dropped straight to the Home screen instead
                // of returning to Mine.
                Button(inSheet ? L.t("close") : L.t("back")) { dismiss() }
            }
        }
        .scrollContentBackground(.hidden)
        .opaquePage()
        .toolbar(.hidden, for: .navigationBar) // no floating grey title overlay
        .onExitCommand {
            // Menu always returns one level (to Mine when
            // pushed, closing the sheet in the player), never
            // straight to the Home screen. The QR sheet has
            // its own exit handler and takes precedence.
            if qrTask != nil { qrTask = nil } else { dismiss() }
        }
        .onAppear { uploads.pruneExpired() }
        .sheet(item: $qrTask) { task in
            VStack(spacing: 24) {
                Text(task.displayTitle).font(.title3.bold())
                    .multilineTextAlignment(.center)
                if let url = task.url {
                    QRCodeView(text: url)
                    Text(url).font(.headline).foregroundColor(.green)
                }
                if let expires = DownloadTask.formattedExpiry(task.expiresAt) {
                    Text("\(L.t("expires"))：\(expires)")
                        .foregroundColor(.secondary)
                }
                Button(L.t("close")) { qrTask = nil }
            }
            .padding(56)
            .frame(maxWidth: 1100)
            .background(Color.white.opacity(0.08))
            .cornerRadius(24)
            .padding(48)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opaquePage()
            .onExitCommand { qrTask = nil }
        }
    }

    private func icon(_ state: DownloadTask.State) -> String {
        switch state {
        case .queued: return "clock"
        case .downloading: return "arrow.down.circle"
        case .uploading: return "icloud.and.arrow.up"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle"
        }
    }
    private func stateLabel(_ state: DownloadTask.State) -> String {
        switch state {
        case .queued: return L.t("taskQueued")
        case .downloading: return L.t("downloading")
        case .uploading: return L.t("uploading")
        case .done: return L.t("taskDone")
        case .failed: return L.t("taskFailed")
        case .cancelled: return L.t("taskCancelled")
        }
    }
}

/// Pushed from Mine: Menu pops back to Mine (system behaviour,
/// no exit handler here).
struct UploadsView: View {
    var body: some View {
        DownloadTasksView()
    }
}
