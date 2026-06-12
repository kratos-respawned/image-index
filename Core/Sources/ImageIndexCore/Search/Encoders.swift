import Foundation
import CoreML
import CoreGraphics
import Vision

public protocol ImageEmbedding: Sendable {
    var mlVersion: Int { get }
    func embed(_ images: [CGImage]) throws -> [[Float]]
}

/// MobileCLIP image encoder. Input/output names and the input size are read
/// from the model description rather than hardcoded, so swapping S0/S1/S2/B-LT
/// (or a future model) is just a manifest change.
public final class ImageEncoder: ImageEmbedding, @unchecked Sendable {
    public let mlVersion = currentMLVersion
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
            throw ModelStoreError.unexpectedModelShape("image encoder has no image input")
        }
        guard let output = model.modelDescription.outputDescriptionsByName.keys.first else {
            throw ModelStoreError.unexpectedModelShape("image encoder has no output")
        }
        self.inputName = name
        self.constraint = constraint
        self.inputSide = constraint.pixelsWide
        self.outputName = output
    }

    /// Batched prediction; Core ML schedules the batch on the ANE in one go.
    /// CLIP's reference preprocessing is resize-short-side + center crop,
    /// which is exactly `VNImageCropAndScaleOption.centerCrop`.
    public func embed(_ images: [CGImage]) throws -> [[Float]] {
        guard !images.isEmpty else { return [] }
        let options: [MLFeatureValue.ImageOption: Any] = [
            .cropAndScale: VNImageCropAndScaleOption.centerCrop.rawValue as NSNumber
        ]
        let providers: [MLFeatureProvider] = try images.map { image in
            let value = try MLFeatureValue(cgImage: image, constraint: constraint, options: options)
            return try MLDictionaryFeatureProvider(dictionary: [inputName: value])
        }
        let results = try model.predictions(fromBatch: MLArrayBatchProvider(array: providers))
        var embeddings: [[Float]] = []
        embeddings.reserveCapacity(results.count)
        for i in 0 ..< results.count {
            guard let array = results.features(at: i).featureValue(for: outputName)?.multiArrayValue else {
                throw ModelStoreError.unexpectedModelShape("image encoder output missing")
            }
            embeddings.append(EmbeddingMath.normalized(EmbeddingMath.floats(from: array)))
        }
        return embeddings
    }
}

/// MobileCLIP text encoder + CLIP BPE tokenizer.
public final class TextEncoder: @unchecked Sendable {
    private let model: MLModel
    private let tokenizer: CLIPTokenizer
    private let inputName: String
    private let outputName: String
    private let contextLength: Int
    private let inputDataType: MLMultiArrayDataType

    init(model: MLModel, tokenizer: CLIPTokenizer) throws {
        self.model = model
        self.tokenizer = tokenizer
        let arrayInput = model.modelDescription.inputDescriptionsByName
            .compactMap { name, desc in desc.multiArrayConstraint.map { (name, $0) } }
            .first
        guard let (name, constraint) = arrayInput else {
            throw ModelStoreError.unexpectedModelShape("text encoder has no array input")
        }
        guard let output = model.modelDescription.outputDescriptionsByName.keys.first else {
            throw ModelStoreError.unexpectedModelShape("text encoder has no output")
        }
        self.inputName = name
        self.outputName = output
        self.contextLength = constraint.shape.last?.intValue ?? CLIPTokenizer.contextLength
        self.inputDataType = constraint.dataType
    }

    public func embed(_ text: String) throws -> [Float] {
        let tokens = tokenizer.encode(text)
        let array = try MLMultiArray(shape: [1, NSNumber(value: contextLength)], dataType: inputDataType)
        for (i, token) in tokens.prefix(contextLength).enumerated() {
            array[i] = NSNumber(value: token)
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: array)])
        let result = try model.prediction(from: provider)
        guard let output = result.featureValue(for: outputName)?.multiArrayValue else {
            throw ModelStoreError.unexpectedModelShape("text encoder output missing")
        }
        return EmbeddingMath.normalized(EmbeddingMath.floats(from: output))
    }
}
