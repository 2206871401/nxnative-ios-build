#Requires -Version 5.1
<#
  BotW 资源包加密转换脚本（直接把现有 BotW_ResourcePack.zip 转为 DMENCFS1 加密版）：
    输入：现有的 BotW_ResourcePack.zip（支持松散 romfs/、aoc/<N>/ 或明文 DMROMFS1 .img）
    输出：BotW_ResourcePack_Enc.zip（所有 RomFS / AOC / MSL 均为 ChaCha20 加密的 DMENCFS1 .img，PSO 透传）
    特点：
      - 无需重新解压/不需要旧完整 IPA
      - 零大临时文件、低内存单遍流式加密写入 ZIP64（17GB 约 40-90 秒）
      - 写完自动用同一密钥反解验证全部 .img 头部与索引完整性
#>
$ErrorActionPreference = "Stop"

Write-Host ""
Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host "  BotW 资源包中级加固加密工具 (DMENCFS1 + ChaCha20)" -ForegroundColor Cyan
Write-Host "==================================================================" -ForegroundColor Cyan
Write-Host ""

$candidates = @(
    "I:\botw\BotW_ResourcePack.zip",
    (Join-Path $env:USERPROFILE "Desktop\botw\BotW_ResourcePack.zip"),
    (Join-Path (Get-Location).Path "BotW_ResourcePack.zip")
)

$inZip = $env:BOTW_INPUT_ZIP
if ([string]::IsNullOrWhiteSpace($inZip)) {
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { $inZip = $c; break }
    }
}
if ([string]::IsNullOrWhiteSpace($inZip)) {
    $ans = Read-Host "请输入现有 BotW_ResourcePack.zip 完整路径（例如 I:\botw\BotW_ResourcePack.zip）"
    if ([string]::IsNullOrWhiteSpace($ans)) { $inZip = $candidates[0] } else { $inZip = $ans.Trim('"') }
}
if (-not (Test-Path -LiteralPath $inZip)) {
    throw "找不到输入资源包: $inZip"
}

