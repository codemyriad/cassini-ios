import CLlamaBridge
import Dispatch
import Foundation
import Testing
import ZirmetoEngine
@testable import ZirmetoLlama

private final class GateState: @unchecked Sendable {
    let reached = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
}

private struct SendableOpaque: @unchecked Sendable {
    let pointer: OpaquePointer
}

private func preRuntimeGateCallback(_ userData: UnsafeMutableRawPointer?) {
    guard let userData else { return }
    let gate = Unmanaged<GateState>.fromOpaque(userData).takeUnretainedValue()
    gate.reached.signal()
    gate.release.wait()
}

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

    @Test func cancellationBetweenBridgeCheckAndRuntimeEntryIsNotLost() throws {
        #if os(macOS)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("llama-cancel-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cSource = """
        #include <stdatomic.h>
        #include <stdbool.h>
        #include <stddef.h>
        #include <stdlib.h>
        #include <string.h>

        typedef struct { const char * role; const char * content; } msg_c;
        typedef struct {
            int status;
            bool cancelled;
            char * content;
            char * finish_reason;
            int prompt_tokens;
            int completion_tokens;
            int elapsed_ms;
        } result_c;

        typedef struct {
            atomic_bool cancelled;
            atomic_int complete_entered;
        } mock_impl;

        int zirmeto_llama_rt_open(const char * model_path, int ctx_size, int kv_type,
                                  bool flash_attn, int n_threads, bool prefer_metal, void ** out_impl) {
            (void)model_path; (void)ctx_size; (void)kv_type; (void)flash_attn; (void)n_threads; (void)prefer_metal;
            mock_impl * impl = calloc(1, sizeof(*impl));
            if (!impl) return -1;
            atomic_init(&impl->cancelled, false);
            atomic_init(&impl->complete_entered, 0);
            *out_impl = impl;
            return 0;
        }

        int zirmeto_llama_rt_count_tokens(void * opaque, const char * text) {
            (void)opaque;
            return text ? (int)strlen(text) : -1;
        }

        int zirmeto_llama_rt_complete(void * opaque, const msg_c * messages, size_t message_count,
                                      int max_tokens, double temperature, double repeat_penalty,
                                      bool enable_thinking, result_c * out_result) {
            (void)messages; (void)message_count; (void)max_tokens;
            (void)temperature; (void)repeat_penalty; (void)enable_thinking;
            mock_impl * impl = (mock_impl *)opaque;
            atomic_fetch_add(&impl->complete_entered, 1);
            memset(out_result, 0, sizeof(*out_result));
            if (atomic_load(&impl->cancelled)) {
                out_result->cancelled = true;
                out_result->finish_reason = strdup("cancelled");
                return 0;
            }
            out_result->content = strdup("unexpected-generation");
            out_result->finish_reason = strdup("stop");
            out_result->completion_tokens = 1;
            return 0;
        }

        void zirmeto_llama_rt_cancel(void * opaque) {
            mock_impl * impl = (mock_impl *)opaque;
            if (impl) atomic_store(&impl->cancelled, true);
        }

        void zirmeto_llama_rt_result_free(result_c * result) {
            if (!result) return;
            free(result->content);
            free(result->finish_reason);
            result->content = NULL;
            result->finish_reason = NULL;
        }

        void zirmeto_llama_rt_close(void * opaque) {
            free(opaque);
        }
        """

        let sourceURL = tempDir.appendingPathComponent("mock_runtime.c")
        let dylibURL = tempDir.appendingPathComponent("libmock_llama.dylib")
        let modelURL = tempDir.appendingPathComponent("dummy.gguf")
        try Data(cSource.utf8).write(to: sourceURL)
        try Data("gguf".utf8).write(to: modelURL)

        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        clang.arguments = ["-shared", "-fPIC", "-o", dylibURL.path, sourceURL.path]
        try clang.run()
        clang.waitUntilExit()
        #expect(clang.terminationStatus == 0)

        var ctx: OpaquePointer?
        let openStatus = dylibURL.path.withCString { libPath in
            modelURL.path.withCString { modelPath in
                zirmeto_llama_open(libPath, modelPath, 2048, ZIRMETO_LLAMA_KV_Q8_0, true, 1, false, &ctx)
            }
        }
        #expect(openStatus == 0)
        let handle = try #require(ctx)
        defer { zirmeto_llama_close(handle) }

        let gate = GateState()
        let gatePtr = Unmanaged.passUnretained(gate).toOpaque()
        zirmeto_llama_set_pre_runtime_hook_for_testing(handle, preRuntimeGateCallback, gatePtr)

        let done = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable {
            var status: Int32 = -999
            var cancelled = false
            var finishReason: String?
            var content: String?
        }
        let box = ResultBox()

        let sendableHandle = SendableOpaque(pointer: handle)
        DispatchQueue.global(qos: .userInitiated).async {
            var raw = zirmeto_llama_result()
            defer { zirmeto_llama_result_free(&raw) }
            let role = strdup("user")
            let content = strdup("hello")
            defer { free(role); free(content) }
            var msg = zirmeto_llama_message(role: role, content: content)
            box.status = zirmeto_llama_complete(sendableHandle.pointer, &msg, 1, 32, 0.0, 1.0, false, &raw)
            box.cancelled = raw.cancelled
            box.finishReason = raw.finish_reason.map { String(cString: $0) }
            box.content = raw.content.map { String(cString: $0) }
            done.signal()
        }

        // Wait deterministically until the worker thread has passed bridge.c's initial
        // cancellation check and is paused before runtime entry.
        gate.reached.wait()
        zirmeto_llama_cancel(handle)
        gate.release.signal()
        done.wait()

        #expect(box.status == 0)
        #expect(box.cancelled)
        #expect(box.finishReason == "cancelled")
        #expect(box.content == nil)

        // Cancellation remains sticky for any subsequent complete() call on the same context.
        zirmeto_llama_set_pre_runtime_hook_for_testing(handle, nil, nil)
        var second = zirmeto_llama_result()
        defer { zirmeto_llama_result_free(&second) }
        let status2 = zirmeto_llama_complete(handle, nil, 0, 16, 0.0, 1.0, false, &second)
        #expect(status2 == 0)
        #expect(second.cancelled)
        #expect(second.finish_reason.map { String(cString: $0) } == "cancelled")
        #endif
    }

    @Test func runtimeSourceKeepsCancellationSticky() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let cppURL = root.appendingPathComponent("Llama/zirmeto_llama_runtime.cpp")
        let source = try String(contentsOf: cppURL, encoding: .utf8)
        #expect(!source.contains("cancelled.store(false"))
        #expect(source.contains("if (impl->cancelled.load(std::memory_order_acquire))"))
    }
}
