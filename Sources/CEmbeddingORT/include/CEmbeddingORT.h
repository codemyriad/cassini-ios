// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef CASSINI_EMBEDDING_ORT_H
#define CASSINI_EMBEDDING_ORT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CassiniEmbedder CassiniEmbedder;

/// Returns 1 when pinned iOS ONNX Runtime 1.27.1 is compiled in, 0 on host-only macOS builds.
int cassini_embedder_runtime_available(void);

/// Creates a batch-size-1 EmbeddingGemma 2 ONNX Runtime 1.27.1 session with telemetry disabled.
CassiniEmbedder *cassini_embedder_create(const char *model_path, char *error, size_t capacity);

/// Runs a single tokenized sequence (`input_ids`, `attention_mask` of length `seq_len` in [1, 512])
/// and writes the 768d float32 `sentence_embedding` into `output_768`. Returns 1 on success, 0 on failure.
int cassini_embedder_run(
    CassiniEmbedder *embedder,
    const int64_t *input_ids,
    const int64_t *attention_mask,
    size_t seq_len,
    float *output_768,
    char *error,
    size_t capacity
);

/// Releases the ONNX Runtime session, environment, and arena memory immediately.
void cassini_embedder_destroy(CassiniEmbedder *embedder);

#ifdef __cplusplus
}
#endif

#endif
