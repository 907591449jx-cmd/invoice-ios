import Foundation
import CryptoKit
import Security

/// 授权模块：无服务器条件下的卡密校验。
///
/// 方案：卡密由本机私钥 Ed25519 签名，App 只内置公钥。
/// 用户粘贴卡密 → App 验签 → 比对设备码 → 激活。
/// 全程离线，不经过任何服务器。
///
/// 卡密格式：DJT1.<payload_b64url>.<sig_b64url>
///   payload = {"v":1,"d":"<设备码哈希>","n":<序号>,"t":<签发时间>,"exp":0}
///   exp = 0 表示永久有效
final class License {

    /// 内嵌公钥（hex，64 字符）。换密钥后必须重新编译 App。
    static let PUBLIC_KEY_HEX = "5e898db68c7d7ed7828a2f191fc72cb95e52af8d2a99a679239bdd6433198777"

    /// 试用天数（首次启动起算）
    static let TRIAL_DAYS = 7

    private static let SERVICE = "com.jiangfeng.invoice.license"
    private static let K_DEVICE = "device_code"
    private static let K_TRIAL = "trial_start"
    private static let K_LICENSE = "license_record"
    private static let K_LASTSEEN = "last_seen"

    /// 授权状态快照
    struct State {
        var activated = false
        var deviceCode = ""
        var trialDaysLeft = 0
        var trialTotal = License.TRIAL_DAYS
        var activatedAt: Date?
        var cardSeq = 0
        var clockTampered = false
        var reason = ""
        /// 到期时间；nil = 永久有效
        var expiresAt: Date?
        /// 剩余天数（永久有效时为 0）
        var daysLeft = 0

        /// 是否允许使用受保护功能
        var allowed: Bool { activated || trialDaysLeft > 0 }

        var asDict: [String: Any] {
            var d: [String: Any] = [
                "activated": activated,
                "device_code": deviceCode,
                "trial_days_left": trialDaysLeft,
                "trial_days_total": trialTotal,
                "allowed": allowed,
                "clock_tampered": clockTampered
            ]
            if let t = activatedAt { d["activated_at"] = t.timeIntervalSince1970 * 1000 }
            if cardSeq > 0 { d["card_seq"] = cardSeq }
            // 到期信息：expires_at = 0 表示永久，前端据此区分「永久有效」和「限期卡」
            d["expires_at"] = (expiresAt?.timeIntervalSince1970 ?? 0) * 1000
            d["permanent"] = (expiresAt == nil)
            d["days_left"] = daysLeft
            if !reason.isEmpty { d["reason"] = reason }
            return d
        }
    }

    // MARK: - Keychain

