#include "transcribe_abi.h"
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void set_err(char *buf, size_t len, const char *msg) {
    if (!buf || len == 0) return;
    snprintf(buf, len, "%s", msg ? msg : "unknown error");
}

static void noop_log_cb(int32_t level, const char *text, void *user_data) {
    (void)level;
    (void)text;
    (void)user_data;
}

#define LOAD_SYM(handle, field, sym_name)                                   \
    do {                                                                    \
        void *_p = dlsym(handle, sym_name);                                 \
        if (!_p) {                                                          \
            char _msg[256];                                                 \
            snprintf(_msg, sizeof(_msg), "missing symbol: %s", sym_name);   \
            set_err(err_buf, err_buf_len, _msg);                            \
            dlclose(handle);                                                \
            memset(out, 0, sizeof(*out));                                   \
            return false;                                                   \
        }                                                                   \
        memcpy(&out->field, &_p, sizeof(void *));                           \
    } while (0)

bool t3_transcribe_lib_load(const char *dylib_path, t3_transcribe_lib *out, char *err_buf, size_t err_buf_len) {
    if (!out) {
        set_err(err_buf, err_buf_len, "null output handle");
        return false;
    }
    memset(out, 0, sizeof(*out));
    if (!dylib_path || dylib_path[0] == '\0') {
        set_err(err_buf, err_buf_len, "empty dylib path");
        return false;
    }
    void *h = dlopen(dylib_path, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        set_err(err_buf, err_buf_len, dlerror());
        return false;
    }
    out->dl_handle = h;

    LOAD_SYM(h, version, "transcribe_version");
    LOAD_SYM(h, init_backends_default, "transcribe_init_backends_default");
    LOAD_SYM(h, log_set, "transcribe_log_set");
    LOAD_SYM(h, abi_struct_size, "transcribe_abi_struct_size");
    LOAD_SYM(h, status_string, "transcribe_status_string");

    LOAD_SYM(h, model_load_params_init, "transcribe_model_load_params_init");
    LOAD_SYM(h, model_load_file, "transcribe_model_load_file");
    LOAD_SYM(h, model_free, "transcribe_model_free");
    LOAD_SYM(h, model_backend, "transcribe_model_backend");
    LOAD_SYM(h, model_supports, "transcribe_model_supports");
    LOAD_SYM(h, model_get_capabilities, "transcribe_model_get_capabilities");
    LOAD_SYM(h, capabilities_init, "transcribe_capabilities_init");

    LOAD_SYM(h, session_params_init, "transcribe_session_params_init");
    LOAD_SYM(h, session_init, "transcribe_session_init");
    LOAD_SYM(h, session_free, "transcribe_session_free");

    LOAD_SYM(h, run_params_init, "transcribe_run_params_init");
    LOAD_SYM(h, run, "transcribe_run");
    LOAD_SYM(h, full_text, "transcribe_full_text");

    LOAD_SYM(h, stream_params_init, "transcribe_stream_params_init");
    LOAD_SYM(h, stream_update_init, "transcribe_stream_update_init");
    LOAD_SYM(h, stream_text_init, "transcribe_stream_text_init");
    LOAD_SYM(h, stream_begin, "transcribe_stream_begin");
    LOAD_SYM(h, stream_feed, "transcribe_stream_feed");
    LOAD_SYM(h, stream_finalize, "transcribe_stream_finalize");
    LOAD_SYM(h, stream_get_text, "transcribe_stream_get_text");
    LOAD_SYM(h, stream_reset, "transcribe_stream_reset");

    LOAD_SYM(h, vad_session_params_init, "transcribe_vad_session_params_init");
    LOAD_SYM(h, vad_session_init, "transcribe_vad_session_init");
    LOAD_SYM(h, vad_session_free, "transcribe_vad_session_free");
    LOAD_SYM(h, vad_params_init, "transcribe_vad_params_init");
    LOAD_SYM(h, vad_run, "transcribe_vad_run");
    LOAD_SYM(h, vad_result_init, "transcribe_vad_result_init");
    LOAD_SYM(h, vad_get_result, "transcribe_vad_get_result");
    LOAD_SYM(h, vad_segment_init, "transcribe_vad_segment_init");
    LOAD_SYM(h, vad_get_segment, "transcribe_vad_get_segment");

    // Verify ALL used ABI struct sizes match loaded dylib!
    if (out->abi_struct_size(TRANSCRIBE_ABI_MODEL_LOAD_PARAMS) != sizeof(transcribe_model_load_params) ||
        out->abi_struct_size(TRANSCRIBE_ABI_SESSION_PARAMS) != sizeof(transcribe_session_params) ||
        out->abi_struct_size(TRANSCRIBE_ABI_RUN_PARAMS) != sizeof(transcribe_run_params) ||
        out->abi_struct_size(TRANSCRIBE_ABI_STREAM_PARAMS) != sizeof(transcribe_stream_params) ||
        out->abi_struct_size(TRANSCRIBE_ABI_CAPABILITIES) != sizeof(transcribe_capabilities) ||
        out->abi_struct_size(TRANSCRIBE_ABI_STREAM_UPDATE) != sizeof(transcribe_stream_update) ||
        out->abi_struct_size(TRANSCRIBE_ABI_STREAM_TEXT) != sizeof(transcribe_stream_text) ||
        out->abi_struct_size(TRANSCRIBE_ABI_VAD_SESSION_PARAMS) != sizeof(transcribe_vad_session_params) ||
        out->abi_struct_size(TRANSCRIBE_ABI_VAD_PARAMS) != sizeof(transcribe_vad_params) ||
        out->abi_struct_size(TRANSCRIBE_ABI_VAD_RESULT) != sizeof(transcribe_vad_result) ||
        out->abi_struct_size(TRANSCRIBE_ABI_VAD_SEGMENT) != sizeof(transcribe_vad_segment)) {
        set_err(err_buf, err_buf_len, "transcribe.cpp ABI struct size mismatch (T3 Code updated transcribe.cpp?)");
        dlclose(h);
        memset(out, 0, sizeof(*out));
        return false;
    }

    return true;
}

