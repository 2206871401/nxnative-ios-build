import Foundation

// 仓库内占位：CI 构建前会用 Secret KEYGEN_PRIV_HEX 覆写此文件（tools/inject_key.py）。
// 明文私钥永不入库；这里保持空字符串，build_keygen_ipa.sh 见到空掩码会直接报错退出。
enum EmbeddedKey {
    static let xorMaskHex = ""
    static let salt = "BotWKeygenApp-v1-salt"
}
