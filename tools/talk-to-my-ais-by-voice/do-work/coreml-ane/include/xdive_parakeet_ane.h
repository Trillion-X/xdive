#ifndef XDIVE_PARAKEET_ANE_H
#define XDIVE_PARAKEET_ANE_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Loads Preprocessor.mlmodelc, Encoder.mlmodelc, Decoder.mlmodelc,
 * JointDecisionv3.mlmodelc, and parakeet_v3_vocab.json (or parakeet_vocab.json)
 * from `model_dir` using MLComputeUnits.cpuAndNeuralEngine, pre-warms static
 * shapes, and returns an opaque handle.
 *
 * Returns NULL on invalid path or model load failure.
 */
void *xdive_parakeet_ane_init(const char *model_dir);

/**
 * Transcribes mono 16 kHz float32 PCM samples in [-1.0, 1.0].
 *
 * Writes a null-terminated UTF-8 transcript into `out_buf` (up to `out_cap`
 * bytes including the trailing '\0'), truncating on a UTF-8 character boundary
 * if needed.
 *
 * Returns:
 *   >= 0  number of UTF-8 bytes written (excluding the trailing '\0')
 *   <  0  error code:
 *           -1  invalid arguments (null handle, null out_buf, out_cap == 0,
 *               or null samples with len > 0)
 *           -2  CoreML inference or decoding failure
 */
int xdive_parakeet_ane_transcribe_f32(
    void *handle,
    const float *samples,
    size_t len,
    char *out_buf,
    size_t out_cap
);

/**
 * Something short was said that names nobody. Finds which of `names` (UTF-8, one in each line) is the likeliest at the same place in the sound
 * and writes it into `out_buf`, if it is at most `within` behind what was transcribed (natural logarithm of the likelihood).
 *
 * Returns the number of bytes written, 0 if none of the names is likely enough, or an error code as above.
 */
int xdive_parakeet_ane_likeliest_name(
    void *handle,
    const float *samples,
    size_t len,
    const char *names,
    float within,
    char *out_buf,
    size_t out_cap
);

/**
 * Releases resources associated with `handle`. Safe to call with NULL.
 */
void xdive_parakeet_ane_free(void *handle);

#ifdef __cplusplus
}
#endif

#endif /* XDIVE_PARAKEET_ANE_H */
