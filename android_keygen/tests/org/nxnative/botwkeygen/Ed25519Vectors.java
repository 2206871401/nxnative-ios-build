package org.nxnative.botwkeygen;

/**
 * 在桌面上跑的自检（用 JDK 直接跑，不需要 Android 运行时）：
 * 因为 Java 侧是 RFC 8032 确定性实现，签名字节必须与 tools/keygen.py **逐字相同**。
 */
public final class Ed25519Vectors {

    private static int failures = 0;

    private static void check(boolean ok, String what) {
        System.out.println((ok ? "PASS " : "FAIL ") + what);
        if (!ok) {
            failures++;
        }
    }

    public static void main(String[] args) {
        String[][] known = {
                {"B7C3-91DA-4E55-6F02",
                        "Yb9rBt6ZfIzuteXPocC6Lw5orpMBWCPqgGgutU8bYOrYoSH8XVJED7t5xGzLwgqK8jEEBt71boPUG9RoOmJoBA=="},
                {"A1B2-C3D4-E5F6-7890",
                        "5AKYOYvNJ6leTj5YDgUwDvnDWtDX9Mp7sL7iEADBkK2m4tuawJOcgt9rK6ffvTjexngnuyXTxJl/vwf6bfuhDg=="},
        };

        String pub;
        try {
            pub = KeyStore.publicKeyHex();
        } catch (RuntimeException e) {
            System.out.println("FAIL init: " + e.getMessage());
            System.exit(1);
            return;
        }
        System.out.println("public key hex: " + pub);
        check(pub.equals(EmbeddedKey.EXPECTED_PUBLIC_HEX), "public key == keygen.py key");

        for (String[] kc : known) {
            String code = kc[0];
            String want = kc[1];
            String got = KeyStore.issue(code);
            if (got.equals(want)) {
                check(true, "sign " + code + " byte-identical to keygen.py");
            } else {
                System.out.println("  got  " + got);
                System.out.println("  want " + want);
                check(false, "sign " + code + " byte-identical to keygen.py");
            }
            check(KeyStore.verify(code, want), "verify keygen.py token " + code);
        }

        check(KeyStore.normalize("  b7c3-91da-4e55-6f02 ").equals("B7C3-91DA-4E55-6F02"),
                "normalize keeps hyphens");
        check(KeyStore.normalize("B7C3 91DA\t4E55 6F02").equals("B7C391DA4E556F02"),
                "normalize strips whitespace");
        check(!KeyStore.verify("B7C3-91DA-4E55-6F03", known[0][1]), "tampered machine code rejected");

        if (failures == 0) {
            System.out.println("ALL PASS: java Ed25519 matches tools/keygen.py");
            System.exit(0);
        } else {
            System.out.println("FAILURES: " + failures);
            System.exit(1);
        }
    }
}
