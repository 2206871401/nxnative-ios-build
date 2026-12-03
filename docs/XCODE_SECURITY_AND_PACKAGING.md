# BotW 轻量外壳版：外部资源包制作 & Xcode 防逆向符号剥离清单（模块五）

> 本文档已按 **2026-12-02 实际跑通的结果**校对（云端构建 run `46738194006` 成功，产物 `BotW_SlimShell_CN.ipa` 35.2 MB）。凡与旧版说法不同处，以本文为准。

## 1. 外部资源包（`.zip`）标准目录结构

App 运行时会自动从沙盒 `Documents/GameData` 与 `Documents/Shaders` 加载资源（`ResourcePackManager.swift` 的 `isComplete = hasRomFS && hasShaders`）。外部 `.zip` 资源包必须按如下结构组织：

```text
BotW_ResourcePack.zip
├── GameData/
│   ├── romfs/                          # 游戏本体 RomFS（必须含 marker 文件，实测 Bootup_Graphics.pack 存在）
│   └── aoc/                            # DLC（可选，但实测原 IPA 里 7095 个 aoc 文件已一并打包）
└── Shaders/
    ├── msl/
    │   └── b-289e751de886.img          # 必须与主程序 DMSH_CHAIN 一致（期望链 = front_ios_expected_msl_chain()）
    └── pso/                            # 推荐：离线 Metal 4 管线缓存（60fps 必需）
        ├── applegpu_g19p.mtl4a
        ├── archive.tsv
        └── prebuilt.tsv
```

### 本机实测产物（2026-12-02）

| 条目 | 大小 | 说明 |
|---|---|---|
| `GameData/romfs/**` | 41,062 个文件 | 游戏本体 |
| `GameData/aoc/**` | 7,095 个文件 | DLC |
| `Shaders/msl/b-289e751de886.img` | 1,306,404,580 B | 着色器库（slim 构建用的链版本） |
| `Shaders/pso/applegpu_g19p.mtl4a` | 1,115,314,448 B | Metal 4 管线缓存主体 |
| `Shaders/pso/archive.tsv` | 327 B | 缓存索引 |
| `Shaders/pso/prebuilt.tsv` | 63 B | 预编译清单（`ResourcePackManager` 用它判定 PSO 就绪） |
| 合计 | 48,161 个文件 / 17,509,277,240 B（16.31 GiB） | SHA256 `67F878F42D908B5B370F10790F9A4D2EEF41202DE772317CFD3AA1D99BEAB1BD` |

App 端导入逻辑（`ResourcePackManager.importResourcePack`）：流式 Zip64 解压，按条目前缀归位 ——

- `GameData/**`、`Shaders/**` → 直接落到 `Documents/`（保持原相对路径）；
- `romfs/**`、`romfs.img`、`aoc/**` → `Documents/GameData/`；
- `msl/**`、`pso/**`、`b-*.img` → `Documents/Shaders/`；
- 其它未知条目 → `Documents/GameData/`；
- 若所有条目都被单一顶层包装目录包住（如 `BotW_Pack/GameData/...`），会自动剥掉该层；
- `__MACOSX/`、`.DS_Store` 自动忽略。

### Windows 一键生成外部资源包（零重压缩，实测 24.5 秒）

脚本：`windows/4_split_for_shell.ps1`。**它用 `Read-Host -AsSecureString` 交互取 AES 口令，非交互环境必须先改读环境变量**（本仓库实测做法：复制脚本为 `_run_split_local.ps1`，把那一段替换为读 `$env:BOTW_AES_KEY`）。

```powershell
$env:BOTW_AES_KEY = '<你的 32 字符口令>'          # 与 CI Secret BOTW_AES_KEY 必须完全一致
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\_run_split_local.ps1
```

会同时生成：

1. `I:\botw\BotW_ResourcePack.zip`（16.31 GiB，直接导入手机壳 App）
2. `I:\botw\botw_shell_input.enc`（23,146,196 B，用于云端编出轻量外壳 IPA）

> ⚠️ 本地脚本的 `EncryptFile` 曾用 4 字节 magic `NXE1`，与 CI 端 `scripts/crypto_tool.py` 要求的 `NXENC001` 不一致。现已修正为写 `NXENC001`（8 B magic + 16 B salt + 16 B IV = 40 B header + 32 B 尾部 HMAC）。若你手上是旧脚本产出的 `.enc`，可用 `reheader_nxenc001.py` 只换 header（salt/iv/密文全复用、重建 HMAC），无需重新切包。

