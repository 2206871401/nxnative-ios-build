#Requires -Version 5.1
<#
  BotW 一键拆包脚本（无需重压缩 17GB RomFS，约 30 秒完成）：
  从你现有的 BotW_18PM_Upstream_60fps(_CN).ipa 中一次性生成两个文件：
    1) BotW_ResourcePack.zip    （~17 GB，直接导入 iPhone 轻量外壳 App 的外部资源包，包含 GameData/ 与 Shaders/）
    2) botw_shell_input.enc     （~35 MB，用 BOTW_AES_KEY 加密，供 GitHub Actions 云端 3 分钟编出轻量外壳 IPA）
#>
$ErrorActionPreference = "Stop"

Write-Host ""
Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host "  BotW 拆包工具：生成外部资源包 (.zip) + 轻量外壳云端编译输入 (.enc)" -ForegroundColor Cyan
Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host ""

$candidates = @(
    "I:\botw\BotW_18PM_Upstream_60fps_CN.ipa",
    "I:\botw\BotW_18PM_Upstream_60fps.ipa",
    (Join-Path $env:USERPROFILE "Desktop\botw\BotW_18PM_Upstream_60fps_CN.ipa"),
    (Join-Path $env:USERPROFILE "Desktop\botw\BotW_18PM_Upstream_60fps.ipa")
)

$ipaPath = $null
foreach ($c in $candidates) {
    if (Test-Path -LiteralPath $c) { $ipaPath = $c; break }
}
if (-not $ipaPath) {
    $ans = Read-Host "请输入你现有的新版 BotW IPA 完整路径（例如 I:\botw\BotW_18PM_Upstream_60fps.ipa）"
    if ([string]::IsNullOrWhiteSpace($ans)) { $ipaPath = $candidates[0] } else { $ipaPath = $ans.Trim('"') }
}
if (-not (Test-Path -LiteralPath $ipaPath)) {
    throw "找不到 IPA 文件: $ipaPath"
}

$outDir = Split-Path -Parent $ipaPath
$resPackZip = Join-Path $outDir "BotW_ResourcePack.zip"
$shellInputTmp = Join-Path $outDir "_botw_shell_input.tmp.zip"
$shellInputEnc = Join-Path $outDir "botw_shell_input.enc"
$tmpExe = Join-Path $outDir "_DmIOS.tmp.bin"

Write-Host "[1/4] 源 IPA         : $ipaPath" -ForegroundColor Gray
Write-Host "      输出外部资源包 : $resPackZip" -ForegroundColor Gray
Write-Host "      输出外壳输入包 : $shellInputEnc" -ForegroundColor Gray
Write-Host ""

$aesPass = $env:BOTW_AES_KEY
if ([string]::IsNullOrWhiteSpace($aesPass)) {
    $secKey = Read-Host "请输入你在 GitHub Secrets 里设置的 BOTW_AES_KEY 加密口令（输入时不显示）" -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secKey)
    try { $aesPass = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}
$aesPass = $aesPass.Trim()
if ([string]::IsNullOrWhiteSpace($aesPass)) { throw "加密口令不能为空！" }

$csharpCode = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;

public static class BotwShellSplitter
{
    public sealed class CdEntry
    {
        public string Name;
        public ushort Flags;
        public ushort Method;
        public ushort DosTime;
        public ushort DosDate;
        public uint Crc32;
        public ulong CompSize;
        public ulong UncompSize;
        public uint ExtAttr;
        public ulong LocalHeaderOffset;
    }

    private sealed class SectSlice
    {
        public long FileOffset;
        public long Size;
        public uint Flags;
    }

    private static uint Swap32(uint v)
    {
        return ((v & 0xFFu) << 24) | ((v & 0xFF00u) << 8) | ((v & 0xFF0000u) >> 8) | ((v & 0xFF000000u) >> 24);
    }

    private static ulong Swap64(ulong v)
    {
        return ((ulong)Swap32((uint)v) << 32) | Swap32((uint)(v >> 32));
    }

    private static string ReadAscii16(byte[] b, int off)
    {
        int len = 0;
        while (len < 16 && b[off + len] != 0) len++;
        return Encoding.ASCII.GetString(b, off, len);
    }

