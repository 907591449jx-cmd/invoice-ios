import Foundation
import CryptoKit

/// 卡密互通自检：在云端 macOS 上用 CryptoKit 跑一遍，
/// 确认 App 端的验签 / 归一化 / 设备哈希与 Python 签发端完全一致。
///
/// 单独运行（macOS）：
///     swift InvoiceApp/LicenseSelfTest.swift --selftest
///
/// 注意：本文件会被 App target 一并编译，所以顶层不能有语句，
/// 入口放在 LicenseSelfTestMain.swift 里（仅 CI 用，不属于 App target 会被排除）。
enum LicenseSelfTest {

    // MARK: - 与 License.swift 保持一致的实现

    static func normalize(_ s: String) -> String {
        let up = s.uppercased()
        let scalars = up.unicodeScalars.filter { sc in
            (sc.value >= 48 && sc.value <= 57) || (sc.value >= 65 && sc.value <= 90)
        }
        return String(String.UnicodeScalarView(scalars))
    }

    static func deviceHash(_ code: String) -> String {
        let n = normalize(code)
        let digest = SHA256.hash(data: Data(n.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(32))
    }

    static func b64urlDecode(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let pad = (4 - t.count % 4) % 4
        t += String(repeating: "=", count: pad)
        return Data(base64Encoded: t)
    }

    /// 与 License.activate 相同的校验流程（去掉 Keychain 部分）
    static func verify(card: String, publicKeyHex: String, myDeviceHash: String) -> (Bool, String) {
        let parts = card.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[0] == "DJT1" else { return (false, "格式不正确") }
        guard let payload = b64urlDecode(parts[1]),
              let sig = b64urlDecode(parts[2]) else { return (false, "base64 解码失败") }
        guard sig.count == 64 else { return (false, "签名长度异常") }

        var d = Data()
        var hex = publicKeyHex
        if hex.count % 2 == 1 { hex += "0" }
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let b = UInt8(hex[idx..<next], radix: 16) else { return (false, "公钥 hex 非法") }
            d.append(b)
            idx = next
        }
        guard d.count == 32 else { return (false, "公钥长度异常") }
        guard let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: d) else {
            return (false, "公钥无效")
        }
        guard pub.isValidSignature(sig, for: payload) else { return (false, "签名无效") }

        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return (false, "payload 解析失败")
        }
        let v = (obj["v"] as? Int) ?? 0
        guard v == 1 else { return (false, "版本不兼容") }
        let dh = (obj["d"] as? String) ?? ""
        guard dh == myDeviceHash else { return (false, "设备码不匹配") }
        let exp = (obj["exp"] as? Double) ?? 0
        if exp > 0, exp < Date().timeIntervalSince1970 { return (false, "已过期") }
        return (true, "验签通过")
    }

    // MARK: - 测试数据（由 tools/make_card.py 生成）

    static let deviceCode = "A1B2-C3D4-E5F6-G7H8"
    static let expectedHash = "0b1c6288a331ab6de5fd326f9231fcf3"
    static let publicKey = "5e898db68c7d7ed7828a2f191fc72cb95e52af8d2a99a679239bdd6433198777"
    static let card = "DJT1.eyJkIjoiMGIxYzYyODhhMzMxYWI2ZGU1ZmQzMjZmOTIzMWZjZjMiLCJleHAiOjAsIm4iOjk5OTksInQiOjE3MDAwMDAwMDAsInYiOjF9.te1L1sS7KTarJWM5HWbtjxaHi91LKdZV9mCkMv5s8pcjXdgU7HlcqRMvxTDqtVBodll8czhcTPndHUb7jaDiCQ"

    // MARK: - 运行

    static func run() -> Int {
        var failed = 0
        func check(_ label: String, _ cond: Bool) {
            let mark = cond ? "PASS" : "FAIL"
            print("  " + label.padding(toLength: 38, withPad: " ", startingAt: 0) + mark)
            if !cond { failed += 1 }
        }

        print("=== CryptoKit 卡密互通自检 ===")
        print("")

        // 1) 设备码归一化
        check("归一化（带分隔符）",
              normalize("a1b2-c3d4-e5f6-g7h8") == "A1B2C3D4E5F6G7H8")
        check("归一化（带空格）",
              normalize(" A1B2 C3D4-E5F6 G7H8 ") == "A1B2C3D4E5F6G7H8")
        check("归一化（纯大写无符号）",
              normalize("A1B2C3D4E5F6G7H8") == "A1B2C3D4E5F6G7H8")

        // 2) 设备哈希与 Python 端一致
        let hash = deviceHash(deviceCode)
        check("设备哈希与签发端一致", hash == expectedHash)

        // 3) 正常卡密验签通过
        let good = verify(card: card, publicKeyHex: publicKey, myDeviceHash: hash)
        check("正常卡密验签", good.0)

        // 4) 篡改签名必须失败
        let tampered = String(card.dropLast(2)) + (card.hasSuffix("ab") ? "cd" : "ab")
        let bad = verify(card: tampered, publicKeyHex: publicKey, myDeviceHash: hash)
        check("篡改卡密被拒绝", !bad.0)

        // 5) 篡改 payload 必须失败
        let parts = card.split(separator: ".").map(String.init)
        let payloadBytes = b64urlDecode(parts[1])!
        var mutated = payloadBytes
        mutated[mutated.count - 3] = mutated[mutated.count - 3] == 0x30 ? 0x31 : 0x30
        let mutatedCard = "DJT1." + LicenseSelfTestB64.url(mutated) + "." + parts[2]
        let bad2 = verify(card: mutatedCard, publicKeyHex: publicKey, myDeviceHash: hash)
        check("篡改内容被拒绝", !bad2.0)

        // 6) 换设备必须失败
        let other = verify(card: card, publicKeyHex: publicKey,
                           myDeviceHash: deviceHash("FFFF-FFFF-FFFF-FFFF"))
        check("换设备被拒绝", !other.0)

        // 7) 换公钥必须失败
        let wrongKey = verify(card: card, publicKeyHex:
            "0000000000000000000000000000000000000000000000000000000000000001",
                              myDeviceHash: hash)
        check("错误公钥被拒绝", !wrongKey.0)

        // 8) base64url 往返
        let raw = Data([0xFB, 0xFF, 0xBE, 0x01, 0x02, 0x03])
        check("base64url 往返", b64urlDecode(LicenseSelfTestB64.url(raw)) == raw)

        print("")
        print(failed == 0 ? "全部通过" : "有 \(failed) 项失败")
        return failed == 0 ? 0 : 1
    }
}

/// 放在独立 enum 里，避免给 Data 扩展污染全局命名空间
enum LicenseSelfTestB64 {
    static func url(_ data: Data) -> String {
        var s = data.base64EncodedString()
        s = s.replacingOccurrences(of: "+", with: "-")
        s = s.replacingOccurrences(of: "/", with: "_")
        while s.hasSuffix("=") { s.removeLast() }
        return s
    }
}
