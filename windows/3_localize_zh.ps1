#Requires -Version 5.1
<#
  BotW Upstream iOS IPA — 启动设置界面 & 游戏内菜单简体中文化脚本
  不修改 DmIOS 主程序、不破坏三个 dylib 插件、不重压缩 17GB RomFS（约 20 秒完成）
#>
$ErrorActionPreference = "Stop"

Write-Host ""
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  BotW iOS 新版启动器 & 游戏内菜单 简体中文化工具" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host ""

$candidates = @(
    "I:\botw\BotW_18PM_Upstream_60fps.ipa",
    (Join-Path $env:USERPROFILE "Desktop\botw\BotW_18PM_Upstream_60fps.ipa")
)

$ipaPath = $null
foreach ($c in $candidates) {
    if (Test-Path -LiteralPath $c) {
        $ipaPath = $c
        break
    }
}
if (-not $ipaPath) {
    $ans = Read-Host "请输入要汉化的新版 IPA 完整路径（例如 I:\botw\BotW_18PM_Upstream_60fps.ipa）"
    if ([string]::IsNullOrWhiteSpace($ans)) { $ipaPath = $candidates[0] } else { $ipaPath = $ans.Trim('"') }
}

if (-not (Test-Path -LiteralPath $ipaPath)) {
    throw "找不到 IPA 文件: $ipaPath"
}

$outDir = Split-Path -Parent $ipaPath
$baseName = [System.IO.Path]::GetFileNameWithoutExtension($ipaPath)
if ($baseName -like "*_CN") {
    $outIpa = Join-Path $outDir ($baseName + "_new.ipa")
} else {
    $outIpa = Join-Path $outDir ($baseName + "_CN.ipa")
}

Write-Host "[1/4] 输入 IPA : $ipaPath" -ForegroundColor Gray
Write-Host "      输出 IPA : $outIpa" -ForegroundColor Gray

# --- Inline C# Zip64 streaming patcher (zero recompression) ---
$csharpCode = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;