    public static List<CdEntry> ReadCentralDirectory(FileStream fs)
    {
        long len = fs.Length;
        int scanLen = (int)Math.Min(len, 65557L);
        byte[] tail = new byte[scanLen];
        fs.Position = len - scanLen;
        int got = 0;
        while (got < scanLen)
        {
            int r = fs.Read(tail, got, scanLen - got);
            if (r <= 0) break;
            got += r;
        }
        int eocdPos = -1;
        for (int i = got - 22; i >= 0; i--)
        {
            if (tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06)
            {
                eocdPos = i;
                break;
            }
        }
        if (eocdPos < 0) throw new InvalidDataException("ZIP EOCD not found");

        ulong totalEntries = BitConverter.ToUInt16(tail, eocdPos + 10);
        ulong cdSize = BitConverter.ToUInt32(tail, eocdPos + 12);
        ulong cdOffset = BitConverter.ToUInt32(tail, eocdPos + 16);

        if (eocdPos >= 20 &&
            tail[eocdPos - 20] == 0x50 && tail[eocdPos - 19] == 0x4B &&
            tail[eocdPos - 18] == 0x06 && tail[eocdPos - 17] == 0x07)
        {
            ulong z64Off = BitConverter.ToUInt64(tail, eocdPos - 12);
            fs.Position = (long)z64Off;
            byte[] z64 = new byte[56];
            if (fs.Read(z64, 0, 56) != 56 || BitConverter.ToUInt32(z64, 0) != 0x06064B50u)
                throw new InvalidDataException("Invalid Zip64 EOCD");
            totalEntries = BitConverter.ToUInt64(z64, 32);
            cdSize = BitConverter.ToUInt64(z64, 40);
            cdOffset = BitConverter.ToUInt64(z64, 48);
        }

        List<CdEntry> list = new List<CdEntry>((int)Math.Min(totalEntries, 200000UL));
        fs.Position = (long)cdOffset;
        using (BinaryReader br = new BinaryReader(fs, Encoding.UTF8, true))
        {
            for (ulong i = 0; i < totalEntries; i++)
            {
                if (br.ReadUInt32() != 0x02014B50u) throw new InvalidDataException("Bad CD entry signature");
                br.ReadUInt16();
                br.ReadUInt16();
                ushort flags = br.ReadUInt16();
                ushort method = br.ReadUInt16();
                ushort dtime = br.ReadUInt16();
                ushort ddate = br.ReadUInt16();
                uint crc = br.ReadUInt32();
                ulong comp = br.ReadUInt32();
                ulong uncomp = br.ReadUInt32();
                ushort nameLen = br.ReadUInt16();
                ushort extraLen = br.ReadUInt16();
                ushort commentLen = br.ReadUInt16();
                br.ReadUInt16();
                br.ReadUInt16();
                uint extAttr = br.ReadUInt32();
                ulong lho = br.ReadUInt32();

                byte[] nameBytes = br.ReadBytes(nameLen);
                byte[] extra = br.ReadBytes(extraLen);
                if (commentLen > 0) br.ReadBytes(commentLen);

                int ep = 0;
                while (ep + 4 <= extra.Length)
                {
                    ushort eid = BitConverter.ToUInt16(extra, ep);
                    ushort esz = BitConverter.ToUInt16(extra, ep + 2);
                    ep += 4;
                    if (eid == 0x0001 && ep + esz <= extra.Length)
                    {
                        int p = ep;
                        if (uncomp == 0xFFFFFFFFUL && p + 8 <= ep + esz) { uncomp = BitConverter.ToUInt64(extra, p); p += 8; }
                        if (comp == 0xFFFFFFFFUL && p + 8 <= ep + esz) { comp = BitConverter.ToUInt64(extra, p); p += 8; }
                        if (lho == 0xFFFFFFFFUL && p + 8 <= ep + esz) { lho = BitConverter.ToUInt64(extra, p); p += 8; }
                    }
                    ep += esz;
                }

                CdEntry e = new CdEntry();
                e.Name = Encoding.UTF8.GetString(nameBytes);
                e.Flags = flags;
                e.Method = method;
                e.DosTime = dtime;
                e.DosDate = ddate;
                e.Crc32 = crc;
                e.CompSize = comp;
                e.UncompSize = uncomp;
                e.ExtAttr = extAttr;
                e.LocalHeaderOffset = lho;
                list.Add(e);
            }
        }
        return list;
    }

