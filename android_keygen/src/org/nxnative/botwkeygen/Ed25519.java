package org.nxnative.botwkeygen;

import java.math.BigInteger;
import java.security.MessageDigest;

/**
 * 纯 Java 的 Ed25519（RFC 8032），确定性签名 —— 与 tools/keygen.py（Python cryptography）
 * 对同一私钥 + 同一机器码会产出**逐字节相同**的 64 字节签名，因此可以拿历史 token 做断言。
 *
 * 为什么不用 Android 自带 API：Android 直到很新的版本才提供 Ed25519，而且 Conscrypt 的
 * 实现差异大；这里用 BigInteger 自己实现一份，零依赖、行为可测。
 *
 * 速度：标量乘用双倍-加法，一次签名约 1–3 毫秒（现代手机），足够人手点按。
 */
public final class Ed25519 {

    private static final BigInteger ZERO = BigInteger.ZERO;
    private static final BigInteger ONE = BigInteger.ONE;
    private static final BigInteger TWO = BigInteger.valueOf(2);
    private static final BigInteger P = ONE.shiftLeft(255).subtract(BigInteger.valueOf(19));
    private static final BigInteger L = ONE.shiftLeft(252)
            .add(new BigInteger("27742317777372353535851937790883648493"));
    private static final BigInteger D = BigInteger.valueOf(121665).negate().mod(P)
            .multiply(BigInteger.valueOf(121666).modInverse(P)).mod(P);
    private static final BigInteger D2 = D.shiftLeft(1).mod(P);
    private static final BigInteger SQRT_M1 =
            new BigInteger("19681161376707505956807079304988542015446066515923890162744021073123829784752");

    private static final byte[] BASE_COMPRESSED = unhex(
            "5866666666666666666666666666666666666666666666666666666666666666");

    private Ed25519() {
    }

    // ---------------------------------------------------------------- 点运算

    private static final class Pt {
        final BigInteger x, y, z, t;

        Pt(BigInteger x, BigInteger y, BigInteger z, BigInteger t) {
            this.x = x;
            this.y = y;
            this.z = z;
            this.t = t;
        }
    }

    private static Pt identity() {
        return new Pt(ZERO, ONE, ONE, ZERO);
    }

    /** a = -1 的扭曲 Edwards 曲线上的**完整**加法公式，可安全用于倍点。 */
    private static Pt add(Pt p, Pt q) {
        BigInteger a = p.y.subtract(p.x).multiply(q.y.subtract(q.x)).mod(P);
        BigInteger b = p.y.add(p.x).multiply(q.y.add(q.x)).mod(P);
        BigInteger c = p.t.multiply(D2).multiply(q.t).mod(P);
        BigInteger d = p.z.multiply(TWO).multiply(q.z).mod(P);
        BigInteger e = b.subtract(a).mod(P);
        BigInteger f = d.subtract(c).mod(P);
        BigInteger g = d.add(c).mod(P);
        BigInteger h = b.add(a).mod(P);
        return new Pt(e.multiply(f).mod(P), g.multiply(h).mod(P),
                f.multiply(g).mod(P), e.multiply(h).mod(P));
    }

    private static Pt mul(Pt p, BigInteger k) {
        Pt r = identity();
        for (int i = k.bitLength() - 1; i >= 0; i--) {
            r = add(r, r);
            if (k.testBit(i)) {
                r = add(r, p);
            }
        }
        return r;
    }

    private static byte[] encode(Pt p) {
        BigInteger zi = p.z.modInverse(P);
        BigInteger x = p.x.multiply(zi).mod(P);
        BigInteger y = p.y.multiply(zi).mod(P);
        byte[] out = toLe(y);
        if (x.testBit(0)) {
            out[31] |= (byte) 0x80;
        }
        return out;
    }

    private static Pt decode(byte[] s) {
        if (s == null || s.length != 32) {
            return null;
        }
        byte[] t = s.clone();
        boolean sign = (t[31] & 0x80) != 0;
        t[31] &= 0x7F;
        BigInteger y = fromLe(t);
        if (y.compareTo(P) >= 0) {
            return null;
        }
        BigInteger yy = y.multiply(y).mod(P);
        BigInteger u = yy.subtract(ONE).mod(P);
        BigInteger v = D.multiply(yy).add(ONE).mod(P);
        BigInteger v3 = v.multiply(v).multiply(v).mod(P);
        BigInteger v7 = v3.multiply(v3).mod(P).multiply(v).mod(P);
        BigInteger x = u.multiply(v3).mod(P)
                .multiply(u.multiply(v7).mod(P).modPow(P.subtract(BigInteger.valueOf(5)).shiftRight(3), P))
                .mod(P);
        BigInteger vxx = v.multiply(x).multiply(x).mod(P);
        if (!vxx.equals(u)) {
            if (!vxx.equals(u.negate().mod(P))) {
                return null;
            }
            x = x.multiply(SQRT_M1).mod(P);
        }
        if (x.signum() == 0 && sign) {
            return null;
        }
        if (x.testBit(0) != sign) {
            x = P.subtract(x).mod(P);
        }
        return new Pt(x, y, ONE, x.multiply(y).mod(P));
    }

    // ---------------------------------------------------------------- 对外 API

