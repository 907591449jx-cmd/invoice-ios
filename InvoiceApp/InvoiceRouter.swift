import Foundation
import CommonCrypto
import Security

class InvoiceRouter {
    private let fm = FileManager.default
    private let docs: URL
    private let seed: URL
    private let www: URL
    private let work: URL
    private let usersFile: URL
    private let titlesFile: URL
    private let sessionsFile: URL
    private let libraryFile: URL

    private let fetcher: InvoiceFetcher
    private var jobs: [String: Job] = [:]
    private let jobLock = NSLock()

    struct Job {
        var kind: String
        var owner: String
        var state: String = "queued"
        var progress: [String: Any] = [:]
        var result: [String: Any] = [:]
        var error: String = ""
        var cancel = false
        var created: Int64 = 0
    }

    init() {
        docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("invoice", isDirectory: true)
        guard let seedURL = Bundle.main.url(forResource: "seed", withExtension: nil, subdirectory: "data"),
              let wwwURL = Bundle.main.url(forResource: "www", withExtension: nil) else {
            fatalError("资源缺失：data/seed 或 www 没打进 bundle")
        }
        seed = seedURL
        www = wwwURL
        work = docs.appendingPathComponent("downloads", isDirectory: true)
        usersFile = docs.appendingPathComponent("users.json")
        titlesFile = docs.appendingPathComponent("titles.json")
        sessionsFile = docs.appendingPathComponent("sessions.json")
        libraryFile = docs.appendingPathComponent("library.json")
        for dir in [docs, work] {
            if !fm.fileExists(atPath: dir.path) { try? fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        }
        for (srcName, dst) in [("users.json", usersFile), ("titles.json", titlesFile)] {
            if !fm.fileExists(atPath: dst.path) {
                let src = seed.appendingPathComponent(srcName)
                if fm.fileExists(atPath: src.path) { try? fm.copyItem(at: src, to: dst) }
            }
        }
        fetcher = InvoiceFetcher(work: work)
    }

    /// 当前 App 版本（读 Info.plist，改版本只需改那一个地方）
    private var appBuild: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.4.3"
        return "v" + v
    }

    // MARK: - 路由

    func route(_ req: HTTPReq) -> HTTPResp {
        let p = req.path
        if !p.hasPrefix("/api/") { return serveStatic(p, headers: req.headers) }

        if p == "/api/ping" { return .json(["ok": true]) }
        if p == "/api/health" { return .json(["ok": true]) }
        if p == "/api/auth/me" && req.method == "GET" { return authMe(req) }
        if p == "/api/auth/register" && req.method == "POST" { return authRegister(req) }
        if p == "/api/auth/login" && req.method == "POST" { return authLogin(req) }
        if p == "/api/auth/logout" && req.method == "POST" { return authLogout(req) }

        if p == "/api/license/info" && req.method == "GET" { return licenseInfo() }
        if p == "/api/license/activate" && req.method == "POST" { return licenseActivate(req) }

        // 卡密签发：仅管理员
        if p.hasPrefix("/api/issuer/") {
            guard let email = currentEmail(req), let k = findUserKey(email),
                  let rec = users()[k] as? [String: Any], rec["admin"] as? Bool == true else {
                return .json(["ok": false, "error": "仅管理员可用"], status: 403)
            }
            switch (p, req.method) {
            case ("/api/issuer/info", "GET"): return issuerInfo()
            case ("/api/issuer/import", "POST"): return issuerImport(req)
            case ("/api/issuer/forget", "POST"): Issuer.forgetKey(); return .json(["ok": true])
            case ("/api/issuer/token", "POST"): return issuerToken(req)
            case ("/api/issuer/issue", "POST"): return issuerIssue(req)
            case ("/api/issuer/revoke", "POST"): return issuerRevoke(req)
            case ("/api/issuer/delete", "POST"): return issuerDelete(req)
            default: return .json(["ok": false, "error": "不支持的接口"], status: 404)
            }
        }

        if p.hasPrefix("/api/admin/") { return admin(req) }
        if p.hasPrefix("/api/titles/") { return titles(req) }

        guard let email = currentEmail(req) else { return .json(["ok": false], status: 401) }
        guard isApproved(email) else { return .json(["ok": false, "error": "账号未授权"], status: 403) }

        if p == "/api/classify" && req.method == "POST" { return classifyAPI(req) }
        if p == "/api/process" && req.method == "POST" {
            if let blocked = licenseBlocked(email) { return blocked }
            return processAPI(req, email: email)
        }
        if p.hasPrefix("/api/process/status/") && req.method == "GET" { return jobStatus(String(p.dropFirst("/api/process/status/".count)), kind: "process") }
        if p.hasPrefix("/api/process/cancel/") && req.method == "POST" { return jobCancel(String(p.dropFirst("/api/process/cancel/".count))) }
        if p == "/api/amount" && req.method == "POST" {
            if let blocked = licenseBlocked(email) { return blocked }
            return amountAPI(req, email: email)
        }
        if p.hasPrefix("/api/amount/status/") && req.method == "GET" { return jobStatus(String(p.dropFirst("/api/amount/status/".count)), kind: "amount") }
        if p.hasPrefix("/api/download/") && req.method == "GET" {
            if let blocked = licenseBlocked(email) { return blocked }
            return downloadAPI(String(p.dropFirst("/api/download/".count)), email: email)
        }
        if p == "/api/pdf2jpg" && req.method == "POST" { return pdf2jpgAPI(req) }
        if p.hasPrefix("/api/kunlun_zip") && req.method == "POST" { return kunlunZipAPI(req) }
        if p == "/api/library" && req.method == "GET" { return libraryList(email: email) }
        if p == "/api/storage/info" && req.method == "GET" { return storageInfo() }
        if p == "/api/storage/clear" && req.method == "POST" { return storageClear() }
        if p.hasPrefix("/api/library/delete/") && req.method == "POST" { return libraryDelete(String(p.dropFirst("/api/library/delete/".count)), email: email) }
        if p.hasPrefix("/api/library/zip/") && req.method == "GET" {
            if let blocked = licenseBlocked(email) { return blocked }
            return libraryZip(String(p.dropFirst("/api/library/zip/".count)), email: email)
        }

        return .json(["ok": false, "error": "不支持的接口"], status: 404)
    }

    // MARK: - 静态资源

    private func serveStatic(_ path: String, headers: [String: String]) -> HTTPResp {
        var p = path
        if p == "/" || p == "/index.html" { p = "/index.html" }
        else if p == "/login" { p = "/login.html" }
        else if p == "/admin" { p = "/admin.html" }
        else if p == "/titles" { p = "/titles.html" }
        else if p == "/activate" { p = "/activate.html" }
        else if p == "/issuer" {
            // 管理员专用签发页：其他人按 404 处理
            guard let email = cookieEmail(headers), let k = findUserKey(email),
                  let rec = users()[k] as? [String: Any], rec["admin"] as? Bool == true else {
                return HTTPResp(status: 404)
            }
            p = "/issuer.html"
        }
        if p == "/sw.js" { return .data(Data(), type: "text/javascript", extra: ["Cache-Control": "no-store"]) }
        if p == "/manifest.webmanifest" {
            let m: [String: Any] = [
                "name": "电子发票工具", "short_name": "发票工具", "start_url": "/",
                "display": "standalone", "orientation": "portrait",
                "background_color": "#ffffff", "theme_color": "#FFC60A",
                "icons": [
                    ["src": "/icon-192.png", "sizes": "192x192", "type": "image/png"],
                    ["src": "/icon-512.png", "sizes": "512x512", "type": "image/png"]
                ]
            ]
            return .json(m, extra: ["Content-Type": "application/manifest+json"])
        }
        let clean = p.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.contains("..") else { return HTTPResp(status: 404) }
        let file = www.appendingPathComponent(clean)
        guard fm.fileExists(atPath: file.path), var data = try? Data(contentsOf: file) else {
            return HTTPResp(status: 404)
        }
        let ext = file.pathExtension.lowercased()
        let type: String
        switch ext {
        case "html": type = "text/html; charset=utf-8"
        case "png": type = "image/png"
        case "ico": type = "image/x-icon"
        case "js": type = "text/javascript"
        case "css": type = "text/css; charset=utf-8"
        case "svg": type = "image/svg+xml"
        case "webmanifest": type = "application/manifest+json"
        default: type = "application/octet-stream"
        }
        // 页面是 Flask 模板，本地服务代替 Jinja2 渲染这几处变量
        if ext == "html", let src = String(data: data, encoding: .utf8) {
            let rendered = renderTemplate(src, headers: headers)
            if let d = rendered.data(using: .utf8) { data = d }
        }
        return .data(data, type: type, extra: ["Cache-Control": ext == "png" ? "public, max-age=604800" : "no-store"])
    }

