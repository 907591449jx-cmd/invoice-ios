import Foundation
import UIKit
import PDFKit
import Compression

struct InvoiceFile {
    let fmt: String
    let url: String
    let data: Data?
}

struct InvoiceRecord {
    let meta: [String: Any]
    let files: [InvoiceFile]
    let source: String
    /// 失败原因（成功时为 nil）。解析器返回 nil 表示失败，带上原因才能告诉用户到底哪一步出的问题。
    let error: String?

    init(meta: [String: Any], files: [InvoiceFile], source: String, error: String? = nil) {
        self.meta = meta
        self.files = files
        self.source = source
        self.error = error
    }
}

/// 统一的失败原因文案。前端按这些文案分类展示，后端统计也靠它们区分「失败」与「跳过」。
enum FetchError {
    /// 链接本身格式不对（拼不出 URL）
    static let invalidURL = "链接格式异常"
    /// 网络超时
    static let timeout = "网络超时"
    /// 连不上（DNS/连接重置/离线）
    static let network = "网络不可达"
    /// 404：链接已失效，不重试
    static let notFound = "链接已失效（404）"
    /// 403：无权访问
    static let forbidden = "无权访问（403）"
    /// 5xx：源站错误
    static let serverError = "源站错误（5xx）"
    /// 源站限流
    static let tooFrequent = "源站限流（操作频繁）"
    /// 源站业务拒绝（发票不存在 / 已作废 / 参数错误 …），会带上源站原文
    static let business = "源站拒绝"
    /// 连上了但没拿到可用数据
    static let emptyData = "未取到数据"
    /// 该来源确实不提供这种格式（区别于下载失败）
    static let formatUnsupported = "该来源不提供所选格式"
    /// 落盘失败
    static let saveFailed = "文件保存失败（下载中断或链接已失效）"
    /// 用户取消
    static let cancelled = "已取消"
    /// 重复链接等，本批跳过
    static let duplicate = "重复链接"
    /// 未处理（既没成功也没失败原因）
    static let unprocessed = "未处理"
}

/// 一条待处理记录：链接 + 它在输入里的序号。
/// rid 是前后端唯一的关联键（不再用 URL 字符串当 key，避免两侧各自提取导致对不上）。
struct LinkItem {
    /// 稳定 id：同一批里唯一，前端用它把结果对回原始输入行
    let rid: String
    /// 1 起，按用户在输入框里的出现顺序（含被跳过的条目）
    let idx: Int
    /// 规范化后的链接
    let url: String
    /// 原始命中的文本（用于展示与排查）
    let raw: String
    /// 链接类型：query（查询页，需跟随跳转）/ file（直链 PDF 等）
    let kind: String
    /// 非 nil = 本条跳过，不发网络请求。值为跳过原因。
    let skip: String?
}

class InvoiceFetcher {
    private let work: URL
    private let fm = FileManager.default
    private let session: URLSession
    private let noRedirectSession: URLSession
    private let noRedirectDelegate = NoRedirectDelegate()
    /// 跳板来源缓存：原始链接 -> (真实来源链接, 沿途 Cookie)
    /// （分组限速要用：cha.php 原始 classify=direct，实际却是诺诺源站）
    private var sourceCache: [String: (String, String)] = [:]
    private let sourceLock = NSLock()
    private let nnAPI = "https://nnfp.jss.com.cn/sapi/scan2/getIvcDetailShow.do"

