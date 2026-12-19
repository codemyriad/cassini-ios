// swift-tools-version: 6.2
import PackageDescription

// The sherpa-onnx runtime (Parakeet Ultra and the speaker models), iOS only: the codemyriad fork at 0c2ee3f and ONNX
// Runtime 1.27.1 as static xcframeworks from the fork's release v1.13.7-cassini-mobile.1 (the ONNX Runtime zip is a
// mirror of csukuangfj's, the same bytes). The lock is scripts/native-dependencies.json, and
// scripts/verify-native-runtime.sh compares each released target with it, so each stays on one line.
// ZIRMETO_SHERPA_LOCAL=1 links the xcframeworks that scripts/build-sherpa-xcframework.sh writes to the gitignored
// .tools/sherpa instead. Both binaries are iOS-only dependencies: `swift test` on macOS links no native code, though
// SwiftPM downloads the two release zips once to resolve the package (about 41 MB, then cached).
let sherpaLocal = !["", "0"].contains(Context.environment["ZIRMETO_SHERPA_LOCAL"] ?? "")
let iOSOnly = TargetDependencyCondition.when(platforms: [.iOS])
let sherpaBinaries: [Target] = sherpaLocal ? [
    .binaryTarget(name: "SherpaOnnxC", path: ".tools/sherpa/SherpaOnnxC.xcframework"),
    .binaryTarget(name: "onnxruntime", path: ".tools/sherpa/onnxruntime.xcframework")
] : [
    .binaryTarget(name: "SherpaOnnxC", url: "https://github.com/codemyriad/sherpa-onnx/releases/download/v1.13.7-cassini-mobile.1/sherpa-onnx-1.13.7-0c2ee3f-ios.2-no-tts.xcframework.zip", checksum: "33f254472600aba81e89f2d47821068fb24b5a0fc5548dae256ffedab00717c3"),
    .binaryTarget(name: "onnxruntime", url: "https://github.com/codemyriad/sherpa-onnx/releases/download/v1.13.7-cassini-mobile.1/onnxruntime-ios-static-xcframework-1.27.1.xcframework.zip", checksum: "985deaff345c7bcfbe4979b2daeec09d7a745b1e9cb73f37f4077364eb578e62")
]
let sherpaTarget: Target = .target(
    name: "ZirmetoSherpa",
    dependencies: ["ZirmetoEngine", "ZirmetoNotebook",
                   .target(name: "SherpaOnnxC", condition: iOSOnly), .target(name: "onnxruntime", condition: iOSOnly)],
    path: "Packages/ZirmetoSherpa/Sources/ZirmetoSherpa",
    linkerSettings: [.linkedLibrary("c++", .when(platforms: [.iOS])),
                     .linkedFramework("CoreML", .when(platforms: [.iOS])),
                     .linkedFramework("Accelerate", .when(platforms: [.iOS]))])

