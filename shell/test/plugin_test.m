/* A small CLAP host: loads the built plugin from its path and drives it only through what a real host has. */
#import <Cocoa/Cocoa.h>
#import "sounds.h"
#include <clap/clap.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>

static int fails, passes;
#define CHECK(cond, ...) do { if (cond) passes++; else { fails++; printf("FAIL "); printf(__VA_ARGS__); printf("\n"); } } while (0)

extern void (*malloc_logger)(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);
static _Atomic(pthread_t) g_armed;
static _Atomic int g_allocs;
static void on_malloc(uint32_t t, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t d, uint32_t n)
{
    (void)t, (void)a, (void)b, (void)c, (void)d, (void)n;
    if (atomic_load(&g_armed) == pthread_self()) atomic_fetch_add(&g_allocs, 1);
}

/* ---- the host ---- */
static _Atomic bool g_callback;
static _Atomic int g_rescans, g_dirty;
static void h_nothing(const clap_host_t *h) { (void)h; }
static void h_callback(const clap_host_t *h) { (void)h; atomic_store(&g_callback, true); }
static void h_rescan(const clap_host_t *h, clap_param_rescan_flags f) { (void)h, (void)f; g_rescans++; }
static void h_clear(const clap_host_t *h, clap_id i, clap_param_clear_flags f) { (void)h, (void)i, (void)f; }
static void h_dirty(const clap_host_t *h) { (void)h; g_dirty++; }
static const void *h_ext(const clap_host_t *h, const char *id)
{
    (void)h;
    static const clap_host_params_t params = {h_rescan, h_clear, h_nothing};
    static const clap_host_state_t state = {h_dirty};
    return !strcmp(id, CLAP_EXT_PARAMS) ? (const void *)&params : !strcmp(id, CLAP_EXT_STATE) ? &state : NULL;
}
static const clap_host_t HOST = {CLAP_VERSION_INIT, NULL, "test", "", "", "1", h_ext, h_nothing, h_nothing, h_callback};

typedef union { clap_event_header_t h; clap_event_param_value_t p; clap_event_note_t n; clap_event_midi_t m; } event;
static event g_in[64], g_out[256];
static uint32_t g_ins, g_outs;
static uint32_t in_size(const clap_input_events_t *l) { (void)l; return g_ins; }
static const clap_event_header_t *in_get(const clap_input_events_t *l, uint32_t i) { (void)l; return &g_in[i].h; }
static bool out_push(const clap_output_events_t *l, const clap_event_header_t *e) { (void)l; if (g_outs < 256) memcpy(&g_out[g_outs++], e, e->size); return true; }
static const clap_input_events_t IN = {NULL, in_size, in_get};
static const clap_output_events_t OUT = {NULL, out_push};
static void param(uint32_t time, clap_id id, double v) { g_in[g_ins++].p = (clap_event_param_value_t){.header = {sizeof(clap_event_param_value_t), time, 0, CLAP_EVENT_PARAM_VALUE, 0}, .param_id = id, .note_id = -1, .port_index = -1, .channel = -1, .key = -1, .value = v}; }
static void note(uint32_t time, int key, bool on) { g_in[g_ins++].n = (clap_event_note_t){.header = {sizeof(clap_event_note_t), time, 0, on ? CLAP_EVENT_NOTE_ON : CLAP_EVENT_NOTE_OFF, 0}, .note_id = -1, .key = (int16_t)key, .velocity = 1}; }
static void midi(uint32_t time, uint8_t a, uint8_t b, uint8_t c) { g_in[g_ins++].m = (clap_event_midi_t){.header = {sizeof(clap_event_midi_t), time, 0, CLAP_EVENT_MIDI, 0}, .data = {a, b, c}}; }

static const clap_plugin_factory_t *g_factory;
static const clap_plugin_t *make(void)
{
    const clap_plugin_t *p = g_factory->create_plugin(g_factory, &HOST, "com.maahir.marrow");
    if (!p || !p->init(p)) { printf("FAIL can't make a plugin\n"); exit(1); }
    return p;
}
#define EXT(p, T, id) ((const T *)(p)->get_extension(p, id))
static double value(const clap_plugin_t *p, clap_id id) { double v = -1; EXT(p, clap_plugin_params_t, CLAP_EXT_PARAMS)->get_value(p, id, &v); return v; }
static void main_thread(const clap_plugin_t *p) { if (atomic_exchange(&g_callback, false)) p->on_main_thread(p); }

