import Foundation
import Accelerate
import CoreML

public enum EmbeddingMath {
    public static func floats(from array: MLMultiArray) -> [Float] {
        let count = array.count
        var out = [Float](repeating: 0, count: count)
        switch array.dataType {
        case .float32:
            array.withUnsafeBufferPointer(ofType: Float.self) { buffer in
                out = Array(buffer)
            }
        case .float16:
            array.withUnsafeBufferPointer(ofType: Float16.self) { buffer in
                for i in 0 ..< count { out[i] = Float(buffer[i]) }
            }
        case .double:
            array.withUnsafeBufferPointer(ofType: Double.self) { buffer in
                for i in 0 ..< count { out[i] = Float(buffer[i]) }
            }
        default:
            for i in 0 ..< count { out[i] = array[i].floatValue }
        }
        return out
    }

    public static func normalized(_ vector: [Float]) -> [Float] {
        var sumOfSquares: Float = 0
        vDSP_svesq(vector, 1, &sumOfSquares, vDSP_Length(vector.count))
        guard sumOfSquares > 0 else { return vector }
        var scale = 1 / sqrt(sumOfSquares)
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsmul(vector, 1, &scale, &out, 1, vDSP_Length(vector.count))
        return out
    }

    public static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return -1 }
        var result: Float = 0
        vDSP_dotpr(a, 1, b, 1, &result, vDSP_Length(a.count))
        return result
    }

    public static func float16Data(_ vector: [Float]) -> Data {
        var halves = [Float16](repeating: 0, count: vector.count)
        for i in vector.indices { halves[i] = Float16(vector[i]) }
        return halves.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    public static func floatsFromFloat16Data(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float16>.stride
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let halves = raw.bindMemory(to: Float16.self)
            for i in 0 ..< count { out[i] = Float(halves[i]) }
        }
        return out
    }
}
