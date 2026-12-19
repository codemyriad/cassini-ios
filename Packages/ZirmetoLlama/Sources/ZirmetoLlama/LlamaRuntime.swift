import CLlamaBridge
import Darwin
import Foundation
import os
import Synchronization
import ZirmetoEngine

public enum LlamaRuntimeError: Error, Equatable, Sendable {
    /// This build or architecture does not ship the private llama.cpp runtime framework.
    case unavailable
    /// The GGUF model file is missing on disk.
    case missingModel
    /// Telemetry opt-out environment variables could not be applied.
    case privacyEnvironmentFailed
    /// Model loading or context initialization failed.
    case loadFailed(Int32)
    /// Inference failed with a non-zero status code.
    case runFailed(Int32)
}

/// Configuration for one on-device llama.cpp session, derived from `LocalLLMRuntimeConfig`
/// or standalone title-refinement parameters.
public struct LlamaConfig: Equatable, Sendable {
    public let modelPath: String
    public let modelName: String
    public let ctxSize: Int
    public let kvCache: String
    public let flashAttn: Bool
    public let nThreads: Int
    public let preferMetal: Bool

    public init(
        modelPath: String,
        modelName: String,
        ctxSize: Int,
        kvCache: String = "q8_0",
        flashAttn: Bool = true,
        nThreads: Int = LlamaConfig.defaultThreadCount(),
        preferMetal: Bool = true
    ) {
        self.modelPath = modelPath
        self.modelName = modelName
        self.ctxSize = max(512, ctxSize)
        self.kvCache = kvCache
        self.flashAttn = flashAttn
        self.nThreads = max(1, nThreads)
        self.preferMetal = preferMetal
    }

    public init(
        modelPath: String,
        modelName: String,
        runtimeConfig: LocalLLMRuntimeConfig,
        nThreads: Int = LlamaConfig.defaultThreadCount(),
        preferMetal: Bool = true
    ) {
        self.init(
            modelPath: modelPath,
            modelName: modelName,
            ctxSize: runtimeConfig.ctxSize,
            kvCache: runtimeConfig.kvCache,
            flashAttn: runtimeConfig.flashAttn,
            nThreads: nThreads,
            preferMetal: preferMetal
        )
    }

    public static func defaultThreadCount() -> Int {
        max(1, min(4, ProcessInfo.processInfo.activeProcessorCount - 1))
    }

    /// Maps catalog KV-cache string (`q8_0`, `q4_0`, `f16`) to the C bridge enum,
    /// defaulting to `q8_0` so iOS never silently allocates an unquantized `f16` cache.
    public var cKVType: zirmeto_llama_kv_type {
        switch kvCache.lowercased() {
        case "f16": ZIRMETO_LLAMA_KV_F16
        case "q4_0": ZIRMETO_LLAMA_KV_Q4_0
        default: ZIRMETO_LLAMA_KV_Q8_0
        }
    }
}

/// Private bundled `llama.cpp` runtime (`b12847`, MIT) with embedded Metal shaders on arm64 iOS devices.
/// Lazy-loaded via `dlopen` from `Frameworks/ZirmetoLlamaRuntime.framework/ZirmetoLlamaRuntime` so app launch
/// and macOS `swift test` never link native code.
public enum LlamaRuntime {
    private static let logger = Logger(subsystem: "io.codemyriad.zirmeto", category: "LlamaRuntime")
    public static let frameworkName = "ZirmetoLlamaRuntime.framework"
    public static let binaryName = "ZirmetoLlamaRuntime"

    /// Path to the embedded private framework binary in `bundle`, or `nil` when absent.
    public static func libraryURL(in bundle: Bundle = .main) -> URL? {
        #if os(iOS) && arch(arm64)
        guard let frameworks = bundle.privateFrameworksURL else { return nil }
        let url = frameworks
            .appendingPathComponent(frameworkName, isDirectory: true)
            .appendingPathComponent(binaryName)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return url
        #else
        return nil
        #endif
    }

    /// Whether this build bundles the private llama.cpp runtime on an arm64 iOS target.
    public static var isAvailable: Bool { libraryURL() != nil }

    /// Enforces `contract/MODELS.md` telemetry opt-out before loading any native engine.
    public static func ensureTelemetryDisabled() throws {
        let required = [
            ("DO_NOT_TRACK", "1"),
            ("NEEDLE_TELEMETRY", "0"),
            ("ORT_DISABLE_TELEMETRY", "1"),
        ]
        for (key, value) in required {
            guard setenv(key, value, 1) == 0 else { throw LlamaRuntimeError.privacyEnvironmentFailed }
        }
    }
}