    init(work: URL) {
        self.work = work
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 180
        cfg.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15"
        ]
        session = URLSession(configuration: cfg)
        // 专门用于探测 302：必须禁止自动跟随，否则拿不到 Location
        let noRedirCfg = URLSessionConfiguration.default
        noRedirCfg.timeoutIntervalForRequest = 15
        noRedirCfg.timeoutIntervalForResource = 30
        noRedirCfg.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15"
        ]
        noRedirectSession = URLSession(configuration: noRedirCfg, delegate: noRedirectDelegate, delegateQueue: nil)
    }

    // MARK: - 链接整理 / 分类

    // 旧的 extractLinks 已移除，统一走 parseItems（唯一权威实现）。
    // 保留的只有它内部用到的两个私有工具：trimTail 已在 parseItems 内联，
    // stripListNumber / normalizeScheme 仍是公共工具。

    /// 去掉编号前缀：「3.invoice.sinopec.com/xxx」里的「3.」是列表序号，不是域名
    private func stripListNumber(_ s: String) -> String {
        let parts = s.components(separatedBy: ".")
        guard parts.count >= 3 else { return s }
        let first = parts[0]
        // 首段是 1-2 位纯数字，且后面还有 >=2 段，判定为序号
        if first.count <= 2, !first.isEmpty, first.allSatisfy({ $0.isNumber }) {
            return parts.dropFirst().joined(separator: ".")
        }
        return s
    }

    // MARK: - 权威解析（前后端唯一来源）

    /// 解析输入文本，返回逐条带序号的记录。
    ///
    /// 这是**唯一权威**的解析实现：前端不再自己提取 URL，避免两侧正则不一致
    /// 导致「同段输入 → 两份不同 URL 列表」，进而金额查表 MISS、条数对不上。
    ///
    /// 逐行处理：一行内的链接按出现顺序取，与用户粘贴顺序严格一致；
    /// 一行多条时按行内序号依次排开，不会跨行错位。
    func parseItems(_ text: String) -> [LinkItem] {
        var out: [LinkItem] = []
        // URL -> 首次出现的序号（用于提示「与第 N 条重复」）
        var seen: [String: Int] = [:]
        // 带协议
        let withSchema = "https?://[^\\s<>\"'，。；）),、]+"
        // 无协议裸域名（负向后顾避免从域名中间开始匹配）
        // 注意：Swift 用的是 ICU 正则，不支持 (?i) 内联标志（会整条匹配失败），
        // 大小写不敏感必须走 options: [.caseInsensitive]
        let bare = "(?<![a-z0-9.\\-])((?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,10}/[^\\s<>\"'，。；）),、]*)"

        let lines = text.components(separatedBy: .newlines)
        for (lineNo, rawLine) in lines.enumerated() {
            let ns = rawLine as NSString
            if ns.length == 0 { continue }
            // (位置, 规范化 URL, 原始命中文本)
            var found: [(Int, String, String)] = []
            var covered: [NSRange] = []

            func trimTail(_ s: String) -> String {
                var u = s
                let tails = "）)，。；;,、:：.!?】]\"'"
                while let last = u.last, tails.contains(last) { u.removeLast() }
                return u
            }

            // 1) 带协议的链接
            if let re = try? NSRegularExpression(pattern: withSchema, options: []) {
                for m in re.matches(in: rawLine, range: NSRange(location: 0, length: ns.length)) {
                    let rawText = trimTail(ns.substring(with: m.range))
                    let u = normalizeScheme(rawText)
                    if !u.isEmpty { found.append((m.range.location, u, rawText)) }
                    covered.append(m.range)
                }
            }
            // 2) 无协议：短信里常见「请点击invoice.sinopec.com/xxxx」
            if let re = try? NSRegularExpression(pattern: bare, options: [.caseInsensitive]) {
                for m in re.matches(in: rawLine, range: NSRange(location: 0, length: ns.length)) {
                    if covered.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) { continue }
                    let raw = stripListNumber(trimTail(ns.substring(with: m.range)))
                    guard !raw.isEmpty else { continue }
                    found.append((m.range.location, normalizeScheme("https://" + raw), raw))
                }
            }
            // 行内按出现位置排序
            found.sort { $0.0 < $1.0 }
            for (_, u, rawText) in found {
                // 重复链接不再静默丢弃：保留条目并标记跳过，
                // 这样用户能看清「输入 N 条，实际处理 M 条，K 条重复跳过」
                var skipReason: String? = nil
                if let firstIdx = seen[u] {
                    skipReason = "\(FetchError.duplicate)（与第 \(firstIdx) 条相同）"
                } else {
                    seen[u] = out.count + 1
                }
                // raw 存原始命中文本：金额查询用它做 key，前端用哪种形式都能命中
                out.append(LinkItem(rid: "L\(out.count + 1)", idx: out.count + 1,
                                    url: u, raw: rawText, kind: kindOf(url: u),
                                    skip: skipReason))
            }
        }
        return out
    }

    /// 链接类型：query = 查询页（要跟随跳转），file = 直链（PDF/OFD/XML 等）
    func kindOf(url: String) -> String {
        guard let u = URL(string: url) else { return "query" }
        let ext = (u.path as NSString).pathExtension.lowercased()
        if ["pdf", "ofd", "xml", "zip", "jpg", "jpeg", "png", "gif", "bmp", "webp"].contains(ext) {
            return "file"
        }
        return "query"
    }

    /// 只取链接（保持旧接口语义，供其它调用方使用）
    func extractLinks(_ text: String) -> [String] {
        parseItems(text).map { $0.url }
    }

    /// 老跳板站只支持 http（如 xpyhcd.cn 用 https 会超时），其余统一 https
    private func normalizeScheme(_ u: String) -> String {
        let lower = u.lowercased()
        let httpOnly = ["xpyhcd.cn"]
        if httpOnly.contains(where: { lower.contains($0) }) {
            if lower.hasPrefix("https://") {
                return "http://" + u.dropFirst("https://".count)
            }
            if lower.hasPrefix("http://") { return u }
            return "http://" + u
        }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return u }
        return "https://" + u
    }

    func classify(_ url: String) -> String {
        guard let u = URL(string: url), let host = u.host?.lowercased() else { return "direct" }
        let path = u.path
        if host.contains("nnfp.jss.com.cn") && !url.contains("/scan-invoice") { return "nuonuo" }
        if host.contains("i.kunlunjyk.com") { return "kunlun" }
        if host.contains("invoice.sinopec.com") { return "sinopec" }
        if host.contains("95105888.com") {
            let seg = (path as NSString).lastPathComponent
            let ext = (seg as NSString).pathExtension.lowercased()
            if ["pdf", "ofd", "xml"].contains(ext) { return "sinopec_file" }
            if path.range(of: "/wyfp/[0-9]+/[0-9]{8}/[0-9]{15,}/?$", options: .regularExpression) != nil {
                return "sinopec_file"
            }
        }
        if host.contains("inv.jss.com.cn") {
            let ext = (path as NSString).pathExtension.lowercased()
            if ["pdf", "ofd", "xml", "zip"].contains(ext) { return "jss_file" }
        }
        return "direct"
    }

    // MARK: - HTTP

    /// 构造一条失败记录（带上原因），供解析器统一返回
    private func failed(_ reason: String, source: String = "unknown") -> InvoiceRecord {
        var meta: [String: Any] = [
            "invoice_no": NSNull(), "amount": NSNull(), "date": "",
            "seller": "", "seller_tax_id": "", "buyer": "", "tax_id": ""
        ]
        meta["error"] = reason
        return InvoiceRecord(meta: meta, files: [], source: source, error: reason)
    }

    /// 下载并说明失败原因：返回 (数据, 失败原因)。成功时原因为 nil。
    ///
    /// 与旧 downloadBytes 的区别：
    ///  - 说清到底为什么失败（超时 / 404 / 403 / 5xx / 连不上），不再一律「取数失败」
    ///  - 404、403 直接短路不重试（重试也不会变好，白白多花 3 个 RTT）
    ///  - 超时后 cancel 掉 task，并补上退避（原来超时重试是零间隔连打）
    func downloadDetailed(_ url: String, maxRetries: Int = 3) -> (Data?, String?) {
        guard let u = URL(string: url) else { return (nil, FetchError.invalidURL) }
        var lastReason = FetchError.network
        for attempt in 0..<maxRetries {
            var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            req.httpMethod = "GET"
            let sem = DispatchSemaphore(value: 0)
            var got: Data?
            var resp: HTTPURLResponse?
            var err: Error?
            var task: URLSessionDataTask?
            task = session.dataTask(with: req) { d, r, e in
                got = d; resp = r as? HTTPURLResponse; err = e; sem.signal()
            }
            task?.resume()
            if sem.wait(timeout: .now() + 180) == .timedOut {
                // 超时：取消后台任务，别让它继续挂着占资源；并记录原因
                task?.cancel()
                lastReason = FetchError.timeout
                if attempt < maxRetries - 1 { Thread.sleep(forTimeInterval: 0.4 * Double(attempt + 1)) }
                continue
            }
            if let r = resp, (200..<300).contains(r.statusCode), let d = got, !d.isEmpty {
                return (d, nil)
            }
            // 状态码分类
            if let r = resp {
                let code = r.statusCode
                if code == 404 {
                    // 链接已失效，重试无意义
                    return (nil, FetchError.notFound)
                }
                if code == 403 || code == 401 {
                    return (nil, FetchError.forbidden)
                }
                if code >= 500 {
                    lastReason = FetchError.serverError
                } else if code >= 400 {
                    // 其它 4xx：一般也不会变好，不重试
                    return (nil, "源站拒绝（HTTP \(code)）")
                } else {
                    lastReason = FetchError.emptyData
                }
            } else if let e = err as NSError? {
                if e.code == NSURLErrorTimedOut {
                    lastReason = FetchError.timeout
                } else {
                    lastReason = FetchError.network
                }
            } else {
                lastReason = FetchError.emptyData
            }
            if attempt < maxRetries - 1 { Thread.sleep(forTimeInterval: 0.4 * Double(attempt + 1)) }
        }
        return (nil, lastReason)
    }

    /// 只取数据（兼容旧调用点）
    func downloadBytes(_ url: String, maxRetries: Int = 3) -> Data? {
        return downloadDetailed(url, maxRetries: maxRetries).0
    }

    /// 落盘阶段专用：短超时、不重试。
    /// 文件下载卡住不该让整批打包等 180s × 2 次 —— 失败就跳过该格式。
    private func downloadForSave(_ url: String) -> Data? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "GET"
        let sem = DispatchSemaphore(value: 0)
        var got: Data?
        var code = 0
        let task = session.dataTask(with: req) { d, r, _ in
            got = d; code = (r as? HTTPURLResponse)?.statusCode ?? 0; sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 20) == .timedOut { task.cancel(); return nil }
        guard (200..<300).contains(code), let d = got, !d.isEmpty else { return nil }
        return d
    }

    private func postForm(_ url: String, body: [String: String], headers: [String: String]? = nil) -> Data? {
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        req.httpMethod = "POST"
        req.httpBody = body.map { "\($0.key)=\($0.value)" }.joined(separator: "&").data(using: .utf8)
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if let h = headers { for (k, v) in h { req.setValue(v, forHTTPHeaderField: k) } }
        let sem = DispatchSemaphore(value: 0)
        var got: Data?
        session.dataTask(with: req) { d, _, _ in got = d; sem.signal() }.resume()
        if sem.wait(timeout: .now() + 30) == .timedOut { return nil }
        return got
    }

    // 不跟随重定向地拿 Location（诺诺跳板链）
    private func redirectLocation(_ url: String, cookie: String? = nil,
                                  throttle: NuonuoThrottle? = nil) -> (Int, String, [String: String])? {
        // 跳转链不限速：实测连打 8 次都是 302，403 只发生在 API POST。
        // 限速跳转会把 61 条从 165s 拖到 265s，白花时间还更容易超时。
        guard let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.httpMethod = "GET"
        if let c = cookie, !c.isEmpty { req.setValue(c, forHTTPHeaderField: "Cookie") }
        let sem = DispatchSemaphore(value: 0)
        var code = 0
        var loc = ""
        var cookies: [String: String] = [:]
        noRedirectSession.dataTask(with: req) { _, r, _ in
            if let http = r as? HTTPURLResponse {
                code = http.statusCode
                loc = http.allHeaderFields["Location"] as? String ?? ""
                if let set = http.allHeaderFields["Set-Cookie"] as? String {
                    let kv = set.split(separator: ";").first?.split(separator: "=", maxSplits: 1)
                    if let k = kv, k.count == 2 { cookies[String(k[0])] = String(k[1]) }
                }
            }
            sem.signal()
        }.resume()
        if sem.wait(timeout: .now() + 35) == .timedOut { return nil }
        return (code, loc, cookies)
    }

    /// 手机端跟随重定向，但**跳到能被识别的来源就停**（最多 6 跳）。
    ///
    /// 用于 cha.php?oid= 这类查询页。它自己会 302 到真正的发票来源：
    ///   第 1 跳：bj.xpyhcd.cn/.../cha.php        （陌生站，classify=direct）
    ///   第 2 跳：nnfp.jss.com.cn/6fqJDNycvG-15Nk9 （诺诺，classify=nuonuo）← 停在这里
    ///   后续几跳最终落到 printQrcode?paramList=…（含 /scan-invoice，
    ///   classify 特意排除 nuonuo），跟到底反而绕开了诺诺解析器。
    ///
    /// 所以规则是：**每跳之后检查 classify，一旦是已知来源立刻停**，交给对应解析器。
    /// 这样既不漏项（每条自己跑完），又不多跳（快），还避免二次请求。
    ///
    /// 返回 (停下的地址, 沿途收集的 Cookie 头)。Cookie 给诺诺解析器复用，
    /// 它就不用把同一条链再跳一遍。
    func followToSource(_ url: String, maxHops: Int = 6) -> (String, String)? {
        // 直链不需要探测：不发请求、不进缓存（B 类 PDF 最快路径）
        if kindOf(url: url) == "file" { return (url, "") }
        // 命中缓存：分组探测过了，处理时直接复用，不重复请求跳板站
        sourceLock.lock()
        let hit = sourceCache[url]
        sourceLock.unlock()
        if let hit = hit { return hit }

        var current = url
        var cookie = ""
        var visited: Set<String> = []
        // 探测途中任一出口都要落缓存：记下「原始 URL -> 真实来源」
        func finish(_ src: String) -> (String, String) {
            sourceLock.lock(); sourceCache[url] = (src, cookie); sourceLock.unlock()
            return (src, cookie)
        }
        for _ in 0..<maxHops {
            guard visited.insert(current).inserted else { return finish(current) }  // 死循环保护
            guard let u = URL(string: current) else { return nil }
            // 已经是发票文件直链，不必再跳
            if kindOf(url: current) == "file" { return (current, cookie) }
            guard let hop = redirectLocation(current, cookie: cookie.isEmpty ? nil : cookie) else {
                return finish(current)
            }
            let code = hop.0, loc = hop.1
            if !hop.2.isEmpty {
                cookie = hop.2.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
            }
            // 200 且没有 Location：这个地址本身就是内容页
            if code == 200 && loc.isEmpty { return finish(current) }
            // 3xx 必须带 Location，否则无从继续
            guard !loc.isEmpty else { return finish(current) }
            guard let next = URL(string: loc, relativeTo: u)?.absoluteString else { return finish(current) }
            if next == current { return finish(current) }
            current = next
            // 关键：这一跳已经是某个已知来源了（诺诺/昆仑/石化/OSS 直链），停！
            // 再往后跳会落到 printQrcode 这类中间页，反而认不出正确解析器。
            if classify(current) != "direct" { return finish(current) }
        }
        return finish(current)
    }

    /// 跳板链接的真实来源（带缓存）。
    /// 分组限速要用它：cha.php 原始地址是陌生站，跟完才是诺诺，
    /// 不看真实来源就会按「非诺诺」跑 6 路并发，把源站打爆。
    func sourceOf(_ url: String) -> String {
        // 直链不需要探测（省一次请求，速度不受影响）
        if kindOf(url: url) == "file" { return url }
        guard let (src, _) = followToSource(url) else { return url }
        return src
    }

    /// 该链接最终会不会落到诺诺源站（跳板链接也算）
    func isNuonuoSource(_ url: String) -> Bool {
        if classify(url) == "nuonuo" { return true }
        return classify(sourceOf(url)) == "nuonuo"
    }

    // MARK: - 统一取数

    func resolve(url: String, metaOnly: Bool = false, throttle: NuonuoThrottle? = nil,
                 wanted: Set<String> = [], progress: ((Int, Int) -> Void)? = nil) -> InvoiceRecord? {
        let kind = classify(url)
        switch kind {
        case "nuonuo": return resolveNuonuo(url: url, metaOnly: metaOnly, throttle: throttle)
        case "kunlun": return resolveKunlun(url: url, metaOnly: metaOnly)
        case "sinopec": return resolveSinopec(url: url, metaOnly: metaOnly)
        case "sinopec_file", "jss_file": return resolveSinopecFile(url: url, metaOnly: metaOnly, wanted: wanted)
        default:
            // 陌生链接：path 末尾不是文件扩展名 → 多半是查询页（cha.php?oid=…）。
            // 手机端直接跟随它的 302 拿真 PDF 地址，不再「先探测再回传」，
            // 这样每条链接独立完成，不会因批量探测阶段超时被整批漏掉。
            if kindOf(url: url) == "query" {
                if let (srcURL, cookie) = followToSource(url), srcURL != url {
                    // 跳到已知来源后交给对应解析器；诺诺链复用探测到的 cookie，
                    // 不用把同一条链再跳一遍（快）。
                    // 注意：这里不再回落到 resolveDirect —— 已知来源解析失败就如实报失败，
                    // 再用直链逻辑重试一遍只是多发请求，还会把真实原因搅浑。
                    if classify(srcURL) == "nuonuo" {
                        return resolveNuonuo(url: srcURL, metaOnly: metaOnly, throttle: throttle,
                                             cookie: cookie)
                            ?? failed("跳转链取不到发票标识", source: "nuonuo")
                    }
                    return resolveKnown(url: srcURL, metaOnly: metaOnly, throttle: throttle, wanted: wanted)
                        ?? failed("来源解析失败", source: classify(srcURL))
                }
            }
            return resolveDirect(url: url, metaOnly: metaOnly, wanted: wanted)
        }
    }

    /// 按已知真实地址走对应解析器（不再二次探测）
    private func resolveKnown(url: String, metaOnly: Bool, throttle: NuonuoThrottle? = nil,
                              wanted: Set<String> = []) -> InvoiceRecord? {
        let ft = classify(url)
        switch ft {
        case "nuonuo": return resolveNuonuo(url: url, metaOnly: metaOnly, throttle: throttle)
        case "kunlun": return resolveKunlun(url: url, metaOnly: metaOnly)
        case "sinopec": return resolveSinopec(url: url, metaOnly: metaOnly)
        case "sinopec_file", "jss_file": return resolveSinopecFile(url: url, metaOnly: metaOnly, wanted: wanted)
        default: return resolveDirect(url: url, metaOnly: metaOnly, wanted: wanted)
        }
    }

    // MARK: - 诺诺

    /// cookie: 由 followToSource 探测跳板时顺带拿到的 Cookie，
    /// 复用它就不用把同一条跳转链再走一遍（更快，也更不容易被源站限流）
    private func resolveNuonuo(url: String, metaOnly: Bool, throttle: NuonuoThrottle? = nil,
                               cookie: String = "") -> InvoiceRecord? {
        // 优先纯 HTTP 通道：抓包还原了页面真实请求（paramList 双重编码），
        // 实测 9/9 成功、1.1s/条，与服务器同速。之前「403 累积」实为编码错误。
        // 浏览器渲染保留作兜底（HTTP 失败时才用）。
        if let json = nuonuoJSONFast(url) {
            return recordFromNuonuoJSON(json, metaOnly: metaOnly)
        }
        if let json = NuonuoBrowser.shared.fetchJSON(url) {
            return recordFromNuonuoJSON(json, metaOnly: metaOnly)
        }
        return failed(FetchError.emptyData + "（未取到发票数据）")
    }

    /// 纯 HTTP 取诺诺 JSON：跟跳转拿 paramList -> POST 接口 -> JSON。
    /// 抓包验证：paramList 需双重编码（! -> %2521），实测 9/9 成功、1.1s/条。
    /// HTTP 通道全局节流：实测无间隔连打 48 条，第 30 条起 403；
    /// 2s 间隔 29/30。用共享 throttle 自适应，避免「失败后才回退浏览器」白费一次请求。
    // 固定 2s：实测连打 48 条第 30 条起 403；固定 2s 是 47/48，
    // 自适应提速因 noteOK 反复降档反而只有 35/48。稳定性优先，不提速。
    private static let httpThrottle = NuonuoTokenBucket()

    func nuonuoJSONFast(_ url: String) -> [String: Any]? {
        guard let p = nuonuoParams(url) else { return nil }
        let (invId, taxNo) = p
        guard !invId.isEmpty, !taxNo.isEmpty else { return nil }
        let th = Self.httpThrottle
        // 只传 throttle，不在外层 waitSlot —— nuonuoDetail 内部每次 POST 前已经 waitSlot，
        // 外层再等一次会变成每条 4s（双重节流），22 条从 ~50s 拖到 99s。
        let r = nuonuoDetail(invId: invId, taxNo: taxNo, throttle: th)
        return r.json
    }

    /// 诺诺取数（供前端直连下载用）：优先纯 HTTP，浏览器兜底。
    /// 只取 JSON，不下载文件、不落盘 —— 下载/转图/打包全交给前端。
    func nuonuoJSON(_ url: String) -> [String: Any]? {
        if let j = nuonuoJSONFast(url), (j["status"] as? String) == "0000" { return j }
        guard let j = NuonuoBrowser.shared.fetchJSON(url),
              (j["status"] as? String) == "0000" else { return nil }
        return j
    }

    /// 从接口 JSON 构建记录：快速通道与浏览器兜底共用，两条路径行为一致
    private func recordFromNuonuoJSON(_ json: [String: Any], metaOnly: Bool) -> InvoiceRecord? {
        guard let data = json["data"] as? [String: Any],
              let iv = data["invoiceSimpleVo"] as? [String: Any] else {
            return failed("返回数据格式异常")
        }

        var meta: [String: Any] = [
            "invoice_no": iv["fphm"] ?? iv["id"] ?? NSNull(),
            "date": iv["invoiceDate"] ?? "",
            "amount": iv["orderTotal"] ?? NSNull(),
            "seller": iv["saleName"] ?? "",
            "seller_tax_id": iv["saleTaxNum"] ?? iv["saleTaxNo"] ?? "",
            "buyer": iv["buyername"] ?? "",
            "tax_id": iv["buyerTaxNum"] ?? iv["buyerTaxNo"] ?? ""
        ]
        var files: [InvoiceFile] = []
        let mapping: [(String, String)] = [("pdf", "url"), ("ofd", "ofdDownloadUrl"), ("xml", "xmlUrl"), ("jpg", "imgUrl")]
        for (fmt, key) in mapping {
            guard let fu = iv[key] as? String, !fu.isEmpty else { continue }
            if fmt == "xml" {
                // JSON 已带购买方/税号时不必下载 XML（省 0.3~1s/条）；
                // 只有字段缺失才下载补齐。非 metaOnly 时 XML 本身要落盘，照常下。
                let hasBuyer = !(meta["buyer"] is NSNull) && !(meta["buyer"] as? String ?? "").isEmpty
                let hasTax = !(meta["tax_id"] is NSNull) && !(meta["tax_id"] as? String ?? "").isEmpty
                if metaOnly && hasBuyer && hasTax {
                    continue   // 合计/前端取数：字段齐全，跳过下载
                }
                guard let xd = downloadBytes(fu) else { continue }
                if let text = String(data: xd, encoding: .utf8) {
                    mergeMeta(&meta, parseXML(text))
                }
                if !metaOnly { files.append(InvoiceFile(fmt: "xml", url: fu, data: xd)) }
            } else if !metaOnly {
                // PDF / OFD / JPG 延迟到落盘时下载，解析阶段不占内存
                files.append(InvoiceFile(fmt: fmt, url: fu, data: nil))
            }
        }
        return InvoiceRecord(meta: meta, files: files, source: "nuonuo")
    }

    /// 只跟 cha.php 的第一跳拿到 nnfp 短链（不碰诺诺接口，无风控）。
    /// 供批量预解析并行调用：这一步源站慢（2~6s），并行后 6 条只要 ~5s。
    func chaFirstHop(_ url: String) -> String? {
        guard let hop = redirectLocation(url, cookie: nil, throttle: nil) else { return nil }
        let (code, loc, _) = hop
        guard (300..<399).contains(code), !loc.isEmpty else { return nil }
        let nxt = URL(string: loc, relativeTo: URL(string: url))?.absoluteString ?? loc
        return nxt.contains("nnfp.jss.com.cn") ? nxt : nil
    }

    private func nuonuoParams(_ url: String, initialCookie: String = "", throttle: NuonuoThrottle? = nil) -> (String, String)? {
        var cur = url
        var cookie = initialCookie
        for _ in 0..<6 {
            guard let hop = redirectLocation(cur, cookie: cookie.isEmpty ? nil : cookie, throttle: throttle) else { return nil }
            let (code, loc, jar) = hop
            if !jar.isEmpty {
                cookie = jar.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
            }
            // 跳转链偶发 403：重试同一跳即可。不要碰 API 限速器，
            // 否则会把接口速率无端压低（实测跳转链 403 与 API 限流无关）。
            if code == 403 { continue }
            if (300..<399).contains(code), !loc.isEmpty {
                let nxt = URL(string: loc, relativeTo: URL(string: cur))?.absoluteString ?? loc
                if let comps = URLComponents(string: nxt), let q = comps.queryItems {
                    var id = "", tax = ""
                    for item in q {
                        if item.name == "id" { id = item.value ?? "" }
                        if item.name == "tno" || item.name == "saletaxnum" { tax = item.value ?? "" }
                    }
                    if !id.isEmpty && !tax.isEmpty { return (id, tax) }
                }
                cur = nxt
                continue
            }
            return nil
        }
        return nil
    }

    private func nuonuoDetail(invId: String, taxNo: String, throttle: NuonuoPacing? = nil) -> (json: [String: Any]?, reason: String?) {
        // 关键：paramList 必须「双重编码」——抓包证实页面发的 body 里 ! 是 %2521。
        // 之前只用单层 %21，服务端判为参数错误/403，HTTP 通道因此被误判为限流而停用。
        // 纯 HTTP（无浏览器）实测 9/9 成功、1.1s/条，与服务器同速。
        let raw = "\(taxNo)!!!\(invId)!false"
        let pl = raw.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? raw  // 第一层：! -> %21
        let enc = (pl + "").addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? pl // 第二层：% -> %25
        let body: [String: String] = [
            "paramList": enc,
            "code": enc,
            "aliView": "true"
        ]
        let referer = "https://nnfp.jss.com.cn/scan-invoice/printQrcode?paramList=\(enc)"
        var lastReason: String? = nil
        for attempt in 0..<3 {
            throttle?.waitSlot()
            guard let d = postForm(nnAPI, body: body, headers: ["Referer": referer]),
                  let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else {
                // 403 时 postForm 可能拿到非 JSON 的错误体 —— 视为限流，温和退避
                throttle?.noteLimit()
                lastReason = FetchError.tooFrequent
                Thread.sleep(forTimeInterval: 0.3 + Double(attempt) * 0.3)
                continue
            }
            if let status = j["status"] as? String {
                if status == "0000" {
                    throttle?.noteOK()
                    return (j, nil)
                }
                let msg = j["message"] as? String ?? ""
                if msg.contains("频繁") || msg.contains("稍后") {
                    throttle?.noteLimit()
                    Thread.sleep(forTimeInterval: 0.3 + Double(attempt) * 0.5)
                    lastReason = FetchError.tooFrequent
                    continue
                }
                // 业务错误（发票不存在 / 已作废 / 参数错误 …）：原文透出，别吞掉
                lastReason = msg.isEmpty ? "\(FetchError.business)（\(status)）" : "\(FetchError.business)：\(msg)"
                return (nil, lastReason)
            }
            lastReason = FetchError.emptyData
            return (nil, lastReason)
        }
        return (nil, lastReason ?? FetchError.business)
    }

    /// 用解析结果补全 meta：只在原值为空 / NSNull 时填充，不覆盖接口给的准确值
    private func mergeMeta(_ meta: inout [String: Any], _ info: [String: Any]) {
        for (k, v) in info {
            if v is NSNull { continue }
            if let str = v as? String, str.isEmpty { continue }
            let cur = meta[k]
            if cur == nil || cur is NSNull || (cur as? String ?? "").isEmpty {
                meta[k] = v
            }
        }
    }

    // MARK: - 昆仑

    private func resolveKunlun(url: String, metaOnly: Bool) -> InvoiceRecord? {
        guard let u = URL(string: url) else { return failed(FetchError.invalidURL, source: "kunlun") }
        let fname = (u.path as NSString).lastPathComponent
        var zipURL = "https://i.kunlunjyk.com/zip/\(fname)"
        var dl = downloadDetailed(zipURL)
        if dl.0 == nil {
            // 换个 URL 加时间戳绕开 CDN 缓存
            zipURL += "?t=\(Int(Date().timeIntervalSince1970))"
            dl = downloadDetailed(zipURL)
        }
        guard let zdata = dl.0 else {
            return failed(dl.1 ?? FetchError.notFound, source: "kunlun")
        }

        var meta: [String: Any] = [
            "invoice_no": NSNull(), "amount": NSNull(), "date": "",
            "seller": "中石油昆仑", "seller_tax_id": "", "buyer": "", "tax_id": ""
        ]
        if let m = regexFirst(fname, pattern: "[0-9]{18,}") { meta["invoice_no"] = m }
        var files: [InvoiceFile] = []
        guard let entries = unzip(zdata) else {
            // ZIP 下载到了但解不开：明确报「压缩包损坏」，别让上层误判成「来源不提供格式」
            return failed("压缩包已下载但无法解析（文件可能已损坏）", source: "kunlun")
        }
        do {
            for (name, content) in entries {
                let ext = (name as NSString).pathExtension.lowercased()
                if ["pdf", "ofd", "xml"].contains(ext) {
                    if !metaOnly { files.append(InvoiceFile(fmt: ext, url: "", data: content)) }
                    if ext == "xml", let text = String(data: content, encoding: .utf8) {
                        let info = parseXML(text)
                        for k in ["amount", "buyer", "tax_id", "date", "seller", "seller_tax_id"] {
                            if let v = info[k], !(v is NSNull), !String(describing: v).isEmpty {
                                if meta[k] == nil || meta[k] is NSNull || (meta[k] as? String ?? "").isEmpty {
                                    meta[k] = v
                                }
                            }
                        }
                    }
                    if meta["invoice_no"] is NSNull, let m = regexFirst(name, pattern: "[0-9]{18,}") {
                        meta["invoice_no"] = m
                    }
                }
            }
        }
        if files.isEmpty {
            return failed("压缩包内没有发票文件", source: "kunlun")
        }
        return InvoiceRecord(meta: meta, files: files, source: "kunlun")
    }

    // MARK: - 石化 / JSS / 直链

    /// 石化短信短链 invoice.sinopec.com/<短码>：页面是 SPA，真实数据走专用接口
    private func resolveSinopec(url: String, metaOnly: Bool) -> InvoiceRecord? {
        let code = url.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .components(separatedBy: "/").last ?? ""
        guard !code.isEmpty else { return failed(FetchError.invalidURL, source: "sinopec") }
        let api = "https://invoice.sinopec.com/api/invoice-digital-download-cos/delivery/getInvoiceDetail?invoiceNo=\(code)"
        let dl = downloadDetailed(api)
        // 先把 JSON 解析结果取出来（不放进 guard 的绑定里，
        // 否则 else 分支里拿不到它，报「cannot find 'j' in scope」）
        let j: [String: Any]? = dl.0.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        guard let data = j?["data"] as? [String: Any] else {
            // 区分「下载不到」与「接口明确报错」
            if dl.1 != nil { return failed(dl.1!, source: "sinopec") }
            let msg = (j?["message"] as? String) ?? (j?["msg"] as? String) ?? ""
            return failed(msg.isEmpty ? FetchError.emptyData : "\(FetchError.business)：\(msg)", source: "sinopec")
        }

        var meta: [String: Any] = [
            "invoice_no": data["invoiceNo"] ?? NSNull(),
            "date": normalizeDate(data["issueDate"] as? String ?? ""),
            "amount": data["taxInclusiveTotalAmount"] ?? NSNull(),
            "seller": data["sellerName"] ?? "中国石化",
            "seller_tax_id": data["sellerTaxNo"] ?? data["sellerTaxNum"] ?? "",
            "buyer": data["buyerName"] ?? "",
            "tax_id": data["buyerTaxNo"] ?? data["buyerTaxNum"] ?? ""
        ]
        var files: [InvoiceFile] = []
        if !metaOnly {
            for (fmt, key) in [("pdf", "pdfUrl"), ("ofd", "ofdUrl"), ("xml", "xmlUrl")] {
                guard let fu = data[key] as? String, !fu.isEmpty else { continue }
                files.append(InvoiceFile(fmt: fmt, url: fu, data: nil))
            }
        }
        // 接口没给购买方税号时，从 XML 补一次
        if (meta["tax_id"] as? String ?? "").isEmpty,
           let xu = data["xmlUrl"] as? String,
           let xd = downloadBytes(xu), let text = String(data: xd, encoding: .utf8) {
            mergeMeta(&meta, parseXML(text))
        }
        return InvoiceRecord(meta: meta, files: files, source: "sinopec")
    }

    /// 把「2026年09月30日 13:37:01」这类日期归一成 2026-09-30
    private func normalizeDate(_ s: String) -> String {
        let pattern = "(\\d{4})\\s*[年\\-/.]\\s*(\\d{1,2})\\s*[月\\-/.]\\s*(\\d{1,2})"
        guard let y = regexFirst(s, pattern: pattern, group: 1),
              let m = regexFirst(s, pattern: pattern, group: 2),
              let d = regexFirst(s, pattern: pattern, group: 3) else { return s }
        return String(format: "%@-%02d-%02d", y, Int(m) ?? 0, Int(d) ?? 0)
    }

    private func resolveSinopecFile(url: String, metaOnly: Bool, wanted: Set<String> = []) -> InvoiceRecord? {
        guard let u = URL(string: url) else { return nil }
        var meta: [String: Any] = [
            "invoice_no": NSNull(), "amount": NSNull(), "date": "",
            "seller": "", "seller_tax_id": "", "buyer": "", "tax_id": ""
        ]
        let source = classify(url)
        // 拆出 base（去扩展名）和 query：query 必须保留到末尾，
        // 否则拼成 xxx?sc=1.xml 会 404，只剩原始格式能下
        let comps = URLComponents(string: url)
        let rawPath = comps?.path ?? u.path
        var basePath = rawPath
        let ext0 = (rawPath as NSString).pathExtension.lowercased()
        if ["pdf", "ofd", "xml"].contains(ext0) {
            basePath = String(rawPath.dropLast(ext0.count + 1))
        }
        var schemeHost = "\(comps?.scheme ?? "https")://\(comps?.host ?? "")"
        if let port = comps?.port { schemeHost += ":\(port)" }
        let querySuffix = (comps?.query).map { "?\($0)" } ?? ""
        let base = schemeHost + basePath
        let seg = (rawPath as NSString).lastPathComponent
        if let m = regexFirst(seg, pattern: "[0-9]{15,}") { meta["invoice_no"] = m }

        var files: [InvoiceFile] = []
        // 三种格式真正并发下载：一张票 3 个请求一起发，从串行 ~3s 降到 ~1s。
        // （原来这里有个 value:1 的信号量，把并发硬生生压成了串行）
        let box = DataBox()
        let dlGrp = DispatchGroup()
        // 收集每个格式的失败原因，最终选最具体的那个报给用户
        let reasonBox = ReasonBox()
        // 合计只要元数据：XML 有金额/购买方，PDF 作文本兜底；OFD 对取数无用，跳过
        var targets: [(String, String)] = metaOnly
            ? [("xml", base + ".xml" + querySuffix), ("pdf", base + ".pdf" + querySuffix)]
            : [("xml", base + ".xml" + querySuffix), ("pdf", base + ".pdf" + querySuffix), ("ofd", base + ".ofd" + querySuffix)]
        // 只下用户勾选的格式（XML 始终保留：它负责取金额/购买方）
        // 没勾 PDF 但需要转图时，PDF 仍要下（它是转换源）
        if !wanted.isEmpty {
            let needPdfForJPG = wanted.contains("jpg")
            targets = targets.filter { fmt, _ in
                wanted.contains(fmt) || fmt == "xml" || (fmt == "pdf" && needPdfForJPG)
            }
        }
        for (fmt, u) in targets {
            dlGrp.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { dlGrp.leave() }
                let r = self.downloadDetailed(u)
                if let d = r.0 { box.put(fmt, d) } else if let why = r.1 { reasonBox.put(fmt, why) }
            }
        }
        dlGrp.wait()
        let dlReason = reasonBox.best()
        let xmlData = box.get("xml")
        let pdfData = box.get("pdf")
        let ofdData = box.get("ofd")

        var xmlOK = false
        if let xd = xmlData, let text = String(data: xd, encoding: .utf8) {
            let info = parseXML(text)
            let fileNameNo = meta["invoice_no"]   // 文件名里提取的发票号，别被 XML 的 NSNull 清掉
            for (k, v) in info {
                if k == "invoice_no", v is NSNull { continue }
                meta[k] = v
            }
            if meta["invoice_no"] == nil { meta["invoice_no"] = fileNameNo ?? NSNull() }
            if !(meta["amount"] is Double) { meta["amount"] = NSNull() }
            xmlOK = meta["amount"] is Double
            if !metaOnly { files.append(InvoiceFile(fmt: "xml", url: base + ".xml" + querySuffix, data: xd)) }
        }
        // XML 拿不到或没解析出金额时，从 PDF 文本层兜底
        if !xmlOK, let pd = pdfData {
            let info = parseInvoicePDF(pd)
            for (k, v) in info {
                if v is NSNull { continue }
                if let s = v as? String, s.isEmpty { continue }
                meta[k] = v
            }
        }
        if !metaOnly {
            if let d = pdfData { files.append(InvoiceFile(fmt: "pdf", url: base + ".pdf" + querySuffix, data: d)) }
            if let d = ofdData { files.append(InvoiceFile(fmt: "ofd", url: base + ".ofd" + querySuffix, data: d)) }
        }
        let srcName = source == "jss_file" ? "jss" : "sinopec"
        // 一个格式都没拿到：明确报「全部格式下载失败」，并带上最具体的失败原因，
        // 否则上层会误判成「该来源不提供所选格式」，用户看不出真实问题
        if files.isEmpty {
            return failed(dlReason ?? "全部格式下载失败", source: srcName)
        }
        return InvoiceRecord(meta: meta, files: files, source: srcName)
    }

    /// 从发票 PDF 文本层兜底取字段（对应 Python 的 parse_invoice_pdf）
    func parseInvoicePDF(_ data: Data) -> [String: Any] {
        var out: [String: Any] = [
            "invoice_no": NSNull(), "date": "", "amount": NSNull(),
            "seller": "", "seller_tax_id": "", "buyer": "", "tax_id": ""
        ]
        guard let doc = PDFDocument(data: data) else { return out }
        var text = ""
        for i in 0..<doc.pageCount {
            if let s = doc.page(at: i)?.string { text += s + "\n" }
        }
        guard !text.isEmpty else { return out }
        if let v = regexFirst(text, pattern: "发票号码\\s*[:：]?\\s*([0-9]{8,})", group: 1) {
            out["invoice_no"] = v
        }
        if let y = regexFirst(text, pattern: "开票日期\\s*[:：]?\\s*([0-9]{4})\\s*[年\\-/.]\\s*([0-9]{1,2})\\s*[月\\-/.]\\s*([0-9]{1,2})", group: 1),
           let m = regexFirst(text, pattern: "开票日期\\s*[:：]?\\s*([0-9]{4})\\s*[年\\-/.]\\s*([0-9]{1,2})\\s*[月\\-/.]\\s*([0-9]{1,2})", group: 2),
           let d = regexFirst(text, pattern: "开票日期\\s*[:：]?\\s*([0-9]{4})\\s*[年\\-/.]\\s*([0-9]{1,2})\\s*[月\\-/.]\\s*([0-9]{1,2})", group: 3) {
            let mm = Int(m) ?? 0, dd = Int(d) ?? 0
            out["date"] = String(format: "%@-%02d-%02d", y, mm, dd)
        }
        var amtStr = regexFirst(text, pattern: "[（(]\\s*小\\s*写\\s*[)）]\\s*[¥￥]?\\s*([0-9,]+\\.\\d{1,2})", group: 1)
        if amtStr == nil {
            amtStr = regexFirst(text, pattern: "价税合计[\\s\\S]{0,40}?[¥￥]\\s*([0-9,]+\\.\\d{1,2})", group: 1)
        }
        if let a = amtStr, let v = Double(a.replacingOccurrences(of: ",", with: "")) {
            out["amount"] = v
        }
        if let names = regexAll(text, pattern: "名\\s*称\\s*[:：]\\s*([^\\n]+)") {
            if names.count > 0 { out["buyer"] = names[0].trimmingCharacters(in: .whitespaces) }
            if names.count > 1 { out["seller"] = names[1].trimmingCharacters(in: .whitespaces) }
        }
        if let tids = regexAll(text, pattern: "(?:统一社会信用代码|纳税人识别号)\\s*(?:/\\s*纳税人识别号)?\\s*[:：]\\s*([0-9A-Z]{15,20})") {
            if tids.count > 0 { out["tax_id"] = tids[0] }
            if tids.count > 1 { out["seller_tax_id"] = tids[1] }
        }
        return out
    }

    /// 正则取所有捕获组 1
    private func regexAll(_ text: String, pattern: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        let ms = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !ms.isEmpty else { return nil }
        return ms.compactMap { m in
            guard m.numberOfRanges > 1, m.range(at: 1).location != NSNotFound else { return nil }
            return ns.substring(with: m.range(at: 1))
        }
    }

    private func resolveDirect(url: String, metaOnly: Bool, wanted: Set<String> = []) -> InvoiceRecord? {
        guard let u = URL(string: url) else { return failed(FetchError.invalidURL, source: "direct") }
        let ext = (u.path as NSString).pathExtension.lowercased()
        if ext == "zip" {
            return resolveKunlun(url: url, metaOnly: metaOnly)
        }
        var meta: [String: Any] = [
            "invoice_no": NSNull(), "amount": NSNull(), "date": "",
            "seller": "", "seller_tax_id": "", "buyer": "", "tax_id": ""
        ]
        var files: [InvoiceFile] = []
        var info: [String: Any]?
        var directReason: String?

        if ["pdf", "ofd", "xml", "jpg", "jpeg", "png"].contains(ext) {
            let comps = URLComponents(string: url)
            let path = comps?.path ?? u.path
            var schemeHost = "\(comps?.scheme ?? "https")://\(u.host ?? "")"
            if let port = comps?.port { schemeHost += ":\(port)" }
            let querySuffix = (comps?.query).map { "?\($0)" } ?? ""
            let base = schemeHost + String(path.dropLast(ext.count))   // 保留末尾的点

            if ext == "xml" {
                // XML 直链：下载即解析，字节复用给落盘，不再二次请求
                let dl = downloadDetailed(url)
                if let d = dl.0 {
                    if !metaOnly { files.append(InvoiceFile(fmt: "xml", url: url, data: d)) }
                    if let text = String(data: d, encoding: .utf8) { info = parseXML(text) }
                } else {
                    directReason = dl.1
                }
            } else if ext == "pdf" {
                // 同一基名常并存 pdf/ofd/xml（OSS、JSS 都是这种布局），XML 字段最权威。
                // 三路并发探测：原来串行 4 个 RTT，现在 1 轮搞定。
                let xmlURL = base + "xml" + querySuffix
                let ofdURL = base + "ofd" + querySuffix
                let probeGrp = DispatchGroup()
                var xmlData: Data?
                var ofdExists = false
                var pdfData: Data?
                var pdfWhy: String?
                var xmlWhy: String?

                probeGrp.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { probeGrp.leave() }
                    // XML 必须真的下下来（要解析字段），HEAD 探测省不掉这一次
                    let r = self.downloadDetailed(xmlURL)
                    if let d = r.0 { xmlData = d } else { xmlWhy = r.1 }
                }
                probeGrp.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { probeGrp.leave() }
                    ofdExists = self.headExists(ofdURL)
                }
                probeGrp.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { probeGrp.leave() }
                    let r = self.downloadDetailed(url)
                    if let d = r.0 { pdfData = d } else { pdfWhy = r.1 }
                }
                probeGrp.wait()

                if let xd = xmlData {
                    if let text = String(data: xd, encoding: .utf8) {
                        mergeMeta(&meta, parseXML(text))
                    }
                    if !metaOnly { files.append(InvoiceFile(fmt: "xml", url: xmlURL, data: xd)) }
                }
                if ofdExists, !metaOnly { files.append(InvoiceFile(fmt: "ofd", url: ofdURL, data: nil)) }
                // PDF 本体：解析文本层兜底（扫描件无文本层时字段留空）
                if let d = pdfData {
                    if !metaOnly { files.append(InvoiceFile(fmt: "pdf", url: url, data: d)) }
                    mergeMeta(&meta, parseInvoicePDF(d))
                }
                directReason = pdfWhy ?? xmlWhy
            } else if !metaOnly {
                files.append(InvoiceFile(fmt: ext, url: url, data: nil))
            }
        } else if !metaOnly {
            files.append(InvoiceFile(fmt: ext.isEmpty ? "bin" : ext, url: url, data: nil))
        }

        if let info = info { mergeMeta(&meta, info) }
        if meta["invoice_no"] is NSNull, let m = regexFirst(u.path, pattern: "[0-9]{18,}") {
            meta["invoice_no"] = m
        }
        // 一个文件都没拿到：给出明确原因（下载失败 / 链接不是发票文件），
        // 而不是让上层误判成「该来源不提供所选格式」
        if files.isEmpty {
            if let why = directReason { return failed(why, source: "direct") }
            if ext.isEmpty { return failed("链接不是发票文件（无扩展名且不是已知来源）", source: "direct") }
            return failed(FetchError.formatUnsupported, source: "direct")
        }
        return InvoiceRecord(meta: meta, files: files, source: "direct")
    }

    /// HEAD 探测文件是否存在（OSS 同基名找 ofd/xml 用）
    /// HEAD 探测：带缓存。同一批里同基名的 URL 会重复探测，缓存后省掉多余的 RTT。
    private var headCache: [String: Bool] = [:]
    private let headLock = NSLock()

    private func headExists(_ url: String) -> Bool {
        headLock.lock()
        if let hit = headCache[url] { headLock.unlock(); return hit }
        headLock.unlock()
        let r = headExistsUncached(url)
        headLock.lock(); headCache[url] = r; headLock.unlock()
        return r
    }

    private func headExistsUncached(_ url: String) -> Bool {
        guard let u = URL(string: url) else { return false }
        var req = URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "HEAD"
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        session.dataTask(with: req) { _, r, _ in
            if let http = r as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                let len = http.allHeaderFields["Content-Length"] as? String ?? ""
                ok = len.isEmpty || (Int64(len) ?? 0) > 0
            }
            sem.signal()
        }.resume()
        if sem.wait(timeout: .now() + 20) == .timedOut { return false }
        return ok
    }

    // MARK: - XML 解析

    func parseXML(_ text: String) -> [String: Any] {
        var out: [String: Any] = [
            "invoice_no": NSNull(), "date": "", "amount": NSNull(),
            "seller": "", "seller_tax_id": "", "buyer": "", "tax_id": ""
        ]
        func pick(_ names: [String], _ block: String? = nil) -> String {
            let target = block ?? text
            for n in names {
                let pattern = "<(?:\\w+:)?\(NSRegularExpression.escapedPattern(for: n))(?:\\s[^>]*)?>\\s*([^<]*?)\\s*</(?:\\w+:)?\(NSRegularExpression.escapedPattern(for: n))>"
                if let m = regexFirst(target, pattern: pattern, group: 1), !m.isEmpty { return m }
            }
            return ""
        }
        var basic: String?
        if let b = regexFirst(text, pattern: "<BasicInformation(?:\\s[^>]*)?>[\\s\\S]*?</BasicInformation>", group: 0) {
            basic = b
        }
        var amtRaw = ""
        if let b = basic {
            amtRaw = pick(["TotalTax-includedAmount", "TotalTaxIncludedAmount", "TotaltaxIncludedAmount", "jshj", "Jshj", "sumamount", "SumAmount"], b)
        }
        if amtRaw.isEmpty {
            // jss 数电票：金额写在 <Amount>（价税合计），BasicInformation 里是 TotalTax-includedAmount
            amtRaw = pick(["TotalTax-includedAmount", "TotalTaxIncludedAmount", "TotaltaxIncludedAmount",
                           "jshj", "Jshj", "sumamount", "SumAmount", "Amount"])
        }
        if amtRaw.isEmpty {
            var sum = 0.0
            var found = false
            if let re = try? NSRegularExpression(pattern: "<IssuItemInformation(?:\\s[^>]*)?>[\\s\\S]*?</IssuItemInformation>", options: []) {
                let ns = text as NSString
                for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    let row = ns.substring(with: m.range)
                    if let v = regexFirst(row, pattern: "<TotaltaxIncludedAmount(?:\\s[^>]*)?>\\s*([^<]*?)\\s*</TotaltaxIncludedAmount>", group: 1),
                       let num = Double(v.replacingOccurrences(of: ",", with: "")) {
                        sum += num; found = true
                    }
                }
            }
            if found { amtRaw = String(format: "%.2f", sum) }
        }
        if amtRaw.isEmpty {
            let a = pick(["TotalAmWithoutTax", "TotalAmount"])
            let t = pick(["TotalTaxAm", "TotalTax"])
            if let av = Double(a.replacingOccurrences(of: ",", with: "")) {
                let tv = Double(t.replacingOccurrences(of: ",", with: "")) ?? 0
                amtRaw = String(format: "%.2f", av + tv)
            }
        }
        if !amtRaw.isEmpty, let v = Double(amtRaw.replacingOccurrences(of: ",", with: "")) {
            out["amount"] = v
        }
        // 发票号：EIid 是数电票 XML 的字段名（石化/OSS 来源常见）
        let invoiceNo = pick(["InvoiceNo", "Fphm", "fphm", "EIid", "eIid"])
        if !invoiceNo.isEmpty { out["invoice_no"] = invoiceNo }
        // 开票日期：IssueTime 可能带时分秒，只取日期部分
        var dateVal = pick(["IssueTime", "InvoiceDate", "invoiceDate", "Kprq", "kprq"])
        if dateVal.count > 10, let sp = dateVal.firstIndex(of: " ") { dateVal = String(dateVal[..<sp]) }
        if !dateVal.isEmpty { out["date"] = dateVal }
        let seller = pick(["SellerName", "saleName", "XsfMc", "xsfmc"])
        if !seller.isEmpty { out["seller"] = seller }
        // 销售方税号：SellerIdNum 是数电票写法
        let sellerTax = pick(["SellerTaxNum", "saleTaxNum", "saleTaxNo", "XsfNsrsbh", "SellerIdNum"])
        if !sellerTax.isEmpty { out["seller_tax_id"] = sellerTax }
        let buyer = pick(["BuyerName", "buyername", "GmfMc", "gmfmc"])
        if !buyer.isEmpty { out["buyer"] = buyer }
        // 购买方税号：BuyerIdNum 是数电票写法
        let tax = pick(["BuyerTaxNum", "buyerTaxNo", "buyerTaxNum", "GmfNsrsbh", "BuyerIdNum"])
        if !tax.isEmpty { out["tax_id"] = tax }
        return out
    }

    // MARK: - PDF 转 JPG

    func pdfToJpg(_ data: Data) -> Data? {
        // firstPageImage 是整页渲染（PDFKit draw），文字型/图片型 PDF 都能转出图
        guard let doc = PDFDocumentProxy(data: data), let image = doc.firstPageImage else { return nil }
        return image.jpegData(compressionQuality: 0.92)
    }

    // MARK: - 落盘 + 打包

    /// 处理单条链接时，就把它要的格式文件下载并写盘（不打包）。
    /// 这样「全部链接处理完」时文件已经躺在手机上，汇总和打包都不用再等下载。
    func saveItem(record: inout [String: Any], out: URL, saveFmts: Set<String>, byBuyer: Bool) {
        guard (record["error"] as? String ?? "").isEmpty, (record["skipped"] as? Bool) != true else { return }
        let files = record["_files"] as? [[String: Any]] ?? []
        var downloaded: [(fmt: String, data: Data)] = []
        var pdfBytes: Data? = nil
        for f in files {
            guard let fmt = f["fmt"] as? String else { continue }
            var d: Data? = nil
            if let b64 = f["data"] as? String, !b64.isEmpty { d = Data(base64Encoded: b64) }
            if (d == nil || d!.isEmpty), let u = f["url"] as? String, !u.isEmpty { d = downloadForSave(u) }
            guard let data = d, !data.isEmpty else { continue }
            if normFmt(fmt) == "pdf" { pdfBytes = data }
            downloaded.append((fmt, data))
        }
        let buyer = (record["buyer"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (record["seller"] as? String ?? "")
        let amount = record["amount"] as? Double ?? 0
        let no = record["invoice_no"] as? String ?? ""
        var names: [String] = []
        var paths: [String] = []
        var nameMap: [String: String] = [:]   // 格式 -> 真实文件名（日志里逐格式显示）
        func put(_ data: Data, _ fmt: String) {
            guard let rel = writeFile(data, fmt: fmt, seq: 0, buyer: buyer, amount: amount,
                                     no: no, out: out, byBuyer: byBuyer) else { return }
            let base = (rel as NSString).lastPathComponent
            names.append(base)
            paths.append(rel)
            nameMap[fmt.uppercased()] = base
        }
        for (fmt, data) in downloaded {
            guard saveFmts.contains(normFmt(fmt)) else { continue }
            put(data, fmt)
        }
        // 勾了图片但源站没图：用 PDF 首页转 JPG 补上（和原来落盘阶段一致）
        if record["_needJpg"] as? Bool == true, saveFmts.contains("jpg"),
           !downloaded.contains(where: { normFmt($0.fmt) == "jpg" }) {
            if let pd = pdfBytes {
                if let jpg = pdfToJpg(pd) { put(jpg, "jpg") }
                else { record["error"] = FetchError.saveFailed + "（PDF 转图片失败）" }
            } else {
                record["error"] = FetchError.saveFailed + "（PDF 未下载，无法转图片）"
            }
        }
        if names.isEmpty, (record["error"] as? String ?? "").isEmpty {
            record["error"] = FetchError.saveFailed
        }
        // files 保持「格式名」；真实文件名放内部字段，供日志逐格式显示
        record["_paths"] = paths
        record["_nameMap"] = nameMap
    }

    /// 写一个文件到「格式/（购买方/）」目录，返回相对路径；seq>0 时加序号前缀
    private func writeFile(_ d: Data, fmt: String, seq: Int, buyer: String, amount: Double,
                           no: String, out: URL, byBuyer: Bool) -> String? {
        let buyerSafe = safeFileName(buyer)
        let ext = normFmt(fmt)
        let dirName = fmtDir(fmt)
        let baseDir = byBuyer ? out.appendingPathComponent(buyerSafe) : out
        let dir = baseDir.appendingPathComponent(dirName, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let amtStr = amount > 0 ? String(format: "%.2f", amount) : "na"
        var buyerShort = String(buyerSafe.prefix(24))
        func nm() -> String {
            let head = seq > 0 ? String(format: "%02d_", seq) : ""
            return safeFileName("\(head)\(amtStr)_\(no)_\(buyerShort).\(ext)")
        }
        var fileName = nm()
        while fileName.utf8.count > 170, buyerShort.count > 4 {
            buyerShort = String(buyerShort.dropLast())
            fileName = nm()
        }
        guard (try? d.write(to: dir.appendingPathComponent(fileName))) != nil else { return nil }
        return (byBuyer ? buyerSafe + "/" : "") + dirName + "/" + fileName
    }

    /// 收尾：校验落盘结果 + 按最终序号改名 + 写明细表。不再下载任何文件。
    func finalizeFiles(manifest: inout [[String: Any]], out: URL) -> Bool {
        // 落盘校验：本该有文件却一个都没写出来 → 判失败，别让统计虚高
        for i in 0..<manifest.count {
            guard (manifest[i]["error"] as? String ?? "").isEmpty else { continue }
            if (manifest[i]["skipped"] as? Bool) == true { continue }
            if (manifest[i]["_paths"] as? [String] ?? []).isEmpty {
                manifest[i]["error"] = FetchError.saveFailed
            }
        }
        // 序号改名：写盘时还不知道最终序号（乱序完成），这里统一补前缀，纯改名、毫秒级
        for i in 0..<manifest.count {
            guard let seq = manifest[i]["seq"] as? Int, seq > 0,
                  let paths = manifest[i]["_paths"] as? [String], !paths.isEmpty else { continue }
            var names: [String] = []
            var newPaths: [String] = []
            for rel in paths {
                let dir = (rel as NSString).deletingLastPathComponent
                let base = (rel as NSString).lastPathComponent
                let newBase = String(format: "%02d_%@", seq, base)
                let src = out.appendingPathComponent(rel)
                let dst = out.appendingPathComponent(dir.isEmpty ? newBase : dir + "/" + newBase)
                try? fm.moveItem(at: src, to: dst)
                names.append(newBase)
                newPaths.append(dir.isEmpty ? newBase : dir + "/" + newBase)
            }
            manifest[i]["files"] = names
            manifest[i]["_paths"] = newPaths
        }
        writeDetailCSV(manifest: manifest, out: out)
        return true
    }

    /// 打包目录（点「打包下载」时才调用）
    func packDirectory(_ dir: URL) -> Data? { return zipDirectory(dir) }

    /// 格式归一化：jpg/jpeg/png 统一按 jpg 处理
    private func normFmt(_ f: String) -> String {
        let l = f.lowercased()
        return ["jpg", "jpeg", "png"].contains(l) ? "jpg" : l
    }
    /// 子目录名（与网页版一致）
    private func fmtDir(_ f: String) -> String {
        switch normFmt(f) {
        case "pdf": return "PDF"
        case "xml": return "XML"
        case "ofd": return "OFD"
        case "jpg": return "图片"
        default: return f.uppercased()
        }
    }

    private func seqOf(_ m: [[String: Any]], _ i: Int) -> Int { m[i]["seq"] as? Int ?? (i + 1) }
    private func buyerOf(_ m: [[String: Any]], _ i: Int) -> String {
        let b = m[i]["buyer"] as? String ?? ""
        return b.isEmpty ? "未识别购买方" : b
    }
    private func amountOf(_ m: [[String: Any]], _ i: Int) -> Double { m[i]["amount"] as? Double ?? 0 }
    private func noOf(_ m: [[String: Any]], _ i: Int) -> String { m[i]["invoice_no"] as? String ?? "" }

    /// 写单个发票文件到按购买方/格式分的目录
    private func writeOne(_ d: Data, idx: Int, fmt: String, seq: Int, buyer: String, amount: Double, no: String, out: URL, byBuyer: Bool, manifest: inout [[String: Any]]) {
        let buyerSafe = safeFileName(buyer)
        let ext = normFmt(fmt)
        // 勾了「按购买方分文件夹」才建购买方层；否则按 格式/文件 平铺
        let baseDir = byBuyer ? out.appendingPathComponent(buyerSafe) : out
        let dir = baseDir.appendingPathComponent(fmtDir(fmt), isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // 与网页版命名对齐：金额取不到写 na，购买方截断，整串控制在文件系统上限内
        let amtStr = amount > 0 ? String(format: "%.2f", amount) : "na"
        var buyerShort = String(buyerSafe.prefix(24))
        var fileName = safeFileName("\(String(format: "%02d", seq))_\(amtStr)_\(no)_\(buyerShort).\(ext)")
        while fileName.utf8.count > 170, buyerShort.count > 4 {
            buyerShort = String(buyerShort.dropLast())
            fileName = safeFileName("\(String(format: "%02d", seq))_\(amtStr)_\(no)_\(buyerShort).\(ext)")
        }
        guard (try? d.write(to: dir.appendingPathComponent(fileName))) != nil else { return }
        var cur = manifest[idx]["files"] as? [String] ?? []
        if !cur.contains(fileName) { cur.append(fileName) }
        manifest[idx]["files"] = cur
    }

    /// 生成明细表 CSV（对应原项目的 xlsx，字段一致）
    private func writeDetailCSV(manifest: [[String: Any]], out: URL) {
        // 列顺序对齐网页版明细表：序号/金额/开票日期/发票号码/购买方名称/购买方税号/销售方名称/销售方税号
        var lines = ["序号,金额,开票日期,发票号码,购买方名称,购买方税号,销售方名称,销售方税号"]
        func esc(_ s: String) -> String {
            if s.contains(",") || s.contains("\"") || s.contains("\n") {
                return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return s
        }
        // 2026-11-06 / 2026/11/06 → 2026年11月6日
        func fmtDate(_ s: String) -> String {
            let p = "(\\d{4})[\\-/年](\\d{1,2})[\\-/月](\\d{1,2})"
            guard let y = regexFirst(s, pattern: p, group: 1),
                  let mo = regexFirst(s, pattern: p, group: 2),
                  let d = regexFirst(s, pattern: p, group: 3) else { return s }
            return "\(y)年\(Int(mo) ?? 0)月\(Int(d) ?? 0)日"
        }
        var total: Double = 0
        var okCount = 0
        for m in manifest {
            guard (m["error"] as? String ?? "").isEmpty else { continue }
            if (m["skipped"] as? Bool) == true { continue }   // 跳过项不写明细
            let seq = m["seq"] as? Int ?? 0
            let amount = m["amount"] as? Double ?? 0
            total += amount
            okCount += 1
            let date = fmtDate(m["date"] as? String ?? "")
            let no = m["invoice_no"] as? String ?? ""
            let buyer = m["buyer"] as? String ?? ""
            let tax = m["tax_id"] as? String ?? ""
            let seller = m["seller"] as? String ?? ""
            let stax = m["seller_tax_id"] as? String ?? ""
            lines.append("\(seq),\(String(format: "%.2f", amount)),\(esc(date)),\(esc(no)),\(esc(buyer)),\(esc(tax)),\(esc(seller)),\(esc(stax))")
        }
        // 合计行首列写「合计」，金额放第二列，与表头对齐
        lines.append("合计,\(String(format: "%.2f", total)),\(okCount) 张,,,,,")
        let csv = "\u{FEFF}" + lines.joined(separator: "\r\n")
        let f = DateFormatter()
        f.dateFormat = "M月d日"
        let name = "\(f.string(from: Date()))明细表.csv"
        try? csv.data(using: .utf8)?.write(to: out.appendingPathComponent(name))
    }
    private func safeFileName(_ s: String) -> String {
        var out = ""
        for c in s {
            if c == "/" || c == "\\" || c == ":" || c == "*" || c == "?" || c == "\"" || c == "<" || c == ">" || c == "|" {
                out.append("_")
            } else {
                out.append(c)
            }
        }
        return out
    }

    private func zipDirectory(_ dir: URL) -> Data? {
        let files = (try? fm.subpathsOfDirectory(atPath: dir.path)) ?? []
        let data = NSMutableData()
        // DOS 时间戳（0 是非法日期，部分解压工具会报错）
        let cal = Calendar(identifier: .gregorian)
        let now = Date()
        let dv = UInt16(((cal.component(.year, from: now) - 1980) << 9)
                        | (cal.component(.month, from: now) << 5)
                        | cal.component(.day, from: now))
        let tv = UInt16((cal.component(.hour, from: now) << 11)
                        | (cal.component(.minute, from: now) << 5)
                        | (cal.component(.second, from: now) / 2))
        var tvl = tv.littleEndian, dvl = dv.littleEndian
        let zipTime: [UInt8] = withUnsafeBytes(of: tvl) { Array($0) } + withUnsafeBytes(of: dvl) { Array($0) }
        // bit 11 = 文件名为 UTF-8，中文文件夹名在 Windows 解压才不乱码
        let flag: [UInt8] = [0x00, 0x08]
        var central: [(name: String, crc: UInt32, size: UInt32, offset: UInt32)] = []
        for rel in files {
            let full = dir.appendingPathComponent(rel)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            guard let content = try? Data(contentsOf: full) else { continue }
            let nameData = rel.data(using: String.Encoding.utf8) ?? Data()
            let crc = crc32(content)
            let offset = UInt32(data.length)
            var local = Data()
            local.append(contentsOf: [0x50, 0x4b, 0x03, 0x04])
            local.append(contentsOf: [20, 0])
            local.append(contentsOf: flag)
            local.append(contentsOf: [0, 0])
            local.append(contentsOf: zipTime)
            var sz = UInt32(content.count).littleEndian
            var cr = crc.littleEndian
            var nl = UInt16(nameData.count).littleEndian
            local.append(contentsOf: withUnsafeBytes(of: cr) { Array($0) })
            local.append(contentsOf: withUnsafeBytes(of: sz) { Array($0) })
            local.append(contentsOf: withUnsafeBytes(of: sz) { Array($0) })
            local.append(contentsOf: withUnsafeBytes(of: nl) { Array($0) })
            local.append(contentsOf: withUnsafeBytes(of: UInt16(0).littleEndian) { Array($0) })
            local.append(nameData)
            local.append(content)
            data.append(local)
            central.append((rel, crc, UInt32(content.count), offset))
        }
        let centralStart = UInt32(data.length)
        for c in central {
            let nameData = c.name.data(using: String.Encoding.utf8) ?? Data()
            var cd = Data()
            cd.append(contentsOf: [0x50, 0x4b, 0x01, 0x02])
            cd.append(contentsOf: [20, 0, 20, 0])
            cd.append(contentsOf: flag)
            cd.append(contentsOf: [0, 0])
            cd.append(contentsOf: zipTime)
            var cr = c.crc.littleEndian, sz = c.size.littleEndian, off = c.offset.littleEndian
            var nl = UInt16(nameData.count).littleEndian
            cd.append(contentsOf: withUnsafeBytes(of: cr) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: sz) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: sz) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: nl) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: UInt16(0).littleEndian) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: UInt16(0).littleEndian) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: UInt16(0).littleEndian) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: UInt16(0).littleEndian) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: UInt32(0).littleEndian) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: off) { Array($0) })
            cd.append(nameData)
            data.append(cd)
        }
        let centralSize = UInt32(data.length) - centralStart
        var end = Data()
        end.append(contentsOf: [0x50, 0x4b, 0x05, 0x06, 0, 0, 0, 0])
        var cn = UInt16(central.count).littleEndian
        var cs = centralSize.littleEndian, co = centralStart.littleEndian
        end.append(contentsOf: withUnsafeBytes(of: cn) { Array($0) })
        end.append(contentsOf: withUnsafeBytes(of: cn) { Array($0) })
        end.append(contentsOf: withUnsafeBytes(of: cs) { Array($0) })
        end.append(contentsOf: withUnsafeBytes(of: co) { Array($0) })
        end.append(contentsOf: [0, 0])
        data.append(end)
        return data as Data
    }

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for b in data {
            crc ^= UInt32(b)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 != 0 ? 0xEDB88320 : 0) }
        }
        return ~crc
    }

    // MARK: - ZIP / PDF 解压（简易）

    func unzip(_ data: Data) -> [(String, Data)]? {
        var out: [(String, Data)] = []
        var pos = 0
        let bytes = [UInt8](data)
        while pos + 30 <= bytes.count {
            guard bytes[pos] == 0x50, bytes[pos+1] == 0x4b, bytes[pos+2] == 0x03, bytes[pos+3] == 0x04 else { break }
            let flags = UInt16(bytes[pos+6]) | (UInt16(bytes[pos+7]) << 8)
            let method = UInt16(bytes[pos+8]) | (UInt16(bytes[pos+9]) << 8)
            var compSize = Int(UInt32(bytes[pos+18]) | (UInt32(bytes[pos+19]) << 8) | (UInt32(bytes[pos+20]) << 16) | (UInt32(bytes[pos+21]) << 24))
            let nameLen = Int(UInt16(bytes[pos+26]) | (UInt16(bytes[pos+27]) << 8))
            let extraLen = Int(UInt16(bytes[pos+28]) | (UInt16(bytes[pos+29]) << 8))
            let nameStart = pos + 30
            let dataStart = nameStart + nameLen + extraLen
            // data descriptor（bit 3）：本地头里大小不可信，跳到下一个条目
            if flags & 0x08 != 0, compSize == 0 {
                var next = dataStart
                while next + 4 <= bytes.count {
                    if bytes[next] == 0x50, bytes[next+1] == 0x4b, bytes[next+2] == 0x03, bytes[next+3] == 0x04 { break }
                    next += 1
                }
                pos = next
                continue
            }
            guard dataStart + compSize <= bytes.count else { break }
            let nameBytes = Data(bytes[nameStart..<(nameStart+nameLen)])
            var nm = String(data: nameBytes, encoding: .utf8)
            if nm == nil {
                let gbk = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
                nm = String(data: nameBytes, encoding: String.Encoding(rawValue: gbk))
            }
            guard let name = nm, !name.isEmpty else { pos = dataStart + compSize; continue }
            var content = Data(bytes[dataStart..<(dataStart+compSize)])
            if method == 8 {
                guard let inf = inflateData(content) else {
                    pos = dataStart + compSize        // 解压失败：跳过，绝不把压缩字节当文件
                    continue
                }
                content = inf
            }
            if !name.hasSuffix("/") { out.append((name, content)) }
            pos = dataStart + compSize
        }
        return out.isEmpty ? nil : out
    }

    /// 解 deflate。ZIP 条目是 raw DEFLATE（RFC1951），必须用 COMPRESSION_ZLIB；
    /// 用 inflateInit_ 是 RFC1950（带 header），会直接报 data error。
    private func inflateData(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let src = [UInt8](data)
        var cap = max(src.count * 6, 65536)
        for _ in 0..<5 {
            var dst = [UInt8](repeating: 0, count: cap)
            let n = compression_decode_buffer(&dst, cap, src, src.count, nil, COMPRESSION_ZLIB)
            if n > 0 { return Data(dst.prefix(n)) }
            cap *= 4
        }
        return nil
    }

    // MARK: - 正则工具

    private func regexFirst(_ text: String, pattern: String, group: Int = 0) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let r = m.range(at: group)
        if r.location == NSNotFound { return nil }
        return ns.substring(with: r)
    }
}

