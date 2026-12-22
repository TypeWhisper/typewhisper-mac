import CoreML
import Foundation

@available(macOS 15, *)
final class GigaAMAdaptiveRuntime: @unchecked Sendable {
    private let models: [GigaAMAdaptiveProfile: MLModel]
    private let frontend: GigaAMAdaptiveFeatures
    private let decoder: GigaAMAdaptiveDecoder
    // MLModel and the DFT setup never execute concurrently on this instance.
    private let lock = NSLock()

    private init(models: [GigaAMAdaptiveProfile: MLModel], frontend: GigaAMAdaptiveFeatures, decoder: GigaAMAdaptiveDecoder) {
        self.models = models
        self.frontend = frontend
        self.decoder = decoder
    }

    static func prepare(
        assets: GigaAMAdaptiveAssets, cache: URL, didVerifyAssets: @Sendable () throws -> Void = {}
    ) async throws -> GigaAMAdaptiveRuntime {
        try assets.validate()
        try didVerifyAssets()
        let frontend = try assets.features()
        let decoder = try assets.decoder()
        let models = try await preparedModels(source: assets.root.appendingPathComponent(GigaAMAdaptiveAssets.encoder), cache: cache)
        return GigaAMAdaptiveRuntime(models: models, frontend: frontend, decoder: decoder)
    }

    private struct CacheIdentity: Equatable {
        let volume: UInt64
        let file: UInt64
        let modifiedAt: Date?
    }