    /// 把 templates/*.html 里的 Jinja2 占位符换成实际值（模拟 Flask 的渲染）
    private func renderTemplate(_ src: String, headers: [String: String]) -> String {
        var out = src
        let email = cookieEmail(headers) ?? ""
        let isAdmin: Bool = {
            guard !email.isEmpty, let key = findUserKey(email),
                  let rec = users()[key] as? [String: Any] else { return false }
            return rec["admin"] as? Bool == true
        }()
        // 先处理 {% if is_admin %}...{% else %}...{% endif %}（titles.html 有两处）
        out = resolveIfBlocks(out, isAdmin: isAdmin)
        // base 为空（本地服务根路径就是 /）
        out = out.replacingOccurrences(of: "{{ base }}", with: "")
        // qs 为空
        out = out.replacingOccurrences(of: "{{ qs }}", with: "")
        out = out.replacingOccurrences(of: "{{ '&' if qs else '?' }}", with: "?")
        // build 版本号
        out = out.replacingOccurrences(of: "{{ build }}", with: appBuild)
        // 当前登录用户
        out = out.replacingOccurrences(of: "{{ email }}", with: email)
        // 首屏直出数据：本地交给前端请求 /api
        out = out.replacingOccurrences(of: "{{ (who or '')|tojson }}", with: "null")
        out = out.replacingOccurrences(of: "{{ (init_users|tojson) if init_users else 'null' }}", with: "null")
        out = out.replacingOccurrences(of: "{{ (init|tojson) if init else 'null' }}", with: "null")
        return out
    }

