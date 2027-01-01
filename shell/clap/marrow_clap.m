/* Marrow as a CLAP plugin. It only translates: the host's params, notes, transport and state on one side, mw_core on
 * the other. The VST3 is this same binary inside clap-wrapper. */
#import "marrow_window.h"
#include <clap/clap.h>
#include <stdatomic.h>

enum { QUEUE = 1024 };
/* Notes a keyboard or a clip can press, from C1. None of them toggles, so a looping clip does the same every time. */
enum { NOTE_KEEP = 36, NOTE_PHRASE = 40, NOTE_SOUNDS, NOTE_FILL, NOTE_LIVE, NOTES_END };
/* Work the audio thread or the worker leaves for the main thread. */
enum { WANT_TUNE = 1, WANT_PHRASE = 2, WANT_SOUNDS = 4, WANT_RESCAN = 8 };

typedef struct {
    clap_plugin_t clap;
    const clap_host_t *host;
    const clap_host_params_t *host_params;
    const clap_host_state_t *host_state;
    const clap_host_gui_t *host_gui;
    mw_core *core;
    double rate;
    _Atomic bool offline;
    _Atomic unsigned want;
    /* Gestures in the window on their way to the host: the main thread writes, whoever may send events reads. */
    struct { char kind; int id; double v; } out[QUEUE];
    _Atomic unsigned head, tail;
    /* The transport, for the window. */
    _Atomic bool play, host_plays;
    _Atomic double bpm;
    bool fill_held;  /* by a note */
    double fill_was; /* before it */
    MRRW01Window *window;
    uint32_t w, h;
} plugin;
#define P(p) ((plugin *)(p)->plugin_data)

static void ask(plugin *p, unsigned what)
{
    atomic_fetch_or(&p->want, what);
    p->host->request_callback(p->host);
}
static void on_core_changed(void *ctx) { ask(ctx, WANT_RESCAN); }

/* ---- events ---- */

static bool emit(const clap_output_events_t *out, uint32_t time, char kind, int id, double v)
{
    if (kind != 'v') {
        const clap_event_param_gesture_t e = {{sizeof e, time, CLAP_CORE_EVENT_SPACE_ID, kind == 'b' ? CLAP_EVENT_PARAM_GESTURE_BEGIN : CLAP_EVENT_PARAM_GESTURE_END, 0}, (clap_id)id};
        return out->try_push(out, &e.header);
    }
    const clap_event_param_value_t e = {.header = {sizeof e, time, CLAP_CORE_EVENT_SPACE_ID, CLAP_EVENT_PARAM_VALUE, 0}, .param_id = (clap_id)id, .note_id = -1, .port_index = -1, .channel = -1, .key = -1, .value = v};
    return out->try_push(out, &e.header);
}
static void tell(plugin *p, char kind, int id, double v)
{
    const unsigned h = atomic_load_explicit(&p->head, memory_order_relaxed);
    if (h - atomic_load_explicit(&p->tail, memory_order_acquire) == QUEUE) return; /* the host isn't listening */
    p->out[h % QUEUE].kind = kind, p->out[h % QUEUE].id = id, p->out[h % QUEUE].v = v;
    atomic_store_explicit(&p->head, h + 1, memory_order_release);
    if (p->host_params && p->host_params->request_flush) p->host_params->request_flush(p->host);
}
static void drain(plugin *p, const clap_output_events_t *out)
{
    unsigned t = atomic_load_explicit(&p->tail, memory_order_relaxed);
    while (t != atomic_load_explicit(&p->head, memory_order_acquire) && emit(out, 0, p->out[t % QUEUE].kind, p->out[t % QUEUE].id, p->out[t % QUEUE].v))
        atomic_store_explicit(&p->tail, ++t, memory_order_release);
}
static void set(plugin *p, int id, double v)
{
    if (id < 0 || id >= MW_PARAMS) return;
    const double was = mw_get(p->core, id);
    if (id == MW_SLOT) return mw_go(p->core, (int)lround(fmin(4, fmax(0, v))));
    mw_set(p->core, id, v);
    if (mw_tunes(id) && mw_get(p->core, id) != was) p->offline ? mw_tune(p->core) : ask(p, WANT_TUNE); /* a bounce can't wait for the main thread */
}
static void press(plugin *p, int key, bool down, uint32_t time, const clap_output_events_t *out)
{
    int id = MW_SLOT;
    double v = 0;
    if (key < NOTE_KEEP || key >= NOTES_END || (!down && key != NOTE_FILL)) return;
    if (key < NOTE_KEEP + 4) v = key - NOTE_KEEP + 1;
    if (key == NOTE_FILL) { /* on for as long as it's held, then as it was */
        if (down == p->fill_held) return;
        p->fill_held = down;
        if (down) p->fill_was = mw_get(p->core, MW_FILL);
        id = MW_FILL, v = down ? 1 : p->fill_was;
    }
    if (key == NOTE_PHRASE) ask(p, WANT_PHRASE);
    if (key == NOTE_SOUNDS) ask(p, WANT_SOUNDS);
    if (mw_get(p->core, id) == v) return;
    if (id == MW_SLOT) mw_go(p->core, (int)v);
    else mw_set(p->core, id, v);
    emit(out, time, 'b', id, v);
    emit(out, time, 'v', id, v);
    emit(out, time, 'e', id, v);
}
static void take(plugin *p, const clap_event_header_t *e, const clap_output_events_t *out)
{
    if (e->space_id != CLAP_CORE_EVENT_SPACE_ID) return;
    if (e->type == CLAP_EVENT_PARAM_VALUE) {
        const clap_event_param_value_t *v = (const void *)e;
        set(p, v->param_id < MW_PARAMS ? (int)v->param_id : -1, v->value);
    } else if (e->type == CLAP_EVENT_NOTE_ON || e->type == CLAP_EVENT_NOTE_OFF || e->type == CLAP_EVENT_NOTE_CHOKE) {
        press(p, ((const clap_event_note_t *)(const void *)e)->key, e->type == CLAP_EVENT_NOTE_ON, e->time, out);
    } else if (e->type == CLAP_EVENT_MIDI) {
        const uint8_t *d = ((const clap_event_midi_t *)(const void *)e)->data;
        const int kind = d[0] & 0xf0;
        if (kind == 0x90 || kind == 0x80) press(p, d[1], kind == 0x90 && d[2], e->time, out);
    }
}