$outDir = Split-Path -Parent $inZip
$outZip = $env:BOTW_OUTPUT_ZIP
if ([string]::IsNullOrWhiteSpace($outZip)) {
    $outZip = Join-Path $outDir "BotW_ResourcePack_Enc.zip"
}
if ([string]::Equals((Resolve-Path -LiteralPath $inZip).Path, $outZip, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "输出路径不能与输入路径相同，请保留原包作为备份。"
}

Write-Host "[1/4] 输入明文资源包 : $inZip" -ForegroundColor Gray
Write-Host "      输出加密资源包 : $outZip" -ForegroundColor Gray
Write-Host ""

$packKeyHex = $env:BOTW_PACK_KEY
if ([string]::IsNullOrWhiteSpace($packKeyHex)) {
    $sec = Read-Host "请输入 tools/keygen.py --pack-key 输出的 64 位十六进制 BOTW_PACK_KEY（输入时不显示）" -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { $packKeyHex = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}
$packKeyHex = ($packKeyHex -replace '\s+', '').Trim()
if ($packKeyHex.Length -ne 64 -or $packKeyHex -notmatch '^[0-9a-fA-F]{64}$') {
    throw "BOTW_PACK_KEY 必须是 64 位十六进制字符串（32 字节），当前长度: $($packKeyHex.Length)"
}

$csharpCode = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;

public static class BotwPackEncryptor
{
    private static readonly byte[] MAGIC_ENC = Encoding.ASCII.GetBytes("DMENCFS1");
    private static readonly byte[] MAGIC_PLAIN = Encoding.ASCII.GetBytes("DMROMFS1");
    private const int ENC_HDR_SIZE = 48;
    private const int PLAIN_HDR_SIZE = 32;
    private const int ENT_SIZE = 24;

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

    private sealed class Crc32Hasher
    {
        private static readonly uint[] Table = BuildTable();
        private uint _crc = 0xFFFFFFFFu;

        private static uint[] BuildTable()
        {
            uint[] t = new uint[256];
            for (uint i = 0; i < 256; i++)
            {
                uint c = i;
                for (int k = 0; k < 8; k++)
                    c = ((c & 1u) != 0) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
                t[i] = c;
            }
            return t;
        }

        public void Update(byte[] buf, int off, int len)
        {
            uint c = _crc;
            for (int i = 0; i < len; i++)
                c = Table[(c ^ buf[off + i]) & 0xFFu] ^ (c >> 8);
            _crc = c;
        }

        public uint Value { get { return _crc ^ 0xFFFFFFFFu; } }
    }

    private static uint LoadU32LE(byte[] b, int o)
    {
        return (uint)b[o] | ((uint)b[o + 1] << 8) | ((uint)b[o + 2] << 16) | ((uint)b[o + 3] << 24);
    }

    private static ulong LoadU64LE(byte[] b, int o)
    {
        return (ulong)LoadU32LE(b, o) | ((ulong)LoadU32LE(b, o + 4) << 32);
    }

    private static void WriteU16LE(byte[] b, int o, ushort v)
    {
        b[o] = (byte)v;
        b[o + 1] = (byte)(v >> 8);
    }

    private static void WriteU32LE(byte[] b, int o, uint v)
    {
        b[o] = (byte)v;
        b[o + 1] = (byte)(v >> 8);
        b[o + 2] = (byte)(v >> 16);
        b[o + 3] = (byte)(v >> 24);
    }

    private static void WriteU64LE(byte[] b, int o, ulong v)
    {
        WriteU32LE(b, o, (uint)v);
        WriteU32LE(b, o + 4, (uint)(v >> 32));
    }

    private static uint RotL32(uint v, int n)
    {
        return (v << n) | (v >> (32 - n));
    }

    private static void ChaCha20Block(uint[] s, uint ctr, byte[] out64)
    {
        uint x0 = s[0], x1 = s[1], x2 = s[2], x3 = s[3];
        uint x4 = s[4], x5 = s[5], x6 = s[6], x7 = s[7];
        uint x8 = s[8], x9 = s[9], x10 = s[10], x11 = s[11];
        uint x12 = ctr, x13 = s[13], x14 = s[14], x15 = s[15];

        for (int i = 0; i < 10; i++)
        {
            x0 += x4; x12 = RotL32(x12 ^ x0, 16); x8 += x12; x4 = RotL32(x4 ^ x8, 12);
            x0 += x4; x12 = RotL32(x12 ^ x0, 8);  x8 += x12; x4 = RotL32(x4 ^ x8, 7);

            x1 += x5; x13 = RotL32(x13 ^ x1, 16); x9 += x13; x5 = RotL32(x5 ^ x9, 12);
            x1 += x5; x13 = RotL32(x13 ^ x1, 8);  x9 += x13; x5 = RotL32(x5 ^ x9, 7);

            x2 += x6; x14 = RotL32(x14 ^ x2, 16); x10 += x14; x6 = RotL32(x6 ^ x10, 12);
            x2 += x6; x14 = RotL32(x14 ^ x2, 8);  x10 += x14; x6 = RotL32(x6 ^ x10, 7);

            x3 += x7; x15 = RotL32(x15 ^ x3, 16); x11 += x15; x7 = RotL32(x7 ^ x11, 12);
            x3 += x7; x15 = RotL32(x15 ^ x3, 8);  x11 += x15; x7 = RotL32(x7 ^ x11, 7);

            x0 += x5; x15 = RotL32(x15 ^ x0, 16); x10 += x15; x5 = RotL32(x5 ^ x10, 12);
            x0 += x5; x15 = RotL32(x15 ^ x0, 8);  x10 += x15; x5 = RotL32(x5 ^ x10, 7);

            x1 += x6; x12 = RotL32(x12 ^ x1, 16); x11 += x12; x6 = RotL32(x6 ^ x11, 12);
            x1 += x6; x12 = RotL32(x12 ^ x1, 8);  x11 += x12; x6 = RotL32(x6 ^ x11, 7);

            x2 += x7; x13 = RotL32(x13 ^ x2, 16); x8 += x13; x7 = RotL32(x7 ^ x8, 12);
            x2 += x7; x13 = RotL32(x13 ^ x2, 8);  x8 += x13; x7 = RotL32(x7 ^ x8, 7);

            x3 += x4; x14 = RotL32(x14 ^ x3, 16); x9 += x14; x4 = RotL32(x4 ^ x9, 12);
            x3 += x4; x14 = RotL32(x14 ^ x3, 8);  x9 += x14; x4 = RotL32(x4 ^ x9, 7);
        }

        WriteU32LE(out64, 0,  x0 + s[0]);
        WriteU32LE(out64, 4,  x1 + s[1]);
        WriteU32LE(out64, 8,  x2 + s[2]);
        WriteU32LE(out64, 12, x3 + s[3]);
        WriteU32LE(out64, 16, x4 + s[4]);
        WriteU32LE(out64, 20, x5 + s[5]);
        WriteU32LE(out64, 24, x6 + s[6]);
        WriteU32LE(out64, 28, x7 + s[7]);
        WriteU32LE(out64, 32, x8 + s[8]);
        WriteU32LE(out64, 36, x9 + s[9]);
        WriteU32LE(out64, 40, x10 + s[10]);
        WriteU32LE(out64, 44, x11 + s[11]);
        WriteU32LE(out64, 48, x12 + ctr);
        WriteU32LE(out64, 52, x13 + s[13]);
        WriteU32LE(out64, 56, x14 + s[14]);
        WriteU32LE(out64, 60, x15 + s[15]);
    }

    public static void ChaCha20XorAt(byte[] key32, byte[] nonce12, ulong byteOff, byte[] buf, int offset, int count)
    {
        if (count <= 0) return;
        uint[] s = new uint[16];
        s[0] = 0x61707865u;
        s[1] = 0x3320646Eu;
        s[2] = 0x79622D32u;
        s[3] = 0x6B206574u;
        for (int i = 0; i < 8; i++) s[4 + i] = LoadU32LE(key32, i * 4);
        s[12] = 0;
        s[13] = LoadU32LE(nonce12, 0);
        s[14] = LoadU32LE(nonce12, 4);
        s[15] = LoadU32LE(nonce12, 8);

        byte[] ks = new byte[64];
        ulong pos = byteOff;
        int cur = offset;
        int rem = count;
        while (rem > 0)
        {
            uint ctr = (uint)(pos >> 6);
            int skip = (int)(pos & 63UL);
            int take = Math.Min(64 - skip, rem);
            ChaCha20Block(s, ctr, ks);
            for (int i = 0; i < take; i++)
                buf[cur + i] ^= ks[skip + i];
            cur += take;
            pos += (ulong)take;
            rem -= take;
        }
        Array.Clear(ks, 0, ks.Length);
        Array.Clear(s, 0, s.Length);
    }

    private static void SelfTestChaCha20()
    {
        // RFC 8439 Section 2.3.2 block function keystream self-check (key=00..1f, nonce=000000090000004a00000000, ctr=1)
        byte[] key = new byte[32];
        for (int i = 0; i < 32; i++) key[i] = (byte)i;
        byte[] nonce = new byte[] { 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x4A, 0x00, 0x00, 0x00, 0x00 };
        byte[] blk = new byte[64];
        ChaCha20XorAt(key, nonce, 64UL, blk, 0, 64);
        byte[] expectHead = new byte[] { 0x10, 0xF1, 0xE7, 0xE4, 0xD1, 0x3B, 0x59, 0x15, 0x50, 0x0F, 0xDD, 0x1F, 0xA3, 0x20, 0x71, 0xC4 };
        for (int i = 0; i < expectHead.Length; i++)
        {
            if (blk[i] != expectHead[i])
                throw new InvalidOperationException("ChaCha20 RFC 8439 self-test failed at byte " + i);
        }
        // Unaligned slice consistency check across block boundary
        byte[] slice = new byte[19];
        ChaCha20XorAt(key, nonce, 64UL + 13UL, slice, 0, 19);
        for (int i = 0; i < 19; i++)
        {
            if (slice[i] != blk[13 + i])
                throw new InvalidOperationException("ChaCha20 unaligned offset self-test failed");
        }
    }

    private static byte[] ParseHex32(string hex)
    {
        if (hex == null || hex.Length != 64)
            throw new ArgumentException("Expected 64 hex chars (32 bytes)");
        byte[] outBytes = new byte[32];
        for (int i = 0; i < 32; i++)
            outBytes[i] = Convert.ToByte(hex.Substring(i * 2, 2), 16);
        return outBytes;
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

        List<CdEntry> list = new List<CdEntry>((int)Math.Min(totalEntries, 300000UL));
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
                e.Name = Encoding.UTF8.GetString(nameBytes).Replace('\\', '/');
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

    private static long EntryDataOffset(FileStream fs, CdEntry e)
    {
        fs.Position = (long)e.LocalHeaderOffset;
        byte[] lh = new byte[30];
        if (fs.Read(lh, 0, 30) != 30 || BitConverter.ToUInt32(lh, 0) != 0x04034B50u)
            throw new InvalidDataException("Bad local header: " + e.Name);
        ushort nl = BitConverter.ToUInt16(lh, 26);
        ushort el = BitConverter.ToUInt16(lh, 28);
        return (long)e.LocalHeaderOffset + 30 + nl + el;
    }

    private sealed class BoundedReadStream : Stream
    {
        private readonly FileStream _src;
        private ulong _rem;
        public BoundedReadStream(FileStream src, long offset, ulong length)
        {
            _src = src;
            _src.Position = offset;
            _rem = length;
        }
        public override bool CanRead { get { return true; } }
        public override bool CanSeek { get { return false; } }
        public override bool CanWrite { get { return false; } }
        public override long Length { get { throw new NotSupportedException(); } }
        public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
        public override void Flush() { }
        public override int Read(byte[] buffer, int offset, int count)
        {
            if (_rem == 0) return 0;
            int want = (int)Math.Min((ulong)count, _rem);
            int r = _src.Read(buffer, offset, want);
            if (r > 0) _rem -= (ulong)r;
            return r;
        }
        public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
        public override void SetLength(long value) { throw new NotSupportedException(); }
        public override void Write(byte[] buffer, int offset, int count) { throw new NotSupportedException(); }
    }

    private static Stream OpenEntryDecompressed(FileStream src, CdEntry e)
    {
        long dataOff = EntryDataOffset(src, e);
        BoundedReadStream raw = new BoundedReadStream(src, dataOff, e.CompSize);
        if (e.Method == 0) return raw;
        if (e.Method == 8) return new DeflateStream(raw, CompressionMode.Decompress, false);
        throw new NotSupportedException("Unsupported ZIP compression method " + e.Method + " on " + e.Name);
    }

    private static void ReadExact(Stream s, byte[] buf, int off, int len)
    {
        int got = 0;
        while (got < len)
        {
            int r = s.Read(buf, off + got, len - got);
            if (r <= 0) throw new EndOfStreamException("Unexpected EOF while reading stream");
            got += r;
        }
    }

    private sealed class Zip64Writer : IDisposable
    {
        private readonly FileStream _fs;
        private readonly List<CdEntry> _cd = new List<CdEntry>();
        private readonly byte[] _buf = new byte[4 * 1024 * 1024];

        public Zip64Writer(string path)
        {
            _fs = new FileStream(path, FileMode.Create, FileAccess.ReadWrite, FileShare.None, 1 << 20);
        }

        public FileStream RawStream { get { return _fs; } }

        public void CopyRawRenamed(FileStream src, CdEntry e, string newName)
        {
            long dataOffset = EntryDataOffset(src, e);
            byte[] nameBytes = Encoding.UTF8.GetBytes(newName);
            ulong lho = (ulong)_fs.Position;
            bool needZ64 = (e.CompSize >= 0xFFFFFFFFUL || e.UncompSize >= 0xFFFFFFFFUL);
            byte[] extra = needZ64 ? new byte[20] : new byte[0];
            if (needZ64)
            {
                WriteU16LE(extra, 0, 0x0001);
                WriteU16LE(extra, 2, 16);
                WriteU64LE(extra, 4, e.UncompSize);
                WriteU64LE(extra, 12, e.CompSize);
            }
            ushort flags = (ushort)((e.Flags & ~0x0008) | 0x0800);
            byte[] lh = new byte[30];
            WriteU32LE(lh, 0, 0x04034B50u);
            WriteU16LE(lh, 4, (ushort)(needZ64 ? 45 : 20));
            WriteU16LE(lh, 6, flags);
            WriteU16LE(lh, 8, e.Method);
            WriteU16LE(lh, 10, e.DosTime);
            WriteU16LE(lh, 12, e.DosDate);
            WriteU32LE(lh, 14, e.Crc32);
            WriteU32LE(lh, 18, needZ64 ? 0xFFFFFFFFu : (uint)e.CompSize);
            WriteU32LE(lh, 22, needZ64 ? 0xFFFFFFFFu : (uint)e.UncompSize);
            WriteU16LE(lh, 26, (ushort)nameBytes.Length);
            WriteU16LE(lh, 28, (ushort)extra.Length);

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

        public sealed class StoredEntryHandle
        {
            public ulong LocalHeaderOffset;
            public ulong ExpectedSize;
            public string Name;
            public Crc32Hasher Crc = new Crc32Hasher();
            public ulong Written;
        }

        public StoredEntryHandle BeginStoredEntry(string name, ulong totalSize)
        {
            byte[] nameBytes = Encoding.UTF8.GetBytes(name);
            ulong lho = (ulong)_fs.Position;
            bool needZ64 = (totalSize >= 0xFFFFFFFFUL);
            byte[] extra = needZ64 ? new byte[20] : new byte[0];
            if (needZ64)
            {
                WriteU16LE(extra, 0, 0x0001);
                WriteU16LE(extra, 2, 16);
                WriteU64LE(extra, 4, totalSize);
                WriteU64LE(extra, 12, totalSize);
            }
            byte[] lh = new byte[30];
            WriteU32LE(lh, 0, 0x04034B50u);
            WriteU16LE(lh, 4, (ushort)(needZ64 ? 45 : 20));
            WriteU16LE(lh, 6, 0x0800);
            WriteU16LE(lh, 8, 0);
            WriteU16LE(lh, 10, 0);
            WriteU16LE(lh, 12, 0x5421);
            WriteU32LE(lh, 14, 0);
            WriteU32LE(lh, 18, needZ64 ? 0xFFFFFFFFu : (uint)totalSize);
            WriteU32LE(lh, 22, needZ64 ? 0xFFFFFFFFu : (uint)totalSize);
            WriteU16LE(lh, 26, (ushort)nameBytes.Length);
            WriteU16LE(lh, 28, (ushort)extra.Length);

            _fs.Write(lh, 0, lh.Length);
            _fs.Write(nameBytes, 0, nameBytes.Length);
            if (extra.Length > 0) _fs.Write(extra, 0, extra.Length);

            StoredEntryHandle h = new StoredEntryHandle();
            h.LocalHeaderOffset = lho;
            h.ExpectedSize = totalSize;
            h.Name = name;
            return h;
        }

        public void WriteStoredChunk(StoredEntryHandle h, byte[] data, int off, int len)
        {
            if (len <= 0) return;
            _fs.Write(data, off, len);
            h.Crc.Update(data, off, len);
            h.Written += (ulong)len;
        }

        public void EndStoredEntry(StoredEntryHandle h)
        {
            if (h.Written != h.ExpectedSize)
                throw new InvalidOperationException("Size mismatch writing " + h.Name + ": expected " + h.ExpectedSize + ", wrote " + h.Written);
            uint crc = h.Crc.Value;
            long endPos = _fs.Position;
            _fs.Position = (long)h.LocalHeaderOffset + 14;
            byte[] cb = new byte[4];
            WriteU32LE(cb, 0, crc);
            _fs.Write(cb, 0, 4);
            _fs.Position = endPos;

            CdEntry ne = new CdEntry();
            ne.Name = h.Name;
            ne.Flags = 0x0800;
            ne.Method = 0;
            ne.DosTime = 0;
            ne.DosDate = 0x5421;
            ne.Crc32 = crc;
            ne.CompSize = h.ExpectedSize;
            ne.UncompSize = h.ExpectedSize;
            ne.ExtAttr = 0;
            ne.LocalHeaderOffset = h.LocalHeaderOffset;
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
                    WriteU16LE(extra, 0, 0x0001);
                    WriteU16LE(extra, 2, (ushort)zFields);
                    int p = 4;
                    if (zUncomp) { WriteU64LE(extra, p, e.UncompSize); p += 8; }
                    if (zComp) { WriteU64LE(extra, p, e.CompSize); p += 8; }
                    if (zLho) { WriteU64LE(extra, p, e.LocalHeaderOffset); p += 8; }
                }
                byte[] ch = new byte[46];
                WriteU32LE(ch, 0, 0x02014B50u);
                WriteU16LE(ch, 4, 0x032D);
                WriteU16LE(ch, 6, (ushort)((zFields > 0) ? 45 : 20));
                WriteU16LE(ch, 8, e.Flags);
                WriteU16LE(ch, 10, e.Method);
                WriteU16LE(ch, 12, e.DosTime);
                WriteU16LE(ch, 14, e.DosDate);
                WriteU32LE(ch, 16, e.Crc32);
                WriteU32LE(ch, 20, zComp ? 0xFFFFFFFFu : (uint)e.CompSize);
                WriteU32LE(ch, 24, zUncomp ? 0xFFFFFFFFu : (uint)e.UncompSize);
                WriteU16LE(ch, 28, (ushort)nameBytes.Length);
                WriteU16LE(ch, 30, (ushort)extra.Length);
                WriteU16LE(ch, 32, 0);
                WriteU16LE(ch, 34, 0);
                WriteU16LE(ch, 36, 0);
                WriteU32LE(ch, 38, e.ExtAttr);
                WriteU32LE(ch, 42, zLho ? 0xFFFFFFFFu : (uint)e.LocalHeaderOffset);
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
                WriteU32LE(z64, 0, 0x06064B50u);
                WriteU64LE(z64, 4, 44);
                WriteU16LE(z64, 12, 0x032D);
                WriteU16LE(z64, 14, 45);
                WriteU32LE(z64, 16, 0);
                WriteU32LE(z64, 20, 0);
                WriteU64LE(z64, 24, count);
                WriteU64LE(z64, 32, count);
                WriteU64LE(z64, 40, cdSize);
                WriteU64LE(z64, 48, cdOffset);
                _fs.Write(z64, 0, z64.Length);

                byte[] loc = new byte[20];
                WriteU32LE(loc, 0, 0x07064B50u);
                WriteU32LE(loc, 4, 0);
                WriteU64LE(loc, 8, z64Off);
                WriteU32LE(loc, 16, 1);
                _fs.Write(loc, 0, loc.Length);
            }

            byte[] eocd = new byte[22];
            WriteU32LE(eocd, 0, 0x06054B50u);
            WriteU16LE(eocd, 4, 0);
            WriteU16LE(eocd, 6, 0);
            WriteU16LE(eocd, 8, (ushort)(count >= 0xFFFFUL ? 0xFFFF : count));
            WriteU16LE(eocd, 10, (ushort)(count >= 0xFFFFUL ? 0xFFFF : count));
            WriteU32LE(eocd, 12, (cdSize >= 0xFFFFFFFFUL) ? 0xFFFFFFFFu : (uint)cdSize);
            WriteU32LE(eocd, 16, (cdOffset >= 0xFFFFFFFFUL) ? 0xFFFFFFFFu : (uint)cdOffset);
            WriteU16LE(eocd, 20, 0);
            _fs.Write(eocd, 0, eocd.Length);
            _fs.Flush();
        }

        public void Dispose() { _fs.Dispose(); }
    }

    private sealed class TreeNode
    {
        public byte[] NameUtf8;
        public bool IsDir;
        public CdEntry Source;
        public Dictionary<string, TreeNode> Children;
        public ulong A;
        public ulong B;
    }

    private static int CompareUtf8Bytes(byte[] a, byte[] b)
    {
        int n = Math.Min(a.Length, b.Length);
        for (int i = 0; i < n; i++)
        {
            if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
        }
        return a.Length.CompareTo(b.Length);
    }

    private static byte[] MakeRandomNonce12()
    {
        byte[] nonce = new byte[12];
        using (RNGCryptoServiceProvider rng = new RNGCryptoServiceProvider())
            rng.GetBytes(nonce);
        return nonce;
    }

    private static byte[] BuildEncHeader(byte[] key32, byte[] nonce12, ulong ioff, ulong isz, ulong count)
    {
        byte[] hdr = new byte[ENC_HDR_SIZE];
        Buffer.BlockCopy(MAGIC_ENC, 0, hdr, 0, 8);
        Buffer.BlockCopy(nonce12, 0, hdr, 8, 12);
        WriteU32LE(hdr, 20, 0u);
        WriteU64LE(hdr, 24, ioff);
        WriteU64LE(hdr, 32, isz);
        WriteU64LE(hdr, 40, count);
        ChaCha20XorAt(key32, nonce12, 24UL, hdr, 24, 24);
        return hdr;
    }

    private static void WriteEncryptedFromLooseFiles(
        FileStream srcZip,
        List<KeyValuePair<string, CdEntry>> files,
        Zip64Writer dstZip,
        string dstEntryName,
        byte[] key32)
    {
        TreeNode root = new TreeNode();
        root.NameUtf8 = new byte[0];
        root.IsDir = true;
        root.Children = new Dictionary<string, TreeNode>(StringComparer.Ordinal);

        for (int i = 0; i < files.Count; i++)
        {
            string rel = files[i].Key;
            CdEntry srcEnt = files[i].Value;
            if (string.IsNullOrEmpty(rel) || rel.EndsWith("/")) continue;
            string[] parts = rel.Split(new[] { '/' }, StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length == 0) continue;
            string leaf = parts[parts.Length - 1];
            if (leaf == ".listing") continue;

            TreeNode cur = root;
            for (int p = 0; p < parts.Length - 1; p++)
            {
                TreeNode next;
                if (!cur.Children.TryGetValue(parts[p], out next))
                {
                    next = new TreeNode();
                    next.NameUtf8 = Encoding.UTF8.GetBytes(parts[p]);
                    next.IsDir = true;
                    next.Children = new Dictionary<string, TreeNode>(StringComparer.Ordinal);
                    cur.Children[parts[p]] = next;
                }
                else if (!next.IsDir)
                {
                    throw new InvalidOperationException("Path conflict (file vs dir): " + rel);
                }
                cur = next;
            }
            TreeNode fileNode = new TreeNode();
            fileNode.NameUtf8 = Encoding.UTF8.GetBytes(leaf);
            fileNode.IsDir = false;
            fileNode.Source = srcEnt;
            cur.Children[leaf] = fileNode;
        }

        // Flatten breadth-first, sorting each directory's children by unsigned UTF-8 bytes
        List<TreeNode> flat = new List<TreeNode>(files.Count + 1024);
        flat.Add(root);
        for (int i = 0; i < flat.Count; i++)
        {
            TreeNode n = flat[i];
            if (!n.IsDir) continue;
            List<TreeNode> kids = new List<TreeNode>(n.Children.Values);
            kids.Sort((x, y) => CompareUtf8Bytes(x.NameUtf8, y.NameUtf8));
            n.A = (ulong)flat.Count;
            n.B = (ulong)kids.Count;
            for (int k = 0; k < kids.Count; k++) flat.Add(kids[k]);
        }

        // Compute file offsets upfront using UncompSize from input ZIP central directory
        ulong dataOff = (ulong)ENC_HDR_SIZE;
        int totalFiles = 0;
        for (int i = 0; i < flat.Count; i++)
        {
            TreeNode n = flat[i];
            if (n.IsDir) continue;
            n.A = dataOff;
            n.B = n.Source.UncompSize;
            dataOff += n.B;
            totalFiles++;
        }

        // Build plaintext index (entries + UTF-8 name pool)
        int poolLen = 0;
        for (int i = 0; i < flat.Count; i++) poolLen += flat[i].NameUtf8.Length;
        byte[] indexBuf = new byte[flat.Count * ENT_SIZE + poolLen];
        int poolPos = 0;
        int poolBase = flat.Count * ENT_SIZE;
        for (int i = 0; i < flat.Count; i++)
        {
            TreeNode n = flat[i];
            int eo = i * ENT_SIZE;
            WriteU64LE(indexBuf, eo + 0, n.A);
            WriteU64LE(indexBuf, eo + 8, n.B);
            WriteU32LE(indexBuf, eo + 16, (uint)poolPos);
            WriteU16LE(indexBuf, eo + 20, (ushort)n.NameUtf8.Length);
            indexBuf[eo + 22] = n.IsDir ? (byte)0 : (byte)1;
            indexBuf[eo + 23] = 0;
            if (n.NameUtf8.Length > 0)
            {
                Buffer.BlockCopy(n.NameUtf8, 0, indexBuf, poolBase + poolPos, n.NameUtf8.Length);
                poolPos += n.NameUtf8.Length;
            }
        }

        ulong ioff = dataOff;
        ulong isz = (ulong)indexBuf.Length;
        ulong totalImgSize = ioff + isz;
        byte[] nonce = MakeRandomNonce12();
        byte[] hdr = BuildEncHeader(key32, nonce, ioff, isz, (ulong)flat.Count);
        ChaCha20XorAt(key32, nonce, ioff, indexBuf, 0, indexBuf.Length);

        Console.WriteLine(string.Format("      -> 打包加密 {0} ({1} 文件, {2:F2} GB)...",
            dstEntryName, totalFiles, totalImgSize / (1024.0 * 1024.0 * 1024.0)));

        Zip64Writer.StoredEntryHandle handle = dstZip.BeginStoredEntry(dstEntryName, totalImgSize);
        dstZip.WriteStoredChunk(handle, hdr, 0, hdr.Length);

        byte[] buf = new byte[4 * 1024 * 1024];
        ulong curOff = (ulong)ENC_HDR_SIZE;
        int doneFiles = 0;
        for (int i = 0; i < flat.Count; i++)
        {
            TreeNode n = flat[i];
            if (n.IsDir) continue;
            ulong expect = n.B;
            ulong got = 0;
            using (Stream s = OpenEntryDecompressed(srcZip, n.Source))
            {
                while (true)
                {
                    int r = s.Read(buf, 0, buf.Length);
                    if (r <= 0) break;
                    ChaCha20XorAt(key32, nonce, curOff, buf, 0, r);
                    dstZip.WriteStoredChunk(handle, buf, 0, r);
                    curOff += (ulong)r;
                    got += (ulong)r;
                }
            }
            if (got != expect)
                throw new InvalidDataException("Decompressed length mismatch for " + n.Source.Name + ": expected " + expect + ", got " + got);
            doneFiles++;
            if ((doneFiles % 10000) == 0)
                Console.WriteLine("         已加密 " + doneFiles + " / " + totalFiles + " 个文件...");
        }

        dstZip.WriteStoredChunk(handle, indexBuf, 0, indexBuf.Length);
        dstZip.EndStoredEntry(handle);
    }

    private static void ReencryptPlainImageEntry(
        FileStream srcZip,
        CdEntry srcImgEntry,
        Zip64Writer dstZip,
        string dstEntryName,
        byte[] key32)
    {
        if (srcImgEntry.Method != 0)
        {
            // Deflated image entry: stream once to read header & payload, buffer index at end
            ReencryptDeflatedPlainImage(srcZip, srcImgEntry, dstZip, dstEntryName, key32);
            return;
        }

        long imgBase = EntryDataOffset(srcZip, srcImgEntry);
        srcZip.Position = imgBase;
        byte[] ph = new byte[PLAIN_HDR_SIZE];
        ReadExact(srcZip, ph, 0, PLAIN_HDR_SIZE);

        bool isAlreadyEnc = true;
        for (int i = 0; i < 8; i++) if (ph[i] != MAGIC_ENC[i]) { isAlreadyEnc = false; break; }
        if (isAlreadyEnc)
            throw new InvalidOperationException("输入文件 " + srcImgEntry.Name + " 已经是 DMENCFS1 加密格式，请勿重复加密！");

        for (int i = 0; i < 8; i++)
            if (ph[i] != MAGIC_PLAIN[i])
                throw new InvalidDataException(srcImgEntry.Name + " 不是有效的 DMROMFS1 镜像！");

        ulong oldIoff = LoadU64LE(ph, 8);
        ulong isz = LoadU64LE(ph, 16);
        ulong count = LoadU64LE(ph, 24);
        if (oldIoff < PLAIN_HDR_SIZE || oldIoff + isz != srcImgEntry.UncompSize || count == 0 || count * ENT_SIZE > isz)
            throw new InvalidDataException("Invalid DMROMFS1 header bounds in " + srcImgEntry.Name);

        // Read plaintext index and shift every file entry's offset by +16 (32B header -> 48B header)
        byte[] indexBuf = new byte[isz];
        srcZip.Position = imgBase + (long)oldIoff;
        ReadExact(srcZip, indexBuf, 0, (int)isz);
        for (ulong k = 0; k < count; k++)
        {
            int eo = (int)(k * ENT_SIZE);
            byte type = indexBuf[eo + 22];
            if (type == 1)
            {
                ulong oldA = LoadU64LE(indexBuf, eo);
                WriteU64LE(indexBuf, eo, oldA + 16UL);
            }
        }

        ulong newIoff = oldIoff + 16UL;
        ulong totalImgSize = newIoff + isz;
        byte[] nonce = MakeRandomNonce12();
        byte[] hdr = BuildEncHeader(key32, nonce, newIoff, isz, count);
        ChaCha20XorAt(key32, nonce, newIoff, indexBuf, 0, indexBuf.Length);

        Console.WriteLine(string.Format("      -> 流式重加密 {0} ({1} 条目, {2:F2} MB)...",
            dstEntryName, count, totalImgSize / (1024.0 * 1024.0)));

        Zip64Writer.StoredEntryHandle handle = dstZip.BeginStoredEntry(dstEntryName, totalImgSize);
        dstZip.WriteStoredChunk(handle, hdr, 0, hdr.Length);

        srcZip.Position = imgBase + PLAIN_HDR_SIZE;
        ulong rem = oldIoff - PLAIN_HDR_SIZE;
        ulong curOff = (ulong)ENC_HDR_SIZE;
        byte[] buf = new byte[4 * 1024 * 1024];
        while (rem > 0)
        {
            int want = (int)Math.Min((ulong)buf.Length, rem);
            int r = srcZip.Read(buf, 0, want);
            if (r <= 0) throw new EndOfStreamException();
            ChaCha20XorAt(key32, nonce, curOff, buf, 0, r);
            dstZip.WriteStoredChunk(handle, buf, 0, r);
            curOff += (ulong)r;
            rem -= (ulong)r;
        }

        dstZip.WriteStoredChunk(handle, indexBuf, 0, indexBuf.Length);
        dstZip.EndStoredEntry(handle);
    }

    private static void ReencryptDeflatedPlainImage(
        FileStream srcZip,
        CdEntry srcImgEntry,
        Zip64Writer dstZip,
        string dstEntryName,
        byte[] key32)
    {
        using (Stream s = OpenEntryDecompressed(srcZip, srcImgEntry))
        {
            byte[] ph = new byte[PLAIN_HDR_SIZE];
            ReadExact(s, ph, 0, PLAIN_HDR_SIZE);
            for (int i = 0; i < 8; i++)
                if (ph[i] != MAGIC_PLAIN[i])
                    throw new InvalidDataException(srcImgEntry.Name + " 不是有效的 DMROMFS1 镜像！");
            ulong oldIoff = LoadU64LE(ph, 8);
            ulong isz = LoadU64LE(ph, 16);
            ulong count = LoadU64LE(ph, 24);
            if (oldIoff < PLAIN_HDR_SIZE || oldIoff + isz != srcImgEntry.UncompSize || count == 0 || count * ENT_SIZE > isz)
                throw new InvalidDataException("Invalid DMROMFS1 header bounds in " + srcImgEntry.Name);

            ulong newIoff = oldIoff + 16UL;
            ulong totalImgSize = newIoff + isz;
            byte[] nonce = MakeRandomNonce12();
            byte[] hdr = BuildEncHeader(key32, nonce, newIoff, isz, count);

            Console.WriteLine(string.Format("      -> 解压并加密 {0} ({1} 条目, {2:F2} MB)...",
                dstEntryName, count, totalImgSize / (1024.0 * 1024.0)));

            Zip64Writer.StoredEntryHandle handle = dstZip.BeginStoredEntry(dstEntryName, totalImgSize);
            dstZip.WriteStoredChunk(handle, hdr, 0, hdr.Length);

            ulong rem = oldIoff - PLAIN_HDR_SIZE;
            ulong curOff = (ulong)ENC_HDR_SIZE;
            byte[] buf = new byte[4 * 1024 * 1024];
            while (rem > 0)
            {
                int want = (int)Math.Min((ulong)buf.Length, rem);
                int r = s.Read(buf, 0, want);
                if (r <= 0) throw new EndOfStreamException();
                ChaCha20XorAt(key32, nonce, curOff, buf, 0, r);
                dstZip.WriteStoredChunk(handle, buf, 0, r);
                curOff += (ulong)r;
                rem -= (ulong)r;
            }

            byte[] indexBuf = new byte[isz];
            ReadExact(s, indexBuf, 0, (int)isz);
            for (ulong k = 0; k < count; k++)
            {
                int eo = (int)(k * ENT_SIZE);
                if (indexBuf[eo + 22] == 1)
                    WriteU64LE(indexBuf, eo, LoadU64LE(indexBuf, eo) + 16UL);
            }
            ChaCha20XorAt(key32, nonce, newIoff, indexBuf, 0, indexBuf.Length);
            dstZip.WriteStoredChunk(handle, indexBuf, 0, indexBuf.Length);
            dstZip.EndStoredEntry(handle);
        }
    }

    private static void VerifyEncryptedPack(string zipPath, byte[] key32)
    {
        Console.WriteLine("[4/4] 正在反解校验全部 DMENCFS1 加密镜像的头与索引...");
        bool sawRomfs = false;
        bool sawMsl = false;
        int imgCount = 0;

        using (FileStream fs = new FileStream(zipPath, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
        {
            List<CdEntry> entries = ReadCentralDirectory(fs);
            for (int i = 0; i < entries.Count; i++)
            {
                CdEntry e = entries[i];
                if (!e.Name.EndsWith(".img", StringComparison.OrdinalIgnoreCase)) continue;
                if (e.Method != 0) throw new InvalidDataException("Encrypted .img must be STORE: " + e.Name);

                long imgBase = EntryDataOffset(fs, e);
                fs.Position = imgBase;
                byte[] hdr = new byte[ENC_HDR_SIZE];
                ReadExact(fs, hdr, 0, ENC_HDR_SIZE);
                for (int b = 0; b < 8; b++)
                    if (hdr[b] != MAGIC_ENC[b])
                        throw new InvalidDataException("Bad DMENCFS1 magic in " + e.Name);
                uint flags = LoadU32LE(hdr, 20);
                if (flags != 0) throw new InvalidDataException("Non-zero flags in " + e.Name);

                byte[] nonce = new byte[12];
                Buffer.BlockCopy(hdr, 8, nonce, 0, 12);
                byte[] meta = new byte[24];
                Buffer.BlockCopy(hdr, 24, meta, 0, 24);
                ChaCha20XorAt(key32, nonce, 24UL, meta, 0, 24);
                ulong ioff = LoadU64LE(meta, 0);
                ulong isz = LoadU64LE(meta, 8);
                ulong n = LoadU64LE(meta, 16);
                if (n == 0 || ioff < ENC_HDR_SIZE || ioff + isz != e.UncompSize || n * ENT_SIZE > isz)
                    throw new InvalidDataException("Invalid decrypted metadata bounds in " + e.Name);

                byte[] idx = new byte[isz];
                fs.Position = imgBase + (long)ioff;
                ReadExact(fs, idx, 0, (int)isz);
                ChaCha20XorAt(key32, nonce, ioff, idx, 0, idx.Length);

                // Validate root & breadth-first tree invariants (matching romfs_image.h)
                ulong poolSize = isz - n * ENT_SIZE;
                ulong nextChild = 1;
                if (idx[22] != 0 || BitConverter.ToUInt16(idx, 20) != 0)
                    throw new InvalidDataException("Invalid root entry in " + e.Name);
                for (ulong k = 0; k < n; k++)
                {
                    int eo = (int)(k * ENT_SIZE);
                    ulong a = LoadU64LE(idx, eo);
                    ulong b = LoadU64LE(idx, eo + 8);
                    uint noff = LoadU32LE(idx, eo + 16);
                    ushort nlen = BitConverter.ToUInt16(idx, eo + 20);
                    byte type = idx[eo + 22];
                    if ((ulong)noff + nlen > poolSize || type > 1)
                        throw new InvalidDataException("Corrupt index entry " + k + " in " + e.Name);
                    if (type == 1)
                    {
                        if (a < ENC_HDR_SIZE || a > ioff || b > ioff - a)
                            throw new InvalidDataException("Out-of-bounds file offset in " + e.Name);
                    }
                    else
                    {
                        if (a != nextChild || a <= k || a > n || b > n - a)
                            throw new InvalidDataException("Broken breadth-first tree in " + e.Name);
                        nextChild += b;
                    }
                }
                if (nextChild != n)
                    throw new InvalidDataException("Unreachable entries in " + e.Name);

                Console.WriteLine("      [OK] " + e.Name + " (" + n + " 条目, 头部+索引解密校验通过)");
                imgCount++;
                if (e.Name.Equals("GameData/romfs.img", StringComparison.OrdinalIgnoreCase)) sawRomfs = true;
                if (e.Name.StartsWith("Shaders/msl/b-", StringComparison.OrdinalIgnoreCase)) sawMsl = true;
            }
        }
        if (!sawRomfs) throw new InvalidOperationException("校验失败：缺少 GameData/romfs.img！");
        if (!sawMsl) throw new InvalidOperationException("校验失败：缺少 Shaders/msl/b-*.img！");
        Console.WriteLine("      全部 " + imgCount + " 个 DMENCFS1 加密镜像校验通过！");
    }

    public static void ConvertPack(string inZipPath, string outZipPath, string packKeyHex)
    {
        SelfTestChaCha20();
        byte[] key32 = ParseHex32(packKeyHex);
        try
        {
            using (FileStream src = new FileStream(inZipPath, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
            {
                Console.WriteLine("[2/4] 正在扫描输入资源包目录结构...");
                List<CdEntry> entries = ReadCentralDirectory(src);

                CdEntry romfsImg = null;
                List<KeyValuePair<string, CdEntry>> romfsLoose = new List<KeyValuePair<string, CdEntry>>();
                SortedDictionary<int, CdEntry> aocImgs = new SortedDictionary<int, CdEntry>();
                SortedDictionary<int, List<KeyValuePair<string, CdEntry>>> aocLoose = new SortedDictionary<int, List<KeyValuePair<string, CdEntry>>>();
                Dictionary<string, CdEntry> mslImgs = new Dictionary<string, CdEntry>(StringComparer.Ordinal);
                Dictionary<string, List<KeyValuePair<string, CdEntry>>> mslLoose = new Dictionary<string, List<KeyValuePair<string, CdEntry>>>(StringComparer.Ordinal);
                List<KeyValuePair<string, CdEntry>> passthrough = new List<KeyValuePair<string, CdEntry>>();

                for (int i = 0; i < entries.Count; i++)
                {
                    CdEntry e = entries[i];
                    string name = e.Name.TrimStart('/');
                    if (string.IsNullOrEmpty(name) || name.EndsWith("/")) continue;

                    if (name.Equals("GameData/romfs.img", StringComparison.OrdinalIgnoreCase) ||
                        name.Equals("romfs.img", StringComparison.OrdinalIgnoreCase))
                    {
                        romfsImg = e;
                    }
                    else if (name.StartsWith("GameData/romfs/", StringComparison.Ordinal))
                    {
                        romfsLoose.Add(new KeyValuePair<string, CdEntry>(name.Substring("GameData/romfs/".Length), e));
                    }
                    else if (name.StartsWith("romfs/", StringComparison.Ordinal))
                    {
                        romfsLoose.Add(new KeyValuePair<string, CdEntry>(name.Substring("romfs/".Length), e));
                    }
                    else if (name.StartsWith("GameData/aoc/", StringComparison.Ordinal) || name.StartsWith("aoc/", StringComparison.Ordinal))
                    {
                        string sub = name.StartsWith("GameData/aoc/", StringComparison.Ordinal)
                            ? name.Substring("GameData/aoc/".Length)
                            : name.Substring("aoc/".Length);
                        int slash = sub.IndexOf('/');
                        if (slash < 0 && sub.EndsWith(".img", StringComparison.OrdinalIgnoreCase))
                        {
                            int idx;
                            if (int.TryParse(sub.Substring(0, sub.Length - 4), out idx) && idx >= 1)
                                aocImgs[idx] = e;
                        }
                        else if (slash > 0)
                        {
                            int idx;
                            if (int.TryParse(sub.Substring(0, slash), out idx) && idx >= 1)
                            {
                                List<KeyValuePair<string, CdEntry>> list;
                                if (!aocLoose.TryGetValue(idx, out list))
                                {
                                    list = new List<KeyValuePair<string, CdEntry>>();
                                    aocLoose[idx] = list;
                                }
                                list.Add(new KeyValuePair<string, CdEntry>(sub.Substring(slash + 1), e));
                            }
                        }
                    }
                    else if (name.StartsWith("Shaders/msl/", StringComparison.Ordinal) || name.StartsWith("msl/", StringComparison.Ordinal))
                    {
                        string sub = name.StartsWith("Shaders/msl/", StringComparison.Ordinal)
                            ? name.Substring("Shaders/msl/".Length)
                            : name.Substring("msl/".Length);
                        int slash = sub.IndexOf('/');
                        if (slash < 0 && sub.StartsWith("b-", StringComparison.Ordinal) && sub.EndsWith(".img", StringComparison.OrdinalIgnoreCase))
                        {
                            mslImgs[sub] = e;
                        }
                        else if (slash > 0 && sub.StartsWith("b-", StringComparison.Ordinal))
                        {
                            string dirName = sub.Substring(0, slash);
                            string imgName = dirName + ".img";
                            List<KeyValuePair<string, CdEntry>> list;
                            if (!mslLoose.TryGetValue(imgName, out list))
                            {
                                list = new List<KeyValuePair<string, CdEntry>>();
                                mslLoose[imgName] = list;
                            }
                            list.Add(new KeyValuePair<string, CdEntry>(sub.Substring(slash + 1), e));
                        }
                    }
                    else if (name.StartsWith("Shaders/pso/", StringComparison.Ordinal))
                    {
                        passthrough.Add(new KeyValuePair<string, CdEntry>(name, e));
                    }
                    else if (name.StartsWith("pso/", StringComparison.Ordinal))
                    {
                        passthrough.Add(new KeyValuePair<string, CdEntry>("Shaders/" + name, e));
                    }
                }

                if (romfsImg == null && romfsLoose.Count == 0)
                    throw new InvalidOperationException("输入包中未找到 GameData/romfs/ 或 GameData/romfs.img！");
                if (mslImgs.Count == 0 && mslLoose.Count == 0)
                    throw new InvalidOperationException("输入包中未找到 Shaders/msl/b-*.img 或 Shaders/msl/b-*/！");

                Console.WriteLine(string.Format("      扫描完成：RomFS={0}, AOC={1} 个, MSL={2} 个, PSO透传={3} 个文件",
                    romfsImg != null ? "单镜像(.img)" : (romfsLoose.Count + " 个松散文件"),
                    aocImgs.Count + aocLoose.Count,
                    mslImgs.Count + mslLoose.Count,
                    passthrough.Count));

                Console.WriteLine("[3/4] 正在生成 DMENCFS1 加密资源包...");
                using (Zip64Writer dst = new Zip64Writer(outZipPath))
                {
                    if (romfsImg != null)
                        ReencryptPlainImageEntry(src, romfsImg, dst, "GameData/romfs.img", key32);
                    else
                        WriteEncryptedFromLooseFiles(src, romfsLoose, dst, "GameData/romfs.img", key32);

                    foreach (KeyValuePair<int, CdEntry> kv in aocImgs)
                        ReencryptPlainImageEntry(src, kv.Value, dst, "GameData/aoc/" + kv.Key + ".img", key32);
                    foreach (KeyValuePair<int, List<KeyValuePair<string, CdEntry>>> kv in aocLoose)
                    {
                        if (!aocImgs.ContainsKey(kv.Key))
                            WriteEncryptedFromLooseFiles(src, kv.Value, dst, "GameData/aoc/" + kv.Key + ".img", key32);
                    }

                    foreach (KeyValuePair<string, CdEntry> kv in mslImgs)
                        ReencryptPlainImageEntry(src, kv.Value, dst, "Shaders/msl/" + kv.Key, key32);
                    foreach (KeyValuePair<string, List<KeyValuePair<string, CdEntry>>> kv in mslLoose)
                    {
                        if (!mslImgs.ContainsKey(kv.Key))
                            WriteEncryptedFromLooseFiles(src, kv.Value, dst, "Shaders/msl/" + kv.Key, key32);
                    }

                    for (int i = 0; i < passthrough.Count; i++)
                        dst.CopyRawRenamed(src, passthrough[i].Value, passthrough[i].Key);

                    dst.Finish();
                }
            }

            VerifyEncryptedPack(outZipPath, key32);
        }
        finally
        {
            Array.Clear(key32, 0, key32.Length);
        }
    }
}
'@

if (-not ("BotwPackEncryptor" -as [type])) {
    Add-Type -TypeDefinition $csharpCode -ReferencedAssemblies @('System.IO.Compression')
}

$sw = [System.Diagnostics.Stopwatch]::StartNew()
[BotwPackEncryptor]::ConvertPack($inZip, $outZip, $packKeyHex)
$sw.Stop()

$outGB = [Math]::Round((Get-Item -LiteralPath $outZip).Length / 1GB, 2)
Write-Host ""
Write-Host "全部完成！耗时 $([Math]::Round($sw.Elapsed.TotalSeconds, 1)) 秒。" -ForegroundColor Green
Write-Host "已生成加密资源包: $outZip ($outGB GB)" -ForegroundColor Green
Write-Host ""
Write-Host "使用说明：" -ForegroundColor Cyan
Write-Host "  1) 该加密资源包仅能由注入了相同 PACK_K1/PACK_K2 与 SHADER_K1/SHADER_K2 的加固版轻量外壳读取。" -ForegroundColor Gray
Write-Host "  2) 任何未授权设备、原版 nxnative IPA 或被篡改公钥的 IPA 均无法解析该资源包。" -ForegroundColor Gray
Write-Host "  3) 旧手机如果之前导入过明文版，重新导入本加密包后会自动清理旧松散目录。" -ForegroundColor Gray
