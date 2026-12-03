package org.nxnative.botwkeygen;

/**
 * 仓库内占位：CI 构建前会用 Secret KEYGEN_PRIV_HEX 覆写此文件
 * （android_keygen/tools/inject_key.py）。明文私钥永不入库。
 */
public final class EmbeddedKey {
    public static final String XOR_MASK_HEX = "";
    public static final String SALT = "BotWKeygenApp-v1-salt";
    /** 期望公钥，用于 APP 内自检。 */
    public static final String EXPECTED_PUBLIC_HEX =
            "E4B7B1F53CAC41853BDAF12BE7CC8D39995AC3C756D8BD9E89E2C60E64B6BD4E";

    private EmbeddedKey() {
    }
}
