#ifndef LLAMA_VISION_BRIDGE_H
#define LLAMA_VISION_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct lv_engine lv_engine;

/// Loads a GGUF language model + `mmproj` multimodal vision projector with Metal GPU offload.
/// Returns NULL on error and writes a null-terminated explanation into `err_buf`.
lv_engine * lv_engine_load(
    const char * model_path,
    const char * mmproj_path,
    int32_t n_ctx,
    int32_t n_gpu_layers,
    int32_t n_threads,
    char * err_buf,
    size_t err_cap
);

/// Frees all llama.cpp and mtmd resources owned by `engine`.
void lv_engine_free(lv_engine * engine);

/// Runs a single vision-language turn on `image_bytes` (JPEG/PNG) + prompts.
/// `user_prompt_with_marker` must include the `<__media__>` marker where the image goes.
/// Returns 0 on success (writing UTF-8 text into `out_buf`), non-zero on error (writing `err_buf`).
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
);

#ifdef __cplusplus
}
#endif

#endif // LLAMA_VISION_BRIDGE_H