void t3_transcribe_lib_unload(t3_transcribe_lib *lib) {
    if (lib && lib->dl_handle) {
        if (lib->log_set) {
            lib->log_set(NULL, NULL);
        }
        dlclose(lib->dl_handle);
        memset(lib, 0, sizeof(*lib));
    }
}

void t3_transcribe_silence_logs(const t3_transcribe_lib *lib) {
    if (lib && lib->log_set) {
        lib->log_set(noop_log_cb, NULL);
    }
}

// === ONNX Runtime dynamic loader & CleanupTagger runner ===

typedef const OrtApiBase *(*ort_get_api_base_fn)(void);

bool t3_ort_lib_load(const char *dylib_path, t3_ort_lib *out, char *err_buf, size_t err_buf_len) {
    if (!out) {
        set_err(err_buf, err_buf_len, "null output handle");
        return false;
    }
    memset(out, 0, sizeof(*out));
    if (!dylib_path || dylib_path[0] == '\0') {
        set_err(err_buf, err_buf_len, "empty ORT dylib path");
        return false;
    }
    void *h = dlopen(dylib_path, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        set_err(err_buf, err_buf_len, dlerror());
        return false;
    }
    void *sym = dlsym(h, "OrtGetApiBase");
    if (!sym) {
        set_err(err_buf, err_buf_len, "missing OrtGetApiBase symbol");
        dlclose(h);
        return false;
    }
    ort_get_api_base_fn get_base = NULL;
    memcpy(&get_base, &sym, sizeof(void *));
    const OrtApiBase *base = get_base();
    if (!base) {
        set_err(err_buf, err_buf_len, "OrtGetApiBase returned NULL");
        dlclose(h);
        return false;
    }
    const OrtApi *api = base->GetApi(ORT_API_VERSION);
    if (!api) {
        api = base->GetApi(17);
    }
    if (!api) {
        api = base->GetApi(1);
    }
    if (!api) {
        set_err(err_buf, err_buf_len, "OrtApiBase->GetApi returned NULL");
        dlclose(h);
        return false;
    }
    out->dl_handle = h;
    out->api = api;
    out->version = base->GetVersionString ? base->GetVersionString() : "unknown";
    return true;
}