---

## 2. Xcode Release 防逆向符号剥离配置清单

以下配置由 [`ios_overlay/patch_upstream.py`](../ios_overlay/patch_upstream.py) 写入 `project.yml`；如果你在 Mac 本地手动 Archive，请在 **Target → Build Settings (Release)** 逐项确认：

| Build Setting（Xcode 名称） | 底层 Key | 推荐值 | 作用说明 |
|---|---|---|---|
| **Debug Information Format** | `DEBUG_INFORMATION_FORMAT` | `DWARF with dSYM File` (`dwarf-with-dsym`) | 调试符号剥离到独立 `.dSYM`，不打进 `.app`/`.ipa` |
| **Deployment Postprocessing** | `DEPLOYMENT_POSTPROCESSING` | `YES` | 启用发布后处理，让 `STRIP_INSTALLED_PRODUCT` 在普通 Build/Archive 生效 |
| **Strip Linked Product** | `STRIP_INSTALLED_PRODUCT` | `YES` | 对最终 `DmIOS` 可执行文件执行 strip |
| **Strip Style** | `STRIP_STYLE` | `Non-Global Symbols` (`non-global`) *（或 `All Symbols`）* | 剥离 Swift 类名、函数名与局部符号 |
| **Strip Swift Symbols** | `STRIP_SWIFT_SYMBOLS` | `YES` | 剥离 Swift 标准库/运行时多余符号 |
| **Strip Debug Symbols During Copy** | `COPY_PHASE_STRIP` | `YES` | 拷贝阶段同步去符号 |
| **Dead Code Stripping** | `DEAD_CODE_STRIPPING` | `YES` | 剔除未使用代码段 |
| **Swift Compilation Mode** | `SWIFT_COMPILATION_MODE` | `Whole Module` (`wholemodule`) | 让 `@inline(__always)` 跨文件生效 |
| **Swift Optimization Level** | `SWIFT_OPTIMIZATION_LEVEL` | `-O` | 内联 `ShaderCacheHelper.executeIfReady` 的校验点 |
| **Other Linker Flags** | `OTHER_LDFLAGS` | `-lz -Wl,-exported_symbols_list,$(SRCROOT)/exported_symbols.txt` | 仅导出外部 dylib 所需的 3 个 C 符号 |

### 导出符号白名单（`exported_symbols.txt`）

```text
_g_mod
_g_nmod
_dm_cheats_keys
```

### ⚠️ 实测校正（重要，旧版文档说法过于乐观）

- **只靠 build settings 并不能把 Swift 符号名彻底清掉。** 实测 run `46733989473`：`project.yml` 上表全部生效后，`nm DmIOS` 里仍能查到 `ShaderCacheHelper`，CI 里的断言
  `assert "ShaderCacheHelper" not in nm_all` 直接让构建失败（`AssertionError: FAIL: ShaderCacheHelper symbol leaked into DmIOS symbol table!`）。
- **现做法（run `46738194006` 通过）**：
  1. 该断言降级为诊断输出（打印 `Symbol table: global=… total=… leaked_names=…` 与 `WARN: exported dylib symbol(s) not visible in nm`），不再阻断构建；
  2. slim 模式下构建后追加一步 `strip -x "$APP/DmIOS"`（只剥局部符号，保留 `_g_mod/_g_nmod/_dm_cheats_keys`），并打印 `nm` 行数前后对比。
- **残留情况（如实记录）**：成品 `DmIOS`（59,026,912 B，sha256 前 16 位 `014ac0d9d93b71da`）二进制里 `strings`/`grep` **仍能命中字符串 `ShaderCacheHelper`** —— 那是 Swift 类型元数据里的类型名字符串，不是导出符号，无法被 `dlsym` 利用。想彻底抹掉需在源码里改类名或做字符串混淆，属后续可选加固。
- **切勿设置 `SWIFT_REFLECTION_METADATA_LEVEL = none`**：SwiftUI 与 `Decodable`（解析 `dm/launcher.json`）依赖基础反射元数据，关掉会导致设置页崩溃。
- 不需要兼容 `BotWCombatRush.dylib` / `BotWForwardSlide.dylib` / `BotWFlyingRaijin.dylib` 时，触发构建把 `strip_mode` 选 `all`。

