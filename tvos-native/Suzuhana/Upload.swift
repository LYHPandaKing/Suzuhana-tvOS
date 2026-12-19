import Foundation
import Security
import SwiftUI
import CoreImage.CIFilterBuiltins
import AVFoundation

// Download an episode (direct file, or m3u8 segments streamed to
// disk: TS remuxed to MP4, single-init fMP4 kept as MP4, byte
// ranges verified; anything unmergeable fails explicitly rather
// than producing a corrupt file) and upload it to storage.to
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

    enum CodingKeys: String, CodingKey {
        case title, url, expiresAt, date
    }
}

/// One element that decodes to nil instead of failing the
/// whole array: a single corrupt/legacy entry in persisted
/// tasks or records must not wipe every other entry.
struct LossyDecodable<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        value = try? container.decode(T.self)
    }
}

extension UploadRecord {
    /// Tolerant: missing/legacy fields default instead of
    /// failing (records with no URL are dropped by the loader).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = String((try c.decodeIfPresent(
            String.self, forKey: .title) ?? "").prefix(512))
        url = String((try c.decodeIfPresent(
            String.self, forKey: .url) ?? "").prefix(8192))
        expiresAt = String((try c.decodeIfPresent(
            String.self, forKey: .expiresAt) ?? "").prefix(64))
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date()
    }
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
    // Re-resolve data for retry: a stored stream link is
    // usually signed and expired by retry time, so the
    // episode page / source identity is kept to obtain a
    // fresh link instead of reusing the dead one.
    var episodePageURL: String? = nil
    var sourceReferer: String? = nil
    var episodeTitle: String? = nil
    var bgmId: Int? = nil
    /// Attempts so far; > 0 means this run is a retry and the
    /// stream must be re-resolved first.
    var attempts: Int? = nil

    enum CodingKeys: String, CodingKey {
        case id, title, stream, referer, state, progress, message
        case url, expiresAt, date, sourceName, showTitle
        case episodeName, episodeNumber, roadName, romajiTitle
        case englishTitle, japaneseTitle, fileName
        case episodePageURL, sourceReferer, episodeTitle, bgmId
        case attempts
    }

    /// Strict identity: is this the same episode from the same
    /// source and road? Empty/missing fields never count as a
    /// match (the old loose matching treated an unknown show
    /// or road as "same", so cancelling could hit another
    /// road's download and de-duplication could merge distinct
    /// episodes). A stream-link match still requires no
    /// contradiction in source/episode.
    func matchesIdentity(sourceName: String, showTitle: String,
                         episodeName: String, episodeNumber: Int,
                         roadName: String, stream: String) -> Bool {
        func known(_ a: String?, _ b: String) -> Bool {
            !(a ?? "").isEmpty && !b.isEmpty
        }
        if !stream.isEmpty, self.stream == stream {
            if known(self.sourceName, sourceName),
               self.sourceName != sourceName { return false }
            if let n = self.episodeNumber, n > 0, episodeNumber > 0,
               n != episodeNumber { return false }
            if known(self.episodeName, episodeName),
               self.episodeName != episodeName { return false }
            return true
        }
        guard known(self.sourceName, sourceName),
              self.sourceName == sourceName,
              known(self.showTitle, showTitle),
              self.showTitle == showTitle,
              (self.roadName ?? "") == roadName
        else { return false }
        if let n = self.episodeNumber, n > 0, episodeNumber > 0 {
            return n == episodeNumber
        }
        return known(self.episodeName, episodeName)
            && self.episodeName == episodeName
    }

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

extension DownloadTask {
    /// Tolerant per-field decode: tasks saved by older builds
    /// (missing newer fields) or with one damaged field still
    /// load with defaults instead of failing the whole list.
    /// Unknown states become .failed, never auto-run.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys, _ cap: Int) throws -> String {
            String((try c.decodeIfPresent(String.self, forKey: key)
                    ?? "").prefix(cap))
        }
        func optText(_ key: CodingKeys, _ cap: Int) throws -> String? {
            let v = try c.decodeIfPresent(String.self, forKey: key)
            return v.map { String($0.prefix(cap)) }
        }
        let rawID = try text(.id, 128)
        id = rawID.isEmpty ? UUID().uuidString : rawID
        title = try text(.title, 512)
        stream = try text(.stream, 8192)
        referer = try text(.referer, 8192)
        state = (try c.decodeIfPresent(String.self, forKey: .state))
            .flatMap(State.init(rawValue:)) ?? .failed
        let rawProgress = try c.decodeIfPresent(
            Double.self, forKey: .progress) ?? 0
        progress = rawProgress.isFinite
            ? min(max(rawProgress, 0), 1) : 0
        message = try text(.message, 512)
        url = try optText(.url, 8192)
        expiresAt = try optText(.expiresAt, 64)
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date()
        sourceName = try optText(.sourceName, 256)
        showTitle = try optText(.showTitle, 512)
        episodeName = try optText(.episodeName, 256)
        episodeNumber = try c.decodeIfPresent(
            Int.self, forKey: .episodeNumber)
        roadName = try optText(.roadName, 256)
        romajiTitle = try optText(.romajiTitle, 512)
        englishTitle = try optText(.englishTitle, 512)
        japaneseTitle = try optText(.japaneseTitle, 512)
        fileName = try optText(.fileName, 512)
        episodePageURL = try optText(.episodePageURL, 8192)
        sourceReferer = try optText(.sourceReferer, 8192)
        episodeTitle = try optText(.episodeTitle, 512)
        bgmId = try c.decodeIfPresent(Int.self, forKey: .bgmId)
        attempts = try c.decodeIfPresent(Int.self, forKey: .attempts)
    }
}

/// Localised strings with no L10n key yet (written Chinese in
/// the interface, like SuzuhanaUIText in Player.swift).
enum UploadUIText {
    static var queueFull: String {
        switch L.lang {
        case .zhHant: return "下載任務已達上限，請待現有任務完成後再加入。"
        case .zhHans: return "下载任务已达上限，请待现有任务完成后再加入。"
        case .en: return "Download queue is full. Wait for current tasks to finish."
        case .ja: return "ダウンロードキューが上限に達しています。現在のタスクの完了をお待ちください。"
        }
    }
}