/* ---- the plugin ---- */

static bool init(const clap_plugin_t *c)
{
    plugin *p = P(c);
    p->host_params = p->host->get_extension(p->host, CLAP_EXT_PARAMS);
    p->host_state = p->host->get_extension(p->host, CLAP_EXT_STATE);
    p->host_gui = p->host->get_extension(p->host, CLAP_EXT_GUI);
    atomic_store(&p->bpm, 120);
    p->core = mw_create(on_core_changed, p);
    return p->core != NULL;
}
static void gui_destroy(const clap_plugin_t *c);
static void destroy(const clap_plugin_t *c)
{
    plugin *p = P(c);
    gui_destroy(c);
    mw_destroy(p->core);
    free(p);
}
static bool activate(const clap_plugin_t *c, double rate, uint32_t lo, uint32_t hi)
{
    (void)lo, (void)hi;
    P(c)->rate = rate;
    return mw_activate(P(c)->core, rate);
}
static void deactivate(const clap_plugin_t *c) { mw_deactivate(P(c)->core); }
static bool start(const clap_plugin_t *c)
{
    /* The engine's first call on a thread may allocate, so it happens here. */
    float l[16], r[16];
    const mw_clock still = {.bpm = atomic_load(&P(c)->bpm)};
    mw_process(P(c)->core, l, r, 16, &still);
    return true;
}
static void stop(const clap_plugin_t *c) { atomic_store(&P(c)->host_plays, false); }
static void reset(const clap_plugin_t *c) { (void)c; }

