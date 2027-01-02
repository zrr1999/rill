#include "RillRime.h"
#include "rime_api.h"
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// One library instance, serialized by the input method's main thread.
static RimeApi *api;
static int initialized;
static void *library_handle;
static void *plugins[3];
static RimeConfig wanxiang;

static int prepare_workspace(void) {
    RimeConfig installation = {0};
    int current = 0;
    if (api->user_config_open("installation", &installation)) {
        const char *version = api->config_get_cstring(&installation, "rime_version");
        current = version && strcmp(version, api->get_version()) == 0;
        api->config_close(&installation);
    }
    // Record the new engine version only after its compiled dictionaries are usable.
    return current || (api->run_task("workspace_update") && api->run_task("installation_update"));
}

// Wanxiang's typo processor replaces context.input before Return, editing and the
// English translator can see it. Keep this schema handle alive across sessions:
// librime shares the in-memory config while referenced. Never patch profile files.
static void configure_wanxiang_correction(void) {
    if (!api->schema_open("wanxiang", &wanxiang)) return;
    RimeConfig processors = {0};
    RimeConfigIterator it = {0};
    int found = 0;
    if (api->config_init(&processors) && api->config_create_list(&processors, "") &&
        api->config_begin_list(&it, &wanxiang, "engine/processors")) {
        while (api->config_next(&it)) {
            const char *name = api->config_get_cstring(&wanxiang, it.path);
            if (name && strcmp(name, "lua_processor@*typo_corrector") == 0) {
                found = 1;
            } else if (!name || !api->config_set_string(&processors, "@next", name)) {
                found = 0;
                break;
            }
        }
        api->config_end(&it);
    }
    if (found && api->config_set_item(&wanxiang, "engine/processors", &processors)) {
        // Let a complete match compete before the abbreviated pinyin translations.
        api->config_set_string(&wanxiang, "engine/translators/@before 0", "lua_translator@*rill_correction");
    }
    if (processors.ptr) api->config_close(&processors);
}

int rill_rime_open(const char *library, const char *user_data, const char *resources) {
    if (api) return 0;
    library_handle = dlopen(library, RTLD_NOW | RTLD_GLOBAL);
    if (!library_handle) return 0;
    RimeApi *(*get_api)(void) = dlsym(library_handle, "rime_get_api");
    if (!get_api) { rill_rime_close(); return 0; }
    api = get_api();
    const char *names[] = {"lua", "octagram", "predict"};
    const char *slash = strrchr(library, '/');
    if (!slash) { rill_rime_close(); return 0; }
    for (int i = 0; i < 3; ++i) {
        char path[4096];
        int length = snprintf(path, sizeof(path), "%.*s/rime-plugins/librime-%s.dylib",
                              (int)(slash - library), library, names[i]);
        if (length < 0 || length >= sizeof(path)) { rill_rime_close(); return 0; }
        plugins[i] = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
        if (!plugins[i]) { rill_rime_close(); return 0; }
    }
    RIME_STRUCT(RimeTraits, traits);
    const char *modules[] = {"default", "levers", "lua", "octagram", "predict", NULL};
    traits.shared_data_dir = resources ? resources : user_data;
    traits.user_data_dir = user_data;
    traits.distribution_name = "Rill";
    traits.distribution_code_name = "rill";
    traits.distribution_version = "1";
    traits.app_name = "rime.rill";
    traits.modules = modules;
    traits.min_log_level = 2;
    traits.log_dir = "";
    api->setup(&traits);
    api->initialize(&traits);
    initialized = 1;
    for (int i = 0; i < 3; ++i) {
        if (!api->find_module(names[i])) { rill_rime_close(); return 0; }
    }
    if (!prepare_workspace()) { rill_rime_close(); return 0; }
    if (resources) configure_wanxiang_correction();
    return 1;
}

void rill_rime_close(void) {
    if (api && wanxiang.ptr) {
        api->config_close(&wanxiang);
        wanxiang.ptr = NULL;
    }
    if (api && initialized) api->finalize();
    initialized = 0;
    api = NULL;
    // Rime registers plugin function pointers globally; unloading a plugin leaves dangling pointers.
    // The input method terminates after finalization and never reinitializes this instance.
}