/* One block, its events included, on whatever thread calls. Beats below 0 mean the host is stopped. */
static void block(const clap_plugin_t *p, float *l, float *r, uint32_t n, double beats)
{
    float *ch[] = {l, r};
    clap_audio_buffer_t out = {.data32 = ch, .channel_count = 2};
    clap_event_transport_t t = {.header = {sizeof t, 0, 0, CLAP_EVENT_TRANSPORT, 0}, .flags = CLAP_TRANSPORT_HAS_TEMPO | CLAP_TRANSPORT_HAS_BEATS_TIMELINE | (beats >= 0 ? CLAP_TRANSPORT_IS_PLAYING : 0),
                                .song_pos_beats = (clap_beattime)llround(fmax(0, beats) * CLAP_BEATTIME_FACTOR), .tempo = 124};
    const clap_process_t d = {.frames_count = n, .transport = &t, .audio_outputs = &out, .audio_outputs_count = 1, .in_events = &IN, .out_events = &OUT};
    atomic_store(&g_armed, pthread_self());
    p->process(p, &d);
    atomic_store(&g_armed, NULL);
    g_ins = 0;
}
/* `seconds` from the song's start as a bounce, in blocks of n. */
static NSData *bounce(const clap_plugin_t *p, double rate, double seconds, uint32_t n)
{
    EXT(p, clap_plugin_render_t, CLAP_EXT_RENDER)->set(p, CLAP_RENDER_OFFLINE);
    p->activate(p, rate, 1, n);
    p->start_processing(p);
    const uint32_t all = (uint32_t)(rate * seconds) / 4096 * 4096;
    NSMutableData *out = [NSMutableData dataWithLength:all * 8];
    float *l = out.mutableBytes, *r = l + all;
    for (uint32_t at = 0; at < all; at += n) block(p, l + at, r + at, n, at / rate * 124 / 60);
    p->stop_processing(p);
    p->deactivate(p);
    EXT(p, clap_plugin_render_t, CLAP_EXT_RENDER)->set(p, CLAP_RENDER_REALTIME);
    return out;
}
static double level(NSData *d)
{
    const float *x = d.bytes;
    double e = 0;
    for (NSUInteger i = 0; i < d.length / 4; i++) { if (!isfinite(x[i]) || fabsf(x[i]) > 1) return -1; e += x[i] * x[i]; }
    return sqrt(e / MAX(1, d.length / 4));
}

/* The biggest difference between two renders. The host's beats are rounded, so sounds may start a hair apart. */
static double apart(NSData *a, NSData *b)
{
    const float *x = a.bytes, *y = b.bytes;
    double most = a.length == b.length ? 0 : 9;
    for (NSUInteger i = 0; most < 9 && i < a.length / 4; i++) most = fmax(most, fabs(x[i] - y[i]));
    return most;
}

typedef struct { NSMutableData *d; NSUInteger at; } blob;
static int64_t b_write(const clap_ostream_t *s, const void *b, uint64_t n) { n = MIN(n, 1000u); [((blob *)s->ctx)->d appendBytes:b length:n]; return (int64_t)n; }
static int64_t b_read(const clap_istream_t *s, void *b, uint64_t n)
{
    blob *x = s->ctx;
    n = MIN(MIN(n, 700u), x->d.length - x->at);
    memcpy(b, (const char *)x->d.bytes + x->at, n);
    x->at += n;
    return (int64_t)n;
}
static NSData *save(const clap_plugin_t *p)
{
    blob b = {[NSMutableData data], 0};
    const clap_ostream_t s = {&b, b_write};
    return EXT(p, clap_plugin_state_t, CLAP_EXT_STATE)->save(p, &s) ? b.d : nil;
}
static bool load(const clap_plugin_t *p, NSData *d)
{
    blob b = {[d mutableCopy], 0};
    const clap_istream_t s = {&b, b_read};
    return EXT(p, clap_plugin_state_t, CLAP_EXT_STATE)->load(p, &s);
}

static uint64_t footprint(void)
{
    task_vm_info_data_t v;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&v, &n) == KERN_SUCCESS ? v.phys_footprint : 0;
}