void t3_ort_lib_unload(t3_ort_lib *lib) {
    if (lib && lib->dl_handle) {
        dlclose(lib->dl_handle);
        memset(lib, 0, sizeof(*lib));
    }
}

static bool check_ort(const OrtApi *api, OrtStatus *st, char *err_buf, size_t err_buf_len) {
    if (!st) return true;
    const char *msg = api->GetErrorMessage(st);
    set_err(err_buf, err_buf_len, msg);
    api->ReleaseStatus(st);
    return false;
}

bool t3_ort_session_create(
    const t3_ort_lib *lib,
    const char *model_path,
    t3_ort_session_ctx *out,
    char *err_buf,
    size_t err_buf_len
) {
    if (!out) {
        set_err(err_buf, err_buf_len, "null session output");
        return false;
    }
    memset(out, 0, sizeof(*out));
    if (!lib || !lib->api || !model_path || model_path[0] == '\0') {
        set_err(err_buf, err_buf_len, "ORT library not loaded or empty model path");
        return false;
    }
    const OrtApi *api = lib->api;
    out->api = api;

    if (!check_ort(api, api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "ScreamChokeCleanup", &out->env), err_buf, err_buf_len)) {
        t3_ort_session_destroy(out);
        return false;
    }
    if (!check_ort(api, api->CreateSessionOptions(&out->opts), err_buf, err_buf_len)) {
        t3_ort_session_destroy(out);
        return false;
    }
    if (!check_ort(api, api->SetIntraOpNumThreads(out->opts, 1), err_buf, err_buf_len) ||
        !check_ort(api, api->SetInterOpNumThreads(out->opts, 1), err_buf, err_buf_len) ||
        !check_ort(api, api->SetSessionGraphOptimizationLevel(out->opts, ORT_ENABLE_ALL), err_buf, err_buf_len)) {
        t3_ort_session_destroy(out);
        return false;
    }
    if (!check_ort(api, api->CreateSession(out->env, model_path, out->opts, &out->session), err_buf, err_buf_len)) {
        t3_ort_session_destroy(out);
        return false;
    }
    if (!check_ort(api, api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &out->mem_info), err_buf, err_buf_len)) {
        t3_ort_session_destroy(out);
        return false;
    }
    return true;
}

void t3_ort_session_destroy(t3_ort_session_ctx *ctx) {
    if (!ctx || !ctx->api) return;
    const OrtApi *api = ctx->api;
    if (ctx->mem_info) api->ReleaseMemoryInfo(ctx->mem_info);
    if (ctx->session) api->ReleaseSession(ctx->session);
    if (ctx->opts) api->ReleaseSessionOptions(ctx->opts);
    if (ctx->env) api->ReleaseEnv(ctx->env);
    memset(ctx, 0, sizeof(*ctx));
}