static clap_process_status process(const clap_plugin_t *c, const clap_process_t *d)
{
    plugin *p = P(c);
    if (p->offline) mw_wait(p->core, 10);
    drain(p, d->out_events);

    const clap_event_transport_t *t = d->transport;
    const bool host = t && (t->flags & CLAP_TRANSPORT_IS_PLAYING), timeline = t && (t->flags & CLAP_TRANSPORT_HAS_BEATS_TIMELINE);
    const double bpm = t && (t->flags & CLAP_TRANSPORT_HAS_TEMPO) && t->tempo > 0 ? t->tempo : 120;
    const double beats = timeline ? t->song_pos_beats / (double)CLAP_BEATTIME_FACTOR : 0;
    atomic_store_explicit(&p->bpm, bpm, memory_order_relaxed);
    atomic_store_explicit(&p->host_plays, host, memory_order_relaxed);
    if (host) atomic_store_explicit(&p->play, false, memory_order_relaxed); /* the host's play button has the last word */
    const bool play = host || atomic_load_explicit(&p->play, memory_order_relaxed);

    float *l = NULL, *r = NULL;
    if (d->audio_outputs_count && d->audio_outputs[0].channel_count >= 2 && d->audio_outputs[0].data32) {
        l = d->audio_outputs[0].data32[0], r = d->audio_outputs[0].data32[1];
        d->audio_outputs[0].constant_mask = 0;
    }
    const uint32_t n = d->in_events->size(d->in_events);
    uint32_t at = 0;
    for (uint32_t i = 0; i <= n; i++) {
        const clap_event_header_t *e = i < n ? d->in_events->get(d->in_events, i) : NULL;
        const uint32_t to = e ? (e->time < d->frames_count ? e->time : d->frames_count) : d->frames_count;
        if (to > at && l) {
            const mw_clock k = {.playing = play, .synced = host && timeline, .bpm = bpm, .beats = beats + at / p->rate * bpm / 60};
            mw_process(p->core, l + at, r + at, to - at, &k);
        }
        if (to > at) at = to;
        if (e) take(p, e, d->out_events);
    }
    return CLAP_PROCESS_CONTINUE;
}

static void on_main(const clap_plugin_t *c)
{
    plugin *p = P(c);
    const unsigned want = atomic_exchange(&p->want, 0);
    if (want & WANT_TUNE) mw_tune(p->core);
    if (want & (WANT_PHRASE | WANT_SOUNDS)) mw_do(p->core, want & WANT_SOUNDS ? MW_NEW_SOUNDS : MW_NEW_PHRASE, 0, 0);
    if ((want & WANT_RESCAN) && p->host_params) p->host_params->rescan(p->host, CLAP_PARAM_RESCAN_VALUES);
    if (want && p->host_state) p->host_state->mark_dirty(p->host);
}

/* ---- params ---- */

static uint32_t params_count(const clap_plugin_t *c) { (void)c; return MW_PARAMS; }
static bool params_info(const clap_plugin_t *c, uint32_t i, clap_param_info_t *out)
{
    (void)c;
    if (i >= MW_PARAMS) return false;
    *out = (clap_param_info_t){.id = i, .max_value = MW_TABLE[i].max, .default_value = MW_TABLE[i].def,
                               .flags = CLAP_PARAM_IS_AUTOMATABLE | (MW_TABLE[i].stepped ? CLAP_PARAM_IS_STEPPED | CLAP_PARAM_IS_ENUM : 0)};
    strlcpy(out->name, MW_TABLE[i].name, sizeof out->name);
    return true;
}
static bool params_value(const clap_plugin_t *c, clap_id id, double *v)
{
    if (id >= MW_PARAMS) return false;
    *v = mw_get(P(c)->core, (int)id);
    return true;
}
static bool params_text(const clap_plugin_t *c, clap_id id, double v, char *out, uint32_t cap)
{
    if (id >= MW_PARAMS || !isfinite(v)) return false;
    mw_text(P(c)->core, (int)id, v, out, cap);
    return true;
}
static bool params_from_text(const clap_plugin_t *c, clap_id id, const char *s, double *out)
{
    if (id >= MW_PARAMS) return false;
    if (MW_TABLE[id].stepped) {
        for (int i = 0; i <= (int)MW_TABLE[id].max; i++) {
            char name[128];
            mw_text(P(c)->core, (int)id, i, name, sizeof name);
            if (strcasecmp(name, s) == 0) return *out = i, true;
        }
    }
    if (id == MW_LEVEL && strncmp(s, "-inf", 4) == 0) return *out = 0, true;
    char *end;
    double v = strtod(s, &end);
    if (end == s || !isfinite(v)) return false;
    if (id == MW_LEVEL) v = pow(10, v / 20) / 2;
    else if (!MW_TABLE[id].stepped) v /= 100;
    *out = fmin(MW_TABLE[id].max, fmax(0, v));
    return true;
}
static void params_flush(const clap_plugin_t *c, const clap_input_events_t *in, const clap_output_events_t *out)
{
    drain(P(c), out);
    for (uint32_t i = 0, n = in->size(in); i < n; i++) take(P(c), in->get(in, i), out);
}