let package = Package(
    name: "Zirmeto",
    platforms: [.iOS("18.0"), .macOS("26.0")],
    products: [
        .library(name: "ZirmetoCore", targets: ["ZirmetoCore"]),
        .library(name: "ZirmetoNotebook", targets: ["ZirmetoNotebook"]),
        .library(name: "ZirmetoEngine", targets: ["ZirmetoEngine"]),
        // Fakes for tests and UI-test launches. Every source is under `#if DEBUG`, so a Release build links an empty module.
        .library(name: "ZirmetoEngineTesting", targets: ["ZirmetoEngineTesting"]),
        .library(name: "ZirmetoInference", targets: ["ZirmetoInference"]),
        // The lazy, private bundled Needle C API; no native framework is linked into the app at launch.
        .library(name: "ZirmetoWhistle", targets: ["ZirmetoWhistle"]),
        // The lazy, private bundled transcribe.cpp C API; no native framework is linked into the app at launch.
        .library(name: "ZirmetoCohere", targets: ["ZirmetoCohere"]),
        // The lazy, private bundled llama.cpp C API; no native framework is linked into the app at launch.
        .library(name: "ZirmetoLlama", targets: ["ZirmetoLlama"]),
        .library(name: "ZirmetoAudio", targets: ["ZirmetoAudio"]),
        // The only importer of SherpaOnnxC, which iOS builds link (see above); on macOS it has no native code.
        .library(name: "ZirmetoSherpa", targets: ["ZirmetoSherpa"])
    ],
    // Zstandard decompresses the seekable .zst of every model file from the model host (`ZstdDecompressor`); Android
    // links zstd-jni with the same release.
    dependencies: [.package(url: "https://github.com/facebook/zstd.git", revision: "f8745da6ff1ad1e7bab384bd1f9d742439278e99"),
        .package(url: "https://github.com/alta/swift-opus.git", revision: "6f3cb6bd3ffed1fe5f06d00a962d5c191a50daf8")],
    targets: [
        .target(name: "CWhistleDSP", dependencies: [.target(name: "onnxruntime", condition: iOSOnly)],
                cSettings: [.unsafeFlags(["-ffp-contract=off"])],
                linkerSettings: [.linkedLibrary("c++", .when(platforms: [.iOS])),
                                 .linkedLibrary("objc", .when(platforms: [.iOS])),
                                 .linkedFramework("Foundation", .when(platforms: [.iOS])),
                                 .linkedFramework("CoreFoundation", .when(platforms: [.iOS])),
                                 .linkedFramework("CoreML", .when(platforms: [.iOS])),
                                 .linkedFramework("Accelerate", .when(platforms: [.iOS]))]),
        .target(name: "CCohereBridge", path: "Sources/CCohereBridge", publicHeadersPath: "include"),
        .target(name: "ZirmetoCohere", dependencies: ["CCohereBridge", "ZirmetoEngine", "ZirmetoNotebook"],
                path: "Packages/ZirmetoCohere/Sources/ZirmetoCohere"),
        .testTarget(name: "ZirmetoCohereTests", dependencies: ["ZirmetoCohere", "ZirmetoEngine", "ZirmetoNotebook"],
                    path: "Packages/ZirmetoCohere/Tests/ZirmetoCohereTests"),
        .target(name: "CLlamaBridge", path: "Sources/CLlamaBridge", publicHeadersPath: "include"),
        .target(name: "ZirmetoLlama", dependencies: ["CLlamaBridge", "ZirmetoEngine"],
                path: "Packages/ZirmetoLlama/Sources/ZirmetoLlama"),
        .testTarget(name: "ZirmetoLlamaTests", dependencies: ["ZirmetoLlama", "ZirmetoEngine"],
                    path: "Packages/ZirmetoLlama/Tests/ZirmetoLlamaTests"),
        .target(name: "ZirmetoWhistle", dependencies: ["CWhistleDSP", "ZirmetoNotebook"],
                path: "Packages/ZirmetoWhistle/Sources/ZirmetoWhistle", resources: [.process("Resources")]),
        .testTarget(name: "ZirmetoWhistleTests", dependencies: ["ZirmetoWhistle"],
                    path: "Packages/ZirmetoWhistle/Tests/ZirmetoWhistleTests"),
        .testTarget(name: "ZirmetoAudioTests", dependencies: ["ZirmetoAudio", "ZirmetoCore"], path: "Packages/ZirmetoAudio/Tests/ZirmetoAudioTests"),
        .target(name: "COpusBridge", dependencies: [.product(name: "Copus", package: "swift-opus")]),
        .target(name: "ZirmetoAudio", dependencies: ["ZirmetoCore", "COpusBridge"], path: "Packages/ZirmetoAudio/Sources/ZirmetoAudio"),
        .testTarget(name: "ZirmetoInferenceTests", dependencies: ["ZirmetoAudio", "ZirmetoInference", "ZirmetoEngine", "ZirmetoEngineTesting", "ZirmetoNotebook", "ZirmetoCore", "ZirmetoWhistle", .product(name: "libzstd", package: "zstd")], path: "Packages/ZirmetoInference/Tests/ZirmetoInferenceTests"),
        .target(name: "CEmbeddingORT", dependencies: [.target(name: "onnxruntime", condition: iOSOnly)],
                path: "Sources/CEmbeddingORT", publicHeadersPath: "include",
                linkerSettings: [.linkedLibrary("c++", .when(platforms: [.iOS])),
                                 .linkedFramework("Foundation", .when(platforms: [.iOS])),
                                 .linkedFramework("CoreML", .when(platforms: [.iOS])),
                                 .linkedFramework("Accelerate", .when(platforms: [.iOS]))]),
        .target(name: "ZirmetoInference", dependencies: ["ZirmetoCore", "ZirmetoEngine", "ZirmetoNotebook", "ZirmetoWhistle", "CEmbeddingORT", .product(name: "libzstd", package: "zstd")], path: "Packages/ZirmetoInference/Sources/ZirmetoInference"),
        .target(name: "CZlib", path: "Sources/CZlib", publicHeadersPath: ".", linkerSettings: [.linkedLibrary("z")]),
        .target(name: "ZirmetoCore", dependencies: ["CZlib"]),
        .testTarget(name: "ZirmetoCoreTests", dependencies: ["ZirmetoCore"], resources: [.copy("Resources/zip"), .copy("Resources/identity")]),
        .target(name: "ZirmetoNotebook", dependencies: ["ZirmetoCore"], path: "Packages/ZirmetoNotebook/Sources/ZirmetoNotebook",
                resources: [.copy("Resources/lid.176.ftz")]),
        .testTarget(name: "ZirmetoNotebookTests", dependencies: ["ZirmetoNotebook", "ZirmetoCore", "ZirmetoWhistle"], path: "Packages/ZirmetoNotebook/Tests/ZirmetoNotebookTests",
                    resources: [.copy("Resources/transcription-parity"), .copy("Resources/export"), .copy("Resources/head-start"), .copy("Resources/interjections"), .copy("Resources/markdown"), .copy("Resources/marked-moments"), .copy("Resources/semantic-search"), .copy("Resources/status-badges")]),
        .target(name: "ZirmetoEngine", dependencies: ["ZirmetoCore", "ZirmetoNotebook"], path: "Packages/ZirmetoEngine/Sources/ZirmetoEngine", resources: [.copy("Resources/import-types.json"), .copy("Resources/local-llm-tiers.json")]),
        .target(name: "ZirmetoEngineTesting", dependencies: ["ZirmetoCore", "ZirmetoEngine", "ZirmetoNotebook"], path: "Packages/ZirmetoEngine/Sources/ZirmetoEngineTesting"),
        .testTarget(name: "ZirmetoEngineTests", dependencies: ["ZirmetoAudio", "ZirmetoCore", "ZirmetoEngine", "ZirmetoEngineTesting", "ZirmetoNotebook"], path: "Packages/ZirmetoEngine/Tests/ZirmetoEngineTests",
                    resources: [.copy("Resources/cross-app-vectors"), .copy("Resources/language-tag"), .copy("Resources/model-host")]),
        sherpaTarget,
        .testTarget(name: "ZirmetoSherpaTests", dependencies: ["ZirmetoSherpa", "ZirmetoEngine", "ZirmetoNotebook"], path: "Packages/ZirmetoSherpa/Tests/ZirmetoSherpaTests")
    ] + sherpaBinaries
)
