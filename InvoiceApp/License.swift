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

    // MARK: - 激活记录

    private struct Record: Codable {
        var activatedAt: Double
        var deviceHash: String
        var seq: Int
        var expiresAt: Double   // 0 = 永久
        var issuedAt: Double = 0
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
                let remain = r.expiresAt - Date().timeIntervalSince1970
                if remain <= 0 {
                    st.activated = false
                    st.reason = "卡密已过期"
                }
            }
            // 激活后仍然记录设备码，换机后这个码失效（设备码在 Keychain，换机即换码）
            if r.deviceHash != deviceHash(of: deviceCode()) {
                st.activated = false
                st.reason = "卡密与当前设备不匹配"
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

    // MARK: - 激活

    /// 校验并激活卡密。
    /// 返回 (成功, 提示文案)
    static func activate(card raw: String) -> (Bool, String) {
        let (ok, why) = check(card: raw, publicKeyHex: PUBLIC_KEY_HEX,
                              deviceHash: deviceHash(of: deviceCode()))
        guard ok else { return (false, why) }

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

        let rec = Record(activatedAt: Date().timeIntervalSince1970,
                         deviceHash: deviceHash(of: deviceCode()),
                         seq: seq, expiresAt: exp, issuedAt: issuedAt)
        guard let data = try? JSONEncoder().encode(rec) else { return (false, "保存失败") }
        guard kcWrite(K_LICENSE, data) else { return (false, "写入授权信息失败") }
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
