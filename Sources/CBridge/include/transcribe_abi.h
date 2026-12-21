// Struct layouts and signatures follow transcribe.cpp v0.6.0's public header,
// Copyright (c) 2026 The transcribe.cpp authors. MIT; see THIRD_PARTY_NOTICES.md.

#ifndef SCREAM_CHOKE_TRANSCRIBE_ABI_H
#define SCREAM_CHOKE_TRANSCRIBE_ABI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "onnxruntime_c_api.h"

#ifdef __cplusplus
extern "C" {
#endif

// === Status codes (transcribe.cpp 0.6.0, header hash bbf5386cbd965136) ===
typedef int32_t transcribe_status;
enum {
    TRANSCRIBE_OK = 0,
    TRANSCRIBE_ERR_INVALID_ARG = 1,
    TRANSCRIBE_ERR_NOT_IMPLEMENTED = 2,
    TRANSCRIBE_ERR_FILE_NOT_FOUND = 3,
    TRANSCRIBE_ERR_GGUF = 4,
    TRANSCRIBE_ERR_UNSUPPORTED_ARCH = 5,
    TRANSCRIBE_ERR_UNSUPPORTED_VARIANT = 6,
    TRANSCRIBE_ERR_OOM = 7,
    TRANSCRIBE_ERR_BACKEND = 8,
    TRANSCRIBE_ERR_SAMPLE_RATE = 9,
    TRANSCRIBE_ERR_UNSUPPORTED_LANGUAGE = 10,
    TRANSCRIBE_ERR_UNSUPPORTED_TASK = 11,
    TRANSCRIBE_ERR_UNSUPPORTED_TIMESTAMPS = 12,
    TRANSCRIBE_ERR_ABORTED = 13,
    TRANSCRIBE_ERR_BAD_STRUCT_SIZE = 14,
    TRANSCRIBE_ERR_UNSUPPORTED_PNC = 15,
    TRANSCRIBE_ERR_UNSUPPORTED_ITN = 16,
    TRANSCRIBE_ERR_INPUT_TOO_LONG = 17,
    TRANSCRIBE_ERR_OUTPUT_TRUNCATED = 18,
    TRANSCRIBE_ERR_OUTPUT_REPETITION = 19,
    TRANSCRIBE_ERR_UNSUPPORTED_ROLE = 20,
    TRANSCRIBE_ERR_INPUT_TOO_SHORT = 21
};

enum {
    TRANSCRIBE_ABI_MODEL_LOAD_PARAMS = 0,
    TRANSCRIBE_ABI_SESSION_PARAMS = 1,
    TRANSCRIBE_ABI_RUN_PARAMS = 2,
    TRANSCRIBE_ABI_STREAM_PARAMS = 3,
    TRANSCRIBE_ABI_CAPABILITIES = 4,
    TRANSCRIBE_ABI_STREAM_UPDATE = 9,
    TRANSCRIBE_ABI_STREAM_TEXT = 10,
    TRANSCRIBE_ABI_VAD_SESSION_PARAMS = 25,
    TRANSCRIBE_ABI_VAD_PARAMS = 26,
    TRANSCRIBE_ABI_VAD_RESULT = 27,
    TRANSCRIBE_ABI_VAD_SEGMENT = 28
};

enum {
    TRANSCRIBE_TASK_TRANSCRIBE = 0,
    TRANSCRIBE_TASK_TRANSLATE = 1,
    TRANSCRIBE_TASK_INSTRUCT = 2
};

enum {
    TRANSCRIBE_TIMESTAMPS_NONE = 0,
    TRANSCRIBE_TIMESTAMPS_AUTO = 1,
    TRANSCRIBE_TIMESTAMPS_SEGMENT = 2,
    TRANSCRIBE_TIMESTAMPS_WORD = 3,
    TRANSCRIBE_TIMESTAMPS_TOKEN = 4
};

enum {
    TRANSCRIBE_BACKEND_AUTO = 0,
    TRANSCRIBE_BACKEND_CPU = 1,
    TRANSCRIBE_BACKEND_METAL = 2,
    TRANSCRIBE_BACKEND_VULKAN = 3,
    TRANSCRIBE_BACKEND_CPU_ACCEL = 4,
    TRANSCRIBE_BACKEND_CUDA = 5,
    TRANSCRIBE_BACKEND_ROCM = 6
};

enum {
    TRANSCRIBE_FEATURE_LONG_FORM = 2,
    TRANSCRIBE_FEATURE_VOCABULARY = 7
};

enum {
    TRANSCRIBE_LOG_LEVEL_NONE = 0,
    TRANSCRIBE_LOG_LEVEL_INFO = 1,
    TRANSCRIBE_LOG_LEVEL_WARN = 2,
    TRANSCRIBE_LOG_LEVEL_ERROR = 3,
    TRANSCRIBE_LOG_LEVEL_DEBUG = 4
};

// === Opaque handles ===
typedef struct transcribe_model transcribe_model;
typedef struct transcribe_session transcribe_session;
typedef struct transcribe_vad_session transcribe_vad_session;

// === Exact ABI structs ===
typedef struct transcribe_model_load_params {
    uint64_t struct_size;
    int32_t backend;
    void *device;
    bool no_mmap;
    bool metadata_only;
} transcribe_model_load_params;

typedef struct transcribe_session_params {
    uint64_t struct_size;
    int32_t n_threads;
    int32_t kv_type;
    int32_t n_ctx;
} transcribe_session_params;

typedef struct transcribe_run_params {
    uint64_t struct_size;
    int32_t task;
    int32_t timestamps;
    int32_t pnc;
    int32_t itn;
    int32_t diarize;
    const char *language;
    const char *target_language;
    bool keep_special_tags;
    void *family;
    int32_t spec_k_drafts;
    const char *const *vocabulary;
    int32_t n_vocabulary;
    const char *prompt;
    const char *prefix;
    int32_t transcript_style;
} transcribe_run_params;

typedef struct transcribe_capabilities {
    uint64_t struct_size;
    int32_t native_sample_rate;
    int32_t n_languages;
    void *languages;
    int32_t max_timestamp_kind;
    bool supports_language_detect;
    bool supports_translate;
    bool supports_streaming;
    bool supports_spec_decode;
    int64_t max_audio_ms;
    int32_t n_translate_target_languages;
    void *translate_target_languages;
} transcribe_capabilities;

typedef struct transcribe_stream_params {
    uint64_t struct_size;
    void *family;
    int32_t commit_policy;
    uint32_t stable_prefix_agreement_n;
} transcribe_stream_params;

typedef struct transcribe_stream_update {
    uint64_t struct_size;
    bool result_changed;
    bool is_final;
    int32_t revision;
    int64_t input_received_ms;
    int64_t audio_committed_ms;
    int64_t buffered_ms;
    bool committed_changed;
    bool tentative_changed;
} transcribe_stream_update;

typedef struct transcribe_stream_text {
    uint64_t struct_size;
    const char *full_text;
    uint64_t full_text_bytes;
    const char *committed_text;
    uint64_t committed_text_bytes;
    const char *tentative_text;
    uint64_t tentative_text_bytes;
    uint64_t raw_tentative_start_bytes;
} transcribe_stream_text;

typedef struct transcribe_vad_session_params {
    uint64_t struct_size;
    int32_t n_threads;
} transcribe_vad_session_params;

typedef struct transcribe_vad_params {
    uint64_t struct_size;
    double threshold;
    double neg_threshold;
    int32_t min_speech_ms;
    int32_t min_silence_ms;
    int32_t speech_pad_ms;
    int32_t max_speech_ms;
} transcribe_vad_params;

typedef struct transcribe_vad_result {
    uint64_t struct_size;
    int32_t n_probs;
    int64_t first_frame;
    int32_t n_segments;
} transcribe_vad_result;

typedef struct transcribe_vad_segment {
    uint64_t struct_size;
    int64_t start_sample;
    int64_t end_sample;
} transcribe_vad_segment;

typedef void (*transcribe_log_callback)(int32_t level, const char *text, void *user_data);

// === Dynamic library handle for libtranscribe.dylib ===
typedef struct t3_transcribe_lib {
    void *dl_handle;
    const char *(*version)(void);
    transcribe_status (*init_backends_default)(void);
    void (*log_set)(transcribe_log_callback cb, void *user_data);
    size_t (*abi_struct_size)(int32_t which);
    const char *(*status_string)(int32_t status);

    void (*model_load_params_init)(transcribe_model_load_params *p);
    transcribe_status (*model_load_file)(const char *path, const transcribe_model_load_params *p, transcribe_model **out);
    void (*model_free)(transcribe_model *m);
    const char *(*model_backend)(const transcribe_model *m);
    bool (*model_supports)(const transcribe_model *m, int32_t feature);
    transcribe_status (*model_get_capabilities)(const transcribe_model *m, transcribe_capabilities *out);
    void (*capabilities_init)(transcribe_capabilities *p);

    void (*session_params_init)(transcribe_session_params *p);
    transcribe_status (*session_init)(transcribe_model *m, const transcribe_session_params *p, transcribe_session **out);
    void (*session_free)(transcribe_session *s);

    void (*run_params_init)(transcribe_run_params *p);
    transcribe_status (*run)(transcribe_session *s, const float *samples, int32_t n_samples, const transcribe_run_params *p);
    const char *(*full_text)(const transcribe_session *s);

    // Streaming
    void (*stream_params_init)(transcribe_stream_params *p);
    void (*stream_update_init)(transcribe_stream_update *p);
    void (*stream_text_init)(transcribe_stream_text *p);
    transcribe_status (*stream_begin)(transcribe_session *s, const transcribe_run_params *rp, const transcribe_stream_params *sp);
    transcribe_status (*stream_feed)(transcribe_session *s, const float *samples, int32_t n_samples, transcribe_stream_update *u);
    transcribe_status (*stream_finalize)(transcribe_session *s, transcribe_stream_update *u);
    transcribe_status (*stream_get_text)(const transcribe_session *s, transcribe_stream_text *t);
    void (*stream_reset)(transcribe_session *s);

    // VAD
    void (*vad_session_params_init)(transcribe_vad_session_params *p);
    transcribe_status (*vad_session_init)(transcribe_model *m, const transcribe_vad_session_params *p, transcribe_vad_session **out);
    void (*vad_session_free)(transcribe_vad_session *s);
    void (*vad_params_init)(transcribe_vad_params *p);
    transcribe_status (*vad_run)(transcribe_vad_session *s, const float *samples, int32_t n_samples, const transcribe_vad_params *p);
    void (*vad_result_init)(transcribe_vad_result *p);
    transcribe_status (*vad_get_result)(const transcribe_vad_session *s, transcribe_vad_result *out);
    void (*vad_segment_init)(transcribe_vad_segment *p);
    transcribe_status (*vad_get_segment)(const transcribe_vad_session *s, int32_t idx, transcribe_vad_segment *out);
} t3_transcribe_lib;

bool t3_transcribe_lib_load(const char *dylib_path, t3_transcribe_lib *out, char *err_buf, size_t err_buf_len);
void t3_transcribe_lib_unload(t3_transcribe_lib *lib);
void t3_transcribe_silence_logs(const t3_transcribe_lib *lib);

// === Dynamic library handle for libonnxruntime.1.dylib ===
typedef struct t3_ort_lib {
    void *dl_handle;
    const OrtApi *api;
    const char *version;
} t3_ort_lib;

typedef struct t3_ort_session_ctx {
    const OrtApi *api;
    OrtEnv *env;
    OrtSessionOptions *opts;
    OrtSession *session;
    OrtMemoryInfo *mem_info;
} t3_ort_session_ctx;

typedef struct t3_ort_head_output {
    float *data;
    size_t count;
    int64_t dims[4];
    size_t ndims;
} t3_ort_head_output;

bool t3_ort_lib_load(const char *dylib_path, t3_ort_lib *out, char *err_buf, size_t err_buf_len);
void t3_ort_lib_unload(t3_ort_lib *lib);

bool t3_ort_session_create(
    const t3_ort_lib *lib,
    const char *model_path,
    t3_ort_session_ctx *out,
    char *err_buf,
    size_t err_buf_len
);
void t3_ort_session_destroy(t3_ort_session_ctx *ctx);

bool t3_ort_run_cleanup_tagger(
    t3_ort_session_ctx *ctx,
    const int64_t *input_ids,
    size_t seq_len,
    t3_ort_head_output out_heads[5],
    char *err_buf,
    size_t err_buf_len
);
void t3_ort_free_heads(t3_ort_head_output heads[5]);

#ifdef __cplusplus
}
#endif

#endif // SCREAM_CHOKE_TRANSCRIBE_ABI_H
