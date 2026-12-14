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

@MainActor
final class RuleLoginStore: ObservableObject {
    static let shared = RuleLoginStore()
    @Published var busy = false
    @Published var status = ""
    @Published var version = 0   // bump to refresh login state rows

    func logout(rule: String) {
        RuleLogin.setCookie(nil, rule: rule)
        RuleLogin.setPassword(nil, rule: rule)
        status = ""
        version += 1
    }

    func login(rule: String, baseURL: String,
               username: String, password: String) async -> Bool {
        let user = username.trimmingCharacters(in: .whitespaces)
        guard !user.isEmpty, !password.isEmpty else { return false }
        busy = true
        defer { busy = false; version += 1 }
        status = L.t("loading")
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
        func failureReason(_ body: String, code: Int) -> String {
            for marker in ["验证码", "驗證碼", "密码错误", "密碼錯誤",
                           "账号不存在", "帳號不存在", "用户不存在",
                           "不提供服务", "不提供服務"] where body.contains(marker) {
                return marker
            }
            if let m = Sources.regexMatches(
                #""msg"\s*:\s*"([^"]+)""#, in: body).first, m.count > 1 {
                return m[1]
            }
            return "HTTP \(code)"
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
        var lastReason = ""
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
                    lastReason = "HTTP \(code)"
                    continue
                }
                RuleLogin.setCookie(header, rule: rule)
                status = "\(L.t("ruleLoggedIn"))：\(user)"
                SourceCache.shared.clear()
                return true
            }
            let reason = failureReason(body, code: code)
            // Keep the most informative reason, not a later 405.
            if lastReason.isEmpty || !reason.hasPrefix("HTTP") {
                lastReason = reason
            }
            if code == 0 { break }
        }
        RuleLogin.setCookie(nil, rule: rule)
        status = "\(L.t("ruleLoginFail"))：\(lastReason)"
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
/// Every control is its own List row (tvOS focus).
struct RuleLoginSection: View {
    let rule: SourceRule
    @EnvironmentObject var store: AppStore
    @ObservedObject var login = RuleLoginStore.shared
    @State private var username = ""
    @State private var password = ""

    var body: some View {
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
            Button(L.t("ruleLogin")) {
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
            if RuleLogin.isLoggedIn(rule: rule.name) {
                Button(L.t("bangumiLogout"), role: .destructive) {
                    login.logout(rule: rule.name)
                }
            }
            if login.busy { ProgressView() }
            if !login.status.isEmpty {
                Text(login.status).font(.headline)
            }
        }
        .onAppear {
            username = RuleLogin.username(rule: rule.name)
            password = RuleLogin.password(rule: rule.name) ?? ""
        }
    }
}
