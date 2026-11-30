# Step 1: Extract core modules & shader containers from local BotW IPA/Payload and encrypt with AES-256
# Pure Windows PowerShell 5.1+ / PowerShell 7+ (Zero external dependencies)

$ErrorActionPreference = 'Stop'

if (-not ('NxBotwExtractor' -as [type])) {
    $csharp = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;

public static class NxBotwExtractor
{
    private static readonly byte[] MAGIC = Encoding.ASCII.GetBytes("NXENC001");
    private const int PBKDF2_ITER = 100000;

    private static readonly HashSet<string> SHADER_EXTS = new HashSet<string>(StringComparer.OrdinalIgnoreCase) {
        ".sbfsha", ".bfsha", ".sharcb", ".sharc", ".sesetlist", ".esetb",
        ".sblarc", ".blarc", ".glslc", ".bshdat"
    };

    private static readonly string[] SARC_KEYWORDS = new string[] {
        ".sbfsha", ".bfsha", ".sharcb", ".sharc", ".sesetlist", ".esetb",
        ".sblarc", ".blarc", "BNSH", "BAHS"
    };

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

    public static void EncryptFile(string inFile, string outFile, string password)
    {
        byte[] pwBytes = Encoding.UTF8.GetBytes(password.Trim());
        byte[] salt = new byte[16];
        byte[] iv = new byte[16];
        using (RandomNumberGenerator rng = RandomNumberGenerator.Create())
        {
            rng.GetBytes(salt);
            rng.GetBytes(iv);
        }
        byte[] dk = Pbkdf2Sha256(pwBytes, salt, PBKDF2_ITER, 64);
        byte[] aesKey = new byte[32];
        byte[] macKey = new byte[32];
        Buffer.BlockCopy(dk, 0, aesKey, 0, 32);
        Buffer.BlockCopy(dk, 32, macKey, 0, 32);

        using (FileStream fsOut = new FileStream(outFile, FileMode.Create, FileAccess.ReadWrite, FileShare.None, 1 << 20))
        {
            fsOut.Write(MAGIC, 0, MAGIC.Length);
            fsOut.Write(salt, 0, salt.Length);
            fsOut.Write(iv, 0, iv.Length);

            using (Aes aes = Aes.Create())
            {
                aes.KeySize = 256;
                aes.BlockSize = 128;
                aes.Mode = CipherMode.CBC;
                aes.Padding = PaddingMode.PKCS7;
                aes.Key = aesKey;
                aes.IV = iv;

                using (ICryptoTransform enc = aes.CreateEncryptor())
                using (FileStream fsIn = new FileStream(inFile, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
                {
                    byte[] inBuf = new byte[4 * 1024 * 1024];
                    byte[] outBuf = new byte[4 * 1024 * 1024 + 64];
                    int carry = 0;
                    while (true)
                    {
                        int r = fsIn.Read(inBuf, carry, inBuf.Length - carry);
                        int total = carry + r;
                        if (r == 0)
                        {
                            byte[] tail = enc.TransformFinalBlock(inBuf, 0, total);
                            if (tail.Length > 0) fsOut.Write(tail, 0, tail.Length);
                            break;
                        }
                        int blocksLen = (total / 16) * 16;
                        // Keep at least 16 bytes if aligned so TransformFinalBlock handles final block cleanly, or process all full blocks
                        if (blocksLen > 0)
                        {
                            int n = enc.TransformBlock(inBuf, 0, blocksLen, outBuf, 0);
                            if (n > 0) fsOut.Write(outBuf, 0, n);
                        }
                        carry = total - blocksLen;
                        if (carry > 0) Buffer.BlockCopy(inBuf, blocksLen, inBuf, 0, carry);
                    }
                }
            }

            fsOut.Flush();
            fsOut.Position = 0;
            using (HMACSHA256 hmac = new HMACSHA256(macKey))
            {
                byte[] buf = new byte[4 * 1024 * 1024];
                int read;
                while ((read = fsOut.Read(buf, 0, buf.Length)) > 0)
                {
                    hmac.TransformBlock(buf, 0, read, null, 0);
                }
                hmac.TransformFinalBlock(buf, 0, 0);
                byte[] tag = hmac.Hash;
                fsOut.Write(tag, 0, tag.Length);
            }
        }
    }

    private struct SectSlice
    {
        public long FileOffset;
        public long Size;
        public uint Flags;
    }

    private static uint Swap32(uint v)
    {
        return ((v & 0x000000FFu) << 24) | ((v & 0x0000FF00u) << 8) | ((v & 0x00FF0000u) >> 8) | ((v & 0xFF000000u) >> 24);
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

    private static Dictionary<string, SectSlice> ParseMachOSections(string filePath)
    {
        FileInfo fi = new FileInfo(filePath);
        if (!fi.Exists || fi.Length < 4096) return null;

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
                if (nfat > 16) return null;
                bool found = false;
                for (uint i = 0; i < nfat; i++)
                {
                    uint cputype = br.ReadUInt32();
                    uint cpusub = br.ReadUInt32();
                    uint off = br.ReadUInt32();
                    uint sz = br.ReadUInt32();
                    uint align = br.ReadUInt32();
                    if (be) { cputype = Swap32(cputype); off = Swap32(off); }
                    if (cputype == 0x0100000Cu) { sliceOff = off; found = true; break; }
                }
                if (!found) return null;
                fs.Position = sliceOff;
                magic = br.ReadUInt32();
            }
            else if (magic == 0xBFBAFECA || magic == 0xCAFEBABF)
            {
                bool be = (magic == 0xBFBAFECA);
                uint nfat = br.ReadUInt32();
                if (be) nfat = Swap32(nfat);
                if (nfat > 16) return null;
                bool found = false;
                for (uint i = 0; i < nfat; i++)
                {
                    uint cputype = br.ReadUInt32();
                    uint cpusub = br.ReadUInt32();
                    ulong off = br.ReadUInt64();
                    ulong sz = br.ReadUInt64();
                    uint align = br.ReadUInt32();
                    uint rsv = br.ReadUInt32();
                    if (be) { cputype = Swap32(cputype); off = Swap64(off); }
                    if (cputype == 0x0100000Cu) { sliceOff = (long)off; found = true; break; }
                }
                if (!found) return null;
                fs.Position = sliceOff;
                magic = br.ReadUInt32();
            }

            if (magic != 0xFEEDFACFu) return null;

            uint cpu = br.ReadUInt32();
            uint sub = br.ReadUInt32();
            uint filetype = br.ReadUInt32();
            uint ncmds = br.ReadUInt32();
            uint sizeofcmds = br.ReadUInt32();
            uint flags = br.ReadUInt32();
            uint reserved = br.ReadUInt32();

            if (sizeofcmds > 16 * 1024 * 1024 || sliceOff + 32 + sizeofcmds > fs.Length) return null;
            byte[] cmds = br.ReadBytes((int)sizeofcmds);
            Dictionary<string, SectSlice> map = new Dictionary<string, SectSlice>(StringComparer.Ordinal);
            int pos = 0;
            for (uint c = 0; c < ncmds && pos + 8 <= cmds.Length; c++)
            {
                uint cmd = BitConverter.ToUInt32(cmds, pos);
                uint cmdsize = BitConverter.ToUInt32(cmds, pos + 4);
                if (cmdsize < 8 || pos + cmdsize > cmds.Length) break;
                if (cmd == 0x19u && cmdsize >= 72) // LC_SEGMENT_64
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

    private static bool SarcHasShaderNames(string filePath)
    {
        try
        {
            using (FileStream fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                if (fs.Length < 0x20) return false;
                byte[] hdr = new byte[0x14];
                if (fs.Read(hdr, 0, 0x14) != 0x14) return false;
                if (hdr[0] != (byte)'S' || hdr[1] != (byte)'A' || hdr[2] != (byte)'R' || hdr[3] != (byte)'C')
                    return false;
                bool le = (hdr[6] == 0xFF && hdr[7] == 0xFE);
                bool be = (hdr[6] == 0xFE && hdr[7] == 0xFF);
                if (!le && !be) return false;
                uint doff = BitConverter.ToUInt32(hdr, 12);
                if (be) doff = Swap32(doff);
                if (doff <= 0x14 || doff > 8 * 1024 * 1024 || doff > fs.Length) return false;
                int tableLen = (int)doff - 0x14;
                byte[] tab = new byte[tableLen];
                int got = 0;
                while (got < tableLen)
                {
                    int r = fs.Read(tab, got, tableLen - got);
                    if (r <= 0) break;
                    got += r;
                }
                string text = Encoding.ASCII.GetString(tab, 0, got);
                for (int i = 0; i < SARC_KEYWORDS.Length; i++)
                {
                    if (text.IndexOf(SARC_KEYWORDS[i], StringComparison.OrdinalIgnoreCase) >= 0)
                        return true;
                }
                return false;
            }
        }
        catch
        {
            return false;
        }
    }

    private static void AddFileToZip(ZipArchive zip, string entryName, string srcPath, CompressionLevel level)
    {
        ZipArchiveEntry ent = zip.CreateEntry(entryName.Replace('\\', '/'), level);
        using (Stream dst = ent.Open())
        using (FileStream src = new FileStream(srcPath, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 18))
        {
            src.CopyTo(dst, 1 << 18);
        }
    }

    private static bool ShouldIncludeRomfsFile(string relUnix, string fullPath)
    {
        if (relUnix.Equals("Pack/Bootup_Graphics.pack", StringComparison.OrdinalIgnoreCase) ||
            relUnix.Equals("Pack/TitleBG.pack", StringComparison.OrdinalIgnoreCase) ||
            relUnix.Equals("Pack/Bootup.pack", StringComparison.OrdinalIgnoreCase))
            return true;

        if (relUnix.StartsWith("Shader/", StringComparison.OrdinalIgnoreCase) ||
            relUnix.StartsWith("Effect/", StringComparison.OrdinalIgnoreCase) ||
            relUnix.StartsWith("Layout/", StringComparison.OrdinalIgnoreCase))
            return true;

        string ext = Path.GetExtension(relUnix);
        if (!string.IsNullOrEmpty(ext) && SHADER_EXTS.Contains(ext))
            return true;

        if (string.Equals(ext, ".pack", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(ext, ".sarc", StringComparison.OrdinalIgnoreCase))
        {
            return SarcHasShaderNames(fullPath);
        }
        return false;
    }

    public static string FindAppFolder(string rootDir)
    {
        if (!Directory.Exists(rootDir)) return null;
        string directPayload = Path.Combine(rootDir, "Payload");
        if (Directory.Exists(directPayload))
        {
            string[] apps = Directory.GetDirectories(directPayload, "*.app", SearchOption.TopDirectoryOnly);
            for (int i = 0; i < apps.Length; i++)
            {
                if (Directory.Exists(Path.Combine(apps[i], "dm")) && Directory.Exists(Path.Combine(apps[i], "romfs")))
                    return apps[i];
            }
        }
        string[] subDirs = Directory.GetDirectories(rootDir, "*.app", SearchOption.AllDirectories);
        for (int i = 0; i < subDirs.Length; i++)
        {
            if (Directory.Exists(Path.Combine(subDirs[i], "dm")) && Directory.Exists(Path.Combine(subDirs[i], "romfs")))
                return subDirs[i];
        }
        return null;
    }

    public static void BuildEncryptedInputFromApp(string appDir, string outZipTmp, string outEnc, string password)
    {
        Console.WriteLine("[1/4] \u6b63\u5728\u626b\u63cf App \u76ee\u5f55: " + appDir);
        string dmDir = Path.Combine(appDir, "dm");
        string romfsDir = Path.Combine(appDir, "romfs");
        string aocDir = Path.Combine(appDir, "aoc");

        if (!File.Exists(Path.Combine(romfsDir, "Pack", "Bootup_Graphics.pack")))
            throw new InvalidOperationException("romfs/Pack/Bootup_Graphics.pack \u4e0d\u5b58\u5728\uff0c\u8bf7\u786e\u8ba4 Payload \u5df2\u5b8c\u6574\u89e3\u538b\uff01");

        // Find Mach-O holding __dmmainx0 or __dmp0mainx0
        List<string> candidates = new List<string>();
        candidates.AddRange(Directory.GetFiles(appDir, "*", SearchOption.TopDirectoryOnly));
        string fwDir = Path.Combine(appDir, "Frameworks");
        if (Directory.Exists(fwDir))
            candidates.AddRange(Directory.GetFiles(fwDir, "*", SearchOption.AllDirectories));

        string machoPath = null;
        Dictionary<string, SectSlice> sects = null;
        string tag = "";
        for (int i = 0; i < candidates.Count; i++)
        {
            string p = candidates[i];
            string ext = Path.GetExtension(p).ToLowerInvariant();
            if (ext == ".plist" || ext == ".png" || ext == ".jpg" || ext == ".car" || ext == ".json" || ext == ".tsv")
                continue;
            Dictionary<string, SectSlice> m = ParseMachOSections(p);
            if (m == null) continue;
            if (m.ContainsKey("__TEXT,__dmmainx0")) { machoPath = p; sects = m; tag = ""; break; }
            if (m.ContainsKey("__TEXT,__dmp0mainx0")) { machoPath = p; sects = m; tag = "p0"; break; }
        }
        if (machoPath == null)
            throw new InvalidOperationException("\u672a\u5728 Payload/*.app \u4e2d\u627e\u5230\u5185\u5d4c\u7684 Switch \u6a21\u5757\u6bb5 (__dmmainx0)\uff01");

        Console.WriteLine("      \u5df2\u5b9a\u4f4d\u4e3b\u7a0b\u5e8f\u6a21\u5757\u8f7d\u4f53: " + Path.GetFileName(machoPath));

        if (File.Exists(outZipTmp)) File.Delete(outZipTmp);
        using (FileStream zfs = new FileStream(outZipTmp, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20))
        using (ZipArchive zip = new ZipArchive(zfs, ZipArchiveMode.Create, false))
        {
            string[] mods = new string[] { "main", "subsdk0", "sdk" };
            using (FileStream mfs = new FileStream(machoPath, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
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
                        throw new InvalidOperationException("\u7f3a\u5c11\u6a21\u5757\u6bb5: " + mod);

                    List<SectSlice> parts = new List<SectSlice>();
                    parts.Add(sects[k0]);
                    parts.Add(sects[kw]);
                    parts.Add(sects[k1]);
                    if (sects.ContainsKey(k2)) parts.Add(sects[k2]);

                    ZipArchiveEntry binEnt = zip.CreateEntry("patched/" + mod + ".patched.bin", CompressionLevel.Fastest);
                    long totalBytes = 0;
                    using (Stream dst = binEnt.Open())
                    {
                        for (int pIdx = 0; pIdx < parts.Count; pIdx++)
                        {
                            SectSlice sl = parts[pIdx];
                            totalBytes += sl.Size;
                            if ((sl.Flags & 0xFFu) == 1u) // S_ZEROFILL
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
                                    if (r <= 0) throw new EndOfStreamException("\u8bfb\u53d6 Mach-O \u6bb5\u63d0\u524d\u7ed3\u675f: " + mod);
                                    dst.Write(copyBuf, 0, r);
                                    rem -= r;
                                }
                            }
                        }
                    }
                    Console.WriteLine(string.Format("      \u5df2\u63d0\u53d6 {0}.patched.bin ({1:F2} MB)", mod, totalBytes / 1048576.0));

                    string[] tsvKinds = new string[] { "fixups", "gates", "cuts", "obs" };
                    for (int tIdx = 0; tIdx < tsvKinds.Length; tIdx++)
                    {
                        string tk = tsvKinds[tIdx];
                        string p1 = Path.Combine(dmDir, mod + "." + tk + ".tsv");
                        string p2 = Path.Combine(dmDir, "p0", mod + "." + tk + ".tsv");
                        string chosen = File.Exists(p1) ? p1 : (File.Exists(p2) ? p2 : null);
                        if (chosen != null)
                        {
                            AddFileToZip(zip, "patched/" + mod + "." + tk + ".tsv", chosen, CompressionLevel.Fastest);
                        }
                        else if (tk == "fixups" || tk == "gates")
                        {
                            throw new FileNotFoundException("\u7f3a\u5c11\u5fc5\u9700\u7684\u91cd\u5199\u8868: " + p1);
                        }
                    }
                }
            }

            // Copy metadata (control.nacp, Info.plist, icons, Assets.car)
            string nacpPath = Path.Combine(dmDir, "control.nacp");
            if (!File.Exists(nacpPath)) nacpPath = Path.Combine(appDir, "control.nacp");
            if (File.Exists(nacpPath)) AddFileToZip(zip, "meta/control.nacp", nacpPath, CompressionLevel.Fastest);

            string infoPlist = Path.Combine(appDir, "Info.plist");
            if (File.Exists(infoPlist)) AddFileToZip(zip, "meta/Info.plist", infoPlist, CompressionLevel.Fastest);

            string assetsCar = Path.Combine(appDir, "Assets.car");
            if (File.Exists(assetsCar)) AddFileToZip(zip, "meta/Assets.car", assetsCar, CompressionLevel.NoCompression);

            string[] rootImgs = Directory.GetFiles(appDir, "*", SearchOption.TopDirectoryOnly);
            for (int i = 0; i < rootImgs.Length; i++)
            {
                string ext = Path.GetExtension(rootImgs[i]).ToLowerInvariant();
                if (ext == ".png" || ext == ".jpg")
                    AddFileToZip(zip, "meta/" + Path.GetFileName(rootImgs[i]), rootImgs[i], CompressionLevel.NoCompression);
            }

            // Scan romfs for shader-carrying files
            Console.WriteLine("[2/4] \u6b63\u5728\u7b5b\u9009 RomFS \u4e2d\u7684\u7740\u8272\u5668\u8d44\u6e90\u5305 (\u65e0\u9700\u6253\u5305 15 GB \u8d34\u56fe/\u97f3\u9891)...");
            int romCount = 0;
            long romBytes = 0;
            string[] allRomFiles = Directory.GetFiles(romfsDir, "*", SearchOption.AllDirectories);
            string romPrefix = romfsDir.TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
            for (int i = 0; i < allRomFiles.Length; i++)
            {
                string fp = allRomFiles[i];
                if (!fp.StartsWith(romPrefix, StringComparison.OrdinalIgnoreCase)) continue;
                string rel = fp.Substring(romPrefix.Length).Replace('\\', '/');
                if (ShouldIncludeRomfsFile(rel, fp))
                {
                    AddFileToZip(zip, "romfs/" + rel, fp, CompressionLevel.NoCompression);
                    romCount++;
                    romBytes += new FileInfo(fp).Length;
                }
            }
            Console.WriteLine(string.Format("      \u5df2\u7cbe\u51c6\u63d0\u53d6 {0} \u4e2a\u7740\u8272\u5668\u76f8\u5173\u6587\u4ef6 (\u5171 {1:F1} MB)", romCount, romBytes / 1048576.0));

            if (Directory.Exists(aocDir))
            {
                string[] allAocFiles = Directory.GetFiles(aocDir, "*", SearchOption.AllDirectories);
                string aocPrefix = aocDir.TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
                int aocCount = 0;
                for (int i = 0; i < allAocFiles.Length; i++)
                {
                    string fp = allAocFiles[i];
                    if (!fp.StartsWith(aocPrefix, StringComparison.OrdinalIgnoreCase)) continue;
                    string rel = fp.Substring(aocPrefix.Length).Replace('\\', '/');
                    int slash = rel.IndexOf('/');
                    string subRel = slash >= 0 ? rel.Substring(slash + 1) : rel;
                    if (ShouldIncludeRomfsFile(subRel, fp))
                    {
                        AddFileToZip(zip, "aoc/" + rel, fp, CompressionLevel.NoCompression);
                        aocCount++;
                    }
                }
                if (aocCount > 0)
                    Console.WriteLine(string.Format("      \u5df2\u63d0\u53d6 DLC \u7740\u8272\u5668\u6587\u4ef6 {0} \u4e2a", aocCount));
            }
        }

        Console.WriteLine("[3/4] \u6b63\u5728\u4f7f\u7528 AES-256-CBC + HMAC-SHA256 \u52a0\u5bc6\u751f\u6210 botw_input.enc...");
        EncryptFile(outZipTmp, outEnc, password);
        File.Delete(outZipTmp);
        double encMb = new FileInfo(outEnc).Length / 1048576.0;
        Console.WriteLine(string.Format("[4/4] \u5b8c\u6210\uff01\u52a0\u5bc6\u5305\u5df2\u751f\u6210: {0} ({1:F1} MB)", outEnc, encMb));
    }
}
'@
    Add-Type -TypeDefinition $csharp -ReferencedAssemblies @('System.IO.Compression', 'System.IO.Compression.FileSystem')
}

$BotwDir = 'C:\Users\Administrator\Desktop\botw'
if (-not (Test-Path $BotwDir)) {
    $BotwDir = Read-Host "Enter your botw folder path (e.g. C:\Users\Administrator\Desktop\botw)"
}

$AppDir = [NxBotwExtractor]::FindAppFolder($BotwDir)
if (-not $AppDir) {
    throw "Could not find unpacked Payload\*.app with dm/ and romfs/ inside $BotwDir. Please make sure the unzipped Payload folder is inside $BotwDir."
}

$KeyFile = Join-Path $BotwDir 'botw_aes_key.txt'
if (Test-Path $KeyFile) {
    $AesKey = (Get-Content -Raw $KeyFile).Trim()
} else {
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($bytes)
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $bytes) { [void]$sb.Append($chars[$b % $chars.Length]) }
    $AesKey = $sb.ToString()
    [System.IO.File]::WriteAllText($KeyFile, $AesKey, [System.Text.Encoding]::ASCII)
}

$TmpZip = Join-Path $BotwDir 'botw_input_tmp.zip'
$OutEnc = Join-Path $BotwDir 'botw_input.enc'

[NxBotwExtractor]::BuildEncryptedInputFromApp($AppDir, $TmpZip, $OutEnc, $AesKey)

Write-Host ""
Write-Host "================================================================" -ForegroundColor Green
Write-Host ("AES-256 Key (saved to " + $KeyFile + "):") -ForegroundColor Yellow
Write-Host $AesKey -ForegroundColor Cyan
Write-Host ""
Write-Host ("Encrypted Upload File: " + $OutEnc) -ForegroundColor Yellow
Write-Host "================================================================" -ForegroundColor Green
