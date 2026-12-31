// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "TypeWhisperPluginSDK",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TypeWhisperPluginSDK", type: .dynamic, targets: ["TypeWhisperPluginSDK"]),
        .library(name: "TypeWhisperPluginSDKTesting", targets: ["TypeWhisperPluginSDKTesting"]),
        // The Xcode projects link FluidAudio through this product, so this manifest alone
        // decides FluidAudio's traits.
        .library(name: "TypeWhisperFluidAudio", targets: ["TypeWhisperFluidAudio"]),
    ],
    dependencies: [
        // Only the Diarizer trait, for Speaker Diarization. NemoTextProcessing (text normalization
        // for TTS, about 8 MB per architecture) and TTS are left out of every plugin that links
        // FluidAudio.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.7", traits: ["Diarizer"]),
        // TypeWhisper's fork (branch seofood/sov-transcribe-on-0.31): upstream 01dec7c9 plus the
        // Granite Speech 5.0 and SOV-Transcribe-1 backports, kept on mlx-swift 0.31 (see the
        // mlx-swift pin below).
        .package(url: "https://github.com/TypeWhisper/mlx-audio-swift.git", revision: "2f019d8ec7b603dcff0257a879322a64e60576a0"),
        .package(url: "https://github.com/huggingface/swift-huggingface.git", exact: "0.10.1"),
        .package(url: "https://github.com/huggingface/swift-jinja.git", exact: "2.5.0"),
        .package(url: "https://github.com/ml-explore/mlx-swift.git", exact: "0.31.6"),
        .package(url: "https://github.com/TypeWhisper/onnxruntime-swift-package-manager.git", from: "1.24.2"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.1"),
    ],
    targets: [
        .target(name: "TypeWhisperPluginSDK"),
        .target(
            name: "TypeWhisperPluginSDKTesting",
            dependencies: ["TypeWhisperPluginSDK"]
        ),
        .target(
            name: "TypeWhisperFluidAudio",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")]
        ),
        .target(
            name: "OpenAICompatiblePlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/OpenAICompatiblePlugin",
            exclude: ["README.md", "Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "OpenAIPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/OpenAIPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "MetaPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/MetaPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
                .process("meta.svg"),
            ]
        ),
        .target(
            name: "MicrosoftAIPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/MicrosoftAIPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
                .process("azure.svg"),
            ]
        ),
        .target(
            name: "OpenRouterPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/OpenRouterPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "VercelAIGatewayPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/VercelAIGatewayPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
                .process("vercel.svg"),
            ]
        ),
        .target(
            name: "GroqPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/GroqPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "GeminiPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/GeminiPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "CerebrasPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/CerebrasPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "FireworksPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/FireworksPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "ClaudePlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/ClaudePlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "AuthenticatedCLIPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/AuthenticatedCLIPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "WebLinkPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/WebLinkPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "Qwen3Plugin",
            dependencies: [
                "TypeWhisperPluginSDK",
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
            ],
            path: "Plugins/Qwen3Plugin",
            exclude: ["Tests", "Qwen3Plugin.exp"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "CanaryPlugin",
            dependencies: [
                "TypeWhisperPluginSDK",
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
            ],
            path: "Plugins/CanaryPlugin",
            exclude: ["Tests", "CanaryPlugin.exp"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "ParakeetPlugin",
            dependencies: [
                "TypeWhisperPluginSDK",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Plugins/ParakeetPlugin",
            exclude: ["Tests"],
            resources: [
                .copy("common-words.txt"),
                .copy("THIRD_PARTY_LICENSE.txt"),
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "SpeakerDiarizationPlugin",
            dependencies: [
                "TypeWhisperPluginSDK",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Plugins/SpeakerDiarizationPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "CohereLocalPlugin",
            dependencies: [
                "TypeWhisperPluginSDK",
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Plugins/CohereLocalPlugin",
            exclude: ["Tests"],
            resources: [
                .copy("common-words.txt"),
                .copy("THIRD_PARTY_LICENSE.txt"),
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "LlamaCppPlugin",
            dependencies: [
                "TypeWhisperPluginSDK",
                .product(name: "HuggingFace", package: "swift-huggingface"),
            ],
            path: "Plugins/LlamaCppPlugin",
            exclude: ["README.md", "Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "FillerWordsPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/FillerWordsPlugin",
            exclude: ["Tests"],
            resources: [
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "LanguageDetectionPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/LanguageDetectionPlugin",
            exclude: ["Tests", "MODEL.md"],
            resources: [
                .copy("TypeWhisperEar.mlmodelc"),
                .copy("THIRD_PARTY_LICENSE.txt"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "FileJobScriptPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/FileJobScriptPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "LinearPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/LinearPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "MCPClientPlugin",
            dependencies: [
                "TypeWhisperPluginSDK",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Plugins/MCPClientPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "ObsidianPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/ObsidianPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "ContributorPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/ContributorPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "SystemTTSPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/SystemTTSPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "SupertonicPlugin",
            dependencies: [
                "TypeWhisperPluginSDK",
                .product(name: "onnxruntime", package: "onnxruntime-swift-package-manager"),
            ],
            path: "Plugins/SupertonicPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "TinyASRPlugin",
            dependencies: [
                "TypeWhisperPluginSDK",
            ],
            path: "Plugins/TinyASRPlugin",
            exclude: ["TinyASRPlugin.exp", "Helpers", "Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
                .process("HELPER-SOURCE.txt"),
            ]
        ),
        .target(
            name: "GigaAMPlugin",
            dependencies: [
                "TypeWhisperPluginSDK",
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "onnxruntime", package: "onnxruntime-swift-package-manager"),
            ],
            path: "Plugins/GigaAMPlugin",
            exclude: ["Tests"],
            resources: [
                .copy("gigaam_v3_preprocessor.onnx"),
                .copy("THIRD_PARTY_LICENSE.txt"),
                .copy("sber.svg"),
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "FileMemoryPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/FileMemoryPlugin",
            exclude: ["Tests"],
            resources: [
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "OpenAIVectorMemoryPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/OpenAIVectorMemoryPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "MemPalacePlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/MemPalacePlugin",
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "LiveTranscriptPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/LiveTranscriptPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "SonioxPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/SonioxPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "SpeechmaticsPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/SpeechmaticsPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "CoherePlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/CoherePlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "AssemblyAIPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/AssemblyAIPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "ElevenLabsPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/ElevenLabsPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "Reson8Plugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/Reson8Plugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "ZoomPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/ZoomPlugin",
            exclude: ["Tests"],
            resources: [
                .copy("zoom.svg"),
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "FishAudioPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/FishAudioPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "SpeechifyPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/SpeechifyPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "SmallestAIPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/SmallestAIPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
                .process("smallest.svg"),
            ]
        ),
        .target(
            name: "SaluteSpeechPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/SaluteSpeechPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "R2T2Plugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/R2T2Plugin",
            exclude: ["README.md", "Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "CartesiaPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/CartesiaPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "ScriptPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/ScriptPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "WebhookPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/WebhookPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .target(
            name: "MistralAIPlugin",
            dependencies: ["TypeWhisperPluginSDK"],
            path: "Plugins/MistralAIPlugin",
            exclude: ["Tests"],
            resources: [
                .process("Localizable.xcstrings"),
                .process("manifest.json"),
            ]
        ),
        .testTarget(
            name: "TypeWhisperPluginSDKTests",
            dependencies: ["TypeWhisperPluginSDK"]
        ),
        .testTarget(
            name: "OpenAICompatiblePluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "OpenAICompatiblePlugin",
            ],
            path: "Plugins/OpenAICompatiblePlugin/Tests"
        ),
        .testTarget(
            name: "OpenAIPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "OpenAIPlugin",
            ],
            path: "Plugins/OpenAIPlugin/Tests"
        ),
        .testTarget(
            name: "MetaPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "MetaPlugin",
            ],
            path: "Plugins/MetaPlugin/Tests"
        ),
        .testTarget(
            name: "MicrosoftAIPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "MicrosoftAIPlugin",
            ],
            path: "Plugins/MicrosoftAIPlugin/Tests"
        ),
        .testTarget(
            name: "OpenRouterPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "OpenRouterPlugin",
            ],
            path: "Plugins/OpenRouterPlugin/Tests"
        ),
        .testTarget(
            name: "VercelAIGatewayPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "VercelAIGatewayPlugin",
            ],
            path: "Plugins/VercelAIGatewayPlugin/Tests"
        ),
        .testTarget(
            name: "GroqPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "GroqPlugin",
            ],
            path: "Plugins/GroqPlugin/Tests"
        ),
        .testTarget(
            name: "GeminiPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "GeminiPlugin",
            ],
            path: "Plugins/GeminiPlugin/Tests"
        ),
        .testTarget(
            name: "CerebrasPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "CerebrasPlugin",
            ],
            path: "Plugins/CerebrasPlugin/Tests"
        ),
        .testTarget(
            name: "FireworksPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "FireworksPlugin",
            ],
            path: "Plugins/FireworksPlugin/Tests"
        ),
        .testTarget(
            name: "ClaudePluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "ClaudePlugin",
            ],
            path: "Plugins/ClaudePlugin/Tests"
        ),
        .testTarget(
            name: "AuthenticatedCLIPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "AuthenticatedCLIPlugin",
            ],
            path: "Plugins/AuthenticatedCLIPlugin/Tests"
        ),
        .testTarget(
            name: "WebLinkPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "WebLinkPlugin",
            ],
            path: "Plugins/WebLinkPlugin/Tests"
        ),
        .testTarget(
            name: "Qwen3PluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "Qwen3Plugin",
            ],
            path: "Plugins/Qwen3Plugin/Tests"
        ),
        .testTarget(
            name: "CanaryPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "CanaryPlugin",
            ],
            path: "Plugins/CanaryPlugin/Tests"
        ),
        .testTarget(
            name: "ParakeetPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "ParakeetPlugin",
            ],
            path: "Plugins/ParakeetPlugin/Tests"
        ),
        .testTarget(
            name: "SpeakerDiarizationPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "SpeakerDiarizationPlugin",
            ],
            path: "Plugins/SpeakerDiarizationPlugin/Tests"
        ),
        .testTarget(
            name: "CohereLocalPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "CohereLocalPlugin",
            ],
            path: "Plugins/CohereLocalPlugin/Tests"
        ),
        .testTarget(
            name: "LlamaCppPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "LlamaCppPlugin",
            ],
            path: "Plugins/LlamaCppPlugin/Tests"
        ),
        .testTarget(
            name: "SpeechAnalyzerPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
            ],
            path: "Plugins/SpeechAnalyzerPlugin/Tests"
        ),
        .testTarget(
            name: "FillerWordsPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "FillerWordsPlugin",
            ],
            path: "Plugins/FillerWordsPlugin/Tests"
        ),
        .testTarget(
            name: "LanguageDetectionPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "LanguageDetectionPlugin",
            ],
            path: "Plugins/LanguageDetectionPlugin/Tests"
        ),
        .testTarget(
            name: "FileJobScriptPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "FileJobScriptPlugin",
            ],
            path: "Plugins/FileJobScriptPlugin/Tests"
        ),
        .testTarget(
            name: "LinearPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "LinearPlugin",
            ],
            path: "Plugins/LinearPlugin/Tests"
        ),
        .testTarget(
            name: "MCPClientPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "MCPClientPlugin",
            ],
            path: "Plugins/MCPClientPlugin/Tests",
            resources: [
                .copy("Fixtures"),
            ]
        ),
        .testTarget(
            name: "ObsidianPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "ObsidianPlugin",
            ],
            path: "Plugins/ObsidianPlugin/Tests"
        ),
        .testTarget(
            name: "ContributorPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "ContributorPlugin",
            ],
            path: "Plugins/ContributorPlugin/Tests"
        ),
        .testTarget(
            name: "SystemTTSPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "SystemTTSPlugin",
            ],
            path: "Plugins/SystemTTSPlugin/Tests"
        ),
        .testTarget(
            name: "SupertonicPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "SupertonicPlugin",
            ],
            path: "Plugins/SupertonicPlugin/Tests"
        ),
        .testTarget(
            name: "TinyASRPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "TinyASRPlugin",
            ],
            path: "Plugins/TinyASRPlugin/Tests"
        ),
        .testTarget(
            name: "GigaAMPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "GigaAMPlugin",
            ],
            path: "Plugins/GigaAMPlugin/Tests"
        ),
        .testTarget(
            name: "FileMemoryPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "FileMemoryPlugin",
            ],
            path: "Plugins/FileMemoryPlugin/Tests"
        ),
        .testTarget(
            name: "OpenAIVectorMemoryPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "OpenAIVectorMemoryPlugin",
            ],
            path: "Plugins/OpenAIVectorMemoryPlugin/Tests"
        ),
        .testTarget(
            name: "LiveTranscriptPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "LiveTranscriptPlugin",
            ],
            path: "Plugins/LiveTranscriptPlugin/Tests"
        ),
        .testTarget(
            name: "SonioxPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "SonioxPlugin",
            ],
            path: "Plugins/SonioxPlugin/Tests"
        ),
        .testTarget(
            name: "SpeechmaticsPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "SpeechmaticsPlugin",
            ],
            path: "Plugins/SpeechmaticsPlugin/Tests"
        ),
        .testTarget(
            name: "CoherePluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "CoherePlugin",
            ],
            path: "Plugins/CoherePlugin/Tests"
        ),
        .testTarget(
            name: "AssemblyAIPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "AssemblyAIPlugin",
            ],
            path: "Plugins/AssemblyAIPlugin/Tests"
        ),
        .testTarget(
            name: "ElevenLabsPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "ElevenLabsPlugin",
            ],
            path: "Plugins/ElevenLabsPlugin/Tests"
        ),
        .testTarget(
            name: "Reson8PluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "Reson8Plugin",
            ],
            path: "Plugins/Reson8Plugin/Tests"
        ),
        .testTarget(
            name: "ZoomPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "ZoomPlugin",
            ],
            path: "Plugins/ZoomPlugin/Tests"
        ),
        .testTarget(
            name: "FishAudioPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "FishAudioPlugin",
            ],
            path: "Plugins/FishAudioPlugin/Tests"
        ),
        .testTarget(
            name: "SpeechifyPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "SpeechifyPlugin",
            ],
            path: "Plugins/SpeechifyPlugin/Tests"
        ),
        .testTarget(
            name: "SmallestAIPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "SmallestAIPlugin",
            ],
            path: "Plugins/SmallestAIPlugin/Tests"
        ),
        .testTarget(
            name: "SaluteSpeechPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "SaluteSpeechPlugin",
            ],
            path: "Plugins/SaluteSpeechPlugin/Tests"
        ),
        .testTarget(
            name: "R2T2PluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "R2T2Plugin",
            ],
            path: "Plugins/R2T2Plugin/Tests"
        ),
        .testTarget(
            name: "CartesiaPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "CartesiaPlugin",
            ],
            path: "Plugins/CartesiaPlugin/Tests"
        ),
        .testTarget(
            name: "ScriptPluginTests",
            dependencies: ["TypeWhisperPluginSDK", "TypeWhisperPluginSDKTesting", "ScriptPlugin"],
            path: "Plugins/ScriptPlugin/Tests"
        ),
        .testTarget(
            name: "WebhookPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "WebhookPlugin",
            ],
            path: "Plugins/WebhookPlugin/Tests"
        ),
        .testTarget(
            name: "MistralAIPluginTests",
            dependencies: [
                "TypeWhisperPluginSDK",
                "TypeWhisperPluginSDKTesting",
                "MistralAIPlugin",
            ],
            path: "Plugins/MistralAIPlugin/Tests"
        ),
    ]
)
