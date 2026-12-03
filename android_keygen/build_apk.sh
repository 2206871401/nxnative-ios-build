#!/usr/bin/env bash
# 纯命令行（无 Gradle）打 Android APK：
#   aapt2 compile/link  →  javac  →  d8  →  zip classes.dex  →  zipalign  →  apksigner
# 需要：JDK（javac/d8 运行）、Android SDK（build-tools + platforms/android-XX）。
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$HERE/build"
APK_NAME="${APK_NAME:-BotW_Keygen_Android.apk}"
VERSION="${APP_VERSION:-1.0.0}"
MIN_SDK="${MIN_SDK:-26}"
TARGET_SDK="${TARGET_SDK:-34}"
KS="$HERE/keystore/keygen.p12"
KS_PASS="${KEYSTORE_PASS:-botwkeygen}"
KS_ALIAS="${KEYSTORE_ALIAS:-keygen}"

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [ -z "$SDK" ] || [ ! -d "$SDK" ]; then
  for cand in "$HOME/Library/Android/sdk" "/usr/local/share/android-sdk" "/opt/android-sdk"; do
    if [ -d "$cand" ]; then SDK="$cand"; break; fi
  done
fi
[ -n "$SDK" ] && [ -d "$SDK" ] || { echo "ERROR: 找不到 Android SDK（ANDROID_HOME）"; exit 1; }

BT="$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -1)"
[ -n "$BT" ] || { echo "ERROR: 找不到 build-tools"; exit 1; }
PLATFORM_DIR="$(ls -d "$SDK"/platforms/android-* 2>/dev/null | sort -V | tail -1)"
[ -n "$PLATFORM_DIR" ] || { echo "ERROR: 找不到 platforms/android-*"; exit 1; }
PLAT="$PLATFORM_DIR/android.jar"

echo "== 环境"
echo "  SDK      $SDK"
echo "  tools    $BT"
echo "  android  $PLAT"
java -version 2>&1 | head -3
echo "  javac    $(javac -version 2>&1)"

echo "== 1) 检查私钥掩码是否注入"
if grep -q 'XOR_MASK_HEX = ""' "$HERE/src/org/nxnative/botwkeygen/EmbeddedKey.java"; then
  echo "ERROR: EmbeddedKey.java 里没有掩码（构建时未提供 KEYGEN_PRIV_HEX？）"
  exit 1
fi

echo "== 2) 桌面 JVM 自检（与 keygen.py 逐字节比对）"
mkdir -p "$OUT/jvmtest"
javac -encoding UTF-8 --release 17 -d "$OUT/jvmtest" \
  "$HERE/src/org/nxnative/botwkeygen/Ed25519.java" \
  "$HERE/src/org/nxnative/botwkeygen/KeyStore.java" \
  "$HERE/src/org/nxnative/botwkeygen/EmbeddedKey.java" \
  "$HERE/tests/org/nxnative/botwkeygen/Ed25519Vectors.java"
java -cp "$OUT/jvmtest" org.nxnative.botwkeygen.Ed25519Vectors

echo "== 3) aapt2 编译资源"
rm -rf "$OUT/compiled" "$OUT/gen" "$OUT/classes" "$OUT/dex" "$OUT/base.apk" "$OUT/aligned.apk" "$OUT/$APK_NAME"
mkdir -p "$OUT/compiled" "$OUT/gen" "$OUT/classes" "$OUT/dex"
"$BT/aapt2" compile --dir "$HERE/res" -o "$OUT/compiled"

echo "== 4) aapt2 链接（生成 R.java + 未签 APK）"
"$BT/aapt2" link \
  -o "$OUT/base.apk" \
  -I "$PLAT" \
  --manifest "$HERE/AndroidManifest.xml" \
  --java "$OUT/gen" \
  --min-sdk-version "$MIN_SDK" \
  --target-sdk-version "$TARGET_SDK" \
  --version-code 1 --version-name "$VERSION" \
  "$OUT"/compiled/*.flat

echo "== 5) javac 编译 Java"
find "$HERE/src" "$OUT/gen" -name '*.java' > "$OUT/sources.txt"
# 注意：JDK 21 下 -bootclasspath 与 -source/-target 17 冲突（"option --boot-class-path not allowed with target 17"）
# 只用 -classpath 指向 android.jar；android.* 与 R 都从那里解析，java.* 用 JDK 的（我们只用到 API 26 已存在的标准类）
javac -encoding UTF-8 --release 17 -nowarn -classpath "$PLAT" \
  -d "$OUT/classes" @"$OUT/sources.txt"

echo "== 6) d8 生成 classes.dex"
find "$OUT/classes" -name '*.class' > "$OUT/classlist.txt"
"$BT/d8" --lib "$PLAT" --min-api "$MIN_SDK" --output "$OUT/dex" @"$OUT/classlist.txt"
ls -l "$OUT/dex"

echo "== 7) 把 dex 塞进 APK"
( cd "$OUT/dex" && zip -q "$OUT/base.apk" classes.dex )
ls -l "$OUT/base.apk" "$OUT/dex/classes.dex"

echo "== 8) zipalign（-p 保证 .so/.dex 页对齐）"
"$BT/zipalign" -f -p 4 "$OUT/base.apk" "$OUT/aligned.apk"

echo "== 9) apksigner 签名（v1 关掉，v2/v3 用 EC 证书；minSdk 26 不需要 v1）"
[ -f "$KS" ] || { echo "ERROR: 缺少 $KS"; exit 1; }
"$BT/apksigner" sign \
  --ks "$KS" --ks-type PKCS12 --ks-pass "pass:$KS_PASS" --ks-key-alias "$KS_ALIAS" \
  --v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled true \
  --min-sdk-version "$MIN_SDK" \
  --out "$HERE/$APK_NAME" "$OUT/aligned.apk"

echo "== 10) 校验"
"$BT/apksigner" verify --verbose --print-certs "$HERE/$APK_NAME"
ls -l "$HERE/$APK_NAME"
shasum -a 256 "$HERE/$APK_NAME"
"$BT/aapt2" dump badging "$HERE/$APK_NAME" | head -12
echo "APK path: $HERE/$APK_NAME"
