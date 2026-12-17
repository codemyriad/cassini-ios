import CLlamaBridge
import Foundation
import Testing
import ZirmetoEngine
@testable import ZirmetoLlama

struct LlamaRuntimeTests {
    @Test func kvCacheConfigMapsSafelyWithQ8Default() {
        let q8 = LlamaConfig(modelPath: "/tmp/m.gguf", modelName: "m", ctxSize: 16384, kvCache: "q8_0")
        #expect(q8.cKVType == ZIRMETO_LLAMA_KV_Q8_0)

        let q4 = LlamaConfig(modelPath: "/tmp/m.gguf", modelName: "m", ctxSize: 24576, kvCache: "q4_0")
        #expect(q4.cKVType == ZIRMETO_LLAMA_KV_Q4_0)

        let f16 = LlamaConfig(modelPath: "/tmp/m.gguf", modelName: "m", ctxSize: 24576, kvCache: "f16")
        #expect(f16.cKVType == ZIRMETO_LLAMA_KV_F16)

        // Unknown KV strings default to q8_0 rather than unquantized f16 to protect iOS Jetsam limits.
        let unknown = LlamaConfig(modelPath: "/tmp/m.gguf", modelName: "m", ctxSize: 4096, kvCache: "unknown")
        #expect(unknown.cKVType == ZIRMETO_LLAMA_KV_Q8_0)
    }

    @Test func missingLibraryOrModelThrowsTypedErrors() throws {
        try LlamaRuntime.ensureTelemetryDisabled()
        #expect(ProcessInfo.processInfo.environment["DO_NOT_TRACK"] == "1")
        #expect(ProcessInfo.processInfo.environment["NEEDLE_TELEMETRY"] == "0")
        #expect(ProcessInfo.processInfo.environment["ORT_DISABLE_TELEMETRY"] == "1")

        let cfg = LlamaConfig(modelPath: "/nonexistent/model.gguf", modelName: "test", ctxSize: 4096)
        #expect(throws: LlamaRuntimeError.unavailable) {
            _ = try LlamaLocalLLMBackend(config: cfg, libraryURL: nil)
        }
        #expect(throws: LlamaRuntimeError.missingModel) {
            _ = try LlamaLocalLLMBackend(config: cfg, libraryURL: URL(fileURLWithPath: "/usr/lib/libSystem.B.dylib"))
        }
    }
}
