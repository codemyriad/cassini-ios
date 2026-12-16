// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef ZIRMETO_EMBEDDING_ORT_H
#define ZIRMETO_EMBEDDING_ORT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ZirmetoEmbedder ZirmetoEmbedder;

/// Returns 1 when pinned iOS ONNX Runtime 1.27.1 is compiled in, 0 on host-only macOS builds.
int zirmeto_embedder_runtime_available(void);

/// Creates a batch-size-1 EmbeddingGemma 2 ONNX Runtime 1.27.1 session with telemetry disabled.
ZirmetoEmbedder *zirmeto_embedder_create(const char *model_path, char *error, size_t capacity);

/// Runs a single tokenized sequence (`input_ids`, `attention_mask` of length `seq_len` in [1, 512])
/// and writes the 768d float32 `sentence_embedding` into `output_768`. Returns 1 on success, 0 on failure.
int zirmeto_embedder_run(
    ZirmetoEmbedder *embedder,
    const int64_t *input_ids,
    const int64_t *attention_mask,
    size_t seq_len,
    float *output_768,
    char *error,
    size_t capacity
);

/// Releases the ONNX Runtime session, environment, and arena memory immediately.
void zirmeto_embedder_destroy(ZirmetoEmbedder *embedder);

#ifdef __cplusplus
}
#endif

#endif
