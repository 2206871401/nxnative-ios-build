#Requires -Version 5.1
<#
  解密云端构建的轻量外壳 IPA：BotW_SlimShell_CN.ipa.enc -> I:\botw\BotW_SlimShell_CN.ipa (~40 MB)
#>
$ErrorActionPreference = "Stop"

Write-Host ""
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  BotW 轻量外壳 IPA 解密工具 (BotW_SlimShell_CN.ipa)" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host ""

$searchDirs = @(
    (Join-Path $env:USERPROFILE "Downloads"),
    "I:\botw",
    (Join-Path $env:USERPROFILE "Desktop\botw")
)

$encFile = $null
$tmpExtracted = $null
foreach ($d in $searchDirs) {
    if (-not (Test-Path -LiteralPath $d)) { continue }
    $direct = Join-Path $d "BotW_SlimShell_CN.ipa.enc"
    if (Test-Path -LiteralPath $direct) { $encFile = $direct; break }
    $zips = Get-ChildItem -LiteralPath $d -Filter "BotW_SlimShell_CN*.zip" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    if ($zips.Count -gt 0) {
        $z = $zips[0].FullName
        Write-Host "[1/3] 发现下载的 Artifact 压缩包: $z" -ForegroundColor Gray
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $tmpExtracted = Join-Path $env:TEMP ("botw_shell_" + [Guid]::NewGuid().ToString("N") + ".enc")
        $za = [System.IO.Compression.ZipFile]::OpenRead($z)
        try {
            $ent = $za.Entries | Where-Object { $_.Name -like "*.enc" } | Select-Object -First 1
            if (-not $ent) { throw "压缩包中未找到 .enc 文件: $z" }
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($ent, $tmpExtracted, $true)
            $encFile = $tmpExtracted
        } finally { $za.Dispose() }
        break
    }
}

if (-not $encFile) {
    $ans = Read-Host "请输入 BotW_SlimShell_CN.zip 或 BotW_SlimShell_CN.ipa.enc 的完整路径"
    $encFile = $ans.Trim('"')
}
if (-not (Test-Path -LiteralPath $encFile)) { throw "找不到文件: $encFile" }

$outDir = if (Test-Path -LiteralPath "I:\botw") { "I:\botw" } else { Join-Path $env:USERPROFILE "Desktop\botw" }
if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }
$outIpa = Join-Path $outDir "BotW_SlimShell_CN.ipa"

$secKey = Read-Host "请输入 BOTW_AES_KEY 解密口令（输入时不显示）" -AsSecureString
$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secKey)
try { $aesPass = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }

$csharp = @'
using System;
using System.IO;
using System.Security.Cryptography;
using System.Text;

