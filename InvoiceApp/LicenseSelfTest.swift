import Foundation
import CryptoKit

/// 卡密互通自检：在云端 macOS 上用 CryptoKit 跑一遍，
/// 确认 App 端的验签 / 归一化 / 设备哈希与 Python 签发端完全一致。
///
/// 直接调用 License 的公共算法（不另写一份），避免两处实现漂移。
/// 只用纯函数，不碰 Keychain，所以在 macOS 命令行下也能跑。
///
/// 编译运行（macOS）：
///     swiftc -o /tmp/selftest InvoiceApp/LicenseSelfTest.swift tools/selftest/main.swift
///     /tmp/selftest
enum LicenseSelfTest {

    // MARK: - 测试数据（由 tools/make_card.py 生成）

    static let deviceCode = "A1B2-C3D4-E5F6-G7H8"
    static let expectedHash = "0b1c6288a331ab6de5fd326f9231fcf3"
    static let publicKey = "5e898db68c7d7ed7828a2f191fc72cb95e52af8d2a99a679239bdd6433198777"
    static let card = "DJT1.eyJkIjoiMGIxYzYyODhhMzMxYWI2ZGU1ZmQzMjZmOTIzMWZjZjMiLCJleHAiOjAsIm4iOjk5OTksInQiOjE3MDAwMDAwMDAsInYiOjF9.te1L1sS7KTarJWM5HWbtjxaHi91LKdZV9mCkMv5s8pcjXdgU7HlcqRMvxTDqtVBodll8czhcTPndHUb7jaDiCQ"

    /// 30 天限期卡（dur=30）：用于锁住「限期卡要能算出到期时间」这个行为
    static let durCard = "DJT1.eyJkIjoiMGIxYzYyODhhMzMxYWI2ZGU1ZmQzMjZmOTIzMWZjZjMiLCJkdXIiOjMwLCJleHAiOjAsIm4iOjk5OTgsInQiOjE3MDAwMDAwMDAsInYiOjF9.0dvhIxh37E1G7aXkrUjwNBy-9BwrJ8DDaIxyOVxxmr46kc1mnCoR6I39iB8zzann5Ow5jt32401JVy6Dbu_hDg"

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

        // 1) 设备码归一化（与 make_card.py 的 norm_device 对齐）
        check("归一化（带分隔符）",
              License.normalize("a1b2-c3d4-e5f6-g7h8") == "A1B2C3D4E5F6G7H8")
        check("归一化（带空格）",
              License.normalize(" A1B2 C3D4-E5F6 G7H8 ") == "A1B2C3D4E5F6G7H8")
        check("归一化（纯大写无符号）",
              License.normalize("A1B2C3D4E5F6G7H8") == "A1B2C3D4E5F6G7H8")

        // 2) 设备哈希与 Python 端一致
        let hash = License.deviceHash(of: deviceCode)
        check("设备哈希与签发端一致", hash == expectedHash)

        // 3) 正常卡密验签通过
        let good = License.check(card: card, publicKeyHex: publicKey, deviceHash: hash)
        check("正常卡密验签", good.0)

        // 4) 篡改签名必须失败
        let tampered = String(card.dropLast(2)) + (card.hasSuffix("ab") ? "cd" : "ab")
        check("篡改卡密被拒绝",
              !License.check(card: tampered, publicKeyHex: publicKey, deviceHash: hash).0)

        // 5) 篡改 payload 必须失败
        let parts = card.split(separator: ".").map(String.init)
        guard var payloadBytes = License.b64urlDecode(parts[1]) else {
            print("  payload 解码失败")
            return 1
        }
        payloadBytes[payloadBytes.count - 3] = payloadBytes[payloadBytes.count - 3] == 0x30 ? 0x31 : 0x30
        let mutatedCard = "DJT1." + LicenseSelfTestB64.url(payloadBytes) + "." + parts[2]
        check("篡改内容被拒绝",
              !License.check(card: mutatedCard, publicKeyHex: publicKey, deviceHash: hash).0)

        // 6) 换设备必须失败
        check("换设备被拒绝",
              !License.check(card: card, publicKeyHex: publicKey,
                             deviceHash: License.deviceHash(of: "FFFF-FFFF-FFFF-FFFF")).0)

        // 7) 换公钥必须失败
        check("错误公钥被拒绝",
              !License.check(card: card, publicKeyHex:
                  "0000000000000000000000000000000000000000000000000000000000000001",
                             deviceHash: hash).0)

        // 8) 格式错误必须失败
        check("格式错误被拒绝",
              !License.check(card: "not-a-card", publicKeyHex: publicKey, deviceHash: hash).0)
        check("空卡密被拒绝",
              !License.check(card: "", publicKeyHex: publicKey, deviceHash: hash).0)

        // 9) base64url 往返
        let raw = Data([0xFB, 0xFF, 0xBE, 0x01, 0x02, 0x03])
        check("base64url 往返", License.b64urlDecode(LicenseSelfTestB64.url(raw)) == raw)

        // 10) 内置公钥与签发端一致
        check("内置公钥与签发端一致", License.PUBLIC_KEY_HEX == publicKey)

        // 11) 限期卡：验签通过，且 payload 里 dur=30（决定到期时间）
        let durGood = License.check(card: durCard, publicKeyHex: publicKey, deviceHash: hash)
        check("30 天卡验签", durGood.0)
        if let dp = License.b64urlDecode(durCard.split(separator: ".").map(String.init)[1]),
           let dobj = try? JSONSerialization.jsonObject(with: dp) as? [String: Any] {
            check("30 天卡 dur 字段 = 30", (dobj["dur"] as? Double) == 30)
            check("30 天卡 exp 字段 = 0", (dobj["exp"] as? Double) == 0)
        } else {
            check("30 天卡 payload 解析", false)
        }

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
