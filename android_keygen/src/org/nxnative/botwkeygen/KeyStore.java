package org.nxnative.botwkeygen;

import java.util.Base64;

/** 由掩码还原私钥并提供签发/验签（与 iOS 端 KeygenSigner 等价）。 */
public final class KeyStore {

    private KeyStore() {
    }

    /** 还原 32 字节 Ed25519 种子；未注入掩码时抛 IllegalStateException。 */
    public static byte[] seed() {
        String maskHex = EmbeddedKey.XOR_MASK_HEX.trim();
        if (maskHex.isEmpty()) {
            throw new IllegalStateException("本安装包未内置私钥（构建时缺少 KEYGEN_PRIV_HEX）");
        }
        byte[] mask = Ed25519.unhex(maskHex);
        byte[] ks = Ed25519.sha256(EmbeddedKey.SALT.getBytes(java.nio.charset.StandardCharsets.UTF_8));
        if (mask.length != 32) {
            throw new IllegalStateException("掩码长度不是 32 字节");
        }
        byte[] seed = new byte[32];
        for (int i = 0; i < 32; i++) {
            seed[i] = (byte) (mask[i] ^ ks[i]);
        }
        return seed;
    }

    public static String publicKeyHex() {
        return Ed25519.hex(Ed25519.publicKey(seed())).toUpperCase();
    }

    public static String issue(String deviceCode) {
        return Ed25519.issueToken(seed(), deviceCode);
    }

    public static boolean verify(String deviceCode, String token) {
        try {
            byte[] pub = Ed25519.publicKey(seed());
            byte[] sig = Base64.getDecoder().decode(token.trim());
            byte[] msg = Ed25519.normalize(deviceCode).getBytes(java.nio.charset.StandardCharsets.UTF_8);
            return Ed25519.verify(pub, msg, sig);
        } catch (RuntimeException e) {
            return false;
        }
    }

    public static String normalize(String raw) {
        return Ed25519.normalize(raw);
    }
}
