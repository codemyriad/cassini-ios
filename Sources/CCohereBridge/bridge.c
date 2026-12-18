#include "ZirmetoCohereBridge.h"
#include "../vendor/transcribe.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

typedef void (*fn_model_load_params_init)(struct transcribe_model_load_params *);
typedef transcribe_status (*fn_model_load_file)(const char *, const struct transcribe_model_load_params *, struct transcribe_model **);
typedef void (*fn_model_free)(struct transcribe_model *);
typedef const char * (*fn_model_backend)(const struct transcribe_model *);
typedef void (*fn_session_params_init)(struct transcribe_session_params *);
typedef transcribe_status (*fn_session_init)(struct transcribe_model *, const struct transcribe_session_params *, struct transcribe_session **);
typedef void (*fn_session_free)(struct transcribe_session *);
typedef void (*fn_run_params_init)(struct transcribe_run_params *);
typedef transcribe_status (*fn_run)(struct transcribe_session *, const float *, int, const struct transcribe_run_params *);
typedef const char * (*fn_full_text)(const struct transcribe_session *);
typedef int (*fn_n_words)(const struct transcribe_session *);
typedef void (*fn_word_init)(struct transcribe_word *);
typedef transcribe_status (*fn_get_word)(const struct transcribe_session *, int, struct transcribe_word *);

struct zirmeto_cohere_context {
    void * handle;
    struct transcribe_model * model;
    struct transcribe_session * session;
    pthread_mutex_t lock;

    fn_model_load_params_init model_load_params_init;
    fn_model_load_file model_load_file;
    fn_model_free model_free;
    fn_model_backend model_backend;
    fn_session_params_init session_params_init;
    fn_session_init session_init;
    fn_session_free session_free;
    fn_run_params_init run_params_init;
    fn_run run;
    fn_full_text full_text;
    fn_n_words n_words;
    fn_word_init word_init;
    fn_get_word get_word;
};

static bool resolve_symbols(struct zirmeto_cohere_context * ctx) {
    void * h = ctx->handle;
#define LOAD_SYM(field, name) do { \
    ctx->field = dlsym(h, #name); \
    if (!ctx->field) return false; \
} while (0)
    LOAD_SYM(model_load_params_init, transcribe_model_load_params_init);
    LOAD_SYM(model_load_file, transcribe_model_load_file);
    LOAD_SYM(model_free, transcribe_model_free);
    LOAD_SYM(model_backend, transcribe_model_backend);
    LOAD_SYM(session_params_init, transcribe_session_params_init);
    LOAD_SYM(session_init, transcribe_session_init);
    LOAD_SYM(session_free, transcribe_session_free);
    LOAD_SYM(run_params_init, transcribe_run_params_init);
    LOAD_SYM(run, transcribe_run);
    LOAD_SYM(full_text, transcribe_full_text);
    LOAD_SYM(n_words, transcribe_n_words);
    LOAD_SYM(word_init, transcribe_word_init);
    LOAD_SYM(get_word, transcribe_get_word);
#undef LOAD_SYM
    return true;
}

int zirmeto_cohere_open(const char * library_path,
                        const char * model_path,
                        int n_threads,
                        bool prefer_metal,
                        zirmeto_cohere_context ** out_ctx) {
    if (!library_path || !model_path || !out_ctx) {
        return TRANSCRIBE_ERR_INVALID_ARG;
    }
    *out_ctx = NULL;

    struct zirmeto_cohere_context * ctx = calloc(1, sizeof(*ctx));
    if (!ctx) {
        return TRANSCRIBE_ERR_OOM;
    }
    if (pthread_mutex_init(&ctx->lock, NULL) != 0) {
        free(ctx);
        return TRANSCRIBE_ERR_BACKEND;
    }

    ctx->handle = dlopen(library_path, RTLD_NOW | RTLD_LOCAL);
    if (!ctx->handle) {
        pthread_mutex_destroy(&ctx->lock);
        free(ctx);
        return TRANSCRIBE_ERR_BACKEND;
    }
    if (!resolve_symbols(ctx)) {
        dlclose(ctx->handle);
        pthread_mutex_destroy(&ctx->lock);
        free(ctx);
        return TRANSCRIBE_ERR_BACKEND;
    }

    struct transcribe_model_load_params lp;
    ctx->model_load_params_init(&lp);
    lp.no_mmap = false;
    lp.backend = prefer_metal ? TRANSCRIBE_BACKEND_METAL : TRANSCRIBE_BACKEND_CPU;

    transcribe_status st = ctx->model_load_file(model_path, &lp, &ctx->model);
    if (st != TRANSCRIBE_OK && prefer_metal) {
        ctx->model_load_params_init(&lp);
        lp.no_mmap = false;
        lp.backend = TRANSCRIBE_BACKEND_CPU;
        st = ctx->model_load_file(model_path, &lp, &ctx->model);
    }
    if (st != TRANSCRIBE_OK || !ctx->model) {
        dlclose(ctx->handle);
        pthread_mutex_destroy(&ctx->lock);
        free(ctx);
        return (int)(st != TRANSCRIBE_OK ? st : TRANSCRIBE_ERR_BACKEND);
    }

    struct transcribe_session_params sp;
    ctx->session_params_init(&sp);
    sp.n_threads = n_threads > 0 ? n_threads : 1;

    st = ctx->session_init(ctx->model, &sp, &ctx->session);
    if (st != TRANSCRIBE_OK || !ctx->session) {
        ctx->model_free(ctx->model);
        dlclose(ctx->handle);
        pthread_mutex_destroy(&ctx->lock);
        free(ctx);
        return (int)(st != TRANSCRIBE_OK ? st : TRANSCRIBE_ERR_BACKEND);
    }

    *out_ctx = ctx;
    return TRANSCRIBE_OK;
}

