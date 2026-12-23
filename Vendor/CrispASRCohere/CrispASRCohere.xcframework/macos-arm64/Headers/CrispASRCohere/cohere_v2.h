// cohere_v2.h — Cohere Transcribe 2 / Transcribe 2 Nano (HF `cohere_asr_v2`).
//
// FastConformer encoder (RMSNorm, RoPE + QK-norm attention, SwiGLU macaron
// feed-forwards, conv module with BatchNorm) and a GQA transformer decoder with
// RoPE, QK-norm and cross-attention. GGUF arch `cohere-transcribe-v2`, written
// by models/convert-cohere-asr-v2-to-gguf.py. Separate from cohere.h so the
// 03-2026 runtime and its GGUFs are untouched.
//
// Stage entry points (mel / encoder / bridge / CTC / greedy decode) exist for
// crispasr-diff against tools/reference_backends/cohere_v2.py. All returned
// buffers are malloc'd; release them with free().
#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

struct cohere_v2_context;

enum cohere_v2_timestamp_mode {
    COHERE_V2_TIMESTAMPS_BOUNDARY = 0, // CTC anchors refined by the word boundary head, 10 ms
    COHERE_V2_TIMESTAMPS_CTC = 1,      // the word timestamp (CTC) head alone, 80 ms frames
};

struct cohere_v2_context_params {
    int n_threads;
    int verbosity; // 0 silent, 1 load info, 2 per-chunk debug
    bool use_gpu;
    int max_new_tokens; // per chunk; 0 = the model's generation max_length
    bool word_timestamps;
    int timestamp_mode; // enum cohere_v2_timestamp_mode
    int beam_size;      // 1 = greedy (default, the reference's default); > 1 = beam search
};

struct cohere_v2_word {
    char* text; // as written in the transcript, punctuation included
    float t0;   // seconds from the start of the audio
    float t1;
};

struct cohere_v2_result {
    char* text;
    char language[16]; // the language requested ("auto" when detected; the model doesn't report it)
    int n_tokens;      // generated tokens across all chunks (no prompt, no EOS)
    int32_t* tokens;
    float* token_logprobs; // log-softmax of each generated token
    // word timestamps (params.word_timestamps); words without a CTC label (punctuation only) are left out
    int n_words;
    struct cohere_v2_word* words;
    char* align_error; // NULL, or why words are missing / timestamps failed
};

struct cohere_v2_context_params cohere_v2_context_default_params(void);
struct cohere_v2_context* cohere_v2_init_from_file(const char* path, struct cohere_v2_context_params params);
void cohere_v2_free(struct cohere_v2_context* ctx);

// language: one of the supported codes, "auto" or NULL (= auto).
// mode: "verbatim" (default when NULL) or "clean".
struct cohere_v2_result* cohere_v2_transcribe_ex(struct cohere_v2_context* ctx, const float* samples, int n_samples,
                                                 const char* language, const char* mode);
// Run with the context's timestamp setting, or suppress word timestamps for this call.
struct cohere_v2_result* cohere_v2_transcribe_with_timestamps(struct cohere_v2_context* ctx, const float* samples,
                                                              int n_samples, const char* language, const char* mode,
                                                              bool word_timestamps);
void cohere_v2_result_free(struct cohere_v2_result* r);
char* cohere_v2_transcribe(struct cohere_v2_context* ctx, const float* samples, int n_samples, const char* language);

void cohere_v2_set_beam_size(struct cohere_v2_context* ctx, int beam_size); // <= 1: greedy
bool cohere_v2_is_supported_language(struct cohere_v2_context* ctx, const char* language);
int cohere_v2_n_enc_layers(struct cohere_v2_context* ctx);
int cohere_v2_n_mels(struct cohere_v2_context* ctx);
int cohere_v2_d_enc(struct cohere_v2_context* ctx);
int cohere_v2_d_dec(struct cohere_v2_context* ctx);
int cohere_v2_vocab_size(struct cohere_v2_context* ctx);
const char* cohere_v2_token_text(struct cohere_v2_context* ctx, int id);

// ---- stages (crispasr-diff) ----
// Log-mel features, time-major (T, n_mels).
float* cohere_v2_compute_mel(struct cohere_v2_context* ctx, const float* samples, int n_samples, int* out_T);
// Encoder on mel (T_mel, n_mels). Returns encoder_output (T_enc, d_enc), after the final RMSNorm.
// dumps (optional, each T_enc*d_enc floats): [0] pre-encode output, [1..4] layer-0 after ff1/attn/conv/ff2,
// [5 + i] after encoder layer i. Pass NULL entries to skip.
float* cohere_v2_run_encoder(struct cohere_v2_context* ctx, const float* mel, int T_mel, int* out_T_enc, int* out_d,
                             float** dumps, int n_dumps);
// Encoder -> decoder bridge, (T_enc, d_dec).
float* cohere_v2_bridge(struct cohere_v2_context* ctx, const float* enc, int T_enc);
// Raw auxiliary CTC head logits, (T_enc, V_ctc).
float* cohere_v2_ctc_logits(struct cohere_v2_context* ctx, const float* enc, int T_enc, int* out_V);
// Decoder prompt for language/mode (see transcribe_ex). Returns the count, or -1 on an unknown language/mode.
int cohere_v2_build_prompt(struct cohere_v2_context* ctx, const char* language, const char* mode, int32_t* out,
                           int cap);
// Greedy decode over an encoder output. Returns the generated ids (no prompt, no EOS);
// out_logits (optional) receives n_steps * vocab raw logits, one row per step (row 0 = after the prompt).
int32_t* cohere_v2_decode_greedy(struct cohere_v2_context* ctx, const float* enc, int T_enc, const int32_t* prompt,
                                 int n_prompt, int max_new_tokens, int* out_n, float** out_logits, int* out_n_steps);

#ifdef __cplusplus
}
#endif
