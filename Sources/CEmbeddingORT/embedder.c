// SPDX-License-Identifier: GPL-3.0-or-later
#include "CEmbeddingORT.h"
#include <stdio.h>

#if defined(__APPLE__)
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE && !__has_include(<onnxruntime/onnxruntime_c_api.h>)
#error "The pinned iOS ONNX Runtime headers are required; no device stubs"
#endif
#endif

#if __has_include(<onnxruntime/onnxruntime_c_api.h>)
#include <onnxruntime/onnxruntime_c_api.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct CassiniEmbedder {
    const OrtApi *api;
    OrtEnv *env;
    OrtSession *session;
    OrtMemoryInfo *memory;
};

static int checked(CassiniEmbedder *e, OrtStatus *status, char *error, size_t capacity) {
    if (!status) return 1;
    if (error && capacity > 0) {
        snprintf(error, capacity, "%s", e->api->GetErrorMessage(status));
    }
    e->api->ReleaseStatus(status);
    return 0;
}

int cassini_embedder_runtime_available(void) {
    return 1;
}

void cassini_embedder_destroy(CassiniEmbedder *e) {
    if (!e) return;
    if (e->memory) e->api->ReleaseMemoryInfo(e->memory);
    if (e->session) e->api->ReleaseSession(e->session);
    if (e->env) e->api->ReleaseEnv(e->env);
    free(e);
}

CassiniEmbedder *cassini_embedder_create(const char *model_path, char *error, size_t capacity) {
    if (!model_path || !*model_path) {
        if (error && capacity > 0) snprintf(error, capacity, "Empty model path");
        return NULL;
    }
    CassiniEmbedder *e = calloc(1, sizeof *e);
    if (!e) {
        if (error && capacity > 0) snprintf(error, capacity, "Out of memory");
        return NULL;
    }
    const OrtApiBase *base = OrtGetApiBase();
    if (!base || strcmp(base->GetVersionString(), "1.27.1") != 0 || !(e->api = base->GetApi(ORT_API_VERSION))) {
        if (error && capacity > 0) snprintf(error, capacity, "Expected pinned iOS ONNX Runtime 1.27.1");
        goto fail;
    }

    OrtSessionOptions *options = NULL;
    #define CHECK(expr) if (!checked(e, (expr), error, capacity)) goto options_fail
    CHECK(e->api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "cassini-embedder", &e->env));
    CHECK(e->api->DisableTelemetryEvents(e->env));
    CHECK(e->api->CreateSessionOptions(&options));
    CHECK(e->api->SetIntraOpNumThreads(options, 1));
    CHECK(e->api->SetInterOpNumThreads(options, 1));
    CHECK(e->api->CreateSession(e->env, model_path, options, &e->session));
    CHECK(e->api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &e->memory));
    e->api->ReleaseSessionOptions(options);
    return e;

options_fail:
    if (options) e->api->ReleaseSessionOptions(options);
fail:
    cassini_embedder_destroy(e);
    return NULL;
    #undef CHECK
}

int cassini_embedder_run(
    CassiniEmbedder *e,
    const int64_t *input_ids,
    const int64_t *attention_mask,
    size_t seq_len,
    float *output_768,
    char *error,
    size_t capacity
) {
    if (!e || !input_ids || !attention_mask || !output_768 || seq_len == 0 || seq_len > 512) {
        if (error && capacity > 0) snprintf(error, capacity, "Invalid embedding input arguments");
        return 0;
    }

    int64_t shape[2] = {1, (int64_t)seq_len};
    int64_t empty_shape[2] = {0, 512};
    float dummy_multimodal = 0.0f;
    size_t bytes = seq_len * sizeof(int64_t);
    const char *in_names[5] = {
        "input_ids",
        "attention_mask",
        "image_features",
        "video_features",
        "audio_features"
    };
    const char *out_names[1] = {"sentence_embedding"};
    OrtValue *inputs[5] = {NULL, NULL, NULL, NULL, NULL};
    OrtValue *outputs[1] = {NULL};
    OrtTensorTypeAndShapeInfo *shape_info = NULL;
    ONNXTensorElementDataType element_type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
    int ok = 0;

    #define CHECK(expr) if (!checked(e, (expr), error, capacity)) goto done
    CHECK(e->api->CreateTensorWithDataAsOrtValue(
        e->memory, (void *)input_ids, bytes, shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &inputs[0]));
    CHECK(e->api->CreateTensorWithDataAsOrtValue(
        e->memory, (void *)attention_mask, bytes, shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &inputs[1]));
    for (int i = 2; i < 5; ++i) {
        CHECK(e->api->CreateTensorWithDataAsOrtValue(
            e->memory, (void *)&dummy_multimodal, 0, empty_shape, 2,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &inputs[i]));
    }
    CHECK(e->api->Run(
        e->session, NULL, in_names, (const OrtValue *const *)inputs, 5, out_names, 1, outputs));
    CHECK(e->api->GetTensorTypeAndShape(outputs[0], &shape_info));
    size_t element_count = 0;
    CHECK(e->api->GetTensorShapeElementCount(shape_info, &element_count));
    CHECK(e->api->GetTensorElementType(shape_info, &element_type));
    if (element_count != 768 || element_type != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
        if (error && capacity > 0) {
            snprintf(error, capacity, "Expected 768d float32 sentence_embedding, got count=%zu type=%d",
                     element_count, (int)element_type);
        }
        goto done;
    }
    void *raw_out = NULL;
    CHECK(e->api->GetTensorMutableData(outputs[0], &raw_out));
    memcpy(output_768, raw_out, 768 * sizeof(float));
    ok = 1;

done:
    if (shape_info) e->api->ReleaseTensorTypeAndShapeInfo(shape_info);
    for (int i = 0; i < 5; ++i) {
        if (inputs[i]) e->api->ReleaseValue(inputs[i]);
    }
    if (outputs[0]) e->api->ReleaseValue(outputs[0]);
    return ok;
    #undef CHECK
}

#else
struct CassiniEmbedder { int unused; };

int cassini_embedder_runtime_available(void) {
    return 0;
}

CassiniEmbedder *cassini_embedder_create(const char *model_path, char *error, size_t capacity) {
    (void)model_path;
    if (error && capacity > 0) {
        snprintf(error, capacity, "ONNX Runtime is only linked on iOS");
    }
    return NULL;
}

int cassini_embedder_run(
    CassiniEmbedder *embedder,
    const int64_t *input_ids,
    const int64_t *attention_mask,
    size_t seq_len,
    float *output_768,
    char *error,
    size_t capacity
) {
    (void)embedder; (void)input_ids; (void)attention_mask; (void)seq_len; (void)output_768;
    if (error && capacity > 0) {
        snprintf(error, capacity, "ONNX Runtime is only linked on iOS");
    }
    return 0;
}

void cassini_embedder_destroy(CassiniEmbedder *embedder) {
    (void)embedder;
}
#endif
