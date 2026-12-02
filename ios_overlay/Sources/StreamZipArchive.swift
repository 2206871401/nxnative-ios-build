import Darwin
import Foundation

enum StreamZipError: LocalizedError {
    case openFailed(String)
    case invalidArchive(String)
    case unsupportedMethod(UInt16, String)
    case ioFailed(String)
    case crcMismatch(String)
    case unsafePath(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .openFailed(let p): return "无法打开文件：\(p)"
        case .invalidArchive(let m): return "ZIP 压缩包格式无效：\(m)"
        case .unsupportedMethod(let m, let n): return "不支持的压缩方式 (\(m))：\(n)"
        case .ioFailed(let m): return "磁盘读写失败：\(m)"
        case .crcMismatch(let n): return "文件校验失败（已损坏）：\(n)"
        case .unsafePath(let n): return "检测到不安全的路径：\(n)"
        case .cancelled: return "操作已取消"
        }
    }
}

struct StreamZipEntry {
    let name: String
    let method: UInt16
    let crc32: UInt32
    let compSize: UInt64
    let uncompSize: UInt64
    let localHeaderOffset: UInt64
    var isDirectory: Bool { name.hasSuffix("/") }
}

/// Zero-dependency streaming Zip64 reader & writer backed by system libz.
/// Handles >4 GB archives (e.g. 18 GB BotW resource packs) using ~512 KB RAM.
enum StreamZipArchive {
    private static func u16(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }
    private static func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }
    private static func u64(_ b: [UInt8], _ o: Int) -> UInt64 {
        UInt64(u32(b, o)) | (UInt64(u32(b, o + 4)) << 32)
    }

    private static func appendU16(_ out: inout [UInt8], _ v: UInt16) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
    }
    private static func appendU32(_ out: inout [UInt8], _ v: UInt32) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 24) & 0xFF))
    }
    private static func appendU64(_ out: inout [UInt8], _ v: UInt64) {
        for i in 0..<8 { out.append(UInt8((v >> UInt64(i * 8)) & 0xFF)) }
    }

    private static func preadAll(_ fd: Int32, into buf: inout [UInt8], count: Int, offset: UInt64) throws {
        var done = 0
        while done < count {
            let r: Int = buf.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.pread(fd, base.advanced(by: done), count - done, off_t(offset + UInt64(done)))
            }
            if r <= 0 {
                throw StreamZipError.ioFailed("读取偏移 \(offset) 失败 (errno=\(errno))")
            }
            done += r
        }
    }

    private static func writeAll(_ fd: Int32, _ ptr: UnsafeRawPointer, count: Int) throws {
        var done = 0
        while done < count {
            let w = Darwin.write(fd, ptr.advanced(by: done), count - done)
            if w <= 0 {
                throw StreamZipError.ioFailed("写入失败 (errno=\(errno))")
            }
            done += w
        }
    }

    static func listEntries(at url: URL) throws -> [StreamZipEntry] {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { throw StreamZipError.openFailed(url.lastPathComponent) }
        defer { Darwin.close(fd) }
        return try readCentralDirectory(fd: fd)
    }

    private static func readCentralDirectory(fd: Int32) throws -> [StreamZipEntry] {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= 22 else {
            throw StreamZipError.invalidArchive("文件过小")
        }
        let fileSize = UInt64(st.st_size)
        let scanLen = Int(min(fileSize, 65557))
        var tail = [UInt8](repeating: 0, count: scanLen)
        try preadAll(fd, into: &tail, count: scanLen, offset: fileSize - UInt64(scanLen))

        var eocdPos = -1
        if scanLen >= 22 {
            var i = scanLen - 22
            while i >= 0 {
                if tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06 {
                    eocdPos = i
                    break
                }
                i -= 1
            }
        }
        guard eocdPos >= 0 else { throw StreamZipError.invalidArchive("未找到 ZIP 结尾目录标记 (EOCD)") }

        var totalEntries = UInt64(u16(tail, eocdPos + 10))
        var cdSize = UInt64(u32(tail, eocdPos + 12))
        var cdOffset = UInt64(u32(tail, eocdPos + 16))

        if eocdPos >= 20 &&
            tail[eocdPos - 20] == 0x50 && tail[eocdPos - 19] == 0x4B &&
            tail[eocdPos - 18] == 0x06 && tail[eocdPos - 17] == 0x07 {
            let z64Off = u64(tail, eocdPos - 12)
            var z64 = [UInt8](repeating: 0, count: 56)
            try preadAll(fd, into: &z64, count: 56, offset: z64Off)
            guard u32(z64, 0) == 0x06064B50 else {
                throw StreamZipError.invalidArchive("Zip64 EOCD 签名无效")
            }
            totalEntries = u64(z64, 32)
            cdSize = u64(z64, 40)
            cdOffset = u64(z64, 48)
        }

        guard cdOffset + cdSize <= fileSize, cdSize <= 512 * 1024 * 1024 else {
            throw StreamZipError.invalidArchive("中央目录大小异常")
        }

        var cdBuf = [UInt8](repeating: 0, count: Int(cdSize))
        try preadAll(fd, into: &cdBuf, count: Int(cdSize), offset: cdOffset)

        var entries: [StreamZipEntry] = []
        entries.reserveCapacity(Int(min(totalEntries, 200_000)))
        var p = 0
        for _ in 0..<totalEntries {
            guard p + 46 <= cdBuf.count, u32(cdBuf, p) == 0x02014B50 else {
                throw StreamZipError.invalidArchive("中央目录条目损坏")
            }
            let method = u16(cdBuf, p + 10)
            let crc = u32(cdBuf, p + 16)
            var comp = UInt64(u32(cdBuf, p + 20))
            var uncomp = UInt64(u32(cdBuf, p + 24))
            let nameLen = Int(u16(cdBuf, p + 28))
            let extraLen = Int(u16(cdBuf, p + 30))
            let commentLen = Int(u16(cdBuf, p + 32))
            var lho = UInt64(u32(cdBuf, p + 42))
            p += 46

            guard p + nameLen + extraLen + commentLen <= cdBuf.count else {
                throw StreamZipError.invalidArchive("中央目录截断")
            }
            let nameBytes = cdBuf[p..<(p + nameLen)]
            let name = String(decoding: nameBytes, as: UTF8.self).replacingOccurrences(of: "\\", with: "/")
            let extraStart = p + nameLen
            let extraEnd = extraStart + extraLen
            p = extraEnd + commentLen

            var ep = extraStart
            while ep + 4 <= extraEnd {
                let eid = u16(cdBuf, ep)
                let esz = Int(u16(cdBuf, ep + 2))
                ep += 4
                if eid == 0x0001 && ep + esz <= extraEnd {
                    var zp = ep
                    if uncomp == 0xFFFFFFFF && zp + 8 <= ep + esz { uncomp = u64(cdBuf, zp); zp += 8 }
                    if comp == 0xFFFFFFFF && zp + 8 <= ep + esz { comp = u64(cdBuf, zp); zp += 8 }
                    if lho == 0xFFFFFFFF && zp + 8 <= ep + esz { lho = u64(cdBuf, zp); zp += 8 }
                }
                ep += esz
            }

            entries.append(StreamZipEntry(
                name: name,
                method: method,
                crc32: crc,
                compSize: comp,
                uncompSize: uncomp,
                localHeaderOffset: lho
            ))
        }
        return entries
    }

    static func sanitizeRelativePath(_ raw: String) -> String? {
        var s = raw.replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("./") { s.removeFirst(2) }
        if s.hasPrefix("/") { return nil }
        let parts = s.split(separator: "/", omittingEmptySubsequences: true)
        if parts.isEmpty { return "" }
        for part in parts {
            if part == ".." || part == "." { return nil }
        }
        return parts.joined(separator: "/")
    }

    /// Streaming Zip64 extraction with custom entry-to-destination mapping.
    /// Return `nil` from `destinationForEntry` to skip an entry (e.g. `__MACOSX/`).
    static func extract(
        from zipURL: URL,
        destinationForEntry: (StreamZipEntry) -> URL?,
        progress: ((UInt64, UInt64, String) -> Void)? = nil
    ) throws {
        let fd = Darwin.open(zipURL.path, O_RDONLY)
        guard fd >= 0 else { throw StreamZipError.openFailed(zipURL.lastPathComponent) }
        defer { Darwin.close(fd) }

        let entries = try readCentralDirectory(fd: fd)
        let fm = FileManager.default

        var totalBytes: UInt64 = 0
        for e in entries where !e.isDirectory {
            if destinationForEntry(e) != nil {
                totalBytes += max(e.uncompSize, 1)
            }
        }
        if totalBytes == 0 { totalBytes = 1 }

        var doneBytes: UInt64 = 0
        var lastReportTime = CFAbsoluteTimeGetCurrent()
        let chunkSize = 256 * 1024
        var inBuf = [UInt8](repeating: 0, count: chunkSize)
        var outBuf = [UInt8](repeating: 0, count: chunkSize)
        var lhBuf = [UInt8](repeating: 0, count: 30)
        var createdDirs = Set<String>()

        func ensureDir(_ dirURL: URL) throws {
            let p = dirURL.path
            if createdDirs.contains(p) { return }
            try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
            createdDirs.insert(p)
        }

        for entry in entries {
            try autoreleasepool {
            guard let dstURL = destinationForEntry(entry) else { return }
            if entry.isDirectory {
                try ensureDir(dstURL)
                return
            }
            try ensureDir(dstURL.deletingLastPathComponent())

            try preadAll(fd, into: &lhBuf, count: 30, offset: entry.localHeaderOffset)
            guard u32(lhBuf, 0) == 0x04034B50 else {
                throw StreamZipError.invalidArchive("本地头损坏：\(entry.name)")
            }
            let nl = UInt64(u16(lhBuf, 26))
            let el = UInt64(u16(lhBuf, 28))
            var srcOffset = entry.localHeaderOffset + 30 + nl + el

            let outFd = Darwin.open(dstURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard outFd >= 0 else {
                throw StreamZipError.ioFailed("无法创建 \(dstURL.lastPathComponent) (errno=\(errno))")
            }
            defer { Darwin.close(outFd) }

            var crc: uLong = crc32(0, nil, 0)
            var remComp = entry.compSize

            if entry.method == 0 {
                while remComp > 0 {
                    let want = Int(min(UInt64(chunkSize), remComp))
                    try preadAll(fd, into: &inBuf, count: want, offset: srcOffset)
                    srcOffset += UInt64(want)
                    remComp -= UInt64(want)

                    try inBuf.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        crc = crc32(crc, base.assumingMemoryBound(to: Bytef.self), uInt(want))
                        try writeAll(outFd, base, count: want)
                    }
                    doneBytes += UInt64(want)
                    let now = CFAbsoluteTimeGetCurrent()
                    if now - lastReportTime >= 0.08 {
                        lastReportTime = now
                        progress?(min(doneBytes, totalBytes), totalBytes, entry.name)
                    }
                }
            } else if entry.method == 8 {
                var zs = z_stream()
                let initRC = inflateInit2_(&zs, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
                guard initRC == Z_OK else {
                    throw StreamZipError.ioFailed("zlib 初始化失败 (\(initRC))")
                }
                defer { inflateEnd(&zs) }

                var finished = false
                while remComp > 0 && !finished {
                    let want = Int(min(UInt64(chunkSize), remComp))
                    try preadAll(fd, into: &inBuf, count: want, offset: srcOffset)
                    srcOffset += UInt64(want)
                    remComp -= UInt64(want)

                    try inBuf.withUnsafeMutableBytes { inRaw in
                        zs.next_in = inRaw.baseAddress?.assumingMemoryBound(to: Bytef.self)
                        zs.avail_in = uInt(want)

                        while zs.avail_in > 0 && !finished {
                            let stepRC: Int32 = try outBuf.withUnsafeMutableBytes { outRaw in
                                zs.next_out = outRaw.baseAddress?.assumingMemoryBound(to: Bytef.self)
                                zs.avail_out = uInt(chunkSize)
                                let rc = inflate(&zs, Z_NO_FLUSH)
                                let produced = chunkSize - Int(zs.avail_out)
                                if produced > 0, let base = outRaw.baseAddress {
                                    crc = crc32(crc, base.assumingMemoryBound(to: Bytef.self), uInt(produced))
                                    try writeAll(outFd, base, count: produced)
                                    doneBytes += UInt64(produced)
                                }
                                return rc
                            }
                            if stepRC == Z_STREAM_END {
                                finished = true
                            } else if stepRC != Z_OK && stepRC != Z_BUF_ERROR {
                                throw StreamZipError.ioFailed("zlib 解压错误 (\(stepRC)): \(entry.name)")
                            }
                            let now = CFAbsoluteTimeGetCurrent()
                            if now - lastReportTime >= 0.08 {
                                lastReportTime = now
                                progress?(min(doneBytes, totalBytes), totalBytes, entry.name)
                            }
                        }
                    }
                }
            } else {
                throw StreamZipError.unsupportedMethod(entry.method, entry.name)
            }

            if entry.uncompSize == 0 {
                doneBytes += 1
            } else if UInt32(truncatingIfNeeded: crc) != entry.crc32 {
                throw StreamZipError.crcMismatch(entry.name)
            }
            }
        }

        progress?(totalBytes, totalBytes, "")
    }

    /// Recursively compresses a directory into a standard `.zip` archive (used for Save Export).
    static func compressDirectory(at srcDir: URL, to dstZip: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dstZip.path) {
            try fm.removeItem(at: dstZip)
        }
        let outFd = Darwin.open(dstZip.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard outFd >= 0 else { throw StreamZipError.openFailed(dstZip.lastPathComponent) }
        defer { Darwin.close(outFd) }

        let basePath = srcDir.standardizedFileURL.path
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        guard let enumerator = fm.enumerator(at: srcDir, includingPropertiesForKeys: [.isDirectoryKey], options: []) else {
            throw StreamZipError.ioFailed("无法枚举目录：\(srcDir.lastPathComponent)")
        }

        struct WrittenEntry {
            let nameBytes: [UInt8]
            let method: UInt16
            let crc: UInt32
            let compSize: UInt32
            let uncompSize: UInt32
            let localOffset: UInt32
        }

        var written: [WrittenEntry] = []
        var offset: UInt64 = 0

        for case let fileURL as URL in enumerator {
            let res = try fileURL.resourceValues(forKeys: [.isDirectoryKey])
            if res.isDirectory == true { continue }
            let full = fileURL.standardizedFileURL.path
            guard full.hasPrefix(prefix) else { continue }
            let rel = String(full.dropFirst(prefix.count))
            if rel.isEmpty { continue }

            let plain = try Data(contentsOf: fileURL)
            let crcVal: UInt32 = plain.withUnsafeBytes { raw in
                guard let base = raw.baseAddress, plain.count > 0 else { return 0 }
                return UInt32(truncatingIfNeeded: crc32(0, base.assumingMemoryBound(to: Bytef.self), uInt(plain.count)))
            }

            var compData = Data()
            var method: UInt16 = 0
            if !plain.isEmpty {
                var zs = z_stream()
                let rc = deflateInit2_(
                    &zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                    ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
                )
                if rc == Z_OK {
                    defer { deflateEnd(&zs) }
                    var chunk = [UInt8](repeating: 0, count: 65536)
                    let chunkCapacity = chunk.count
                    plain.withUnsafeBytes { inRaw in
                        zs.next_in = UnsafeMutablePointer(mutating: inRaw.baseAddress?.assumingMemoryBound(to: Bytef.self))
                        zs.avail_in = uInt(plain.count)
                        var status: Int32 = Z_OK
                        while status == Z_OK {
                            chunk.withUnsafeMutableBytes { outRaw in
                                zs.next_out = outRaw.baseAddress?.assumingMemoryBound(to: Bytef.self)
                                zs.avail_out = uInt(chunkCapacity)
                                status = deflate(&zs, Z_FINISH)
                                let got = chunkCapacity - Int(zs.avail_out)
                                if got > 0, let base = outRaw.baseAddress {
                                    compData.append(base.assumingMemoryBound(to: UInt8.self), count: got)
                                }
                            }
                        }
                    }
                    if compData.count < plain.count {
                        method = 8
                    } else {
                        compData = plain
                        method = 0
                    }
                } else {
                    compData = plain
                    method = 0
                }
            }

            let nameBytes = Array(rel.utf8)
            var lh: [UInt8] = []
            lh.reserveCapacity(30 + nameBytes.count)
            appendU32(&lh, 0x04034B50)
            appendU16(&lh, 20)
            appendU16(&lh, 0x0800) // UTF-8
            appendU16(&lh, method)
            appendU16(&lh, 0)
            appendU16(&lh, 0x5421)
            appendU32(&lh, crcVal)
            appendU32(&lh, UInt32(compData.count))
            appendU32(&lh, UInt32(plain.count))
            appendU16(&lh, UInt16(nameBytes.count))
            appendU16(&lh, 0)
            lh.append(contentsOf: nameBytes)

            try lh.withUnsafeBytes { try writeAll(outFd, $0.baseAddress!, count: lh.count) }
            if !compData.isEmpty {
                try compData.withUnsafeBytes { try writeAll(outFd, $0.baseAddress!, count: compData.count) }
            }

            written.append(WrittenEntry(
                nameBytes: nameBytes,
                method: method,
                crc: crcVal,
                compSize: UInt32(compData.count),
                uncompSize: UInt32(plain.count),
                localOffset: UInt32(offset)
            ))
            offset += UInt64(lh.count + compData.count)
        }

        let cdOffset = UInt32(offset)
        var cdSize: UInt32 = 0
        for e in written {
            var ch: [UInt8] = []
            ch.reserveCapacity(46 + e.nameBytes.count)
            appendU32(&ch, 0x02014B50)
            appendU16(&ch, 0x0314)
            appendU16(&ch, 20)
            appendU16(&ch, 0x0800)
            appendU16(&ch, e.method)
            appendU16(&ch, 0)
            appendU16(&ch, 0x5421)
            appendU32(&ch, e.crc)
            appendU32(&ch, e.compSize)
            appendU32(&ch, e.uncompSize)
            appendU16(&ch, UInt16(e.nameBytes.count))
            appendU16(&ch, 0)
            appendU16(&ch, 0)
            appendU16(&ch, 0)
            appendU16(&ch, 0)
            appendU32(&ch, 0x81A40000)
            appendU32(&ch, e.localOffset)
            ch.append(contentsOf: e.nameBytes)
            try ch.withUnsafeBytes { try writeAll(outFd, $0.baseAddress!, count: ch.count) }
            cdSize += UInt32(ch.count)
        }

        var eocd: [UInt8] = []
        appendU32(&eocd, 0x06054B50)
        appendU16(&eocd, 0)
        appendU16(&eocd, 0)
        appendU16(&eocd, UInt16(written.count))
        appendU16(&eocd, UInt16(written.count))
        appendU32(&eocd, cdSize)
        appendU32(&eocd, cdOffset)
        appendU16(&eocd, 0)
        try eocd.withUnsafeBytes { try writeAll(outFd, $0.baseAddress!, count: eocd.count) }
    }
}