int rill_rime_sync_dictionaries(void) {
    return api && api->run_task("installation_update") && api->run_task("user_dict_sync");
}
RillRimeSession rill_rime_create_session(void) { return api ? api->create_session() : 0; }
void rill_rime_destroy_session(RillRimeSession s) { if (api && s) api->destroy_session(s); }
int rill_rime_process_key(RillRimeSession s, int k, int m) { return api && api->process_key(s, k, m); }
int rill_rime_select(RillRimeSession s, int i) {
    return api && i >= 0 && api->select_candidate_on_current_page(s, (size_t)i);
}
void rill_rime_commit_composition(RillRimeSession s) { if (api) api->commit_composition(s); }
void rill_rime_clear(RillRimeSession s) { if (api) api->clear_composition(s); }
char *rill_rime_take_commit(RillRimeSession s) {
    if (!api) return NULL;
    RIME_STRUCT(RimeCommit, commit);
    if (!api->get_commit(s, &commit)) return NULL;
    char *text = strdup(commit.text ? commit.text : "");
    api->free_commit(&commit);
    return text;
}
void rill_rime_free_text(char *text) { free(text); }
int rill_rime_read_commit(
    RillRimeSession s,
    void *ctx,
    void (*callback)(void *ctx, const char *text)
) {
    if (!api || !callback) return 0;
    RIME_STRUCT(RimeCommit, commit);
    if (!api->get_commit(s, &commit)) return 0;
    callback(ctx, commit.text ? commit.text : "");
    api->free_commit(&commit);
    return 1;
}
RillRimeState *rill_rime_state(RillRimeSession s) {
    if (!api) return NULL;
    RIME_STRUCT(RimeContext, context);
    if (!api->get_context(s, &context)) return NULL;
    RillRimeState *state = calloc(1, sizeof(*state));
    if (!state) { api->free_context(&context); return NULL; }
    const char *preedit = context.composition.preedit;
    if (preedit && preedit[0] != '\0') {
        state->preedit = strdup(preedit);
        if (!state->preedit) { api->free_context(&context); free(state); return NULL; }
    }
    state->cursor = context.composition.cursor_pos;
    state->selected = context.menu.highlighted_candidate_index;
    state->count = context.menu.num_candidates;
    state->page = context.menu.page_no;
    state->last_page = context.menu.is_last_page;
    if (state->count > 0) {
        state->candidates = calloc((size_t)state->count, sizeof(RillRimeCandidate));
        if (!state->candidates) {
            state->count = 0; api->free_context(&context); rill_rime_free_state(state); return NULL;
        }
        for (int i = 0; i < state->count; ++i) {
            const char *text = context.menu.candidates[i].text;
            const char *comment = context.menu.candidates[i].comment;
            state->candidates[i].text = strdup(text ? text : "");
            if (!state->candidates[i].text) {
                api->free_context(&context); rill_rime_free_state(state); return NULL;
            }
            if (comment && comment[0] != '\0') {
                state->candidates[i].comment = strdup(comment);
                if (!state->candidates[i].comment) {
                    api->free_context(&context); rill_rime_free_state(state); return NULL;
                }
            }
        }
    }
    api->free_context(&context);
    return state;
}
void rill_rime_free_state(RillRimeState *state) {
    if (!state) return;
    for (int i = 0; i < state->count; ++i) {
        free(state->candidates[i].text);
        free(state->candidates[i].comment);
    }
    free(state->candidates);
    free(state->preedit);
    free(state);
}
int rill_rime_read_state(
    RillRimeSession s,
    void *ctx,
    void (*callback)(void *ctx, const RillRimeState *state)
) {
    if (!api || !callback) return 0;
    RIME_STRUCT(RimeContext, context);
    if (!api->get_context(s, &context)) return 0;
    RillRimeState state = {0};
    const char *preedit = context.composition.preedit;
    if (preedit && preedit[0] != '\0') {
        state.preedit = (char *)preedit;
    }
    state.cursor = context.composition.cursor_pos;
    state.selected = context.menu.highlighted_candidate_index;
    state.count = context.menu.num_candidates;
    state.page = context.menu.page_no;
    state.last_page = context.menu.is_last_page;

    RillRimeCandidate stack_candidates[32];
    RillRimeCandidate *heap_candidates = NULL;
    if (state.count > 0) {
        if (state.count <= 32) {
            state.candidates = stack_candidates;
        } else {
            heap_candidates = calloc((size_t)state.count, sizeof(RillRimeCandidate));
            if (!heap_candidates) {
                api->free_context(&context);
                return 0;
            }
            state.candidates = heap_candidates;
        }
        for (int i = 0; i < state.count; ++i) {
            const char *text = context.menu.candidates[i].text;
            const char *comment = context.menu.candidates[i].comment;
            state.candidates[i].text = (char *)(text ? text : "");
            state.candidates[i].comment = (comment && comment[0] != '\0') ? (char *)comment : NULL;
        }
    }
    callback(ctx, &state);
    free(heap_candidates);
    api->free_context(&context);
    return 1;
}
