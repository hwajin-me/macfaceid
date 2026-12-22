import Accelerate
import CoreML
import Foundation

/// Reads any MLMultiArray (float16/32/64, padded strides) as packed C-order floats.
func packedFloats(_ array: MLMultiArray) -> [Float] {
    let shape = array.shape.map(\.intValue)
    var expected = 1
    var packed = array.dataType == .float32
    for (dimension, stride) in zip(shape, array.strides.map(\.intValue)).reversed() {
        if stride != expected { packed = false }
        expected *= dimension
    }
    guard packed else { return MLShapedArray<Float>(converting: array).scalars }
    return array.withUnsafeBufferPointer(ofType: Float.self) { Array($0.prefix(array.count)) }
}

/// Runs on the CPU only. The models are small (YuNet ~9 ms, SFace ~2 ms per frame on CPU) and the
/// CPU result is deterministic fp32, the same numbers the parity tests pin against OpenCV; ANE/GPU
/// output is fp16 and never stayed within that tolerance, so the accelerated copy only cost a
/// second model load at daemon start.
final class NativeModel {
    private let model: MLModel
    private let lock = NSLock()
    /// Reused input tensor (same shape every frame); prediction is synchronous under `lock`.
    private var input: MLMultiArray?
    init(url: URL) throws {
        let c = MLModelConfiguration()
        c.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: url, configuration: c)
    }
    func prediction(_ image: BGRImage, rgb: Bool) throws -> MLFeatureProvider {
        lock.lock()
        defer { lock.unlock() }
        let n = image.width * image.height
        guard n > 0, image.pixels.count >= 3 * n else { throw CoreError.invalid("model input") }
        let shape = [1, 3, NSNumber(value: image.height), NSNumber(value: image.width)]
        let array: MLMultiArray
        if let cached = input, cached.shape == shape { array = cached } else {
            array = try MLMultiArray(shape: shape, dataType: .float32)
            input = array
        }
        // A freshly allocated array is packed C-order; refuse anything else rather than misplace pixels.
        guard array.strides.map(\.intValue) == [3 * n, n, image.width, 1] else {
            throw CoreError.invalid("unexpected input strides")
        }
        // Interleaved BGR bytes -> planar floats, one strided vDSP pass per channel.
        array.withUnsafeMutableBufferPointer(ofType: Float.self) { dst, _ in
            image.pixels.withUnsafeBufferPointer { src in
                guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                for c in 0..<3 {
                    let channel = rgb ? 2 - c : c
                    vDSP_vfltu8(s + channel, 3, d + c * n, 1, vDSP_Length(n))
                }
            }
        }
        return try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input": array]))
    }
}
final class SFace {
    private let model: NativeModel
    init(modelsDirectory: URL) throws {
        model = try NativeModel(url: modelsDirectory.appendingPathComponent("SFace.mlmodelc"))
    }
    func feature(_ image: BGRImage) throws -> [Float] {
        guard image.width == 112 && image.height == 112 else { throw CoreError.invalid("SFace input") }
        guard let a = try model.prediction(image, rgb: true).featureValue(for: "embedding")?.multiArrayValue,
            a.count == 128
        else { throw CoreError.invalid("SFace output") }
        return packedFloats(a)
    }
}
