import Foundation

// 自检目标：内置私钥必须与 tools/keygen.py 的私钥是同一把，且签出的码能被外壳验证通过。
//
// ⚠️ 重要（2026-12-03 实测结论）：CryptoKit 的 Ed25519 `signature(for:)` 在本机 SDK 上
// 使用的是**随机 nonce**（同一私钥 + 同一消息两次签名得到不同的 64 字节串），因此
// **不能**用「与 keygen.py 的 token 逐字相等」来断言 —— 这属于正常的 Ed25519 可变性，
// 两枚签名都合法。判定必须走验证：把 keygen.py 已知 token 交给 isValidSignature 校验。
// 另外：py 端 `cryptography` 已验证 Swift 产出的前述 token 同样 PASS。

let knownGood: [(String, String)] = [
    ("B7C3-91DA-4E55-6F02",
     "Yb9rBt6ZfIzuteXPocC6Lw5orpMBWCPqgGgutU8bYOrYoSH8XVJED7t5xGzLwgqK8jEEBt71boPUG9RoOmJoBA=="),
    ("A1B2-C3D4-E5F6-7890",
     "5AKYOYvNJ6leTj5YDgUwDvnDWtDX9Mp7sL7iEADBkK2m4tuawJOcgt9rK6ffvTjexngnuyXTxJl/vwf6bfuhDg=="),
]

let expectedPublicHex = "E4B7B1F53CAC41853BDAF12BE7CC8D39995AC3C756D8BD9E89E2C60E64B6BD4E"

var failures = 0

func check(_ ok: Bool, _ what: String) {
    if ok {
        print("PASS \(what)")
    } else {
        print("FAIL \(what)")
        failures += 1
    }
}

let signer: KeygenSigner
do {
    signer = try KeygenSigner()
} catch {
    print("FAIL init: \(error.localizedDescription)")
    exit(1)
}

print("public key hex: \(signer.publicKeyHex)")
check(signer.publicKeyHex == expectedPublicHex, "public key == keygen.py key")

// 1) keygen.py 签出的历史 token 必须被本 APP 接受
for (code, token) in knownGood {
    check(signer.verify(deviceCode: code, token: token), "verify keygen.py token \(code)")
}

// 2) 归一化：空白去掉 + 转大写，连字符保留
check(KeygenSigner.normalize("  b7c3-91da-4e55-6f02 ") == "B7C3-91DA-4E55-6F02", "normalize keeps hyphens")
check(KeygenSigner.normalize("B7C3 91DA\t4E55 6F02") == "B7C391DA4E556F02", "normalize strips whitespace")

// 3) 本 APP 自己签出的码：长度 64、可自验、且与 keygen.py token 不同也应合法（随机 nonce）
for (code, known) in knownGood {
    do {
        let mine = try signer.sign(code)
        let raw = Data(base64Encoded: mine)
        check(raw?.count == 64, "signature is 64 bytes \(code)")
        check(signer.verify(deviceCode: code, token: mine), "self-verify \(code)")
        if mine == known {
            print("NOTE \(code): CryptoKit nonce happened to match keygen.py (deterministic path)")
        } else {
            print("NOTE \(code): different signature bytes than keygen.py, still valid Ed25519")
        }
    } catch {
        print("FAIL sign \(code): \(error.localizedDescription)")
        failures += 1
    }
}

// 4) 篡改机器码必须被拒
check(!signer.verify(deviceCode: "B7C3-91DA-4E55-6F03", token: knownGood[0].1),
      "tampered machine code rejected")

// 5) 空机器码必须报错
do {
    _ = try signer.sign("   ")
    print("FAIL empty code accepted")
    failures += 1
} catch {
    print("PASS empty code rejected")
}

if failures == 0 {
    print("ALL PASS: embedded key matches tools/keygen.py (verified via signature check)")
    exit(0)
} else {
    print("FAILURES: \(failures)")
    exit(1)
}
