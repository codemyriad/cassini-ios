#include "ZirmetoLlamaBridge.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

typedef void * zirmeto_llama_impl_handle;

typedef int (*fn_impl_open)(const char * model_path,
                            int ctx_size,
                            int kv_type,
                            bool flash_attn,
                            int n_threads,
                            bool prefer_metal,
                            zirmeto_llama_impl_handle * out_impl);
typedef int (*fn_impl_count_tokens)(zirmeto_llama_impl_handle impl, const char * text);
typedef int (*fn_impl_complete)(zirmeto_llama_impl_handle impl,
                                const zirmeto_llama_message * messages,
                                size_t message_count,
                                int max_tokens,
                                double temperature,
                                double repeat_penalty,
                                bool enable_thinking,
                                zirmeto_llama_result * out_result);
typedef void (*fn_impl_cancel)(zirmeto_llama_impl_handle impl);
typedef void (*fn_impl_result_free)(zirmeto_llama_result * result);
typedef void (*fn_impl_close)(zirmeto_llama_impl_handle impl);

struct zirmeto_llama_context {
    void * dl_handle;
    zirmeto_llama_impl_handle impl;
    pthread_mutex_t lock;
    atomic_bool cancelled;

    fn_impl_open impl_open;
    fn_impl_count_tokens impl_count_tokens;
    fn_impl_complete impl_complete;
    fn_impl_cancel impl_cancel;
    fn_impl_result_free impl_result_free;
    fn_impl_close impl_close;

    zirmeto_llama_pre_runtime_hook pre_runtime_hook;
    void * pre_runtime_hook_data;
};

static bool resolve_symbols(struct zirmeto_llama_context * ctx) {
    void * h = ctx->dl_handle;
#define LOAD_SYM(field, name) do { \
    ctx->field = dlsym(h, #name); \
    if (!ctx->field) return false; \
} while (0)
    LOAD_SYM(impl_open, zirmeto_llama_rt_open);
    LOAD_SYM(impl_count_tokens, zirmeto_llama_rt_count_tokens);
    LOAD_SYM(impl_complete, zirmeto_llama_rt_complete);
    LOAD_SYM(impl_cancel, zirmeto_llama_rt_cancel);
    LOAD_SYM(impl_result_free, zirmeto_llama_rt_result_free);
    LOAD_SYM(impl_close, zirmeto_llama_rt_close);
#undef LOAD_SYM
    return true;
}

int zirmeto_llama_open(const char * library_path,
                       const char * model_path,
                       int ctx_size,
                       zirmeto_llama_kv_type kv_type,
                       bool flash_attn,
                       int n_threads,
                       bool prefer_metal,
                       zirmeto_llama_context ** out_ctx) {
    if (!library_path || !model_path || !out_ctx) {
        return -1;
    }
    *out_ctx = NULL;

    struct zirmeto_llama_context * ctx = calloc(1, sizeof(*ctx));
    if (!ctx) {
        return -2;
    }
    if (pthread_mutex_init(&ctx->lock, NULL) != 0) {
        free(ctx);
        return -3;
    }
    atomic_init(&ctx->cancelled, false);

    ctx->dl_handle = dlopen(library_path, RTLD_NOW | RTLD_LOCAL);
    if (!ctx->dl_handle) {
        pthread_mutex_destroy(&ctx->lock);
        free(ctx);
        return -4;
    }
    if (!resolve_symbols(ctx)) {
        dlclose(ctx->dl_handle);
        pthread_mutex_destroy(&ctx->lock);
        free(ctx);
        return -5;
    }

    int st = ctx->impl_open(model_path, ctx_size, (int)kv_type, flash_attn, n_threads, prefer_metal, &ctx->impl);
    if (st != 0 || !ctx->impl) {
        dlclose(ctx->dl_handle);
        pthread_mutex_destroy(&ctx->lock);
        free(ctx);
        return st != 0 ? st : -6;
    }

    *out_ctx = ctx;
    return 0;
}

int zirmeto_llama_count_tokens(zirmeto_llama_context * ctx, const char * text) {
    if (!ctx || !ctx->impl || !text) {
        return -1;
    }
    pthread_mutex_lock(&ctx->lock);
    int n = ctx->impl_count_tokens(ctx->impl, text);
    pthread_mutex_unlock(&ctx->lock);
    return n;
}

int zirmeto_llama_complete(zirmeto_llama_context * ctx,
                           const zirmeto_llama_message * messages,
                           size_t message_count,
                           int max_tokens,
                           double temperature,
                           double repeat_penalty,
                           bool enable_thinking,
                           zirmeto_llama_result * out_result) {
    if (!ctx || !ctx->impl || !out_result) {
        return -1;
    }
    memset(out_result, 0, sizeof(*out_result));
    if (atomic_load(&ctx->cancelled)) {
        out_result->cancelled = true;
        out_result->finish_reason = strdup("cancelled");
        return 0;
    }

    if (ctx->pre_runtime_hook) {
        ctx->pre_runtime_hook(ctx->pre_runtime_hook_data);
    }

    pthread_mutex_lock(&ctx->lock);
    if (atomic_load(&ctx->cancelled)) {
        pthread_mutex_unlock(&ctx->lock);
        out_result->cancelled = true;
        out_result->finish_reason = strdup("cancelled");
        return 0;
    }
    int st = ctx->impl_complete(ctx->impl,
                                messages,
                                message_count,
                                max_tokens,
                                temperature,
                                repeat_penalty,
                                enable_thinking,
                                out_result);
    pthread_mutex_unlock(&ctx->lock);
    return st;
}

void zirmeto_llama_cancel(zirmeto_llama_context * ctx) {
    if (!ctx) {
        return;
    }
    atomic_store(&ctx->cancelled, true);
    if (ctx->impl && ctx->impl_cancel) {
        ctx->impl_cancel(ctx->impl);
    }
}

void zirmeto_llama_result_free(zirmeto_llama_result * result) {
    if (!result) {
        return;
    }
    free(result->content);
    free(result->finish_reason);
    result->content = NULL;
    result->finish_reason = NULL;
}

void zirmeto_llama_close(zirmeto_llama_context * ctx) {
    if (!ctx) {
        return;
    }
    atomic_store(&ctx->cancelled, true);
    if (ctx->impl && ctx->impl_cancel) {
        ctx->impl_cancel(ctx->impl);
    }
    pthread_mutex_lock(&ctx->lock);
    if (ctx->impl && ctx->impl_close) {
        ctx->impl_close(ctx->impl);
        ctx->impl = NULL;
    }
    pthread_mutex_unlock(&ctx->lock);
    if (ctx->dl_handle) {
        dlclose(ctx->dl_handle);
        ctx->dl_handle = NULL;
    }
    pthread_mutex_destroy(&ctx->lock);
    free(ctx);
}

void zirmeto_llama_set_pre_runtime_hook_for_testing(zirmeto_llama_context * ctx,
                                                    zirmeto_llama_pre_runtime_hook hook,
                                                    void * user_data) {
    if (!ctx) {
        return;
    }
    pthread_mutex_lock(&ctx->lock);
    ctx->pre_runtime_hook = hook;
    ctx->pre_runtime_hook_data = user_data;
    pthread_mutex_unlock(&ctx->lock);
}