public static class BotwShellDecryptor
{
    public static void DecryptFile(string inFile, string outFile, string password)
    {
        using (FileStream fsIn = new FileStream(inFile, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
        {
            if (fsIn.Length < 4 + 16 + 16 + 16 + 32) throw new InvalidDataException("Encrypted file too small");
            byte[] hdr = new byte[40];
            int got0 = 0;
            while (got0 < 40) { int r0 = fsIn.Read(hdr, got0, 40 - got0); if (r0 <= 0) break; got0 += r0; }
            int hdrLen; int saltOfs; int ivOfs;
            if (got0 >= 40 && hdr[0] == (byte)'N' && hdr[1] == (byte)'X' && hdr[2] == (byte)'E' && hdr[3] == (byte)'N'
                && hdr[4] == (byte)'C' && hdr[5] == (byte)'0' && hdr[6] == (byte)'0' && hdr[7] == (byte)'1')
            { hdrLen = 40; saltOfs = 8; ivOfs = 24; }
            else if (got0 >= 36 && hdr[0] == (byte)'N' && hdr[1] == (byte)'X' && hdr[2] == (byte)'E' && hdr[3] == (byte)'1')
            { hdrLen = 36; saltOfs = 4; ivOfs = 20; }
            else throw new InvalidDataException("Invalid magic header");
            byte[] salt = new byte[16];
            byte[] iv = new byte[16];
            Buffer.BlockCopy(hdr, saltOfs, salt, 0, 16);
            Buffer.BlockCopy(hdr, ivOfs, iv, 0, 16);

            byte[] derived;
            using (Rfc2898DeriveBytes kdf = new Rfc2898DeriveBytes(Encoding.UTF8.GetBytes(password), salt, 100000, HashAlgorithmName.SHA256))
            {
                derived = kdf.GetBytes(64);
            }
            byte[] aesKey = new byte[32];
            byte[] hmacKey = new byte[32];
            Buffer.BlockCopy(derived, 0, aesKey, 0, 32);
            Buffer.BlockCopy(derived, 32, hmacKey, 0, 32);

            long ctLen = fsIn.Length - hdrLen - 32;
            byte[] storedMac = new byte[32];
            fsIn.Position = fsIn.Length - 32;
            if (fsIn.Read(storedMac, 0, 32) != 32) throw new EndOfStreamException();

            fsIn.Position = 0;
            using (HMACSHA256 hmac = new HMACSHA256(hmacKey))
            {
                byte[] buf = new byte[4 * 1024 * 1024];
                long rem = fsIn.Length - 32;
                while (rem > 0)
                {
                    int want = (int)Math.Min(buf.Length, rem);
                    int r = fsIn.Read(buf, 0, want);
                    if (r <= 0) throw new EndOfStreamException();
                    hmac.TransformBlock(buf, 0, r, null, 0);
                    rem -= r;
                }
                hmac.TransformFinalBlock(new byte[0], 0, 0);
                byte[] calc = hmac.Hash;
                int diff = 0;
                for (int i = 0; i < 32; i++) diff |= (calc[i] ^ storedMac[i]);
                if (diff != 0) throw new CryptographicException("口令错误或文件已损坏 (HMAC mismatch)");
            }

            fsIn.Position = hdrLen;
            using (Aes aes = Aes.Create())
            {
                aes.KeySize = 256; aes.BlockSize = 128;
                aes.Mode = CipherMode.CBC; aes.Padding = PaddingMode.PKCS7;
                aes.Key = aesKey; aes.IV = iv;
                using (ICryptoTransform dec = aes.CreateDecryptor())
                using (FileStream fsOut = new FileStream(outFile, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20))
                {
                    byte[] inBuf = new byte[4 * 1024 * 1024];
                    byte[] outBuf = new byte[4 * 1024 * 1024 + 64];
                    long rem = ctLen;
                    while (rem > 0)
                    {
                        int want = (int)Math.Min(inBuf.Length, rem);
                        int got = 0;
                        while (got < want)
                        {
                            int r = fsIn.Read(inBuf, got, want - got);
                            if (r <= 0) throw new EndOfStreamException();
                            got += r;
                        }
                        rem -= got;
                        if (rem > 0)
                        {
                            int n = dec.TransformBlock(inBuf, 0, got, outBuf, 0);
                            if (n > 0) fsOut.Write(outBuf, 0, n);
                        }
                        else
                        {
                            byte[] tail = dec.TransformFinalBlock(inBuf, 0, got);
                            if (tail.Length > 0) fsOut.Write(tail, 0, tail.Length);
                        }
                    }
                }
            }
        }
    }
}
'@

if (-not ("BotwShellDecryptor" -as [type])) {
    Add-Type -TypeDefinition $csharp
}

Write-Host "[2/3] 正在校验并解密..." -ForegroundColor Yellow
[BotwShellDecryptor]::DecryptFile($encFile, $outIpa, $aesPass)
if ($tmpExtracted -and (Test-Path -LiteralPath $tmpExtracted)) { Remove-Item -LiteralPath $tmpExtracted -Force -ErrorAction SilentlyContinue }

$mb = [Math]::Round((Get-Item -LiteralPath $outIpa).Length / 1MB, 1)
Write-Host "[3/3] 完成！轻量外壳 IPA 已保存至: $outIpa ($mb MB)" -ForegroundColor Green
