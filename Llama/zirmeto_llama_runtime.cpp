#include "llama.h"
#include "ggml.h"

#include <atomic>
#include <chrono>
#include <cstring>
#include <cstdlib>
#include <string>
#include <vector>

namespace {

struct zirmeto_llama_message_c {
    const char * role;
    const char * content;
};

struct zirmeto_llama_result_c {
    int status;
    bool cancelled;
    char * content;
    char * finish_reason;
    int prompt_tokens;
    int completion_tokens;
    int elapsed_ms;
};

struct zirmeto_llama_impl {
    llama_model * model = nullptr;
    llama_context * ctx = nullptr;
    const llama_vocab * vocab = nullptr;
    int n_ctx = 4096;
    std::atomic<bool> cancelled{false};
};

bool abort_trampoline(void * user_data) {
    auto * impl = static_cast<zirmeto_llama_impl *>(user_data);
    return impl && impl->cancelled.load(std::memory_order_acquire);
}

ggml_type map_kv_type(int kv_type) {
    switch (kv_type) {
        case 0: return GGML_TYPE_F16;
        case 2: return GGML_TYPE_Q4_0;
        case 1:
        default: return GGML_TYPE_Q8_0;
    }
}

std::string format_chat_prompt(const llama_model * model,
                               const zirmeto_llama_message_c * messages,
                               size_t message_count,
                               bool enable_thinking) {
    const char * tmpl = llama_model_chat_template(model, nullptr);
    std::vector<llama_chat_message> chat;
    chat.reserve(message_count);
    for (size_t i = 0; i < message_count; ++i) {
        chat.push_back(llama_chat_message{
            messages[i].role ? messages[i].role : "user",
            messages[i].content ? messages[i].content : ""
        });
    }

    std::string formatted;
    if (tmpl && tmpl[0] != '\0') {
        int32_t needed = llama_chat_apply_template(tmpl, chat.data(), chat.size(), true, nullptr, 0);
        if (needed > 0) {
            formatted.resize(static_cast<size_t>(needed) + 1);
            int32_t written = llama_chat_apply_template(
                tmpl, chat.data(), chat.size(), true, formatted.data(), static_cast<int32_t>(formatted.size()));
            if (written > 0) {
                formatted.resize(static_cast<size_t>(written));
            } else {
                formatted.clear();
            }
        }
    }

    if (formatted.empty()) {
        for (size_t i = 0; i < message_count; ++i) {
            const char * role = messages[i].role ? messages[i].role : "user";
            const char * content = messages[i].content ? messages[i].content : "";
            formatted += "<|im_start|>";
            formatted += role;
            formatted += "\n";
            formatted += content;
            formatted += "<|im_end|>\n";
        }
        formatted += "<|im_start|>assistant\n";
    }

    // For models whose template opens an implicit thinking block (Qwen 3.5 / Gemma 4),
    // closing an empty think tag when thinking is disabled prevents leaked reasoning preambles.
    if (!enable_thinking && formatted.find("<think>") == std::string::npos) {
        if (formatted.find("<|im_start|>assistant") != std::string::npos) {
            formatted += "<think>\n\n</think>\n";
        }
    }
    return formatted;
}

} // namespace

