import CryptoKit
import Foundation
import Security

/// Pipeline cache profile helper (offline Ed25519 verification + device fingerprint persistence).
final class ShaderCacheHelper {
    static let shared = ShaderCacheHelper()

    // Disguised Keychain identifiers — no access group hardcoded so third-party re-signing always works.
    private static let cacheService = "org.nxnative.gfx.pipeline.store"
    private static let slotAccount = "mtl.device.slot.v1"
    private static let profileAccount = "mtl.pipeline.blob.v1"

    // 32-byte XOR-masked Ed25519 public key (rawPub[i] == k1[i] ^ k2[i]).
    // Replaced at build time by CI from SHADER_K1 / SHADER_K2, or paste directly from tools/keygen.py.
    // __SHADER_K1__
    private static let k1: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
    // __SHADER_K2__
    private static let k2: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]

    // 32-byte XOR-masked DMENCFS1 pack secret (packSecret[i] == p1[i] ^ p2[i]).
    // Bound cryptographically to rawPub via SHA256("dm.encfs.v1:" || packSecret || rawPub),
    // so swapping k1/k2 in the binary breaks decryption of all encrypted resource images.
    // __PACK_K1__
    private static let p1: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
    // __PACK_K2__
    private static let p2: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]

    private let cachedDeviceSlot: String

    private init() {
        if let existing = Self.readStore(account: Self.slotAccount), !existing.isEmpty {
            cachedDeviceSlot = Self.normalize(existing)
        } else {
            let fresh = Self.makeFormattedSlot()
            _ = Self.writeStore(fresh, account: Self.slotAccount)
            cachedDeviceSlot = fresh
        }
    }

    var deviceSlotTag: String { cachedDeviceSlot }

    var isReady: Bool {
        guard let blob = Self.readStore(account: Self.profileAccount) else { return false }
        return Self.checkBlob(blob, against: cachedDeviceSlot)
    }

    func bindProfile(_ rawInput: String) -> Bool {
        let cleaned = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, Self.checkBlob(cleaned, against: cachedDeviceSlot) else {
            return false
        }
        return Self.writeStore(cleaned, account: Self.profileAccount)
    }

    /// Inline-inlined multi-point verification guard.
    @inline(__always)
    func executeIfReady(_ action: () -> Void, onFail: (() -> Void)? = nil) {
        guard let blob = Self.readStore(account: Self.profileAccount) else {
            onFail?()
            return
        }
        if Self.checkBlob(blob, against: cachedDeviceSlot) {
            action()
        } else {
            onFail?()
        }
    }

    @inline(__always)
    private static func checkBlob(_ b64: String, against slot: String) -> Bool {
        guard k1.count == 32, k2.count == 32, p1.count == 32, p2.count == 32 else { return false }
        var raw = [UInt8](repeating: 0, count: 32)
        var nonZero: UInt8 = 0
        for i in 0..<32 {
            let b = k1[i] ^ k2[i]
            raw[i] = b
            nonZero |= b
        }
        guard nonZero != 0 else { return false }
        guard let sig = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
              sig.count == 64 else {
            for i in 0..<32 { raw[i] = 0 }
            return false
        }
        guard let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
            for i in 0..<32 { raw[i] = 0 }
            return false
        }
        let msg = Data(normalize(slot).utf8)
        let valid = pub.isValidSignature(sig, for: msg)
        if valid {
            var packSecret = [UInt8](repeating: 0, count: 32)
            var pNonZero: UInt8 = 0
            for i in 0..<32 {
                let pb = p1[i] ^ p2[i]
                packSecret[i] = pb
                pNonZero |= pb
            }
            if pNonZero != 0 {
                var hasher = SHA256()
                hasher.update(data: Data("dm.encfs.v1:".utf8))
                hasher.update(data: Data(packSecret))
                hasher.update(data: Data(raw))
                var eff = Array(hasher.finalize())
                eff.withUnsafeBufferPointer { bp in
                    if let base = bp.baseAddress {
                        dm_pack_unlock(base)
                    }
                }
                for i in 0..<eff.count { eff[i] = 0 }
            }
            for i in 0..<32 { packSecret[i] = 0 }
        }
        // Clear reconstructed public bytes from stack buffer
        for i in 0..<32 { raw[i] = 0 }
        return valid
    }

    private static func normalize(_ s: String) -> String {
        String(s.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }).uppercased()
    }

    private static func makeFormattedSlot() -> String {
        var bytes = [UInt8](repeating: 0, count: 8)
        let rc = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if rc != errSecSuccess {
            for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255) }
        }
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        let idx4 = hex.index(hex.startIndex, offsetBy: 4)
        let idx8 = hex.index(hex.startIndex, offsetBy: 8)
        let idx12 = hex.index(hex.startIndex, offsetBy: 12)
        return "\(hex[..<idx4])-\(hex[idx4..<idx8])-\(hex[idx8..<idx12])-\(hex[idx12...])"
    }

    private static func readStore(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: cacheService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data,
           let value = String(data: data, encoding: .utf8), !value.isEmpty {
            return value
        }
        // Fallback only if Keychain entitlement is stripped by an unusual signer
        return UserDefaults.standard.string(forKey: "gfx.cache.\(account)")
    }

    private static func writeStore(_ value: String, account: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: cacheService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecSuccess {
            UserDefaults.standard.removeObject(forKey: "gfx.cache.\(account)")
            return true
        }
        UserDefaults.standard.set(value, forKey: "gfx.cache.\(account)")
        return true
    }
}

/// C-callable probe for Guard #3 right before Metal/core engine initialization.
@_cdecl("dm_shader_cache_probe")
func dmShaderCacheProbe() -> Int32 {
    var allowed: Int32 = 0
    ShaderCacheHelper.shared.executeIfReady({ allowed = 1 }, onFail: { allowed = 0 })
    return allowed
}