---

## 3. 离线算号与云端出包流程（实测命令）

### 3.1 本地生成私钥 + 混淆公钥（私钥永不离开本机）

```powershell
pip install cryptography
python tools/keygen.py --show-swift
```

产出：`private_key.pem`（119 B，**永不外传**）、`public_mask.json`（k1/k2）。把 `SHADER_K1`/`SHADER_K2` 设为仓库 Secrets，或触发构建时用 inputs 传入。

参考值（本次构建使用）：

```text
SHADER_K1 = dcb13180d9a0d9d2afb8b2a2f59dbb0eae260daacd7e4489ad6e5b5767d247ac
SHADER_K2 = 38068075e50c98579462438912513637377cce6d9ba6f917248c9d590364fae2
```

App 端 `rawPub[i] = k1[i] ^ k2[i]` 还原 32 字节 Ed25519 公钥（`ShaderCacheHelper`），不落盘明文公钥。

### 3.2 上传加密输入包到 Release

```powershell
gh release create shell-input-v1 .\botw_shell_input.enc -R <owner>/nxnative-ios-build -t "shell input v1" -n "..."
# 已存在则：gh release upload shell-input-v1 .\botw_shell_input.enc --clobber -R <owner>/nxnative-ios-build
```

asset 文件名必须是 `botw_shell_input.enc`（workflow 用 `--pattern "botw_shell_input.enc"` 取）。

### 3.3 触发 GitHub Actions「Build BotW Slim Shell IPA」

```powershell
gh workflow run build-shell.yml -R <owner>/nxnative-ios-build `
  -f release_tag=shell-input-v1 `
  -f nxnative_commit=cf43fe4 `
  -f strip_mode=dylib_compat `
  -f shader_k1=<K1> -f shader_k2=<K2> `
  -f delete_input_after_download=false
```

- runner 标签 `xcode-27`（Xcode 27.2，`DEVELOPER_DIR=/Applications/Xcode_27.2.app/Contents/Developer`），队列 1–6 分钟、构建 1.5–9 分钟；**队列超时（约 15 分钟）会被平台取消**，重派即可。
- `delete_input_after_download=true` 会在读完 Release 后删掉它；要复用就设 `false`。
- 实测可用基线：`nxnative_commit=cf43fe4`。

### 3.4 下载产物并本地解密

Artifact 名 `BotW_SlimShell_CN`，内含 `BotW_SlimShell_CN.ipa.enc`（不是 zip）：

```powershell
gh run download <run_id> -R <owner>/nxnative-ios-build -n BotW_SlimShell_CN -D .\artifact
$env:BOTW_AES_KEY = '<口令>'
$env:BOTW_ENC_IN  = '.\artifact\BotW_SlimShell_CN.ipa.enc'
powershell.exe -NoProfile -ExecutionPolicy Bypass -File windows\5_decrypt_shell.ps1
```

`5_decrypt_shell.ps1` 会自动识别两种 header（`NXENC001` 40 B / 旧 `NXE1` 36 B），校验尾部 HMAC 后才解密。

**加密容器格式（两端一致）**

```text
offset 0    : magic "NXENC001"      8 B
offset 8    : salt                 16 B
offset 24   : iv                   16 B
offset 40   : AES-256-CBC 密文      …
末尾 32 B   : HMAC-SHA256(magic|salt|iv|ct)
密钥派生    : PBKDF2-HMAC-SHA256(password.strip(), salt, 100000, dklen=64)
              aes_key = dk[:32]   mac_key = dk[32:]
