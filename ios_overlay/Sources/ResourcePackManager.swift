import Combine
import Foundation
import UIKit

/// Checks sandbox external resource completeness (Documents/GameData & Documents/Shaders)
/// and performs background streaming Zip64 extraction with live progress reporting.
final class ResourcePackManager: ObservableObject {
    @Published var hasRomFS: Bool = false
    @Published var hasShaders: Bool = false
    @Published var hasPSO: Bool = false
    @Published var awaitingAuthUnlock: Bool = false
    @Published var missingItems: [String] = []
    @Published var localZipPacks: [URL] = []
    @Published var isImporting: Bool = false
    @Published var progress: Double = 0
    @Published var statusText: String = ""

    var isComplete: Bool { hasRomFS && hasShaders }

    static var documentsDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    static var gameDataDir: URL { documentsDir.appendingPathComponent("GameData", isDirectory: true) }
    static var shadersDir: URL { documentsDir.appendingPathComponent("Shaders", isDirectory: true) }

    init() {
        refreshStatus()
        DispatchQueue.global(qos: .utility).async {
            Self.sweepStaleTempInbox()
        }
    }

    static func removeTempInboxCopyIfNeeded(_ url: URL) {
        let tmpRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = tmpRoot.hasSuffix("/") ? tmpRoot : tmpRoot + "/"
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        if resolved.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: url)
            fputs("resource import: cleaned temp copy \(url.lastPathComponent)\n", stderr)
        }
    }

    private static func sweepStaleTempInbox() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        guard let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.isDirectoryKey], options: []) else {
            return
        }
        for item in items where item.lastPathComponent.hasSuffix("-Inbox") {
            if let files = try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil, options: []) {
                for f in files {
                    try? fm.removeItem(at: f)
                }
            }
        }
    }

    func refreshStatus() {
        let fm = FileManager.default
        let docs = Self.documentsDir
        let gd = Self.gameDataDir
        let sh = Self.shadersDir
        let bundleRes = Bundle.main.resourceURL

        let chain = String(cString: front_ios_expected_msl_chain())
        let mslImgName = "b-\(chain).img"

        // 1. Strictly check encrypted DMENCFS1 RomFS image (no plaintext romfs/ folder fallback)
        let imgCandidates = [
            gd.appendingPathComponent("romfs.img"),
            gd.appendingPathComponent("RomFS.img"),
            docs.appendingPathComponent("romfs.img"),
            docs.appendingPathComponent("RomFS.img"),
        ] + (bundleRes.map { [$0.appendingPathComponent("romfs.img")] } ?? [])

        var romState: Int32 = 0 // 0=missing/invalid, 1=verified, 2=DMENCFS1 awaiting auth
        var sawWrongRomFile = false
        for u in imgCandidates where fm.fileExists(atPath: u.path) {
            let st = front_ios_romfs_image_valid(u.path)
            if st > 0 {
                romState = st
                break
            }
            sawWrongRomFile = true
        }

        // 2. Strictly check encrypted DMENCFS1 Metal Shaders image (no loose b-<chain>/ folder fallback)
        let mslBases = [
            sh.appendingPathComponent("msl", isDirectory: true),
            sh,
        ] + (bundleRes.map { [$0.appendingPathComponent("msl", isDirectory: true)] } ?? [])

        var mslState: Int32 = 0
        var sawWrongMslFile = false
        for base in mslBases {
            let p = base.appendingPathComponent(mslImgName)
            if fm.fileExists(atPath: p.path) {
                let st = front_ios_msl_image_valid(p.path)
                if st > 0 {
                    mslState = st
                    break
                }
                sawWrongMslFile = true
            }
        }

        let foundRom = (romState == 1)
        let foundShaders = (mslState == 1)
        let pendingUnlock = (romState == 2 || mslState == 2) && (romState > 0 && mslState > 0)

        // 3. Check Offline Metal 4 PSO archive (recommended for 60fps, optional for boot)
        let psoBases = [
            sh.appendingPathComponent("pso", isDirectory: true),
        ] + (bundleRes.map { [$0.appendingPathComponent("pso", isDirectory: true)] } ?? [])
        var foundPSO = false
        for base in psoBases {
            if fm.fileExists(atPath: base.appendingPathComponent("prebuilt.tsv").path) {
                foundPSO = true
                break
            }
        }

        // 4. Detect any .zip / .botwpack packs dropped directly into Documents/ via Files app or Finder
        var detectedZips: [URL] = []
        if let items = try? fm.contentsOfDirectory(at: docs, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            let exts: Set<String> = ["zip", "botwpack", "pack"]
            detectedZips = items
                .filter { exts.contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }

        var missing: [String] = []
        if !pendingUnlock {
            if !foundRom {
                if romState == 2 {
                    missing.append("游戏本体加密包（需先绑定设备授权）")
                } else if sawWrongRomFile {
                    missing.append("游戏本体密钥不匹配或非加密包 (romfs.img)")
                } else {
                    missing.append("加密游戏本体 (Documents/GameData/romfs.img)")
                }
            }
            if !foundShaders {
                if mslState == 2 {
                    missing.append("着色器加密包（需先绑定设备授权）")
                } else if sawWrongMslFile {
                    missing.append("着色器密钥不匹配或非加密包 (\(mslImgName))")
                } else {
                    missing.append("加密着色器库 (Documents/Shaders/msl/\(mslImgName))")
                }
            }
        }

        let apply = {
            self.hasRomFS = foundRom
            self.hasShaders = foundShaders
            self.hasPSO = foundPSO
            self.awaitingAuthUnlock = pendingUnlock
            self.missingItems = missing
            self.localZipPacks = detectedZips
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    func importResourcePack(from pickedURL: URL, isTemporaryCopy: Bool = false, completion: @escaping (Result<String, Error>) -> Void) {
        guard !isImporting else { return }
        DispatchQueue.main.async {
            self.isImporting = true
            self.progress = 0
            self.statusText = "正在读取资源包目录…"
            UIApplication.shared.isIdleTimerDisabled = true
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let accessed = pickedURL.startAccessingSecurityScopedResource()
            defer {
                if accessed { pickedURL.stopAccessingSecurityScopedResource() }
                if isTemporaryCopy { Self.removeTempInboxCopyIfNeeded(pickedURL) }
                DispatchQueue.main.async {
                    UIApplication.shared.isIdleTimerDisabled = false
                }
            }

            fputs("resource import: start \(pickedURL.path) (tmp=\(isTemporaryCopy))\n", stderr)
            var coordError: NSError?
            var innerError: Error?
            var successMsg: String?

            if accessed {
                let coordinator = NSFileCoordinator()
                coordinator.coordinate(readingItemAt: pickedURL, options: [.withoutChanges], error: &coordError) { readURL in
                    do {
                        successMsg = try self.extractPack(at: readURL)
                    } catch {
                        innerError = error
                    }
                }
            } else {
                do {
                    successMsg = try self.extractPack(at: pickedURL)
                } catch {
                    innerError = error
                }
            }

            if let err = innerError ?? coordError {
                fputs("resource import: failed: \(err.localizedDescription)\n", stderr)
                DispatchQueue.main.async {
                    self.isImporting = false
                    self.statusText = ""
                    self.refreshStatus()
                    completion(.failure(err))
                }
            } else {
                let msg = successMsg ?? "资源包导入完成！"
                fputs("resource import: ok\n", stderr)
                self.finishImport(message: msg, completion: completion)
            }
        }
    }

    private func extractPack(at url: URL) throws -> String {
        let fm = FileManager.default
        let docs = Self.documentsDir
        let gd = Self.gameDataDir
        let sh = Self.shadersDir
        try fm.createDirectory(at: gd, withIntermediateDirectories: true)
        try fm.createDirectory(at: sh, withIntermediateDirectories: true)
        Self.excludeFromBackup(gd)
        Self.excludeFromBackup(sh)

        // Support selecting a bare romfs.img directly as well as .zip resource packs
        if url.pathExtension.lowercased() == "img" {
            let dst = gd.appendingPathComponent("romfs.img")
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            DispatchQueue.main.async { self.statusText = "正在复制 romfs.img…" }
            try fm.copyItem(at: url, to: dst)
            Self.excludeFromBackup(dst)
            return "已导入 romfs.img。"
        }

        let entries = try StreamZipArchive.listEntries(at: url)
        let topPrefix = Self.detectSingleWrapperPrefix(entries)

        try StreamZipArchive.extract(from: url, destinationForEntry: { entry in
            guard var rel = StreamZipArchive.sanitizeRelativePath(entry.name), !rel.isEmpty else {
                return nil
            }
            if rel.hasPrefix("__MACOSX/") || rel.hasSuffix("/.DS_Store") || rel == ".DS_Store" {
                return nil
            }
            if let prefix = topPrefix, rel.hasPrefix(prefix) {
                rel = String(rel.dropFirst(prefix.count))
            }
            guard !rel.isEmpty else { return nil }

            // Route entries cleanly into Documents/GameData and Documents/Shaders
            if rel == "GameData" || rel.hasPrefix("GameData/") ||
                rel == "Shaders" || rel.hasPrefix("Shaders/") {
                return docs.appendingPathComponent(rel)
            }
            if rel == "romfs" || rel.hasPrefix("romfs/") ||
                rel.caseInsensitiveCompare("romfs.img") == .orderedSame ||
                rel == "aoc" || rel.hasPrefix("aoc/") {
                return gd.appendingPathComponent(rel)
            }
            if rel == "msl" || rel.hasPrefix("msl/") ||
                rel == "pso" || rel.hasPrefix("pso/") {
                return sh.appendingPathComponent(rel)
            }
            if rel.hasPrefix("b-") && rel.hasSuffix(".img") {
                return sh.appendingPathComponent("msl", isDirectory: true).appendingPathComponent(rel)
            }
            return gd.appendingPathComponent(rel)
        }, progress: { done, total, current in
            let pct = total > 0 ? min(1.0, Double(done) / Double(total)) : 0
            let shortName = (current as NSString).lastPathComponent
            DispatchQueue.main.async {
                self.progress = pct
                if !shortName.isEmpty {
                    self.statusText = String(format: "正在解压 %.1f%% · %@", pct * 100, shortName)
                }
            }
        })

        // Clean up legacy loose plaintext folders if encrypted images are now present
        let chain = String(cString: front_ios_expected_msl_chain())
        if fm.fileExists(atPath: gd.appendingPathComponent("romfs.img").path) {
            try? fm.removeItem(at: gd.appendingPathComponent("romfs", isDirectory: true))
        }
        let mslImg = sh.appendingPathComponent("msl", isDirectory: true).appendingPathComponent("b-\(chain).img")
        if fm.fileExists(atPath: mslImg.path) {
            try? fm.removeItem(at: sh.appendingPathComponent("msl", isDirectory: true).appendingPathComponent("b-\(chain)", isDirectory: true))
        }

        Self.excludeFromBackup(gd)
        Self.excludeFromBackup(sh)
        return "加密资源包导入完成！原压缩包可安全删除以释放存储空间。"
    }

    private func finishImport(message: String, completion: @escaping (Result<String, Error>) -> Void) {
        self.refreshStatus()
        DispatchQueue.main.async {
            self.isImporting = false
            self.progress = 1.0
            self.statusText = ""
            completion(.success(message))
        }
    }

    /// If all non-junk entries sit inside a single top-level wrapper folder (e.g. "BotW_Pack/GameData/..."),
    /// return `"BotW_Pack/"` so extraction normalizes cleanly.
    private static func detectSingleWrapperPrefix(_ entries: [StreamZipEntry]) -> String? {
        let reserved: Set<String> = ["GameData", "Shaders", "romfs", "romfs.img", "RomFS.img", "msl", "pso", "aoc"]
        var firstSeg: String?
        for e in entries {
            guard let rel = StreamZipArchive.sanitizeRelativePath(e.name), !rel.isEmpty else { continue }
            if rel.hasPrefix("__MACOSX/") || rel == ".DS_Store" { continue }
            let parts = rel.split(separator: "/", maxSplits: 1)
            guard let head = parts.first else { continue }
            let headStr = String(head)
            if reserved.contains(headStr) { return nil }
            if parts.count < 2 && !e.isDirectory { return nil }
            if let existing = firstSeg {
                if existing != headStr { return nil }
            } else {
                firstSeg = headStr
            }
        }
        return firstSeg.map { $0 + "/" }
    }

    private static func excludeFromBackup(_ url: URL) {
        var u = url
        var vals = URLResourceValues()
        vals.isExcludedFromBackup = true
        try? u.setResourceValues(vals)
    }
}
