import Foundation

// 与 tools/keygen.py 的输出逐字比对：Ed25519 是确定性签名，
// 同一私钥 + 同一消息必然得到完全相同的 64 字节签名。
let cases: [(String, String)] = [
    ("B7C3-91DA-4E55-6F02",
     "Yb9rBt6ZfIzuteXPocC6Lw5orpMBWCPqgGgutU8bYOrYoSH8XVJED7t5xGzLwgqK8jEEBt71boPUG9RoOmJoBA=="),
    ("A1B2-C3D4-E5F6-7890",
     "5AKYOYvNJ6leTj5YDgUwDvnDWtDX9Mp7sL7iEADBkK2m4tuawJOcgt9rK6ffvTjexngnuyXTxJl/vwf6bfuhDg=="),
    // 空白会被去掉、转大写后再签，结果必须与带连字符的原样一致
    ("b7c3 91da 4e55 6f02",
     "Yb9rBt6ZfIzuteXPocC6Lw5orpMBWCPqgGgutU8bYOrYoSH8XVJED7t5xGzLwgqK8jEEBt71boPUG9RoOmJoBA=="),
]

let expectedPublicHex = "E4B7B1F53CAC41853BDAF12BE7CC8D39995AC3C756D8BD9E89E2C60E64B6BD4E"

var failures = 0

let signer: KeygenSigner
do {
    signer = try KeygenSigner()
} catch {
    print("FAIL init: \(error.localizedDescription)")
    exit(1)
}

print("public key hex: \(signer.publicKeyHex)")
if signer.publicKeyHex != expectedPublicHex {
    print("FAIL public key mismatch (expected \(expectedPublicHex))")
    failures += 1
} else {
    print("PASS public key")
}

for (code, want) in cases {
    do {
        let got = try signer.sign(code)
        if got == want {
            print("PASS sign \(code)")
        } else {
            print("FAIL sign \(code)")
            print("  got  \(got)")
            print("  want \(want)")
            failures += 1
        }
        if signer.verify(deviceCode: code, token: want) {
            print("PASS verify \(code)")
        } else {
            print("FAIL verify \(code)")
            failures += 1
        }
    } catch {
        print("FAIL sign \(code): \(error.localizedDescription)")
        failures += 1
    }
}

if signer.verify(deviceCode: "B7C3-91DA-4E55-6F03", token: cases[0].1) {
    print("FAIL tampered machine code accepted")
    failures += 1
} else {
    print("PASS tampered machine code rejected")
}

if failures == 0 {
    print("ALL PASS: embedded key matches tools/keygen.py")
    exit(0)
} else {
    print("FAILURES: \(failures)")
    exit(1)
}