// PDFKit 包装
private class PDFDocumentProxy {
    let doc: PDFDocument
    init?(data: Data) { guard let d = PDFDocument(data: data) else { return nil }; doc = d }
    var firstPageImage: UIImage? {
        guard let page = doc.page(at: 0) else { return nil }
        let bounds = page.bounds(for: .mediaBox)
        let scale: CGFloat = 2.0
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.cgContext.scaleBy(x: scale, y: scale)
            page.draw(with: .mediaBox, to: ctx.cgContext)
        }
    }
}

/// 禁止 URLSession 自动跟随重定向，好让调用方拿到 302 的 Location 头
class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // 传 nil = 不跟随，直接把 3xx 响应交给调用方
        completionHandler(nil)
    }
}

/// 诺诺接口全局限速器：自适应调整间隔，被限流就放慢、连续成功就慢慢提速。
/// 对应 Python 的 _nn_wait_slot / _nn_note_limit / _nn_note_ok。
/// 节流器统一接口：固定间隔版与令牌桶版共用
protocol NuonuoPacing: AnyObject {
    func waitSlot()
    func noteLimit()
    func noteOK()
}

class NuonuoThrottle: NuonuoPacing {
    private let lock = NSLock()
    private var interval: Double
    private var nextSlot: Double = 0
    private var penalized = false
    private let minInterval: Double
    private let maxInterval: Double