/* ---- ports, state, rendering ---- */

static uint32_t audio_count(const clap_plugin_t *c, bool in) { (void)c; return !in; }
static bool audio_get(const clap_plugin_t *c, uint32_t i, bool in, clap_audio_port_info_t *out)
{
    (void)c;
    if (in || i) return false;
    *out = (clap_audio_port_info_t){.name = "Out", .flags = CLAP_AUDIO_PORT_IS_MAIN, .channel_count = 2, .port_type = CLAP_PORT_STEREO, .in_place_pair = CLAP_INVALID_ID};
    return true;
}
static uint32_t notes_count(const clap_plugin_t *c, bool in) { (void)c; return in; }
static bool notes_get(const clap_plugin_t *c, uint32_t i, bool in, clap_note_port_info_t *out)
{
    (void)c;
    if (!in || i) return false;
    *out = (clap_note_port_info_t){.supported_dialects = CLAP_NOTE_DIALECT_CLAP | CLAP_NOTE_DIALECT_MIDI, .preferred_dialect = CLAP_NOTE_DIALECT_CLAP, .name = "Triggers"};
    return true;
}
static uint32_t names_count(const clap_plugin_t *c) { (void)c; return NOTES_END - NOTE_KEEP; }
static bool names_get(const clap_plugin_t *c, uint32_t i, clap_note_name_t *out)
{
    (void)c;
    static const char *const NAMES[] = {"Keep 1", "Keep 2", "Keep 3", "Keep 4", "New Phrase", "New Sounds", "Fill", "Live"};
    if (i >= NOTES_END - NOTE_KEEP) return false;
    *out = (clap_note_name_t){.port = -1, .key = (int16_t)(NOTE_KEEP + i), .channel = -1};
    strlcpy(out->name, NAMES[i], sizeof out->name);
    return true;
}

static bool state_save(const clap_plugin_t *c, const clap_ostream_t *s)
{
    @autoreleasepool {
        NSData *d = mw_save(P(c)->core);
        const uint8_t *at = d.bytes;
        for (uint64_t left = d.length; left;) {
            const int64_t n = s->write(s, at, left);
            if (n <= 0) return false;
            at += n, left -= (uint64_t)n;
        }
        return d.length > 0;
    }
}
static bool state_load(const clap_plugin_t *c, const clap_istream_t *s)
{
    enum { MOST = 16 << 20 };
    plugin *p = P(c);
    @autoreleasepool {
        NSMutableData *d = [NSMutableData data];
        uint8_t buf[8192];
        int64_t n;
        while ((n = s->read(s, buf, sizeof buf)) > 0 && d.length <= MOST) [d appendBytes:buf length:(NSUInteger)n];
        if (n != 0 || !mw_load(p->core, d)) return false;
    }
    if (p->host_params) p->host_params->rescan(p->host, CLAP_PARAM_RESCAN_VALUES);
    return true;
}

static bool render_hard(const clap_plugin_t *c) { (void)c; return false; }
static bool render_set(const clap_plugin_t *c, clap_plugin_render_mode mode)
{
    P(c)->offline = mode == CLAP_RENDER_OFFLINE;
    return true;
}
static uint32_t tail(const clap_plugin_t *c) { return (uint32_t)(8 * P(c)->rate); }

/* ---- the window ---- */

static void win_param(void *ctx, char kind, int id, double v) { tell(ctx, kind, id, v); }
static void win_play(void *ctx, bool on) { atomic_store(&((plugin *)ctx)->play, on); }
static void win_tempo(void *ctx, double bpm) { (void)ctx, (void)bpm; } /* the host's */
static void win_wake(void *ctx) { ((plugin *)ctx)->host->request_process(((plugin *)ctx)->host); }
static void win_edited(void *ctx)
{
    plugin *p = ctx;
    if (p->host_state) p->host_state->mark_dirty(p->host);
}
static mw_transport win_transport(void *ctx)
{
    plugin *p = ctx;
    return (mw_transport){.host = atomic_load(&p->host_plays), .play = atomic_load(&p->play), .bpm = atomic_load(&p->bpm)};
}