public static class BotwZhPatcher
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

    private static uint[] BuildCrcTable()
    {
        uint[] t = new uint[256];
        for (uint i = 0; i < 256; i++)
        {
            uint c = i;
            for (int k = 0; k < 8; k++)
                c = ((c & 1) != 0) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            t[i] = c;
        }
        return t;
    }

    private static readonly uint[] CrcTable = BuildCrcTable();

    private static uint ComputeCrc32(byte[] data)
    {
        uint c = 0xFFFFFFFFu;
        for (int i = 0; i < data.Length; i++)
            c = CrcTable[(c ^ data[i]) & 0xFF] ^ (c >> 8);
        return c ^ 0xFFFFFFFFu;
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
                br.ReadUInt16(); // verMade
                br.ReadUInt16(); // verNeed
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
                br.ReadUInt16(); // diskStart
                br.ReadUInt16(); // intAttr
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

    public static byte[] ReadEntryBytes(FileStream fs, CdEntry e)
    {
        fs.Position = (long)e.LocalHeaderOffset;
        byte[] lh = new byte[30];
        if (fs.Read(lh, 0, 30) != 30 || BitConverter.ToUInt32(lh, 0) != 0x04034B50u)
            throw new InvalidDataException("Bad local header for " + e.Name);
        ushort nl = BitConverter.ToUInt16(lh, 26);
        ushort el = BitConverter.ToUInt16(lh, 28);
        fs.Position = (long)e.LocalHeaderOffset + 30 + nl + el;

        byte[] comp = new byte[e.CompSize];
        int got = 0;
        while (got < comp.Length)
        {
            int r = fs.Read(comp, got, comp.Length - got);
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
        throw new NotSupportedException("Unsupported compression method " + e.Method + " for " + e.Name);
    }

    public static string ReadEntryText(string ipaPath, string entryName)
    {
        using (FileStream fs = new FileStream(ipaPath, FileMode.Open, FileAccess.Read, FileShare.Read))
        {
            List<CdEntry> entries = ReadCentralDirectory(fs);
            for (int i = 0; i < entries.Count; i++)
            {
                if (entries[i].Name == entryName)
                {
                    byte[] raw = ReadEntryBytes(fs, entries[i]);
                    return Encoding.UTF8.GetString(raw);
                }
            }
        }
        return null;
    }

    public static string FindAppPrefix(string ipaPath)
    {
        using (FileStream fs = new FileStream(ipaPath, FileMode.Open, FileAccess.Read, FileShare.Read))
        {
            List<CdEntry> entries = ReadCentralDirectory(fs);
            for (int i = 0; i < entries.Count; i++)
            {
                string n = entries[i].Name;
                if (n.StartsWith("Payload/") && n.EndsWith("/dm/launcher.json"))
                    return n.Substring(0, n.Length - "dm/launcher.json".Length);
            }
        }
        return null;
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

        public void WriteBytesEntry(string name, byte[] plainData, uint extAttr)
        {
            byte[] nameBytes = Encoding.UTF8.GetBytes(name);
            uint crc = ComputeCrc32(plainData);
            byte[] compData;
            ushort method;
            if (plainData.Length > 0)
            {
                using (MemoryStream ms = new MemoryStream())
                {
                    using (DeflateStream ds = new DeflateStream(ms, CompressionLevel.Optimal, true))
                        ds.Write(plainData, 0, plainData.Length);
                    compData = ms.ToArray();
                }
                if (compData.Length < plainData.Length) method = 8;
                else { compData = plainData; method = 0; }
            }
            else
            {
                compData = plainData;
                method = 0;
            }

            ulong lho = (ulong)_fs.Position;
            ulong compSize = (ulong)compData.Length;
            ulong uncompSize = (ulong)plainData.Length;
            bool needZ64 = (compSize >= 0xFFFFFFFFUL || uncompSize >= 0xFFFFFFFFUL);
            byte[] extra = needZ64 ? new byte[20] : new byte[0];
            if (needZ64)
            {
                WriteU16(extra, 0, 0x0001);
                WriteU16(extra, 2, 16);
                WriteU64(extra, 4, uncompSize);
                WriteU64(extra, 12, compSize);
            }

            byte[] lh = new byte[30];
            WriteU32(lh, 0, 0x04034B50u);
            WriteU16(lh, 4, (ushort)(needZ64 ? 45 : 20));
            WriteU16(lh, 6, 0x0800); // UTF-8
            WriteU16(lh, 8, method);
            WriteU16(lh, 10, 0);
            WriteU16(lh, 12, 0x5421);
            WriteU32(lh, 14, crc);
            WriteU32(lh, 18, needZ64 ? 0xFFFFFFFFu : (uint)compSize);
            WriteU32(lh, 22, needZ64 ? 0xFFFFFFFFu : (uint)uncompSize);
            WriteU16(lh, 26, (ushort)nameBytes.Length);
            WriteU16(lh, 28, (ushort)extra.Length);

            _fs.Write(lh, 0, lh.Length);
            _fs.Write(nameBytes, 0, nameBytes.Length);
            if (extra.Length > 0) _fs.Write(extra, 0, extra.Length);
            if (compData.Length > 0) _fs.Write(compData, 0, compData.Length);

            CdEntry e = new CdEntry();
            e.Name = name;
            e.Flags = 0x0800;
            e.Method = method;
            e.DosTime = 0;
            e.DosDate = 0x5421;
            e.Crc32 = crc;
            e.CompSize = compSize;
            e.UncompSize = uncompSize;
            e.ExtAttr = extAttr;
            e.LocalHeaderOffset = lho;
            _cd.Add(e);
        }

        public void CopyRawEntry(FileStream src, CdEntry e)
        {
            src.Position = (long)e.LocalHeaderOffset;
            byte[] srcLh = new byte[30];
            if (src.Read(srcLh, 0, 30) != 30 || BitConverter.ToUInt32(srcLh, 0) != 0x04034B50u)
                throw new InvalidDataException("Bad local header for " + e.Name);
            ushort srcNameLen = BitConverter.ToUInt16(srcLh, 26);
            ushort srcExtraLen = BitConverter.ToUInt16(srcLh, 28);
            long dataOffset = (long)e.LocalHeaderOffset + 30 + srcNameLen + srcExtraLen;

            byte[] nameBytes = Encoding.UTF8.GetBytes(e.Name);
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

            ushort flags = (ushort)(e.Flags & ~0x0008);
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
            ne.Name = e.Name;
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
                WriteU16(ch, 4, 0x032D); // Unix + 4.5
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

    public static int PatchIpa(string srcIpa, string dstIpa, Dictionary<string, byte[]> replacements)
    {
        HashSet<string> written = new HashSet<string>(StringComparer.Ordinal);
        int copied = 0;
        using (FileStream fs = new FileStream(srcIpa, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
        using (Zip64Writer zw = new Zip64Writer(dstIpa))
        {
            List<CdEntry> entries = ReadCentralDirectory(fs);
            for (int i = 0; i < entries.Count; i++)
            {
                CdEntry e = entries[i];
                byte[] rep;
                if (replacements.TryGetValue(e.Name, out rep))
                {
                    zw.WriteBytesEntry(e.Name, rep, e.ExtAttr != 0 ? e.ExtAttr : 0x81A40000u);
                    written.Add(e.Name);
                }
                else
                {
                    zw.CopyRawEntry(fs, e);
                }
                copied++;
                if ((copied % 15000) == 0)
                    Console.WriteLine("      已处理 " + copied + " / " + entries.Count + " 个文件...");
            }
            foreach (KeyValuePair<string, byte[]> kv in replacements)
            {
                if (!written.Contains(kv.Key))
                {
                    zw.WriteBytesEntry(kv.Key, kv.Value, 0x81A40000u);
                    copied++;
                }
            }
            zw.Finish();
        }
        return copied;
    }
}
'@

if (-not ("BotwZhPatcher" -as [type])) {
    Add-Type -TypeDefinition $csharpCode -ReferencedAssemblies @('System.IO.Compression', 'System.IO.Compression.FileSystem')
}

$appPrefix = [BotwZhPatcher]::FindAppPrefix($ipaPath)
if ([string]::IsNullOrEmpty($appPrefix)) {
    throw "未在 IPA 中找到 Payload/*.app/dm/launcher.json，请确认这是新版上游 IPA。"
}
Write-Host "[2/4] 找到 App 目录: $appPrefix" -ForegroundColor Gray

# --- Read and localize dm/launcher.json ---
$launcherEntry = $appPrefix + "dm/launcher.json"
$launcherRaw = [BotwZhPatcher]::ReadEntryText($ipaPath, $launcherEntry)
if ([string]::IsNullOrEmpty($launcherRaw)) {
    throw "无法读取 $launcherEntry"
}

$sectionMap = @{
    "Game"        = "游戏画面"
    "Controls"    = "操控与震动"
    "Performance" = "性能与管线"
}

$labelMap = @{
    "DM_FPS_TARGET"         = "帧率上限"
    "DM_DYNAMIC_RESOLUTION" = "动态分辨率"
    "DM_RENDER_SCALE"       = "渲染分辨率缩放"
    "DM_OPMODE"             = "主机模式"
    "DM_PRESENT_UPSCALE"    = "画面超分放大"
    "DM_UPSCALER"           = "游戏内置超分"
    "DM_HDR"                = "HDR 高动态范围"
    "DM_LANG"               = "游戏语言"
    "DM_PICTURE_FIT"        = "画面比例适配"
    "DM_ROTATION"           = "屏幕方向"
    "DM_SHOW_FPS"           = "显示帧率计数器"
    "DM_TOUCH_HAPTICS"      = "触控按键震动反馈"
    "DM_RUMBLE"             = "游戏手柄震动"
    "DM_RUMBLE_GAIN"        = "震动强度"
    "DM_RUMBLE_MIN"         = "最低震动阈值"
    "DM_PAD_PRESS_TO_JOIN"  = "按键加入玩家"
    "DM_SW2"                = "Switch 2 蓝牙手柄"
    "DM_SCREEN_ASPECT"      = "画面宽高比"
    "DM_PRESENT_SNAP"       = "帧缓冲平滑（Frame buffering）"
    "DM_PSO_MTL4"           = "Metal 4 管线缓存"
    "DM_PSO_PREBUILD"       = "启动前管线预编译"
    "DM_NVN_ENC_THREAD"     = "独立渲染编码线程"
    "DM_FPS_HOLD"           = "掉帧时保持节奏"
    "DM_METAL_HUD"          = "Metal 性能监控 HUD"
}

$noteMap = @{
    "DM_DYNAMIC_RESOLUTION" = "负载高时允许游戏自动降低分辨率；关闭则始终保持当前主机模式的完整分辨率。"
    "DM_PRESENT_UPSCALE"    = "MetalFX 会增加 GPU 耗时与发热，60 帧游玩推荐保持「标准」。"
    "DM_HDR"                = "在支持 HDR（EDR）的屏幕上呈现更亮画面，同时会增加功耗与发热。"
    "DM_PICTURE_FIT"        = "「填充」会裁剪 16:9 画面以铺满屏幕，边缘的血条、字幕或小地图可能被裁掉。"
    "DM_SW2"                = "通过蓝牙连接 Joy-Con 2 和 Pro 手柄 2：进游戏后长按配对键连接，首次使用会请求蓝牙权限。"
    "DM_SCREEN_ASPECT"      = "更高的画面比例会渲染更多像素，可能增加 GPU 负载与发热。"
    "DM_PRESENT_SNAP"       = "大幅提升 60 帧稳定性，最多增加约 1 帧显示延迟（推荐开启）。"
    "DM_PSO_MTL4"           = "启用 Metal 4 离线管线库以减少着色器卡顿，会占用更多内存（推荐开启）。"
    "DM_PSO_PREBUILD"       = "首次启动时会一次性预编译管线，可能等待几分钟。"
}

$optMap = @{
    "30 fps"                  = "30 帧"
    "40 fps"                  = "40 帧"
    "60 fps"                  = "60 帧"
    "120 fps"                 = "120 帧"
    "Docked"                  = "主机模式（Docked）"
    "Handheld"                = "掌机模式（Handheld）"
    "Standard"                = "标准（推荐）"
    "MetalFX"                 = "MetalFX 空间放大"
    "Game's own"              = "游戏默认"
    "Off"                     = "关闭"
    "BT.2446"                 = "BT.2446 映射"
    "Game's HDR"              = "游戏原生 HDR"
    "Fit"                     = "适应屏幕（不裁剪）"
    "Fill"                    = "铺满全屏（裁剪边缘）"
    "Automatic"               = "自动跟随"
    "Landscape"               = "横屏"
    "Portrait"                = "竖屏"
    "Match screen"            = "匹配屏幕"
    "16:9 (Switch)"           = "16:9（Switch 原生）"
    "iPhone Duo screen (1.43:1)" = "折叠屏（1.43:1）"
    "American English"        = "美式英语"
    "British English"         = "英式英语"
    "Japanese"                = "日语"
    "French"                  = "法语"
    "German"                  = "德语"
    "Latin American Spanish"  = "拉丁美洲西班牙语"
    "Spanish"                 = "西班牙语"
    "Italian"                 = "意大利语"
    "Dutch"                   = "荷兰语"
    "Canadian French"         = "加拿大法语"
    "Portuguese"              = "葡萄牙语"
    "Russian"                 = "俄语"
    "Korean"                  = "韩语"
    "Traditional Chinese"     = "繁体中文"
    "Simplified Chinese"      = "简体中文"
    "Brazilian Portuguese"    = "巴西葡萄牙语"
    "Polish"                  = "波兰语"
    "Thai"                    = "泰语"
}

$obj = $launcherRaw | ConvertFrom-Json
foreach ($s in $obj.settings) {
    if ($s.section -and $sectionMap.ContainsKey($s.section)) {
        $s.section = $sectionMap[$s.section]
    }
    if ($labelMap.ContainsKey($s.env)) {
        $s.label = $labelMap[$s.env]
    }
    if ($noteMap.ContainsKey($s.env)) {
        $s.note = $noteMap[$s.env]
    }
    if ($s.options) {
        foreach ($opt in $s.options) {
            if ($opt.Count -ge 2 -and $optMap.ContainsKey($opt[1])) {
                $opt[1] = $optMap[$opt[1]]
            }
        }
    }
}

$jsonEscaped = $obj | ConvertTo-Json -Depth 10
$launcherZh = [System.Text.RegularExpressions.Regex]::Replace(
    $jsonEscaped,
    '\\u([0-9a-fA-F]{4})',
    {
        param($m)
        $code = [Convert]::ToInt32($m.Groups[1].Value, 16)
        if ($code -ge 0x80) { [char]$code } else { $m.Value }
    }
)

# --- Prepare zh-Hans.lproj/Localizable.strings & InfoPlist.strings ---
$localizableStrings = @"
"Play" = "开始游戏";
"Version %@" = "版本 %@";
"Game" = "游戏";
"Reset to tested defaults" = "恢复推荐默认设置";
"Brings back all settings this game was tested with." = "将所有选项恢复为经过测试的推荐默认值。";
"Cloud saves" = "iCloud 云存档";
"Off" = "关闭";
"Choose a folder in iCloud Drive…" = "选择 iCloud 云盘文件夹…";
"Choose a different folder…" = "更换云存档文件夹…";
"Turn off cloud saves" = "关闭云存档";
"Choose a folder in iCloud Drive, and the same one in the Mac app's Cloud saves. The save comes in when the game starts and goes out after each save; a save that is replaced is kept in save-backups." = "在 iCloud 云盘中选择一个文件夹（与 Mac 版选择同一文件夹即可同步）。启动游戏时拉取存档，每次保存后上传；被覆盖的旧存档会备份在 save-backups 中。";
"Memory available" = "当前可用内存";
"Checking the cloud save…" = "正在检查云存档…";
"Play Without It" = "跳过云存档直接开始";
"Cancel" = "取消";
"Play This iPhone's Save" = "使用本机存档";
"Try Again" = "重试";
"Play Without Sending" = "仅游玩不上传";
"Update prewarm list" = "更新管线预热列表";
"Contribute prewarm lists automatically" = "自动上传管线预热记录";
"@

$infoPlistStrings = @"
"CFBundleDisplayName" = "塞尔达传说：旷野之息";
"@

# --- Update dm/env.txt for in-game menu Chinese labels ---
$envEntry = $appPrefix + "dm/env.txt"
$envRaw = [BotwZhPatcher]::ReadEntryText($ipaPath, $envEntry)
if ($null -eq $envRaw) { $envRaw = "" }
$envLines = ($envRaw -replace "`r`n", "`n" -replace "`r", "`n") -split "`n" | Where-Object { $_ -notmatch '^DM_GAME_MENU_TEXT=' }
$envLines += 'DM_GAME_MENU_TEXT=更多设置请在启动界面查看\n手柄布局\n触控\n已在 env.txt 中固定'
$envFinal = (($envLines | Where-Object { $_ -ne "" }) -join "`n") + "`n"

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$reps = New-Object 'System.Collections.Generic.Dictionary[string, byte[]]' ([System.StringComparer]::Ordinal)
$reps[$launcherEntry] = $utf8NoBom.GetBytes($launcherZh)
$reps[$envEntry] = $utf8NoBom.GetBytes($envFinal)
$reps[$appPrefix + "zh-Hans.lproj/Localizable.strings"] = $utf8NoBom.GetBytes($localizableStrings)
$reps[$appPrefix + "zh-Hans.lproj/InfoPlist.strings"] = $utf8NoBom.GetBytes($infoPlistStrings)

Write-Host "[3/4] 正在写入中文版 IPA（直接透传游戏资源，不重压缩）..." -ForegroundColor Yellow
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$total = [BotwZhPatcher]::PatchIpa($ipaPath, $outIpa, $reps)
$sw.Stop()

Write-Host "[4/4] 校验生成结果..." -ForegroundColor Gray
$checkLauncher = [BotwZhPatcher]::ReadEntryText($outIpa, $launcherEntry)
if ([string]::IsNullOrEmpty($checkLauncher) -or ($checkLauncher -notlike "*帧率上限*")) {
    throw "校验失败：输出 IPA 中的 dm/launcher.json 未包含中文条目。"
}
$sizeGB = [Math]::Round((Get-Item -LiteralPath $outIpa).Length / 1GB, 2)
Write-Host ""
Write-Host "完成！耗时 $([Math]::Round($sw.Elapsed.TotalSeconds, 1)) 秒，共写入 $total 个条目。" -ForegroundColor Green
Write-Host "输出文件: $outIpa ($sizeGB GB)" -ForegroundColor Green
Write-Host ""
Write-Host "下一步：用签名工具重新签名并覆盖安装（可继续注入新版三个 dylib，无需改动）。" -ForegroundColor Cyan