    init(interval: Double = 1.0, minInterval: Double = 0.45, maxInterval: Double = 2.0) {
        self.interval = interval
        self.minInterval = minInterval
        self.maxInterval = maxInterval
    }

    /// 按批大小设置起始速率：短批用快档，长批用安全档（对应 Python 的 _base 逻辑）
    func primeForBatch(_ count: Int) {
        lock.lock()
        // 没被限流过就用批大小对应的档位；被罚过则沿用当前慢档
        if !penalized { interval = count <= 14 ? 0.6 : 1.0 }
        penalized = false
        lock.unlock()
    }

    func waitSlot() {
        lock.lock()
        let now = Date().timeIntervalSince1970
        let slot = max(now, nextSlot)
        nextSlot = slot + interval
        lock.unlock()
        let wait = slot - now
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    }

    /// 收到「请求频繁」：整体降速并推后时间片
    func noteLimit() {
        lock.lock()
        penalized = true
        interval = min(maxInterval, interval * 1.25)
        nextSlot = max(nextSlot, Date().timeIntervalSince1970 + interval * 2)
        lock.unlock()
    }

    /// 请求成功：缓慢提速
    func noteOK() {
        lock.lock()
        interval = max(minInterval, interval * 0.95)   // 403 后更快恢复到正常速率，避免整批被拖慢
        lock.unlock()
    }
}

