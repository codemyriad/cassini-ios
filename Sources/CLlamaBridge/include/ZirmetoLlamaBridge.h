#ifndef ZIRMETO_LLAMA_BRIDGE_H
#define ZIRMETO_LLAMA_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct zirmeto_llama_context zirmeto_llama_context;

typedef enum zirmeto_llama_kv_type {
    ZIRMETO_LLAMA_KV_F16 = 0,
    ZIRMETO_LLAMA_KV_Q8_0 = 1,
    ZIRMETO_LLAMA_KV_Q4_0 = 2
} zirmeto_llama_kv_type;

typedef struct zirmeto_llama_message {
    const char * role;
    const char * content;
} zirmeto_llama_message;

typedef struct zirmeto_llama_result {
    int status;
    bool cancelled;
    char * content;        /* heap-allocated, freed by zirmeto_llama_result_free */
    char * finish_reason;  /* heap-allocated ("stop", "length", "cancelled"), freed by zirmeto_llama_result_free */
    int prompt_tokens;
    int completion_tokens;
    int elapsed_ms;
} zirmeto_llama_result;

/// Opens the private llama.cpp runtime at `library_path`, loads `model_path` with mmap
/// (trying Metal GPU offload first when `prefer_metal` is true, falling back to CPU),
/// and initializes a context with `ctx_size`, quantized KV cache (`kv_type`), and `flash_attn`.
/// Returns 0 on success or a non-zero error code.
int zirmeto_llama_open(const char * library_path,
                       const char * model_path,
                       int ctx_size,
                       zirmeto_llama_kv_type kv_type,
                       bool flash_attn,
                       int n_threads,
                       bool prefer_metal,
                       zirmeto_llama_context ** out_ctx);

/// Counts tokens for `text` using the loaded model's tokenizer, or returns -1 on error.
int zirmeto_llama_count_tokens(zirmeto_llama_context * ctx, const char * text);

/// Runs one chat completion synchronously (serialized per context). Checks the atomic cancel flag
/// during prompt evaluation and every generated token.
int zirmeto_llama_complete(zirmeto_llama_context * ctx,
                           const zirmeto_llama_message * messages,
                           size_t message_count,
                           int max_tokens,
                           double temperature,
                           double repeat_penalty,
                           bool enable_thinking,
                           zirmeto_llama_result * out_result);

/// Thread-safe, lock-free cancellation request; aborts an in-flight prefill or decode promptly.
void zirmeto_llama_cancel(zirmeto_llama_context * ctx);

/// Frees heap strings inside `result`.
void zirmeto_llama_result_free(zirmeto_llama_result * result);

/// Releases the llama.cpp context, model weights, KV cache, and dlopen handle.
void zirmeto_llama_close(zirmeto_llama_context * ctx);

/// Test-only hook invoked between the bridge's initial cancellation check and
/// acquiring the mutex / entering the runtime's `complete` entry point.
typedef void (*zirmeto_llama_pre_runtime_hook)(void * user_data);
void zirmeto_llama_set_pre_runtime_hook_for_testing(zirmeto_llama_context * ctx,
                                                    zirmeto_llama_pre_runtime_hook hook,
                                                    void * user_data);

#ifdef __cplusplus
}
#endif

#endif /* ZIRMETO_LLAMA_BRIDGE_H */
