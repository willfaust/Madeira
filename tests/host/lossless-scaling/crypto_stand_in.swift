// SPDX-License-Identifier: GPL-3.0-or-later
// Linux has no CryptoKit. This is NOT cryptography: the calls LosslessScaling.swift makes, with a plain mixing function behind them, so
// the rules around them (whose key, which account, what is noticed) can be checked. On a Mac the test uses the real CryptoKit.
import Foundation

private func mix(_ parts: [Data]) -> [UInt8] {
    var out: [UInt8] = []
    for lane in 0..<4 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325 &+ UInt64(lane) &* 0x9e37_79b9_7f4a_7c15
        for p in parts {
            for b in p { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3; h ^= h >> 29 }
            h = (h ^ UInt64(p.count) ^ 0xff) &* 0xbf58_476d_1ce4_e5b9; h ^= h >> 32
        }
        withUnsafeBytes(of: h.littleEndian) { out += $0 }
    }
    return out
}
struct SymmetricKeySize { static let bits256 = SymmetricKeySize() }
struct SymmetricKey {
    let bytes: Data
    init(size: SymmetricKeySize) { bytes = Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }
    init(data: Data) { bytes = data }
}
enum SHA256 { static func hash(data: Data) -> [UInt8] { mix([data]) } }
enum HMAC<H> { static func authenticationCode(for data: Data, using key: SymmetricKey) -> [UInt8] { mix([key.bytes, data]) } }
enum HKDF<H> {
    static func deriveKey(inputKeyMaterial: SymmetricKey, salt: Data, info: Data, outputByteCount: Int) -> SymmetricKey {
        SymmetricKey(data: Data(mix([inputKeyMaterial.bytes, salt, info])))
    }
}
enum AES {
    enum GCM {
        struct Wrong: Error {}
        struct SealedBox { let combined: Data?; init(combined: Data) throws { guard combined.count >= 48 else { throw Wrong() }; self.combined = combined } }
        private static func stream(_ d: Data, _ key: SymmetricKey, _ nonce: Data) -> Data {
            let pad = mix([key.bytes, nonce])
            return Data(d.enumerated().map { $1 ^ pad[$0 % 32] ^ UInt8(truncatingIfNeeded: $0 / 32) })
        }
        static func seal(_ d: Data, using key: SymmetricKey, authenticating a: Data) throws -> SealedBox {
            let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) }), body = stream(d, key, nonce)
            return try SealedBox(combined: nonce + body + Data(mix([key.bytes, nonce, body, a])))
        }
        static func open(_ box: SealedBox, using key: SymmetricKey, authenticating a: Data) throws -> Data {
            let all = Data(box.combined!), nonce = Data(all.prefix(16)), body = Data(all.dropFirst(16).dropLast(32))
            guard Data(all.suffix(32)) == Data(mix([key.bytes, nonce, body, a])) else { throw Wrong() }
            return stream(body, key, nonce)
        }
    }
}