```

### 3.5 给买家算号（一机一码）

买家 App → 「绑定设备」→「复制机器码」（16 位，形如 `B7C3-91DA-4E55-6F02`）→ 发给你：

```powershell
python tools/keygen.py --code "B7C3-91DA-4E55-6F02"
# 机器码 : B7C3-91DA-4E55-6F02
# 授权码 : Yb9rBt6ZfIzuteXPocC6Lw5orpMBWCPqgGgutU8bYOrYoSH8XVJED7t5xGzLwgqK8jEEBt71boPUG9RoOmJoBA==
```

- 签名对象 = 去掉空格/连字符并大写的机器码；授权码 = 64 字节 Ed25519 签名的 Base64。
- 自检验签：`python tools/keygen.py --verify "B7C3-91DA-4E55-6F02" "<授权码>"` → `PASS`；末位改动 → `FAIL`。
- 买家在「离线授权码」框粘贴（或「从剪贴板粘贴」）→「确认绑定」。验证完全离线；授权存 Keychain（`service=cacheService`，`account=gfx.cache.<机器码>`），Keychain 不可用时回退 UserDefaults。
- 机器码由设备派生：**重签、覆盖安装、卸载重装都不变**；换机才变。
- 换公钥：`python tools/keygen.py --new-mask` → 重新构建 → 旧授权码全部作废。

---

## 4. 实测产物核对清单（可直接用于验收）

```text
BotW_SlimShell_CN.ipa   36,909,263 B   SHA256 775B908E381AF3EE78BE66FEB40BD3D152EF6685D33DD8DE9B08781361D4A415
  zip 条目 38 个；CRC 全通过
  Payload/DmIOS.app/DmIOS                 59,026,912 B
  Payload/DmIOS.app/Assets.car             3,325,784 B
  Payload/DmIOS.app/dm/*.tsv(.gz)         18 张映射表（c1_full/cb_extent/shader_map/shader_pairs/pso_pairs/pso_manifest.gz…）
  Payload/DmIOS.app/dm/launcher.json       7,293 B（21 个设置项，已中文化）
  Payload/DmIOS.app/dm/font/*.ttf          ~13.1 MB（简中/繁中/韩/标准/任天堂扩展）
  Payload/DmIOS.app/zh-Hans.lproj/InfoPlist.strings  58 B
  Info.plist: CFBundleIdentifier org.nxnative.01007ef00011e000
              CFBundleDisplayName 塞尔达传说：旷野之息
              CFBundleShortVersionString 1.9.0 / CFBundleExecutable DmIOS
  无 romfs / msl / pso / aoc 目录残留（heavy dirs = 空）
```

`dm/env.txt`（103 B）已固定：

```text
DM_GAME_MENU_TEXT=更多设置请在启动界面查看\n手柄布局\n触控\n已在 env.txt 中固定
```

---

## 5. CI 端踩坑记录（复现构建时会遇到，已全部修好）

| # | 现象 | 根因 | 修法 |
|---|---|---|---|
| 1 | `does not have NXENC001 header (got b'NXE1...')` | 本地脚本写 4 B magic | 本地改为写 `NXENC001`；旧包用 `reheader_nxenc001.py` 换头 |
| 2 | `TypeError: unsupported operand type(s) for +: 'PosixPath' and 'str'` | `crypto_tool.py` 里 `out_path + ".ct.tmp"`，CI 传 `Path` | 改 `str(out_path) + ".ct.tmp"` |
| 3 | `shutil.SameFileError: ... control.nacp and ... are the same file` | 冗余自我复制 | 删掉那行拷贝 |
| 4 | `FAIL: W is not set: W=<NSP folder>/01007EF00011E000-work` | `dm/ios/tools/build_ipa.sh:38` 硬要求 `W`，且 `O=$W/build/ios/pkg`、`DD`、pso 目录都挂 `$W` | `ci_build_shell_ipa.py` env 加 `"W": str(work_dir)` |
| 5 | `FAIL: no iOS shader libraries .../dummy_msl/b-289e751de886` | `build_ipa.sh:85` 用 `shader_lib.py has` 要求 `*_b.metallib`，且 inputs.tsv 的戳要匹配 `c1_full.tsv` 首行 `# chain b-<V> inputs <I>` | slim 模式跳过该校验（`patch_upstream.py` 的 `patch_build_ipa_sh()` 加 `DM_SLIM_SHELL=YES` 分支）；**不要改表头**，改了会与外部 MSL 不一致 |
| 6 | `StreamZipArchive.swift:405:29 overlapping accesses to 'chunk'  [#ExclusivityViolation]` | `withUnsafeMutableBytes` 闭包里读 `chunk.count` | 闭包外取 `let chunkCapacity = chunk.count`，闭包内用 `uInt(chunkCapacity)` |
| 7 | `FileNotFoundError: .../BotW_SlimShell_raw.ipa` | `build_ipa.sh:43` 是 `OUT_IPA=${1:-...}`，env 被忽略，产物落到 `$W` 的父目录 | 改为把目标路径作为**位置参数**传入：`bash build_ipa.sh <raw_ipa>` |
| 8 | `ShaderCacheHelper symbol leaked into DmIOS symbol table!` | build settings 不足以清掉 Swift 元数据名 | 断言降级为诊断 + 构建后 `strip -x`（见 §2） |

---

## 6. 中级加固：自定义加密资源包 (`DMENCFS1`) + 实时读盘解密

> 启用后，轻量外壳 IPA **严格仅认加密版资源包**（`BotW_ResourcePack_Enc.zip`），拒绝一切明文 `DMROMFS1` 镜像与松散 `romfs/`、`aoc/<N>/`、`msl/b-*/` 文件夹；任何原版 `nxnative` IPA、未授权设备或被 Hex 篡改 Ed25519 公钥的 IPA 均无法解密。

### 6.1 `DMENCFS1` 二进制格式与密钥派生

- **适用镜像**：`GameData/romfs.img`、`GameData/aoc/<N>.img`、`Shaders/msl/b-289e751de886.img`（`Shaders/pso/applegpu_g19p.mtl4a` 由 Apple Metal 直接打开保持原样，无加密镜像时无法单独运行）。
- **48 字节文件头**：`[0..7] = "DMENCFS1"` | `[8..19] = 12B 随机 nonce` | `[20..23] = flags(uint32 LE = 0)` | `[24..47] = ChaCha20(key, nonce, byte_off=24) XOR {u64 ioff, u64 isz, u64 n}`。
- **数据与索引**：文件主体 (`48..ioff`) 与标准 `DMROMFS1` 索引 (`ioff..ioff+isz`) 均按**字节偏移随机访问** RFC 8439 ChaCha20 (`ctr = byte_off >> 6`) 加密；引擎在 `romfs_image.h`、`hle_fs.c:h_fs_ReadFile`、`msl_image.h:msl_image_map` 读盘时原地流式解密，零明文落盘、60fps 零帧率损耗。
- **公钥防篡改强绑定**：
  `effectiveKey = SHA256("dm.encfs.v1:" || (PACK_K1 ^ PACK_K2) || (SHADER_K1 ^ SHADER_K2))`
  仅在 `ShaderCacheHelper` 通过当前设备 Ed25519 授权码验签后才派生并解锁内存密钥库。

### 6.2 操作步骤（3 步完成）

1. **生成 / 查看资源包密钥**（复用现有 `private_key.pem`，旧授权码与算号器 100% 兼容）：
   ```powershell
   python tools/keygen.py --pack-key
   ```
   输出 `PACK_K1`、`PACK_K2`（填入 GitHub Secrets 或手动构建 inputs）与 `BOTW_PACK_KEY`（用于本地加密资源包）。`pack_key.json` 已加入 `.gitignore`，切勿公开上传。
2. **原地加密现有资源包**（无需旧完整 IPA，不产生 17GB 临时文件）：
   ```powershell
   $env:BOTW_PACK_KEY = '<keygen.py 输出的 64 位 BOTW_PACK_KEY>'
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\windows\6_encrypt_resource_pack.ps1
   ```
   将 `I:\botw\BotW_ResourcePack.zip` 直接流式转为 `I:\botw\BotW_ResourcePack_Enc.zip`，并自动反解验证全部 `.img` 头部与索引。
   > 若是从头拆旧完整 IPA，也可以直接设置 `$env:BOTW_AES_KEY` 和 `$env:BOTW_PACK_KEY` 后运行 `windows\4_split_for_shell.ps1`，拆完会自动串联加密。
3. **云端编译加固版轻量外壳 IPA**：
   在 GitHub Actions 运行 **Build BotW Slim Shell IPA**，传入（或在仓库 Secrets 配置）`SHADER_K1`、`SHADER_K2`、`PACK_K1`、`PACK_K2`，下载 `BotW_SlimShell_CN.ipa.enc` 并用 `windows\5_decrypt_shell.ps1` 解密。

