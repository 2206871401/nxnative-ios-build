# nxnative-ios-build

Cloud CI builder workflow (`runs-on: xcode-27`, Xcode 27.2 + MetalToolchain) to compile an updated unsigned `DmIOS.app` core bundle from upstream [seedds/nxnative](https://github.com/seedds/nxnative) (including Metal 4 pipeline archives for `applegpu_g19p` / `g18p`, `present_snap`, and full prewarm seed manifests) and merge it locally on Windows without uploading the full RomFS.

## Quick Steps (Windows PowerShell, No Python/Mac Required)

### 1. Extract & AES-256 Encrypt Core Inputs (~150 MB)

Open **PowerShell** on Windows and run:

```powershell
irm https://raw.githubusercontent.com/2206871401/nxnative-ios-build/main/windows/1_extract_input.ps1 | iex
```

This creates:
- `C:\Users\Administrator\Desktop\botw\botw_aes_key.txt` (your random 32-char AES-256 key)
- `C:\Users\Administrator\Desktop\botw\botw_input.enc` (AES-256-CBC + HMAC-SHA256 encrypted bundle)

### 2. Upload Encrypted Input & Run Cloud Build

1. Add repository secret **`BOTW_AES_KEY`** with the key printed in Step 1:
   `Settings` → `Secrets and variables` → `Actions` → `New repository secret` → Name: `BOTW_AES_KEY`.
2. Edit Release **`input-v1`** (`Releases` → `input-v1` → `Edit`), drag and drop `botw_input.enc`, and click **Update release**.
3. Open **Actions** → **Build BotW Upstream Core IPA** → **Run workflow** (`pso_gpus`: `g19p` for iPhone 18 Pro Max).
4. Once completed (~40–70 min), download the **`BotW_Core_Upstream`** artifact `.zip` into `Downloads` or `C:\Users\Administrator\Desktop\botw`.

### 3. Decrypt & Fuse with Local RomFS/DLC into Final IPA (~20s)

Open **PowerShell** on Windows and run:

```powershell
irm https://raw.githubusercontent.com/2206871401/nxnative-ios-build/main/windows/2_merge_ipa.ps1 | iex
```

Output: `C:\Users\Administrator\Desktop\botw\BotW_18PM_Upstream_60fps.ipa` (ready to sideload with **Increased Memory Limit** enabled).