typedef struct { const clap_plugin_t *p; _Atomic bool stop; uint64_t blocks, worst; bool bad; } player;
static void *play(void *arg)
{
    player *x = arg;
    float l[256], r[256];
    x->p->start_processing(x->p);
    atomic_store(&g_allocs, 0);
    for (uint64_t i = 0; !atomic_load(&x->stop); i++) {
        if (i % 40 == 3) note(100, 36 + (int)(i / 40 % 8), true), note(200, 42, i / 40 % 2);
        if (i % 7 == 0) param(17, (clap_id)(i / 7 % 18 < 10 ? i / 7 % 18 : i / 7 % 18 + 7), (double)(i % 11) / (i / 7 % 18 > 15 ? 2.5 : 10)), midi(90, 0x90, 38, 100);
        const uint64_t t = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
        block(x->p, l, r, 256, i % 900 < 800 ? (double)i * 256 / 48000 * 124 / 60 : -1);
        x->worst = MAX(x->worst, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - t);
        for (int k = 0; k < 256; k++) x->bad |= !isfinite(l[k]) || fabsf(l[k]) > 1;
        g_outs = 0;
        x->blocks++;
        if (i % 8 == 0) usleep(300);
    }
    x->p->stop_processing(x->p);
    return NULL;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        malloc_logger = on_malloc;
        NSString *tmp = scratch(), *folder = make_folder(tmp, 60);
        void *lib = argc > 1 ? dlopen(argv[1], RTLD_LOCAL | RTLD_NOW) : NULL;
        const clap_plugin_entry_t *entry = lib ? dlsym(lib, "clap_entry") : NULL;
        if (!entry || !entry->init(argv[1])) { printf("FAIL can't load: %s\n", dlerror()); return 1; }
        g_factory = entry->get_factory(CLAP_PLUGIN_FACTORY_ID);
        CHECK(!entry->get_factory("nothing") && g_factory->get_plugin_count(g_factory) == 1, "one plugin");
        CHECK(!g_factory->create_plugin(g_factory, &HOST, "nothing"), "an unknown id gives nothing");
        const clap_plugin_t *p = make();

        /* Params. */
        const clap_plugin_params_t *ps = EXT(p, clap_plugin_params_t, CLAP_EXT_PARAMS);
        CHECK(ps->count(p) == 26, "%u params", ps->count(p));
        for (uint32_t i = 0; i < ps->count(p); i++) {
            clap_param_info_t info;
            CHECK(ps->get_info(p, i, &info) && info.id == i && value(p, i) == info.default_value, "param %u starts at its default", i);
            for (int k = 0; k <= 4; k++) {
                double v = info.max_value * k / 4, back = -1;
                if (info.flags & CLAP_PARAM_IS_STEPPED) v = round(v);
                char text[128];
                CHECK(ps->value_to_text(p, i, v, text, sizeof text) && ps->text_to_value(p, i, text, &back) && fabs(back - v) < 0.006, "%s: %.3f reads \"%s\" and comes back %.3f", info.name, v, text, back);
            }
        }
        double none;
        CHECK(!ps->get_value(p, 99, &none) && !ps->text_to_value(p, 0, "loud", &none), "nonsense is refused");
        CHECK(level(bounce(p, 48000, 1, 256)) == 0, "silent without samples");

        /* Samples, the way a saved project brings them, then a phrase from a note. */
        NSData *project = [NSJSONSerialization dataWithJSONObject:@{@"marrow" : @1, @"knobs" : @{@"density" : @0.9}, @"extra" : @{@"folder" : @[ folder ]}} options:0 error:nil];
        CHECK(load(p, project) && value(p, 0) == 0.9 && value(p, 1) == 0.2, "a project with only some knobs");
        double got = 0;
        for (int i = 0; i < 100 && got <= 0; i++) {
            note(0, 41, true);
            float l[64], r[64];
            p->activate(p, 48000, 1, 64);
            block(p, l, r, 64, -1);
            p->deactivate(p);
            main_thread(p);
            got = level(bounce(p, 48000, 2, 512));
        }
        CHECK(got > 0.005, "New Sounds from a note plays: %.4f", got);
        CHECK(g_dirty > 0, "the project counts as changed");
        usleep(600000); /* the rest of the folder */

        /* What it plays depends on the song's position only. */
        NSData *a = bounce(p, 48000, 5, 4096);
        CHECK(level(a) > 0.005 && [a isEqual:bounce(p, 48000, 5, 4096)], "a bounce repeats");
        const double off = apart(a, bounce(p, 48000, 5, 64));
        CHECK(off < 1e-4, "in any block size: %g apart", off);
        NSData *mid[2];
        for (int k = 0; k < 2; k++) {
            float buf[2][4096];
            EXT(p, clap_plugin_render_t, CLAP_EXT_RENDER)->set(p, CLAP_RENDER_OFFLINE);
            param(0, 7, 0.5), ps->flush(p, &IN, &OUT), g_ins = 0;
            p->activate(p, 48000, 1, 4096), p->start_processing(p);
            if (k) {
                param(1000, 7, 0.1), block(p, buf[0], buf[1], 4096, 0);
            } else {
                block(p, buf[0], buf[1], 1000, 0), param(0, 7, 0.1), block(p, buf[0] + 1000, buf[1] + 1000, 3096, 1000 / 48000.0 * 124 / 60);
            }
            p->stop_processing(p), p->deactivate(p);
            EXT(p, clap_plugin_render_t, CLAP_EXT_RENDER)->set(p, CLAP_RENDER_REALTIME);
            mid[k] = [NSData dataWithBytes:buf length:sizeof buf];
        }
        CHECK(level(mid[0]) > 0 && apart(mid[0], mid[1]) < 1e-4, "a knob moves on its own sample: %g apart", apart(mid[0], mid[1]));
        float x[64], y[64];
        p->activate(p, 48000, 1, 64);
        param(0, 7, 0.5), block(p, x, y, 64, -1);
        const double rates[] = {44100, 88200, 96000, 176400, 192000};
        for (int i = 0; i < 5; i++) {
            const double at = level(bounce(p, rates[i], 4, 1024)) / level(bounce(p, 48000, 4, 1024));
            CHECK(fabs(at - 1) < 0.1, "%g Hz is as loud as 48000: %.3f", rates[i], at);
        }

        /* A saved project sounds the same in another instance. */
        NSData *saved = save(p);
        const clap_plugin_t *q = make();
        CHECK(saved && load(q, saved), "saving and loading");
        CHECK([bounce(q, 48000, 5, 4096) isEqual:a], "a project sounds the same again");
        CHECK(!load(q, NSData.data) && !load(q, [@"{\"marrow\":" dataUsingEncoding:4]) && !load(q, [@"[1,2]" dataUsingEncoding:4]), "damaged projects are refused");
        CHECK([bounce(q, 48000, 5, 4096) isEqual:a], "and change nothing");

        /* Notes and what the host hears of them. */
        q->activate(q, 48000, 1, 64);
        g_outs = 0;
        note(5, 37, true);
        block(q, x, y, 64, -1);
        CHECK(value(q, 10) == 2 && g_outs == 3 && g_out[1].p.param_id == 10 && g_out[1].p.value == 2 && g_out[1].h.time == 5, "Keep 2 from a note, and the host is told");
        note(5, 37, true);
        block(q, x, y, 64, -1);
        CHECK(value(q, 10) == 2, "the same note again changes nothing");
        midi(0, 0x91, 43, 90);
        block(q, x, y, 64, -1);
        CHECK(value(q, 10) == 0, "Live from a MIDI note");
        for (int was = 0; was < 2; was++) {
            param(0, 9, was), note(1, 42, true);
            block(q, x, y, 64, -1);
            const double held = value(q, 9);
            note(30, 42, false);
            block(q, x, y, 64, -1);
            CHECK(held == 1 && value(q, 9) == was, "Fill is on while held, then as it was: %.0f %.0f", held, value(q, 9));
        }
        param(0, 11, 3), param(0, 12, 7);
        block(q, x, y, 64, -1);
        main_thread(q);
        NSDictionary *state = [NSJSONSerialization JSONObjectWithData:save(q) options:0 error:nil];
        CHECK([state[@"knobs"][@"scale"] intValue] == 3 && [state[@"session"] length] > 0 && ![state[@"session"] isEqual:[NSJSONSerialization JSONObjectWithData:saved options:0 error:nil][@"session"]], "an automated scale reaches the phrase");
        q->deactivate(q);
        CHECK(![bounce(q, 48000, 5, 4096) isEqual:a], "and is heard");

        /* The audio thread, with everything moving, never allocates. */
        p->activate(p, 48000, 1, 256);
        player pl = {.p = p};
        pthread_t t;
        pthread_create(&t, NULL, play, &pl);
        const clap_plugin_gui_t *gui = EXT(p, clap_plugin_gui_t, CLAP_EXT_GUI);
        NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(-6000, 0, 900, 608) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        win.releasedWhenClosed = NO;
        const clap_window_t cw = {.api = CLAP_WINDOW_API_COCOA, .cocoa = (__bridge void *)win.contentView};
        CHECK(gui->is_api_supported(p, CLAP_WINDOW_API_COCOA, false) && !gui->is_api_supported(p, CLAP_WINDOW_API_COCOA, true) && !gui->create(p, "x11", false), "window kinds");
        for (int i = 0; i < 6; i++) {
            CHECK(gui->create(p, CLAP_WINDOW_API_COCOA, false) && gui->set_parent(p, &cw) && gui->show(p) && win.contentView.subviews.count == 1, "window %d", i);
            for (int k = 0; k < 20; k++) {
                [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
                main_thread(p);
            }
            uint32_t w = 700, h = 9000;
            gui->adjust_size(p, &w, &h);
            CHECK(w == 700 && h == 473 && gui->set_size(p, w, h) && win.contentView.subviews[0].frame.size.width == 700, "resizing: %u x %u", w, h);
            if (i % 2) gui->hide(p);
            gui->destroy(p);
            CHECK(win.contentView.subviews.count == 0, "closed");
        }
        uint32_t w = 0, h = 0;
        const clap_plugin_t *fresh = make();
        EXT(fresh, clap_plugin_gui_t, CLAP_EXT_GUI)->get_size(fresh, &w, &h);
        CHECK(w == 700 && h == 473, "a new window has the last one's size: %u x %u", w, h);
        fresh->destroy(fresh);
        atomic_store(&pl.stop, true);
        pthread_join(t, NULL);
        CHECK(pl.blocks > 500 && !pl.bad, "%llu blocks", pl.blocks);
        CHECK(atomic_load(&g_allocs) == 0, "%d allocations on the audio thread", atomic_load(&g_allocs));
        printf("slowest block of 256: %.2f ms of 5.33\n", (double)pl.worst / 1e6);
        p->deactivate(p);

        /* A song full of them, all on one thread. */
        enum { MANY = 16 };
        const clap_plugin_t *many[MANY];
        const uint64_t before = footprint();
        bool sound = true;
        for (int i = 0; i < MANY; i++) {
            many[i] = make();
            sound &= load(many[i], saved) && level(bounce(many[i], 48000, 1, 4096)) > 0.005; /* a bounce waits until it is ready */
            many[i]->activate(many[i], 48000, 1, 256), many[i]->start_processing(many[i]);
        }
        const uint64_t each = (footprint() - before) / MANY >> 20;
        enum { BLOCKS = 48000 * 8 / 256 };
        float ml[256], mr[256];
        const uint64_t from = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        for (int b = 0; b < BLOCKS; b++) for (int i = 0; i < MANY; i++) block(many[i], ml, mr, 256, (double)b * 256 / 48000 * 124 / 60);
        const double share = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - from) / 8e9;
        CHECK(sound && share < 0.5, "%d at once take %.0f %% of one core", MANY, 100 * share);
        printf("%d at once: %.1f %% of one core, %llu MB each\n", MANY, 100 * share, each);
        for (int i = 0; i < MANY; i++) many[i]->stop_processing(many[i]), many[i]->deactivate(many[i]), many[i]->destroy(many[i]);

        /* Going away at bad moments: the window open, a folder half read. */
        gui->create(p, CLAP_WINDOW_API_COCOA, false), gui->set_parent(p, &cw), gui->show(p);
        p->destroy(p);
        load(q, project);
        q->destroy(q);
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        CHECK(win.contentView.subviews.count == 0, "nothing is left behind");
        entry->deinit();
        [NSFileManager.defaultManager removeItemAtPath:tmp error:nil];
        printf("%d passed, %d failed\n", passes, fails);
    }
    return fails != 0;
}