    /** 由 32 字节私钥种子派生 32 字节公钥。 */
    public static byte[] publicKey(byte[] seed) {
        byte[] h = sha512(seed);
        BigInteger a = clampScalar(h);
        return encode(mul(decode(BASE_COMPRESSED), a));
    }

    /** RFC 8032 确定性签名，返回 64 字节。 */
    public static byte[] sign(byte[] seed, byte[] message) {
        byte[] h = sha512(seed);
        BigInteger a = clampScalar(h);
        byte[] pub = encode(mul(decode(BASE_COMPRESSED), a));
        byte[] prefix = new byte[32];
        System.arraycopy(h, 32, prefix, 0, 32);

        BigInteger r = fromLe(sha512(concat(prefix, message))).mod(L);
        byte[] rEnc = encode(mul(decode(BASE_COMPRESSED), r));
        BigInteger k = fromLe(sha512(concat(concat(rEnc, pub), message))).mod(L);
        BigInteger s = r.add(k.multiply(a)).mod(L);
        return concat(rEnc, toLe(s));
    }

    /** 验证签名。 */
    public static boolean verify(byte[] pub, byte[] message, byte[] sig) {
        if (pub == null || pub.length != 32 || sig == null || sig.length != 64) {
            return false;
        }
        Pt a = decode(pub);
        byte[] rEnc = new byte[32];
        System.arraycopy(sig, 0, rEnc, 0, 32);
        Pt rPt = decode(rEnc);
        if (a == null || rPt == null) {
            return false;
        }
        byte[] sEnc = new byte[32];
        System.arraycopy(sig, 32, sEnc, 0, 32);
        BigInteger s = fromLe(sEnc);
        if (s.compareTo(L) >= 0) {
            return false;
        }
        BigInteger k = fromLe(sha512(concat(concat(rEnc, pub), message))).mod(L);
        Pt left = mul(decode(BASE_COMPRESSED), s);
        Pt right = add(rPt, mul(a, k));
        return MessageDigest.isEqual(encode(left), encode(right));
    }

    // ---------------------------------------------------------------- 工具

    private static BigInteger clampScalar(byte[] h) {
        byte[] a = new byte[32];
        System.arraycopy(h, 0, a, 0, 32);
        a[0] &= (byte) 248;
        a[31] &= 127;
        a[31] |= 64;
        return fromLe(a);
    }

    public static byte[] sha256(byte[] data) {
        try {
            return MessageDigest.getInstance("SHA-256").digest(data);
        } catch (Exception e) {
            throw new IllegalStateException("SHA-256 不可用", e);
        }
    }

    public static byte[] sha512(byte[] data) {
        try {
            return MessageDigest.getInstance("SHA-512").digest(data);
        } catch (Exception e) {
            throw new IllegalStateException("SHA-512 不可用", e);
        }
    }

    private static byte[] toLe(BigInteger v) {
        byte[] raw = v.toByteArray();
        byte[] out = new byte[32];
        int copy = Math.min(raw.length, 32);
        for (int i = 0; i < copy; i++) {
            out[i] = raw[raw.length - 1 - i];
        }
        return out;
    }

    private static BigInteger fromLe(byte[] b) {
        byte[] be = new byte[b.length + 1];
        for (int i = 0; i < b.length; i++) {
            be[b.length - i] = b[i];
        }
        return new BigInteger(be);
    }

    public static byte[] concat(byte[] a, byte[] b) {
        byte[] out = new byte[a.length + b.length];
        System.arraycopy(a, 0, out, 0, a.length);
        System.arraycopy(b, 0, out, a.length, b.length);
        return out;
    }

    public static String hex(byte[] b) {
        StringBuilder sb = new StringBuilder(b.length * 2);
        for (byte x : b) {
            sb.append(Character.forDigit((x >> 4) & 0xF, 16));
            sb.append(Character.forDigit(x & 0xF, 16));
        }
        return sb.toString();
    }

    public static byte[] unhex(String s) {
        String t = s.replaceAll("\\s", "");
        if (t.length() % 2 != 0) {
            throw new IllegalArgumentException("hex 长度必须为偶数");
        }
        byte[] out = new byte[t.length() / 2];
        for (int i = 0; i < out.length; i++) {
            out[i] = (byte) Integer.parseInt(t.substring(i * 2, i * 2 + 2), 16);
        }
        return out;
    }

    /** 用给定种子对机器码签名并返回 Base64 授权码（与 keygen.py 字节一致）。 */
    public static String issueToken(byte[] seed, String deviceCode) {
        byte[] msg = normalize(deviceCode).getBytes(java.nio.charset.StandardCharsets.UTF_8);
        byte[] sig = sign(seed, msg);
        return java.util.Base64.getEncoder().encodeToString(sig);
    }

    /** 只去掉空白字符并转大写，保留连字符 —— 与 iOS 端 ShaderCacheHelper.normalize 一致。 */
    public static String normalize(String raw) {
        StringBuilder sb = new StringBuilder(raw.length());
        for (int i = 0; i < raw.length(); i++) {
            char c = raw.charAt(i);
            if (Character.isWhitespace(c) || Character.isSpaceChar(c)) {
                continue;
            }
            sb.append(Character.toUpperCase(c));
        }
        return sb.toString();
    }
}