const char * zirmeto_cohere_backend(const zirmeto_cohere_context * ctx) {
    return ctx && ctx->model ? ctx->model_backend(ctx->model) : NULL;
}

int zirmeto_cohere_run(zirmeto_cohere_context * ctx,
                       const float * pcm,
                       int n_samples,
                       const char * language,
                       bool clean,
                       zirmeto_cohere_result * out_result) {
    if (!ctx || !out_result || (n_samples > 0 && !pcm)) {
        return TRANSCRIBE_ERR_INVALID_ARG;
    }
    memset(out_result, 0, sizeof(*out_result));

    pthread_mutex_lock(&ctx->lock);

    struct transcribe_run_params rp;
    ctx->run_params_init(&rp);
    rp.timestamps = TRANSCRIBE_TIMESTAMPS_WORD;
    rp.language = (language && language[0] != '\0') ? language : NULL;
    rp.transcript_style = clean ? TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN : TRANSCRIBE_TRANSCRIPT_STYLE_VERBATIM;

    transcribe_status st = ctx->run(ctx->session, pcm, n_samples, &rp);
    out_result->status = (int)st;

    bool partial = (st == TRANSCRIBE_ERR_OUTPUT_TRUNCATED || st == TRANSCRIBE_ERR_OUTPUT_REPETITION);
    out_result->partial = partial;
    if (st != TRANSCRIBE_OK && !partial) {
        pthread_mutex_unlock(&ctx->lock);
        return (int)st;
    }

    const char * text = ctx->full_text(ctx->session);
    out_result->full_text = strdup(text ? text : "");
    if (!out_result->full_text) {
        pthread_mutex_unlock(&ctx->lock);
        return TRANSCRIBE_ERR_OOM;
    }

    int count = ctx->n_words(ctx->session);
    if (count > 0) {
        out_result->words = calloc((size_t)count, sizeof(zirmeto_cohere_word));
        if (!out_result->words) {
            free(out_result->full_text);
            out_result->full_text = NULL;
            pthread_mutex_unlock(&ctx->lock);
            return TRANSCRIBE_ERR_OOM;
        }
        size_t written = 0;
        for (int i = 0; i < count; ++i) {
            struct transcribe_word w;
            ctx->word_init(&w);
            if (ctx->get_word(ctx->session, i, &w) != TRANSCRIBE_OK) {
                continue;
            }
            char * copy = strdup(w.text ? w.text : "");
            if (!copy) {
                out_result->word_count = written;
                pthread_mutex_unlock(&ctx->lock);
                zirmeto_cohere_result_free(out_result);
                return TRANSCRIBE_ERR_OOM;
            }
            out_result->words[written].t0_ms = w.t0_ms;
            out_result->words[written].t1_ms = w.t1_ms;
            out_result->words[written].text = copy;
            written++;
        }
        out_result->word_count = written;
    }

    pthread_mutex_unlock(&ctx->lock);
    return TRANSCRIBE_OK;
}

void zirmeto_cohere_result_free(zirmeto_cohere_result * result) {
    if (!result) return;
    free(result->full_text);
    if (result->words) {
        for (size_t i = 0; i < result->word_count; ++i) {
            free(result->words[i].text);
        }
        free(result->words);
    }
    memset(result, 0, sizeof(*result));
}

void zirmeto_cohere_close(zirmeto_cohere_context * ctx) {
    if (!ctx) return;
    pthread_mutex_lock(&ctx->lock);
    if (ctx->session) {
        ctx->session_free(ctx->session);
        ctx->session = NULL;
    }
    if (ctx->model) {
        ctx->model_free(ctx->model);
        ctx->model = NULL;
    }
    void * handle = ctx->handle;
    ctx->handle = NULL;
    pthread_mutex_unlock(&ctx->lock);
    pthread_mutex_destroy(&ctx->lock);
    if (handle) {
        dlclose(handle);
    }
    free(ctx);
}
