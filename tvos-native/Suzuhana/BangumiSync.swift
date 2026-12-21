import Foundation
import SwiftUI
import Security

// Bangumi account sync.
//
// Bangumi OAuth is authorization-code only (no device-code flow),
// and tvOS has no browser for the redirect dance, so sign-in uses
// a personal Access Token the user creates at
// https://next.bgm.tv/demo/access-token and pastes here. The token
// is verified against GET /v0/me (401 without a valid token,
// verified live) and stored in the Keychain.
//
// Sync uses the v0 collections API:
//   GET   /v0/users/{username}/collections/{subject_id} (existing type?)
//   POST  /v0/users/-/collections/{subject_id}          {type:3, new only}
//   PATCH /v0/users/-/collections/{subject_id}/episodes {episode_id:[…], type:2}
// Episode ids come from GET /v0/episodes?subject_id=… (paged).
// An existing collection entry is never re-posted, so its type
// （想看／看過／在看／擱置／拋棄） is never downgraded, and the
// sync baseline only moves after a confirmed success.

/// Strings for the revised Bangumi pages. Kept local because
/// L10n.swift is outside this change; wording follows the same
/// written-Chinese style as the existing table.
private func bangumiText(_ zhHant: String, _ zhHans: String,
                         _ en: String, _ ja: String) -> String {
    switch L.lang {
    case .zhHant: return zhHant
    case .zhHans: return zhHans
    case .en: return en
    case .ja: return ja
    }
}

@MainActor
final class BangumiSync: ObservableObject {
    static let shared = BangumiSync()

    @Published var username: String = ""
    /// Display name from /v0/me; `username` alone can be a bare
    /// numeric id, which reads as no account at all.
    @Published var nickname: String = ""
    @Published var status: String = ""
    @Published var statusIsError = false
    @Published var busy = false
    @Published var lastSyncDate: Date?
    @Published var conflicts: [BangumiConflict] = []
    /// Queue position for the conflict prompt ("第 x / 共 y 套"):
    /// App.swift presents conflicts.first only, so the total and
    /// the resolved count live here and survive each dismissal.
    @Published var conflictTotal = 0
    @Published var conflictResolved = 0
    private var busyCount = 0
    private var syncedWatched: Set<String> = []
    /// Subjects already known to be in the user's Bangumi
    /// collection (any type). Posting type 3 for one of these
    /// would downgrade e.g. 「看過」(2) to 「在看」(3), so a known
    /// collection is never re-posted. In-memory only: a fresh
    /// launch re-checks with GET before any POST.
    private var knownCollected: Set<Int> = []

    var isLoggedIn: Bool { Self.token() != nil && !username.isEmpty }

    init() {
        username = String((UserDefaults.standard
            .string(forKey: "bangumiUsername") ?? "").prefix(128))
        nickname = String((UserDefaults.standard
            .string(forKey: "bangumiNickname") ?? "").prefix(128))
        let lastSync = UserDefaults.standard.double(forKey: "bangumiLastSyncAt")
        if lastSync.isFinite && lastSync > 0 {
            lastSyncDate = Date(timeIntervalSince1970:
                min(lastSync, Date().timeIntervalSince1970))
        }
        if Self.token() == nil { username = ""; nickname = "" }
    }

    func setStatus(_ text: String, error: Bool = false) {
        status = text
        statusIsError = error
    }

    /// Single completion state: done text plus the time, so the
    /// account page never shows a spinner and "同步完成" together.
    func markSyncDone() {
        lastSyncDate = Date()
        UserDefaults.standard.set(lastSyncDate!.timeIntervalSince1970,
                                  forKey: "bangumiLastSyncAt")
        setStatus(L.t("bangumiSyncDone"))
    }

    // Reference-counted: importOnLaunch wraps syncAll, and the
    // inner defer must not clear the spinner early.
    private func beginBusy() { busyCount += 1; busy = true }
    private func endBusy() {
        busyCount = max(0, busyCount - 1)
        busy = busyCount > 0
    }

    // MARK: Keychain token storage

    private static let service = "com.suzuhana.tv.bangumi"

