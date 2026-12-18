import Foundation
import XCTest
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK
@testable import TypeWhisper

final class WhisperKitModelImportTests: XCTestCase {
    private func modelPaths(in folder: String, prefill: Bool = false) -> [String] {
        let prefix = folder.isEmpty ? "" : folder + "/"
        var paths = ["MelSpectrogram", "AudioEncoder", "TextDecoder"].flatMap { name in
            ["\(prefix)\(name).mlmodelc/model.mil", "\(prefix)\(name).mlmodelc/weights/weight.bin"]
        }
        if prefill { paths.append("\(prefix)TextDecoderContextPrefill.mlmodelc/model.mil") }
        paths += ["\(prefix)config.json", "\(prefix)README.md"]
        return paths
    }

    func testRepositoryWithOneModelFolderPicksThatFolder() throws {
        // As in Selbyggen/nb-whisper-large-coreml.
        let paths = [".gitattributes", "README.md"] + modelPaths(in: "NbAiLab_nb-whisper-large", prefill: true)
        let layout = try WhisperKitModelImport.layout(ofRepositoryPaths: paths) { $0 }
        XCTAssertEqual(layout.folder, "NbAiLab_nb-whisper-large")
        XCTAssertEqual(layout.entries, [
            "MelSpectrogram.mlmodelc", "AudioEncoder.mlmodelc", "TextDecoder.mlmodelc",
            "TextDecoderContextPrefill.mlmodelc", "config.json",
        ])
        XCTAssertEqual(WhisperKitModelImport.files(paths, in: layout).sorted(),
                       paths.filter { $0.hasPrefix("NbAiLab_nb-whisper-large/") && !$0.hasSuffix("README.md") }.sorted())
    }

    func testModelAtTheRootWinsOverNestedModels() throws {
        let paths = modelPaths(in: "") + modelPaths(in: "other")
        let layout = try WhisperKitModelImport.layout(ofRepositoryPaths: paths) { $0 }
        XCTAssertEqual(layout.folder, "")
        XCTAssertEqual(WhisperKitModelImport.files(paths, in: layout).filter { $0.hasPrefix("other/") }, [])
    }

    func testRepositoryWithSeveralModelsAsksForAFolderLink() {
        let paths = modelPaths(in: "openai_whisper-small") + modelPaths(in: "openai_whisper-base")
        XCTAssertThrowsError(try WhisperKitModelImport.layout(ofRepositoryPaths: paths) { "https://huggingface.co/o/m/tree/main/\($0)" }) { error in
            let message = (error as? PluginModelImportError)?.errorDescription ?? ""
            XCTAssertTrue(message.contains("openai_whisper-base, openai_whisper-small"), message)
            XCTAssertTrue(message.contains("https://huggingface.co/o/m/tree/main/openai_whisper-base"), message)
        }
    }

    func testRepositoryWithoutAllThreeModelsIsRejected() {
        let paths = modelPaths(in: "model").filter { !$0.contains("TextDecoder") }
        XCTAssertThrowsError(try WhisperKitModelImport.layout(ofRepositoryPaths: paths) { $0 }) { error in
            XCTAssertEqual(error as? PluginModelImportError, WhisperKitModelImport.noModel)
        }
    }

    func testLocalFolderHoldingOneModelFolderPicksIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["MelSpectrogram.mlpackage", "AudioEncoder.mlmodelc", "TextDecoder.mlmodelc"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("NBWhisperTurbo/\(name)"), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("notes"), withIntermediateDirectories: true)
        let layout = try WhisperKitModelImport.layout(ofFolder: root)
        XCTAssertEqual(layout, .init(folder: "NBWhisperTurbo",
                                     entries: ["MelSpectrogram.mlpackage", "AudioEncoder.mlmodelc", "TextDecoder.mlmodelc"]))
    }

    func testPrepareCompilesPackagesAndKeepsCompiledModels() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("MelSpectrogram.mlpackage"), withIntermediateDirectories: true)
        for name in ["AudioEncoder.mlmodelc", "TextDecoder.mlmodelc"] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        var compiled: [String] = []
        try await WhisperKitModelImport.prepare(directory: directory) { package in
            compiled.append(package.lastPathComponent)
            let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mlmodelc")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            return output
        }
        XCTAssertEqual(compiled, ["MelSpectrogram.mlpackage"])
        XCTAssertTrue(WhisperKitModelImport.isInstalled(at: directory))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("MelSpectrogram.mlpackage").path))
    }
}