private struct SendableLlamaContext: @unchecked Sendable {
    let pointer: OpaquePointer
}

/// On-device Metal-accelerated `llama.cpp` backend conforming to `ZirmetoEngine.LocalLLMBackend`.
///
/// Honors iPhone Tier 1 (`low-ram`, `q8_0` KV) and iPadOS Tier 2 (`balanced`, `q4_0`/`q8_0` KV) Jetsam caps.
/// Swift Task cancellation or explicit `cancel()` triggers `zirmeto_llama_cancel` immediately so prefill
/// and token generation abort without waiting for completion. Releasing this instance frees model weights
/// and Metal KV-cache memory.
public final class LlamaLocalLLMBackend: LocalLLMBackend, @unchecked Sendable {
    public let modelName: String
    private let context: SendableLlamaContext
    private let closed = Mutex(false)

    public init(config: LlamaConfig, libraryURL: URL? = LlamaRuntime.libraryURL()) throws {
        try LlamaRuntime.ensureTelemetryDisabled()
        guard let libraryURL else { throw LlamaRuntimeError.unavailable }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: config.modelPath, isDirectory: &isDir), !isDir.boolValue else {
            throw LlamaRuntimeError.missingModel
        }
        #if targetEnvironment(simulator)
        let preferMetal = false
        #else
        let preferMetal = config.preferMetal
        #endif
        var ctx: OpaquePointer?
        let status = libraryURL.path.withCString { libPath in
            config.modelPath.withCString { modelPath in
                zirmeto_llama_open(
                    libPath,
                    modelPath,
                    Int32(config.ctxSize),
                    config.cKVType,
                    config.flashAttn,
                    Int32(config.nThreads),
                    preferMetal,
                    &ctx
                )
            }
        }
        guard status == 0, let ctx else {
            throw LlamaRuntimeError.loadFailed(status)
        }
        self.modelName = config.modelName
        self.context = SendableLlamaContext(pointer: ctx)
    }

    public func countTokens(_ text: String) -> Int? {
        guard !closed.withLock({ $0 }) else { return nil }
        let n = text.withCString { zirmeto_llama_count_tokens(context.pointer, $0) }
        return n >= 0 ? Int(n) : nil
    }

    /// Requests immediate lock-free cancellation of any in-flight generation.
    public func cancel() {
        guard !closed.withLock({ $0 }) else { return }
        zirmeto_llama_cancel(context.pointer)
    }

    public func complete(_ request: LocalLLMCompletionRequest) async throws -> LocalLLMCompletionResponse {
        try Task.checkCancellation()
        let ctx = self.context
        let model = self.modelName
        let enableThinking: Bool = {
            if let explicit = request.chatTemplateKwargs?["enable_thinking"] {
                return explicit
            }
            return (request.thinkingBudget ?? 0) != 0
        }()
        let repeatPenalty = request.repeatPenalty ?? 1.0

        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) {
                try Task.checkCancellation()
                var raw = zirmeto_llama_result()
                defer { zirmeto_llama_result_free(&raw) }

                let roles = request.messages.map { strdup($0.role.rawValue) }
                let contents = request.messages.map { strdup($0.content) }
                defer {
                    for p in roles { free(p) }
                    for p in contents { free(p) }
                }
                var cMessages: [zirmeto_llama_message] = []
                cMessages.reserveCapacity(request.messages.count)
                for i in 0..<request.messages.count {
                    cMessages.append(zirmeto_llama_message(role: roles[i], content: contents[i]))
                }

                let status: Int32 = cMessages.withUnsafeBufferPointer { buf in
                    zirmeto_llama_complete(
                        ctx.pointer,
                        buf.baseAddress,
                        buf.count,
                        Int32(max(1, request.maxTokens)),
                        request.temperature,
                        repeatPenalty,
                        enableThinking,
                        &raw
                    )
                }

                if raw.cancelled || Task.isCancelled {
                    throw CancellationError()
                }
                guard status == 0 else {
                    throw LlamaRuntimeError.runFailed(status)
                }

                let text = raw.content.map { String(cString: $0) } ?? ""
                let reason = raw.finish_reason.map { String(cString: $0) } ?? "stop"
                return LocalLLMCompletionResponse(
                    content: text,
                    finishReason: reason,
                    promptTokens: Int(raw.prompt_tokens),
                    completionTokens: Int(raw.completion_tokens),
                    elapsedMs: Int(raw.elapsed_ms),
                    model: model
                )
            }.value
        } onCancel: {
            zirmeto_llama_cancel(ctx.pointer)
        }
    }

    deinit {
        closed.withLock { $0 = true }
        zirmeto_llama_close(context.pointer)
    }
}
