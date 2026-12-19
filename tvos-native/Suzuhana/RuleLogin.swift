import Foundation
import SwiftUI
import Security

// Per-rule account sign-in (次元城 ciyuancheng needs an account
// before its resources work). Username in UserDefaults, password
// and session cookie in the Keychain. The saved cookie is sent
// with search / chapter / resolve requests to that site (see
// Net). The site is region-blocked from the build environment,
// so the login endpoint follows the MacCMS convention
// (/index.php/user/login.html, user_name/user_pwd) with common
// variants tried in turn; failures surface the site's reason.

enum RuleLogin {
    /// Rules that need an account, by rule name -> site host.
    static let loginRules: [String: String] = ["ciyuancheng": "cycani.org"]

    private static let service = "com.suzuhana.tv.rulelogin"

    static func username(rule: String) -> String {
        UserDefaults.standard.string(forKey: "ruleLoginUser-\(rule)") ?? ""
    }
    static func setUsername(_ value: String, rule: String) {
        UserDefaults.standard.set(value, forKey: "ruleLoginUser-\(rule)")
    }
    static func password(rule: String) -> String? {
        keychainGet("\(rule):password")
    }
    static func setPassword(_ value: String?, rule: String) {
        keychainSet(value, account: "\(rule):password")
    }
    static func cookie(rule: String) -> String? {
        keychainGet("\(rule):cookie")
    }
    static func setCookie(_ value: String?, rule: String) {
        keychainSet(value, account: "\(rule):cookie")
    }
    static func isLoggedIn(rule: String) -> Bool {
        !(cookie(rule: rule) ?? "").isEmpty
    }
    /// Cookie header for requests to a login-rule site.
    static func cookieHeader(for urlString: String) -> String? {
        guard let host = URL(string: urlString)?.host else { return nil }
        for (rule, domain) in loginRules where host.contains(domain) {
            if let cookie = cookie(rule: rule), !cookie.isEmpty {
                return cookie
            }
        }
        return nil
    }

    private static func keychainGet(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    private static func keychainSet(_ value: String?, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard let value, let data = value.data(using: .utf8) else { return }
        var attrs = query
        attrs[kSecValueData as String] = data
        SecItemAdd(attrs as CFDictionary, nil)
    }
}

/// Strings for the revised sign-in messages. Kept local because
/// L10n.swift is outside this change; wording follows the same
/// written-Chinese style as the existing table.
private func ruleLoginText(_ zhHant: String, _ zhHans: String,
                           _ en: String, _ ja: String) -> String {
    switch L.lang {
    case .zhHant: return zhHant
    case .zhHans: return zhHans
    case .en: return en
    case .ja: return ja
    }
}

@MainActor
final class RuleLoginStore: ObservableObject {
    static let shared = RuleLoginStore()
    @Published var busy = false
    @Published var status = ""
    /// Technical detail (HTTP code / site wording) shown in small
    /// type under the plain-language status, never on its own.
    @Published var statusDetail = ""
    @Published var statusIsError = false
    @Published var version = 0   // bump to refresh login state rows

    func logout(rule: String) {
        RuleLogin.setCookie(nil, rule: rule)
        RuleLogin.setPassword(nil, rule: rule)
        status = ""
        statusDetail = ""
        statusIsError = false
        version += 1
    }

