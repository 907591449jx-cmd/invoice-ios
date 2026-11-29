import Foundation
import CryptoKit

/// 卡密签发（仅管理员）：私钥存 Keychain，签发/台账/撤销都在本机完成。
///
/// 与 tools/card.html、make_card.py 签出的卡完全互通：
/// payload = {"v":1,"d":<设备哈希>,"n":<序号>,"t":<时间>,"exp":0,"dur":<天数>}
/// 签名 = Ed25519(payload 原始字节) raw 64 字节。
final class Issuer {

    private static let fm = FileManager.default
    private static let SERVICE = "com.jiangfeng.invoice.issuer"
    private static let K_PRIVATE = "private_key"
    private static let K_GHTOKEN = "github_token"

    private static var ledgerFile: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("invoice").appendingPathComponent("issuer_ledger.json")
    }

    // MARK: - 私钥

    /// 导入私钥（64 位 hex）。校验可用后存 Keychain。
    static func importKey(_ raw: String) -> (Bool, String) {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        hex = hex.filter { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
        guard hex.count == 64, let sk = hexToData(hex) else {
            return (false, "私钥应为 64 个 hex 字符")
        }
        do {
            let key = try Curve25519.Signing.PrivateKey(rawRepresentation: sk)
            let pub = key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
            kcWrite(K_PRIVATE, sk)
            return (true, pub)
        } catch {
            return (false, "私钥无效：\(error.localizedDescription)")
        }
    }

    static func hasKey() -> Bool { kcRead(K_PRIVATE) != nil }

    static func publicKeyHex() -> String? {
        guard let sk = kcRead(K_PRIVATE),
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: sk) else { return nil }
        return key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
    }

    static func forgetKey() { kcDelete(K_PRIVATE) }

    // MARK: - GitHub Token（撤销黑名单用）

    /// GitHub Token：只从 Keychain 读（管理员在本机手动配置一次）。
    ///
    /// 以前这里还内置过一个 Token，但仓库公开后它必然被 GitHub 自动吊销
    /// （这也是「撤销一直失败」的原因），而且只要 Token 硬编码在安装包里，
    /// 拿到包的人就能拿去滥用，必然再次被吊销 —— 死循环。
    /// 现在撤销走 GitHub Issue + 仓库 Actions 代理（见 revoke-proxy.yml），
    /// App 里不再内置任何 Token。
    static func effectiveToken() -> String? {
        guard let t = kcRead(K_GHTOKEN),
              let s = String(data: t, encoding: .utf8) else { return nil }
        let v = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    static func setGitHubToken(_ t: String) {
        let v = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { kcDelete(K_GHTOKEN) } else { kcWrite(K_GHTOKEN, Data(v.utf8)) }
    }
    static func hasGitHubToken() -> Bool { effectiveToken() != nil }

    // MARK: - 台账

    private struct Entry: Codable {
        var seq: Int
        var dev: String
        var note: String = ""
        var t: Double
        var dur: Int
        var id: String
        var card: String
        var revoked: Bool = false
    }

    private struct Ledger: Codable {
        var nextSeq: Int = 1
        var items: [Entry] = []
    }

    /// 台账读写锁：把「读-改-写」整个过程串行化，
    /// 避免并发撤销时互相覆盖（一个线程基于旧数据写回，把另一个的结果冲掉）
    private static let ledgerLock = NSLock()

    private static func loadLedger() -> Ledger {
        guard let d = try? Data(contentsOf: ledgerFile) else { return Ledger() }
        if let l = try? JSONDecoder().decode(Ledger.self, from: d) { return l }
        // 解析失败：多半是并发写入时读到半截文件。
        // 先备份坏文件再返回空，绝不静默覆盖掉原数据。
        let bak = ledgerFile.deletingPathExtension().appendingPathExtension("corrupt.json")
        try? FileManager.default.removeItem(at: bak)
        try? FileManager.default.moveItem(at: ledgerFile, to: bak)
        return Ledger()
    }

    /// 原子写：先写同目录临时文件，再原子替换。
    /// 避免出现「文件被截断、内容半截」的中间态被其它线程读到。
    private static func saveLedger(_ l: Ledger) {
        guard let d = try? JSONEncoder().encode(l) else { return }
        let dir = ledgerFile.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let tmp = dir.appendingPathComponent("issuer_ledger.tmp")
        do {
            try d.write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: ledgerFile.path) {
                _ = try FileManager.default.replaceItemAt(ledgerFile, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: ledgerFile)
            }
        } catch {
            // 兜底：直接写（个别沙盒环境下 replaceItemAt 可能失败）
            try? d.write(to: ledgerFile, options: .atomic)
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    /// 带锁的「读-改-写」：签发/撤销/删除都走这里，保证并发安全
    private static func mutateLedger(_ body: (inout Ledger) -> Void) {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        var l = loadLedger()
        body(&l)
        saveLedger(l)
    }

    static func ledgerDict() -> [String: Any] {
        let l = loadLedger()
        return [
            "configured": hasKey(),
            "has_ghtoken": hasGitHubToken(),
            "public_key": publicKeyHex() ?? "",
            "next_seq": l.nextSeq,
            "items": l.items.map { e -> [String: Any] in
                ["seq": e.seq, "dev": e.dev, "note": e.note, "t": e.t,
                 "dur": e.dur, "id": e.id, "card": e.card, "revoked": e.revoked]
            }
        ]
    }

    // MARK: - 签发

    /// 签发一张卡。days > 0 = 自激活日起 N 天；0 = 永久。
    static func issue(dev: String, days: Int, note: String) -> (Bool, Any) {
        guard let sk = kcRead(K_PRIVATE),
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: sk) else {
            return (false, "尚未导入私钥")
        }
        let norm = License.normalize(dev)
        guard norm.count >= 6 else { return (false, "设备码无效") }

        let l = loadLedger()
        let seq = l.nextSeq
        let payload = "{\"v\":1,\"d\":\"\(License.deviceHash(of: norm))\",\"n\":\(seq)," +
            "\"t\":\(Int(Date().timeIntervalSince1970)),\"exp\":0,\"dur\":\(max(0, days))}"
        let raw = Data(payload.utf8)
        guard let sig = try? key.signature(for: raw) else { return (false, "签名失败") }

        let card = "DJT1." + b64url(raw) + "." + b64url(sig)
        let cid = License.cardID(ofPayload: raw)

        // 写回台账用带锁的读-改-写，避免并发签发时序号重复、记录互相覆盖
        mutateLedger { l in
            l.nextSeq = seq + 1
            l.items.insert(Entry(seq: seq, dev: norm, note: note,
                                 t: Double(Int(Date().timeIntervalSince1970)),
                                 dur: max(0, days), id: cid, card: card), at: 0)
        }
        return (true, ["card": card, "id": cid, "seq": seq, "dur": max(0, days)])
    }

    // MARK: - 撤销（更新 GitHub 黑名单）

    /// 把卡密 id 写进 license-revoke.json（GitHub contents API）。
    /// 撤销卡密：创建一个带 [revoke] 标记的 GitHub Issue。
    ///
    /// 由仓库的 revoke-proxy.yml 工作流接手：它用仓库自带权限把 id 写进
    /// license-revoke.json，然后关闭 Issue。App 不再直接写仓库内容，
    /// 因此不需要 contents:write 权限的 Token。
    ///
    /// 撤销卡密。
    ///
    /// 双通道：
    ///   ① 优先直接写 license-revoke.json（Token 有 contents:write）—— 即时生效
    ///   ② 写权限不足时降级：建一个带 [revoke] 标记的 GitHub Issue
    ///      （只需建 Issue 的权限）。License 拉黑名单时会一并扫这些 issue，
    ///      所以这条通道不依赖任何 Actions 工作流。
    ///
    /// 需要的 Token 权限：classic PAT 勾 repo（含写权限）最省事；
    /// 只有建 Issue 权限也行，走 ② 通道。
    static func revoke(id: String, note: String) -> (Bool, String) {
        guard let t = effectiveToken() else {
            return (false, "尚未配置 GitHub Token（撤销需要它来提交撤销请求）")
        }
        guard !id.isEmpty else { return (false, "缺少卡密 id") }

        let r = revokeWriteFile(id: id, note: note, token: t)
        switch r {
        case .success:
            markRevoked(id: id)
            // 本机黑名单缓存立刻更新：不必等 1 小时节流、不必重启
            License.markRevokedLocally(id, note: note)
            return (true, "已撤销，该设备下次打开 App 时授权失效")
        case .noPermission:
            // 写不了仓库内容 → 改建 Issue（License 端会扫 issue 生效）
            let r2 = revokeViaIssue(id: id, note: note, token: t)
            if r2.0 { License.markRevokedLocally(id, note: note) }
            return r2
        case .failed(let msg):
            // 直写连续冲突（GitHub 写后读延迟一直撞上）→ 降级走 Issue 通道：
            // Actions 用服务端 token 代写，不受本地缓存延迟影响。
            // 这样撤销不会因为写冲突而彻底失败。
            if msg.hasPrefix("写入冲突") || msg.hasPrefix("写入黑名单失败（连续") {
                let r2 = revokeViaIssue(id: id, note: note, token: t)
                if r2.0 {
                    License.markRevokedLocally(id, note: note)
                    return (true, "撤销请求已提交（仓库会自动写入黑名单，稍等片刻生效）")
                }
                return (false, "撤销未成功：\(msg)；改用备用通道也失败了：\(r2.1)")
            }
            return (false, msg)
        }
    }

    private enum RevokeResult {
        case success
        case noPermission
        case failed(String)
    }

    /// 通道 ①：直接写 license-revoke.json（即时生效）
    ///
    /// 整段「读 sha → 合并 → PUT」是一个乐观锁流程：
    /// GitHub 写后读有一致性延迟，连续快速撤销时第二次 GET 可能拿到旧 sha，
    /// PUT 就会 409 Conflict。所以这里把整个流程放进重试循环：
    /// 409/429/5xx 时重新拉一遍最新内容和 sha、重新合并、再写。
    /// 每轮都重新读文件，因此不会覆盖掉并发写入的撤销项。
    private static func revokeWriteFile(id: String, note: String, token: String) -> RevokeResult {
        let api = "https://api.github.com/repos/907591449jx-cmd/invoice-ios/contents/license-revoke.json"
        guard let url = URL(string: api) else { return .failed("URL 异常") }

        var lastStatus = 0
        for attempt in 0..<4 {
            let r = revokeWriteFileOnce(id: id, note: note, token: token, url: url)
            switch r {
            case .success:
                return .success
            case .noPermission:
                return .noPermission
            case .failed(let msg):
                // 只有这几类值得重试：写冲突、限流、源站错误、网络抖动
                if msg.hasPrefix("写入冲突") || msg.hasPrefix("GitHub 限流")
                    || msg.hasPrefix("源站错误") || msg.hasPrefix("网络异常") {
                    lastStatus = 0
                    // 退避：0.4s / 0.9s / 1.6s，给 GitHub 一致性同步的时间
                    let backoff = 0.4 + 0.5 * Double(attempt) + 0.3 * Double(attempt * attempt)
                    Thread.sleep(forTimeInterval: backoff)
                    continue
                }
                return .failed(msg)
            }
        }
        return .failed("写入黑名单失败（连续 \(max(1, lastStatus)) 次冲突，请稍后重试）")
    }

    /// 单次「读-改-写」。冲突等可重试情况以固定文案返回，便于外层判断。
    private static func revokeWriteFileOnce(id: String, note: String, token: String,
                                             url: URL) -> RevokeResult {
        // 1) 取当前内容 + sha
        var metaData: Data?
        var metaResp: URLResponse?
        for _ in 0..<2 {
            var req = URLRequest(url: url, timeoutInterval: 30)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let sem = DispatchSemaphore(value: 0)
            metaData = nil; metaResp = nil
            URLSession.shared.dataTask(with: req) { d, r, _ in metaData = d; metaResp = r; sem.signal() }.resume()
            _ = sem.wait(timeout: .now() + 32)
            if (metaResp as? HTTPURLResponse)?.statusCode == 200 { break }
        }
        guard let md = metaData, let http = metaResp as? HTTPURLResponse else {
            return .failed("网络异常：连不上 GitHub（可稍后重试）")
        }
        if http.statusCode == 401 { return .failed("Token 无效，请重新配置") }
        if http.statusCode == 403 { return .noPermission }
        guard http.statusCode == 200,
              let mj = try? JSONSerialization.jsonObject(with: md) as? [String: Any],
              let sha = mj["sha"] as? String else {
            return .failed("读取黑名单失败（HTTP \(http.statusCode)）")
        }

        // 2) 合并撤销项（幂等：已在黑名单就不重复加）
        var cur: [String: Any] = ["v": 1, "revoked": [[String: Any]]()]
        if let b64 = mj["content"] as? String,
           let raw = Data(base64Encoded: b64.replacingOccurrences(of: "\n", with: "")),
           let j = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] {
            cur = j
        }
        var list = cur["revoked"] as? [[String: Any]] ?? []
        if !list.contains(where: { ($0["id"] as? String) == id }) {
            list.append(["id": id, "t": Int(Date().timeIntervalSince1970), "note": String(note.prefix(60))])
        }
        cur["revoked"] = list
        guard let newJSON = try? JSONSerialization.data(withJSONObject: cur, options: [.prettyPrinted]) else {
            return .failed("黑名单序列化失败")
        }
        let newB64 = newJSON.base64EncodedString()

        // 3) 写回
        var put = URLRequest(url: url, timeoutInterval: 30)
        put.httpMethod = "PUT"
        put.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        put.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        put.setValue("application/json", forHTTPHeaderField: "Content-Type")
        put.httpBody = try? JSONSerialization.data(withJSONObject: [
            "message": "revoke card \(id)",
            "content": newB64,
            "sha": sha,
            "branch": "main"
        ])
        let sem2 = DispatchSemaphore(value: 0)
        var status = 0
        var respData: Data?
        URLSession.shared.dataTask(with: put) { d, r, _ in
            respData = d
            status = (r as? HTTPURLResponse)?.statusCode ?? 0
            sem2.signal()
        }.resume()
        _ = sem2.wait(timeout: .now() + 32)
        switch status {
        case 200, 201:
            return .success
        case 401:
            return .failed("Token 无效，请重新配置")
        case 403:
            let msg = (try? JSONSerialization.jsonObject(with: respData ?? Data()) as? [String: Any])?["message"] as? String ?? ""
            if msg.contains("rate limit") { return .failed("GitHub 限流，请稍后重试") }
            return .noPermission
        case 409:
            // 写冲突：文件已被别人（或上一轮自己）改动 —— 重新读最新 sha 再来
            return .failed("写入冲突（文件已变更，正在重试）")
        case 429:
            return .failed("GitHub 限流，请稍后重试")
        case 500...599:
            return .failed("源站错误（HTTP \(status)）")
        default:
            return .failed("写入黑名单失败（HTTP \(status)）")
        }
    }

    /// 通道 ②：建一个带 [revoke] 标记的 Issue
    /// License 拉黑名单时会扫这些 issue，所以不依赖任何工作流。
    private static func revokeViaIssue(id: String, note: String, token: String) -> (Bool, String) {
        let api = "https://api.github.com/repos/907591449jx-cmd/invoice-ios/issues"
        guard let url = URL(string: api) else { return (false, "URL 异常") }

        let payload: [String: Any] = [
            "id": id,
            "note": String(note.prefix(60)),
            "t": Int(Date().timeIntervalSince1970)
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload),
              let bodyText = String(data: bodyData, encoding: .utf8) else {
            return (false, "撤销请求序列化失败")
        }

        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "title": "[revoke] \(id)",
            "body": bodyText
        ])

        let sem = DispatchSemaphore(value: 0)
        var status = 0
        var respData: Data?
        var respErr: Error?
        URLSession.shared.dataTask(with: req) { d, r, err in
            respData = d
            status = (r as? HTTPURLResponse)?.statusCode ?? 0
            respErr = err
            sem.signal()
        }.resume()
        if sem.wait(timeout: .now() + 32) == .timedOut {
            return (false, "网络超时：连不上 GitHub（可稍后重试）")
        }

        switch status {
        case 201:
            markRevoked(id: id)
            return (true, "撤销请求已提交（该设备下次打开 App 时授权即失效）")
        case 401:
            return (false, "Token 无效，请重新配置")
        case 403:
            let msg = (try? JSONSerialization.jsonObject(with: respData ?? Data()) as? [String: Any])?["message"] as? String ?? ""
            if msg.contains("rate limit") || msg.contains("abuse") {
                return (false, "GitHub 限流，请稍后重试")
            }
            return (false, "Token 权限不足：撤销需要能写仓库内容（repo）或建 Issue（public_repo）的权限")
        case 404:
            return (false, "仓库或接口不可达（请检查仓库是否已改名或转私有）")
        case 422:
            return (false, "GitHub 拒绝了该请求（Issue 标题重复或内容不合法）")
        case 0:
            let e = (respErr as NSError?)?.localizedDescription ?? "连接被中断"
            return (false, "网络不可达：\(e)")
        default:
            return (false, "提交撤销请求失败（HTTP \(status)）")
        }
    }

    /// 回写本地台账：把对应 id 的记录标记为已撤销
    /// 回写本地台账：把对应 id 的记录标记为已撤销（加锁，防并发覆盖）
    private static func markRevoked(id: String) {
        mutateLedger { l in
            for i in l.items.indices where l.items[i].id == id {
                l.items[i].revoked = true
            }
        }
    }

    // MARK: - 删除记录

    /// 从本地台账删除一条记录（只清本地台账，黑名单里的撤销记录保持不变）
    static func deleteRecord(id: String) -> (Bool, String) {
        guard !id.isEmpty else { return (false, "缺少记录 id") }
        var removed = false
        mutateLedger { l in
            let before = l.items.count
            l.items.removeAll { $0.id == id }
            removed = l.items.count != before
        }
        guard removed else { return (false, "记录不存在") }
        return (true, "记录已删除")
    }

    // MARK: - 工具

    static func b64url(_ data: Data) -> String {
        let s = data.base64EncodedString()
        return String(s.map { c -> Character in
            switch c { case "+": return "-"; case "/": return "_"; default: return c }
        }).trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    private static func hexToData(_ hex: String) -> Data? {
        var d = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let b = UInt8(hex[idx..<next], radix: 16) else { return nil }
            d.append(b)
            idx = next
        }
        return d
    }

    // MARK: - Keychain（与 License 相同的实现）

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
}
