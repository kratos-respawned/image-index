import Foundation
import CoreML
import CoreGraphics

/// The face-identity embedder (facenet-pytorch InceptionResnetV1/VGGFace2,
/// MIT) is converted locally by `tools/convert_face_model.py` rather than
/// downloaded — Apple ships no public face-recognition model. People features
/// stay dormant until the .mlpackage exists in the models directory.
public final class FaceModelStore: Sendable {
    public static let packageName = "facenet_vggface2.mlpackage"

    public let directory: URL

    public init(directory: URL? = nil) {
        self.directory = directory ?? ModelStore.defaultDirectory()
    }

    /// Local models dir first; release builds may also carry the model in the
    /// app bundle (scripts/release.sh copies it in) so friends get People
    /// without running the conversion.
    private var packageURL: URL? {
        let local = directory.appending(path: Self.packageName)
        if FileManager.default.fileExists(atPath: local.path) { return local }
        if let bundled = Bundle.main.resourceURL?.appending(path: Self.packageName),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        return nil
    }

    public var isAvailable: Bool {
        packageURL != nil
    }

    public func loadEncoder() async throws -> FaceEncoder {
        guard let source = packageURL else {
            throw ModelStoreError.downloadFailed(Self.packageName)
        }
        let fm = FileManager.default
        let compiledDir = directory.appending(path: "compiled", directoryHint: .isDirectory)
        try fm.createDirectory(at: compiledDir, withIntermediateDirectories: true)
        let dest = compiledDir.appending(path: Self.packageName.replacingOccurrences(of: ".mlpackage", with: ".mlmodelc"))
        if !fm.fileExists(atPath: dest.path) {
            let tmp = try await MLModel.compileModel(at: source)
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: tmp, to: dest)
        }
        // Keep inference off the GPU — see the note in ModelStore.swift.
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        return try FaceEncoder(model: MLModel(contentsOf: dest, configuration: configuration))
    }
}

/// 512-d identity embedding for an aligned 160×160 face crop.
/// Pixel normalization ((x-127.5)/128) is baked into the model's image input.
public final class FaceEncoder: @unchecked Sendable {
    public let inputSide: Int

    private let model: MLModel
    private let inputName: String
    private let outputName: String
    private let constraint: MLImageConstraint

    init(model: MLModel) throws {
        self.model = model
        let imageInput = model.modelDescription.inputDescriptionsByName
            .compactMap { name, desc in desc.imageConstraint.map { (name, $0) } }
            .first
        guard let (name, constraint) = imageInput else {
            throw ModelStoreError.unexpectedModelShape("face encoder has no image input")
        }
        guard let output = model.modelDescription.outputDescriptionsByName.keys.first else {
            throw ModelStoreError.unexpectedModelShape("face encoder has no output")
        }
        self.inputName = name
        self.constraint = constraint
        self.inputSide = constraint.pixelsWide
        self.outputName = output
    }

    public func embed(_ crops: [CGImage]) throws -> [[Float]] {
        guard !crops.isEmpty else { return [] }
        let providers: [MLFeatureProvider] = try crops.map { crop in
            let value = try MLFeatureValue(cgImage: crop, constraint: constraint, options: nil)
            return try MLDictionaryFeatureProvider(dictionary: [inputName: value])
        }
        let results = try model.predictions(fromBatch: MLArrayBatchProvider(array: providers))
        var embeddings: [[Float]] = []
        embeddings.reserveCapacity(results.count)
        for i in 0 ..< results.count {
            guard let array = results.features(at: i).featureValue(for: outputName)?.multiArrayValue else {
                throw ModelStoreError.unexpectedModelShape("face encoder output missing")
            }
            embeddings.append(EmbeddingMath.normalized(EmbeddingMath.floats(from: array)))
        }
        return embeddings
    }
}
