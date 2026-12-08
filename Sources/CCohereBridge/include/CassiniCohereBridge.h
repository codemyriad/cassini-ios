#ifndef CASSINI_COHERE_BRIDGE_H
#define CASSINI_COHERE_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct cassini_cohere_context cassini_cohere_context;

typedef struct cassini_cohere_word {
    int64_t t0_ms;
    int64_t t1_ms;
    char * text; /* heap-allocated, freed by cassini_cohere_result_free */
} cassini_cohere_word;

typedef struct cassini_cohere_result {
    int status;
    bool partial;
    char * full_text; /* heap-allocated, freed by cassini_cohere_result_free */
    cassini_cohere_word * words;
    size_t word_count;
} cassini_cohere_result;

/// Opens the private transcribe.cpp runtime at `library_path`, loads `model_path` with mmap
/// (trying Metal first when `prefer_metal` is true, falling back to CPU), and creates a session
/// with `n_threads` threads. Returns 0 on success or a non-zero error code.
int cassini_cohere_open(const char * library_path,
                        const char * model_path,
                        int n_threads,
                        bool prefer_metal,
                        cassini_cohere_context ** out_ctx);

/// Runs one 16 kHz mono float32 PCM segment through the session with word timestamps and verbatim style.
/// Serialized internally with a mutex per context. Treats TRANSCRIBE_OK (0), OUTPUT_TRUNCATED (18),
/// and OUTPUT_REPETITION (19) as result-bearing (setting `out_result->partial = true` for 18/19).
int cassini_cohere_run(cassini_cohere_context * ctx,
                       const float * pcm,
                       int n_samples,
                       const char * language,
                       cassini_cohere_result * out_result);

/// Frees heap strings and word array inside `result`.
void cassini_cohere_result_free(cassini_cohere_result * result);

/// Releases the session, model, and dlopen handle.
void cassini_cohere_close(cassini_cohere_context * ctx);

#ifdef __cplusplus
}
#endif

#endif /* CASSINI_COHERE_BRIDGE_H */
