import CoreML
import Foundation
import WhisperKit
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK

/// A Whisper model the user imported as WhisperKit Core ML files, for example a fine-tune for one
/// language such as NB-Whisper.
struct WhisperKitImportedModel: Hashable, Sendable {
    let id: String
    let displayName: String
    let sizeDescription: String
    let origin: String
    let directory: URL
    /// The Hub repository of the tokenizer WhisperKit picks for the model: recorded once the model
    /// loaded, before that read from the compiled model's dimensions; nil when neither is known.
    let tokenizerRepository: String?

    init(_ model: PluginCustomModelStore.Model, directory: URL) {
        id = model.id
        displayName = model.displayName
        sizeDescription = model.sizeDescription
        origin = model.origin
        self.directory = directory
        tokenizerRepository = WhisperKitModelImport.settings(in: directory)?.tokenizerRepository
            ?? WhisperKitModelImport.detectedVariant(in: directory).map(WhisperKitModelImport.tokenizerRepository(for:))
    }
}

/// Imports Whisper models converted to Core ML for WhisperKit, as whisperkittools writes them:
/// `MelSpectrogram`, `AudioEncoder` and `TextDecoder` (`.mlmodelc` or `.mlpackage`), optionally
/// `TextDecoderContextPrefill` and the tokenizer. Hugging Face repositories usually keep each
/// model in its own folder, which the import finds or which a folder link names.
enum WhisperKitModelImport {
    static let modelType = "whisperkit_coreml"
    static let settingsFileName = "whisperkit-model.json"
    static let requiredModelNames = ["MelSpectrogram", "AudioEncoder", "TextDecoder"]
    static let optionalModelNames = ["TextDecoderContextPrefill"]
    /// Copied along when present. WhisperKit reads a tokenizer from the model folder before it
    /// downloads the stock one.
    static let dataFileNames: Set<String> = [
        "tokenizer.json", "tokenizer_config.json", "config.json", "generation_config.json",
        "special_tokens_map.json", "added_tokens.json", "vocab.json", "merges.txt", "normalizer.json",
        "preprocessor_config.json",
    ]
    /// How deep the import looks for model folders in a repository or below a chosen folder; the
    /// store accepts folders up to this depth.
    static let maxSearchDepth = 4

    struct Settings: Codable, Hashable, Sendable {
        let tokenizerRepository: String
    }

    /// The folder of a model, relative to the searched root (empty for the root), and the names in
    /// it to import.
    struct Layout: Equatable, Sendable {
        let folder: String
        let entries: Set<String>
    }

    /// The names to import from one folder, or nil when a required model is missing.
    static func entries(in names: Set<String>) -> Set<String>? {
        var entries = names.intersection(dataFileNames)
        for name in requiredModelNames + optionalModelNames {
            if let entry = ["\(name).mlmodelc", "\(name).mlpackage"].first(where: names.contains) {
                entries.insert(entry)
            } else if requiredModelNames.contains(name) {
                return nil
            }
        }
        return entries
    }

    /// Picks the model among repository paths: the root when it holds one, else the only folder
    /// that does. `paths` are relative to the searched root.
    static func layout(ofRepositoryPaths paths: [String], linkExample: (String) -> String) throws -> Layout {
        var namesByFolder: [String: Set<String>] = [:]
        for path in paths {
            let components = path.split(separator: "/").map(String.init)
            for depth in 0..<min(components.count, maxSearchDepth + 1) {
                let folder = components[..<depth].joined(separator: "/")
                namesByFolder[folder, default: []].insert(components[depth])
            }
        }
        let models = namesByFolder.compactMapValues(entries(in:))
        if let root = models[""] { return Layout(folder: "", entries: root) }
        return try single(models, severalMessage: { folders in
            "This repository holds several models (\(folders)). Open the folder of the one you want on Hugging Face and paste its link, for example \(linkExample(models.keys.sorted()[0]))."
        })
    }

    /// Picks the model in a local folder: the folder itself, else the only subfolder that holds one.
    static func layout(ofFolder folder: URL) throws -> Layout {
        let fileManager = FileManager.default
        let names = Set(try fileManager.contentsOfDirectory(atPath: folder.path))
        if let entries = entries(in: names) { return Layout(folder: "", entries: entries) }
        var models: [String: Set<String>] = [:]
        for name in names where !name.hasPrefix(".") && PluginModelImportFolderLink.isPlainName(name) {
            var isDirectory: ObjCBool = false
            let child = folder.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: child.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  !PluginCustomModelStore.modelBundleExtensions.contains(child.pathExtension.lowercased()),
                  let childNames = try? fileManager.contentsOfDirectory(atPath: child.path),
                  let entries = entries(in: Set(childNames)) else { continue }
            models[name] = entries
        }
        return try single(models, severalMessage: { folders in
            "This folder holds several models (\(folders)). Choose the folder of the one you want."
        })
    }

    private static func single(_ models: [String: Set<String>], severalMessage: (String) -> String) throws -> Layout {
        guard !models.isEmpty else { throw noModel }
        guard models.count == 1, let (folder, entries) = models.first else {
            let names = models.keys.sorted()
            let shown = names.prefix(5).joined(separator: ", ") + (names.count > 5 ? ", …" : "")
            throw PluginModelImportError.invalidModel(severalMessage(shown))
        }
        return Layout(folder: folder, entries: entries)
    }