    private static func identity(of url: URL) throws -> CacheIdentity? {
        let manager = FileManager.default
        do {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            guard let volume = attributes[.systemNumber] as? NSNumber,
                  let file = attributes[.systemFileNumber] as? NSNumber else {
                throw GigaAMAdaptiveError.invalidAsset("compiled model cache")
            }
            return CacheIdentity(volume: volume.uint64Value, file: file.uint64Value,
                                 modifiedAt: attributes[.modificationDate] as? Date)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private static func preparedModels(source: URL, cache: URL) async throws -> [GigaAMAdaptiveProfile: MLModel] {
        let manager = FileManager.default
        let destination = cache.appendingPathComponent("encoder-v1.mlmodelc", isDirectory: true)
        // A cancelled preparation must not recreate the cache after model removal.
        let previous = try GigaAMAdaptiveAssets.cachePublication.withLock {
            try Task.checkCancellation()
            try manager.createDirectory(at: cache, withIntermediateDirectories: true)
            return try identity(of: destination)
        }
        if previous != nil {
            do {
                return try await loadProfiles(from: destination)
            } catch {
                // Incompatible or partial cached graphs are repaired once. A cancelled
                // generation must never replace a newer generation's cache.
                try Task.checkCancellation()
                if error is CancellationError { throw error }
            }
        }

        try Task.checkCancellation()
        let compiled = try await MLModel.compileModel(at: source)
        defer { try? manager.removeItem(at: compiled) }
        try GigaAMAdaptiveAssets.cachePublication.withLock {
            try Task.checkCancellation()
            let current = try identity(of: destination)
            guard current == previous || current == nil else { return }
            if current == nil {
                try manager.moveItem(at: compiled, to: destination)
            } else {
                _ = try manager.replaceItemAt(destination, withItemAt: compiled)
            }
        }
        // A second failure propagates immediately: never loop or block the CPU backend.
        return try await loadProfiles(from: destination)
    }

    private static func loadProfiles(from destination: URL) async throws -> [GigaAMAdaptiveProfile: MLModel] {
        var models: [GigaAMAdaptiveProfile: MLModel] = [:]
        for profile in GigaAMAdaptiveProfile.allCases {
            try Task.checkCancellation()
            let configuration = MLModelConfiguration()
            configuration.functionName = profile.functionName
            configuration.computeUnits = .cpuAndNeuralEngine
            let model = try await MLModel.load(contentsOf: destination, configuration: configuration)
            // Core ML may finish loading after the user has switched to CPU.
            try Task.checkCancellation()
            let frames = profile == .short ? 100 : 600
            _ = try predict([Float](repeating: 0, count: GigaAMAdaptivePolicy.melBins * frames),
                            frames: frames, profile: profile, model: model)
            models[profile] = model
        }
        try Task.checkCancellation()
        return models
    }

    func transcribe(_ samples: ArraySlice<Float>) throws -> String {
        guard !samples.isEmpty else { return "" }
        let encoded = try encode(samples, owned: nil)
        return decoder.text(for: try decoder.tokens(in: encoded.values, frames: encoded.frames))
    }

    /// The caller creates a new closure for each recording. It is never shared across requests.
    /// Keep only the decoder state and token IDs, not the frame matrices of past windows.
    func makeWindowRecognizer() -> GigaAMAdaptivePolicy.WindowRecognizer {
        var state = GigaAMAdaptiveDecoder.Session()
        var tokens: [Int] = []
        return { [self] samples, window, render in
            let encoded = try encode(samples, owned: window)
            let next = try decoder.tokens(in: encoded.values, frames: encoded.frames, session: &state)
            tokens.append(contentsOf: next)
            return render ? decoder.text(for: tokens) : nil
        }
    }

    private func encode(
        _ samples: ArraySlice<Float>, owned window: GigaAMAdaptivePolicy.Window?
    ) throws -> (values: [Float], frames: Int) {
        try lock.withLock {
            let features = try frontend.compute(samples)
            guard let profile = GigaAMAdaptivePolicy.profile(frameCount: features.frames),
                  let model = models[profile] else { throw GigaAMAdaptiveError.unsupportedAudio }
            let valid = (features.frames + GigaAMAdaptivePolicy.subsampling - 1) / GigaAMAdaptivePolicy.subsampling
            if let window, window.encodedFrameCount != valid {
                throw GigaAMAdaptiveError.invalidTensor
            }
            return (
                try Self.predict(features.values, frames: features.frames, profile: profile, model: model,
                                 owned: window?.validFrames),
                window?.validFrames.count ?? valid
            )
        }
    }

    private static func predict(
        _ mel: [Float], frames: Int, profile: GigaAMAdaptiveProfile, model: MLModel, owned: Range<Int>? = nil
    ) throws -> [Float] {
        let capacity = profile.rawValue
        let bins = GigaAMAdaptivePolicy.melBins
        let features = try MLMultiArray(shape: [1, NSNumber(value: bins), NSNumber(value: capacity)], dataType: .float16)
        let mask = try MLMultiArray(shape: [1, NSNumber(value: capacity)], dataType: .float16)
        features.withUnsafeMutableBufferPointer(ofType: Float16.self) { buffer, strides in
            for b in 0..<bins {
                for f in 0..<capacity {
                    buffer[b * strides[1] + f * strides[2]] = f < frames ? Float16(mel[b * frames + f]) : 0
                }
            }
        }
        mask.withUnsafeMutableBufferPointer(ofType: Float16.self) { buffer, strides in
            for f in 0..<capacity { buffer[f * strides[1]] = f < frames ? 1 : 0 }
        }
        let input = try MLDictionaryFeatureProvider(dictionary: ["features": features, "mask": mask])
        let prediction = try model.prediction(from: input)
        guard let encoded = prediction.featureValue(for: "encoded")?.multiArrayValue else {
            throw GigaAMAdaptiveError.invalidTensor
        }
        return try unpackEncoderOutput(encoded, frames: frames, profile: profile, owned: owned)
    }

    static func unpackEncoderOutput(
        _ encoded: MLMultiArray, frames: Int, profile: GigaAMAdaptiveProfile, owned: Range<Int>? = nil
    ) throws -> [Float] {
        let width = GigaAMAdaptivePolicy.encoderWidth
        guard frames > 0, frames <= profile.rawValue, encoded.dataType == .float16,
              encoded.shape.map(\.intValue) == [1, width, profile.rawValue / 4] else {
            throw GigaAMAdaptiveError.invalidTensor
        }
        let outputFrames = (frames + 3) / 4
        let used = owned ?? 0..<outputFrames
        guard used.lowerBound >= 0, used.upperBound <= outputFrames, !used.isEmpty else {
            throw GigaAMAdaptiveError.invalidTensor
        }
        let strides = encoded.strides.map(\.intValue)
        return try encoded.withUnsafeBufferPointer(ofType: Float16.self) { buffer in
            var values = [Float](repeating: 0, count: width * used.count)
            for w in 0..<width {
                for (offset, frame) in used.enumerated() {
                    let value = buffer[w * strides[1] + frame * strides[2]]
                    // A non-finite frame can otherwise decode as silence and bypass ONNX fallback.
                    guard value.isFinite else { throw GigaAMAdaptiveError.invalidTensor }
                    values[w * used.count + offset] = Float(value)
                }
            }
            return values
        }
    }
}
