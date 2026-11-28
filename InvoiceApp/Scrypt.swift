import Foundation
import CommonCrypto

enum Scrypt {
    static func hash(password: String, salt: String) -> String {
        let P = Array(password.utf8)
        let S = Array(salt.utf8)
        let N = 16384, r = 8, p = 1, dkLen = 32
        let blockLen = 128 * r

        var b = pbkdf2(P, S, 1, p * blockLen)
        for i in 0..<p {
            let off = i * blockLen
            var block = Array(b[off..<(off + blockLen)])
            var V = [UInt8](repeating: 0, count: N * blockLen)
            for k in 0..<N {
                let vo = k * blockLen
                for q in 0..<blockLen { V[vo + q] = block[q] }
                block = blockMix(block, r: r)
            }
            for k in 0..<N {
                let j = Int(readUInt32LE(block, 64 * (2 * r - 1))) % N
                let vo = j * blockLen
                for q in 0..<blockLen { block[q] ^= V[vo + q] }
                block = blockMix(block, r: r)
            }
            for q in 0..<blockLen { b[off + q] = block[q] }
        }
        return pbkdf2(P, b, 1, dkLen).map { String(format: "%02x", $0) }.joined()
    }

    private static func pbkdf2(_ pw: [UInt8], _ salt: [UInt8], _ iter: Int, _ dkLen: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: dkLen)
        pw.withUnsafeBufferPointer { pwBuf in
            salt.withUnsafeBufferPointer { saltBuf in
                out.withUnsafeMutableBufferPointer { outBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        UnsafeRawPointer(pwBuf.baseAddress!).assumingMemoryBound(to: CChar.self),
                        pw.count,
                        saltBuf.baseAddress!,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iter),
                        outBuf.baseAddress!,
                        dkLen
                    )
                }
            }
        }
        return out
    }

    private static func blockMix(_ input: [UInt8], r: Int) -> [UInt8] {
        var Y = [UInt8](repeating: 0, count: 128 * r)
        let last = 64 * (2 * r - 1)
        var X = Array(input[last..<(last + 64)])
        for i in 0..<(2 * r) {
            let b = 64 * i
            for j in 0..<64 { X[j] ^= input[b + j] }
            X = salsa208(X)
            for j in 0..<64 { Y[b + j] = X[j] }
        }
        var out = [UInt8](repeating: 0, count: 128 * r)
        for i in 0..<r {
            for j in 0..<64 {
                out[64 * i + j] = Y[128 * i + j]
                out[64 * (r + i) + j] = Y[128 * i + 64 + j]
            }
        }
        return out
    }

    private static func salsa208(_ input: [UInt8]) -> [UInt8] {
        var x = [UInt32](repeating: 0, count: 16)
        var z = [UInt32](repeating: 0, count: 16)
        for i in 0..<16 {
            let o = i * 4
            let v = UInt32(input[o]) | (UInt32(input[o + 1]) << 8) |
                    (UInt32(input[o + 2]) << 16) | (UInt32(input[o + 3]) << 24)
            x[i] = v
            z[i] = v
        }
        func rotl(_ v: UInt32, _ c: UInt32) -> UInt32 { (v << c) | (v >> (32 - c)) }
        func qr(_ a: Int, _ b: Int, _ c: Int, _ d: Int) {
            z[b] ^= rotl(z[a] &+ z[d], 7)
            z[c] ^= rotl(z[b] &+ z[a], 9)
            z[d] ^= rotl(z[c] &+ z[b], 13)
            z[a] ^= rotl(z[d] &+ z[c], 18)
        }
        for _ in 0..<4 {
            qr(0, 4, 8, 12); qr(5, 9, 13, 1); qr(10, 14, 2, 6); qr(15, 3, 7, 11)
            qr(0, 1, 2, 3); qr(5, 6, 7, 4); qr(10, 11, 8, 9); qr(15, 12, 13, 14)
        }
        var out = [UInt8](repeating: 0, count: 64)
        for i in 0..<16 {
            let v = x[i] &+ z[i]
            let o = i * 4
            out[o] = UInt8(v & 0xff)
            out[o + 1] = UInt8((v >> 8) & 0xff)
            out[o + 2] = UInt8((v >> 16) & 0xff)
            out[o + 3] = UInt8((v >> 24) & 0xff)
        }
        return out
    }

    private static func readUInt32LE(_ a: [UInt8], _ o: Int) -> UInt32 {
        UInt32(a[o]) | (UInt32(a[o + 1]) << 8) | (UInt32(a[o + 2]) << 16) | (UInt32(a[o + 3]) << 24)
    }
}