    private static func kcRead(_ account: String) -> Data? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SERVICE,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    @discardableResult
    private static func kcWrite(_ account: String, _ data: Data) -> Bool {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SERVICE,
            kSecAttrAccount as String: account
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let st = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if st == errSecSuccess { return true }
        if st == errSecItemNotFound {
            var add = q
            add.merge(attrs) { _, new in new }
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    private static func kcDelete(_ account: String) {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SERVICE,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(q as CFDictionary)
    }

    // MARK: - 算法（纯函数，LicenseSelfTest 直接复用，避免两处实现漂移）

    /// 归一化：只保留 ASCII 字母数字并转大写。
    /// 与签发脚本 make_card.py 的 norm_device 完全一致。
    static func normalize(_ s: String) -> String {
        let up = s.uppercased()
        let scalars = up.unicodeScalars.filter { sc in
            (sc.value >= 48 && sc.value <= 57) || (sc.value >= 65 && sc.value <= 90)
        }
        return String(String.UnicodeScalarView(scalars))
    }

    /// 设备码哈希：SHA256(归一化设备码) 的前 16 字节 hex（32 字符）。
    /// 与 make_card.py 的 device_hash 完全一致。
    static func deviceHash(of code: String) -> String {
        let n = normalize(code)
        let digest = SHA256.hash(data: Data(n.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(32))
    }

    /// Base64URL 解码（无 padding）
    static func b64urlDecode(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let pad = (4 - t.count % 4) % 4
        t += String(repeating: "=", count: pad)
        return Data(base64Encoded: t)
    }

    /// 卡密校验（不碰 Keychain）。返回 (是否通过, 失败原因)
    static func check(card raw: String, publicKeyHex: String, deviceHash: String) -> (Bool, String) {
        let card = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !card.isEmpty else { return (false, "请输入卡密") }
        let parts = card.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[0] == "DJT1" else { return (false, "卡密格式不正确") }
        guard let payload = b64urlDecode(parts[1]),
              let sig = b64urlDecode(parts[2]) else { return (false, "卡密内容损坏") }
        guard sig.count == 64 else { return (false, "签名长度异常") }

        var d = Data()
        var hex = publicKeyHex
        if hex.count % 2 == 1 { hex += "0" }
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let b = UInt8(hex[idx..<next], radix: 16) else { return (false, "内置公钥损坏") }
            d.append(b)
            idx = next
        }
        guard d.count == 32 else { return (false, "内置公钥损坏") }
        guard let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: d) else {
            return (false, "内置公钥无效")
        }
        guard pub.isValidSignature(sig, for: payload) else {
            return (false, "卡密签名无效（可能被修改或伪造）")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return (false, "卡密内容无法解析")
        }
        let v = (obj["v"] as? Int) ?? 0
        guard v == 1 else { return (false, "卡密版本不兼容") }
        let dh = (obj["d"] as? String) ?? ""
        guard dh == deviceHash else { return (false, "卡密与本机设备码不匹配") }
        let exp = (obj["exp"] as? Double) ?? 0
        if exp > 0, exp < Date().timeIntervalSince1970 { return (false, "卡密已过期") }
        return (true, "")
    }

    // MARK: - 设备码

    /// 设备码：16 位大写 hex（64 bit 熵）。
    /// 存 Keychain —— 卸载重装、覆盖升级都不丢，所以「一码一机」是真的一机。
    static func deviceCode() -> String {
        if let d = kcRead(K_DEVICE), let s = String(data: d, encoding: .utf8), !s.isEmpty {
            return s
        }
        var b = [UInt8](repeating: 0, count: 8)
        if SecRandomCopyBytes(kSecRandomDefault, 8, &b) != errSecSuccess {
            // 极罕见的失败路径：用时间戳兜底
            let t = UInt64(Date().timeIntervalSince1970 * 1000)
            for i in 0..<8 { b[i] = UInt8((t >> (UInt64(i) * 8)) & 0xFF) }
        }
        let hex = b.map { String(format: "%02X", $0) }.joined()
        kcWrite(K_DEVICE, Data(hex.utf8))
        return hex
    }

    /// 展示用的分组格式：XXXX-XXXX-XXXX-XXXX
    static func deviceCodeDisplay() -> String {
        let c = deviceCode()
        guard c.count == 16 else { return c }
        var out = ""
        for i in stride(from: 0, to: 16, by: 4) {
            if i > 0 { out += "-" }
            out += c[c.index(c.startIndex, offsetBy: i)..<c.index(c.startIndex, offsetBy: i + 4)]
        }
        return out
    }

    // MARK: - 试用期

    /// 首次启动时间（试用起点）。存 Keychain，重装不重置。
    private static func trialStart() -> Date {
        if let d = kcRead(K_TRIAL), let v = try? JSONDecoder().decode(Double.self, from: d) {
            return Date(timeIntervalSince1970: v)
        }
        let now = Date()
        kcWrite(K_TRIAL, (try? JSONEncoder().encode(now.timeIntervalSince1970)) ?? Data())
        return now
    }

    /// 剩余试用天数（不足一天按一天算，最少 0）
    private static func trialDaysLeft() -> Int {
        let start = trialStart()
        let used = Date().timeIntervalSince(start)
        let left = TimeInterval(TRIAL_DAYS * 86400) - used
        if left <= 0 { return 0 }
        return Int(ceil(left / 86400))
    }

    // MARK: - 防改系统时间

    /// 检测系统时间被往回拨：比上次记录的时间早超过 1 天即判定异常。
    /// 一小时查一次即可，避免每次请求都写 Keychain。
    private static func detectClockTamper() -> Bool {
        let now = Date()
        let last = lastSeenValue()
        // 一小时内不重复判定（lastSeen 为 0 表示首次记录）
        if last > 0, now.timeIntervalSince(Date(timeIntervalSince1970: last)) < 3600 {
            return false
        }
        var tampered = false
        if last > 0, now.timeIntervalSince(Date(timeIntervalSince1970: last)) < -86400 {
            tampered = true
        }
        // 记录本次时间（若被回拨则保留原值，不让它继续往回走）
        if !tampered {
            kcWrite(K_LASTSEEN, (try? JSONEncoder().encode(now.timeIntervalSince1970)) ?? Data())
        }
        return tampered
    }

    private static func lastSeenValue() -> Double {
        if let d = kcRead(K_LASTSEEN), let v = try? JSONDecoder().decode(Double.self, from: d) { return v }
        return 0
    }

/// 并发拉黑名单的两个来源（文件 + issue）的收集器
final class RevokeFetchBox {
    private var fileList: [[String: Any]] = []
    private var issueList: [[String: Any]] = []
    private let lock = NSLock()
    func put(_ key: String, _ list: [[String: Any]]) {
        lock.lock()
        if key == "file" { fileList = list } else { issueList = list }
        lock.unlock()
    }
    var file: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return fileList }
    var issues: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return issueList }
}


    // MARK: - 激活记录

    private struct Record: Codable {
        var activatedAt: Double
        var deviceHash: String
        var seq: Int
        var expiresAt: Double   // 0 = 永久
        var issuedAt: Double = 0
        var payloadID: String = ""   // 卡密唯一 id（撤销黑名单用）
    }

    private static func record() -> Record? {
        guard let d = kcRead(K_LICENSE) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: d)
    }

    // MARK: - 状态查询

    /// 当前授权状态。每次调用都会顺带做一次防改时间检测。
    static func state() -> State {
        var st = State()
        st.deviceCode = deviceCodeDisplay()
        st.trialTotal = TRIAL_DAYS

        let tampered = detectClockTamper()
        st.clockTampered = tampered

        if let r = record() {
            st.activated = true
            st.activatedAt = Date(timeIntervalSince1970: r.activatedAt)
            st.cardSeq = r.seq
            if r.expiresAt > 0 {
                // 限期卡：算出到期时间与剩余天数
                st.expiresAt = Date(timeIntervalSince1970: r.expiresAt)
                let remain = r.expiresAt - Date().timeIntervalSince1970
                if remain <= 0 {
                    st.activated = false
                    st.reason = "卡密已过期"
                } else {
                    st.daysLeft = Int(ceil(remain / 86400))
                }
            }
            // 激活后仍然记录设备码，换机后这个码失效（设备码在 Keychain，换机即换码）
            if r.deviceHash != deviceHash(of: deviceCode()) {
                st.activated = false
                st.reason = "卡密与当前设备不匹配"
            }
            // 被撤销的卡：锁定（黑名单缓存在本地，启动时会静默更新）
            if isRevoked(r.payloadID) {
                st.activated = false
                st.reason = "卡密已被撤销，请换新卡密激活"
            }
        }

        st.trialDaysLeft = trialDaysLeft()
        if !st.activated && st.trialDaysLeft <= 0 {
            st.reason = st.reason.isEmpty ? "试用期已结束，请输入卡密解锁" : st.reason
        }
        return st
    }

    /// 是否允许使用受保护功能
    static func allowed() -> Bool { state().allowed }

    // MARK: - 撤销黑名单

    /// 黑名单文件：签发页撤销卡密时写这个文件，App 启动静默拉一次缓存本地。
    /// 约定：{"v":1,"revoked":[{"id":"<sha256(payload)前16hex>","t":...,"note":"..."}]}
    static let REVOKE_URL = URL(string:
        "https://raw.githubusercontent.com/907591449jx-cmd/invoice-ios/main/license-revoke.json")!

    /// 黑名单的 api 读取地址：实时（无 CDN 延迟），raw 拉不到时用它。
    /// 公开仓库的 contents 接口匿名可读。
    static let REVOKE_API_URL = URL(string:
        "https://api.github.com/repos/907591449jx-cmd/invoice-ios/contents/license-revoke.json")!

    /// 撤销 Issue 列表：标题带 [revoke] 的 issue 即一条撤销请求。
    /// 公开仓库的 issue 匿名可读，所以撤销的「降级通道」不依赖任何工作流。
    static let REVOKE_ISSUES_URL = URL(string:
        "https://api.github.com/repos/907591449jx-cmd/invoice-ios/issues?state=all&per_page=100")!

    private static var revokeCacheFile: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("license_revoked.json")
    }
    private static let revokeLock = NSLock()
    private static var lastRevokeFetch: Double = 0

    /// 卡密唯一 id：SHA256(payload 原始字节) 前 16 hex。签发端（card.html）同算法。
    static func cardID(ofPayload payload: Data) -> String {
        let digest = SHA256.hash(data: payload)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(16))
    }

    private static func revokedList() -> [[String: Any]] {
        guard let d = try? Data(contentsOf: revokeCacheFile),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let list = obj["revoked"] as? [[String: Any]] else { return [] }
        return list
    }

    /// 撤销成功后立刻把 id 写进本机缓存（不等 1 小时节流、不用重启）。
    /// 这样本机马上就能识别出这张卡已撤销。
    static func markRevokedLocally(_ id: String, note: String = "") {
        guard !id.isEmpty else { return }
        revokeLock.lock()
        defer { revokeLock.unlock() }
        var list = revokedList()
        if list.contains(where: { ($0["id"] as? String) == id }) { return }
        list.append(["id": id, "t": Int(Date().timeIntervalSince1970),
                     "note": String(note.prefix(60))])
        guard let out = try? JSONSerialization.data(withJSONObject: ["v": 1, "revoked": list]) else { return }
        try? out.write(to: revokeCacheFile)
    }


    /// 卡密是否已被撤销
    static func isRevoked(_ id: String) -> Bool {
        guard !id.isEmpty else { return false }
        return revokedList().contains { ($0["id"] as? String) == id }
    }

    /// 拉黑名单列表。优先 api（实时），raw 兜底（免认证、稳定）。
    /// 返回空数组表示没拉到（调用方应保留原缓存）。
    private static func fetchRevokedList(timeout: TimeInterval = 12) -> [[String: Any]] {
        // ① api：实时，无 CDN 延迟
        if let list = fetchRevokedFromAPI(timeout: timeout), !list.isEmpty { return list }
        // ② raw 兜底
        let sem = DispatchSemaphore(value: 0)
        var data: Data?
        let task = URLSession.shared.dataTask(with: REVOKE_URL) { d, _, _ in data = d; sem.signal() }
        task.resume()
        _ = sem.wait(timeout: .now() + timeout)
        guard let d = data,
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              obj["revoked"] != nil else { return [] }
        return obj["revoked"] as? [[String: Any]] ?? []
    }

    /// 走 api.github.com 读黑名单（实时）。公开仓库匿名可读。
    private static func fetchRevokedFromAPI(timeout: TimeInterval = 12) -> [[String: Any]]? {
        var req = URLRequest(url: REVOKE_API_URL, timeoutInterval: timeout)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let sem = DispatchSemaphore(value: 0)
        var data: Data?
        URLSession.shared.dataTask(with: req) { d, _, _ in data = d; sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + timeout)
        guard let d = data,
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let b64 = j["content"] as? String,
              let raw = Data(base64Encoded: b64.replacingOccurrences(of: "\n", with: "")),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              obj["revoked"] != nil else { return nil }
        return obj["revoked"] as? [[String: Any]] ?? []
    }


    /// 扫 GitHub Issues 里的 [revoke] 标记，解析出卡密 id。
    /// 匿名可读；拉不到就返回空（不影响主流程）。
    private static func fetchRevokedFromIssues(timeout: TimeInterval = 12) -> [[String: Any]] {
        var req = URLRequest(url: REVOKE_ISSUES_URL, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let sem = DispatchSemaphore(value: 0)
        var data: Data?
        URLSession.shared.dataTask(with: req) { d, _, _ in data = d; sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + timeout)
        guard let d = data,
              let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return [] }
        var out: [[String: Any]] = []
        for it in arr {
            let title = it["title"] as? String ?? ""
            guard title.lowercased().contains("[revoke]") else { continue }
            let body = it["body"] as? String ?? ""
            // 正文是 JSON：{"id":"...","note":"...","t":...}；也兼容老写法
            var id = ""
            var note = ""
            var t = Int(Date().timeIntervalSince1970)
            if let j = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] {
                id = j["id"] as? String ?? ""
                note = j["note"] as? String ?? ""
                if let tv = j["t"] as? Int { t = tv }
            }
            if id.isEmpty {
                if let m = body.range(of: "\"id\"\\s*:\\s*\"([0-9a-fA-F]{8,64})\"",
                                     options: .regularExpression) {
                    id = String(body[m]).replacingOccurrences(of: "\"id\"\\s*:\\s*\"", with: "")
                        .replacingOccurrences(of: "\"", with: "")
                }
            }
            guard !id.isEmpty else { continue }
            out.append(["id": id, "t": t, "note": note])
        }
        return out
    }

    /// 合并两处来源（文件 + issue），按 id 去重
    private static func mergeRevoked(_ fileList: [[String: Any]], _ issueList: [[String: Any]]) -> [[String: Any]] {
        var seen: Set<String> = []
        var out: [[String: Any]] = []
        for it in fileList + issueList {
            guard let id = it["id"] as? String, !id.isEmpty, !seen.contains(id) else { continue }
            seen.insert(id)
            out.append(it)
        }
        return out
    }


    /// 后台静默更新黑名单（1 小时节流，失败保留缓存）——不阻塞任何请求
    static func refreshRevokes() {
        revokeLock.lock()
        if Date().timeIntervalSince1970 - lastRevokeFetch < 3600 { revokeLock.unlock(); return }
        lastRevokeFetch = Date().timeIntervalSince1970
        revokeLock.unlock()
        DispatchQueue.global(qos: .utility).async {
            let list = fetchRevokedList()
            // 再扫 issue 里的 [revoke] 标记（撤销的降级通道，不依赖工作流）
            let issues = fetchRevokedFromIssues()
            let merged = mergeRevoked(list, issues)
            guard !merged.isEmpty else { return }
            guard let out = try? JSONSerialization.data(withJSONObject: ["v": 1, "revoked": merged]) else { return }
            try? out.write(to: revokeCacheFile)
        }
    }

    /// 同步拉一次黑名单（激活前调用，最多等 3 秒；拉不到就用缓存）
    static func refreshRevokesSync(timeout: TimeInterval = 3) {
        // 三个来源（api / raw / issues）并发拉取，共享同一个总预算：
        // 谁先回来用谁，超时就用本地缓存 —— 激活界面不能被卡住。
        let box = RevokeFetchBox()
        let sem = DispatchSemaphore(value: 0)
        let budget = timeout

        DispatchQueue.global(qos: .userInitiated).async {
            let list = fetchRevokedList(timeout: budget)
            if !list.isEmpty { box.put("file", list) }
            sem.signal()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let list = fetchRevokedFromIssues(timeout: budget)
            if !list.isEmpty { box.put("issues", list) }
            sem.signal()
        }
        // 等两个来源都结束，或到预算上限
        _ = sem.wait(timeout: .now() + budget)
        _ = sem.wait(timeout: .now() + budget)

        let merged = mergeRevoked(box.file, box.issues)
        guard !merged.isEmpty else { return }
        guard let out = try? JSONSerialization.data(withJSONObject: ["v": 1, "revoked": merged]) else { return }
        try? out.write(to: revokeCacheFile)
    }

    // MARK: - 激活

    /// 校验并激活卡密。
    /// 返回 (成功, 提示文案)
    static func activate(card raw: String) -> (Bool, String) {
        let (ok, why) = check(card: raw, publicKeyHex: PUBLIC_KEY_HEX,
                              deviceHash: deviceHash(of: deviceCode()))
        guard ok else { return (false, why) }

        // 激活前同步拉一次黑名单（3 秒超时），已撤销的卡直接拒绝
        refreshRevokesSync()

        // 重新解出 payload 拿签发信息
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let payload = b64urlDecode(parts[1]),
              let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return (false, "卡密内容无法解析")
        }
        let seq = (obj["n"] as? Int) ?? 0
        let issuedAt = (obj["t"] as? Double) ?? 0
        let exp = (obj["exp"] as? Double) ?? 0
        // dur > 0 = 从激活这一刻起算 N 天（用户晚激活不吃亏）；否则用 exp（0 = 永久）
        let dur = (obj["dur"] as? Double) ?? 0
        let now = Date().timeIntervalSince1970
        let expiresAt: Double = dur > 0 ? now + dur * 86400 : exp

        // payload 在上方已解出（非可选），直接算唯一 id
        let payloadID = cardID(ofPayload: payload)
        if isRevoked(payloadID) {
            return (false, "该卡密已被撤销，请联系卖家重新购买")
        }

        let rec = Record(activatedAt: now,
                         deviceHash: deviceHash(of: deviceCode()),
                         seq: seq, expiresAt: expiresAt, issuedAt: issuedAt,
                         payloadID: payloadID)
        guard let data = try? JSONEncoder().encode(rec) else { return (false, "保存失败") }
        guard kcWrite(K_LICENSE, data) else { return (false, "写入授权信息失败") }

        if dur > 0 {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd"
            let end = f.string(from: Date(timeIntervalSince1970: expiresAt))
            return (true, "激活成功（\(Int(dur)) 天有效，至 \(end)）")
        }
        return (true, exp > 0 ? "激活成功（限期卡）" : "激活成功（永久有效）")
    }

    /// 解绑（清除激活状态，回到试用）
    static func deactivate() {
        kcDelete(K_LICENSE)
    }

    private static func pubKeyData() -> Curve25519.Signing.PublicKey? {
        var d = Data()
        var hex = PUBLIC_KEY_HEX
        if hex.count % 2 == 1 { hex += "0" }
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let b = UInt8(hex[idx..<next], radix: 16) else { return nil }
            d.append(b)
            idx = next
        }
        guard d.count == 32 else { return nil }
        return try? Curve25519.Signing.PublicKey(rawRepresentation: d)
    }
}
