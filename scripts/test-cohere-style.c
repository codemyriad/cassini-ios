// Exercise the actual run bridge without weights. Fluent speech can produce
// the same text in either mode, so inspect the parameters at the native call.
#include "../Sources/CCohereBridge/bridge.c"
#include <assert.h>

static int calls;
static void reset_params(struct transcribe_run_params *params) {
    memset(params, 0, sizeof(*params));
}

static transcribe_status inspect_params(struct transcribe_session *session, const float *pcm, int count,
                                        const struct transcribe_run_params *params) {
    (void)session;
    assert(pcm && count == 512);
    assert(params->timestamps == TRANSCRIBE_TIMESTAMPS_WORD);
    assert(params->transcript_style == (calls == 1 ? TRANSCRIBE_TRANSCRIPT_STYLE_VERBATIM
                                                  : TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN));
    if (calls == 1) assert(params->language && strcmp(params->language, "it") == 0);
    else assert(params->language == NULL);
    ++calls;
    return TRANSCRIBE_ERR_INVALID_ARG; // End the probe before result extraction.
}

int main(void) {
    zirmeto_cohere_context context = {
        .lock = PTHREAD_MUTEX_INITIALIZER, .run_params_init = reset_params, .run = inspect_params
    };
    zirmeto_cohere_result output;
    const float pcm[512] = {0};
    for (int i = 0; i < 3; ++i) {
        int status = zirmeto_cohere_run(&context, pcm, 512, i == 1 ? "it" : NULL, i != 1, &output);
        assert(status == TRANSCRIBE_ERR_INVALID_ARG && calls == i + 1);
    }
    return pthread_mutex_destroy(&context.lock);
}