static NSString *size_path(void)
{
    const char *at = getenv("MARROW_HOME");
    NSString *home = at ? @(at) : [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"Marrow"];
    return [home stringByAppendingPathComponent:@"editor.json"];
}
/* The size it was left at, in any project. */
static void size_known(plugin *p)
{
    if (p->w) return;
    p->w = MW_WIDTH, p->h = MW_HEIGHT;
    NSData *d = [NSData dataWithContentsOfFile:size_path()];
    NSDictionary *j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (![j isKindOfClass:NSDictionary.class] || ![j[@"width"] isKindOfClass:NSNumber.class]) return;
    const double w = [j[@"width"] doubleValue];
    if (!(w > 0 && w < 20000)) return;
    p->w = (uint32_t)w, p->h = (uint32_t)(w * MW_HEIGHT / MW_WIDTH) + 1;
    mw_window_fit(&p->w, &p->h);
}
static void size_apply(plugin *p, uint32_t w, uint32_t h)
{
    if (w == p->w && h == p->h) return;
    p->w = w, p->h = h;
    [mw_window_view(p->window) setFrame:NSMakeRect(0, 0, w, h)];
    [NSFileManager.defaultManager createDirectoryAtPath:size_path().stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSJSONSerialization dataWithJSONObject:@{@"width" : @(w)} options:0 error:nil] writeToFile:size_path() atomically:YES];
}
static void win_resize(void *ctx, int w, int h)
{
    plugin *p = ctx;
    uint32_t a = (uint32_t)w, b = (uint32_t)h;
    mw_window_fit(&a, &b);
    if (p->host_gui && p->host_gui->request_resize(p->host, a, b)) size_apply(p, a, b);
}

static bool gui_supported(const clap_plugin_t *c, const char *api, bool floating) { (void)c; return !floating && strcmp(api, CLAP_WINDOW_API_COCOA) == 0; }
static bool gui_preferred(const clap_plugin_t *c, const char **api, bool *floating) { (void)c; *api = CLAP_WINDOW_API_COCOA; *floating = false; return true; }
static bool gui_create(const clap_plugin_t *c, const char *api, bool floating)
{
    plugin *p = P(c);
    if (!gui_supported(c, api, floating)) return false;
    if (p->window) return true;
    @autoreleasepool {
        size_known(p);
        const mw_window_cb cb = {p, win_param, win_play, win_tempo, win_resize, win_edited, win_transport, win_wake};
        p->window = mw_window_create(p->core, &cb, NSMakeSize(p->w, p->h));
    }
    return p->window != nil;
}
static void gui_destroy(const clap_plugin_t *c)
{
    @autoreleasepool {
        if (P(c)->window) mw_window_destroy(P(c)->window);
        P(c)->window = nil;
    }
}
static bool gui_scale(const clap_plugin_t *c, double s) { (void)c, (void)s; return false; }
static bool gui_size(const clap_plugin_t *c, uint32_t *w, uint32_t *h)
{
    @autoreleasepool { size_known(P(c)); }
    *w = P(c)->w, *h = P(c)->h;
    return true;
}
static bool gui_can_resize(const clap_plugin_t *c) { (void)c; return true; }
static bool gui_hints(const clap_plugin_t *c, clap_gui_resize_hints_t *h)
{
    (void)c;
    *h = (clap_gui_resize_hints_t){true, true, true, MW_WIDTH, MW_HEIGHT};
    return true;
}
static bool gui_adjust(const clap_plugin_t *c, uint32_t *w, uint32_t *h) { (void)c; mw_window_fit(w, h); return true; }
static bool gui_set_size(const clap_plugin_t *c, uint32_t w, uint32_t h)
{
    if (!P(c)->window) return false;
    mw_window_fit(&w, &h);
    @autoreleasepool { size_apply(P(c), w, h); }
    return true;
}
static bool gui_parent(const clap_plugin_t *c, const clap_window_t *w)
{
    if (!P(c)->window || !w->cocoa) return false;
    [(__bridge NSView *)w->cocoa addSubview:mw_window_view(P(c)->window)];
    return true;
}
static bool gui_transient(const clap_plugin_t *c, const clap_window_t *w) { (void)c, (void)w; return false; }
static void gui_title(const clap_plugin_t *c, const char *t) { (void)c, (void)t; }
static bool gui_show(const clap_plugin_t *c) { if (!P(c)->window) return false; mw_window_show(P(c)->window, true); return true; }
static bool gui_hide(const clap_plugin_t *c) { if (!P(c)->window) return false; mw_window_show(P(c)->window, false); return true; }

