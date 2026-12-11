import CoreML
import FluidAudio
import Foundation

extension CtcModels {
    /// The compute units for the CTC MelSpectrogram: the CPU only.
    ///
    /// FluidAudio 0.17.5 loads the MelSpectrogram with the encoder's `.cpuAndNeuralEngine`. On
    /// macOS 27, Core ML then puts part of it on the Neural Engine of M1 Pro and M4 Max Macs, and
    /// the encoder writes blank on every frame, whatever the audio (FluidAudio #1074, seen on
    /// macOS 27.0.1 and 27.2.1). Vocabulary boosting then finds no term in the audio. On the CPU
    /// it is as fast; FluidAudio 0.18.1 loads it there too (#1079). Remove this extension when
    /// the plugins move to FluidAudio 0.18.1 or later.
    public static let melSpectrogramComputeUnits: MLComputeUnits = .cpuOnly

    /// These models with the MelSpectrogram in `directory` loaded again on the CPU
    /// (`melSpectrogramComputeUnits`). The encoder stays as FluidAudio loaded it.
    public func withMelSpectrogramOnCPU(from directory: URL) throws -> CtcModels {
        let configuration = MLModelConfigurationUtils.defaultConfiguration(
            computeUnits: Self.melSpectrogramComputeUnits
        )
        let melSpectrogram = try MLModel(
            contentsOf: directory.appendingPathComponent(ModelNames.CTC.melSpectrogramPath),
            configuration: configuration
        )
        return CtcModels(
            melSpectrogram: melSpectrogram,
            encoder: encoder,
            configuration: self.configuration,
            vocabulary: vocabulary,
            variant: variant
        )
    }
}
