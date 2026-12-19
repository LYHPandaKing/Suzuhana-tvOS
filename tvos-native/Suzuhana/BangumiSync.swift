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
//   POST  /v0/users/-/collections/{subject_id}          {type:3}
//   PATCH /v0/users/-/collections/{subject_id}/episodes {episode_id:[…], type:2}
// Episode ids come from GET /v0/episodes?subject_id=… (public).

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

    var isLoggedIn: Bool { Self.token() != nil && !username.isEmpty }

    init() {
        username = UserDefaults.standard.string(forKey: "bangumiUsername") ?? ""
        nickname = UserDefaults.standard.string(forKey: "bangumiNickname") ?? ""
        let lastSync = UserDefaults.standard.double(forKey: "bangumiLastSyncAt")
        if lastSync > 0 { lastSyncDate = Date(timeIntervalSince1970: lastSync) }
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

    private static func saveToken(_ token: String?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "accessToken",
        ]
        SecItemDelete(query as CFDictionary)
        guard let token, let data = token.data(using: .utf8) else { return }
        var attrs = query
        attrs[kSecValueData as String] = data
        SecItemAdd(attrs as CFDictionary, nil)
    }

    // MARK: API

    private func request(_ method: String, _ path: String,
                         body: [String: Any]? = nil) async -> (Int, [String: Any]) {
        guard let token = Self.token(),
              let url = URL(string: "https://api.bgm.tv/v0\(path)") else { return (0, [:]) }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("Suzuhana/1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body { req.httpBody = try? JSONSerialization.data(withJSONObject: body) }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return (0, [:]) }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return (http.statusCode, obj)
    }

    func login(token raw: String) async {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        beginBusy()
        defer { endBusy() }
        setStatus("")
        Self.saveToken(token)
        let (code, obj) = await request("GET", "/me")
        if code == 200, let name = obj["username"] as? String {
            username = name
            nickname = (obj["nickname"] as? String) ?? ""
            UserDefaults.standard.set(name, forKey: "bangumiUsername")
            UserDefaults.standard.set(nickname, forKey: "bangumiNickname")
            setStatus("\(L.t("bangumiLoggedInAs")) \(nickname.isEmpty ? name : nickname)")
        } else {
            Self.saveToken(nil)
            username = ""
            nickname = ""
            setStatus("\(L.t("bangumiSyncFail"))：HTTP \(code) \(obj["description"] as? String ?? "")",
                      error: true)
        }
    }

    func logout() {
        Self.saveToken(nil)
        username = ""
        nickname = ""
        lastSyncDate = nil
        conflicts = []
        conflictTotal = 0
        conflictResolved = 0
        setStatus("")
        UserDefaults.standard.removeObject(forKey: "bangumiUsername")
        UserDefaults.standard.removeObject(forKey: "bangumiNickname")
        UserDefaults.standard.removeObject(forKey: "bangumiLastSyncAt")
    }

    /// Mark a subject as watching (追番 = type 3 在看).
    func syncFavourite(subjectId: Int) async {
        guard isLoggedIn, subjectId > 0 else { return }
        let (code, obj) = await request(
            "POST", "/users/-/collections/\(subjectId)", body: ["type": 3])
        if !(200..<300).contains(code) {
            setStatus("\(L.t("bangumiSyncFail"))：HTTP \(code) \(obj["description"] as? String ?? "")",
                      error: true)
        }
    }

    /// Mark one episode watched; also ensures the subject is in
    /// the watching collection first (episode PATCH needs it).
    func syncWatched(subjectId: Int, episodeNumber: Int) async {
        guard isLoggedIn, subjectId > 0, episodeNumber > 0 else { return }
        let key = "\(subjectId)|\(episodeNumber)"
        guard !syncedWatched.contains(key) else { return }
        await syncFavourite(subjectId: subjectId)
        guard let raw = await Net.json(
                "https://api.bgm.tv/v0/episodes?subject_id=\(subjectId)&type=0&limit=100",
                headers: ["User-Agent": "Suzuhana/1.0"]) as? [String: Any],
              let data = raw["data"] as? [[String: Any]] else {
            setStatus("\(L.t("bangumiSyncFail"))：\(L.t("unknown"))", error: true)
            return
        }
        let match = data.first {
            (($0["sort"] as? NSNumber)?.intValue ?? -1) == episodeNumber
                || (($0["ep"] as? NSNumber)?.intValue ?? -1) == episodeNumber
        } ?? (episodeNumber <= data.count ? data[episodeNumber - 1] : nil)
        guard let episodeId = (match?["id"] as? NSNumber)?.intValue else {
            setStatus("\(L.t("bangumiSyncFail"))：\(L.t("unknown"))", error: true)
            return
        }
        let (code, obj) = await request(
            "PATCH", "/users/-/collections/\(subjectId)/episodes",
            body: ["episode_id": [episodeId], "type": 2])
        if (200..<300).contains(code) {
            syncedWatched.insert(key)
            markSyncDone()
        } else {
            setStatus("\(L.t("bangumiSyncFail"))：HTTP \(code) \(obj["description"] as? String ?? "")",
                      error: true)
        }
    }

    /// Push all favourites + latest watched episode per show.
    func syncAll(favourites: [BangumiItem], history: [HistoryEntry]) async {
        guard isLoggedIn else { return }
        beginBusy()
        defer { endBusy() }
        setStatus("")
        for item in favourites { await syncFavourite(subjectId: item.id) }
        var latest: [Int: Int] = [:]
        for entry in history {
            let number = Int(entry.episodeName.filter { $0.isNumber }) ?? 0
            if number > (latest[entry.item.id] ?? 0) { latest[entry.item.id] = number }
        }
        for (subjectId, number) in latest {
            await syncWatched(subjectId: subjectId, episodeNumber: number)
        }
        if !statusIsError { markSyncDone() }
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
                    .foregroundColor(.green)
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
    /// Fetch watching + completed collections (paged).
    func fetchCollections() async -> [(item: BangumiItem, epStatus: Int,
                                        updatedAt: Date?)] {
        guard isLoggedIn, !username.isEmpty else { return [] }
        var out: [(BangumiItem, Int, Date?)] = []
        for type in [3, 2] {
            var offset = 0
            while offset < 500 {
                let (code, obj) = await request(
                    "GET",
                    "/users/\(username)/collections?subject_type=2&type=\(type)&limit=50&offset=\(offset)")
                guard code == 200,
                      let data = obj["data"] as? [[String: Any]],
                      !data.isEmpty else { break }
                for entry in data {
                    guard let subject = entry["subject"] as? [String: Any],
                          let sid = (subject["id"] as? NSNumber)?.intValue
                            ?? (entry["subject_id"] as? NSNumber)?.intValue
                    else { continue }
                    var dict = subject
                    if let date = subject["date"] { dict["air_date"] = date }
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
                    out.append((item, ep, updated))
                }
                if data.count < 50 { break }
                offset += 50
            }
        }
        return out
    }

    private var baseline: [String: Int] {
        get {
            (UserDefaults.standard.dictionary(forKey: "bangumiBaselineEp")
                as? [String: Int]) ?? [:]
        }
        set { UserDefaults.standard.set(newValue, forKey: "bangumiBaselineEp") }
    }

    /// On every app launch: import Bangumi records. Where both
    /// sides hold different progress, queue a blocking conflict
    /// prompt naming the newer side; the user must choose which
    /// side overwrites the other. One-sided records import or
    /// upload automatically.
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
        let remote = await fetchCollections()
        guard !remote.isEmpty else {
            // Nothing remote yet: push local records up.
            await syncAll(favourites: store.favourites, history: store.history)
            return
        }
        var base = baseline
        for entry in remote {
            let sid = entry.item.id
            let localEp = max(store.watchedMax(bgmId: sid),
                              store.history.filter { $0.item.id == sid }
                                  .map { Int($0.episodeName.filter { $0.isNumber }) ?? 0 }
                                  .max() ?? 0)
            let remoteEp = entry.epStatus
            if !store.isFavourite(entry.item) && sid > 0 {
                store.favourites.append(entry.item)
            }
            if localEp == remoteEp {
                if remoteEp > 0 { store.setWatched(bgmId: sid, upTo: remoteEp) }
                base["\(sid)"] = remoteEp
            } else if localEp == 0 {
                store.setWatched(bgmId: sid, upTo: remoteEp)
                base["\(sid)"] = remoteEp
            } else if remoteEp == 0 {
                await syncWatched(subjectId: sid, episodeNumber: localEp)
                base["\(sid)"] = localEp
            } else if base["\(sid)"] == localEp {
                // Only Bangumi changed since last sync: import.
                store.setWatched(bgmId: sid, upTo: remoteEp)
                base["\(sid)"] = remoteEp
            } else if base["\(sid)"] == remoteEp {
                // Only local changed since last sync: upload.
                await syncWatched(subjectId: sid, episodeNumber: localEp)
                base["\(sid)"] = localEp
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
                if !conflicts.contains(where: { $0.subjectId == sid }) {
                    conflicts.append(BangumiConflict(
                        subjectId: sid, item: entry.item,
                        localEpisode: localEp, remoteEpisode: remoteEp,
                        localNewer: localNewer))
                    conflictTotal = conflictResolved + conflicts.count
                }
            }
        }
        baseline = base
        if conflicts.isEmpty {
            if !statusIsError { markSyncDone() }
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
            store.setWatched(bgmId: conflict.subjectId,
                             upTo: conflict.remoteEpisode)
            var base = baseline
            base["\(conflict.subjectId)"] = conflict.remoteEpisode
            baseline = base
        } else {
            await syncWatched(subjectId: conflict.subjectId,
                              episodeNumber: conflict.localEpisode)
            var base = baseline
            base["\(conflict.subjectId)"] = conflict.localEpisode
            baseline = base
        }
        conflicts.removeAll { $0.subjectId == conflict.subjectId }
        conflictResolved += 1
        if conflicts.isEmpty {
            if !statusIsError { markSyncDone() }
        } else {
            setStatus(bangumiText(
                "尚有 \(conflicts.count) 套紀錄衝突待處理",
                "尚有 \(conflicts.count) 套记录冲突待处理",
                "\(conflicts.count) record conflict(s) remaining",
                "残り \(conflicts.count) 件の記録の競合があります"))
        }
    }

    /// Periodic upload of completed records (every 5 minutes
    /// while the app is open).
    func periodicUpload(store: AppStore) async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 300_000_000_000)
            guard isLoggedIn else { continue }
            for (sidText, episodes) in store.watchedEpisodes {
                guard let sid = Int(sidText), let maxEp = episodes.max()
                else { continue }
                await syncWatched(subjectId: sid, episodeNumber: maxEp)
            }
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
                .foregroundColor(isNewer ? .green : .secondary)
            if isNewer {
                Text(bangumiText("較新", "较新", "Newer", "新しい"))
                    .font(.headline.bold())
                    .foregroundColor(.green)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Color.green.opacity(0.18))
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
                        .foregroundColor(.green)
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
