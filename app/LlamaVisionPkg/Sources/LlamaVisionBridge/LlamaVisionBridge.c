#include "LlamaVisionBridge.h"

#include <llama/llama.h>
#include <llama/mtmd.h>
#include <llama/mtmd-helper.h>

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct lv_engine {
    struct llama_model * model;
    struct llama_context * ctx;
    const struct llama_vocab * vocab;
    mtmd_context * mtmd;
    int32_t n_batch;
};

static bool g_backend_initialized = false;

static void write_err(char * buf, size_t cap, const char * msg) {
    if (!buf || cap == 0) return;
    snprintf(buf, cap, "%s", msg ? msg : "unknown error");
}

static bool has_completed_json_after_think(const char * text, size_t len) {
    if (!text || len < 8) return false;
    const char * scan = text;
    const char * think_open = strstr(text, "<think>");
    if (think_open) {
        const char * think_close = strstr(think_open, "</think>");
        if (!think_close) return false;
        scan = think_close + 8;
    }
    const char * brace = strchr(scan, '{');
    if (!brace) return false;

    int depth = 0;
    bool in_str = false;
    bool escaped = false;
    for (const char * p = brace; *p != '\0'; ++p) {
        char c = *p;
        if (in_str) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_str = false;
            }
        } else {
            if (c == '"') {
                in_str = true;
            } else if (c == '{') {
                depth++;
            } else if (c == '}') {
                depth--;
                if (depth == 0) {
                    return true;
                }
            }
        }
    }
    return false;
}

static char * format_prompt(
    const struct llama_model * model,
    const char * system_prompt,
    const char * user_prompt
) {
    const char * tmpl = llama_model_chat_template(model, NULL);
    struct llama_chat_message msgs[2];
    msgs[0].role = "system";
    msgs[0].content = system_prompt ? system_prompt : "";
    msgs[1].role = "user";
    msgs[1].content = user_prompt ? user_prompt : "";

    if (tmpl && tmpl[0] != '\0') {
        int32_t needed = llama_chat_apply_template(tmpl, msgs, 2, true, NULL, 0);
        if (needed > 0) {
            char * buf = (char *) malloc((size_t) needed + 1);
            if (buf) {
                int32_t written = llama_chat_apply_template(tmpl, msgs, 2, true, buf, needed + 1);
                if (written > 0) {
                    buf[written] = '\0';
                    return buf;
                }
                free(buf);
            }
        }
    }

    // Fallback ChatML template (compatible with LFM3-VL, LFM2.5-VL, Qwen-VL, MAI-UI).
    const char * sys = system_prompt ? system_prompt : "";
    const char * usr = user_prompt ? user_prompt : "";
    size_t cap = strlen(sys) + strlen(usr) + 128;
    char * fallback = (char *) malloc(cap);
    if (!fallback) return NULL;
    snprintf(
        fallback,
        cap,
        "<|im_start|>system\n%s<|im_end|>\n<|im_start|>user\n%s<|im_end|>\n<|im_start|>assistant\n",
        sys,
        usr
    );
    return fallback;
}

lv_engine * lv_engine_load(
    const char * model_path,
    const char * mmproj_path,
    int32_t n_ctx,
    int32_t n_gpu_layers,
    int32_t n_threads,
    char * err_buf,
    size_t err_cap
) {
    if (!model_path || !mmproj_path) {
        write_err(err_buf, err_cap, "Model path or vision projector path is missing.");
        return NULL;
    }

    if (!g_backend_initialized) {
        llama_backend_init();
        g_backend_initialized = true;
    }

    struct llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = n_gpu_layers;

    struct llama_model * model = llama_model_load_from_file(model_path, mparams);
    if (!model) {
        write_err(err_buf, err_cap, "Could not load local GGUF model file.");
        return NULL;
    }

    struct llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = (uint32_t) (n_ctx > 512 ? n_ctx : 2048);
    cparams.n_batch = 512;
    cparams.n_ubatch = 512;
    cparams.n_threads = n_threads > 0 ? n_threads : 4;
    cparams.n_threads_batch = n_threads > 0 ? n_threads : 4;
    cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO;

    struct llama_context * ctx = llama_init_from_model(model, cparams);
    if (!ctx) {
        llama_model_free(model);
        write_err(err_buf, err_cap, "Could not initialize local inference context.");
        return NULL;
    }

    struct mtmd_context_params vparams = mtmd_context_params_default();
    vparams.use_gpu = (n_gpu_layers != 0);
    vparams.print_timings = false;
    vparams.n_threads = n_threads > 0 ? n_threads : 4;
    vparams.warmup = false;
    vparams.media_marker = mtmd_default_marker();

    mtmd_context * mtmd = mtmd_init_from_file(mmproj_path, model, vparams);
    if (!mtmd) {
        llama_free(ctx);
        llama_model_free(model);
        write_err(err_buf, err_cap, "Could not load local vision projector (mmproj) file.");
        return NULL;
    }

    lv_engine * engine = (lv_engine *) calloc(1, sizeof(lv_engine));
    if (!engine) {
        mtmd_free(mtmd);
        llama_free(ctx);
        llama_model_free(model);
        write_err(err_buf, err_cap, "Out of memory allocating vision engine.");
        return NULL;
    }

    engine->model = model;
    engine->ctx = ctx;
    engine->vocab = llama_model_get_vocab(model);
    engine->mtmd = mtmd;
    engine->n_batch = (int32_t) cparams.n_batch;
    return engine;
}