/// 令牌桶限流：实测诺诺接口约 29 个初始令牌 + 每 2s 补 1 个。
/// 桶满时全速跑（22 条不等），桶空后严格 2s/个，兼顾短批速度与长批稳定。
final class NuonuoTokenBucket: NuonuoPacing {
    private let capacity: Double
    private let refillRate: Double
    private var tokens: Double
    private var lastRefill: Date
    private let lock = NSLock()

    init(capacity: Double = 25, refillPerSec: Double = 0.5) {
        self.capacity = capacity
        self.refillRate = refillPerSec
        self.tokens = capacity
        self.lastRefill = Date()
    }

    /// 取一个令牌；不够则等待补充（不会失败）
    func waitSlot() {
        while true {
            lock.lock()
            let now = Date()
            tokens = min(capacity, tokens + now.timeIntervalSince(lastRefill) * refillRate)
            lastRefill = now
            if tokens >= 1 {
                tokens -= 1
                lock.unlock()
                return
            }
            let need = (1 - tokens) / refillRate
            lock.unlock()
            Thread.sleep(forTimeInterval: min(need, 2.0))
        }
    }

    /// 撞限流：清桶并额外退避
    func noteLimit() {
        lock.lock()
        tokens = 0
        lastRefill = Date().addingTimeInterval(2)
        lock.unlock()
    }
    func noteOK() {}   // 匀速补充，不额外提速
}