    /// 解析 {% if is_admin %}A{% else %}B{% endif %}，按 isAdmin 保留一个分支
    private func resolveIfBlocks(_ src: String, isAdmin: Bool) -> String {
        let pattern = "\\{%\\s*if\\s+is_admin\\s*%\\}([\\s\\S]*?)\\{%\\s*else\\s*%\\}([\\s\\S]*?)\\{%\\s*endif\\s*%\\}"
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return src }
        var result = src
        // 从后往前替换，避免 range 位移
        let matches = re.matches(in: result, range: NSRange(location: 0, length: (result as NSString).length))
        for m in matches.reversed() {
            let ns = result as NSString
            guard m.numberOfRanges >= 3 else { continue }
            let chosen = isAdmin ? ns.substring(with: m.range(at: 1)) : ns.substring(with: m.range(at: 2))
            result = ns.replacingCharacters(in: m.range, with: chosen)
        }
        // 兼容只有 if 没有 else 的写法
        let simple = "\\{%\\s*if\\s+is_admin\\s*%\\}([\\s\\S]*?)\\{%\\s*endif\\s*%\\}"
        if let re2 = try? NSRegularExpression(pattern: simple, options: []) {
            let ms = re2.matches(in: result, range: NSRange(location: 0, length: (result as NSString).length))
            for m in ms.reversed() {
                let ns = result as NSString
                guard m.numberOfRanges >= 2 else { continue }
                let body = isAdmin ? ns.substring(with: m.range(at: 1)) : ""
                result = ns.replacingCharacters(in: m.range, with: body)
            }
        }
        return result
    }

    /// 从请求头里的 Cookie 取当前登录邮箱（渲染模板用）
    private func cookieEmail(_ headers: [String: String]) -> String? {
        guard let c = headers["cookie"], let sid = sidFromCookie(c) else { return nil }
        return sessions()[sid] as? String
    }

    // MARK: - 授权（卡密）

    /// 授权状态查询：设备码、试用剩余、是否已激活
    private func licenseInfo() -> HTTPResp {
        License.refreshRevokes()          // 打开激活页时顺带更新撤销黑名单
        let st = License.state()
        var d = st.asDict
        d["ok"] = true
        return .json(d)
    }

    /// 激活：提交卡密 → 验签 → 校验设备码 → 落盘
    private func licenseActivate(_ req: HTTPReq) -> HTTPResp {
        var card = ""
        if req.headers["content-type"]?.contains("json") == true {
            card = jsonBody(req)["card"] as? String ?? ""
        } else {
            card = formValue(req, "card")
        }
        card = card.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !card.isEmpty else {
            return .json(["ok": false, "error": "请输入卡密"], status: 400)
        }
        let (ok, msg) = License.activate(card: card)
        guard ok else {
            return .json(["ok": false, "error": msg], status: 400)
        }
        var d = License.state().asDict
        d["ok"] = true
        d["message"] = msg
        return .json(d)
    }

    // MARK: - 卡密签发（管理员）

    private func issuerInfo() -> HTTPResp {
        var d = Issuer.ledgerDict()
        d["ok"] = true
        return .json(d)
    }

    private func issuerImport(_ req: HTTPReq) -> HTTPResp {
        let hex = jsonBody(req)["key"] as? String ?? ""
        let (ok, msg) = Issuer.importKey(hex)
        return .json(ok ? ["ok": true, "public_key": msg] : ["ok": false, "error": msg],
                     status: ok ? 200 : 400)
    }

    private func issuerToken(_ req: HTTPReq) -> HTTPResp {
        Issuer.setGitHubToken(jsonBody(req)["token"] as? String ?? "")
        return .json(["ok": true, "has": Issuer.hasGitHubToken()])
    }

    private func issuerIssue(_ req: HTTPReq) -> HTTPResp {
        let j = jsonBody(req)
        let dev = j["dev"] as? String ?? ""
        let days = (j["days"] as? Int) ?? ((j["days"] as? Double).map { Int($0) } ?? 0)
        let note = (j["note"] as? String ?? "").prefix(60)
        let (ok, result) = Issuer.issue(dev: dev, days: max(0, min(3650, days)), note: String(note))
        if ok { return .json(["ok": true, "result": result]) }
        return .json(["ok": false, "error": "\(result)"], status: 400)
    }

    private func issuerRevoke(_ req: HTTPReq) -> HTTPResp {
        let j = jsonBody(req)
        let (ok, msg) = Issuer.revoke(id: j["id"] as? String ?? "",
                                      note: j["note"] as? String ?? "")
        return .json(["ok": ok, ok ? "message" : "error": msg], status: ok ? 200 : 400)
    }

    /// 删除一条签发记录（只清本机台账，不影响 GitHub 上的撤销黑名单）
    private func issuerDelete(_ req: HTTPReq) -> HTTPResp {
        let j = jsonBody(req)
        let (ok, msg) = Issuer.deleteRecord(id: j["id"] as? String ?? "")
        return .json(["ok": ok, ok ? "message" : "error": msg], status: ok ? 200 : 400)
    }

    /// 受保护功能的授权检查。返回非 nil 表示要拦下来。
    /// 管理员与试用期内放行；到期或未激活返回 402。
    private func licenseBlocked(_ email: String) -> HTTPResp? {
        // 管理员不受限制（自己用不能被锁住）
        if let key = findUserKey(email), let rec = users()[key] as? [String: Any],
           rec["admin"] as? Bool == true {
            return nil
        }
        let st = License.state()
        if st.allowed { return nil }
        var d = st.asDict
        d["ok"] = false
        d["error"] = st.reason.isEmpty ? "需要激活后才能使用" : st.reason
        d["need_license"] = true
        return .json(d, status: 402)
    }

    // MARK: - 账号

    private func users() -> [String: Any] { readJSON(usersFile) ?? [:] }
    private func saveUsers(_ u: [String: Any]) { writeJSON(usersFile, u) }
    private func sessions() -> [String: Any] { readJSON(sessionsFile) ?? [:] }
    private func saveSessions(_ s: [String: Any]) { writeJSON(sessionsFile, s) }
    private func titlesData() -> [String: Any] { readJSON(titlesFile) ?? ["items": [], "candidates": []] }
    private func saveTitles(_ t: [String: Any]) { writeJSON(titlesFile, t) }

    private func findUserKey(_ email: String) -> String? {
        let u = users()
        if u[email] != nil { return email }
        let lower = email.lowercased()
        for k in u.keys where k.lowercased() == lower { return k }
        return nil
    }

    private func statusOf(_ rec: [String: Any]) -> String {
        if rec["admin"] as? Bool == true { return "active" }
        let s = rec["status"] as? String ?? "pending"
        if s == "approved" || s == "active" { return "active" }
        return s
    }

    private func isApproved(_ email: String) -> Bool {
        guard let key = findUserKey(email), let rec = users()[key] as? [String: Any] else { return false }
        return statusOf(rec) == "active"
    }

    private func sidFromCookie(_ c: String) -> String? {
        for part in c.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 && String(kv[0]).trimmingCharacters(in: .whitespaces) == "inv_session" {
                return String(kv[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private func currentEmail(_ req: HTTPReq) -> String? {
        guard let c = req.cookie, let sid = sidFromCookie(c) else { return nil }
        return sessions()[sid] as? String
    }

    private func newSession(_ email: String) -> String {
        var s = sessions()
        let t = randomHex(24)
        s[t] = email
        saveSessions(s)
        return t
    }

    private func setCookie(_ sid: String) -> [String: String] {
        ["Set-Cookie": "inv_session=\(sid); HttpOnly; Path=/; Max-Age=7776000; SameSite=Lax"]
    }

    private func authRegister(_ req: HTTPReq) -> HTTPResp {
        let j = jsonBody(req)
        let email = (j["email"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let pw = j["password"] as? String ?? ""
        guard !email.isEmpty, email.count <= 64, !email.contains(where: { $0.isWhitespace }) else {
            return .json(["ok": false, "error": "账号最多 64 个字符，且不能包含空格"], status: 400)
        }
        guard pw.count >= 6 else { return .json(["ok": false, "error": "密码至少 6 位"], status: 400) }
        var u = users()
        guard findUserKey(email) == nil else { return .json(["ok": false, "error": "该账号已注册，请直接登录"], status: 400) }
        // 卡密机制下注册即用：账号直接放行，付费墙在设备卡密（7 天试用 + 激活）。
        // 老 pending 账号仍走管理员审核（statusOf 不变），此处只影响新注册。
        u[email] = ["pw": hashPW(pw), "created": nowMS(), "status": "approved", "uses": 0, "invoices": 0]
        saveUsers(u)
        return .json(["ok": true, "status": "approved"], extra: setCookie(newSession(email)))
    }

    private func authLogin(_ req: HTTPReq) -> HTTPResp {
        let j = jsonBody(req)
        let email = (j["email"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let pw = j["password"] as? String ?? ""
        guard let key = findUserKey(email), let rec = users()[key] as? [String: Any],
              verifyPW(pw, rec["pw"] as? String ?? "") else {
            return .json(["ok": false, "error": "账号或密码错误"], status: 400)
        }
        return .json(["ok": true, "status": statusOf(rec), "admin": rec["admin"] as? Bool ?? false, "email": key],
                     extra: setCookie(newSession(key)))
    }

    private func authLogout(_ req: HTTPReq) -> HTTPResp {
        if let c = req.cookie, let sid = sidFromCookie(c) {
            var s = sessions(); s.removeValue(forKey: sid); saveSessions(s)
        }
        return .json(["ok": true], extra: ["Set-Cookie": "inv_session=; Path=/; Max-Age=0"])
    }

    private func authMe(_ req: HTTPReq) -> HTTPResp {
        guard let email = currentEmail(req), let key = findUserKey(email),
              let rec = users()[key] as? [String: Any] else { return .json(["ok": false], status: 401) }
        return .json(["ok": true, "email": key, "admin": rec["admin"] as? Bool ?? false,
                      "status": statusOf(rec), "created": rec["created"] ?? 0,
                      "build": appBuild, "uses": rec["uses"] ?? 0, "invoices": rec["invoices"] ?? 0])
    }

    // MARK: - 管理后台

    private func admin(_ req: HTTPReq) -> HTTPResp {
        guard let email = currentEmail(req), let key = findUserKey(email),
              let me = users()[key] as? [String: Any], me["admin"] as? Bool == true else {
            return .json(["ok": false, "error": "需要管理员权限"], status: 403)
        }
        let p = req.path
        var u = users()
        if p == "/api/admin/users" && req.method == "GET" {
            let out: [[String: Any]] = u.map { kv in
                var r: [String: Any] = ["email": kv.key]
                if let d = kv.value as? [String: Any] {
                    for k in ["created", "admin", "status", "note", "uses", "invoices", "lastUse"] {
                        if let x = d[k] { r[k] = x }
                    }
                }
                return r
            }
            return .json(["ok": true, "users": out])
        }
        let j = jsonBody(req)
        if p == "/api/admin/approve" && req.method == "POST", let e = j["email"] as? String, let k = findUserKey(e), var r = u[k] as? [String: Any] {
            r["status"] = "approved"; u[k] = r; saveUsers(u); return .json(["ok": true])
        }
        if p == "/api/admin/pause" && req.method == "POST", let e = j["email"] as? String, let k = findUserKey(e), var r = u[k] as? [String: Any] {
            r["status"] = j["paused"] as? Bool == true ? "paused" : "approved"; u[k] = r; saveUsers(u); return .json(["ok": true])
        }
        if p == "/api/admin/note" && req.method == "POST", let e = j["email"] as? String, let k = findUserKey(e), var r = u[k] as? [String: Any] {
            r["note"] = j["note"] ?? ""; u[k] = r; saveUsers(u); return .json(["ok": true])
        }
        if p == "/api/admin/reset" && req.method == "POST", let e = j["email"] as? String, let k = findUserKey(e), var r = u[k] as? [String: Any], let pw = j["password"] as? String {
            r["pw"] = hashPW(pw); u[k] = r; saveUsers(u); return .json(["ok": true])
        }
        if p == "/api/admin/delete" && req.method == "POST", let e = j["email"] as? String, let k = findUserKey(e) {
            u.removeValue(forKey: k); saveUsers(u); return .json(["ok": true])
        }
        return .json(["ok": false], status: 404)
    }

    // MARK: - 抬头库

    private func titles(_ req: HTTPReq) -> HTTPResp {
        let p = req.path
        if p == "/api/titles/check" && req.method == "POST" { return titlesCheck(req) }
        // 抬头库是本机个人数据：任何登录身份都能用全功能，不做管理员区分
        guard currentEmail(req) != nil else {
            return .json(["ok": false, "error": "请先登录"], status: 401)
        }
        if p == "/api/titles/export" && req.method == "GET" { return titlesExport() }
        if p == "/api/titles/import" && req.method == "POST" { return titlesImport(req) }
        var t = titlesData()
        let j = jsonBody(req)
        if p == "/api/titles/list" && req.method == "GET" { return .json(["ok": true, "items": t["items"] ?? [], "candidates": t["candidates"] ?? []]) }
        if p == "/api/titles/add" && req.method == "POST", let name = j["name"] as? String {
            var items = t["items"] as? [[String: Any]] ?? []
            items.append(["id": randomHex(8), "name": name, "tax_id": j["tax_id"] as? String ?? "", "order": items.count])
            t["items"] = items; saveTitles(t); return .json(["ok": true])
        }
        if p == "/api/titles/delete" && req.method == "POST", let id = j["id"] as? String {
            var items = t["items"] as? [[String: Any]] ?? []
            items.removeAll { ($0["id"] as? String) == id }
            t["items"] = items; saveTitles(t); return .json(["ok": true])
        }
        if p == "/api/titles/sort" && req.method == "POST" {
            let field = j["field"] as? String ?? ""
            var items = t["items"] as? [[String: Any]] ?? []
            switch field {
            case "name":
                items.sort { TitlesIO.normName($0["name"] as? String ?? "") < TitlesIO.normName($1["name"] as? String ?? "") }
            case "tax_id":
                items.sort { TitlesIO.normTax($0["tax_id"] as? String ?? "") < TitlesIO.normTax($1["tax_id"] as? String ?? "") }
            case "added":
                items.sort { (($0["added"] as? Int) ?? 0) > (($1["added"] as? Int) ?? 0) }
            default:
                return .json(["ok": false, "error": "不支持的排序方式"])
            }
            for i in 0..<items.count { items[i]["order"] = i }
            t["items"] = items
            saveTitles(t)
            return .json(["ok": true])
        }
        if p == "/api/titles/move" && req.method == "POST", let id = j["id"] as? String, let dir = j["dir"] as? Int {
            var items = t["items"] as? [[String: Any]] ?? []
            if let idx = items.firstIndex(where: { ($0["id"] as? String) == id }) {
                let to = idx + dir
                if to >= 0 && to < items.count { items.swapAt(idx, to) }
            }
            t["items"] = items; saveTitles(t); return .json(["ok": true])
        }
        if p == "/api/titles/reorder" && req.method == "POST", let ids = j["ids"] as? [String] {
            var items = t["items"] as? [[String: Any]] ?? []
            items.sort { a, b in
                let ai = ids.firstIndex(of: a["id"] as? String ?? "") ?? Int.max
                let bi = ids.firstIndex(of: b["id"] as? String ?? "") ?? Int.max
                return ai < bi
            }
            t["items"] = items; saveTitles(t); return .json(["ok": true])
        }
        if p == "/api/titles/promote" && req.method == "POST", let keys = j["keys"] as? [String] {
            var cands = t["candidates"] as? [[String: Any]] ?? []
            var items = t["items"] as? [[String: Any]] ?? []
            for c in cands where keys.contains(c["key"] as? String ?? "") {
                items.append(["id": randomHex(8), "name": c["name"] ?? "", "tax_id": c["tax_id"] ?? "", "order": items.count])
            }
            cands.removeAll { keys.contains($0["key"] as? String ?? "") }
            t["items"] = items; t["candidates"] = cands; saveTitles(t); return .json(["ok": true])
        }
        if p == "/api/titles/drop" && req.method == "POST", let keys = j["keys"] as? [String] {
            var cands = t["candidates"] as? [[String: Any]] ?? []
            cands.removeAll { keys.contains($0["key"] as? String ?? "") }
            t["candidates"] = cands; saveTitles(t); return .json(["ok": true])
        }
        return .json(["ok": false], status: 404)
    }

    /// 抬头库对比：与网页版 titles.check 语义一致
    ///  - ok / mismatch / unmatched / skip 四态
    ///  - 归一化后比对（全角括号、空白、大小写）
    ///  - 两个维度都不命中时做相似度判断，识别把库内抬头打错字的情况
    ///  - 只有管理员才写候选库、才返回库内期望值
    private func titlesCheck(_ req: HTTPReq) -> HTTPResp {
        let j = jsonBody(req)
        let invoices = j["invoices"] as? [[String: Any]] ?? []
        let temp = j["temp"] as? [[String: Any]] ?? []
        // 抬头库是本机个人数据，不区分身份：候选库与期望值对所有人开放
        var t = titlesData()
        let items = t["items"] as? [[String: Any]] ?? []
        var byName: [String: Set<String>] = [:]
        var byTax: [String: Set<String>] = [:]
        var rawName: [String: String] = [:]
        for it in items {
            let n = TitlesIO.normName(it["name"] as? String ?? "")
            let x = TitlesIO.normTax(it["tax_id"] as? String ?? "")
            if !n.isEmpty { byName[n, default: []].insert(x) }
            if !x.isEmpty { byTax[x, default: []].insert(n) }
            if !n.isEmpty, rawName[n] == nil { rawName[n] = it["name"] as? String ?? n }
        }
        for it in temp {
            let n = TitlesIO.normName(it["name"] as? String ?? "")
            let x = TitlesIO.normTax(it["tax_id"] as? String ?? "")
            if !n.isEmpty || !x.isEmpty {
                if !n.isEmpty { byName[n, default: []].insert(x) }
                if !x.isEmpty { byTax[x, default: []].insert(n) }
                if !n.isEmpty, rawName[n] == nil { rawName[n] = it["name"] as? String ?? n }
            }
        }

        var results: [[String: Any]] = []
        var newCands: [(String, String)] = []
        for inv in invoices {
            let rawN = (inv["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let rawT = (inv["tax_id"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let n = TitlesIO.normName(rawN)
            let tx = TitlesIO.normTax(rawT)
            if n.isEmpty && tx.isEmpty {
                results.append(["status": "skip"])
                continue
            }
            let nameHit = !n.isEmpty && byName[n] != nil
            let taxHit = !tx.isEmpty && byTax[tx] != nil
            // 都不命中时看是不是把库内抬头打错了字
            var near: String?
            if !nameHit && !taxHit && !n.isEmpty {
                for libN in byName.keys where abs(libN.count - n.count) <= 3 {
                    let r = Self.similarity(n, libN)
                    if r >= 0.88, near == nil || r > Self.similarity(n, near!) { near = libN }
                }
            }

            var status: String
            if !nameHit && !taxHit && near == nil {
                status = "unmatched"
                newCands.append((String(rawN.prefix(80)), String(rawT.prefix(20))))
            } else {
                let ok = nameHit && !tx.isEmpty && (byName[n]?.contains(tx) ?? false)
                status = ok ? "ok" : "mismatch"
            }

            var r: [String: Any] = ["status": status, "name": rawN, "tax_id": rawT]
            if status == "mismatch" {
                let reason: String
                if n.isEmpty || tx.isEmpty {
                    reason = "抬头或税号未读到"
                } else if !nameHit && !taxHit {
                    reason = "抬头疑为错别字，且税号不符"
                } else if !nameHit {
                    reason = "抬头不符（税号在库）"
                } else if !taxHit {
                    reason = "税号不符（抬头在库）"
                } else {
                    reason = "抬头与税号不属于同一条记录"
                }
                r["reason"] = reason
                do {
                    var expTaxes: [String] = []
                    var expNames: [String] = []
                    if nameHit {
                        expTaxes = (byName[n] ?? []).filter { !$0.isEmpty }.sorted()
                    } else if taxHit {
                        expNames = (byTax[tx] ?? []).filter { !$0.isEmpty }.sorted().map { rawName[$0] ?? $0 }
                    } else if let nr = near {
                        expNames = [rawName[nr] ?? nr]
                        expTaxes = (byName[nr] ?? []).filter { !$0.isEmpty }.sorted()
                    }
                    r["expect"] = ["tax_ids": expTaxes, "names": expNames]
                }
            }
            results.append(r)
        }

        // 库外抬头写入候选（仅管理员），已有则累加次数
        if !newCands.isEmpty {
            var cands = t["candidates"] as? [[String: Any]] ?? []
            var idx: [String: Int] = [:]
            for (i, c) in cands.enumerated() {
                let k = (c["key"] as? String) ?? TitlesIO.key(c["name"] as? String ?? "", c["tax_id"] as? String ?? "")
                idx[k] = i
            }
            for (rn, rt) in newCands {
                let k = TitlesIO.key(rn, rt)
                if let i = idx[k] {
                    cands[i]["count"] = ((cands[i]["count"] as? Int) ?? 0) + 1
                    cands[i]["seen"] = nowMS()
                } else {
                    idx[k] = cands.count
                    cands.append(["key": k, "name": rn, "tax_id": rt, "count": 1, "seen": nowMS()])
                }
            }
            t["candidates"] = cands
            saveTitles(t)
        }
        return .json(["ok": true, "results": results, "candidates_added": newCands.count])
    }

    /// 两串相似度（等价于 difflib.SequenceMatcher.ratio 的常见近似：2*LCS/总长）
    private static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a), y = Array(b)
        if x.isEmpty && y.isEmpty { return 1 }
        if x.isEmpty || y.isEmpty { return 0 }
        var prev = Array(repeating: 0, count: y.count + 1)
        var cur = prev
        for i in 1...x.count {
            for j in 1...y.count {
                cur[j] = x[i-1] == y[j-1] ? prev[j-1] + 1 : max(prev[j], cur[j-1])
            }
            prev = cur
        }
        return Double(2 * prev[y.count]) / Double(x.count + y.count)
    }


    /// 把取数结果转成前端要的扁平记录
    private func buildRecord(idx: Int, url: String, rec: InvoiceRecord?, wanted: Set<String>) -> [String: Any] {
        var out: [String: Any] = ["url": url, "idx": idx, "error": ""]
        guard let r = rec else {
            out["error"] = "取数失败"
            out["files"] = []
            return out
        }
        for (k, v) in r.meta {
            if v is NSNull { continue }
            out[k] = v
        }
        // 只保留用户勾选的格式（jpg/jpeg/png 视为同一类）
        func norm(_ f: String) -> String {
            let l = f.lowercased()
            return ["jpg", "jpeg", "png"].contains(l) ? "jpg" : l
        }
        let kept = r.files.filter { wanted.contains(norm($0.fmt)) }
        let srcHasJpg = r.files.contains { ["jpg", "jpeg", "png"].contains($0.fmt.lowercased()) }
        let srcHasPdf = r.files.contains { $0.fmt.lowercased() == "pdf" }
        let needJpg = wanted.contains("jpg") && !srcHasJpg && srcHasPdf
        out["files"] = kept.map { $0.fmt.uppercased() }
        out["source"] = r.source
        if let err = r.meta["error"] as? String, !err.isEmpty { out["error"] = err }
        // 下载清单：勾选的格式；若需从 PDF 转图且没勾 PDF，把 PDF 也带上（仅作转换源，不落盘）
        var dl = kept
        if needJpg && !wanted.contains("pdf"),
           let pdfFile = r.files.first(where: { $0.fmt.lowercased() == "pdf" }) {
            dl.append(pdfFile)
        }
        out["_files"] = dl.map { ["fmt": $0.fmt, "url": $0.url, "data": $0.data?.base64EncodedString() ?? ""] as [String: Any] }
        out["_needJpg"] = needJpg
        // 一个所选格式都没有、也不能转图 → 判失败，避免「没文件的票」算成功
        if kept.isEmpty && !needJpg && (out["error"] as? String ?? "").isEmpty {
            out["error"] = "所选格式该来源未提供"
        }
        return out
    }

    // MARK: - 取数接口

    private func formValue(_ req: HTTPReq, _ key: String) -> String {
        let s = String(data: req.body, encoding: .utf8) ?? ""
        if req.headers["content-type"]?.contains("json") == true {
            return (jsonBody(req)[key] as? String) ?? ""
        }
        for pair in s.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2, String(kv[0]) == key {
                return String(kv[1]).removingPercentEncoding ?? String(kv[1])
            }
        }
        return ""
    }

    /// 解析同名多值表单字段（如 formats=pdf&formats=xml&formats=ofd）
    private func formValues(_ req: HTTPReq, _ key: String) -> [String] {
        if req.headers["content-type"]?.contains("json") == true {
            let j = jsonBody(req)
            if let arr = j[key] as? [String] { return arr }
            if let s = j[key] as? String { return s.split(separator: ",").map(String.init) }
            return []
        }
        let s = String(data: req.body, encoding: .utf8) ?? ""
        var out: [String] = []
        for pair in s.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2, String(kv[0]) == key {
                out.append(String(kv[1]).removingPercentEncoding ?? String(kv[1]))
            }
        }
        return out
    }

    private func classifyAPI(_ req: HTTPReq) -> HTTPResp {
        let raw = req.headers["content-type"]?.contains("json") == true ? (jsonBody(req)["urls"] as? String ?? "") : formValue(req, "urls")
        let urls = fetcher.extractLinks(raw)
        var types: [String: Int] = [:]
        for u in urls {
            let t = fetcher.classify(u)
            types[t] = (types[t] ?? 0) + 1
        }
        return .json(["count": urls.count, "types": types])
    }

    private func processAPI(_ req: HTTPReq, email: String) -> HTTPResp {
        let raw = req.headers["content-type"]?.contains("json") == true ? (jsonBody(req)["urls"] as? String ?? "") : formValue(req, "urls")
        let urls = fetcher.extractLinks(raw)
        guard !urls.isEmpty else { return .json(["error": "没有提供链接"], status: 400) }
        // 前端勾选的格式：pdf / xml / ofd / jpg，多值提交；没传就默认前三种
        let picked = Set(formValues(req, "formats").map { $0.lowercased() })
        let wanted = picked.isEmpty ? Set(["pdf", "xml", "ofd"]) : picked
        // 「按购买方分文件夹」：前端传 1/0，之前完全没接，导致无条件分层
        let byBuyerRaw = req.headers["content-type"]?.contains("json") == true
            ? String(describing: jsonBody(req)["by_buyer"] ?? "")
            : formValue(req, "by_buyer")
        let byBuyer = byBuyerRaw == "1" || byBuyerRaw == "true"
        let jid = randomHex(12)
        jobLock.lock()
        let cutoff: Int64 = nowMS() - 86_400_000
        jobs = jobs.filter { (_, j) in
            let finished = j.state == "done" || j.state == "error"
            return !(finished && j.created > 0 && j.created < cutoff)
        }
        if jobs.count > 60 {
            let done = jobs.filter { $0.value.state == "done" || $0.value.state == "error" }
                .sorted { $0.value.created < $1.value.created }
            for (k, _) in done.prefix(jobs.count - 60) { jobs.removeValue(forKey: k) }
        }
        jobs[jid] = Job(kind: "process", owner: email, state: "queued", created: nowMS())
        jobLock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            self.runProcess(jid: jid, urls: urls, wanted: wanted, byBuyer: byBuyer, email: email)
        }
        return .json(["job": jid])
    }

    private func runProcess(jid: String, urls: [String], wanted: Set<String>, byBuyer: Bool, email: String) {
        updateJob(jid) { $0.state = "running" }
        let token = randomHex(10)
        let out = work.appendingPathComponent(token, isDirectory: true)
        try? fm.createDirectory(at: out, withIntermediateDirectories: true)
        let total = urls.count

        // 提速策略（对齐 Python 版）：预探测跳板并发、非诺诺来源 6 路并发、
        // 诺诺单独 2 路并发 + 全局限速（1.4s 自适应），避免被源站限流。
        let urlBox = URLBox(urls)
        // 等待上限按条数估算：固定 30s 会把 40 张诺诺的正常批次截断成「已取消」
        let stageTimeout = max(30, total * 3) + 60

        // 1) 预探测跳板链接（cha.php 这类），并发 12 路
        let probeIdx = urls.indices.filter { fetcher.needsProbe(urls[$0]) }
        if !probeIdx.isEmpty {
            let sem = DispatchSemaphore(value: 12)
            let grp = DispatchGroup()
            for i in probeIdx {
                sem.wait(); grp.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { sem.signal(); grp.leave() }
                    if let real = self.fetcher.probeRedirect(urls[i]) { urlBox.set(i, real) }
                }
            }
            _ = grp.wait(timeout: .now() + .seconds(min(30, stageTimeout)))
        }

        // 2) 分组：诺诺单独限速，其他来源并发
        var nuonuoIdx: [Int] = []
        var otherIdx: [Int] = []
        for i in urls.indices {
            if fetcher.classify(urlBox.get(i)) == "nuonuo" { nuonuoIdx.append(i) } else { otherIdx.append(i) }
        }
        let throttle = NuonuoThrottle()
        throttle.primeForBatch(nuonuoIdx.count)
        let recBox = RecordBox(count: total)

        // 3) 非诺诺来源：6 路并发（对石化/直链足够快，又不触发站点限流）
        if !otherIdx.isEmpty {
            let sem = DispatchSemaphore(value: 6)
            let grp = DispatchGroup()
            for i in otherIdx {
                if jobCancelled(jid) { break }
                sem.wait(); grp.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { sem.signal(); grp.leave() }
                    let r = self.fetcher.resolve(url: urlBox.get(i))
                    let done = recBox.put(i, self.buildRecord(idx: i + 1, url: urls[i], rec: r, wanted: wanted))
                    self.updateJob(jid) { $0.progress = ["done": done, "total": total] }
                }
            }
            _ = grp.wait(timeout: .now() + .seconds(stageTimeout))
        }

        // 4) 诺诺：2 路并发 + 全局限速（限速器内部会 sleep，天然控速）
        if !nuonuoIdx.isEmpty {
            let sem = DispatchSemaphore(value: 2)
            let grp = DispatchGroup()
            for i in nuonuoIdx {
                if jobCancelled(jid) { break }
                sem.wait(); grp.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { sem.signal(); grp.leave() }
                    let r = self.fetcher.resolve(url: urlBox.get(i), throttle: throttle)
                    let done = recBox.put(i, self.buildRecord(idx: i + 1, url: urls[i], rec: r, wanted: wanted))
                    self.updateJob(jid) { $0.progress = ["done": done, "total": total] }
                }
            }
            _ = grp.wait(timeout: .now() + .seconds(stageTimeout))
        }

        // 5) 首轮失败的重试一次（网络抖动/瞬时限流多数能救回）
        let failedIdx = (0..<total).filter { i in
            guard let r = recBox.get(i) else { return true }
            return !(r["error"] as? String ?? "").isEmpty
        }
        if !failedIdx.isEmpty && !jobCancelled(jid) {
            for i in failedIdx {
                if jobCancelled(jid) { break }
                Thread.sleep(forTimeInterval: 0.25)
                let isNuonuo = fetcher.classify(urlBox.get(i)) == "nuonuo"
                if let rec = fetcher.resolve(url: urlBox.get(i), throttle: isNuonuo ? throttle : nil) {
                    let built = buildRecord(idx: i + 1, url: urls[i], rec: rec, wanted: wanted)
                    if (built["error"] as? String ?? "").isEmpty { recBox.set(i, built) }
                }
            }
        }
        var records: [[String: Any]?] = []
        for i in 0..<total { records.append(recBox.get(i)) }

        // 按原顺序整理（取消时没跑到的补一条「已取消」，让用户知道剩下没处理）
        var manifest: [[String: Any]] = []
        for i in 0..<total {
            if let r = records[i] {
                manifest.append(r)
            } else {
                let why = jobCancelled(jid) ? "已取消" : "处理超时未完成"
                manifest.append(["url": urls[i], "idx": i + 1, "error": why, "files": []])
            }
        }
        // 落盘 + 打包：序号必须在下盘前算好，否则文件名用的是数组下标（含失败项）会和列表错位
        var saved = manifest
        var seqCounter = 0
        for i in 0..<saved.count {
            if (saved[i]["error"] as? String ?? "").isEmpty {
                seqCounter += 1
                saved[i]["seq"] = seqCounter
            } else {
                saved[i].removeValue(forKey: "seq")
            }
        }
        let packed = fetcher.saveAndPack(token: token, manifest: &saved, out: out, saveFmts: wanted, byBuyer: byBuyer)
        // 前端要的 manifest：去掉内部 _files
        var publicManifest: [[String: Any]] = []
        for var m in saved {
            m.removeValue(forKey: "_files")
            publicManifest.append(m)
        }
        let ok = publicManifest.filter { ($0["error"] as? String ?? "").isEmpty }.count
        let amount: Double = publicManifest.compactMap { $0["amount"] as? Double }.reduce(0, +)
        let zipPath = work.appendingPathComponent(token + ".zip")
        if let data = packed, (try? data.write(to: zipPath)) != nil {
            saveTokenMeta(token, ["owner": email, "amount": amount, "buyer": zipBuyer(publicManifest)])
            addToLibrary(token, manifest: publicManifest, owner: email)
        }
        updateJob(jid) { j in
            j.state = "done"
            j.result = ["token": token,
                        "summary": ["total": publicManifest.count, "ok": ok, "fail": publicManifest.count - ok, "amount": amount],
                        "manifest": publicManifest,
                        "timings": ["total_s": 0]]
        }
    }

    private func amountAPI(_ req: HTTPReq, email: String) -> HTTPResp {
        let raw = req.headers["content-type"]?.contains("json") == true ? (jsonBody(req)["urls"] as? String ?? "") : formValue(req, "urls")
        let urls = fetcher.extractLinks(raw)
        if urls.isEmpty { return .json(["amounts": [:], "buyers": [:], "tax_ids": [:]]) }
        let jid = randomHex(12)
        jobLock.lock()
        jobs[jid] = Job(kind: "amount", owner: email, state: "queued", created: nowMS())
        jobLock.unlock()
        DispatchQueue.global(qos: .userInitiated).async {
            self.runAmount(jid: jid, urls: urls)
        }
        return .json(["job": jid])
    }

    private func runAmount(jid: String, urls: [String]) {
        updateJob(jid) { $0.state = "running" }
        let total = urls.count
        let urlBox = URLBox(urls)
        // 阶段等待上限按条数估算，避免固定 30s 把正常批次截断成「已取消」
        let stageTimeout = max(30, total * 3) + 60

        // 1) 跳板预探测（10 路并发）：把 cha.php 这类链接先解成真实地址
        let probeIdx = urls.indices.filter { fetcher.needsProbe(urls[$0]) }
        if !probeIdx.isEmpty {
            let sem = DispatchSemaphore(value: 10)
            let grp = DispatchGroup()
            for i in probeIdx {
                sem.wait(); grp.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { sem.signal(); grp.leave() }
                    if let real = self.fetcher.probeRedirect(urls[i]) { urlBox.set(i, real) }
                }
            }
            _ = grp.wait(timeout: .now() + .seconds(min(60, stageTimeout)))
        }

        // 2) 分组：诺诺单独限速，其余并发；并发度比下载流程更保守（合计只取元数据）
        var nuonuoIdx: [Int] = []
        var otherIdx: [Int] = []
        for i in urls.indices {
            if fetcher.classify(urlBox.get(i)) == "nuonuo" { nuonuoIdx.append(i) } else { otherIdx.append(i) }
        }
        let throttle = NuonuoThrottle()
        throttle.primeForBatch(nuonuoIdx.count)
        let box = AmountBox()

        // 3) 非诺诺来源：4 路并发（比下载少，避免与下载流程叠加打满源站）
        if !otherIdx.isEmpty {
            let sem = DispatchSemaphore(value: 4)
            let grp = DispatchGroup()
            for i in otherIdx {
                if jobCancelled(jid) { break }
                sem.wait(); grp.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { sem.signal(); grp.leave() }
                    let r = self.fetcher.resolve(url: urlBox.get(i), metaOnly: true)
                    let done = box.put(urls[i], r)
                    self.updateJob(jid) { $0.progress = ["done": done, "total": total] }
                }
            }
            _ = grp.wait(timeout: .now() + .seconds(stageTimeout))
        }

        // 4) 诺诺：2 路并发 + 全局限速（这是之前合计失败的根因：没限速被源站拦）
        if !nuonuoIdx.isEmpty {
            let sem = DispatchSemaphore(value: 2)
            let grp = DispatchGroup()
            for i in nuonuoIdx {
                if jobCancelled(jid) { break }
                sem.wait(); grp.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { sem.signal(); grp.leave() }
                    let r = self.fetcher.resolve(url: urlBox.get(i), metaOnly: true, throttle: throttle)
                    let done = box.put(urls[i], r)
                    self.updateJob(jid) { $0.progress = ["done": done, "total": total] }
                }
            }
            _ = grp.wait(timeout: .now() + .seconds(stageTimeout))
        }

        // 5) 没拿到金额的串行补一次（网络抖动 / 瞬时限流多数能救回）
        let missing = (0..<total).filter { box.amount(of: urls[$0]) == nil }
        for i in missing {
            if jobCancelled(jid) { break }
            Thread.sleep(forTimeInterval: 0.25)
            let isNN = fetcher.classify(urlBox.get(i)) == "nuonuo"
            if let r = fetcher.resolve(url: urlBox.get(i), metaOnly: true, throttle: isNN ? throttle : nil),
               (r.meta["amount"] as? Double) != nil {
                _ = box.put(urls[i], r)
            }
        }

        let snap = box.snapshot()
        updateJob(jid) {
            $0.state = "done"
            $0.result = ["amounts": snap.amounts, "buyers": snap.buyers, "tax_ids": snap.taxIds]
        }
    }

    private func jobStatus(_ jid: String, kind: String) -> HTTPResp {
        jobLock.lock()
        guard let j = jobs[jid], j.kind == kind else {
            jobLock.unlock()
            return .json(["state": "error", "error": "任务不存在或已过期"], status: 404)
        }
        let state = j.state
        let progress = j.progress
        let result = j.result
        let error = j.error
        jobLock.unlock()
        if state == "queued" || state == "running" { return .json(["state": state, "progress": progress]) }
        if state == "error" { return .json(["state": "error", "error": error]) }
        var out: [String: Any] = ["state": "done", "progress": progress]
        for (k, v) in result { out[k] = v }
        return .json(out)
    }

    private func jobCancel(_ jid: String) -> HTTPResp {
        updateJob(jid) { $0.cancel = true }
        return .json(["ok": true])
    }

    private func updateJob(_ jid: String, _ block: (inout Job) -> Void) {
        jobLock.lock()
        if var j = jobs[jid] { block(&j); jobs[jid] = j }
        jobLock.unlock()
    }

    private func jobCancelled(_ jid: String) -> Bool {
        jobLock.lock()
        let c = jobs[jid]?.cancel ?? false
        jobLock.unlock()
        return c
    }

    // MARK: - 下载 / 转图 / 昆仑 / 发票库

    private func saveTokenMeta(_ token: String, _ meta: [String: Any]) {
        writeJSON(work.appendingPathComponent(token + ".json"), meta)
    }

    private func tokenMeta(_ token: String) -> [String: Any]? {
        readJSON(work.appendingPathComponent(token + ".json"))
    }

    // MARK: - 抬头导入导出

    /// 导出全部抬头为 xlsx（两列：抬头名称、税号）
    private func titlesExport() -> HTTPResp {
        let items = titlesData()["items"] as? [[String: Any]] ?? []
        let rows = items.map { (name: $0["name"] as? String ?? "", tax: $0["tax_id"] as? String ?? "") }
        // 用随包的网页版 xlsx 作模板：结构与网页版完全一致，iOS 预览不会报 912
        let tpl = Bundle.main.url(forResource: "tpl", withExtension: "xlsx", subdirectory: "data")
            .flatMap { try? Data(contentsOf: $0) }
        let data = TitlesIO.makeXlsx(rows: rows, template: tpl)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        let name = "抬头库_\(f.string(from: Date())).xlsx"
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "titles.xlsx"
        let cd = "attachment; filename=\"titles.xlsx\"; filename*=UTF-8''\(encoded)"
        return .data(data, type: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                     extra: ["Content-Disposition": cd])
    }

    /// 导入抬头：只新增，重复（归一化后比对）跳过，不覆盖不删除
    private func titlesImport(_ req: HTTPReq) -> HTTPResp {
        guard req.body.count <= 5_000_000 else {
            return .json(["ok": false, "error": "文件不能超过 5MB"], status: 400)
        }
        guard let file = multipartFile(req) else {
            let ct = (req.headers["content-type"] ?? "无").prefix(48)
            return .json(["ok": false, "error": "没有收到上传文件（\(req.body.count) 字节，\(ct)）"], status: 400)
        }
        let pairs = TitlesIO.parse(data: file.data, filename: file.name)
        guard !pairs.isEmpty else {
            let note = TitlesIO.diagnose(data: file.data, filename: file.name)
            return .json(["ok": false, "error": "文件里没有可识别的抬头数据（\(note)）"], status: 400)
        }
        guard pairs.count <= 5000 else {
            return .json(["ok": false, "error": "单次最多导入 5000 条"], status: 400)
        }
        var t = titlesData()
        var items = t["items"] as? [[String: Any]] ?? []
        var existing = Set(items.map { TitlesIO.key($0["name"] as? String ?? "", $0["tax_id"] as? String ?? "") })
        var minOrder = items.compactMap { $0["order"] as? Int }.min() ?? 0
        var added = 0, dup = 0, invalid = 0
        var newlyAdded: [String] = []
        for p in pairs {
            let name = p.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let tax = TitlesIO.normTax(p.tax)
            guard !name.isEmpty, !tax.isEmpty else { invalid += 1; continue }
            let k = TitlesIO.key(name, tax)
            guard !existing.contains(k) else { dup += 1; continue }
            minOrder -= 1
            items.append(["id": randomHex(8), "name": name, "tax_id": tax,
                          "added": nowMS(), "order": minOrder])
            existing.insert(k)
            newlyAdded.append(k)
            added += 1
        }
        t["items"] = items
        // 已入库的从候选里移除
        if !newlyAdded.isEmpty {
            var cands = t["candidates"] as? [[String: Any]] ?? []
            let set = Set(newlyAdded)
            cands.removeAll { set.contains(TitlesIO.key($0["name"] as? String ?? "", $0["tax_id"] as? String ?? "")) }
            t["candidates"] = cands
        }
        saveTitles(t)
        return .json(["ok": true, "added": added, "dup": dup, "invalid": invalid, "count": items.count])
    }

    /// 从 multipart/form-data 里取出第一个文件。
    /// 注意：Safari 对中文文件名会用 filename*=UTF-8'' 编码，只认 filename=" 会取不到。
    private func multipartFile(_ req: HTTPReq) -> (name: String, data: Data)? {
        let body = req.body
        let ct = req.headers["content-type"] ?? ""
        guard ct.lowercased().contains("multipart/form-data") else { return nil }

        // 边界串
        guard let bRange = ct.range(of: "boundary=") else { return nil }
        var boundary = String(ct[bRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        if let semi = boundary.firstIndex(of: ";") { boundary = String(boundary[..<semi]).trimmingCharacters(in: .whitespaces) }
        if boundary.hasPrefix("\"") { boundary = String(boundary.dropFirst().dropLast()) }
        guard !boundary.isEmpty else { return nil }

        // 文件名：先 filename="..."，再退回 filename*=UTF-8''...
        var filename = "upload.bin"
        if let r = body.range(of: Data("filename=\"".utf8)) {
            let st = r.upperBound
            if let e = body.range(of: Data("\"".utf8), options: [], in: st..<body.endIndex) {
                let raw = String(data: body[st..<e.lowerBound], encoding: .utf8) ?? ""
                if !raw.isEmpty { filename = raw }
            }
        } else if let r = body.range(of: Data("filename*=UTF-8''".utf8)) {
            let st = r.upperBound
            if let e = body.range(of: Data("\r\n".utf8), options: [], in: st..<body.endIndex) {
                let enc = String(data: body[st..<e.lowerBound], encoding: .utf8) ?? ""
                let dec = enc.removingPercentEncoding ?? enc
                if !dec.isEmpty { filename = dec }
            }
        }

        // 内容：第一个空行之后，到 \r\n--boundary
        guard let hdrEnd = body.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let contentStart = hdrEnd.upperBound
        let endMark = Data("\r\n--\(boundary)".utf8)
        if let endR = body.range(of: endMark, options: [], in: contentStart..<body.endIndex) {
            guard endR.lowerBound >= contentStart else { return nil }
            return (filename, body.subdata(in: contentStart..<endR.lowerBound))
        }
        // 没有结束边界（少见）：把剩下全部当文件内容
        return (filename, body.subdata(in: contentStart..<body.endIndex))
    }

    /// 打包后的显示名：购买方只有一家就用公司名，多家用「N家购买方」
    private func zipBuyer(_ manifest: [[String: Any]]) -> String {
        var names: [String] = []
        for m in manifest {
            guard (m["error"] as? String ?? "").isEmpty else { continue }
            let b = (m["buyer"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let key = b.isEmpty ? "未识别购买方" : b
            if !names.contains(key) { names.append(key) }
        }
        if names.isEmpty { return "未识别购买方" }
        return names.count == 1 ? names[0] : "\(names.count)家购买方"
    }

    /// 本地下载目录占用：文件数 + 总字节数 + 历史条数
    private func storageInfo() -> HTTPResp {
        var files = 0
        var bytes: Int64 = 0
        if let en = fm.enumerator(at: work, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for case let u as URL in en {
                let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                if v?.isRegularFile == true {
                    files += 1
                    bytes += Int64(v?.fileSize ?? 0)
                }
            }
        }
        let libCount = (readJSON(libraryFile)?["items"] as? [[String: Any]])?.count ?? 0
        return .json(["ok": true, "files": files, "bytes": bytes, "library": libCount])
    }

    /// 清理下载缓存：删 downloads 下所有发票文件与压缩包，并清空历史记录。
    /// 不动 users.json / titles.json / sessions.json——账号和抬头库必须保留。
    private func storageClear() -> HTTPResp {
        var removed = 0
        if let items = try? fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil) {
            for u in items {
                if (try? fm.removeItem(at: u)) != nil { removed += 1 }
            }
        }
        writeJSON(libraryFile, ["items": [[String: Any]]()])
        return .json(["ok": true, "removed": removed])
    }

    private func downloadAPI(_ token: String, email: String) -> HTTPResp {
        let meta = tokenMeta(token) ?? [:]
        guard (meta["owner"] as? String ?? "") == email else { return .json(["ok": false], status: 403) }
        let zip = work.appendingPathComponent(token + ".zip")
        guard let data = try? Data(contentsOf: zip) else { return HTTPResp(status: 404) }
        // 与网页版一致：月.日_总金额元_购买方.zip（日期取当天）
        let cal = Calendar.current
        let now = Date()
        let month = cal.component(.month, from: now)
        let day = cal.component(.day, from: now)
        let amount = meta["amount"] as? Double ?? 0
        var buyer = meta["buyer"] as? String ?? "未识别购买方"
        for ch in ["/", "\\", ":", "*", "?", "\"", "<", ">", "|"] {
            buyer = buyer.replacingOccurrences(of: ch, with: "_")
        }
        if buyer.trimmingCharacters(in: .whitespaces).isEmpty { buyer = "未识别购买方" }
        let name = String(format: "%d.%d_%.2f元_%@.zip", month, day, amount, buyer)
        // 中文文件名必须走 filename*=UTF-8''<百分号编码>，且只保留 ASCII 不编码字符
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? "invoices.zip"
        let cd = "attachment; filename=\"invoices.zip\"; filename*=UTF-8''\(encoded)"
        return .data(data, type: "application/zip", extra: ["Content-Disposition": cd])
    }

    private func pdf2jpgAPI(_ req: HTTPReq) -> HTTPResp {
        guard req.body.count <= 20 * 1024 * 1024 else {
            return .json(["ok": false, "error": "文件超过 20MB"], status: 400)
        }
        guard let data = bodyData(req), data.count > 5, data.prefix(5) == Data("%PDF-".utf8) else {
            return .json(["ok": false, "error": "不是有效的 PDF 文件"], status: 400)
        }
        guard let jpg = fetcher.pdfToJpg(data) else {
            return .json(["ok": false, "error": "转换失败"], status: 400)
        }
        return .data(jpg, type: "image/jpeg")
    }

    private func kunlunZipAPI(_ req: HTTPReq) -> HTTPResp {
        let url = formValue(req, "url")
        guard !url.isEmpty, let data = fetcher.downloadBytes(url) else {
            return .json(["ok": false, "error": "下载失败"], status: 400)
        }
        return .data(data, type: "application/zip")
    }

    private func libraryList(email: String) -> HTTPResp {
        let lib = readJSON(libraryFile)?["items"] as? [[String: Any]] ?? []
        let mine = lib.filter { ($0["owner"] as? String ?? "") == email }
        return .json(["ok": true, "items": mine])
    }

    private func addToLibrary(_ token: String, manifest: [[String: Any]], owner: String) {
        var lib = readJSON(libraryFile) ?? [:]
        var items = lib["items"] as? [[String: Any]] ?? []
        let amount = manifest.compactMap { ($0["meta"] as? [String: Any])?["amount"] as? Double }.reduce(0, +)
        items.insert(["token": token, "owner": owner, "count": manifest.count, "amount": amount,
                      "date": nowMS()], at: 0)
        if items.count > 200 { items = Array(items.prefix(200)) }
        lib["items"] = items
        writeJSON(libraryFile, lib)
    }

    private func libraryDelete(_ token: String, email: String) -> HTTPResp {
        var lib = readJSON(libraryFile) ?? [:]
        var items = lib["items"] as? [[String: Any]] ?? []
        guard let item = items.first(where: { ($0["token"] as? String) == token }),
              (item["owner"] as? String ?? "") == email else { return .json(["ok": false], status: 403) }
        items.removeAll { ($0["token"] as? String) == token }
        lib["items"] = items; writeJSON(libraryFile, lib)
        try? fm.removeItem(at: work.appendingPathComponent(token + ".zip"))
        try? fm.removeItem(at: work.appendingPathComponent(token + ".json"))
        try? fm.removeItem(at: work.appendingPathComponent(token))
        return .json(["ok": true])
    }

    private func libraryZip(_ token: String, email: String) -> HTTPResp {
        return downloadAPI(token, email: email)
    }

    // MARK: - 工具

    private func bodyData(_ req: HTTPReq) -> Data? {
        // multipart /api/pdf2jpg：前端用 FormData 传 file，简单提取原始字节中的 PDF 部分
        let d = req.body
        if d.count < 5 { return nil }
        // 找 %PDF 起点和 %%EOF 终点
        let marker = Data("%PDF".utf8)
        if let start = d.range(of: marker)?.lowerBound {
            let end = d.range(of: Data("%%EOF".utf8), options: .backwards)?.upperBound ?? d.endIndex
            if end > start { return Data(d[start..<end]) }
        }
        return nil
    }

    private func jsonBody(_ req: HTTPReq) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] ?? [:]
    }

    private func readJSON(_ url: URL) -> [String: Any]? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    private func writeJSON(_ url: URL, _ obj: Any) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) else { return }
        try? d.write(to: url, options: .atomic)
    }

    private func hashPW(_ pw: String) -> String {
        let salt = randomHex(16)
        return salt + ":" + Scrypt.hash(password: pw, salt: salt)
    }

    private func verifyPW(_ pw: String, _ stored: String) -> Bool {
        let parts = stored.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return false }
        return Scrypt.hash(password: pw, salt: String(parts[0])) == String(parts[1])
    }

    private func randomHex(_ n: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func nowMS() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
}