    static let noModel = PluginModelImportError.invalidModel(
        "No WhisperKit model found. A WhisperKit model has MelSpectrogram, AudioEncoder and TextDecoder as .mlmodelc or .mlpackage."
    )

    /// The repository paths the import downloads: the entries of the model's folder.
    static func files(_ paths: [String], in layout: Layout) -> [String] {
        let prefix = layout.folder.isEmpty ? "" : layout.folder + "/"
        return paths.filter { path in
            guard path.hasPrefix(prefix) else { return false }
            let entry = path.dropFirst(prefix.count).split(separator: "/").first.map(String.init)
            return entry.map(layout.entries.contains) ?? false
        }
    }

    /// Joins repository folder paths, either of which may be empty.
    static func joined(_ parent: String, _ child: String) -> String {
        [parent, child].filter { !$0.isEmpty }.joined(separator: "/")
    }

    /// The name shown for a model: its folder, or the repository or folder it came from.
    static func displayName(folder: String, fallback: String) -> String {
        folder.split(separator: "/").last.map(String.init) ?? fallback
    }

    // MARK: Preparing an import

    /// Compiles `.mlpackage` models in place, so loading the model does not compile it each time.
    static func prepare(
        directory: URL,
        compile: (URL) async throws -> URL = { try await MLModel.compileModel(at: $0) }
    ) async throws {
        let fileManager = FileManager.default
        for name in requiredModelNames + optionalModelNames {
            try Task.checkCancellation()
            let package = directory.appendingPathComponent("\(name).mlpackage")
            let compiled = directory.appendingPathComponent("\(name).mlmodelc")
            guard fileManager.fileExists(atPath: package.path) else { continue }
            if !fileManager.fileExists(atPath: compiled.path) {
                let output = try await compile(package)
                defer { try? fileManager.removeItem(at: output) }
                try fileManager.moveItem(at: output, to: compiled)
            }
            try fileManager.removeItem(at: package)
        }
        guard isInstalled(at: directory) else { throw noModel }
    }

    static func isInstalled(at directory: URL) -> Bool {
        requiredModelNames.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("\($0).mlmodelc").path)
        }
    }

    static func hasTokenizer(at directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("tokenizer.json").path)
    }

    static func settings(in directory: URL) -> Settings? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(settingsFileName)) else { return nil }
        return try? JSONDecoder().decode(Settings.self, from: data)
    }

    static func saveSettings(_ settings: Settings, in directory: URL) throws {
        try JSONEncoder().encode(settings).write(to: directory.appendingPathComponent(settingsFileName), options: .atomic)
    }

    /// The variant WhisperKit detects for a compiled model, read from the output shapes in the
    /// models' `metadata.json` without loading them: the vocabulary size of the decoder's logits and
    /// the width of the encoder's embeddings, as `ModelUtilities.detectVariant` reads them.
    static func detectedVariant(in directory: URL) -> ModelVariant? {
        guard let logitsDim = outputDimension(
            "logits", at: 2, in: directory.appendingPathComponent("TextDecoder.mlmodelc")
        ), let encoderDim = outputDimension(
            "encoder_output_embeds", at: 1, in: directory.appendingPathComponent("AudioEncoder.mlmodelc")
        ) else { return nil }
        return variant(logitsDim: logitsDim, encoderDim: encoderDim)
    }

    /// Mirrors `ModelUtilities.detectVariant`, which WhisperKit does not make public.
    static func variant(logitsDim: Int, encoderDim: Int) -> ModelVariant {
        switch logitsDim {
        case 51865:
            switch encoderDim {
            case 384: .tiny
            case 512: .base
            case 768: .small
            case 1024: .medium
            case 1280: .largev2
            default: .base
            }
        case 51864:
            switch encoderDim {
            case 384: .tinyEn
            case 512: .baseEn
            case 768: .smallEn
            case 1024: .mediumEn
            default: .baseEn
            }
        case 51866: .largev3
        default: .base
        }
    }

    /// One dimension of a named output in a compiled model's `metadata.json`, which lists each
    /// output's shape as text such as `[1, 1, 51866]`.
    private static func outputDimension(_ name: String, at position: Int, in compiledModel: URL) -> Int? {
        guard let data = try? Data(contentsOf: compiledModel.appendingPathComponent("metadata.json")),
              let json = try? JSONSerialization.jsonObject(with: data),
              let model = (json as? [[String: Any]])?.first ?? (json as? [String: Any]),
              let outputs = model["outputSchema"] as? [[String: Any]],
              let shape = outputs.first(where: { $0["name"] as? String == name })?["shape"] as? String
        else { return nil }
        let dimensions = shape.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        return dimensions.indices.contains(position) ? dimensions[position] : nil
    }

    /// The tokenizer repository WhisperKit loads for a model variant, which it detects from the
    /// model's dimensions.
    static func tokenizerRepository(for variant: ModelVariant) -> String {
        switch variant {
        case .tiny: "openai/whisper-tiny"
        case .tinyEn: "openai/whisper-tiny.en"
        case .base: "openai/whisper-base"
        case .baseEn: "openai/whisper-base.en"
        case .small: "openai/whisper-small"
        case .smallEn: "openai/whisper-small.en"
        case .medium: "openai/whisper-medium"
        case .mediumEn: "openai/whisper-medium.en"
        case .large: "openai/whisper-large"
        case .largev2: "openai/whisper-large-v2"
        case .largev3: "openai/whisper-large-v3"
        }
    }
}