@MainActor
final class UploadStore: ObservableObject {
    @Published var records: [UploadRecord] = [] { didSet { saveRecords() } }
    @Published var tasks: [DownloadTask] = [] {
        didSet { if !saveSuppressed { saveTasks() } }
    }
    @Published var status = ""
    private var loaded = false
    /// The one task actually executing (queue is serial), with
    /// the generation it started under. An entry stays here
    /// until that task has fully unwound, even after cancel /
    /// retry, so the next job can never start on top of it.
    private var running: [String: (generation: UInt64, task: Task<Void, Never>)] = [:]
    /// Bumped on every cancel / retry / clear. A run whose
    /// generation no longer matches is superseded and must not
    /// touch task state (its late progress / failure / success
    /// would otherwise overwrite the retry that replaced it).
    private var generations: [String: UInt64] = [:]
    /// Progress updates mutate `tasks` (for the UI) without
    /// persisting: rewriting UserDefaults several times a
    /// second also re-rendered the player. Only state
    /// transitions are saved.
    private var saveSuppressed = false
    private var lastProgressAt: [String: Date] = [:]
    private var lastProgressMark: [String: (state: DownloadTask.State, percent: Int)] = [:]
    private var pruneTimer: Timer?
    /// Queue bounds: at most this many active jobs, and only
    /// the newest finished jobs/records are kept, so the
    /// persisted lists cannot grow without limit.
    static let maxActiveTasks = 10
    static let maxKeptTasks = 50
    static let maxKeptRecords = 100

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
        // Per-entry tolerant load: one corrupt/legacy entry is
        // skipped, the rest survive. Duplicate ids (which
        // break list identity and generation tracking) are
        // re-keyed, duplicate record URLs de-duplicated.
        var seenURLs = Set<String>()
        records = Self.loadLossy(UploadRecord.self, key: "uploads")
            .filter { !$0.url.isEmpty && seenURLs.insert($0.url).inserted }
            .prefix(Self.maxKeptRecords).map { $0 }
        var seenIDs = Set<String>()
        tasks = Self.loadLossy(DownloadTask.self, key: "downloadTasks")
            .map { task in
                var t = task
                if !seenIDs.insert(t.id).inserted {
                    t.id = UUID().uuidString
                    seenIDs.insert(t.id)
                }
                // Anything mid-flight when the app exited was
                // interrupted.
                if t.isActive {
                    t.state = .failed
                    t.message = L.t("taskFailed")
                    t.progress = 0
                }
                return t
            }
        loaded = true
        Self.sweepStaleTempFiles()
        pruneExpired()
        // Expiry cleanup also while the app stays open, not
        // only at launch / when the task list is opened.
        pruneTimer = Timer.scheduledTimer(
            withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pruneExpired() }
        }
    }
    private static func loadLossy<T: Decodable>(
        _ type: T.Type, key: String) -> [T] {
        guard let data = UserDefaults.standard.data(forKey: key)
        else { return [] }
        if let v = try? JSONDecoder().decode(
            [LossyDecodable<T>].self, from: data) {
            return v.compactMap(\.value)
        }
        // Wholly unreadable payload: keep a copy instead of
        // silently overwriting it with an empty list.
        let backupKey = key + ".corrupt"
        if UserDefaults.standard.data(forKey: backupKey) == nil {
            UserDefaults.standard.set(data, forKey: backupKey)
        }
        return []
    }
    /// Temp files from a previous launch (killed mid-download,
    /// crash during remux / multipart) are never resumed, so
    /// delete our UUID-named leftovers instead of letting them
    /// accumulate. Runs before any job starts in this launch.
    static func sweepStaleTempFiles() {
        let tmp = FileManager.default.temporaryDirectory
        guard let names = try? FileManager.default
            .contentsOfDirectory(atPath: tmp.path) else { return }
        for name in names where name.hasPrefix(tempPrefix) {
            try? FileManager.default
                .removeItem(at: tmp.appendingPathComponent(name))
        }
    }
    /// Every temp file we create carries this prefix plus a
    /// UUID, so concurrent / retried jobs never share a path
    /// and leftovers are recognisable for the sweep above.
    static let tempPrefix = "suzuhana-"
    static func tempFileURL(extension ext: String) -> URL {
        let safeExt = ext.lowercased().filter { $0.isLetter || $0.isNumber }
        let name = "\(tempPrefix)\(UUID().uuidString)"
            + (safeExt.isEmpty ? "" : ".\(String(safeExt.prefix(8)))")
        return FileManager.default.temporaryDirectory
            .appendingPathComponent(name)
    }
    /// Completed tasks/records past their expiry are deleted
    /// automatically (the storage.to link is dead by then).
    /// Entries whose expiry is missing/unparseable fall back
    /// to age (anonymous links live ~3 days, so a week-old
    /// entry with no readable expiry is certainly dead), and
    /// finished history is trimmed to the newest entries.
    /// Active jobs are never pruned.
    func pruneExpired() {
        let now = Date()
        func expired(_ text: String?, since date: Date) -> Bool {
            if let text, !text.isEmpty,
               let expiry = Self.parseDate(text) {
                return expiry <= now
            }
            return date.addingTimeInterval(7 * 86_400) <= now
        }
        var kept = tasks.filter {
            $0.state != .done || !expired($0.expiresAt, since: $0.date)
        }
        // Trim finished history, newest first (list order),
        // keeping every active job regardless of position.
        var finishedKept = 0
        kept = kept.filter { task in
            if task.isActive { return true }
            finishedKept += 1
            return finishedKept <= Self.maxKeptTasks
        }
        if kept.count != tasks.count {
            let removed = Set(tasks.map(\.id)).subtracting(kept.map(\.id))
            tasks = kept
            for id in removed where running[id] == nil {
                generations[id] = nil
                lastProgressAt[id] = nil
                lastProgressMark[id] = nil
            }
        }
        let keptRecords = records
            .filter { !expired($0.expiresAt, since: $0.date) }
            .prefix(Self.maxKeptRecords).map { $0 }
        if keptRecords.count != records.count { records = keptRecords }
    }
    static func parseDate(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: trimmed) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: trimmed) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["yyyy-MM-dd'T'HH:mm:ss.SSS",
                       "yyyy-MM-dd'T'HH:mm:ss",
                       "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"] {
            f.dateFormat = format
            if let d = f.date(from: trimmed) { return d }
        }
        return nil
    }
    private func bumpGeneration(_ id: String) {
        generations[id] = (generations[id] ?? 0) &+ 1
        lastProgressAt[id] = nil
        lastProgressMark[id] = nil
    }
    private func isCurrent(_ id: String, _ generation: UInt64) -> Bool {
        (generations[id] ?? 0) == generation
    }
    /// Remove a stopped (cancelled/failed/done) task from the
    /// record. A cancelled task may still be unwinding; its
    /// `running` entry is left in place so the queue waits for
    /// it, and the generation bump stops it writing state
    /// for a task that no longer exists.
    func clear(_ id: String) {
        guard let task = tasks.first(where: { $0.id == id }),
              !task.isActive else { return }
        bumpGeneration(id)
        running[id]?.task.cancel()
        tasks.removeAll { $0.id == id }
        if running[id] == nil { generations[id] = nil }
    }
    private func saveRecords() {
        guard loaded, let data = try? JSONEncoder().encode(records) else { return }
        UserDefaults.standard.set(data, forKey: "uploads")
    }
    private func saveTasks() {
        guard loaded else { return }
        // Progress is transient: an interrupted active task is
        // marked failed on relaunch anyway, so never persist
        // a mid-flight percentage.
        let snapshot = tasks.map { task -> DownloadTask in
            var t = task
            if t.isActive || !t.progress.isFinite { t.progress = 0 }
            t.progress = min(max(t.progress, 0), 1)
            return t
        }
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        UserDefaults.standard.set(data, forKey: "downloadTasks")
    }

    @discardableResult
    func enqueue(stream: String, title: String, referer: String,
                 sourceName: String = "", showTitle: String = "",
                 episodeName: String = "", episodeNumber: Int = 0,
                 roadName: String = "", romajiTitle: String = "",
                 englishTitle: String = "", japaneseTitle: String = "",
                 episodePageURL: String = "",
                 sourceReferer: String = "",
                 episodeTitle: String = "", bgmId: Int = 0)
        -> DownloadTask {
        // De-duplicate: the same episode from the same source
        // and road already queued/downloading/uploading is
        // returned as-is instead of downloading twice.
        if let existing = tasks.first(where: {
            $0.isActive && $0.matchesIdentity(
                sourceName: sourceName, showTitle: showTitle,
                episodeName: episodeName,
                episodeNumber: episodeNumber, roadName: roadName,
                stream: stream)
        }) {
            status = "\(L.t("downloadQueued"))：\(existing.displayTitle)"
            return existing
        }
        var task = DownloadTask(title: title, stream: stream, referer: referer)
        task.sourceName = sourceName.isEmpty ? nil : sourceName
        task.showTitle = showTitle.isEmpty ? nil : showTitle
        task.episodeName = episodeName.isEmpty ? nil : episodeName
        task.episodeNumber = episodeNumber > 0 ? episodeNumber : nil
        task.roadName = roadName.isEmpty ? nil : roadName
        task.romajiTitle = romajiTitle.isEmpty ? nil : romajiTitle
        task.englishTitle = englishTitle.isEmpty ? nil : englishTitle
        task.japaneseTitle = japaneseTitle.isEmpty ? nil : japaneseTitle
        task.episodePageURL = episodePageURL.isEmpty
            ? nil : episodePageURL
        task.sourceReferer = sourceReferer.isEmpty ? nil : sourceReferer
        task.episodeTitle = episodeTitle.isEmpty ? nil : episodeTitle
        task.bgmId = bgmId > 0 ? bgmId : nil
        // Queue cap: refuse beyond the active limit instead of
        // accumulating an unbounded backlog. The returned task
        // is not inserted.
        guard activeCount < Self.maxActiveTasks else {
            status = UploadUIText.queueFull
            task.state = .failed
            task.message = UploadUIText.queueFull
            return task
        }
        pruneExpired()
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
        let ext = (filename as NSString).pathExtension
        let file = Self.tempFileURL(extension: ext.isEmpty ? "bin" : ext)
        try data.write(to: file, options: .atomic)
        defer { try? FileManager.default.removeItem(at: file) }
        let record = try await Self.upload(
            file: file, filename: filename,
            contentType: "application/json", title: title)
        records.insert(record, at: 0)
        pruneExpired()
        return record
    }

    func cancel(_ id: String) {
        guard let task = tasks.first(where: { $0.id == id }),
              task.isActive else { return }
        // Invalidate the run first, then cancel it. Do NOT
        // clear `running` or pump here: the old task is still
        // unwinding (network / remux), and starting the next
        // job now let the old task's late writes land on top
        // of it. The completion handler in pump() starts the
        // next job once the old one has actually finished.
        bumpGeneration(id)
        running[id]?.task.cancel()
        update(id) { t in
            if t.isActive {
                t.state = .cancelled
                t.message = L.t("taskCancelled")
            }
        }
        // A queued task has no running entry to unwind.
        if running[id] == nil { pump() }
    }

    func retry(_ id: String) {
        guard let task = tasks.first(where: { $0.id == id }),
              !task.isActive else { return }
        guard activeCount < Self.maxActiveTasks else {
            status = UploadUIText.queueFull
            return
        }
        // Same rule as cancel: if the previous attempt is
        // still unwinding, this retry just queues; pump()
        // is a no-op until the old task finishes, and the
        // generation bump stops the old attempt overwriting
        // the queued state when it finally returns.
        bumpGeneration(id)
        running[id]?.task.cancel()
        update(id) { t in
            t.state = .queued
            t.progress = 0
            t.message = ""
            t.url = nil
            t.expiresAt = nil
            // Marks the next run as a retry: it re-resolves a
            // fresh stream link before downloading.
            t.attempts = (t.attempts ?? 0) + 1
        }
        pump()
    }

    private func update(_ id: String, generation: UInt64? = nil,
                        persist: Bool = true,
                        _ change: (inout DownloadTask) -> Void) {
        if let generation, !isCurrent(id, generation) { return }
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        var copy = tasks
        change(&copy[idx])
        if persist {
            tasks = copy
        } else {
            saveSuppressed = true
            tasks = copy
            saveSuppressed = false
        }
    }

    /// Throttled, non-persisted progress: at most one UI
    /// update per 0.75 s per task and only when the shown
    /// percentage actually changes (phase end always lands).
    private func applyProgress(_ id: String, generation: UInt64,
                               state: DownloadTask.State,
                               fraction: Double, overall: Double,
                               label: String) {
        guard isCurrent(id, generation) else { return }
        let clamped = min(max(fraction, 0), 1)
        let percent = Int((clamped * 100).rounded())
        let now = Date()
        if clamped < 1 {
            // Progress tasks can land out of order; never let
            // an older percentage overwrite a newer one.
            if let mark = lastProgressMark[id], mark.state == state,
               percent <= mark.percent { return }
            if let last = lastProgressAt[id],
               now.timeIntervalSince(last) < 0.75 { return }
        }
        lastProgressAt[id] = now
        lastProgressMark[id] = (state, percent)
        update(id, generation: generation, persist: false) { t in
            guard t.state == state else { return }
            t.progress = min(max(overall, 0), 1)
            t.message = "\(label) \(percent)%"
        }
    }

    /// Run one task at a time so several downloads do not fight
    /// over bandwidth; the rest stay queued with their own rows.
    private func pump() {
        guard running.isEmpty,
              let next = tasks.last(where: { $0.state == .queued }) else { return }
        let id = next.id
        let generation = generations[id] ?? 0
        let job = Task { [weak self] in
            await self?.run(id, generation: generation)
            await MainActor.run { [weak self] in
                guard let self else { return }
                // Only the finishing job clears its own slot;
                // then, and only then, the next job may start.
                if self.running[id]?.generation == generation {
                    self.running[id] = nil
                }
                if !self.tasks.contains(where: { $0.id == id }) {
                    self.generations[id] = nil
                }
                self.lastProgressAt[id] = nil
                self.lastProgressMark[id] = nil
                self.pump()
            }
        }
        running[id] = (generation, job)
    }

    /// Whether a retry has anything to re-resolve from: a
    /// non-media episode page, or source + show identity for
    /// a fresh search of the same road.
    private static func canReresolve(_ task: DownloadTask) -> Bool {
        if let page = task.episodePageURL, !page.isEmpty,
           !Resolver.isMedia(page) { return true }
        return !(task.sourceName ?? "").isEmpty
            && !(task.showTitle ?? "").isEmpty
    }

    /// Fresh stream link for a retry, within one overall
    /// deadline: re-resolve the stored episode page, else
    /// re-search the same source requiring the same road and
    /// the same episode (by name), then resolve that page.
    private func reresolve(_ task: DownloadTask) async
        -> (stream: String, referer: String,
            episodePageURL: String?)? {
        let deadline = Date().addingTimeInterval(60)
        let pageReferer = task.sourceReferer ?? task.referer
        if let page = task.episodePageURL, !page.isEmpty,
           !Resolver.isMedia(page),
           let stream = await Resolver.resolve(
               page, referer: pageReferer) {
            return (stream, pageReferer, page)
        }
        guard Date() < deadline,
              let ruleName = task.sourceName, !ruleName.isEmpty,
              let showTitle = task.showTitle, !showTitle.isEmpty,
              let rule = RuleStore.shared.all.first(
                  where: { $0.name == ruleName })
        else { return nil }
        var keywords: [String] = []
        func addKeyword(_ k: String?) {
            guard let k, !k.isEmpty else { return }
            for v in [TitleVariants.simplified(k), k]
            where !keywords.contains(v) { keywords.append(v) }
        }
        addKeyword(task.episodeTitle)
        for v in TitleVariants.make(
            title: showTitle, name: task.japaneseTitle ?? "") {
            addKeyword(v)
        }
        for keyword in keywords.prefix(6) {
            if Date() >= deadline { return nil }
            let results = await RuleEngine.search(
                rule: rule, keyword: keyword)
            for result in results {
                // Same road only, same episode by name (number
                // only when the name is unknown).
                if let road = task.roadName, !road.isEmpty,
                   result.road != road { continue }
                let episode = (task.episodeName ?? "").isEmpty
                    ? result.episodes.first(
                        where: { $0.number == (task.episodeNumber ?? -1) })
                    : result.episodes.first(
                        where: { $0.name == task.episodeName })
                guard let episode, Date() < deadline,
                      let stream = await Resolver.resolve(
                          episode.url, referer: result.referer)
                else { continue }
                return (stream, result.referer, episode.url)
            }
        }
        return nil
    }

    private func run(_ id: String, generation: UInt64) async {
        guard isCurrent(id, generation),
              let task = tasks.first(where: { $0.id == id }),
              task.state == .queued else { return }
        do {
            update(id, generation: generation) { t in
                t.state = .downloading
                t.progress = 0
                t.message = "\(L.t("downloading")) 0%"
            }
            // Retry: the stored stream link is usually signed
            // and long expired, so obtain a fresh one from the
            // episode page / source first. Only legacy tasks
            // with no re-resolve data fall back to the stored
            // link; if re-resolving was possible but failed,
            // fail honestly instead of downloading a dead link.
            var stream = task.stream
            var referer = task.referer
            if (task.attempts ?? 0) > 0 {
                update(id, generation: generation, persist: false) { t in
                    guard t.state == .downloading else { return }
                    t.message = L.t("resolving")
                }
                if let fresh = await reresolve(task) {
                    if Task.isCancelled || !isCurrent(id, generation) {
                        throw CancellationError()
                    }
                    stream = fresh.stream
                    referer = fresh.referer
                    update(id, generation: generation) { t in
                        t.stream = fresh.stream
                        t.referer = fresh.referer
                        if let page = fresh.episodePageURL {
                            t.episodePageURL = page
                        }
                        t.message = "\(L.t("downloading")) 0%"
                    }
                } else if Self.canReresolve(task) {
                    throw UploadError.message(L.t("resolveFail"))
                }
            }
            let (file, filename, contentType) = try await Self.download(
                stream: stream, title: task.fileBaseName,
                referer: referer,
                onConverting: { [weak self] in
                    Task { @MainActor in
                        self?.update(id, generation: generation,
                                     persist: false) { t in
                            guard t.state == .downloading else { return }
                            t.message = L.t("convertingMp4")
                        }
                    }
                }
            ) { [weak self] fraction in
                Task { @MainActor in
                    self?.applyProgress(
                        id, generation: generation, state: .downloading,
                        fraction: fraction, overall: fraction * 0.5,
                        label: L.t("downloading"))
                }
            }
            defer { try? FileManager.default.removeItem(at: file) }
            // Cancelled or superseded by retry while downloading:
            // stop here; the catch below is generation-guarded
            // and will not overwrite the newer state.
            if Task.isCancelled || !isCurrent(id, generation) {
                throw CancellationError()
            }
            update(id, generation: generation) { t in
                t.state = .uploading
                t.progress = 0.5
                t.message = "\(L.t("uploading")) 0%"
            }
            let record = try await Self.upload(
                file: file, filename: filename,
                contentType: contentType, title: task.title) { [weak self] fraction in
                Task { @MainActor in
                    self?.applyProgress(
                        id, generation: generation, state: .uploading,
                        fraction: fraction,
                        overall: 0.5 + fraction * 0.5,
                        label: L.t("uploading"))
                }
            }
            if Task.isCancelled || !isCurrent(id, generation) {
                throw CancellationError()
            }
            records.insert(record, at: 0)
            update(id, generation: generation) { t in
                t.state = .done
                t.progress = 1
                t.fileName = filename
                t.url = record.url
                t.expiresAt = record.expiresAt
                t.message = L.t("taskDone")
            }
            status = L.t("uploadDone")
            pruneExpired()
        } catch is CancellationError {
            update(id, generation: generation) { t in
                if t.isActive {
                    t.state = .cancelled
                    t.message = L.t("taskCancelled")
                }
            }
        } catch {
            guard isCurrent(id, generation) else { return }
            if Task.isCancelled {
                update(id, generation: generation) { t in
                    if t.isActive {
                        t.state = .cancelled
                        t.message = L.t("taskCancelled")
                    }
                }
            } else {
                update(id, generation: generation) { t in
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

    /// One HLS media segment, optionally a byte range of a
    /// larger resource (`#EXT-X-BYTERANGE`).
    struct HLSSegment {
        let url: String
        let byteRange: (offset: Int64, length: Int64)?
    }
    /// fMP4 initialisation segment (`#EXT-X-MAP`).
    struct HLSMap {
        let url: String
        let byteRange: (offset: Int64, length: Int64)?
        func same(as other: HLSMap) -> Bool {
            url == other.url
                && byteRange?.offset == other.byteRange?.offset
                && byteRange?.length == other.byteRange?.length
        }
    }

    static func download(stream: String, title: String, referer: String,
                         onConverting: @escaping () -> Void = {},
                         progress: @escaping (Double) -> Void) async throws
        -> (URL, String, String) {
        var safeTitle = title.components(
                separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        if safeTitle.isEmpty { safeTitle = "episode" }
        safeTitle = String(safeTitle.prefix(180))
        var headers: [String: String] = [:]
        let cleanReferer = referer.components(
            separatedBy: CharacterSet(charactersIn: "\r\n")).joined()
        if !cleanReferer.isEmpty { headers["Referer"] = cleanReferer }

        if stream.lowercased().contains(".m3u8") {
            return try await downloadHLS(
                stream: stream, safeTitle: safeTitle,
                headers: headers, onConverting: onConverting,
                progress: progress)
        }

        let rawExt = URL(string: stream)?.pathExtension.lowercased() ?? ""
        let ext = rawExt.filter { $0.isLetter || $0.isNumber }
        let fileExt = (ext.isEmpty || ext.count > 8) ? "mp4" : ext
        let out = tempFileURL(extension: fileExt)
        do {
            try await downloadToFile(stream, headers: headers,
                                     destination: out, progress: progress)
            progress(1)
            if fileExt != "mp4" {
                onConverting()
                if let mp4 = await remuxToMP4(out) {
                    try? FileManager.default.removeItem(at: out)
                    return (mp4, "\(safeTitle).mp4", "video/mp4")
                }
                if Task.isCancelled { throw CancellationError() }
            }
            return (out, "\(safeTitle).\(fileExt)",
                    contentType(forExtension: fileExt))
        } catch {
            // Never leave a partial / corrupt file behind.
            try? FileManager.default.removeItem(at: out)
            throw error
        }
    }

    static func contentType(forExtension ext: String) -> String {
        switch ext {
        case "mp4", "m4v": return "video/mp4"
        case "mkv": return "video/x-matroska"
        case "ts", "m2ts": return "video/mp2t"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "avi": return "video/x-msvideo"
        case "flv": return "video/x-flv"
        default: return "application/octet-stream"
        }
    }

    /// HLS VOD download, streamed segment-by-segment to disk
    /// (never a whole episode in RAM). Anything we cannot
    /// merge faithfully fails explicitly instead of producing
    /// a corrupt file:
    ///  - encrypted segments (EXT-X-KEY other than METHOD=NONE)
    ///  - live playlists (no EXT-X-ENDLIST)
    ///  - separate audio rendition (variant AUDIO= group)
    ///  - more than one distinct fMP4 init segment (EXT-X-MAP)
    ///  - byte ranges the server will not honour with 206
    /// A single EXT-X-MAP init segment is written first, then
    /// the fMP4 fragments in order, which is a valid
    /// fragmented MP4. Byte-range segments are fetched with a
    /// Range request and verified (206 + Content-Range + size).
    static func downloadHLS(stream: String, safeTitle: String,
                            headers: [String: String],
                            onConverting: @escaping () -> Void,
                            progress: @escaping (Double) -> Void)
        async throws -> (URL, String, String) {
        var playlistURL = stream
        var playlist = try await fetchText(playlistURL, headers: headers)
        // A session key declared in the master playlist may
        // not be repeated in the media playlist.
        for rawLine in playlist.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-SESSION-KEY") {
                let attrs = parseAttributes(
                    String(line.drop(while: { $0 != ":" }).dropFirst()))
                if (attrs["METHOD"] ?? "").uppercased() != "NONE" {
                    throw UploadError.message(
                        "串流有加密（EXT-X-SESSION-KEY），無法合併下載")
                }
            }
        }
        if let variant = try parseMasterPlaylist(playlist, base: playlistURL) {
            if variant.hasSeparateAudio {
                throw UploadError.message(
                    "此串流的音訊為獨立串流（AUDIO 群組），暫不支援合併下載，以免產生無聲檔案")
            }
            playlistURL = variant.url
            playlist = try await fetchText(playlistURL, headers: headers)
            if playlist.contains("#EXT-X-STREAM-INF") {
                throw UploadError.message("播放清單巢狀過深，無法下載")
            }
        }
        let (segments, map) = try parseMediaPlaylist(playlist,
                                                     base: playlistURL)
        let isFMP4 = map != nil
        let out = tempFileURL(extension: isFMP4 ? "mp4" : "ts")
        do {
            FileManager.default.createFile(atPath: out.path, contents: nil)
            let handle = try FileHandle(forWritingTo: out)
            do {
                let units = Double(segments.count + (isFMP4 ? 1 : 0))
                var unit = 0
                if let map {
                    try await fetchAndAppend(
                        url: map.url, byteRange: map.byteRange,
                        headers: headers, to: handle) { fraction in
                        progress(fraction / units)
                    }
                    unit += 1
                    progress(Double(unit) / units)
                }
                for segment in segments {
                    if Task.isCancelled { throw CancellationError() }
                    let base = Double(unit)
                    try await fetchAndAppend(
                        url: segment.url, byteRange: segment.byteRange,
                        headers: headers, to: handle) { fraction in
                        progress((base + fraction) / units)
                    }
                    unit += 1
                    progress(Double(unit) / units)
                }
                try handle.synchronize()
            } catch {
                try? handle.close()
                throw error
            }
            try handle.close()
            guard fileSize(out) > 0 else {
                throw UploadError.message("下載結果是空的")
            }
            let head = try readHead(out, count: 16)
            let isFTYP = head.count >= 8
                && Array(head[4..<8]) == Array("ftyp".utf8)
            if isFMP4 {
                guard isFTYP else {
                    throw UploadError.message(
                        "fMP4 初始化分片格式不符，已取消下載以免產生損壞檔案")
                }
                return (out, "\(safeTitle).mp4", "video/mp4")
            }
            if isFTYP {
                // Concatenating whole MP4 files is corrupt;
                // a single one is just an MP4.
                guard segments.count == 1 else {
                    throw UploadError.message(
                        "分片為完整 MP4 而非串流分片，合併會損壞檔案，已取消下載")
                }
                return (out, "\(safeTitle).mp4", "video/mp4")
            }
            // Remux TS -> MP4 (passthrough, no re-encode) before
            // upload. MKV muxing is not available on tvOS, so MP4
            // is the target; if remux fails keep a genuine .ts.
            onConverting()
            if let mp4 = await remuxToMP4(out) {
                try? FileManager.default.removeItem(at: out)
                return (mp4, "\(safeTitle).mp4", "video/mp4")
            }
            if Task.isCancelled { throw CancellationError() }
            guard head.first == 0x47 else {
                throw UploadError.message(
                    "分片格式不支援（非 TS / fMP4），已取消下載以免產生損壞檔案")
            }
            return (out, "\(safeTitle).ts", "video/mp2t")
        } catch {
            try? FileManager.default.removeItem(at: out)
            throw error
        }
    }

    /// Download one segment to a UUID temp file, then append
    /// it to the output in bounded chunks. Peak extra memory
    /// is one chunk, however large the segment / episode is.
    static func fetchAndAppend(url: String,
                               byteRange: (offset: Int64, length: Int64)?,
                               headers: [String: String],
                               to handle: FileHandle,
                               progress: @escaping (Double) -> Void)
        async throws {
        let part = tempFileURL(extension: "part")
        defer { try? FileManager.default.removeItem(at: part) }
        try await downloadToFile(url, headers: headers, destination: part,
                                 byteRange: byteRange, progress: progress)
        try appendFile(part, to: handle)
    }

    static func appendFile(_ source: URL, to handle: FileHandle) throws {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        while true {
            if Task.isCancelled { throw CancellationError() }
            guard let chunk = try reader.read(upToCount: 1 << 20),
                  !chunk.isEmpty else { break }
            try handle.write(contentsOf: chunk)
        }
    }

    static func fileSize(_ url: URL) -> Int64 {
        let attrs = try? FileManager.default
            .attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func readHead(_ url: URL, count: Int) throws -> [UInt8] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: count) ?? Data()
        return [UInt8](data)
    }

    /// Highest-bandwidth variant of a master playlist, or nil
    /// when this is already a media playlist.
    static func parseMasterPlaylist(_ playlist: String, base: String)
        throws -> (url: String, hasSeparateAudio: Bool)? {
        let lines = playlist.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var best: (bandwidth: Int64, url: String, audio: Bool)?
        var pending: [String: String]?
        var sawVariant = false
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                sawVariant = true
                pending = parseAttributes(
                    String(line.dropFirst("#EXT-X-STREAM-INF".count)))
            } else if line.isEmpty || line.hasPrefix("#") {
                continue
            } else if let attrs = pending {
                pending = nil
                let bandwidth = Int64(attrs["BANDWIDTH"] ?? "") ?? 0
                let audio = attrs["AUDIO"] != nil
                if best == nil || bandwidth >= best!.bandwidth {
                    best = (bandwidth, absolute(line, base: base), audio)
                }
            }
        }
        guard sawVariant else { return nil }
        guard let best else {
            throw UploadError.message("主播放清單內沒有可用串流")
        }
        return (best.url, best.audio)
    }

    static func parseMediaPlaylist(_ playlist: String, base: String)
        throws -> (segments: [HLSSegment], map: HLSMap?) {
        var segments: [HLSSegment] = []
        var map: HLSMap?
        var pendingRange: (length: Int64, offset: Int64?)?
        var lastRangeEnd: Int64?
        var lastSegmentURL: String?
        var ended = false
        for rawLine in playlist.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-KEY")
                || line.hasPrefix("#EXT-X-SESSION-KEY") {
                let attrs = parseAttributes(
                    String(line.drop(while: { $0 != ":" }).dropFirst()))
                let method = (attrs["METHOD"] ?? "").uppercased()
                if method != "NONE" {
                    throw UploadError.message(
                        "串流有加密（EXT-X-KEY），無法合併下載")
                }
            } else if line.hasPrefix("#EXT-X-MAP") {
                let attrs = parseAttributes(
                    String(line.drop(while: { $0 != ":" }).dropFirst()))
                guard let uri = attrs["URI"], !uri.isEmpty else {
                    throw UploadError.message(
                        "fMP4 初始化分片（EXT-X-MAP）缺少 URI，無法下載")
                }
                var range: (offset: Int64, length: Int64)?
                if let text = attrs["BYTERANGE"] {
                    guard let parsed = parseByteRange(text),
                          let offset = parsed.offset else {
                        throw UploadError.message(
                            "fMP4 初始化分片 byte-range 無效，無法下載")
                    }
                    range = (offset, parsed.length)
                }
                let candidate = HLSMap(url: absolute(uri, base: base),
                                       byteRange: range)
                if let existing = map {
                    guard existing.same(as: candidate) else {
                        throw UploadError.message(
                            "串流中途更換 fMP4 初始化分片，暫不支援合併下載，以免產生損壞檔案")
                    }
                } else {
                    guard segments.isEmpty else {
                        throw UploadError.message(
                            "fMP4 初始化分片出現在分片之後，無法合併下載")
                    }
                    map = candidate
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE") {
                let text = String(line.drop(while: { $0 != ":" }).dropFirst())
                    .trimmingCharacters(in: .whitespaces)
                guard let parsed = parseByteRange(text) else {
                    throw UploadError.message("分片 byte-range 無效，無法下載")
                }
                pendingRange = parsed
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                ended = true
            } else if line.hasPrefix("#") {
                continue
            } else {
                let url = absolute(line, base: base)
                var range: (offset: Int64, length: Int64)?
                if let pending = pendingRange {
                    pendingRange = nil
                    // Offset omitted means "right after the
                    // previous range of the same resource".
                    let offset = pending.offset
                        ?? (url == lastSegmentURL ? lastRangeEnd : nil)
                    guard let offset else {
                        throw UploadError.message(
                            "分片 byte-range 缺少偏移量，無法下載")
                    }
                    range = (offset, pending.length)
                    lastRangeEnd = offset + pending.length
                } else {
                    lastRangeEnd = nil
                }
                lastSegmentURL = url
                segments.append(HLSSegment(url: url, byteRange: range))
                guard segments.count <= 20_000 else {
                    throw UploadError.message("分片數量異常，無法下載")
                }
            }
        }
        guard !segments.isEmpty else {
            throw UploadError.message("m3u8 內沒有分片")
        }
        guard ended else {
            throw UploadError.message(
                "播放清單未有 EXT-X-ENDLIST（可能為直播串流），無法完整下載")
        }
        return (segments, map)
    }

    /// `length[@offset]`, both non-negative, length positive.
    static func parseByteRange(_ text: String)
        -> (length: Int64, offset: Int64?)? {
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2,
              let length = Int64(parts[0]), length > 0,
              length <= (Int64.max / 2) else { return nil }
        if parts.count == 2 {
            guard let offset = Int64(parts[1]), offset >= 0,
                  offset <= Int64.max - length else { return nil }
            return (length, offset)
        }
        return (length, nil)
    }

    /// HLS attribute list: `KEY=value,KEY="quoted,value"`.
    static func parseAttributes(_ text: String) -> [String: String] {
        var attrs: [String: String] = [:]
        var rest = Substring(text)
        if rest.hasPrefix(":") { rest = rest.dropFirst() }
        while !rest.isEmpty {
            rest = rest.drop(while: { $0 == "," || $0 == " " })
            guard let eq = rest.firstIndex(of: "=") else { break }
            let key = String(rest[..<eq])
                .trimmingCharacters(in: .whitespaces).uppercased()
            rest = rest[rest.index(after: eq)...]
            let value: String
            if rest.hasPrefix("\"") {
                rest = rest.dropFirst()
                if let end = rest.firstIndex(of: "\"") {
                    value = String(rest[..<end])
                    rest = rest[rest.index(after: end)...]
                } else {
                    value = String(rest)
                    rest = ""
                }
            } else if let comma = rest.firstIndex(of: ",") {
                value = String(rest[..<comma])
                rest = rest[comma...]
            } else {
                value = String(rest)
                rest = ""
            }
            if !key.isEmpty { attrs[key] = value }
        }
        return attrs
    }

    /// Passthrough remux to MP4 via AVAssetExportSession.
    /// Returns nil when the codecs/container cannot be muxed
    /// into MP4 on tvOS (caller keeps the original file).
    /// Cancellation cancels the export instead of letting it
    /// run to completion behind a cancelled job.
    static func remuxToMP4(_ file: URL) async -> URL? {
        if Task.isCancelled { return nil }
        let asset = AVURLAsset(url: file)
        guard let session = AVAssetExportSession(
                asset: asset, presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mp4) else { return nil }
        let out = tempFileURL(extension: "mp4")
        session.outputURL = out
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        await withTaskCancellationHandler {
            await withCheckedContinuation {
                (cont: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { cont.resume() }
            }
        } onCancel: {
            session.cancelExport()
        }
        guard !Task.isCancelled, session.status == .completed,
              fileSize(out) > 0 else {
            try? FileManager.default.removeItem(at: out)
            return nil
        }
        return out
    }

    static func absolute(_ href: String, base: String) -> String {
        let trimmed = href.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return trimmed
        }
        if let resolved = URL(string: trimmed,
                              relativeTo: URL(string: base))?.absoluteString {
            return resolved
        }
        let encoded = trimmed.addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed) ?? trimmed
        return URL(string: encoded,
                   relativeTo: URL(string: base))?.absoluteString ?? trimmed
    }

    static func fetchText(_ url: String, headers: [String: String])
        async throws -> String {
        let file = tempFileURL(extension: "m3u8")
        defer { try? FileManager.default.removeItem(at: file) }
        // Playlists are small; cap them so a mislabelled video
        // URL cannot be read whole into memory as "text".
        try await downloadToFile(url, headers: headers, destination: file,
                                 maxBytes: 8 << 20)
        let data = try Data(contentsOf: file)
        guard var text = String(data: data, encoding: .utf8) else {
            throw UploadError.message("播放清單不是文字")
        }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    /// Stream a URL to `destination` on disk. The response
    /// body is never held in RAM: URLSession writes it to its
    /// own temp file, which is then moved into place.
    /// HTTP status is checked before the file is kept, a
    /// byte-range response must be a verified 206, and any
    /// failure removes the destination so no partial file
    /// can be mistaken for a finished download.
    static func downloadToFile(_ url: String, headers: [String: String],
                               destination: URL,
                               byteRange: (offset: Int64, length: Int64)? = nil,
                               maxBytes: Int64? = nil,
                               progress: ((Double) -> Void)? = nil)
        async throws {
        guard let u = URL(string: url),
              let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              u.host != nil else {
            throw UploadError.message("URL 無效")
        }
        var req = URLRequest(url: u, timeoutInterval: 3600)
        req.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let byteRange {
            guard byteRange.length > 0, byteRange.offset >= 0,
                  byteRange.offset <= Int64.max - byteRange.length else {
                throw UploadError.message("byte-range 無效")
            }
            let end = byteRange.offset + byteRange.length - 1
            req.setValue("bytes=\(byteRange.offset)-\(end)",
                         forHTTPHeaderField: "Range")
        }
        let delegate = TransferProgressDelegate()
        delegate.onDownload = progress
        delegate.maxDownloadBytes = maxBytes
        let session = URLSession(configuration: .default, delegate: delegate,
                                 delegateQueue: nil)
        // Always invalidate: a leaked session keeps its
        // delegate (and progress closures) alive indefinitely.
        defer { session.invalidateAndCancel() }
        do {
            let (location, resp) = try await session.download(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw UploadError.message("伺服器回應無效")
            }
            if let byteRange {
                let end = byteRange.offset + byteRange.length - 1
                let contentRange = http.value(
                    forHTTPHeaderField: "Content-Range") ?? ""
                guard http.statusCode == 206,
                      contentRange.lowercased().hasPrefix(
                        "bytes \(byteRange.offset)-\(end)/") else {
                    throw UploadError.message(
                        "伺服器不支援 byte-range（HTTP \(http.statusCode)），已取消下載以免產生損壞檔案")
                }
            } else {
                guard (200..<300).contains(http.statusCode) else {
                    throw UploadError.message("HTTP \(http.statusCode)")
                }
            }
            try? FileManager.default.removeItem(at: destination)
            do {
                try FileManager.default.moveItem(at: location,
                                                 to: destination)
            } catch {
                // Different volume: copy in bounded chunks.
                FileManager.default.createFile(atPath: destination.path,
                                               contents: nil)
                let handle = try FileHandle(forWritingTo: destination)
                do {
                    try appendFile(location, to: handle)
                    try handle.close()
                } catch {
                    try? handle.close()
                    throw error
                }
                try? FileManager.default.removeItem(at: location)
            }
            let size = fileSize(destination)
            guard size > 0 else {
                throw UploadError.message("下載結果是空的")
            }
            if let byteRange, size != byteRange.length {
                throw UploadError.message(
                    "byte-range 大小不符（預期 \(byteRange.length)，實際 \(size)），已取消下載")
            }
            if let maxBytes, size > maxBytes {
                throw UploadError.message("回應過大，已取消下載")
            }
            progress?(1)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            if Task.isCancelled { throw CancellationError() }
            if let rejection = delegate.rejection {
                throw UploadError.message(rejection)
            }
            throw error
        }
    }

    // MARK: storage.to anonymous upload

    /// storage.to visitor identity, kept in the Keychain
    /// (it identifies this device's anonymous uploads, like
    /// the other tokens in the app). A token previously kept
    /// in UserDefaults is migrated, preserving identity, and
    /// the defaults copy removed once the Keychain holds it.
    /// Cached in memory so a Keychain write failure cannot
    /// mint a different identity on every request.
    private static let visitorTokenLock = NSLock()
    private static var cachedVisitorToken: String?
    static var visitorToken: String {
        visitorTokenLock.lock()
        defer { visitorTokenLock.unlock() }
        if let cachedVisitorToken { return cachedVisitorToken }
        let service = "com.suzuhana.tv.storage"
        let account = "visitorToken"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        var item: CFTypeRef?
        var readQuery = query
        readQuery[kSecReturnData as String] = true
        readQuery[kSecMatchLimit as String] = kSecMatchLimitOne
        if SecItemCopyMatching(readQuery as CFDictionary, &item)
            == errSecSuccess,
           let data = item as? Data,
           let token = String(data: data, encoding: .utf8),
           !token.isEmpty {
            cachedVisitorToken = token
            UserDefaults.standard.removeObject(
                forKey: "storageVisitorToken")
            return token
        }
        let legacy = UserDefaults.standard.string(
            forKey: "storageVisitorToken")
        let token = (legacy?.isEmpty == false)
            ? legacy! : UUID().uuidString
        if let data = token.data(using: .utf8) {
            var attrs = query
            attrs[kSecValueData as String] = data
            let added = SecItemAdd(attrs as CFDictionary, nil)
            let stored = added == errSecSuccess
                || (added == errSecDuplicateItem
                    && SecItemUpdate(
                        query as CFDictionary,
                        [kSecValueData as String: data]
                            as CFDictionary) == errSecSuccess)
            if stored {
                UserDefaults.standard.removeObject(
                    forKey: "storageVisitorToken")
            }
        }
        cachedVisitorToken = token
        return token
    }

    static func apiJSON(_ path: String, body: [String: Any]) async throws -> [String: Any] {
        guard path.hasPrefix("/"), !path.contains(".."),
              let url = URL(string: "https://storage.to/api\(path)") else {
            throw UploadError.message("storage.to 路徑無效")
        }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(visitorToken, forHTTPHeaderField: "X-Visitor-Token")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        guard data.count <= 4 << 20 else {
            throw UploadError.message("storage.to 回應過大")
        }
        guard let http = resp as? HTTPURLResponse else {
            throw UploadError.message("storage.to 回應無效")
        }
        let obj = (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any]
        if !(200..<300).contains(http.statusCode) {
            let raw = obj?["error"] as? String ?? ""
            let message = String(raw.components(
                separatedBy: CharacterSet(charactersIn: "\r\n"))
                .joined(separator: " ").prefix(200))
            throw UploadError.message(message.isEmpty
                ? "storage.to HTTP \(http.statusCode)" : message)
        }
        if let obj { return obj }
        // A 2xx with an empty body is fine (complete-multipart);
        // a 2xx with a non-object body is a broken response.
        if data.isEmpty { return [:] }
        throw UploadError.message("storage.to 回應格式無效")
    }

    /// Server-supplied URLs must be plain https with a host
    /// before we PUT episode data to them.
    static func validatedHTTPSURL(_ text: String?) -> URL? {
        guard let text, text.count <= 8192,
              let url = URL(string: text),
              url.scheme?.lowercased() == "https",
              url.host != nil else { return nil }
        return url
    }

    /// Integral JSON number within a sane range, or nil.
    /// (NSNumber.intValue silently truncates 1.5 and wraps
    /// out-of-range values, which is how a bogus total_parts
    /// could reach a `1...totalParts` range and crash.)
    static func jsonInt64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber {
            let d = number.doubleValue
            guard d.isFinite, d.rounded() == d,
                  abs(d) <= 9_007_199_254_740_992 else { return nil }
            return Int64(d)
        }
        if let text = value as? String { return Int64(text) }
        return nil
    }

    static func upload(file: URL, filename: String, contentType: String,
                       title: String,
                       progress: @escaping (Double) -> Void = { _ in })
        async throws -> UploadRecord {
        let size = fileSize(file)
        guard size > 0 else { throw UploadError.message("檔案是空的") }
        let cleanName = String(filename.components(
                separatedBy: CharacterSet(charactersIn: "/\\\r\n"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces).prefix(255))
        guard !cleanName.isEmpty else {
            throw UploadError.message("檔案名稱無效")
        }
        let cleanType = contentType.trimmingCharacters(in: .whitespaces)
        let safeType = (!cleanType.isEmpty && cleanType.count <= 128
            && cleanType.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0)
                    || "/-.+".unicodeScalars.contains($0)
            }) ? cleanType : "application/octet-stream"
        let initResp = try await apiJSON("/upload/init", body: [
            "filename": cleanName, "content_type": safeType,
            "size": NSNumber(value: size),
        ])
        guard let r2Key = initResp["r2_key"] as? String,
              !r2Key.isEmpty, r2Key.count <= 1024,
              !r2Key.contains("\r"), !r2Key.contains("\n") else {
            throw UploadError.message("storage.to init 沒有 r2_key")
        }
        if (initResp["type"] as? String) == "multipart" {
            try await uploadMultipart(file: file, fileSize: size,
                                      initResp: initResp, progress: progress)
        } else if let url = validatedHTTPSURL(
                    initResp["upload_url"] as? String) {
            var req = URLRequest(url: url, timeoutInterval: 3600)
            req.httpMethod = "PUT"
            req.setValue(safeType, forHTTPHeaderField: "Content-Type")
            let delegate = TransferProgressDelegate()
            delegate.onUpload = progress
            let session = URLSession(configuration: .default, delegate: delegate,
                                     delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            do {
                let (_, resp) = try await session.upload(for: req,
                                                         fromFile: file)
                guard let http = resp as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode) else {
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    throw UploadError.message("PUT HTTP \(code)")
                }
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if let rejection = delegate.rejection {
                    throw UploadError.message(rejection)
                }
                throw error
            }
            progress(1)
        } else {
            throw UploadError.message("storage.to init 回應不完整")
        }
        if Task.isCancelled { throw CancellationError() }
        let confirm = try await apiJSON("/upload/confirm", body: [
            "filename": cleanName, "size": NSNumber(value: size),
            "content_type": safeType, "r2_key": r2Key,
        ])
        guard let fileObj = confirm["file"] as? [String: Any],
              let url = validatedHTTPSURL(fileObj["url"] as? String) else {
            throw UploadError.message("storage.to confirm 沒有連結")
        }
        let expires = fileObj["expires_at"] as? String ?? ""
        return UploadRecord(title: title, url: url.absoluteString,
                            expiresAt: String(expires.prefix(64)),
                            date: Date())
    }

    /// Multipart upload. Every server parameter is validated
    /// before use: total_parts = 0 / negative previously
    /// crashed on `1...totalParts`, a bogus part_size could
    /// allocate gigabytes, and a part count inconsistent with
    /// the file size would silently truncate the upload.
    /// Each part is sliced to a UUID temp file in bounded
    /// chunks and PUT from disk, so no part is held in RAM.
    /// (No abort endpoint is documented, so a cancelled /
    /// failed multipart leaves an orphan server-side upload
    /// for storage.to to expire.)
    static func uploadMultipart(file: URL, fileSize size: Int64,
                                initResp: [String: Any],
                                progress: @escaping (Double) -> Void = { _ in })
        async throws {
        guard let uploadId = initResp["upload_id"] as? String,
              !uploadId.isEmpty, uploadId.count <= 512,
              let partSize = jsonInt64(initResp["part_size"]),
              partSize > 0, partSize <= 5 << 30,
              let totalParts64 = jsonInt64(initResp["total_parts"]),
              totalParts64 >= 1, totalParts64 <= 10_000
        else { throw UploadError.message("multipart 資料不完整") }
        let expectedParts = (size + partSize - 1) / partSize
        guard totalParts64 == expectedParts else {
            throw UploadError.message(
                "multipart 參數與檔案大小不符（\(totalParts64) 部分，每部分 \(partSize) bytes，檔案 \(size) bytes），已取消上傳")
        }
        let totalParts = Int(totalParts64)
        var urls: [Int: URL] = [:]
        if let initial = initResp["initial_urls"] {
            guard let dict = initial as? [String: Any] else {
                throw UploadError.message("multipart 連結格式無效")
            }
            for (key, value) in dict {
                guard let n = Int(key), (1...totalParts).contains(n),
                      let url = validatedHTTPSURL(value as? String) else {
                    throw UploadError.message("multipart 連結格式無效")
                }
                urls[n] = url
            }
        }
        let missing = (1...totalParts).filter { urls[$0] == nil }
        for batchStart in stride(from: 0, to: missing.count, by: 100) {
            if Task.isCancelled { throw CancellationError() }
            let batch = Array(missing[batchStart
                ..< min(batchStart + 100, missing.count)])
            let resp = try await apiJSON("/upload/parts", body: [
                "upload_id": uploadId, "part_numbers": batch,
            ])
            guard let entries = resp["part_urls"] as? [[String: Any]] else {
                throw UploadError.message("multipart 連結回應無效")
            }
            for entry in entries {
                guard let n64 = jsonInt64(entry["partNumber"]),
                      n64 >= 1, n64 <= totalParts64,
                      let url = validatedHTTPSURL(entry["url"] as? String)
                else {
                    throw UploadError.message("multipart 連結回應無效")
                }
                urls[Int(n64)] = url
            }
        }
        guard urls.count == totalParts else {
            let firstMissing = (1...totalParts).first { urls[$0] == nil } ?? 0
            throw UploadError.message("沒有第 \(firstMissing) 部分上傳連結")
        }
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var parts: [[String: Any]] = []
        parts.reserveCapacity(totalParts)
        for part in 1...totalParts {
            if Task.isCancelled { throw CancellationError() }
            guard let url = urls[part] else {
                throw UploadError.message("沒有第 \(part) 部分上傳連結")
            }
            let offset = Int64(part - 1) * partSize
            let length = min(partSize, size - offset)
            guard length > 0 else {
                throw UploadError.message("multipart 參數與檔案大小不符")
            }
            let slice = tempFileURL(extension: "part")
            defer { try? FileManager.default.removeItem(at: slice) }
            try copyRange(reader, offset: offset, length: length, to: slice)
            var req = URLRequest(url: url, timeoutInterval: 3600)
            req.httpMethod = "PUT"
            let delegate = TransferProgressDelegate()
            delegate.onUpload = { fraction in
                progress((Double(offset) + fraction * Double(length))
                         / Double(size))
            }
            let session = URLSession(configuration: .default, delegate: delegate,
                                     delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let etag: String
            do {
                let (_, resp) = try await session.upload(for: req,
                                                         fromFile: slice)
                guard let http = resp as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      let value = http.value(forHTTPHeaderField: "ETag"),
                      !value.isEmpty, value.count <= 256 else {
                    throw UploadError.message("multipart 第 \(part) 部分失敗")
                }
                etag = value
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if let rejection = delegate.rejection {
                    throw UploadError.message(rejection)
                }
                throw error
            }
            progress(Double(offset + length) / Double(size))
            parts.append(["partNumber": part, "etag": etag])
        }
        guard parts.count == totalParts else {
            throw UploadError.message("multipart 部分數量不符")
        }
        _ = try await apiJSON("/upload/complete-multipart", body: [
            "upload_id": uploadId, "parts": parts,
        ])
    }

    /// Copy exactly `length` bytes starting at `offset` to a
    /// new file, in bounded chunks.
    static func copyRange(_ reader: FileHandle, offset: Int64,
                          length: Int64, to destination: URL) throws {
        try reader.seek(toOffset: UInt64(offset))
        FileManager.default.createFile(atPath: destination.path,
                                       contents: nil)
        let writer = try FileHandle(forWritingTo: destination)
        do {
            var remaining = length
            while remaining > 0 {
                if Task.isCancelled { throw CancellationError() }
                let wanted = Int(min(Int64(1 << 20), remaining))
                guard let chunk = try reader.read(upToCount: wanted),
                      !chunk.isEmpty else {
                    throw UploadError.message("讀取檔案時提早結束")
                }
                try writer.write(contentsOf: chunk)
                remaining -= Int64(chunk.count)
            }
            try writer.close()
        } catch {
            try? writer.close()
            throw error
        }
        guard fileSize(destination) == length else {
            throw UploadError.message("multipart 切片大小不符")
        }
    }
}

