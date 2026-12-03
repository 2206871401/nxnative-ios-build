import Foundation
import CryptoKit

enum KeygenError: LocalizedError {
    case keyNotConfigured
    case badKey
    case emptyCode

    var errorDescription: String? {
        switch self {
        case .keyNotConfigured:
            return "本安装包未内置私钥：构建时没有提供 KEYGEN_PRIV_HEX。请重新用 workflow 打包。"
        case .badKey:
            return "内置私钥数据损坏（长度或编码不正确）。"
        case .emptyCode:
            return "请先输入买家的机器码。"
        }
    }
}

/// 与 tools/keygen.py 完全一致的离线 Ed25519 签发逻辑：
///   签名消息 = 机器码去掉所有空白字符并转大写（连字符保留）
///   签名结果 = 64 字节 Ed25519 签名，Base64 编码后即为授权码
struct KeygenSigner {
    let privateKey: Curve25519.Signing.PrivateKey

    init() throws {
        let maskHex = EmbeddedKey.xorMaskHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !maskHex.isEmpty else { throw KeygenError.keyNotConfigured }
        guard let mask = Data(hexString: maskHex) else { throw KeygenError.badKey }
        let saltDigest = SHA256.hash(data: Data(EmbeddedKey.salt.utf8))
        let saltBytes = Data(saltDigest)
        guard mask.count == saltBytes.count else { throw KeygenError.badKey }
        var raw = Data(capacity: mask.count)
        for i in 0..<mask.count {
            raw.append(mask[mask.startIndex + i] ^ saltBytes[saltBytes.startIndex + i])
        }
        do {
            self.privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        } catch {
            throw KeygenError.badKey
        }
    }

    var publicKeyHex: String { privateKey.publicKey.rawRepresentation.hexUpper }

    var publicKeyBase64: String { privateKey.publicKey.rawRepresentation.base64EncodedString() }

    /// 只去掉空白字符并转大写，保留连字符——与 APP 端 ShaderCacheHelper.normalize 一致。
    static func normalize(_ raw: String) -> String {
        String(raw.filter { !$0.isWhitespace }).uppercased()
    }

    func sign(_ deviceCode: String) throws -> String {
        let code = Self.normalize(deviceCode)
        guard !code.isEmpty else { throw KeygenError.emptyCode }
        let signature = try privateKey.signature(for: Data(code.utf8))
        return signature.base64EncodedString()
    }

    func verify(deviceCode: String, token: String) -> Bool {
        let code = Self.normalize(deviceCode)
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, let sig = Data(base64Encoded: trimmed) else { return false }
        return (try? privateKey.publicKey.isValidSignature(sig, for: Data(code.utf8))) ?? false
    }
}

extension Data {
    init?(hexString: String) {
        let s = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count % 2 == 0 else { return nil }
        var out = Data(capacity: s.count / 2)
        var idx = s.startIndex
        while idx < s.endIndex {
            let next = s.index(idx, offsetBy: 2)
            guard let byte = UInt8(s[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        self = out
    }

    var hexUpper: String { map { String(format: "%02X", $0) }.joined() }
}
