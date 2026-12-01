import Foundation

enum SaveArchiveError: LocalizedError {
    case emptySave
    case emptyImportArchive

    var errorDescription: String? {
        switch self {
        case .emptySave:
            return "当前没有可导出的游戏存档（Documents/save 为空）。"
        case .emptyImportArchive:
            return "所选 ZIP 中未找到有效存档文件。"
        }
    }
}

/// Manages exporting Documents/save to a timestamped ZIP and importing a save ZIP with automatic backup.
enum SaveArchiveManager {
    static var documentsDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    static var saveDir: URL { documentsDir.appendingPathComponent("save", isDirectory: true) }
    static var backupsDir: URL { documentsDir.appendingPathComponent("save-backups", isDirectory: true) }

    private static func timestampString() -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd_HHmmss"
        return fmt.string(from: Date())
    }

    private static func directoryHasFiles(_ dir: URL) -> Bool {
        let fm = FileManager.default
        guard let it = fm.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return false }
        for case let u as URL in it {
            if (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
                return true
            }
        }
        return false
    }

    /// Compresses Documents/save into a timestamped ZIP in NSTemporaryDirectory().
    static func exportSaveArchive() throws -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: saveDir.path), directoryHasFiles(saveDir) else {
            throw SaveArchiveError.emptySave
        }
        let zipName = "BotW_Save_\(timestampString()).zip"
        let dst = FileManager.default.temporaryDirectory.appendingPathComponent(zipName)
        try StreamZipArchive.compressDirectory(at: saveDir, to: dst)
        return dst
    }

    /// Backs up current Documents/save, extracts the selected ZIP into a staging dir, and replaces Documents/save.
    static func importSaveArchive(from pickedURL: URL) throws -> String {
        let accessed = pickedURL.startAccessingSecurityScopedResource()
        defer { if accessed { pickedURL.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("save-import-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let entries = try StreamZipArchive.listEntries(at: pickedURL)
        let stripSaveWrapper = hasOnlyTopFolder("save", in: entries)

        var extractedFiles = 0
        try StreamZipArchive.extract(from: pickedURL, destinationForEntry: { entry in
            guard var rel = StreamZipArchive.sanitizeRelativePath(entry.name), !rel.isEmpty else {
                return nil
            }
            if rel.hasPrefix("__MACOSX/") || rel.hasSuffix("/.DS_Store") || rel == ".DS_Store" {
                return nil
            }
            if stripSaveWrapper && rel.hasPrefix("save/") {
                rel = String(rel.dropFirst("save/".count))
            }
            guard !rel.isEmpty else { return nil }
            if !entry.isDirectory { extractedFiles += 1 }
            return staging.appendingPathComponent(rel)
        })

        guard extractedFiles > 0 else {
            throw SaveArchiveError.emptyImportArchive
        }

        // Backup existing save before overwriting
        var backupName: String?
        if fm.fileExists(atPath: saveDir.path), directoryHasFiles(saveDir) {
            try fm.createDirectory(at: backupsDir, withIntermediateDirectories: true)
            let name = "before-import-\(timestampString())"
            let backupURL = backupsDir.appendingPathComponent(name, isDirectory: true)
            try fm.copyItem(at: saveDir, to: backupURL)
            backupName = name
        }

        // Remove stale transaction working copy if any, then replace Documents/save
        let workDir = documentsDir.appendingPathComponent("save.work", isDirectory: true)
        if fm.fileExists(atPath: workDir.path) {
            try? fm.removeItem(at: workDir)
        }
        if fm.fileExists(atPath: saveDir.path) {
            try fm.removeItem(at: saveDir)
        }
        try fm.moveItem(at: staging, to: saveDir)

        if let b = backupName {
            return "已成功导入 \(extractedFiles) 个存档文件。\n原存档已自动备份至 Documents/save-backups/\(b)"
        }
        return "已成功导入 \(extractedFiles) 个存档文件。"
    }

    private static func hasOnlyTopFolder(_ folder: String, in entries: [StreamZipEntry]) -> Bool {
        var sawAny = false
        for e in entries {
            guard let rel = StreamZipArchive.sanitizeRelativePath(e.name), !rel.isEmpty else { continue }
            if rel.hasPrefix("__MACOSX/") || rel == ".DS_Store" { continue }
            sawAny = true
            if rel != folder && !rel.hasPrefix(folder + "/") {
                return false
            }
        }
        return sawAny
    }
}