/// 并发下载结果的线程安全容器（避免逃逸闭包捕获可变局部变量）
/// 并发下载时的失败原因收集器：每种格式各记一个原因，最后挑最具体的报给用户
final class ReasonBox {
    private var reasons: [String: String] = [:]
    private let lock = NSLock()
    func put(_ key: String, _ reason: String) {
        lock.lock(); reasons[key] = reason; lock.unlock()
    }
    /// 挑一个最具体的失败原因：明确的 HTTP/业务原因优先于笼统的网络原因
    func best() -> String? {
        lock.lock(); defer { lock.unlock() }
        if reasons.isEmpty { return nil }
        let order = [FetchError.notFound, FetchError.forbidden, FetchError.business,
                     FetchError.tooFrequent, FetchError.serverError, FetchError.timeout]
        for o in order {
            for (_, r) in reasons where r.hasPrefix(o) { return r }
        }
        return reasons.values.first
    }
}

final class DataBox {
    private var store: [String: Data] = [:]
    private let lock = NSLock()
    func put(_ key: String, _ value: Data) {
        lock.lock(); store[key] = value; lock.unlock()
    }
    func get(_ key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }; return store[key]
    }
}

/// 并发落盘结果容器：收集已下载文件，最后统一写入 manifest
final class SaveBox {
    private var items: [(idx: Int, fmt: String, data: Data)] = []
    private let lock = NSLock()
    func add(_ idx: Int, _ fmt: String, _ data: Data) {
        lock.lock(); items.append((idx, fmt, data)); lock.unlock()
    }
    func all() -> [(idx: Int, fmt: String, data: Data)] {
        lock.lock(); defer { lock.unlock() }; return items
    }
}
