import Foundation
import CoreML
import CryptoKit

/// Bumped when the embedding model or per-image analysis changes; assets with
/// an older `ml_version` get re-processed.
/// v2: Vision classification tags + aesthetics folded into the unified pass.
public let currentMLVersion = 2

public struct ModelManifest: Codable, Sendable {
    public struct FileSpec: Codable, Sendable {
        public let path: String
        public let sha256: String
        public let size: Int64
    }

    public let version: Int
    public let model: String
    public let baseURL: String
    public let imagePackage: String
    public let textPackage: String
    public let files: [FileSpec]

    public static func bundled() throws -> ModelManifest {
        guard let url = Bundle.module.url(forResource: "models-manifest", withExtension: "json") else {
            throw ModelStoreError.manifestMissing
        }
        return try JSONDecoder().decode(ModelManifest.self, from: Data(contentsOf: url))
    }
}

public enum ModelStoreError: Error, LocalizedError {
    case manifestMissing
    case checksumMismatch(String)
    case downloadFailed(String)
    case unexpectedModelShape(String)

    public var errorDescription: String? {
        switch self {
        case .manifestMissing: "Bundled model manifest is missing."
        case .checksumMismatch(let path): "Checksum mismatch for \(path)."
        case .downloadFailed(let path): "Could not download \(path)."
        case .unexpectedModelShape(let detail): "Unexpected model shape: \(detail)."
        }
    }
}

/// Downloads (sha256-pinned), compiles, and loads the MobileCLIP Core ML
/// models. Everything is cached under Application Support; after the first
/// run no network is needed.
public final class ModelStore: Sendable {
    public let directory: URL
    public let manifest: ModelManifest

    public init(directory: URL? = nil) throws {
        self.manifest = try ModelManifest.bundled()
        self.directory = directory ?? Self.defaultDirectory()
    }

    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appending(path: "ImageIndex/models", directoryHint: .isDirectory)
    }

    public var isDownloaded: Bool {
        let fm = FileManager.default
        return manifest.files.allSatisfy { spec in
            let path = directory.appending(path: spec.path).path
            let size = (try? fm.attributesOfItem(atPath: path)[.size] as? Int64) ?? nil
            return size == spec.size
        }
    }

    /// Download any missing files (verified against pinned hashes) and compile
    /// both models. Idempotent and resumable at file granularity.
    public func ensureModels(progress: (@Sendable (String) -> Void)? = nil) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let totalBytes = manifest.files.reduce(Int64(0)) { $0 + $1.size }
        var doneBytes: Int64 = 0
        for spec in manifest.files {
            let dest = directory.appending(path: spec.path)
            if let size = try? fm.attributesOfItem(atPath: dest.path)[.size] as? Int64, size == spec.size {
                doneBytes += spec.size
                continue
            }
            progress?("Downloading search model… \(Int(Double(doneBytes) / Double(totalBytes) * 100))%")
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let url = URL(string: manifest.baseURL + spec.path) else {
                throw ModelStoreError.downloadFailed(spec.path)
            }
            let (tmp, response) = try await URLSession.shared.download(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw ModelStoreError.downloadFailed(spec.path)
            }
            let digest = try Self.sha256(of: tmp)
            guard digest == spec.sha256 else {
                throw ModelStoreError.checksumMismatch(spec.path)
            }
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: tmp, to: dest)
            doneBytes += spec.size
        }

        progress?("Preparing search models…")
        _ = try await compiledModelURL(package: manifest.imagePackage)
        _ = try await compiledModelURL(package: manifest.textPackage)
        progress?("Search models ready")
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: 4_194_304), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func compiledModelURL(package: String) async throws -> URL {
        let fm = FileManager.default
        let compiledDir = directory.appending(path: "compiled", directoryHint: .isDirectory)
        try fm.createDirectory(at: compiledDir, withIntermediateDirectories: true)
        let dest = compiledDir.appending(path: package.replacingOccurrences(of: ".mlpackage", with: ".mlmodelc"))
        if fm.fileExists(atPath: dest.path) { return dest }
        let tmp = try await MLModel.compileModel(at: directory.appending(path: package))
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: tmp, to: dest)
        return dest
    }

    // .cpuAndNeuralEngine, not .all: the GPU path routes through
    // MetalPerformanceShadersGraph, whose SDPA-attention rewrite pass
    // segfaults on the CLIP transformer (macOS 26/27, FB observed in the
    // field). The ANE is the intended target anyway; CPU is the fallback.
    public func loadImageEncoder() async throws -> ImageEncoder {
        let url = try await compiledModelURL(package: manifest.imagePackage)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        return try ImageEncoder(model: MLModel(contentsOf: url, configuration: configuration))
    }

    public func loadTextEncoder() async throws -> TextEncoder {
        let url = try await compiledModelURL(package: manifest.textPackage)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        return try TextEncoder(
            model: MLModel(contentsOf: url, configuration: configuration),
            tokenizer: CLIPTokenizer()
        )
    }
}