void lv_engine_free(lv_engine * engine) {
    if (!engine) return;
    if (engine->mtmd) mtmd_free(engine->mtmd);
    if (engine->ctx) llama_free(engine->ctx);
    if (engine->model) llama_model_free(engine->model);
    free(engine);
}

int32_t lv_engine_infer_vision(
    lv_engine * engine,
    const char * system_prompt,
    const char * user_prompt_with_marker,
    const uint8_t * image_bytes,
    size_t image_len,
    int32_t max_tokens,
    char * out_buf,
    size_t out_cap,
    char * err_buf,
    size_t err_cap
) {
    if (!engine || !out_buf || out_cap == 0) {
        write_err(err_buf, err_cap, "Invalid vision inference arguments.");
        return -1;
    }
    out_buf[0] = '\0';

    if (!image_bytes || image_len == 0) {
        write_err(err_buf, err_cap, "Screenshot buffer is empty.");
        return -2;
    }

    // Clear KV cache so every screenshot turn runs in bounded memory.
    llama_memory_clear(llama_get_memory(engine->ctx), true);

    struct mtmd_helper_init_opt opt = mtmd_helper_init_opt_default();
    struct mtmd_helper_bitmap_wrapper bmp_wrap = mtmd_helper_bitmap_init_from_buf(
        engine->mtmd,
        image_bytes,
        image_len,
        false,
        opt
    );
    if (!bmp_wrap.bitmap) {
        write_err(err_buf, err_cap, "Could not decode screenshot for vision model.");
        return -3;
    }

    char * formatted = format_prompt(engine->model, system_prompt, user_prompt_with_marker);
    if (!formatted) {
        mtmd_bitmap_free(bmp_wrap.bitmap);
        write_err(err_buf, err_cap, "Could not format chat prompt.");
        return -4;
    }

    mtmd_input_chunks * chunks = mtmd_input_chunks_init();
    struct mtmd_input_text input_text;
    input_text.text = formatted;
    input_text.text_len = strlen(formatted);
    input_text.add_special = true;
    input_text.parse_special = true;

    const mtmd_bitmap * bitmaps[1] = { bmp_wrap.bitmap };
    int32_t tok_rc = mtmd_tokenize(engine->mtmd, chunks, &input_text, bitmaps, 1);
    free(formatted);
    if (tok_rc != 0) {
        mtmd_input_chunks_free(chunks);
        mtmd_bitmap_free(bmp_wrap.bitmap);
        write_err(err_buf, err_cap, "Failed to tokenize multimodal prompt and screenshot.");
        return -5;
    }

    llama_pos n_past = 0;
    int32_t eval_rc = mtmd_helper_eval_chunks(
        engine->mtmd,
        engine->ctx,
        chunks,
        0,
        0,
        engine->n_batch,
        true,
        &n_past
    );
    mtmd_input_chunks_free(chunks);
    mtmd_bitmap_free(bmp_wrap.bitmap);
    if (eval_rc != 0) {
        write_err(err_buf, err_cap, "Failed to evaluate vision embeddings on device.");
        return -6;
    }

    struct llama_sampler_chain_params sparams = llama_sampler_chain_default_params();
    struct llama_sampler * sampler = llama_sampler_chain_init(sparams);
    llama_sampler_chain_add(sampler, llama_sampler_init_greedy());

    struct llama_batch_ext * batch = llama_batch_ext_init(engine->ctx);
    if (!batch) {
        llama_sampler_free(sampler);
        write_err(err_buf, err_cap, "Could not allocate decode batch.");
        return -7;
    }

    int32_t limit = max_tokens > 0 ? max_tokens : 256;
    size_t out_len = 0;
    char piece_buf[256];

    for (int32_t step = 0; step < limit; ++step) {
        llama_token tok = llama_sampler_sample(sampler, engine->ctx, -1);
        if (llama_vocab_is_eog(engine->vocab, tok)) {
            break;
        }

        int32_t n_piece = llama_token_to_piece(engine->vocab, tok, piece_buf, (int32_t) sizeof(piece_buf), 0, false);
        if (n_piece > 0) {
            size_t to_copy = (size_t) n_piece;
            if (out_len + to_copy >= out_cap - 1) {
                to_copy = (out_cap - 1) - out_len;
            }
            if (to_copy > 0) {
                memcpy(out_buf + out_len, piece_buf, to_copy);
                out_len += to_copy;
                out_buf[out_len] = '\0';
            }
        }

        // Stop immediately once a complete JSON action object is emitted after </think>.
        if (has_completed_json_after_think(out_buf, out_len)) {
            break;
        }

        llama_batch_ext_clear(batch);
        int32_t idx = llama_batch_ext_add_token(batch, 0, tok);
        if (idx < 0) {
            break;
        }
        llama_pos pos = n_past++;
        llama_batch_ext_set_pos(batch, idx, &pos);
        llama_batch_ext_set_output_logits(batch, idx, true);

        if (llama_process(engine->ctx, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) {
            break;
        }
    }

    llama_batch_ext_free(batch);
    llama_sampler_free(sampler);
    return 0;
}