/// Byte-level transfer progress for download/upload
/// percentages, throttled at the source so a fast transfer
/// cannot flood the main actor with progress tasks.
/// Callbacks arrive on the session's serial delegate queue;
/// shared state is lock-protected because `rejection` is
/// read from the awaiting task after cancellation.
final class TransferProgressDelegate: NSObject, URLSessionTaskDelegate,
                                      URLSessionDownloadDelegate {
    var onDownload: ((Double) -> Void)?
    var onUpload: ((Double) -> Void)?
    /// Hard cap for downloads (playlists); exceeding it
    /// cancels the transfer instead of filling the disk.
    var maxDownloadBytes: Int64?
    private let lock = NSLock()
    private var _rejection: String?
    private var lastFire = Date.distantPast
    private var lastPercent = -1
    var rejection: String? {
        lock.lock()
        defer { lock.unlock() }
        return _rejection
    }
    private func reject(_ message: String) {
        lock.lock()
        if _rejection == nil { _rejection = message }
        lock.unlock()
    }
    /// True at most every 0.25 s and only on a percent change.
    private func shouldFire(fraction: Double) -> Bool {
        let percent = Int((min(max(fraction, 0), 1) * 100).rounded())
        let now = Date()
        lock.lock()
        defer { lock.unlock() }
        if percent == lastPercent
            || now.timeIntervalSince(lastFire) < 0.25 { return false }
        lastPercent = percent
        lastFire = now
        return true
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            reject("HTTP \(http.statusCode)")
            completionHandler(.cancel)
            return
        }
        if dataTask is URLSessionDownloadTask {
            let expected = response.expectedContentLength
            if let maxDownloadBytes, expected > maxDownloadBytes {
                reject("回應過大，已取消下載")
                completionHandler(.cancel)
                return
            }
            if expected > 0, let free = Self.freeDiskBytes(),
               expected > free {
                reject("儲存空間不足，無法下載（需要約 \(expected / (1 << 20)) MB）")
                completionHandler(.cancel)
                return
            }
        }
        completionHandler(.allow)
    }
    static func freeDiskBytes() -> Int64? {
        let attrs = try? FileManager.default.attributesOfFileSystem(
            forPath: FileManager.default.temporaryDirectory.path)
        return (attrs?[.systemFreeSize] as? NSNumber)?.int64Value
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if let maxDownloadBytes, totalBytesWritten > maxDownloadBytes {
            reject("回應過大，已取消下載")
            downloadTask.cancel()
            return
        }
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1, Double(totalBytesWritten)
                           / Double(totalBytesExpectedToWrite))
        if shouldFire(fraction: fraction) { onDownload?(fraction) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let fraction = min(1, Double(totalBytesSent)
                           / Double(totalBytesExpectedToSend))
        if shouldFire(fraction: fraction) { onUpload?(fraction) }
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