/* ---- what the host finds ---- */

static const void *extension(const clap_plugin_t *c, const char *id)
{
    (void)c;
    static const clap_plugin_params_t params = {params_count, params_info, params_value, params_text, params_from_text, params_flush};
    static const clap_plugin_audio_ports_t audio = {audio_count, audio_get};
    static const clap_plugin_note_ports_t notes = {notes_count, notes_get};
    static const clap_plugin_note_name_t names = {names_count, names_get};
    static const clap_plugin_state_t state = {state_save, state_load};
    static const clap_plugin_render_t render = {render_hard, render_set};
    static const clap_plugin_tail_t tails = {tail};
    static const clap_plugin_gui_t gui = {gui_supported, gui_preferred, gui_create, gui_destroy, gui_scale, gui_size, gui_can_resize, gui_hints,
                                          gui_adjust, gui_set_size, gui_parent, gui_transient, gui_title, gui_show, gui_hide};
    const struct { const char *id; const void *what; } all[] = {
        {CLAP_EXT_PARAMS, &params}, {CLAP_EXT_AUDIO_PORTS, &audio}, {CLAP_EXT_NOTE_PORTS, &notes}, {CLAP_EXT_NOTE_NAME, &names},
        {CLAP_EXT_STATE, &state}, {CLAP_EXT_RENDER, &render}, {CLAP_EXT_TAIL, &tails}, {CLAP_EXT_GUI, &gui},
    };
    for (size_t i = 0; i < sizeof all / sizeof *all; i++) if (strcmp(id, all[i].id) == 0) return all[i].what;
    return NULL;
}

static const clap_plugin_descriptor_t DESC = {
    .clap_version = CLAP_VERSION_INIT, .id = "com.maahir.marrow", .name = "Marrow", .vendor = "Maahir", .url = "", .manual_url = "", .support_url = "", .version = "1.1.0",
    .description = "Chops a folder of samples into phrases, in tune with a scale",
    .features = (const char *const[]){CLAP_PLUGIN_FEATURE_INSTRUMENT, CLAP_PLUGIN_FEATURE_SAMPLER, CLAP_PLUGIN_FEATURE_STEREO, NULL},
};
static uint32_t factory_count(const clap_plugin_factory_t *f) { (void)f; return 1; }
static const clap_plugin_descriptor_t *factory_desc(const clap_plugin_factory_t *f, uint32_t i) { (void)f; return i ? NULL : &DESC; }
static const clap_plugin_t *factory_create(const clap_plugin_factory_t *f, const clap_host_t *host, const char *id)
{
    (void)f;
    if (!clap_version_is_compatible(host->clap_version) || strcmp(id, DESC.id) != 0) return NULL;
    plugin *p = calloc(1, sizeof *p);
    if (!p) return NULL;
    p->host = host;
    p->clap = (clap_plugin_t){&DESC, p, init, destroy, activate, deactivate, start, stop, reset, process, extension, on_main};
    return &p->clap;
}
static bool entry_init(const char *path) { (void)path; return true; }
static void entry_deinit(void) {}
static const void *entry_factory(const char *id)
{
    static const clap_plugin_factory_t factory = {factory_count, factory_desc, factory_create};
    return strcmp(id, CLAP_PLUGIN_FACTORY_ID) == 0 ? &factory : NULL;
}
CLAP_EXPORT const clap_plugin_entry_t clap_entry = {CLAP_VERSION_INIT, entry_init, entry_deinit, entry_factory};
