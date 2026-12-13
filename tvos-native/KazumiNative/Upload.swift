import Foundation
import SwiftUI
import CoreImage.CIFilterBuiltins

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

@MainActor
final class UploadStore: ObservableObject {
    @Published var records: [UploadRecord] = [] { didSet { save() } }
    @Published var busy = false
    @Published var status = ""
    private var loaded = false

    init() {
        if let data = UserDefaults.standard.data(forKey: "uploads"),
           let v = try? JSONDecoder().decode([UploadRecord].self, from: data) {
            records = v
        }
        loaded = true
    }
    private func save() {
        guard loaded, let data = try? JSONEncoder().encode(records) else { return }
        UserDefaults.standard.set(data, forKey: "uploads")
    }

    func downloadAndUpload(stream: String, title: String, referer: String) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            status = L.t("downloading") + "…"
            let (file, filename, contentType) = try await Self.download(
                stream: stream, title: title, referer: referer) { [weak self] done, total in
                Task { @MainActor in
                    self?.status = "\(L.t("downloading")) \(done)/\(total)"
                }
            }
            defer { try? FileManager.default.removeItem(at: file) }
            status = L.t("uploading") + "…"
            let record = try await Self.upload(file: file, filename: filename,
                                               contentType: contentType, title: title)
            records.insert(record, at: 0)
            status = L.t("uploadDone")
        } catch {
            status = "\(L.t("uploadFail"))：\(error.localizedDescription)"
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
                         progress: @escaping (Int, Int) -> Void) async throws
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
                throw UploadError.message("m3u8 入面冇分片")
            }
            let out = tmp.appendingPathComponent("\(safeTitle).ts")
            FileManager.default.createFile(atPath: out.path, contents: nil)
            let handle = try FileHandle(forWritingTo: out)
            defer { try? handle.close() }
            for (i, segment) in segments.enumerated() {
                let url = absolute(segment, base: playlistURL)
                let data = try await fetchData(url, headers: headers)
                try handle.write(contentsOf: data)
                progress(i + 1, segments.count)
            }
            return (out, "\(safeTitle).ts", "video/mp2t")
        }

        let ext = URL(string: stream)?.pathExtension.lowercased() ?? "mp4"
        let out = tmp.appendingPathComponent("\(safeTitle).\(ext.isEmpty ? "mp4" : ext)")
        let data = try await fetchData(stream, headers: headers)
        try data.write(to: out)
        progress(1, 1)
        return (out, out.lastPathComponent, ext == "mkv" ? "video/x-matroska" : "video/mp4")
    }

    static func absolute(_ href: String, base: String) -> String {
        if href.hasPrefix("http") { return href }
        return URL(string: href, relativeTo: URL(string: base))?.absoluteString ?? href
    }

    static func fetchText(_ url: String, headers: [String: String]) async throws -> String {
        let data = try await fetchData(url, headers: headers)
        guard let text = String(data: data, encoding: .utf8) else {
            throw UploadError.message("playlist 唔係文字")
        }
        return text
    }

    static func fetchData(_ url: String, headers: [String: String]) async throws -> Data {
        guard let u = URL(string: url) else { throw UploadError.message("URL 無效") }
        var req = URLRequest(url: u, timeoutInterval: 60)
        req.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UploadError.message("HTTP \(http.statusCode)")
        }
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
                       title: String) async throws -> UploadRecord {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size]
            as? NSNumber)?.intValue ?? 0
        guard size > 0 else { throw UploadError.message("檔案係空嘅") }
        let initResp = try await apiJSON("/upload/init", body: [
            "filename": filename, "content_type": contentType, "size": size,
        ])
        guard let r2Key = initResp["r2_key"] as? String else {
            throw UploadError.message("storage.to init 冇 r2_key")
        }
        if (initResp["type"] as? String) == "multipart" {
            try await uploadMultipart(file: file, initResp: initResp)
        } else if let uploadURL = initResp["upload_url"] as? String,
                  let url = URL(string: uploadURL) {
            var req = URLRequest(url: url, timeoutInterval: 3600)
            req.httpMethod = "PUT"
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
            let (_, resp) = try await URLSession.shared.upload(for: req, fromFile: file)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw UploadError.message("PUT HTTP \(http.statusCode)")
            }
        } else {
            throw UploadError.message("storage.to init 回應唔完整")
        }
        let confirm = try await apiJSON("/upload/confirm", body: [
            "filename": filename, "size": size,
            "content_type": contentType, "r2_key": r2Key,
        ])
        guard let fileObj = confirm["file"] as? [String: Any],
              let url = fileObj["url"] as? String else {
            throw UploadError.message("storage.to confirm 冇連結")
        }
        return UploadRecord(title: title, url: url,
                            expiresAt: fileObj["expires_at"] as? String ?? "",
                            date: Date())
    }

    static func uploadMultipart(file: URL, initResp: [String: Any]) async throws {
        guard let uploadId = initResp["upload_id"] as? String,
              let partSize = (initResp["part_size"] as? NSNumber)?.intValue,
              let totalParts = (initResp["total_parts"] as? NSNumber)?.intValue
        else { throw UploadError.message("multipart 資料唔完整") }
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
            guard let urlString = urls[part], let url = URL(string: urlString) else {
                throw UploadError.message("冇第 \(part) 部分上傳連結")
            }
            let chunk = try handle.read(upToCount: partSize) ?? Data()
            var req = URLRequest(url: url, timeoutInterval: 3600)
            req.httpMethod = "PUT"
            let (_, resp) = try await URLSession.shared.upload(for: req, from: chunk)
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

struct UploadsView: View {
    @EnvironmentObject var uploads: UploadStore
    @Environment(\.dismiss) var dismiss
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Text(L.t("myUploads")).font(.largeTitle.bold())
                if uploads.busy || !uploads.status.isEmpty {
                    HStack(spacing: 16) {
                        if uploads.busy { ProgressView() }
                        Text(uploads.status).foregroundColor(.secondary)
                    }
                }
                if uploads.records.isEmpty {
                    Text(L.t("noUploads")).foregroundColor(.secondary)
                }
                ForEach(uploads.records) { record in
                    HStack(alignment: .top, spacing: 36) {
                        QRCodeView(text: record.url)
                        VStack(alignment: .leading, spacing: 10) {
                            Text(record.title).font(.title3.bold())
                            Text(record.url).font(.headline).foregroundColor(.green)
                            Text("\(L.t("expires"))：\(record.expiresAt.isEmpty ? L.t("unknown") : record.expiresAt)")
                                .foregroundColor(.secondary)
                            Text(record.date, style: .date)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 12)
                }
            }
            .padding(48)
        }
        .onExitCommand { dismiss() }
    }
}