    static func token() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "accessToken",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Store (or, for nil, remove) the token. Updating in place
    /// first means a failed write leaves the previous token
    /// untouched instead of deleting it and then failing to add
    /// the replacement. Returns whether the Keychain now holds
    /// the requested state.
    @discardableResult
    private static func saveToken(_ token: String?) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "accessToken",
        ]
        guard let token, let data = token.data(using: .utf8) else {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let update = SecItemUpdate(
            query as CFDictionary,
            [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var attrs = query
        attrs[kSecValueData as String] = data
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    // MARK: API

    /// `tokenOverride` verifies a candidate token without
    /// touching the stored one, so a failed token update keeps
    /// the working login. A status of 0 means the request never
    /// completed (network error, oversized or unreadable reply)
    /// and must never be read as an empty result.
    private func request(_ method: String, _ path: String,
                         body: [String: Any]? = nil,
                         tokenOverride: String? = nil) async -> (Int, [String: Any]) {
        guard let token = tokenOverride ?? Self.token(),
              let url = URL(string: "https://api.bgm.tv/v0\(path)") else { return (0, [:]) }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("Suzuhana/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body { req.httpBody = try? JSONSerialization.data(withJSONObject: body) }
        // Net.fetch streams with a hard 8 MB cap and cancels
        // the transfer when it is exceeded, instead of
        // loading an unbounded body and rejecting it after.
        guard let (data, http) = await Net.fetch(req) else {
            return (0, [:])
        }
        if data.isEmpty { return (http.statusCode, [:]) }
        guard let obj = (try? JSONSerialization.jsonObject(with: data))
                as? [String: Any] else {
            // A 2xx with a non-object body is still a success
            // (some writes answer with no JSON object); any
            // other unreadable reply is a failure, not "empty".
            return (200..<300).contains(http.statusCode)
                ? (http.statusCode, [:]) : (0, [:])
        }
        return (http.statusCode, obj)
    }

    func login(token raw: String) async {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        beginBusy()
        defer { endBusy() }
        setStatus("")
        // Verify first, store second: a mistyped or expired
        // replacement token must not destroy a working login.
        let (code, obj) = await request("GET", "/me", tokenOverride: token)
        guard code == 200, let name = obj["username"] as? String,
              !name.isEmpty else {
            let detail = code == 0 ? L.t("unknown")
                : "HTTP \(code) \(obj["description"] as? String ?? "")"
            if isLoggedIn {
                setStatus(bangumiText(
                    "更新 Token 失敗（\(detail)），已保留原有登入。",
                    "更新 Token 失败（\(detail)），已保留原有登录。",
                    "Token update failed (\(detail)). The existing sign-in was kept.",
                    "トークンの更新に失敗しました（\(detail)）。既存のログインを保持しました。"),
                    error: true)
            } else {
                setStatus("\(L.t("bangumiSyncFail"))：\(detail)", error: true)
            }
            return
        }
        guard Self.saveToken(token) else {
            setStatus(bangumiText(
                "未能儲存 Token，已保留原有登入。",
                "未能储存 Token，已保留原有登录。",
                "The token could not be stored. The existing sign-in was kept.",
                "トークンを保存できませんでした。既存のログインを保持しました。"),
                error: true)
            return
        }
        if username != name {
            // A different account (or an orphaned baseline left
            // by an older build): the previous account's sync
            // baseline, conflicts and caches must not leak into
            // this account's next import.
            clearSyncState()
        }
        username = name
        nickname = (obj["nickname"] as? String) ?? ""
        UserDefaults.standard.set(name, forKey: "bangumiUsername")
        UserDefaults.standard.set(nickname, forKey: "bangumiNickname")
        setStatus("\(L.t("bangumiLoggedInAs")) \(nickname.isEmpty ? name : nickname)")
    }

    /// Drop every trace of the current account's sync state,
    /// including the persisted baseline: keeping it across a
    /// logout or account change would make the next import
    /// compare against the wrong account's progress.
    private func clearSyncState() {
        syncedWatched = []
        knownCollected = []
        conflicts = []
        conflictTotal = 0
        conflictResolved = 0
        lastSyncDate = nil
        UserDefaults.standard.removeObject(forKey: "bangumiBaselineEp")
        UserDefaults.standard.removeObject(forKey: "bangumiLastSyncAt")
    }

    func logout() {
        Self.saveToken(nil)
        username = ""
        nickname = ""
        clearSyncState()
        setStatus("")
        UserDefaults.standard.removeObject(forKey: "bangumiUsername")
        UserDefaults.standard.removeObject(forKey: "bangumiNickname")
    }

    /// While a conflict awaits the user's choice, uploads pause
    /// entirely: a periodic or playback-completion upload must
    /// not overwrite either side before the choice is made.
    /// Only resolveConflict may upload, for its own subject.
    private var uploadsPaused: Bool { !conflicts.isEmpty }

    private func noteUploadsPaused() {
        setStatus(bangumiText(
            "有 \(conflicts.count) 套紀錄衝突待處理，同步上傳已暫停。",
            "有 \(conflicts.count) 套记录冲突待处理，同步上传已暂停。",
            "\(conflicts.count) record conflict(s) to resolve. Uploads are paused.",
            "\(conflicts.count) 件の記録の競合があります。アップロードは一時停止中です。"),
            error: true)
    }

    private func failStatus(code: Int, obj: [String: Any]) {
        let detail = code == 0 ? L.t("unknown")
            : "HTTP \(code) \(obj["description"] as? String ?? "")"
        setStatus("\(L.t("bangumiSyncFail"))：\(detail)", error: true)
    }

    /// Percent-encode one URL path segment (usernames are not
    /// guaranteed to be URL-safe).
    static func pathSegment(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed)
            ?? value
    }

    /// Ensure the subject is in the user's collection, without
    /// ever changing an existing collection type: posting
    /// type 3 （在看） over an existing entry would downgrade
    /// 「看過」(2), 「想看」(1) and so on. An existing entry of
    /// any type is left exactly as it is; only a subject that
    /// is not collected at all (404) is added as type 3. Any
    /// other answer is a failure and nothing is posted blind.
    @discardableResult
    func syncFavourite(subjectId: Int) async -> Bool {
        await syncFavouriteCore(subjectId: subjectId,
                                bypassConflictPause: false)
    }

    private func syncFavouriteCore(subjectId: Int,
                                   bypassConflictPause: Bool) async -> Bool {
        guard isLoggedIn, subjectId > 0 else { return false }
        // Deleted favourite: never re-add it to the Bangumi
        // collection. Skipping is intentional, not a failure.
        // (Explicit re-favourite / playback clears the
        // tombstone in AppStore before calling here.)
        if AppStore.storedTombstoneIds().contains(subjectId) {
            return true
        }
        if uploadsPaused && !bypassConflictPause {
            noteUploadsPaused()
            return false
        }
        if knownCollected.contains(subjectId) { return true }
        let user = Self.pathSegment(username)
        let (checkCode, checkObj) = await request(
            "GET", "/users/\(user)/collections/\(subjectId)")
        if checkCode == 200 {
            knownCollected.insert(subjectId)
            return true
        }
        guard checkCode == 404 else {
            failStatus(code: checkCode, obj: checkObj)
            return false
        }
        let (code, obj) = await request(
            "POST", "/users/-/collections/\(subjectId)", body: ["type": 3])
        if (200..<300).contains(code) {
            knownCollected.insert(subjectId)
            return true
        }
        failStatus(code: code, obj: obj)
        return false
    }

    /// Resolve an episode number to a Bangumi episode id,
    /// paging through the whole episode list: long-running
    /// shows pass the first 100 episodes quickly, and a match
    /// must be exact. `sort` wins; `ep` is used only when it
    /// matches exactly one episode (it can restart per cour).
    /// There is no positional guess: marking the wrong episode
    /// watched is worse than not syncing.
    private func episodeId(subjectId: Int,
                           episodeNumber: Int) async -> Int? {
        var offset = 0
        var scanned = 0
        var epMatches: [Int] = []
        while offset <= 10_000 {
            let (code, obj) = await request(
                "GET",
                "/episodes?subject_id=\(subjectId)&type=0&limit=100&offset=\(offset)")
            guard code == 200,
                  let data = obj["data"] as? [[String: Any]] else {
                return nil
            }
            for entry in data {
                guard let episodeId = (entry["id"] as? NSNumber)?.intValue,
                      episodeId > 0 else { continue }
                if (entry["sort"] as? NSNumber)?.doubleValue
                    == Double(episodeNumber) {
                    return episodeId
                }
                if (entry["ep"] as? NSNumber)?.doubleValue
                    == Double(episodeNumber) {
                    epMatches.append(episodeId)
                }
            }
            scanned += data.count
            if data.isEmpty { break }
            if let total = (obj["total"] as? NSNumber)?.intValue {
                if scanned >= total { break }
            } else if data.count < 100 {
                break
            }
            offset += data.count
        }
        return epMatches.count == 1 ? epMatches[0] : nil
    }

    /// Record a successfully uploaded episode in the baseline.
    /// The baseline only ever moves on confirmed success, and
    /// never backwards.
    private func recordBaseline(subjectId: Int, episode: Int) {
        var base = baseline
        let key = "\(subjectId)"
        if episode > (base[key] ?? 0) {
            base[key] = episode
            baseline = base
        }
    }

    /// Mark one episode watched; also ensures the subject is in
    /// the collection first (episode PATCH needs it), without
    /// changing an existing collection type.
    @discardableResult
    func syncWatched(subjectId: Int, episodeNumber: Int) async -> Bool {
        await syncWatchedCore(subjectId: subjectId,
                              episodeNumber: episodeNumber,
                              bypassConflictPause: false,
                              force: false, reportDone: true)
    }

    private func syncWatchedCore(subjectId: Int, episodeNumber: Int,
                                 bypassConflictPause: Bool,
                                 force: Bool,
                                 reportDone: Bool) async -> Bool {
        guard isLoggedIn, subjectId > 0,
              (1...10_000).contains(episodeNumber) else { return false }
        if AppStore.storedTombstoneIds().contains(subjectId) {
            return true
        }
        if uploadsPaused && !bypassConflictPause {
            noteUploadsPaused()
            return false
        }
        let key = "\(subjectId)|\(episodeNumber)"
        if syncedWatched.contains(key) { return true }
        if !force && (baseline["\(subjectId)"] ?? 0) >= episodeNumber {
            // Already agreed with Bangumi at or beyond this
            // episode; uploading again would be redundant.
            syncedWatched.insert(key)
            return true
        }
        guard await syncFavouriteCore(
                subjectId: subjectId,
                bypassConflictPause: bypassConflictPause) else {
            return false
        }
        guard let episodeId = await episodeId(
                subjectId: subjectId, episodeNumber: episodeNumber) else {
            setStatus("\(L.t("bangumiSyncFail"))：\(L.t("unknown"))",
                      error: true)
            return false
        }
        let (code, obj) = await request(
            "PATCH", "/users/-/collections/\(subjectId)/episodes",
            body: ["episode_id": [episodeId], "type": 2])
        guard (200..<300).contains(code) else {
            // The collection may have been removed on the web
            // since it was cached; re-check next time instead
            // of assuming it still exists.
            knownCollected.remove(subjectId)
            failStatus(code: code, obj: obj)
            return false
        }
        syncedWatched.insert(key)
        recordBaseline(subjectId: subjectId, episode: episodeNumber)
        if reportDone { markSyncDone() }
        return true
    }

    /// Push all favourites + latest watched episode per show.
    /// A partial failure is reported as a failure: one success
    /// must not clear another subject's error or claim the
    /// whole sync completed.
    @discardableResult
    func syncAll(favourites: [BangumiItem],
                 history: [HistoryEntry]) async -> Bool {
        guard isLoggedIn else { return false }
        if uploadsPaused {
            noteUploadsPaused()
            return false
        }
        beginBusy()
        defer { endBusy() }
        setStatus("")
        var allSucceeded = true
        let tombstones = AppStore.storedTombstoneIds()
        var seenFavourites = Set<Int>()
        for item in favourites
        where item.id > 0 && !tombstones.contains(item.id) {
            guard seenFavourites.insert(item.id).inserted else { continue }
            if await !syncFavouriteCore(subjectId: item.id,
                                        bypassConflictPause: false) {
                allSucceeded = false
            }
        }
        var latest: [Int: Int] = [:]
        for entry in history
        where entry.item.id > 0 && !tombstones.contains(entry.item.id) {
            // Episode.parseNumber, never digit concatenation:
            // "1080p 第12集" is episode 12, "12.5" is a
            // special and is not synced.
            let number = Episode.parseNumber(entry.episodeName)
            guard (1...10_000).contains(number) else { continue }
            if number > (latest[entry.item.id] ?? 0) {
                latest[entry.item.id] = number
            }
        }
        for subjectId in latest.keys.sorted() {
            guard let number = latest[subjectId] else { continue }
            if await !syncWatchedCore(subjectId: subjectId,
                                      episodeNumber: number,
                                      bypassConflictPause: false,
                                      force: true, reportDone: false) {
                allSucceeded = false
            }
        }
        if allSucceeded { markSyncDone() }
        return allSucceeded
    }
}

// MARK: - Account settings page (SwiftUI style, same as other pages)

struct BangumiAccountView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject var bangumi = BangumiSync.shared
    @State private var tokenInput = ""
    @State private var showLogoutConfirm = false

    private var displayName: String {
        bangumi.nickname.isEmpty ? bangumi.username : bangumi.nickname
    }

    private func formatted(_ date: Date) -> String {
        let formatter = DateFormatter()
        switch L.lang {
        case .zhHant: formatter.locale = Locale(identifier: "zh_Hant_HK")
        case .zhHans: formatter.locale = Locale(identifier: "zh_Hans")
        case .en: formatter.locale = Locale(identifier: "en")
        case .ja: formatter.locale = Locale(identifier: "ja")
        }
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// Exactly one status at a time: syncing, an error, or the
    /// last completed sync with its time. Never a spinner next
    /// to a stale "同步完成".
    @ViewBuilder
    private var statusRow: some View {
        if bangumi.busy {
            HStack(spacing: 24) {
                ProgressView()
                Text(bangumiText("同步中…", "同步中…",
                                 "Syncing…", "同期中…"))
                    .font(.headline)
            }
        } else if bangumi.statusIsError && !bangumi.status.isEmpty {
            Label(bangumi.status,
                  systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundColor(.orange)
        } else if let lastSync = bangumi.lastSyncDate {
            VStack(alignment: .leading, spacing: 8) {
                Label(L.t("bangumiSyncDone"),
                      systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundColor(.theme)
                Text(bangumiText("上次同步：\(formatted(lastSync))",
                                 "上次同步：\(formatted(lastSync))",
                                 "Last synced: \(formatted(lastSync))",
                                 "前回の同期：\(formatted(lastSync))"))
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        } else if !bangumi.status.isEmpty {
            Text(bangumi.status).font(.headline)
        } else {
            Text(bangumiText("尚未同步", "尚未同步",
                             "Not synced yet", "未同期"))
                .foregroundColor(.secondary)
        }
    }

    var body: some View {
        List {
            Section {
                Text(L.t("bangumiAccount")).font(.largeTitle.bold())
            }
            Section {
                Label(bangumi.isLoggedIn
                      ? "\(L.t("bangumiLoggedInAs")) \(displayName)"
                      : L.t("bangumiNotLoggedIn"),
                      systemImage: "person.crop.circle.badge.checkmark")
                    .font(.headline)
                if bangumi.isLoggedIn && displayName != bangumi.username {
                    Text("@\(bangumi.username)")
                        .foregroundColor(.secondary)
                }
                if !bangumi.isLoggedIn {
                    Text(L.t("bangumiHowTo"))
                }
            }
            Section(bangumiText("同步狀態", "同步状态",
                                "Sync status", "同期状態")) {
                statusRow
            }
            if bangumi.isLoggedIn {
                Section {
                    Button(L.t("bangumiSyncNow")) {
                        Task {
                            await bangumi.syncAll(favourites: store.favourites,
                                                  history: store.history)
                        }
                    }
                    .disabled(bangumi.busy)
                }
            }
            // QR entry stays reachable after sign-in too, so an
            // expired token can be replaced without signing out.
            Section(bangumi.isLoggedIn
                    ? bangumiText("更新 Access Token", "更新 Access Token",
                                  "Update access token",
                                  "アクセストークンを更新")
                    : L.t("bangumiLogin")) {
                VStack(alignment: .leading, spacing: 16) {
                    Text(L.t("bangumiTokenQR"))
                        .font(.headline)
                    QRCodeView(text: "https://next.bgm.tv/demo/access-token")
                    Text("next.bgm.tv/demo/access-token")
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 8)
                TextField(L.t("bangumiTokenHint"), text: $tokenInput)
                Button(bangumi.isLoggedIn
                       ? bangumiText("驗證並更新 Token", "验证并更新 Token",
                                     "Verify and update token",
                                     "確認してトークンを更新")
                       : L.t("bangumiLogin")) {
                    Task {
                        await bangumi.login(token: tokenInput)
                        tokenInput = ""
                    }
                }
                .disabled(bangumi.busy
                          || tokenInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if bangumi.isLoggedIn {
                // Sign-out sits in its own group at the very
                // bottom, away from the sync button, and asks
                // first: one stray press must not drop the token.
                Section {
                    Button(L.t("bangumiLogout"), role: .destructive) {
                        showLogoutConfirm = true
                    }
                } footer: {
                    Text(bangumiText(
                        "登出只會移除這部 Apple TV 上儲存的 Access Token，本機與 Bangumi 的紀錄不會被刪除。",
                        "登出只会移除这台 Apple TV 上储存的 Access Token，本机与 Bangumi 的记录不会被删除。",
                        "Signing out only removes the access token stored on this Apple TV. Local and Bangumi records are kept.",
                        "ログアウトしても、この Apple TV に保存されたアクセストークンが削除されるだけで、ローカルと Bangumi の記録は削除されません。"))
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar) // no floating grey title overlay
        .confirmationDialog(
            bangumiText("確定要登出 Bangumi？", "确定要登出 Bangumi？",
                        "Sign out of Bangumi?",
                        "Bangumi からログアウトしますか？"),
            isPresented: $showLogoutConfirm,
            titleVisibility: .visible) {
            Button(L.t("bangumiLogout"), role: .destructive) {
                bangumi.logout()
            }
            Button(L.t("cancel"), role: .cancel) {}
        } message: {
            Text(bangumiText(
                "登出後將停止自動同步，需要重新貼上 Access Token 才能再次登入。",
                "登出后将停止自动同步，需要重新粘贴 Access Token 才能再次登录。",
                "Automatic sync will stop. You will need to paste an access token again to sign in.",
                "自動同期が停止します。再度ログインするにはアクセストークンの貼り付けが必要です。"))
        }
    }
}

// MARK: - Launch import, conflict resolution, periodic upload

struct BangumiConflict: Identifiable {
    var id: Int { subjectId }
    let subjectId: Int
    let item: BangumiItem
    let localEpisode: Int
    let remoteEpisode: Int
    let localNewer: Bool
}

extension BangumiSync {
    /// Fetch watching + completed collections, paging until the
    /// reported total is reached (no fixed cap that silently
    /// truncates a large collection). Returns nil on any
    /// failure — network error, non-200, malformed or partial
    /// page — so a failed fetch is never mistaken for an empty
    /// remote collection and answered with a full upload.
    func fetchCollections() async -> [(item: BangumiItem, epStatus: Int,
                                        updatedAt: Date?)]? {
        guard isLoggedIn, !username.isEmpty else { return nil }
        let user = Self.pathSegment(username)
        var order: [Int] = []
        var bySubject: [Int: (item: BangumiItem, epStatus: Int,
                              updatedAt: Date?)] = [:]
        for type in [3, 2] {
            var offset = 0
            var scanned = 0
            while true {
                // Safety bound only: beyond this the reply is
                // treated as failed rather than imported partial.
                guard offset <= 10_000 else { return nil }
                let (code, obj) = await request(
                    "GET",
                    "/users/\(user)/collections?subject_type=2&type=\(type)&limit=50&offset=\(offset)")
                guard code == 200,
                      let data = obj["data"] as? [[String: Any]] else {
                    return nil
                }
                let total = (obj["total"] as? NSNumber)?.intValue
                if data.isEmpty {
                    if let total, scanned < total { return nil }
                    break
                }
                for entry in data {
                    guard let subject = entry["subject"] as? [String: Any],
                          let sid = (subject["id"] as? NSNumber)?.intValue
                            ?? (entry["subject_id"] as? NSNumber)?.intValue,
                          sid > 0
                    else { continue }
                    var item = BangumiItem(
                        id: sid,
                        name: subject["name"] as? String ?? "",
                        nameCn: subject["name_cn"] as? String,
                        summary: subject["summary"] as? String)
                    if let images = subject["images"] as? [String: Any] {
                        item.images = BangumiItem.Images(
                            large: images["large"] as? String,
                            common: images["common"] as? String,
                            medium: images["medium"] as? String)
                    }
                    item.airDate = subject["date"] as? String
                    if let rating = subject["rating"] as? [String: Any] {
                        item.ratingScore = (rating["score"] as? NSNumber)?.doubleValue
                    }
                    let ep = (entry["ep_status"] as? NSNumber)?.intValue ?? 0
                    let updated = (entry["updated_at"] as? String)
                        .flatMap { UploadStore.parseDate($0) }
                    knownCollected.insert(sid)
                    if let existing = bySubject[sid] {
                        // The collection changed mid-fetch and a
                        // subject appeared twice: keep the larger
                        // progress instead of whichever came last.
                        if ep > existing.epStatus {
                            bySubject[sid] = (item, ep, updated)
                        }
                    } else {
                        order.append(sid)
                        bySubject[sid] = (item, ep, updated)
                    }
                }
                scanned += data.count
                if let total {
                    if scanned >= total { break }
                } else if data.count < 50 {
                    break
                }
                offset += data.count
            }
        }
        return order.compactMap { bySubject[$0] }
    }

    private var baseline: [String: Int] {
        get {
            // Per-entry tolerant read: one malformed entry
            // must not discard the whole baseline (which
            // would turn every subject into a conflict).
            guard let raw = UserDefaults.standard
                .dictionary(forKey: "bangumiBaselineEp")
            else { return [:] }
            var out: [String: Int] = [:]
            for (key, value) in raw {
                guard let id = Int(key), id > 0 else { continue }
                let episode: Int?
                if let number = value as? NSNumber {
                    episode = number.intValue
                } else if let text = value as? String {
                    episode = Int(text)
                } else {
                    episode = nil
                }
                if let episode, (0...10_000).contains(episode) {
                    out[key] = episode
                }
                if out.count >= 10_000 { break }
            }
            return out
        }
        set {
            let cleaned = newValue.filter {
                (Int($0.key) ?? 0) > 0
                    && (0...10_000).contains($0.value)
            }
            UserDefaults.standard.set(cleaned,
                                      forKey: "bangumiBaselineEp")
        }
    }

    /// On every app launch: import Bangumi records. Where both
    /// sides hold different progress, queue a blocking conflict
    /// prompt naming the newer side; the user must choose which
    /// side overwrites the other. One-sided records import or
    /// upload automatically. The baseline moves only where the
    /// import or upload for that subject actually succeeded:
    /// recording a failed upload as agreed would make the next
    /// launch read the stale remote progress as the only change
    /// and overwrite newer local progress with it.
    func importOnLaunch(store: AppStore) async {
        guard isLoggedIn else { return }
        beginBusy()
        defer { endBusy() }
        if conflicts.isEmpty {
            conflictTotal = 0
            conflictResolved = 0
        }
        setStatus("")
        // Accounts signed in before nickname storage existed
        // only have the (possibly numeric) username: fill the
        // display name in once.
        if nickname.isEmpty {
            let (code, obj) = await request("GET", "/me")
            if code == 200, let name = obj["nickname"] as? String,
               !name.isEmpty {
                nickname = name
                UserDefaults.standard.set(name, forKey: "bangumiNickname")
            }
        }
        guard let remote = await fetchCollections() else {
            // A failed fetch says nothing about the remote
            // collection: do not upload over it, do not touch
            // the baseline, and say so.
            setStatus(bangumiText(
                "未能讀取 Bangumi 紀錄，今次同步已取消，本機紀錄未有更改。",
                "未能读取 Bangumi 记录，本次同步已取消，本机记录未有更改。",
                "Bangumi records could not be loaded. This sync was cancelled and local records were not changed.",
                "Bangumi の記録を読み込めませんでした。今回の同期は中止され、ローカル記録は変更されていません。"),
                error: true)
            return
        }
        guard !remote.isEmpty else {
            // Confirmed empty remote collection: push local
            // records up. Successful episode uploads record
            // their own baseline; failures leave it untouched.
            await syncAll(favourites: store.favourites, history: store.history)
            return
        }
        var base = baseline
        var allSucceeded = true
        let tombstones = store.tombstonedIds()
        for entry in remote {
            let sid = entry.item.id
            let remoteEp = entry.epStatus
            guard sid > 0, (0...10_000).contains(remoteEp) else {
                allSucceeded = false
                continue
            }
            // Deleted favourite: do not resurrect it, do not
            // import its progress, do not queue a conflict
            // for it, and drop any conflict queued before it
            // was deleted. The baseline is left untouched.
            if tombstones.contains(sid) {
                if conflicts.contains(where: { $0.subjectId == sid }) {
                    conflicts.removeAll { $0.subjectId == sid }
                    conflictTotal = conflictResolved + conflicts.count
                }
                continue
            }
            let historyEp = store.history
                .filter { $0.item.id == sid }
                .map { Episode.parseNumber($0.episodeName) }
                .filter { (1...10_000).contains($0) }
                .max() ?? 0
            let watchedEp = store.watchedMax(bgmId: sid)
            guard watchedEp <= 10_000 else {
                allSucceeded = false
                continue
            }
            let localEp = max(watchedEp, historyEp)
            if !store.isFavourite(entry.item) {
                store.favourites.append(entry.item)
            }
            if let index = conflicts.firstIndex(
                where: { $0.subjectId == sid }) {
                if localEp == remoteEp {
                    // Both sides agree now; the queued conflict
                    // is stale and can be dropped.
                    conflicts.remove(at: index)
                    conflictTotal = conflictResolved + conflicts.count
                    if remoteEp > 0 {
                        store.setWatched(bgmId: sid, upTo: remoteEp)
                    }
                    base["\(sid)"] = remoteEp
                } else {
                    // Still unresolved: refresh the queued
                    // numbers, but neither import nor upload
                    // this subject until the user chooses.
                    let existing = conflicts[index]
                    conflicts[index] = BangumiConflict(
                        subjectId: sid, item: entry.item,
                        localEpisode: localEp, remoteEpisode: remoteEp,
                        localNewer: existing.localNewer)
                }
                continue
            }
            if localEp == remoteEp {
                if remoteEp > 0 { store.setWatched(bgmId: sid, upTo: remoteEp) }
                base["\(sid)"] = remoteEp
            } else if localEp == 0 {
                store.setWatched(bgmId: sid, upTo: remoteEp)
                base["\(sid)"] = remoteEp
            } else if remoteEp == 0 {
                if await syncWatchedCore(subjectId: sid,
                                         episodeNumber: localEp,
                                         bypassConflictPause: false,
                                         force: true, reportDone: false) {
                    base["\(sid)"] = localEp
                } else {
                    allSucceeded = false
                }
            } else if base["\(sid)"] == localEp {
                // Only Bangumi changed since last sync: import.
                store.setWatched(bgmId: sid, upTo: remoteEp)
                base["\(sid)"] = remoteEp
            } else if base["\(sid)"] == remoteEp {
                // Only local changed since last sync: upload.
                if await syncWatchedCore(subjectId: sid,
                                         episodeNumber: localEp,
                                         bypassConflictPause: false,
                                         force: true, reportDone: false) {
                    base["\(sid)"] = localEp
                } else {
                    allSucceeded = false
                }
            } else {
                let localDate = store.localRecordUpdated["\(sid)"]
                    .map { Date(timeIntervalSince1970: $0) }
                    ?? store.history.filter { $0.item.id == sid }
                        .map(\.date).max()
                let localNewer: Bool
                if let localDate, let remoteDate = entry.updatedAt {
                    localNewer = localDate > remoteDate
                } else {
                    localNewer = localDate != nil
                }
                conflicts.append(BangumiConflict(
                    subjectId: sid, item: entry.item,
                    localEpisode: localEp, remoteEpisode: remoteEp,
                    localNewer: localNewer))
                conflictTotal = conflictResolved + conflicts.count
            }
        }
        baseline = base
        if conflicts.isEmpty {
            if allSucceeded && !statusIsError {
                markSyncDone()
            } else if !statusIsError {
                setStatus("\(L.t("bangumiSyncFail"))：\(L.t("unknown"))",
                          error: true)
            }
        } else {
            setStatus(bangumiText(
                "有 \(conflicts.count) 套紀錄衝突待處理",
                "有 \(conflicts.count) 套记录冲突待处理",
                "\(conflicts.count) record conflict(s) to resolve",
                "\(conflicts.count) 件の記録の競合があります"))
        }
    }

    func resolveConflict(_ conflict: BangumiConflict,
                         overwriteLocal: Bool, store: AppStore) async {
        if overwriteLocal {
            // The user's explicit choice to overwrite local:
            // the record really is replaced, unlike a plain
            // import which preserves non-continuous episodes.
            store.setWatched(bgmId: conflict.subjectId,
                             upTo: conflict.remoteEpisode,
                             preservingExisting: false)
            var base = baseline
            base["\(conflict.subjectId)"] = conflict.remoteEpisode
            baseline = base
        } else {
            // The one upload allowed during the conflict pause.
            // If it fails the conflict stays queued and the
            // baseline stays put, so the choice can be retried
            // instead of being recorded as done.
            guard await syncWatchedCore(
                    subjectId: conflict.subjectId,
                    episodeNumber: conflict.localEpisode,
                    bypassConflictPause: true,
                    force: true, reportDone: false) else {
                return
            }
            var base = baseline
            base["\(conflict.subjectId)"] = conflict.localEpisode
            baseline = base
        }
        conflicts.removeAll { $0.subjectId == conflict.subjectId }
        conflictResolved += 1
        if conflicts.isEmpty {
            markSyncDone()
        } else {
            setStatus(bangumiText(
                "尚有 \(conflicts.count) 套紀錄衝突待處理",
                "尚有 \(conflicts.count) 套记录冲突待处理",
                "\(conflicts.count) record conflict(s) remaining",
                "残り \(conflicts.count) 件の記録の競合があります"))
        }
    }

    /// Periodic upload of completed records (every 5 minutes
    /// while the app is open). Paused while a conflict awaits
    /// the user's choice, and subjects already agreed with
    /// Bangumi at their latest episode are skipped.
    func periodicUpload(store: AppStore) async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 300_000_000_000)
            guard isLoggedIn, !uploadsPaused else { continue }
            var attempted = false
            var allSucceeded = true
            let tombstones = store.tombstonedIds()
            for sidText in store.watchedEpisodes.keys.sorted() {
                guard let sid = Int(sidText), sid > 0,
                      !tombstones.contains(sid),
                      let maxEp = store.watchedEpisodes[sidText]?.max(),
                      (1...10_000).contains(maxEp),
                      (baseline[sidText] ?? 0) < maxEp
                else { continue }
                attempted = true
                if await !syncWatchedCore(subjectId: sid,
                                          episodeNumber: maxEp,
                                          bypassConflictPause: false,
                                          force: false,
                                          reportDone: false) {
                    allSucceeded = false
                }
                if uploadsPaused { break }
            }
            if attempted && allSucceeded { markSyncDone() }
        }
    }
}

/// Blocking conflict prompt: Menu/back does nothing; the user
/// must pick a side. Full-screen opaque cover with a centred
/// card (mockup-1) so the home cover wall never shows through,
/// both records on their own row with the newer side marked,
/// the two choices side by side, and the queue position.
struct BangumiConflictView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject var bangumi = BangumiSync.shared
    let conflict: BangumiConflict

    private enum Choice: Hashable { case overwriteLocal, overwriteRemote }
    @FocusState private var focusedChoice: Choice?
    @State private var resolving = false

    private var total: Int {
        max(bangumi.conflictTotal, bangumi.conflicts.count, 1)
    }
    private var current: Int {
        min(bangumi.conflictResolved + 1, total)
    }
    /// The choice that keeps the newer record; it also takes
    /// initial focus so the recommended action is obvious.
    private var recommended: Choice {
        conflict.localNewer ? .overwriteRemote : .overwriteLocal
    }

    private func recordRow(label: String, episode: Int,
                           isNewer: Bool) -> some View {
        HStack(spacing: 24) {
            Text(label).font(.title3)
            Spacer()
            Text(bangumiText("看到第 \(episode) 集",
                             "看到第 \(episode) 集",
                             "Watched up to episode \(episode)",
                             "第\(episode)話まで視聴"))
                .font(.title3)
                .foregroundColor(isNewer ? Color.theme : .secondary)
            if isNewer {
                Text(bangumiText("較新", "较新", "Newer", "新しい"))
                    .font(.headline.bold())
                    .foregroundColor(.theme)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Color.theme.opacity(0.18))
                    .cornerRadius(10)
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 24)
        .background(Color.white.opacity(0.06))
        .cornerRadius(16)
    }

    private func choiceButton(_ choice: Choice, title: String,
                              caption: String,
                              overwriteLocal: Bool) -> some View {
        Button {
            guard !resolving else { return }
            resolving = true
            Task {
                await bangumi.resolveConflict(
                    conflict, overwriteLocal: overwriteLocal, store: store)
                resolving = false
            }
        } label: {
            VStack(spacing: 6) {
                Text(title).font(.title3.bold())
                Text(caption).font(.subheadline)
                    .foregroundColor(.secondary)
                if choice == recommended {
                    Text(bangumiText("建議：保留較新紀錄",
                                     "建议：保留较新记录",
                                     "Recommended: keep the newer record",
                                     "推奨：新しい記録を保持"))
                        .font(.subheadline)
                        .foregroundColor(.theme)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
        }
        .buttonStyle(.card)
        .focused($focusedChoice, equals: choice)
        .disabled(resolving)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 32) {
                VStack(alignment: .leading, spacing: 12) {
                    Label(L.t("bangumiConflictTitle"),
                          systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                        .font(.largeTitle.bold())
                    Text(conflict.item.title)
                        .font(.title2)
                        .foregroundColor(.pink)
                        .lineLimit(2)
                    Text(conflict.localNewer
                         ? L.t("bangumiLocalNewer")
                         : L.t("bangumiRemoteNewer"))
                        .font(.headline)
                        .foregroundColor(.orange)
                }
                VStack(spacing: 16) {
                    recordRow(label: bangumiText("本機紀錄", "本机记录",
                                                 "Local record",
                                                 "ローカル記録"),
                              episode: conflict.localEpisode,
                              isNewer: conflict.localNewer)
                    recordRow(label: bangumiText("Bangumi 紀錄",
                                                 "Bangumi 记录",
                                                 "Bangumi record",
                                                 "Bangumi 記録"),
                              episode: conflict.remoteEpisode,
                              isNewer: !conflict.localNewer)
                }
                HStack(spacing: 28) {
                    choiceButton(
                        .overwriteLocal,
                        title: bangumiText("覆蓋本機", "覆盖本机",
                                           "Overwrite local",
                                           "ローカルを上書き"),
                        caption: bangumiText("採用 Bangumi 紀錄",
                                             "采用 Bangumi 记录",
                                             "Use the Bangumi record",
                                             "Bangumi 記録を採用"),
                        overwriteLocal: true)
                    choiceButton(
                        .overwriteRemote,
                        title: bangumiText("覆蓋 Bangumi", "覆盖 Bangumi",
                                           "Overwrite Bangumi",
                                           "Bangumi を上書き"),
                        caption: bangumiText("採用本機紀錄",
                                             "采用本机记录",
                                             "Use the local record",
                                             "ローカル記録を採用"),
                        overwriteLocal: false)
                }
                .focusSection()
                HStack(spacing: 24) {
                    Text(bangumiText(
                        "共 \(total) 套衝突 · 第 \(current) / \(total) 套",
                        "共 \(total) 套冲突 · 第 \(current) / \(total) 套",
                        "\(total) conflict(s) · \(current) of \(total)",
                        "競合 \(total) 件 · \(current) / \(total) 件目"))
                        .font(.headline)
                        .foregroundColor(.secondary)
                    if resolving {
                        ProgressView()
                        Text(bangumiText("處理中…", "处理中…",
                                         "Working…", "処理中…"))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(56)
            .frame(maxWidth: 1180)
            .background(Color(white: 0.13))
            .cornerRadius(28)
            .shadow(color: .black.opacity(0.6), radius: 40, y: 12)
            .padding(.horizontal, 80)
        }
        .onAppear { focusedChoice = recommended }
        // Next conflict in the queue may reuse this view:
        // re-aim focus at its recommended choice.
        .onChange(of: conflict.subjectId) { _ in
            resolving = false
            focusedChoice = recommended
        }
        .onExitCommand { /* must choose; back does nothing */ }
    }
}