extern "C" {

int zirmeto_llama_rt_open(const char * model_path,
                          int ctx_size,
                          int kv_type,
                          bool flash_attn,
                          int n_threads,
                          bool prefer_metal,
                          void ** out_impl) {
    if (!model_path || !out_impl) {
        return -1;
    }
    *out_impl = nullptr;

    llama_backend_init();

    auto * impl = new zirmeto_llama_impl();
    impl->n_ctx = ctx_size > 512 ? ctx_size : 512;

    llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = prefer_metal ? -1 : 0;

    impl->model = llama_model_load_from_file(model_path, mparams);
    if (!impl->model && prefer_metal) {
        mparams.n_gpu_layers = 0;
        impl->model = llama_model_load_from_file(model_path, mparams);
    }
    if (!impl->model) {
        delete impl;
        return -10;
    }

    impl->vocab = llama_model_get_vocab(impl->model);
    if (!impl->vocab) {
        llama_model_free(impl->model);
        delete impl;
        return -11;
    }

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = static_cast<uint32_t>(impl->n_ctx);
    cparams.n_batch = 512;
    cparams.n_ubatch = 256;
    cparams.n_threads = n_threads > 0 ? n_threads : 1;
    cparams.n_threads_batch = cparams.n_threads;
    cparams.type_k = map_kv_type(kv_type);
    cparams.type_v = map_kv_type(kv_type);
    cparams.flash_attn_type = flash_attn ? LLAMA_FLASH_ATTN_TYPE_ENABLED : LLAMA_FLASH_ATTN_TYPE_DISABLED;

    impl->ctx = llama_init_from_model(impl->model, cparams);
    if (!impl->ctx && flash_attn) {
        cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED;
        impl->ctx = llama_init_from_model(impl->model, cparams);
    }
    if (!impl->ctx) {
        llama_model_free(impl->model);
        delete impl;
        return -12;
    }

    llama_set_abort_callback(impl->ctx, abort_trampoline, impl);
    *out_impl = impl;
    return 0;
}

int zirmeto_llama_rt_count_tokens(void * opaque, const char * text) {
    auto * impl = static_cast<zirmeto_llama_impl *>(opaque);
    if (!impl || !impl->vocab || !text) {
        return -1;
    }
    const int32_t len = static_cast<int32_t>(std::strlen(text));
    int32_t n = llama_tokenize(impl->vocab, text, len, nullptr, 0, false, true);
    if (n < 0) {
        return -n;
    }
    return n;
}

int zirmeto_llama_rt_complete(void * opaque,
                              const zirmeto_llama_message_c * messages,
                              size_t message_count,
                              int max_tokens,
                              double temperature,
                              double repeat_penalty,
                              bool enable_thinking,
                              zirmeto_llama_result_c * out_result) {
    auto * impl = static_cast<zirmeto_llama_impl *>(opaque);
    if (!impl || !impl->ctx || !impl->vocab || !out_result) {
        return -1;
    }
    std::memset(out_result, 0, sizeof(*out_result));
    // Cancellation is sticky for the lifetime of the backend so a cancel arriving
    // between the bridge check and runtime entry can never be erased.
    if (impl->cancelled.load(std::memory_order_acquire)) {
        out_result->cancelled = true;
        out_result->finish_reason = strdup("cancelled");
        return 0;
    }

    const auto start = std::chrono::steady_clock::now();
    llama_memory_clear(llama_get_memory(impl->ctx), true);

    std::string prompt = format_chat_prompt(impl->model, messages, message_count, enable_thinking);
    int32_t n_prompt = -llama_tokenize(
        impl->vocab, prompt.c_str(), static_cast<int32_t>(prompt.size()), nullptr, 0, true, true);
    if (n_prompt <= 0) {
        return -20;
    }
    std::vector<llama_token> tokens(static_cast<size_t>(n_prompt));
    int32_t actual = llama_tokenize(
        impl->vocab, prompt.c_str(), static_cast<int32_t>(prompt.size()),
        tokens.data(), n_prompt, true, true);
    if (actual < 0) {
        return -21;
    }
    tokens.resize(static_cast<size_t>(actual));
    if (static_cast<int>(tokens.size()) >= impl->n_ctx) {
        return -22;
    }
    out_result->prompt_tokens = static_cast<int>(tokens.size());

    // Prefill in bounded chunks so cancellation is honored promptly.
    const int chunk_size = 256;
    for (size_t offset = 0; offset < tokens.size(); offset += static_cast<size_t>(chunk_size)) {
        if (impl->cancelled.load(std::memory_order_acquire)) {
            out_result->cancelled = true;
            out_result->finish_reason = strdup("cancelled");
            return 0;
        }
        int32_t count = static_cast<int32_t>(
            std::min(static_cast<size_t>(chunk_size), tokens.size() - offset));
        llama_batch batch = llama_batch_get_one(tokens.data() + offset, count);
        int rc = llama_decode(impl->ctx, batch);
        if (impl->cancelled.load(std::memory_order_acquire)) {
            out_result->cancelled = true;
            out_result->finish_reason = strdup("cancelled");
            return 0;
        }
        if (rc != 0) {
            return -23;
        }
    }

    auto sparams = llama_sampler_chain_default_params();
    llama_sampler * sampler = llama_sampler_chain_init(sparams);
    if (repeat_penalty > 1.001) {
        llama_sampler_chain_add(
            sampler,
            llama_sampler_init_penalties(
                llama_vocab_n_tokens(impl->vocab),
                64,
                static_cast<float>(repeat_penalty),
                0.0f,
                0.0f));
    }
    if (temperature > 0.001) {
        llama_sampler_chain_add(sampler, llama_sampler_init_temp(static_cast<float>(temperature)));
        llama_sampler_chain_add(sampler, llama_sampler_init_dist(LLAMA_DEFAULT_SEED));
    } else {
        llama_sampler_chain_add(sampler, llama_sampler_init_greedy());
    }

    std::string output;
    int generated = 0;
    bool hit_length = false;
    const int limit = max_tokens > 0 ? max_tokens : 256;
    const int remaining_ctx = impl->n_ctx - static_cast<int>(tokens.size()) - 1;
    const int step_limit = std::max(0, std::min(limit, remaining_ctx));

    while (generated < step_limit) {
        if (impl->cancelled.load(std::memory_order_acquire)) {
            llama_sampler_free(sampler);
            out_result->cancelled = true;
            out_result->finish_reason = strdup("cancelled");
            return 0;
        }
        llama_token tok = llama_sampler_sample(sampler, impl->ctx, -1);
        if (llama_vocab_is_eog(impl->vocab, tok)) {
            break;
        }
        char piece[256];
        int32_t n = llama_token_to_piece(impl->vocab, tok, piece, sizeof(piece), 0, true);
        if (n > 0) {
            output.append(piece, static_cast<size_t>(n));
        } else if (n < 0) {
            std::vector<char> large(static_cast<size_t>(-n) + 1);
            int32_t n2 = llama_token_to_piece(
                impl->vocab, tok, large.data(), static_cast<int32_t>(large.size()), 0, true);
            if (n2 > 0) {
                output.append(large.data(), static_cast<size_t>(n2));
            }
        }
        ++generated;
        if (generated >= step_limit) {
            hit_length = true;
            break;
        }
        llama_batch next = llama_batch_get_one(&tok, 1);
        int rc = llama_decode(impl->ctx, next);
        if (impl->cancelled.load(std::memory_order_acquire)) {
            llama_sampler_free(sampler);
            out_result->cancelled = true;
            out_result->finish_reason = strdup("cancelled");
            return 0;
        }
        if (rc != 0) {
            llama_sampler_free(sampler);
            return -24;
        }
    }

    llama_sampler_free(sampler);
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - start).count();
    out_result->content = strdup(output.c_str());
    out_result->finish_reason = strdup(hit_length ? "length" : "stop");
    out_result->completion_tokens = generated;
    out_result->elapsed_ms = static_cast<int>(elapsed);
    out_result->status = 0;
    return 0;
}

void zirmeto_llama_rt_cancel(void * opaque) {
    auto * impl = static_cast<zirmeto_llama_impl *>(opaque);
    if (impl) {
        impl->cancelled.store(true, std::memory_order_release);
    }
}

void zirmeto_llama_rt_result_free(zirmeto_llama_result_c * result) {
    if (!result) {
        return;
    }
    free(result->content);
    free(result->finish_reason);
    result->content = nullptr;
    result->finish_reason = nullptr;
}

void zirmeto_llama_rt_close(void * opaque) {
    auto * impl = static_cast<zirmeto_llama_impl *>(opaque);
    if (!impl) {
        return;
    }
    impl->cancelled.store(true, std::memory_order_release);
    if (impl->ctx) {
        llama_free(impl->ctx);
        impl->ctx = nullptr;
    }
    if (impl->model) {
        llama_model_free(impl->model);
        impl->model = nullptr;
    }
    delete impl;
}

} // extern "C"