    private static void ExtractEntryToFile(FileStream src, CdEntry e, string outPath)
    {
        src.Position = (long)e.LocalHeaderOffset;
        byte[] lh = new byte[30];
        if (src.Read(lh, 0, 30) != 30 || BitConverter.ToUInt32(lh, 0) != 0x04034B50u)
            throw new InvalidDataException("Bad LH: " + e.Name);
        ushort nl = BitConverter.ToUInt16(lh, 26);
        ushort el = BitConverter.ToUInt16(lh, 28);
        src.Position = (long)e.LocalHeaderOffset + 30 + nl + el;

        byte[] comp = new byte[e.CompSize];
        int got = 0;
        while (got < comp.Length)
        {
            int r = src.Read(comp, got, comp.Length - got);
            if (r <= 0) throw new EndOfStreamException();
            got += r;
        }
        using (FileStream dst = new FileStream(outPath, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20))
        {
            if (e.Method == 0)
            {
                dst.Write(comp, 0, comp.Length);
            }
            else if (e.Method == 8)
            {
                using (MemoryStream ms = new MemoryStream(comp))
                using (DeflateStream ds = new DeflateStream(ms, CompressionMode.Decompress))
                {
                    ds.CopyTo(dst, 1 << 20);
                }
            }
            else throw new NotSupportedException("Unsupported method " + e.Method);
        }
    }

    private static byte[] ExtractEntryBytes(FileStream src, CdEntry e)
    {
        src.Position = (long)e.LocalHeaderOffset;
        byte[] lh = new byte[30];
        if (src.Read(lh, 0, 30) != 30 || BitConverter.ToUInt32(lh, 0) != 0x04034B50u)
            throw new InvalidDataException("Bad LH: " + e.Name);
        ushort nl = BitConverter.ToUInt16(lh, 26);
        ushort el = BitConverter.ToUInt16(lh, 28);
        src.Position = (long)e.LocalHeaderOffset + 30 + nl + el;

        byte[] comp = new byte[e.CompSize];
        int got = 0;
        while (got < comp.Length)
        {
            int r = src.Read(comp, got, comp.Length - got);
            if (r <= 0) throw new EndOfStreamException();
            got += r;
        }
        if (e.Method == 0) return comp;
        if (e.Method == 8)
        {
            using (MemoryStream msIn = new MemoryStream(comp))
            using (DeflateStream ds = new DeflateStream(msIn, CompressionMode.Decompress))
            using (MemoryStream msOut = new MemoryStream())
            {
                ds.CopyTo(msOut);
                return msOut.ToArray();
            }
        }
        throw new NotSupportedException("Unsupported method " + e.Method);
    }

