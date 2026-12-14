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

@MainActor
final class BangumiSync: ObservableObject {
    static let shared = BangumiSync()

    @Published var username: String = ""
    @Published var status: String = ""
    @Published var busy = false
    @Published var conflicts: [BangumiConflict] = []
    private var syncedWatched: Set<String> = []

    var isLoggedIn: Bool { Self.token() != nil && !username.isEmpty }

    init() {
        username = UserDefaults.standard.string(forKey: "bangumiUsername") ?? ""
        if Self.token() == nil { username = "" }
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
        busy = true
        defer { busy = false }
        Self.saveToken(token)
        let (code, obj) = await request("GET", "/me")
        if code == 200, let name = obj["username"] as? String {
            username = name
            UserDefaults.standard.set(name, forKey: "bangumiUsername")
            status = "\(L.t("bangumiLoggedInAs")) \(name)"
        } else {
            Self.saveToken(nil)
            username = ""
            status = "\(L.t("bangumiSyncFail"))：HTTP \(code) \(obj["description"] as? String ?? "")"
        }
    }

    func logout() {
        Self.saveToken(nil)
        username = ""
        status = ""
        UserDefaults.standard.removeObject(forKey: "bangumiUsername")
    }

    /// Mark a subject as watching (追番 = type 3 在看).
    func syncFavourite(subjectId: Int) async {
        guard isLoggedIn, subjectId > 0 else { return }
        let (code, obj) = await request(
            "POST", "/users/-/collections/\(subjectId)", body: ["type": 3])
        if !(200..<300).contains(code) {
            status = "\(L.t("bangumiSyncFail"))：HTTP \(code) \(obj["description"] as? String ?? "")"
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
            status = "\(L.t("bangumiSyncFail"))：\(L.t("unknown"))"
            return
        }
        let match = data.first {
            (($0["sort"] as? NSNumber)?.intValue ?? -1) == episodeNumber
                || (($0["ep"] as? NSNumber)?.intValue ?? -1) == episodeNumber
        } ?? (episodeNumber <= data.count ? data[episodeNumber - 1] : nil)
        guard let episodeId = (match?["id"] as? NSNumber)?.intValue else {
            status = "\(L.t("bangumiSyncFail"))：\(L.t("unknown"))"
            return
        }
        let (code, obj) = await request(
            "PATCH", "/users/-/collections/\(subjectId)/episodes",
            body: ["episode_id": [episodeId], "type": 2])
        if (200..<300).contains(code) {
            syncedWatched.insert(key)
            status = L.t("bangumiSyncDone")
        } else {
            status = "\(L.t("bangumiSyncFail"))：HTTP \(code) \(obj["description"] as? String ?? "")"
        }
    }

    /// Push all favourites + latest watched episode per show.
    func syncAll(favourites: [BangumiItem], history: [HistoryEntry]) async {
        guard isLoggedIn else { return }
        busy = true
        defer { busy = false }
        for item in favourites { await syncFavourite(subjectId: item.id) }
        var latest: [Int: Int] = [:]
        for entry in history {
            let number = Int(entry.episodeName.filter { $0.isNumber }) ?? 0
            if number > (latest[entry.item.id] ?? 0) { latest[entry.item.id] = number }
        }
        for (subjectId, number) in latest {
            await syncWatched(subjectId: subjectId, episodeNumber: number)
        }
        if !status.contains(L.t("bangumiSyncFail")) {
            status = L.t("bangumiSyncDone")
        }
    }
}

// MARK: - Account settings page (SwiftUI style, same as other pages)

struct BangumiAccountView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject var bangumi = BangumiSync.shared
    @State private var tokenInput = ""

    var body: some View {
        List {
            Section {
                Text(L.t("bangumiAccount")).font(.largeTitle.bold())
            }
            Section {
                Label(bangumi.isLoggedIn
                      ? "\(L.t("bangumiLoggedInAs")) \(bangumi.username)"
                      : L.t("bangumiNotLoggedIn"),
                      systemImage: "person.crop.circle.badge.checkmark")
                    .font(.headline)
                Text(L.t("bangumiHowTo"))
            }
            if !bangumi.isLoggedIn {
                Section {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(L.t("bangumiTokenQR"))
                            .font(.headline)
                        QRCodeView(text: "https://next.bgm.tv/demo/access-token")
                        Text("next.bgm.tv/demo/access-token")
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 8)
                    TextField(L.t("bangumiTokenHint"), text: $tokenInput)
                    Button(L.t("bangumiLogin")) {
                        Task {
                            await bangumi.login(token: tokenInput)
                            tokenInput = ""
                        }
                    }
                    .disabled(bangumi.busy
                              || tokenInput.trimmingCharacters(in: .whitespaces).isEmpty)
                    if bangumi.busy { ProgressView() }
                }
            } else {
                Section {
                    Button(L.t("bangumiSyncNow")) {
                        Task {
                            await bangumi.syncAll(favourites: store.favourites,
                                                  history: store.history)
                        }
                    }
                    .disabled(bangumi.busy)
                    Button(L.t("bangumiLogout"), role: .destructive) {
                        bangumi.logout()
                    }
                    if bangumi.busy { ProgressView() }
                }
            }
            if !bangumi.status.isEmpty {
                Section { Text(bangumi.status).font(.headline) }
            }
        }
        .toolbar(.hidden, for: .navigationBar) // no floating grey title overlay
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
                }
            }
        }
        baseline = base
        if conflicts.isEmpty { status = L.t("bangumiSyncDone") }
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
        status = L.t("bangumiSyncDone")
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
/// must pick a side. States which side is newer.
struct BangumiConflictView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject var bangumi = BangumiSync.shared
    let conflict: BangumiConflict
    var body: some View {
        List {
            Section {
                Label(L.t("bangumiConflictTitle"),
                      systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                    .font(.title2.bold())
                Text(conflict.item.title).font(.headline)
                Text(conflict.localNewer
                     ? L.t("bangumiLocalNewer") : L.t("bangumiRemoteNewer"))
                    .font(.headline).foregroundColor(.orange)
                Text("\(L.t("bangumiLocalProgress"))：\(conflict.localEpisode) \(L.t("episodes"))")
                Text("\(L.t("bangumiRemoteProgress"))：\(conflict.remoteEpisode) \(L.t("episodes"))")
            }
            Section {
                Button(L.t("bangumiOverwriteLocal")) {
                    Task {
                        await bangumi.resolveConflict(
                            conflict, overwriteLocal: true, store: store)
                    }
                }
                Button(L.t("bangumiOverwriteRemote")) {
                    Task {
                        await bangumi.resolveConflict(
                            conflict, overwriteLocal: false, store: store)
                    }
                }
            }
        }
        .onExitCommand { /* must choose; back does nothing */ }
    }
}
