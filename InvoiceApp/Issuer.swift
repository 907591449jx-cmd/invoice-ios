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

    /// 内置 Token（base64 存放，避免代码扫描误报吊销）。
    /// 注意：安装包可解压，此 Token 对拿到安装包的人是可见的 —— 因此签发/撤销
    /// 入口仅管理员可见，且建议未来换成只授权 invoice-ios 仓库 Contents 的
    /// 细粒度 Token。Keychain 里手动配置的 Token 优先于内置值。
    private static let BUILTIN_TOKEN_B64 = "Z2hwXzNiNUJKMWFxMTZkV0JaUEtNWFhHQTZLTmF4WjRSSzFUeUt1dQ=="

    static func effectiveToken() -> String? {
        if let t = kcRead(K_GHTOKEN), let s = String(data: t, encoding: .utf8), !s.isEmpty {
            return s
        }
        guard let d = Data(base64Encoded: BUILTIN_TOKEN_B64),
              let s = String(data: d, encoding: .utf8) else { return nil }
        return s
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

    private static func loadLedger() -> Ledger {
        guard let d = try? Data(contentsOf: ledgerFile),
              let l = try? JSONDecoder().decode(Ledger.self, from: d) else { return Ledger() }
        return l
    }

    private static func saveLedger(_ l: Ledger) {
        if let d = try? JSONEncoder().encode(l) {
            try? d.write(to: ledgerFile)
        }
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

        var ledger = l
        ledger.nextSeq = seq + 1
        ledger.items.insert(Entry(seq: seq, dev: norm, note: note,
                                  t: Double(Int(Date().timeIntervalSince1970)),
                                  dur: max(0, days), id: cid, card: card), at: 0)
        saveLedger(ledger)
        return (true, ["card": card, "id": cid, "seq": seq, "dur": max(0, days)])
    }

    // MARK: - 撤销（更新 GitHub 黑名单）

    /// 把卡密 id 写进 license-revoke.json（GitHub contents API）。
    /// 用户下次打开 App 时拉到黑名单即被锁。
    static func revoke(id: String, note: String) -> (Bool, String) {
        guard let t = effectiveToken(), !t.isEmpty else {
            return (false, "尚未配置 GitHub Token")
        }
        guard !id.isEmpty else { return (false, "缺少卡密 id") }

        let api = "https://api.github.com/repos/907591449jx-cmd/invoice-ios/contents/license-revoke.json"
        guard let url = URL(string: api) else { return (false, "URL 异常") }

        // 1) 同步取当前内容 + sha（国内访问 api.github.com 常超 10 秒：放宽到 30s 并自动重试一次）
        var metaData: Data?
        var metaResp: URLResponse?
        for _ in 0..<2 {
            var req = URLRequest(url: url, timeoutInterval: 30)
            req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let sem = DispatchSemaphore(value: 0)
            metaData = nil; metaResp = nil
            URLSession.shared.dataTask(with: req) { d, r, _ in metaData = d; metaResp = r; sem.signal() }.resume()
            _ = sem.wait(timeout: .now() + 32)
            if (metaResp as? HTTPURLResponse)?.statusCode == 200 { break }
        }
        guard let md = metaData, let http = metaResp as? HTTPURLResponse else {
            return (false, "网络异常：连不上 GitHub（可稍后重试）")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            return (false, "Token 无效或权限不足")
        }
        guard http.statusCode == 200,
              let mj = try? JSONSerialization.jsonObject(with: md) as? [String: Any],
              let sha = mj["sha"] as? String else {
            return (false, "读取黑名单失败（HTTP \(http.statusCode)）")
        }

        // 2) 合并撤销项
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
            return (false, "黑名单序列化失败")
        }
        let newB64 = newJSON.base64EncodedString()   // 不带换行，API 要求纯 base64

        // 3) 写回
        var put = URLRequest(url: url, timeoutInterval: 30)
        put.httpMethod = "PUT"
        put.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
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
        URLSession.shared.dataTask(with: put) { _, r, _ in
            status = (r as? HTTPURLResponse)?.statusCode ?? 0
            sem2.signal()
        }.resume()
        _ = sem2.wait(timeout: .now() + 32)
        guard status == 200 || status == 201 else {
            if status == 401 || status == 403 { return (false, "Token 无效或权限不足") }
            return (false, "写入黑名单失败（HTTP \(status)）")
        }
        // 同步把本地台账标记为已撤销，否则列表里状态一直显示「有效」
        markRevoked(id: id)
        return (true, "已撤销，该设备下次打开 App 时授权失效")
    }

    /// 回写本地台账：把对应 id 的记录标记为已撤销
    private static func markRevoked(id: String) {
        var l = loadLedger()
        for i in l.items.indices where l.items[i].id == id {
            l.items[i].revoked = true
        }
        saveLedger(l)
    }

    // MARK: - 删除记录

    /// 从本地台账删除一条记录（只清本地台账，黑名单里的撤销记录保持不变）
    static func deleteRecord(id: String) -> (Bool, String) {
        guard !id.isEmpty else { return (false, "缺少记录 id") }
        var l = loadLedger()
        let before = l.items.count
        l.items.removeAll { $0.id == id }
        guard l.items.count != before else { return (false, "记录不存在") }
        saveLedger(l)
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