    private static Dictionary<string, SectSlice> ParseMachOSections(string filePath)
    {
        using (FileStream fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.Read))
        using (BinaryReader br = new BinaryReader(fs))
        {
            uint magic = br.ReadUInt32();
            long sliceOff = 0;
            if (magic == 0xBEBAFECA || magic == 0xCAFEBABE)
            {
                bool be = (magic == 0xBEBAFECA);
                uint nfat = br.ReadUInt32();
                if (be) nfat = Swap32(nfat);
                for (uint i = 0; i < nfat; i++)
                {
                    uint cpu = br.ReadUInt32(); br.ReadUInt32(); uint off = br.ReadUInt32(); br.ReadUInt32(); br.ReadUInt32();
                    if (be) { cpu = Swap32(cpu); off = Swap32(off); }
                    if (cpu == 0x0100000Cu) { sliceOff = off; break; }
                }
                fs.Position = sliceOff;
                magic = br.ReadUInt32();
            }
            if (magic != 0xFEEDFACFu) throw new InvalidDataException("DmIOS is not 64-bit Mach-O");
            br.ReadUInt32(); br.ReadUInt32(); br.ReadUInt32();
            uint ncmds = br.ReadUInt32();
            uint sizeofcmds = br.ReadUInt32();
            br.ReadUInt32(); br.ReadUInt32();
            byte[] cmds = br.ReadBytes((int)sizeofcmds);
            Dictionary<string, SectSlice> map = new Dictionary<string, SectSlice>(StringComparer.Ordinal);
            int pos = 0;
            for (uint c = 0; c < ncmds && pos + 8 <= cmds.Length; c++)
            {
                uint cmd = BitConverter.ToUInt32(cmds, pos);
                uint cmdsize = BitConverter.ToUInt32(cmds, pos + 4);
                if (cmdsize < 8 || pos + cmdsize > cmds.Length) break;
                if (cmd == 0x19u && cmdsize >= 72)
                {
                    uint nsects = BitConverter.ToUInt32(cmds, pos + 64);
                    int spos = pos + 72;
                    for (uint s = 0; s < nsects && spos + 80 <= pos + cmdsize; s++, spos += 80)
                    {
                        string sectname = ReadAscii16(cmds, spos);
                        string segname = ReadAscii16(cmds, spos + 16);
                        ulong sz = BitConverter.ToUInt64(cmds, spos + 40);
                        uint foff = BitConverter.ToUInt32(cmds, spos + 48);
                        uint sflags = BitConverter.ToUInt32(cmds, spos + 64);
                        SectSlice sl = new SectSlice();
                        sl.FileOffset = sliceOff + foff;
                        sl.Size = (long)sz;
                        sl.Flags = sflags;
                        map[segname + "," + sectname] = sl;
                    }
                }
                pos += (int)cmdsize;
            }
            return map;
        }
    }

    private sealed class Zip64Writer : IDisposable
    {
        private readonly FileStream _fs;
        private readonly List<CdEntry> _cd = new List<CdEntry>();
        private readonly byte[] _buf = new byte[4 * 1024 * 1024];

        public Zip64Writer(string path)
        {
            _fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20);
        }

        public void CopyRawRenamed(FileStream src, CdEntry e, string newName)
        {
            src.Position = (long)e.LocalHeaderOffset;
            byte[] srcLh = new byte[30];
            if (src.Read(srcLh, 0, 30) != 30 || BitConverter.ToUInt32(srcLh, 0) != 0x04034B50u)
                throw new InvalidDataException("Bad local header for " + e.Name);
            ushort srcNameLen = BitConverter.ToUInt16(srcLh, 26);
            ushort srcExtraLen = BitConverter.ToUInt16(srcLh, 28);
            long dataOffset = (long)e.LocalHeaderOffset + 30 + srcNameLen + srcExtraLen;

            byte[] nameBytes = Encoding.UTF8.GetBytes(newName);
            ulong lho = (ulong)_fs.Position;
            bool needZ64 = (e.CompSize >= 0xFFFFFFFFUL || e.UncompSize >= 0xFFFFFFFFUL);
            byte[] extra = needZ64 ? new byte[20] : new byte[0];
            if (needZ64)
            {
                WriteU16(extra, 0, 0x0001);
                WriteU16(extra, 2, 16);
                WriteU64(extra, 4, e.UncompSize);
                WriteU64(extra, 12, e.CompSize);
            }

            ushort flags = (ushort)((e.Flags & ~0x0008) | 0x0800);
            byte[] lh = new byte[30];
            WriteU32(lh, 0, 0x04034B50u);
            WriteU16(lh, 4, (ushort)(needZ64 ? 45 : 20));
            WriteU16(lh, 6, flags);
            WriteU16(lh, 8, e.Method);
            WriteU16(lh, 10, e.DosTime);
            WriteU16(lh, 12, e.DosDate);
            WriteU32(lh, 14, e.Crc32);
            WriteU32(lh, 18, needZ64 ? 0xFFFFFFFFu : (uint)e.CompSize);
            WriteU32(lh, 22, needZ64 ? 0xFFFFFFFFu : (uint)e.UncompSize);
            WriteU16(lh, 26, (ushort)nameBytes.Length);
            WriteU16(lh, 28, (ushort)extra.Length);

            _fs.Write(lh, 0, lh.Length);
            _fs.Write(nameBytes, 0, nameBytes.Length);
            if (extra.Length > 0) _fs.Write(extra, 0, extra.Length);

            src.Position = dataOffset;
            ulong rem = e.CompSize;
            while (rem > 0)
            {
                int want = (int)Math.Min((ulong)_buf.Length, rem);
                int r = src.Read(_buf, 0, want);
                if (r <= 0) throw new EndOfStreamException();
                _fs.Write(_buf, 0, r);
                rem -= (ulong)r;
            }

            CdEntry ne = new CdEntry();
            ne.Name = newName;
            ne.Flags = flags;
            ne.Method = e.Method;
            ne.DosTime = e.DosTime;
            ne.DosDate = e.DosDate;
            ne.Crc32 = e.Crc32;
            ne.CompSize = e.CompSize;
            ne.UncompSize = e.UncompSize;
            ne.ExtAttr = e.ExtAttr;
            ne.LocalHeaderOffset = lho;
            _cd.Add(ne);
        }

        public void Finish()
        {
            ulong cdOffset = (ulong)_fs.Position;
            for (int i = 0; i < _cd.Count; i++)
            {
                CdEntry e = _cd[i];
                byte[] nameBytes = Encoding.UTF8.GetBytes(e.Name);
                bool zUncomp = e.UncompSize >= 0xFFFFFFFFUL;
                bool zComp = e.CompSize >= 0xFFFFFFFFUL;
                bool zLho = e.LocalHeaderOffset >= 0xFFFFFFFFUL;
                int zFields = (zUncomp ? 8 : 0) + (zComp ? 8 : 0) + (zLho ? 8 : 0);
                byte[] extra = (zFields > 0) ? new byte[4 + zFields] : new byte[0];
                if (zFields > 0)
                {
                    WriteU16(extra, 0, 0x0001);
                    WriteU16(extra, 2, (ushort)zFields);
                    int p = 4;
                    if (zUncomp) { WriteU64(extra, p, e.UncompSize); p += 8; }
                    if (zComp) { WriteU64(extra, p, e.CompSize); p += 8; }
                    if (zLho) { WriteU64(extra, p, e.LocalHeaderOffset); p += 8; }
                }
                byte[] ch = new byte[46];
                WriteU32(ch, 0, 0x02014B50u);
                WriteU16(ch, 4, 0x032D);
                WriteU16(ch, 6, (ushort)((zFields > 0) ? 45 : 20));
                WriteU16(ch, 8, e.Flags);
                WriteU16(ch, 10, e.Method);
                WriteU16(ch, 12, e.DosTime);
                WriteU16(ch, 14, e.DosDate);
                WriteU32(ch, 16, e.Crc32);
                WriteU32(ch, 20, zComp ? 0xFFFFFFFFu : (uint)e.CompSize);
                WriteU32(ch, 24, zUncomp ? 0xFFFFFFFFu : (uint)e.UncompSize);
                WriteU16(ch, 28, (ushort)nameBytes.Length);
                WriteU16(ch, 30, (ushort)extra.Length);
                WriteU16(ch, 32, 0);
                WriteU16(ch, 34, 0);
                WriteU16(ch, 36, 0);
                WriteU32(ch, 38, e.ExtAttr);
                WriteU32(ch, 42, zLho ? 0xFFFFFFFFu : (uint)e.LocalHeaderOffset);
                _fs.Write(ch, 0, ch.Length);
                _fs.Write(nameBytes, 0, nameBytes.Length);
                if (extra.Length > 0) _fs.Write(extra, 0, extra.Length);
            }

            ulong cdSize = (ulong)_fs.Position - cdOffset;
            ulong count = (ulong)_cd.Count;
            bool needZ64 = (count >= 0xFFFFUL || cdSize >= 0xFFFFFFFFUL || cdOffset >= 0xFFFFFFFFUL);
            if (needZ64)
            {
                ulong z64Off = (ulong)_fs.Position;
                byte[] z64 = new byte[56];
                WriteU32(z64, 0, 0x06064B50u);
                WriteU64(z64, 4, 44);
                WriteU16(z64, 12, 0x032D);
                WriteU16(z64, 14, 45);
                WriteU32(z64, 16, 0);
                WriteU32(z64, 20, 0);
                WriteU64(z64, 24, count);
                WriteU64(z64, 32, count);
                WriteU64(z64, 40, cdSize);
                WriteU64(z64, 48, cdOffset);
                _fs.Write(z64, 0, z64.Length);

                byte[] loc = new byte[20];
                WriteU32(loc, 0, 0x07064B50u);
                WriteU32(loc, 4, 0);
                WriteU64(loc, 8, z64Off);
                WriteU32(loc, 16, 1);
                _fs.Write(loc, 0, loc.Length);
            }

            byte[] eocd = new byte[22];
            WriteU32(eocd, 0, 0x06054B50u);
            WriteU16(eocd, 4, 0);
            WriteU16(eocd, 6, 0);
            WriteU16(eocd, 8, (ushort)(count >= 0xFFFFUL ? 0xFFFF : count));
            WriteU16(eocd, 10, (ushort)(count >= 0xFFFFUL ? 0xFFFF : count));
            WriteU32(eocd, 12, (cdSize >= 0xFFFFFFFFUL) ? 0xFFFFFFFFu : (uint)cdSize);
            WriteU32(eocd, 16, (cdOffset >= 0xFFFFFFFFUL) ? 0xFFFFFFFFu : (uint)cdOffset);
            WriteU16(eocd, 20, 0);
            _fs.Write(eocd, 0, eocd.Length);
            _fs.Flush();
        }

        public void Dispose() { _fs.Dispose(); }

        private static void WriteU16(byte[] b, int o, ushort v) { b[o] = (byte)v; b[o + 1] = (byte)(v >> 8); }
        private static void WriteU32(byte[] b, int o, uint v) { b[o] = (byte)v; b[o + 1] = (byte)(v >> 8); b[o + 2] = (byte)(v >> 16); b[o + 3] = (byte)(v >> 24); }
        private static void WriteU64(byte[] b, int o, ulong v) { for (int i = 0; i < 8; i++) b[o + i] = (byte)(v >> (8 * i)); }
    }

    public static void EncryptFile(string inFile, string outFile, string password)
    {
        byte[] magic = Encoding.ASCII.GetBytes("NXENC001");
        byte[] salt = new byte[16];
        byte[] iv = new byte[16];
        using (RNGCryptoServiceProvider rng = new RNGCryptoServiceProvider())
        {
            rng.GetBytes(salt);
            rng.GetBytes(iv);
        }
        byte[] derived;
        using (Rfc2898DeriveBytes kdf = new Rfc2898DeriveBytes(Encoding.UTF8.GetBytes(password.Trim()), salt, 100000, HashAlgorithmName.SHA256))
        {
            derived = kdf.GetBytes(64);
        }
        byte[] aesKey = new byte[32];
        byte[] hmacKey = new byte[32];
        Buffer.BlockCopy(derived, 0, aesKey, 0, 32);
        Buffer.BlockCopy(derived, 32, hmacKey, 0, 32);

        using (Aes aes = Aes.Create())
        using (HMACSHA256 hmac = new HMACSHA256(hmacKey))
        {
            aes.KeySize = 256;
            aes.BlockSize = 128;
            aes.Mode = CipherMode.CBC;
            aes.Padding = PaddingMode.PKCS7;
            aes.Key = aesKey;
            aes.IV = iv;

            using (ICryptoTransform enc = aes.CreateEncryptor())
            using (FileStream fsIn = new FileStream(inFile, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
            using (FileStream fsOut = new FileStream(outFile, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20))
            {
                fsOut.Write(magic, 0, magic.Length);
                fsOut.Write(salt, 0, 16);
                fsOut.Write(iv, 0, 16);
                hmac.TransformBlock(magic, 0, magic.Length, null, 0);
                hmac.TransformBlock(salt, 0, 16, null, 0);
                hmac.TransformBlock(iv, 0, 16, null, 0);

                byte[] inBuf = new byte[4 * 1024 * 1024];
                byte[] outBuf = new byte[4 * 1024 * 1024 + 64];
                byte[] carry = new byte[16];
                int carryLen = 0;

                while (true)
                {
                    if (carryLen > 0) Buffer.BlockCopy(carry, 0, inBuf, 0, carryLen);
                    int r = fsIn.Read(inBuf, carryLen, inBuf.Length - carryLen);
                    if (r <= 0) break;
                    int total = carryLen + r;
                    int whole = (total / 16) * 16;
                    carryLen = total - whole;
                    if (carryLen > 0) Buffer.BlockCopy(inBuf, whole, carry, 0, carryLen);
                    if (whole > 0)
                    {
                        int n = enc.TransformBlock(inBuf, 0, whole, outBuf, 0);
                        if (n > 0)
                        {
                            fsOut.Write(outBuf, 0, n);
                            hmac.TransformBlock(outBuf, 0, n, null, 0);
                        }
                    }
                }
                byte[] tail = enc.TransformFinalBlock(carry, 0, carryLen);
                if (tail.Length > 0)
                {
                    fsOut.Write(tail, 0, tail.Length);
                    hmac.TransformBlock(tail, 0, tail.Length, null, 0);
                }
                hmac.TransformFinalBlock(new byte[0], 0, 0);
                byte[] mac = hmac.Hash;
                fsOut.Write(mac, 0, 32);
                fsOut.Flush();
            }
        }
    }

    public static void SplitIpa(string srcIpa, string outResPackZip, string outShellZip, string tmpExePath)
    {
        using (FileStream fs = new FileStream(srcIpa, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
        {
            List<CdEntry> entries = ReadCentralDirectory(fs);
            string appPrefix = null;
            CdEntry exeEntry = null;
            for (int i = 0; i < entries.Count; i++)
            {
                string n = entries[i].Name;
                if (appPrefix == null && n.StartsWith("Payload/") && n.EndsWith("/DmIOS"))
                {
                    appPrefix = n.Substring(0, n.Length - "DmIOS".Length);
                    exeEntry = entries[i];
                }
            }
            if (appPrefix == null || exeEntry == null)
                throw new InvalidOperationException("未在 IPA 中找到 Payload/DmIOS.app/DmIOS！");

            Console.WriteLine("[2/4] 正在提取外部资源包 (GameData/ + Shaders/)，零重压缩透传...");
            int resCount = 0;
            using (Zip64Writer rw = new Zip64Writer(outResPackZip))
            {
                for (int i = 0; i < entries.Count; i++)
                {
                    CdEntry e = entries[i];
                    if (!e.Name.StartsWith(appPrefix, StringComparison.Ordinal)) continue;
                    string rel = e.Name.Substring(appPrefix.Length);
                    string target = null;
                    if (rel.StartsWith("romfs/", StringComparison.Ordinal) || rel == "romfs.img" || rel.StartsWith("aoc/", StringComparison.Ordinal))
                        target = "GameData/" + rel;
                    else if (rel.StartsWith("msl/", StringComparison.Ordinal) || rel.StartsWith("pso/", StringComparison.Ordinal))
                        target = "Shaders/" + rel;
                    if (target != null && !target.EndsWith("/"))
                    {
                        rw.CopyRawRenamed(fs, e, target);
                        resCount++;
                        if ((resCount % 15000) == 0)
                            Console.WriteLine("      已写入资源文件 " + resCount + " 个...");
                    }
                }
                rw.Finish();
            }
            Console.WriteLine("      外部资源包完成：共 " + resCount + " 个文件。");

            Console.WriteLine("[3/4] 正在提取轻量外壳编译输入 (patched/ + dm/ 表)...");
            ExtractEntryToFile(fs, exeEntry, tmpExePath);
            Dictionary<string, SectSlice> sects = ParseMachOSections(tmpExePath);
            string tag = sects.ContainsKey("__TEXT,__dmmainx0") ? "" : (sects.ContainsKey("__TEXT,__dmp0mainx0") ? "p0" : null);
            if (tag == null) throw new InvalidOperationException("DmIOS 中未找到嵌入模块段 (__dmmainx0)！");

            if (File.Exists(outShellZip)) File.Delete(outShellZip);
            using (FileStream zfs = new FileStream(outShellZip, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20))
            using (ZipArchive zip = new ZipArchive(zfs, ZipArchiveMode.Create, false))
            {
                string[] mods = new string[] { "main", "subsdk0", "sdk" };
                using (FileStream mfs = new FileStream(tmpExePath, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
                {
                    byte[] copyBuf = new byte[4 * 1024 * 1024];
                    for (int mIdx = 0; mIdx < mods.Length; mIdx++)
                    {
                        string mod = mods[mIdx];
                        string k0 = "__TEXT,__dm" + tag + mod + "x0";
                        string kw = "__DM" + tag + mod + "W,__img";
                        string k1 = "__TEXT,__dm" + tag + mod + "x1";
                        string k2 = "__TEXT,__dm" + tag + mod + "x2";
                        if (!sects.ContainsKey(k0) || !sects.ContainsKey(kw) || !sects.ContainsKey(k1))
                            throw new InvalidOperationException("缺少模块段: " + mod);
                        List<SectSlice> parts = new List<SectSlice> { sects[k0], sects[kw], sects[k1] };
                        if (sects.ContainsKey(k2)) parts.Add(sects[k2]);

                        ZipArchiveEntry binEnt = zip.CreateEntry("patched/" + mod + ".patched.bin", CompressionLevel.Fastest);
                        using (Stream dst = binEnt.Open())
                        {
                            for (int pIdx = 0; pIdx < parts.Count; pIdx++)
                            {
                                SectSlice sl = parts[pIdx];
                                if ((sl.Flags & 0xFFu) == 1u)
                                {
                                    Array.Clear(copyBuf, 0, copyBuf.Length);
                                    long remZ = sl.Size;
                                    while (remZ > 0)
                                    {
                                        int w = (int)Math.Min(copyBuf.Length, remZ);
                                        dst.Write(copyBuf, 0, w);
                                        remZ -= w;
                                    }
                                }
                                else
                                {
                                    mfs.Position = sl.FileOffset;
                                    long rem = sl.Size;
                                    while (rem > 0)
                                    {
                                        int r = mfs.Read(copyBuf, 0, (int)Math.Min(copyBuf.Length, rem));
                                        if (r <= 0) throw new EndOfStreamException();
                                        dst.Write(copyBuf, 0, r);
                                        rem -= r;
                                    }
                                }
                            }
                        }
                    }
                }

                // Copy dm/*.tsv, dm/control.nacp, Info.plist, and icon from IPA
                HashSet<string> keepDm = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
                {
                    "main.fixups.tsv", "main.gates.tsv", "main.cuts.tsv", "main.obs.tsv",
                    "subsdk0.fixups.tsv", "subsdk0.gates.tsv", "subsdk0.cuts.tsv", "subsdk0.obs.tsv",
                    "sdk.fixups.tsv", "sdk.gates.tsv", "sdk.cuts.tsv", "sdk.obs.tsv",
                    "shader_map.tsv", "c1_full.tsv", "cb_extent.tsv",
                    "shader_pairs.tsv", "pso_pairs.tsv", "pso_manifest.tsv.gz", "pso_manifest.tsv",
                    "control.nacp"
                };

                for (int i = 0; i < entries.Count; i++)
                {
                    CdEntry e = entries[i];
                    if (!e.Name.StartsWith(appPrefix, StringComparison.Ordinal)) continue;
                    string rel = e.Name.Substring(appPrefix.Length);
                    if (rel.StartsWith("dm/", StringComparison.Ordinal))
                    {
                        string fname = rel.Substring(3);
                        if (keepDm.Contains(fname))
                        {
                            byte[] raw = ExtractEntryBytes(fs, e);
                            string dstName = (fname.EndsWith(".fixups.tsv") || fname.EndsWith(".gates.tsv") || fname.EndsWith(".cuts.tsv") || fname.EndsWith(".obs.tsv"))
                                ? ("patched/" + fname)
                                : ("dm/" + fname);
                            ZipArchiveEntry ze = zip.CreateEntry(dstName, CompressionLevel.Fastest);
                            using (Stream ds = ze.Open()) ds.Write(raw, 0, raw.Length);
                        }
                    }
                    else if (rel == "Info.plist" || rel.StartsWith("AppIcon", StringComparison.OrdinalIgnoreCase) && rel.EndsWith(".png", StringComparison.OrdinalIgnoreCase))
                    {
                        byte[] raw = ExtractEntryBytes(fs, e);
                        string dstName = rel == "Info.plist" ? "Info.plist" : "AppIcon.png";
                        ZipArchiveEntry ze = zip.CreateEntry(dstName, CompressionLevel.Fastest);
                        using (Stream ds = ze.Open()) ds.Write(raw, 0, raw.Length);
                    }
                }
            }
            if (File.Exists(tmpExePath)) File.Delete(tmpExePath);
        }
    }
}
'@

if (-not ("BotwShellSplitter" -as [type])) {
    Add-Type -TypeDefinition $csharpCode -ReferencedAssemblies @('System.IO.Compression', 'System.IO.Compression.FileSystem')
}

$sw = [System.Diagnostics.Stopwatch]::StartNew()
[BotwShellSplitter]::SplitIpa($ipaPath, $resPackZip, $shellInputTmp, $tmpExe)
Write-Host "[4/4] 正在加密 botw_shell_input.enc..." -ForegroundColor Yellow
[BotwShellSplitter]::EncryptFile($shellInputTmp, $shellInputEnc, $aesPass)
Remove-Item -LiteralPath $shellInputTmp -Force -ErrorAction SilentlyContinue
$sw.Stop()

$resGB = [Math]::Round((Get-Item -LiteralPath $resPackZip).Length / 1GB, 2)
$encMB = [Math]::Round((Get-Item -LiteralPath $shellInputEnc).Length / 1MB, 1)

Write-Host ""
Write-Host "拆包完成！耗时 $([Math]::Round($sw.Elapsed.TotalSeconds, 1)) 秒。" -ForegroundColor Green
Write-Host "1) 外部明文资源包（母版留底）       : $resPackZip ($resGB GB)" -ForegroundColor Green
Write-Host "2) 云端外壳编译输入包（仅 $encMB MB） : $shellInputEnc" -ForegroundColor Green

$encScript = Join-Path $PSScriptRoot "6_encrypt_resource_pack.ps1"
if (-not [string]::IsNullOrWhiteSpace($env:BOTW_PACK_KEY) -and (Test-Path -LiteralPath $encScript)) {
    Write-Host ""
    Write-Host "检测到环境变量 BOTW_PACK_KEY，自动继续生成中级加固加密资源包..." -ForegroundColor Cyan
    $env:BOTW_INPUT_ZIP = $resPackZip
    $env:BOTW_OUTPUT_ZIP = (Join-Path $outDir "BotW_ResourcePack_Enc.zip")
    & $encScript
} else {
    Write-Host ""
    Write-Host "下一步（中级加固模式）：" -ForegroundColor Cyan
    Write-Host "  1) 运行 .\windows\6_encrypt_resource_pack.ps1 将 BotW_ResourcePack.zip 加密为 BotW_ResourcePack_Enc.zip" -ForegroundColor Gray
    Write-Host "  2) 将 botw_shell_input.enc 上传到仓库 Release (标签名 shell-input-v1)，并触发 Build BotW Slim Shell IPA。" -ForegroundColor Gray
}
