import CoreML
import Foundation

public enum WeSpeakerRuntimeError: Error { case invalidInput, invalidOutput }
/// Runs the evaluated standalone WeSpeaker Core ML embedding model.
public final class WeSpeakerRuntime {
    private let model: MLModel
    private let features = MelFeatureExtractor()
    public init(directory: URL) throws {
        let config = MLModelConfiguration(); config.computeUnits = .cpuAndNeuralEngine
        model = try MLModel(contentsOf: directory.appendingPathComponent("wespeaker.mlmodelc", isDirectory: true), configuration: config)
    }
    public func embed(samples: [Float]) throws -> [Float] {
        guard (32_000...160_000).contains(samples.count), samples.allSatisfy(\.isFinite) else { throw WeSpeakerRuntimeError.invalidInput }
        let (mel, frames) = features.extractRaw(samples)
        guard let length = [20,50,100,200,300,500,750,1000,1500,2000].first(where: { $0 >= frames }), mel.count == frames * 80 else { throw WeSpeakerRuntimeError.invalidInput }
        let array = try MLMultiArray(shape: [1, length as NSNumber, 80], dataType: .float16)
        let ptr = array.dataPointer.assumingMemoryBound(to: Float16.self)
        for i in 0..<(length * 80) { ptr[i] = i < mel.count ? Float16(mel[i]) : 0 }
        let input = try MLDictionaryFeatureProvider(dictionary: ["mel": MLFeatureValue(multiArray: array)])
        guard let result = try model.prediction(from: input).featureValue(for: "embedding")?.multiArrayValue,
              result.count == 256, result.dataType == .float16 else { throw WeSpeakerRuntimeError.invalidOutput }
        let output = result.dataPointer.assumingMemoryBound(to: Float16.self)
        var vector = (0..<256).map { Float(output[$0]) }
        let norm = sqrt(vector.reduce(Float.zero) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 1e-10, vector.allSatisfy(\.isFinite) else { throw WeSpeakerRuntimeError.invalidOutput }
        for i in vector.indices { vector[i] /= norm }
        return vector
    }
}
