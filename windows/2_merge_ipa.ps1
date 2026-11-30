# Step 2: Decrypt BotW_Core_Upstream.ipa.enc and fuse with local RomFS/DLC into a brand-new Zip64 IPA
# Pure Windows PowerShell 5.1+ / PowerShell 7+ (Zero external dependencies)

$ErrorActionPreference = 'Stop'

if (-not ('NxBotwMerger' -as [type])) {
    $csharp = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;

public static class NxBotwMerger
{
    private static readonly byte[] MAGIC = Encoding.ASCII.GetBytes("NXENC001");
    private const int PBKDF2_ITER = 100000;
    private const ulong L32 = 0xFFFFFFFFUL;
    private const uint L16 = 0xFFFFU;
    private const uint UNIX_DIR_ATTR = (0x41EDu << 16) | 0x10u; // 0040755 + dir
    private const uint UNIX_FILE_ATTR = (0x81A4u << 16);        // 0100644

    private static readonly HashSet<string> ZIP_STORE_EXTS = new HashSet<string>(StringComparer.OrdinalIgnoreCase) {
        ".sstera", ".sbactorpack", ".bfstm", ".sbfres", ".sbmaptex", ".bars", ".sbitemico",
        ".shknm2", ".shktmrb", ".sbeventpack", ".pack", ".sblwp", ".sstats", ".shksc",
        ".smubin", ".ssarc", ".sesetlist", ".webm", ".jpg", ".metallib", ".zs", ".zst", ".png"
    };

    private static readonly uint[] CRC_TABLE = MakeCrcTable();
    private static uint[] MakeCrcTable()
    {
        uint[] t = new uint[256];
        for (uint n = 0; n < 256; n++)
        {
            uint c = n;
            for (int k = 0; k < 8; k++)
                c = ((c & 1) != 0) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            t[n] = c;
        }
        return t;
    }

    private static uint UpdateCrc32(uint crc, byte[] buf, int off, int len)
    {
        uint c = ~crc;
        for (int i = 0; i < len; i++)
            c = CRC_TABLE[(c ^ buf[off + i]) & 0xFF] ^ (c >> 8);
        return ~c;
    }

    public static byte[] Pbkdf2Sha256(byte[] password, byte[] salt, int iterations, int dkLen)
    {
        byte[] output = new byte[dkLen];
        int offset = 0;
        int blockIndex = 1;
        using (HMACSHA256 hmac = new HMACSHA256(password))
        {
            while (offset < dkLen)
            {
                byte[] input = new byte[salt.Length + 4];
                Buffer.BlockCopy(salt, 0, input, 0, salt.Length);
                input[salt.Length + 0] = (byte)(blockIndex >> 24);
                input[salt.Length + 1] = (byte)(blockIndex >> 16);
                input[salt.Length + 2] = (byte)(blockIndex >> 8);
                input[salt.Length + 3] = (byte)(blockIndex);

                byte[] u = hmac.ComputeHash(input);
                byte[] t = (byte[])u.Clone();
                for (int i = 1; i < iterations; i++)
                {
                    u = hmac.ComputeHash(u);
                    for (int j = 0; j < t.Length; j++) t[j] ^= u[j];
                }
                int take = Math.Min(t.Length, dkLen - offset);
                Buffer.BlockCopy(t, 0, output, offset, take);
                offset += take;
                blockIndex++;
            }
        }
        return output;
    }

    public static void DecryptFile(string inFile, string outFile, string password)
    {
        FileInfo fi = new FileInfo(inFile);
        if (!fi.Exists || fi.Length < 88)
            throw new InvalidOperationException("\u52a0\u5bc6\u6587\u4ef6\u4e0d\u5b58\u5728\u6216\u5df2\u635f\u574f: " + inFile);

        byte[] pwBytes = Encoding.UTF8.GetBytes(password.Trim());
        long ctLen = fi.Length - 40 - 32;

        using (FileStream fsIn = new FileStream(inFile, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
        {
            byte[] header = new byte[40];
            if (fsIn.Read(header, 0, 40) != 40) throw new EndOfStreamException();
            for (int i = 0; i < 8; i++)
            {
                if (header[i] != MAGIC[i])
                    throw new InvalidOperationException("\u6587\u4ef6\u5934\u4e0d\u662f NXENC001 \u683c\u5f0f: " + inFile);
            }
            byte[] salt = new byte[16];
            byte[] iv = new byte[16];
            Buffer.BlockCopy(header, 8, salt, 0, 16);
            Buffer.BlockCopy(header, 24, iv, 0, 16);

            byte[] dk = Pbkdf2Sha256(pwBytes, salt, PBKDF2_ITER, 64);
            byte[] aesKey = new byte[32];
            byte[] macKey = new byte[32];
            Buffer.BlockCopy(dk, 0, aesKey, 0, 32);
            Buffer.BlockCopy(dk, 32, macKey, 0, 32);

            using (HMACSHA256 hmac = new HMACSHA256(macKey))
            {
                hmac.TransformBlock(header, 0, 40, null, 0);
                byte[] buf = new byte[4 * 1024 * 1024];
                long rem = ctLen;
                while (rem > 0)
                {
                    int r = fsIn.Read(buf, 0, (int)Math.Min(buf.Length, rem));
                    if (r <= 0) throw new EndOfStreamException();
                    hmac.TransformBlock(buf, 0, r, null, 0);
                    rem -= r;
                }
                hmac.TransformFinalBlock(buf, 0, 0);
                byte[] actualTag = hmac.Hash;
                byte[] expectedTag = new byte[32];
                if (fsIn.Read(expectedTag, 0, 32) != 32) throw new EndOfStreamException();
                int diff = 0;
                for (int i = 0; i < 32; i++) diff |= (actualTag[i] ^ expectedTag[i]);
                if (diff != 0)
                    throw new CryptographicException("HMAC-SHA256 \u6821\u9a8c\u5931\u8d25\uff01\u8bf7\u786e\u8ba4 botw_aes_key.txt \u4e0e GitHub Secret BOTW_AES_KEY \u4e00\u81f4\uff0c\u4e14\u4e0b\u8f7d\u5b8c\u6574\u3002");
            }

            fsIn.Position = 40;
            using (Aes aes = Aes.Create())
            {
                aes.KeySize = 256;
                aes.BlockSize = 128;
                aes.Mode = CipherMode.CBC;
                aes.Padding = PaddingMode.PKCS7;
                aes.Key = aesKey;
                aes.IV = iv;

                using (ICryptoTransform dec = aes.CreateDecryptor())
                using (FileStream fsOut = new FileStream(outFile, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20))
                {
                    if (ctLen <= 0 || (ctLen % 16) != 0)
                        throw new CryptographicException("Invalid AES-CBC ciphertext length: " + ctLen);
                    byte[] inBuf = new byte[4 * 1024 * 1024];
                    byte[] outBuf = new byte[4 * 1024 * 1024 + 64];
                    long rem = ctLen;
                    while (rem > 0)
                    {
                        int want = (int)Math.Min((long)inBuf.Length, rem);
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
                uint sig = br.ReadUInt32();
                if (sig != 0x02014B50u) throw new InvalidDataException("Bad CD entry signature");
                ushort verMade = br.ReadUInt16();
                ushort verNeed = br.ReadUInt16();
                ushort flags = br.ReadUInt16();
                ushort method = br.ReadUInt16();
                ushort dtime = br.ReadUInt16();
                ushort ddate = br.ReadUInt16();
                uint crc = br.ReadUInt32();
                uint csz32 = br.ReadUInt32();
                uint usz32 = br.ReadUInt32();
                ushort nlen = br.ReadUInt16();
                ushort elen = br.ReadUInt16();
                ushort clen = br.ReadUInt16();
                ushort disk = br.ReadUInt16();
                ushort iattr = br.ReadUInt16();
                uint eattr = br.ReadUInt32();
                uint lhoff32 = br.ReadUInt32();

                byte[] nb = br.ReadBytes(nlen);
                byte[] eb = elen > 0 ? br.ReadBytes(elen) : null;
                if (clen > 0) br.ReadBytes(clen);

                ulong usz = usz32;
                ulong csz = csz32;
                ulong lhoff = lhoff32;

                if (eb != null && (usz32 == 0xFFFFFFFFu || csz32 == 0xFFFFFFFFu || lhoff32 == 0xFFFFFFFFu))
                {
                    int ep = 0;
                    while (ep + 4 <= eb.Length)
                    {
                        ushort tag = BitConverter.ToUInt16(eb, ep);
                        ushort tsz = BitConverter.ToUInt16(eb, ep + 2);
                        int dpos = ep + 4;
                        if (dpos + tsz > eb.Length) break;
                        if (tag == 0x0001)
                        {
                            int cur = dpos;
                            if (usz32 == 0xFFFFFFFFu && cur + 8 <= dpos + tsz) { usz = BitConverter.ToUInt64(eb, cur); cur += 8; }
                            if (csz32 == 0xFFFFFFFFu && cur + 8 <= dpos + tsz) { csz = BitConverter.ToUInt64(eb, cur); cur += 8; }
                            if (lhoff32 == 0xFFFFFFFFu && cur + 8 <= dpos + tsz) { lhoff = BitConverter.ToUInt64(eb, cur); cur += 8; }
                            break;
                        }
                        ep += 4 + tsz;
                    }
                }

                CdEntry e = new CdEntry();
                e.Name = Encoding.UTF8.GetString(nb);
                e.Flags = flags;
                e.Method = method;
                e.DosTime = dtime;
                e.DosDate = ddate;
                e.Crc32 = crc;
                e.CompSize = csz;
                e.UncompSize = usz;
                e.ExtAttr = eattr;
                e.LocalHeaderOffset = lhoff;
                list.Add(e);
            }
        }
        return list;
    }

    private sealed class RawZipWriter : IDisposable
    {
        private readonly FileStream _fs;
        private readonly List<byte[]> _cd = new List<byte[]>();
        private readonly HashSet<string> _seen = new HashSet<string>(StringComparer.Ordinal);
        private byte[] _copyBuf = new byte[4 * 1024 * 1024];

        public RawZipWriter(string outPath)
        {
            _fs = new FileStream(outPath, FileMode.Create, FileAccess.ReadWrite, FileShare.None, 1 << 20);
        }

        public bool HasEntry(string name) { return _seen.Contains(name); }
        public int EntryCount { get { return _cd.Count; } }

        private static bool IsAscii(string s)
        {
            for (int i = 0; i < s.Length; i++) if (s[i] > 127) return false;
            return true;
        }

        private static void ToDosTime(DateTime dt, out ushort t, out ushort d)
        {
            if (dt.Year < 1980) { t = 0; d = (ushort)((0 << 9) | (1 << 5) | 1); return; }
            t = (ushort)((dt.Hour << 11) | (dt.Minute << 5) | (dt.Second / 2));
            d = (ushort)(((dt.Year - 1980) << 9) | (dt.Month << 5) | dt.Day);
        }

        public void EnsureParentDirs(string arcName)
        {
            string trimmed = arcName.TrimEnd('/');
            int idx = trimmed.IndexOf('/');
            while (idx > 0)
            {
                string dir = trimmed.Substring(0, idx + 1);
                if (!_seen.Contains(dir))
                {
                    WriteRawEntry(dir, 0, 0x0021, 0, 0, 0, 0, UNIX_DIR_ATTR, null, 0);
                }
                idx = trimmed.IndexOf('/', idx + 1);
            }
        }

        public void CopyCompressedEntry(FileStream srcZip, CdEntry src, string newName, uint extAttrOverride)
        {
            if (_seen.Contains(newName)) return;
            EnsureParentDirs(newName);

            byte[] lhdr = new byte[30];
            srcZip.Position = (long)src.LocalHeaderOffset;
            if (srcZip.Read(lhdr, 0, 30) != 30 || BitConverter.ToUInt32(lhdr, 0) != 0x04034B50u)
                throw new InvalidDataException("Bad local header at " + src.LocalHeaderOffset + " for " + src.Name);
            ushort nl = BitConverter.ToUInt16(lhdr, 26);
            ushort el = BitConverter.ToUInt16(lhdr, 28);
            long dataStart = (long)src.LocalHeaderOffset + 30L + nl + el;

            uint attr = extAttrOverride != 0 ? extAttrOverride : src.ExtAttr;
            if (attr == 0) attr = newName.EndsWith("/") ? UNIX_DIR_ATTR : UNIX_FILE_ATTR;

            WriteRawEntry(newName, src.Method, src.DosDate, src.DosTime, src.Crc32, src.CompSize, src.UncompSize, attr, srcZip, dataStart);
        }

        public void AddDiskFolderTree(string srcFolder, string arcPrefix)
        {
            EnsureParentDirs(arcPrefix + "/");
            if (!_seen.Contains(arcPrefix + "/"))
                WriteRawEntry(arcPrefix + "/", 0, 0x0021, 0, 0, 0, 0, UNIX_DIR_ATTR, null, 0);

            string[] dirs = Directory.GetDirectories(srcFolder, "*", SearchOption.AllDirectories);
            Array.Sort(dirs, StringComparer.Ordinal);
            string rootPrefix = srcFolder.TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
            for (int i = 0; i < dirs.Length; i++)
            {
                string rel = dirs[i].Substring(rootPrefix.Length).Replace('\\', '/');
                string arc = arcPrefix + "/" + rel + "/";
                EnsureParentDirs(arc);
                if (!_seen.Contains(arc))
                    WriteRawEntry(arc, 0, 0x0021, 0, 0, 0, 0, UNIX_DIR_ATTR, null, 0);
            }

            string[] files = Directory.GetFiles(srcFolder, "*", SearchOption.AllDirectories);
            Array.Sort(files, StringComparer.Ordinal);
            for (int i = 0; i < files.Length; i++)
            {
                string fp = files[i];
                string rel = fp.Substring(rootPrefix.Length).Replace('\\', '/');
                string arc = arcPrefix + "/" + rel;
                if (_seen.Contains(arc)) continue;
                EnsureParentDirs(arc);

                FileInfo fi = new FileInfo(fp);
                ushort dtime, ddate;
                ToDosTime(fi.LastWriteTime, out dtime, out ddate);
                ulong usz = (ulong)fi.Length;
                string ext = Path.GetExtension(rel);
                bool storeOnly = usz == 0 || (!string.IsNullOrEmpty(ext) && ZIP_STORE_EXTS.Contains(ext)) || usz > (64UL << 20);

                if (!storeOnly)
                {
                    byte[] raw = File.ReadAllBytes(fp);
                    uint crc = UpdateCrc32(0, raw, 0, raw.Length);
                    using (MemoryStream ms = new MemoryStream())
                    {
                        using (DeflateStream ds = new DeflateStream(ms, CompressionLevel.Optimal, true))
                        {
                            ds.Write(raw, 0, raw.Length);
                        }
                        byte[] comp = ms.ToArray();
                        if (comp.Length < raw.Length)
                        {
                            using (MemoryStream cms = new MemoryStream(comp, false))
                            {
                                WriteStreamEntry(arc, 8, ddate, dtime, crc, (ulong)comp.Length, usz, UNIX_FILE_ATTR, cms);
                            }
                            continue;
                        }
                    }
                    using (MemoryStream rms = new MemoryStream(raw, false))
                    {
                        WriteStreamEntry(arc, 0, ddate, dtime, crc, usz, usz, UNIX_FILE_ATTR, rms);
                    }
                }
                else
                {
                    uint crc = 0;
                    using (FileStream sfs = new FileStream(fp, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
                    {
                        int r;
                        while ((r = sfs.Read(_copyBuf, 0, _copyBuf.Length)) > 0)
                            crc = UpdateCrc32(crc, _copyBuf, 0, r);
                        WriteRawEntry(arc, 0, ddate, dtime, crc, usz, usz, UNIX_FILE_ATTR, sfs, 0);
                    }
                }
            }
        }

        private void WriteStreamEntry(string name, ushort method, ushort ddate, ushort dtime, uint crc, ulong csize, ulong usize, uint extAttr, Stream payload)
        {
            _seen.Add(name);
            ulong lhOff = (ulong)_fs.Position;
            byte[] nb = Encoding.UTF8.GetBytes(name);
            ushort flags = IsAscii(name) ? (ushort)0 : (ushort)0x0800;
            bool z64Local = (usize >= L32 || csize >= L32);
            ushort verLocal = (ushort)(z64Local ? 45 : (method == 8 ? 20 : 10));

            using (BinaryWriter bw = new BinaryWriter(_fs, Encoding.UTF8, true))
            {
                bw.Write(0x04034B50u);
                bw.Write(verLocal);
                bw.Write(flags);
                bw.Write(method);
                bw.Write(dtime);
                bw.Write(ddate);
                bw.Write(crc);
                bw.Write(z64Local ? 0xFFFFFFFFu : (uint)csize);
                bw.Write(z64Local ? 0xFFFFFFFFu : (uint)usize);
                bw.Write((ushort)nb.Length);
                bw.Write((ushort)(z64Local ? 20 : 0));
                bw.Write(nb);
                if (z64Local)
                {
                    bw.Write((ushort)0x0001);
                    bw.Write((ushort)16);
                    bw.Write(usize);
                    bw.Write(csize);
                }
            }
            if (payload != null && csize > 0)
                payload.CopyTo(_fs, 1 << 20);

            RecordCentral(name, nb, flags, method, dtime, ddate, crc, csize, usize, extAttr, lhOff);
        }

        private void WriteRawEntry(string name, ushort method, ushort ddate, ushort dtime, uint crc, ulong csize, ulong usize, uint extAttr, FileStream src, long srcOffset)
        {
            _seen.Add(name);
            ulong lhOff = (ulong)_fs.Position;
            byte[] nb = Encoding.UTF8.GetBytes(name);
            ushort flags = IsAscii(name) ? (ushort)0 : (ushort)0x0800;
            bool z64Local = (usize >= L32 || csize >= L32);
            ushort verLocal = (ushort)(z64Local ? 45 : (method == 8 ? 20 : 10));

            using (BinaryWriter bw = new BinaryWriter(_fs, Encoding.UTF8, true))
            {
                bw.Write(0x04034B50u);
                bw.Write(verLocal);
                bw.Write(flags);
                bw.Write(method);
                bw.Write(dtime);
                bw.Write(ddate);
                bw.Write(crc);
                bw.Write(z64Local ? 0xFFFFFFFFu : (uint)csize);
                bw.Write(z64Local ? 0xFFFFFFFFu : (uint)usize);
                bw.Write((ushort)nb.Length);
                bw.Write((ushort)(z64Local ? 20 : 0));
                bw.Write(nb);
                if (z64Local)
                {
                    bw.Write((ushort)0x0001);
                    bw.Write((ushort)16);
                    bw.Write(usize);
                    bw.Write(csize);
                }
            }

            if (src != null && csize > 0)
            {
                src.Position = srcOffset;
                ulong rem = csize;
                while (rem > 0)
                {
                    int take = (int)Math.Min((ulong)_copyBuf.Length, rem);
                    int r = src.Read(_copyBuf, 0, take);
                    if (r <= 0) throw new EndOfStreamException("Unexpected EOF copying entry " + name);
                    _fs.Write(_copyBuf, 0, r);
                    rem -= (ulong)r;
                }
            }

            RecordCentral(name, nb, flags, method, dtime, ddate, crc, csize, usize, extAttr, lhOff);
        }

        private void RecordCentral(string name, byte[] nb, ushort flags, ushort method, ushort dtime, ushort ddate, uint crc, ulong csize, ulong usize, uint extAttr, ulong lhOff)
        {
            List<ulong> z64Vals = new List<ulong>(3);
            if (usize >= L32) z64Vals.Add(usize);
            if (csize >= L32) z64Vals.Add(csize);
            if (lhOff >= L32) z64Vals.Add(lhOff);

            ushort verNeed = (ushort)(z64Vals.Count > 0 ? 45 : (method == 8 ? 20 : 10));
            ushort extLen = (ushort)(z64Vals.Count > 0 ? (4 + 8 * z64Vals.Count) : 0);

            using (MemoryStream ms = new MemoryStream(46 + nb.Length + extLen))
            using (BinaryWriter bw = new BinaryWriter(ms))
            {
                bw.Write(0x02014B50u);
                bw.Write((ushort)0x031E); // Unix
                bw.Write(verNeed);
                bw.Write(flags);
                bw.Write(method);
                bw.Write(dtime);
                bw.Write(ddate);
                bw.Write(crc);
                bw.Write(csize >= L32 ? 0xFFFFFFFFu : (uint)csize);
                bw.Write(usize >= L32 ? 0xFFFFFFFFu : (uint)usize);
                bw.Write((ushort)nb.Length);
                bw.Write(extLen);
                bw.Write((ushort)0); // comment len
                bw.Write((ushort)0); // disk
                bw.Write((ushort)0); // internal attr
                bw.Write(extAttr);
                bw.Write(lhOff >= L32 ? 0xFFFFFFFFu : (uint)lhOff);
                bw.Write(nb);
                if (z64Vals.Count > 0)
                {
                    bw.Write((ushort)0x0001);
                    bw.Write((ushort)(8 * z64Vals.Count));
                    for (int i = 0; i < z64Vals.Count; i++) bw.Write(z64Vals[i]);
                }
                bw.Flush();
                _cd.Add(ms.ToArray());
            }
        }

        public void Dispose()
        {
            ulong cdOff = (ulong)_fs.Position;
            ulong n = (ulong)_cd.Count;
            ulong cdSize = 0;
            for (int i = 0; i < _cd.Count; i++)
            {
                byte[] b = _cd[i];
                _fs.Write(b, 0, b.Length);
                cdSize += (ulong)b.Length;
            }
            using (BinaryWriter bw = new BinaryWriter(_fs, Encoding.UTF8, true))
            {
                if (n >= L16 || cdOff >= L32 || cdSize >= L32)
                {
                    ulong z64Pos = (ulong)_fs.Position;
                    bw.Write(0x06064B50u);
                    bw.Write(44UL);
                    bw.Write((ushort)0x031E);
                    bw.Write((ushort)45);
                    bw.Write(0u);
                    bw.Write(0u);
                    bw.Write(n);
                    bw.Write(n);
                    bw.Write(cdSize);
                    bw.Write(cdOff);

                    bw.Write(0x07064B50u);
                    bw.Write(0u);
                    bw.Write(z64Pos);
                    bw.Write(1u);
                }
                bw.Write(0x06054B50u);
                bw.Write((ushort)0);
                bw.Write((ushort)0);
                bw.Write((ushort)Math.Min(n, L16));
                bw.Write((ushort)Math.Min(n, L16));
                bw.Write((uint)Math.Min(cdSize, L32));
                bw.Write((uint)Math.Min(cdOff, L32));
                bw.Write((ushort)0);
            }
            _fs.Dispose();
        }
    }

    public static void MergeIntoNewIpa(string coreIpaPath, string donorZipOrNull, string donorAppDirOrNull, string outIpaPath)
    {
        string tmpOut = outIpaPath + ".partial";
        if (File.Exists(tmpOut)) File.Delete(tmpOut);

        using (RawZipWriter writer = new RawZipWriter(tmpOut))
        {
            // 1. Copy all entries from Core Upstream IPA verbatim
            Console.WriteLine("[2/4] \u6b63\u5728\u5199\u5165\u6700\u65b0\u4e0a\u6e38\u6838\u5fc3\u7ec4\u4ef6 (DmIOS + Metal 4 \u7740\u8272\u5668 + iPhone 18 Pro Max \u79bb\u7ebf\u7ba1\u7ebf\u5e93)...");
            using (FileStream fsCore = new FileStream(coreIpaPath, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
            {
                List<CdEntry> coreEntries = ReadCentralDirectory(fsCore);
                for (int i = 0; i < coreEntries.Count; i++)
                {
                    CdEntry ce = coreEntries[i];
                    writer.CopyCompressedEntry(fsCore, ce, ce.Name, ce.ExtAttr);
                }
                Console.WriteLine(string.Format("      \u5df2\u5199\u5165\u4e0a\u6e38\u6838\u5fc3\u6761\u76ee {0} \u4e2a", coreEntries.Count));
            }

            // 2. Append romfs/ and aoc/ from donor archive (raw stream) or folder
            if (!string.IsNullOrEmpty(donorZipOrNull) && File.Exists(donorZipOrNull))
            {
                Console.WriteLine("[3/4] \u6b63\u5728\u4ece\u672c\u5730\u539f\u5305\u9ad8\u901f\u76f4\u901a\u5408\u5e76 RomFS \u4e0e DLC (\u514d\u91cd\u538b\u7f29)...");
                using (FileStream fsDonor = new FileStream(donorZipOrNull, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
                {
                    List<CdEntry> donorEntries = ReadCentralDirectory(fsDonor);
                    string appPrefix = null;
                    for (int i = 0; i < donorEntries.Count; i++)
                    {
                        string nm = donorEntries[i].Name;
                        if (nm.StartsWith("Payload/", StringComparison.Ordinal) && nm.IndexOf(".app/romfs/", StringComparison.Ordinal) > 0)
                        {
                            int idx = nm.IndexOf(".app/", StringComparison.Ordinal);
                            appPrefix = nm.Substring(0, idx + 5);
                            break;
                        }
                    }
                    if (appPrefix == null)
                        throw new InvalidDataException("\u539f\u5305\u4e2d\u672a\u627e\u5230 Payload/*.app/romfs/ \u76ee\u5f55: " + donorZipOrNull);

                    int copied = 0;
                    for (int i = 0; i < donorEntries.Count; i++)
                    {
                        CdEntry de = donorEntries[i];
                        if (!de.Name.StartsWith(appPrefix, StringComparison.Ordinal)) continue;
                        string sub = de.Name.Substring(appPrefix.Length);
                        if (sub.StartsWith("romfs/", StringComparison.Ordinal) || sub == "romfs" ||
                            sub.StartsWith("aoc/", StringComparison.Ordinal) || sub == "aoc" ||
                            sub.StartsWith("html/", StringComparison.Ordinal) || sub == "html")
                        {
                            string newName = "Payload/DmIOS.app/" + sub;
                            uint attr = newName.EndsWith("/") ? UNIX_DIR_ATTR : UNIX_FILE_ATTR;
                            writer.CopyCompressedEntry(fsDonor, de, newName, attr);
                            copied++;
                            if (copied % 15000 == 0)
                                Console.WriteLine(string.Format("      \u5df2\u5408\u5e76 {0:N0} \u4e2a\u6e38\u620f\u8d44\u6e90\u6761\u76ee...", copied));
                        }
                    }
                    Console.WriteLine(string.Format("      RomFS/DLC \u76f4\u901a\u5408\u5e76\u5b8c\u6210\uff0c\u5171 {0:N0} \u4e2a\u6761\u76ee", copied));
                }
            }
            else if (!string.IsNullOrEmpty(donorAppDirOrNull) && Directory.Exists(donorAppDirOrNull))
            {
                Console.WriteLine("[3/4] \u6b63\u5728\u4ece\u89e3\u538b\u7684 Payload \u76ee\u5f55\u6253\u5305 RomFS \u4e0e DLC...");
                string romDir = Path.Combine(donorAppDirOrNull, "romfs");
                if (!Directory.Exists(romDir)) throw new DirectoryNotFoundException("Missing romfs in " + donorAppDirOrNull);
                writer.AddDiskFolderTree(romDir, "Payload/DmIOS.app/romfs");
                string aocDir = Path.Combine(donorAppDirOrNull, "aoc");
                if (Directory.Exists(aocDir)) writer.AddDiskFolderTree(aocDir, "Payload/DmIOS.app/aoc");
                string htmlDir = Path.Combine(donorAppDirOrNull, "html");
                if (Directory.Exists(htmlDir)) writer.AddDiskFolderTree(htmlDir, "Payload/DmIOS.app/html");
            }
            else
            {
                throw new InvalidOperationException("\u672a\u627e\u5230\u53ef\u7528\u7684\u539f\u5305 (.ipa/.zip) \u6216 Payload \u6587\u4ef6\u5939\uff01");
            }
        }

        // 3. Verify final Zip64 IPA before publishing
        Console.WriteLine("[4/4] \u6b63\u5728\u6821\u9a8c\u5168\u65b0 IPA \u5b8c\u6574\u6027...");
        using (FileStream fsCheck = new FileStream(tmpOut, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
        {
            List<CdEntry> all = ReadCentralDirectory(fsCheck);
            bool hasExe = false, hasMarker = false, hasPso = false, hasMsl = false;
            uint exeMode = 0;
            for (int i = 0; i < all.Count; i++)
            {
                CdEntry e = all[i];
                if (e.Name == "Payload/DmIOS.app/DmIOS") { hasExe = true; exeMode = (e.ExtAttr >> 16) & 0x1FFu; }
                else if (e.Name.Equals("Payload/DmIOS.app/romfs/Pack/Bootup_Graphics.pack", StringComparison.OrdinalIgnoreCase)) hasMarker = true;
                else if (e.Name.StartsWith("Payload/DmIOS.app/pso/", StringComparison.Ordinal) && e.Name.EndsWith(".mtl4a", StringComparison.Ordinal)) hasPso = true;
                else if (e.Name.StartsWith("Payload/DmIOS.app/msl/", StringComparison.Ordinal)) hasMsl = true;
            }
            if (!hasExe || (exeMode & 0x49u) == 0)
                throw new InvalidDataException("DmIOS executable missing or lacks Unix +x permission!");
            if (!hasMarker)
                throw new InvalidDataException("Merged IPA is missing Payload/DmIOS.app/romfs/Pack/Bootup_Graphics.pack!");
            if (!hasMsl)
                throw new InvalidDataException("Merged IPA is missing Payload/DmIOS.app/msl/ shader library!");
            Console.WriteLine(string.Format("      \u6821\u9a8c\u901a\u8fc7\uff1a\u603b\u6761\u76ee {0:N0}\uff0cDmIOS \u6743\u9650 0{1}\uff0cMetal 4 \u79bb\u7ebf\u7ba1\u7ebf\u5e93={2}",
                all.Count, Convert.ToString(exeMode, 8), hasPso ? "\u5df2\u5185\u7f6e" : "\u672a\u542f\u7528"));
        }

        if (File.Exists(outIpaPath)) File.Delete(outIpaPath);
        File.Move(tmpOut, outIpaPath);
    }
}
'@
    Add-Type -TypeDefinition $csharp -ReferencedAssemblies @('System.IO.Compression', 'System.IO.Compression.FileSystem')
}

$BotwDir = 'C:\Users\Administrator\Desktop\botw'
if (-not (Test-Path $BotwDir)) {
    $BotwDir = Read-Host "Enter your botw folder path (e.g. C:\Users\Administrator\Desktop\botw)"
}

$KeyFile = Join-Path $BotwDir 'botw_aes_key.txt'
if (Test-Path $KeyFile) {
    $AesKey = (Get-Content -Raw $KeyFile).Trim()
} else {
    $AesKey = (Read-Host "Enter your BOTW_AES_KEY").Trim()
}

# Locate BotW_Core_Upstream.ipa.enc (or GitHub Actions artifact BotW_Core_Upstream*.zip) in botw folder or Downloads
$SearchDirs = @($BotwDir, (Join-Path $env:USERPROFILE 'Downloads'))
$EncPath = $null
foreach ($d in $SearchDirs) {
    if (-not (Test-Path $d)) { continue }
    $direct = Join-Path $d 'BotW_Core_Upstream.ipa.enc'
    if (Test-Path $direct) { $EncPath = $direct; break }
    $artZips = Get-ChildItem -Path $d -Filter 'BotW_Core_Upstream*.zip' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    if ($artZips) {
        $uzPath = Join-Path $BotwDir 'BotW_Core_Upstream.ipa.enc'
        Write-Host ("Extracting BotW_Core_Upstream.ipa.enc from " + $artZips[0].FullName + " ...")
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $za = [System.IO.Compression.ZipFile]::OpenRead($artZips[0].FullName)
        try {
            $ent = $za.GetEntry('BotW_Core_Upstream.ipa.enc')
            if ($ent) {
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($ent, $uzPath, $true)
                $EncPath = $uzPath
                break
            }
        } finally {
            $za.Dispose()
        }
    }
}

if (-not $EncPath) {
    $EncPath = Read-Host "Enter full path to downloaded BotW_Core_Upstream.zip or BotW_Core_Upstream.ipa.enc"
    if ($EncPath.EndsWith('.zip', [System.StringComparison]::OrdinalIgnoreCase)) {
        $uzPath = Join-Path $BotwDir 'BotW_Core_Upstream.ipa.enc'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $za = [System.IO.Compression.ZipFile]::OpenRead($EncPath)
        try {
            $ent = $za.GetEntry('BotW_Core_Upstream.ipa.enc')
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($ent, $uzPath, $true)
            $EncPath = $uzPath
        } finally {
            $za.Dispose()
        }
    }
}

$CoreIpaTmp = Join-Path $BotwDir 'BotW_Core_Upstream_tmp.ipa'
Write-Host "[1/4] Decrypting BotW_Core_Upstream.ipa.enc ..."
[NxBotwMerger]::DecryptFile($EncPath, $CoreIpaTmp, $AesKey)

# Find donor IPA/ZIP (> 5 GB, excluding our output) or fallback to Payload/*.app folder
$OutIpa = Join-Path $BotwDir 'BotW_18PM_Upstream_60fps.ipa'
$DonorZip = $null
$BigArchives = Get-ChildItem -Path $BotwDir -File -ErrorAction SilentlyContinue |
    Where-Object { ($_.Extension -ieq '.ipa' -or $_.Extension -ieq '.zip') -and $_.Length -gt 5GB -and $_.FullName -ne $OutIpa -and $_.Name -notlike '*Optimized*' } |
    Sort-Object Length -Descending
if (-not $BigArchives) {
    $BigArchives = Get-ChildItem -Path $BotwDir -File -ErrorAction SilentlyContinue |
        Where-Object { ($_.Extension -ieq '.ipa' -or $_.Extension -ieq '.zip') -and $_.Length -gt 5GB -and $_.FullName -ne $OutIpa } |
        Sort-Object Length -Descending
}
if ($BigArchives) {
    $DonorZip = $BigArchives[0].FullName
    Write-Host ("      Using donor archive for RomFS/DLC: " + $DonorZip)
}

$DonorApp = $null
if (-not $DonorZip) {
    $PayloadDirs = Get-ChildItem -Path $BotwDir -Directory -Recurse -Filter '*.app' -ErrorAction SilentlyContinue |
        Where-Object { (Test-Path (Join-Path $_.FullName 'romfs\Pack\Bootup_Graphics.pack')) }
    if ($PayloadDirs) { $DonorApp = $PayloadDirs[0].FullName }
}

try {
    [NxBotwMerger]::MergeIntoNewIpa($CoreIpaTmp, $DonorZip, $DonorApp, $OutIpa)
} finally {
    if (Test-Path $CoreIpaTmp) { Remove-Item -Force $CoreIpaTmp }
}

$FinalGb = [Math]::Round((Get-Item $OutIpa).Length / 1GB, 2)
Write-Host ""
Write-Host "================================================================" -ForegroundColor Green
Write-Host ("SUCCESS! Brand-new fused IPA ready: " + $OutIpa + " (" + $FinalGb + " GB)") -ForegroundColor Cyan
Write-Host "Sign with Sideloadly / AltStore / Feather / LiveContainer (enable Increased Memory Limit) and install!" -ForegroundColor Yellow
Write-Host "================================================================" -ForegroundColor Green