bool t3_ort_run_cleanup_tagger(
    t3_ort_session_ctx *ctx,
    const int64_t *input_ids,
    size_t seq_len,
    t3_ort_head_output out_heads[5],
    char *err_buf,
    size_t err_buf_len
) {
    if (!out_heads) {
        set_err(err_buf, err_buf_len, "null output heads array");
        return false;
    }
    memset(out_heads, 0, sizeof(t3_ort_head_output) * 5);
    if (!ctx || !ctx->api || !ctx->session || !ctx->mem_info || !input_ids || seq_len == 0) {
        set_err(err_buf, err_buf_len, "invalid cleanup tagger arguments");
        return false;
    }
    const OrtApi *api = ctx->api;
    int64_t *mask = (int64_t *)malloc(seq_len * sizeof(int64_t));
    if (!mask) {
        set_err(err_buf, err_buf_len, "out of memory");
        return false;
    }
    for (size_t i = 0; i < seq_len; i++) mask[i] = 1;

    int64_t shape[2] = { 1, (int64_t)seq_len };
    OrtValue *in_ids_val = NULL;
    OrtValue *in_mask_val = NULL;

    bool ok = check_ort(
        api,
        api->CreateTensorWithDataAsOrtValue(
            ctx->mem_info, (void *)input_ids, seq_len * sizeof(int64_t),
            shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &in_ids_val
        ),
        err_buf, err_buf_len
    );
    if (ok) {
        ok = check_ort(
            api,
            api->CreateTensorWithDataAsOrtValue(
                ctx->mem_info, (void *)mask, seq_len * sizeof(int64_t),
                shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &in_mask_val
            ),
            err_buf, err_buf_len
        );
    }

    const char *input_names[2] = { "input_ids", "attention_mask" };
    const OrtValue *inputs[2] = { in_ids_val, in_mask_val };
    const char *output_names[5] = {
        "action_logits",
        "left_punct_proj",
        "right_punct_proj",
        "case_logits",
        "span_logits"
    };
    OrtValue *outputs[5] = { NULL, NULL, NULL, NULL, NULL };

    if (ok) {
        ok = check_ort(
            api,
            api->Run(ctx->session, NULL, input_names, inputs, 2, output_names, 5, outputs),
            err_buf, err_buf_len
        );
    }

    if (ok) {
        for (int i = 0; i < 5; i++) {
            if (!outputs[i]) {
                set_err(err_buf, err_buf_len, "null ORT output tensor");
                ok = false;
                break;
            }
            OrtTensorTypeAndShapeInfo *info = NULL;
            if (!check_ort(api, api->GetTensorTypeAndShape(outputs[i], &info), err_buf, err_buf_len)) {
                ok = false;
                break;
            }
            size_t ndims = 0;
            size_t count = 0;
            ONNXTensorElementDataType elem_type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
            ok = check_ort(api, api->GetTensorElementType(info, &elem_type), err_buf, err_buf_len) &&
                 check_ort(api, api->GetDimensionsCount(info, &ndims), err_buf, err_buf_len) &&
                 check_ort(api, api->GetTensorShapeElementCount(info, &count), err_buf, err_buf_len);
            if (ok && elem_type != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) {
                set_err(err_buf, err_buf_len, "unexpected ORT output tensor element type (expected float32)");
                ok = false;
            }
            if (ok && (ndims == 0 || ndims > 4 || count == 0)) {
                set_err(err_buf, err_buf_len, "unexpected ORT output tensor shape");
                ok = false;
            }
            if (ok) {
                ok = check_ort(api, api->GetDimensions(info, out_heads[i].dims, ndims), err_buf, err_buf_len);
            }
            api->ReleaseTensorTypeAndShapeInfo(info);
            if (!ok) break;

            float *raw = NULL;
            if (!check_ort(api, api->GetTensorMutableData(outputs[i], (void **)&raw), err_buf, err_buf_len)) {
                ok = false;
                break;
            }
            if (!raw) {
                set_err(err_buf, err_buf_len, "null ORT tensor data");
                ok = false;
                break;
            }
            float *copy = (float *)malloc(count * sizeof(float));
            if (!copy) {
                set_err(err_buf, err_buf_len, "out of memory copying tensor");
                ok = false;
                break;
            }
            memcpy(copy, raw, count * sizeof(float));
            out_heads[i].data = copy;
            out_heads[i].count = count;
            out_heads[i].ndims = ndims;
        }
    }

    for (int i = 0; i < 5; i++) {
        if (outputs[i]) api->ReleaseValue(outputs[i]);
    }
    if (in_ids_val) api->ReleaseValue(in_ids_val);
    if (in_mask_val) api->ReleaseValue(in_mask_val);
    free(mask);

    if (!ok) {
        t3_ort_free_heads(out_heads);
    }
    return ok;
}

void t3_ort_free_heads(t3_ort_head_output heads[5]) {
    if (!heads) return;
    for (int i = 0; i < 5; i++) {
        free(heads[i].data);
        heads[i].data = NULL;
        heads[i].count = 0;
        heads[i].ndims = 0;
        memset(heads[i].dims, 0, sizeof(heads[i].dims));
    }
}
