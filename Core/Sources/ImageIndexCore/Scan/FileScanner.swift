import Foundation
import CryptoKit
import UniformTypeIdentifiers

/// One directory's direct contents, plus a fingerprint over them.
/// Fingerprints form a Merkle-flavored change ledger in the `dirs` table:
/// a targeted rescan that computes the same fingerprint can skip all
/// database writes for that node.
public struct ScannedDirectory: Sendable {
    public let relPath: String          // "" for the root itself
    public let fingerprint: String
    public let files: [DiscoveredFile]
    public let subdirRelPaths: [String]
}

/// Discover pass: walks directories explicitly (not a flat enumerator) so the
/// same code serves full scans and targeted single-directory rescans driven
/// by FSEvents. Pure filesystem iteration — no pixel data is touched.
public enum FileScanner {
    static let resourceKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .isDirectoryKey, .isPackageKey,
        .fileSizeKey, .contentModificationDateKey, .contentTypeKey,
    ]

    /// Recursive scan from `relPath` downward; `onDirectory` fires once per
    /// directory with its direct files and fingerprint.
    @discardableResult
    public static func scanTree(
        root: URL,
        relPath: String = "",
        onDirectory: (ScannedDirectory) throws -> Void,
        shouldContinue: () -> Bool = { true }
    ) throws -> Int {
        var total = 0
        var queue: [String] = [relPath]
        while let dir = queue.popLast() {
            guard shouldContinue() else { break }
            guard let scanned = try? scanDirectory(root: root, relPath: dir) else { continue }
            try onDirectory(scanned)
            total += scanned.files.count
            queue.append(contentsOf: scanned.subdirRelPaths)
        }
        return total
    }

    /// Direct children of one directory (no recursion). Throws if unreadable
    /// (e.g. the directory was deleted) so callers can mark it missing.
    public static func scanDirectory(root: URL, relPath: String) throws -> ScannedDirectory {
        let dirURL = relPath.isEmpty ? root : root.appending(path: relPath)
        let contents = try FileManager.default.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        )

        var files: [DiscoveredFile] = []
        var subdirs: [String] = []
        var fingerprintInput = ""

        for url in contents.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let values = try? url.resourceValues(forKeys: resourceKeys) else { continue }
            let name = url.lastPathComponent

            if values.isDirectory == true, values.isPackage != true {
                let childRel = relPath.isEmpty ? name : "\(relPath)/\(name)"
                guard !childRel.hasPrefix(LibraryDatabase.indexDirectoryName) else { continue }
                subdirs.append(childRel)
                fingerprintInput += "d:\(name);"
                continue
            }

            guard values.isRegularFile == true, let contentType = values.contentType else { continue }
            let ext = url.pathExtension.lowercased()
            // ".ts" resolves to MPEG-2 Transport Stream by extension, which
            // sweeps TypeScript source files into the library. Not supported.
            guard ext != "ts" else { continue }
            let kind: AssetKind
            if contentType.conforms(to: .image) {
                kind = .photo
            } else if contentType.conforms(to: .movie) {
                kind = .video
            } else {
                continue
            }

            let size = Int64(values.fileSize ?? 0)
            let mtime = values.contentModificationDate ?? Date(timeIntervalSince1970: 0)
            fingerprintInput += "f:\(name)|\(size)|\(Int(mtime.timeIntervalSince1970));"
            files.append(DiscoveredFile(
                relPath: relPath.isEmpty ? name : "\(relPath)/\(name)",
                dirPath: relPath,
                fileName: name,
                ext: ext,
                kind: kind,
                fileSize: size,
                mtime: mtime
            ))
        }

        return ScannedDirectory(
            relPath: relPath,
            fingerprint: fingerprint(of: fingerprintInput),
            files: files,
            subdirRelPaths: subdirs
        )
    }

    static func fingerprint(of input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