/// 并发场景下的 URL 列表容器（引用类型，避免逃逸闭包捕获可变局部变量）
final class URLBox {
    private var items: [String]
    private let lock = NSLock()
    init(_ urls: [String]) { items = urls }
    func get(_ i: Int) -> String { lock.lock(); defer { lock.unlock() }; return items[i] }
    func set(_ i: Int, _ v: String) { lock.lock(); items[i] = v; lock.unlock() }
}

/// 并发场景下的记录容器 + 进度计数
final class RecordBox {
    private var records: [[String: Any]?]
    private var completed = 0
    private let lock = NSLock()
    init(count: Int) { records = Array(repeating: nil, count: count) }
    /// 写入一条并返回已完成数量
    func put(_ i: Int, _ rec: [String: Any]) -> Int {
        lock.lock()
        records[i] = rec
        completed += 1
        let c = completed
        lock.unlock()
        return c
    }
    func set(_ i: Int, _ rec: [String: Any]) {
        lock.lock(); records[i] = rec; lock.unlock()
    }
    func get(_ i: Int) -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }; return records[i]
    }
}

/// 合计金额的并发结果容器（引用类型，供多个线程安全写入）
final class AmountBox {
    private var amounts: [String: Any] = [:]
    private var buyers: [String: Any] = [:]
    private var taxIds: [String: Any] = [:]
    private var completed = 0
    private let lock = NSLock()

    /// 写入一条取数结果，返回已完成数量
    func put(_ url: String, _ rec: InvoiceRecord?) -> Int {
        lock.lock()
        let meta = rec?.meta ?? [:]
        let amt = meta["amount"]
        amounts[url] = (amt is NSNull || amt == nil) ? NSNull() : amt!
        let b = meta["buyer"]
        buyers[url] = (b is NSNull || b == nil) ? NSNull() : b!
        let t = meta["tax_id"]
        taxIds[url] = (t is NSNull || t == nil) ? NSNull() : t!
        completed += 1
        let c = completed
        lock.unlock()
        return c
    }

    /// 该链接是否已拿到金额（重试时只补失败的）
    func amount(of url: String) -> Double? {
        lock.lock(); defer { lock.unlock() }
        if let d = amounts[url] as? Double { return d }
        return nil
    }

    func snapshot() -> (amounts: [String: Any], buyers: [String: Any], taxIds: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        return (amounts, buyers, taxIds)
    }
}
