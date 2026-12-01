# BotW 轻量外壳版：外部资源包制作 & Xcode 防逆向符号剥离清单（模块五）

## 1. 外部资源包（`.zip`）标准目录结构

App 运行时会自动从沙盒 `Documents/GameData` 与 `Documents/Shaders` 加载资源。外部 `.zip` 资源包应按如下结构组织：

```text
BotW_ResourcePack.zip
├── GameData/
│   ├── romfs/                         # 游戏本体 RomFS（必须含 Pack/Bootup_Graphics.pack）
│   │   └── ...                        # （也可替换为单文件 GameData/romfs.img）
│   └── aoc/                           # 可选：DLC 目录
└── Shaders/
    ├── msl/
    │   └── b-289e751de886.img         # 必须与主程序 DMSH_CHAIN 版本一致的 Metal 着色器库
    └── pso/                           # 推荐：iPhone 18 Pro Max 离线 Metal 4 60帧管线缓存
        ├── applegpu_g19p.mtl4a
        ├── archive.tsv
        └── prebuilt.tsv
```

### Windows 一键生成外部资源包（零重压缩，约 25 秒）

直接从已有的 `I:\botw\BotW_18PM_Upstream_60fps.ipa` 提取，不占用 C 盘：

```powershell
irm https://raw.githubusercontent.com/2206871401/nxnative-ios-build/main/windows/4_split_for_shell.ps1 | iex
```

会同时生成：
1. `I:\botw\BotW_ResourcePack.zip`（约 17 GB，直接导入手机壳 App）
2. `I:\botw\botw_shell_input.enc`（约 35 MB，用于云端 3 分钟编出轻量外壳 IPA）

---

## 2. Xcode Release 防逆向符号剥离配置清单

以下配置已自动集成到 [`ios_overlay/patch_upstream.py`](../ios_overlay/patch_upstream.py) 修改的 `project.yml` 中；如果你在 Mac 本地用 Xcode 手动打包 Release IPA，请在 **Target → Build Settings (Release)** 中确认以下每一项：

| Build Setting（Xcode 名称） | 底层 Key | 推荐值 | 作用说明 |
|---|---|---|---|
| **Debug Information Format** | `DEBUG_INFORMATION_FORMAT` | `DWARF with dSYM File` (`dwarf-with-dsym`) | 将调试符号剥离到独立的 `.dSYM` 文件，不打进 `.app`/`.ipa` |
| **Deployment Postprocessing** | `DEPLOYMENT_POSTPROCESSING` | `YES` | 启用发布后处理，使 `STRIP_INSTALLED_PRODUCT` 在普通 Build/Archive 中生效 |
| **Strip Linked Product** | `STRIP_INSTALLED_PRODUCT` | `YES` | 对最终链接的 `DmIOS` 可执行文件执行 `strip` |
| **Strip Style** | `STRIP_STYLE` | `Non-Global Symbols` (`non-global`) *（或 `All Symbols`）* | 配合下方导出白名单剥离全部 Swift 类名、函数名和局部符号 |
| **Strip Swift Symbols** | `STRIP_SWIFT_SYMBOLS` | `YES` | 剥离 Swift 标准库/运行时多余符号 |
| **Strip Debug Symbols During Copy** | `COPY_PHASE_STRIP` | `YES` | 拷贝阶段同步去除调试符号 |
| **Dead Code Stripping** | `DEAD_CODE_STRIPPING` | `YES` | 剔除未使用的代码段，增加静态分析难度 |
| **Swift Compilation Mode** | `SWIFT_COMPILATION_MODE` | `Whole Module` (`wholemodule`) | 让 `@inline(__always)` 跨文件内联生效，防止单点爆破 |
| **Swift Optimization Level** | `SWIFT_OPTIMIZATION_LEVEL` | `-O` (Optimize for Speed) | 彻底内联 `ShaderCacheHelper.executeIfReady` 多处校验点 |
| **Other Linker Flags** | `OTHER_LDFLAGS` | `-lz -Wl,-exported_symbols_list,$(SRCROOT)/exported_symbols.txt` | 仅导出兼容外部 dylib 所需的 3 个 C 符号，其余全部隐藏 |

### 导出符号白名单（`exported_symbols.txt`）

```text
_g_mod
_g_nmod
_dm_cheats_keys
```

> **说明**：
> - 保留这 3 个 C 符号可确保 `BotWCombatRush.dylib`、`BotWForwardSlide.dylib`、`BotWFlyingRaijin.dylib` 继续正常运行，同时 **所有 Swift 类名（如 `ShaderCacheHelper`）与方法名均会从符号表彻底清除**。
> - 如不需要兼容这三个外部 dylib，可在触发云端构建时把 `strip_mode` 选为 `all`（或在 Xcode 将 `STRIP_STYLE` 设为 `All Symbols` 并移除 `-exported_symbols_list`）。
> - **切勿设置 `SWIFT_REFLECTION_METADATA_LEVEL = none`**：SwiftUI 与 `Decodable`（读取 `dm/launcher.json`）依赖基础反射元数据，关闭会导致设置页崩溃。

---

## 3. 离线算号与云端出包流程

1. **在自己电脑上生成私钥与混淆公钥**（私钥永不离开你的电脑）：
   ```bash
   pip install cryptography
   python tools/keygen.py --show-swift
   ```
   将输出的 `SHADER_K1` 和 `SHADER_K2`（仅 32 字节 XOR 混淆公钥，不含私钥）存入 GitHub 仓库 Secrets（或触发构建时直接填入参数）。
2. **上传 `botw_shell_input.enc`（仅 ~35 MB）**到仓库 Release（标签 `shell-input-v1`）。
3. **运行 GitHub Actions → `Build BotW Slim Shell IPA`**（约 3 分钟），下载产物 `BotW_SlimShell_CN.zip`。
4. **本地解密生成轻量外壳 IPA（~40 MB）**：
   ```powershell
   irm https://raw.githubusercontent.com/2206871401/nxnative-ios-build/main/windows/5_decrypt_shell.ps1 | iex
   ```
5. **给买家算号**：买家打开 App → 点「绑定设备」→ 复制 16 位机器码发给你 → 你在本地运行：
   ```bash
   python tools/keygen.py
   ```
   粘贴买家机器码即可得到离线 Base64 授权码。