    func login(rule: String, baseURL: String,
               username: String, password: String) async -> Bool {
        let user = username.trimmingCharacters(in: .whitespaces)
        guard !user.isEmpty, !password.isEmpty else { return false }
        busy = true
        defer { busy = false; version += 1 }
        status = ruleLoginText("登入中…", "登录中…",
                               "Signing in…", "ログイン中…")
        statusDetail = ""
        statusIsError = false
        RuleLogin.setUsername(user, rule: rule)
        RuleLogin.setPassword(password, rule: rule)
        let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL

        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .always
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        func fetch(_ urlString: String, fields: [URLQueryItem]? = nil)
            async -> (Int, String) {
            guard let url = URL(string: urlString) else { return (0, "") }
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.setValue(Net.ua, forHTTPHeaderField: "User-Agent")
            req.setValue(base + "/", forHTTPHeaderField: "Referer")
            if let fields {
                req.httpMethod = "POST"
                req.setValue("application/x-www-form-urlencoded",
                             forHTTPHeaderField: "Content-Type")
                var comps = URLComponents()
                comps.queryItems = fields
                req.httpBody = comps.percentEncodedQuery?.data(using: .utf8)
            }
            guard let (data, resp) = try? await session.data(for: req) else {
                return (0, "")
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return (code, String(data: data, encoding: .utf8) ?? "")
        }
        func loggedIn(_ body: String) -> Bool {
            ["退出登录", "退出登入", "退出", "logout", "user/index",
             "登录成功", "登入成功", "会员中心", "會員中心"]
                .contains { body.contains($0) }
                && !body.contains("user_pwd")
        }
        /// Plain-language failure plus a technical detail line.
        /// A bare "HTTP 405" tells the user nothing about what to
        /// do next, so every class carries its own retry hint.
        func failure(_ body: String, code: Int)
            -> (message: String, detail: String, informative: Bool) {
            let detail = code > 0 ? "HTTP \(code)" : ""
            func has(_ markers: [String]) -> Bool {
                markers.contains { body.contains($0) }
            }
            if code == 0 {
                return (ruleLoginText(
                    "無法連接站方，請檢查網絡連線後再試。",
                    "无法连接站方，请检查网络连接后再试。",
                    "Could not reach the site. Check the network connection and try again.",
                    "サイトに接続できません。ネットワークを確認して再試行してください。"),
                    detail, true)
            }
            if has(["验证码", "驗證碼", "captcha", "Captcha"]) {
                return (ruleLoginText(
                    "站方要求輸入驗證碼，Apple TV 目前無法完成驗證。請先在手機或電腦登入該站，再回來重試。",
                    "站方要求输入验证码，Apple TV 目前无法完成验证。请先在手机或电脑登录该站，再回来重试。",
                    "The site asks for a captcha, which cannot be completed on Apple TV yet. Sign in on a phone or computer first, then try again here.",
                    "サイトが認証コードを求めています。Apple TV ではまだ完了できません。先にスマホやパソコンでログインしてから再試行してください。"),
                    detail, true)
            }
            if has(["密码错误", "密碼錯誤", "密码不正确", "密碼不正確",
                    "账号或密码", "帳號或密碼"]) {
                return (ruleLoginText(
                    "帳號或密碼不正確，請檢查後重新輸入再試。",
                    "账号或密码不正确，请检查后重新输入再试。",
                    "The account or password is incorrect. Check both and try again.",
                    "アカウントまたはパスワードが正しくありません。確認して再試行してください。"),
                    detail, true)
            }
            if has(["账号不存在", "帳號不存在", "用户不存在",
                    "用戶不存在", "账号未注册", "帳號未註冊"]) {
                return (ruleLoginText(
                    "站方找不到這個帳號，請確認帳號無誤；如尚未註冊，請先在手機或電腦註冊。",
                    "站方找不到这个账号，请确认账号无误；如尚未注册，请先在手机或电脑注册。",
                    "The site has no such account. Check the account name, or register on a phone or computer first.",
                    "このアカウントは存在しません。アカウント名を確認するか、先にスマホやパソコンで登録してください。"),
                    detail, true)
            }
            if has(["不提供服务", "不提供服務", "地区限制", "地區限制"]) {
                return (ruleLoginText(
                    "站方表示目前地區不提供服務，暫時無法登入，請稍後再試。",
                    "站方表示目前地区不提供服务，暂时无法登录，请稍后再试。",
                    "The site says service is unavailable in this region, so sign-in is not possible for now. Try again later.",
                    "この地域ではサービスが提供されていないため、現在ログインできません。後ほど再試行してください。"),
                    detail, true)
            }
            if code == 403 {
                return (ruleLoginText(
                    "站方拒絕存取，可能限制了目前的網絡或地區。請檢查網絡後再試；如持續失敗，可能是站方限制此裝置登入。",
                    "站方拒绝存取，可能限制了目前的网络或地区。请检查网络后再试；如持续失败，可能是站方限制此装置登录。",
                    "The site refused access, possibly restricting this network or region. Check the network and try again; if it keeps failing, the site may block sign-in from this device.",
                    "サイトがアクセスを拒否しました。ネットワークや地域が制限されている可能性があります。ネットワークを確認して再試行してください。"),
                    detail, false)
            }
            if code == 405 {
                return (ruleLoginText(
                    "站方暫時拒絕登入請求，登入方式可能已變更。請稍後再試；如持續失敗，可能是站方限制此裝置登入。",
                    "站方暂时拒绝登录请求，登录方式可能已变更。请稍后再试；如持续失败，可能是站方限制此装置登录。",
                    "The site rejected the sign-in request; its sign-in method may have changed. Try again later; if it keeps failing, the site may block sign-in from this device.",
                    "サイトがログイン要求を拒否しました。ログイン方法が変更された可能性があります。後ほど再試行してください。"),
                    detail, false)
            }
            if let m = Sources.regexMatches(
                #""msg"\s*:\s*"([^"]+)""#, in: body).first, m.count > 1,
               !m[1].isEmpty {
                return (ruleLoginText(
                    "登入未成功：\(m[1])。請檢查帳號與密碼後再試。",
                    "登录未成功：\(m[1])。请检查账号与密码后再试。",
                    "Sign-in did not succeed: \(m[1]). Check the account and password, then try again.",
                    "ログインできませんでした：\(m[1])。アカウントとパスワードを確認して再試行してください。"),
                    detail, true)
            }
            return (ruleLoginText(
                "站方未能完成登入，請稍後再試；如持續失敗，請先在手機或電腦確認帳號可正常登入。",
                "站方未能完成登录，请稍后再试；如持续失败，请先在手机或电脑确认账号可正常登录。",
                "The site could not complete sign-in. Try again later; if it keeps failing, confirm the account signs in on a phone or computer.",
                "サイトでログインを完了できませんでした。後ほど再試行してください。"),
                detail, false)
        }

        _ = await fetch(base + "/")
        // The guessed MacCMS endpoints returned HTTP 405 on
        // cycani.org (POST to a pseudo-static .html route).
        // Discover the real form instead: fetch the login page,
        // parse its <form> action and input names, then submit
        // exactly what the site's own form submits. Fall back
        // to the common MacCMS variants afterwards.
        var attempts: [(String, [URLQueryItem])] = []
        for pagePath in ["/user/login.html", "/index.php/user/login.html",
                         "/index.php/user/login", "/user/login"] {
            let (code, html) = await fetch(base + pagePath)
            guard code == 200, html.contains("user_pwd")
                || html.contains("password") else { continue }
            if let form = Self.parseLoginForm(html: html, base: base,
                                              pagePath: pagePath,
                                              username: user,
                                              password: password) {
                attempts.append(form)
                break
            }
        }
        attempts += [
            ("/index.php/user/login.html",
             [URLQueryItem(name: "user_name", value: user),
              URLQueryItem(name: "user_pwd", value: password)]),
            ("/user/login.html",
             [URLQueryItem(name: "user_name", value: user),
              URLQueryItem(name: "user_pwd", value: password)]),
            ("/index.php/user/login",
             [URLQueryItem(name: "user_name", value: user),
              URLQueryItem(name: "user_pwd", value: password),
              URLQueryItem(name: "verify", value: "")]),
            ("/api.php/user/login",
             [URLQueryItem(name: "user_name", value: user),
              URLQueryItem(name: "user_pwd", value: password)]),
        ]
        var lastFailure: (message: String, detail: String,
                          informative: Bool)?
        var seenPaths = Set<String>()
        for (path, fields) in attempts where !seenPaths.contains(path) {
            seenPaths.insert(path)
            let urlString = path.hasPrefix("http") ? path : base + path
            let (code, body) = await fetch(urlString, fields: fields)
            var ok = loggedIn(body)
            if !ok && code > 0 && code != 405 {
                let (_, probe) = await fetch(base + "/index.php/user/index.html")
                ok = loggedIn(probe)
                if !ok {
                    let (_, probe2) = await fetch(base + "/user/index.html")
                    ok = loggedIn(probe2)
                }
            }
            if ok {
                let cookies = config.httpCookieStorage?.cookies ?? []
                let header = cookies
                    .map { "\($0.name)=\($0.value)" }
                    .joined(separator: "; ")
                guard !header.isEmpty else {
                    lastFailure = failure(body, code: code)
                    continue
                }
                RuleLogin.setCookie(header, rule: rule)
                status = "\(L.t("ruleLoggedIn"))：\(user)"
                statusDetail = ""
                statusIsError = false
                SourceCache.shared.clear()
                return true
            }
            let attemptFailure = failure(body, code: code)
            // Keep the most informative reason, not a later 405:
            // a captcha / wrong-password answer from the real
            // form beats a bare status code from a fallback path.
            if lastFailure == nil || attemptFailure.informative
                || !(lastFailure?.informative ?? false) {
                lastFailure = attemptFailure
            }
            if code == 0 { break }
        }
        RuleLogin.setCookie(nil, rule: rule)
        let finalFailure = lastFailure ?? failure("", code: 0)
        status = "\(L.t("ruleLoginFail"))：\(finalFailure.message)"
        statusDetail = finalFailure.detail
        statusIsError = true
        return false
    }

    /// Parse a login page's form: action URL plus every input,
    /// filling account/password fields by name. Returns the
    /// submission path/URL and fields, or nil if no password
    /// form is present.
    static func parseLoginForm(html: String, base: String,
                               pagePath: String, username: String,
                               password: String)
        -> (String, [URLQueryItem])? {
        let ns = html as NSString
        func matches(_ pattern: String, in text: String) -> [[String]] {
            Sources.regexMatches(pattern, in: text)
        }
        // Find the form that contains a password input.
        let forms = matches(#"(?is)<form[^>]*>(.*?)</form>"#, in: html)
        var formHTML: String?
        var formTag = ""
        for form in forms where form.count > 1
            && (form[1].contains("user_pwd") || form[1].contains("password")) {
            formHTML = form[1]
            if let tag = matches(#"(?is)<form[^>]*>"#, in: form[0]).first?.first {
                formTag = tag
            }
            break
        }
        guard let body = formHTML else { return nil }
        var action = ""
        if let m = matches(#"(?i)action\s*=\s*["']([^"']*)["']"#,
                           in: formTag).first, m.count > 1 {
            action = m[1]
        }
        let target: String
        if action.isEmpty {
            target = pagePath
        } else if action.hasPrefix("http") {
            target = action
        } else if action.hasPrefix("/") {
            target = action
        } else {
            target = "/" + action
        }
        var fields: [URLQueryItem] = []
        var filledUser = false, filledPass = false
        for input in matches(#"(?is)<input[^>]*>"#, in: body) {
            guard let tag = input.first,
                  let nameMatch = matches(
                    #"(?i)name\s*=\s*["']([^"']+)["']"#, in: tag).first,
                  nameMatch.count > 1 else { continue }
            let name = nameMatch[1]
            let lower = name.lowercased()
            var value = ""
            if let v = matches(#"(?i)value\s*=\s*["']([^"']*)["']"#,
                               in: tag).first, v.count > 1 {
                value = v[1]
            }
            if lower.contains("pwd") || lower.contains("password") {
                value = password; filledPass = true
            } else if lower.contains("user") || lower.contains("account")
                        || lower.contains("email") || lower.contains("name") {
                value = username; filledUser = true
            }
            fields.append(URLQueryItem(name: name, value: value))
        }
        _ = ns
        guard filledUser, filledPass else { return nil }
        return (target, fields)
    }
}

/// Sign-in section for one login rule, shown in rule settings.
/// Every control is its own List row (tvOS focus). Sign-out is a
/// separate section below, away from the sign-in button, and
/// asks for confirmation first.
struct RuleLoginSection: View {
    let rule: SourceRule
    @EnvironmentObject var store: AppStore
    @ObservedObject var login = RuleLoginStore.shared
    @State private var username = ""
    @State private var password = ""
    @State private var showLogoutConfirm = false

    var body: some View {
        Group {
            Section("\(rule.name) · \(L.t("ruleLogin"))") {
                Text(L.t("ruleLoginHint"))
                    .font(.subheadline).foregroundColor(.secondary)
                Label(RuleLogin.isLoggedIn(rule: rule.name)
                      ? "\(L.t("ruleLoggedIn"))：\(RuleLogin.username(rule: rule.name))"
                      : L.t("ruleNotLoggedIn"),
                      systemImage: "person.crop.circle.badge.checkmark")
                    .font(.headline)
                    .id(login.version)
                TextField(L.t("ruleAccount"), text: $username)
                SecureField(L.t("rulePassword"), text: $password)
                Button(RuleLogin.isLoggedIn(rule: rule.name)
                       ? ruleLoginText("重新登入", "重新登录",
                                       "Sign in again", "再ログイン")
                       : L.t("ruleLogin")) {
                    Task {
                        let ok = await login.login(
                            rule: rule.name,
                            baseURL: rule.baseURL ?? "https://www.cycani.org/",
                            username: username, password: password)
                        if ok {
                            store.enabledRules.insert(rule.name)
                            password = ""
                        }
                    }
                }
                .disabled(login.busy
                          || username.trimmingCharacters(in: .whitespaces).isEmpty
                          || password.isEmpty)
                // One status at a time: while signing in, only
                // the spinner row shows; afterwards the plain-
                // language result, with any technical code in
                // small type underneath.
                if login.busy {
                    HStack(spacing: 24) {
                        ProgressView()
                        Text(login.status.isEmpty
                             ? ruleLoginText("登入中…", "登录中…",
                                             "Signing in…", "ログイン中…")
                             : login.status)
                            .font(.headline)
                    }
                } else if !login.status.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(login.status,
                              systemImage: login.statusIsError
                                ? "exclamationmark.triangle.fill"
                                : "checkmark.circle.fill")
                            .font(.headline)
                            .foregroundColor(login.statusIsError
                                             ? .orange : .green)
                        if !login.statusDetail.isEmpty {
                            Text(login.statusDetail)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            if RuleLogin.isLoggedIn(rule: rule.name) {
                Section {
                    Button(L.t("bangumiLogout"), role: .destructive) {
                        showLogoutConfirm = true
                    }
                } footer: {
                    Text(ruleLoginText(
                        "登出只會移除這部 Apple TV 上儲存的登入狀態與密碼，此來源將需要重新登入才可使用。",
                        "登出只会移除这台 Apple TV 上储存的登录状态与密码，此来源将需要重新登录才可使用。",
                        "Signing out only removes the sign-in state and password stored on this Apple TV. This source will need a new sign-in.",
                        "ログアウトしても、この Apple TV に保存されたログイン状態とパスワードが削除されるだけです。このソースは再度ログインが必要です。"))
                }
            }
        }
        .onAppear {
            username = RuleLogin.username(rule: rule.name)
            password = RuleLogin.password(rule: rule.name) ?? ""
        }
        .confirmationDialog(
            ruleLoginText("確定要登出「\(rule.name)」？",
                          "确定要登出「\(rule.name)」？",
                          "Sign out of \(rule.name)?",
                          "「\(rule.name)」からログアウトしますか？"),
            isPresented: $showLogoutConfirm,
            titleVisibility: .visible) {
            Button(L.t("bangumiLogout"), role: .destructive) {
                login.logout(rule: rule.name)
                password = ""
            }
            Button(L.t("cancel"), role: .cancel) {}
        } message: {
            Text(ruleLoginText(
                "登出後此來源將無法使用，需要重新輸入帳號與密碼登入。",
                "登出后此来源将无法使用，需要重新输入账号与密码登录。",
                "This source will stop working until you sign in again with the account and password.",
                "ログアウトすると、このソースは再度アカウントとパスワードでログインするまで使えません。"))
        }
    }
}
