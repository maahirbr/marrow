/* Drives the shared core the way the app and the plugin do, with an audio thread running throughout. Prints FAIL per
 * failed check and exits 1 on any. */
#import "marrow_core.h"
#import "marrow_decoder.h"
#import "sounds.h"
#include <pthread.h>
#include <stdatomic.h>

static int fails, passes;
#define CHECK(cond, ...) do { if (cond) passes++; else { fails++; printf("FAIL "); printf(__VA_ARGS__); printf("\n"); } } while (0)

extern void (*malloc_logger)(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);
/* The audio thread, while it is in a callback. */
static _Atomic(pthread_t) g_armed;
static _Atomic int g_allocs;
static void on_malloc(uint32_t t, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t d, uint32_t n)
{
    (void)t, (void)a, (void)b, (void)c, (void)d, (void)n;
    if (atomic_load(&g_armed) == pthread_self()) atomic_fetch_add(&g_allocs, 1);
}

typedef struct {
    mw_core *c;
    _Atomic bool stop;
    uint64_t blocks, bad, worst_ns;
    double energy;
} player;
static void *play(void *arg)
{
    player *p = arg;
    float l[256], r[256];
    const mw_clock clock = {.playing = true, .bpm = 124};
    mw_process(p->c, l, r, 256, &clock); /* a thread's first call may allocate */
    while (!atomic_load(&p->stop)) {
        atomic_store(&g_armed, pthread_self());
        const uint64_t t = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
        mw_process(p->c, l, r, 256, &clock);
        const uint64_t took = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - t;
        atomic_store(&g_armed, NULL);
        if (took > p->worst_ns) p->worst_ns = took;
        for (int i = 0; i < 256; i++) {
            if (!isfinite(l[i]) || fabsf(l[i]) > 1) p->bad++;
            p->energy += l[i] * l[i];
        }
        p->blocks++;
        if (p->blocks % 8 == 0) usleep(100);
    }
    return NULL;
}

static bool until(double seconds, bool (^done)(void))
{
    const uint64_t end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + (uint64_t)(seconds * 1e9);
    while (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < end) {
        if (done()) return true;
        usleep(2000);
    }
    return done();
}
static NSDictionary *view(mw_core *c)
{
    uint64_t v = 0;
    NSString *s = mw_view(c, &v);
    return s ? [NSJSONSerialization JSONObjectWithData:[s dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : nil;
}
static NSArray *layers(mw_core *c, NSUInteger slot)
{
    id s = view(c)[@"slots"][slot];
    return s == NSNull.null ? nil : s[@"layers"];
}
/* `seconds` from the start of the song, with a new engine. */
static NSData *render(mw_core *c, double rate, double seconds, uint32_t block)
{
    mw_activate(c, rate);
    NSMutableData *out = [NSMutableData dataWithLength:(NSUInteger)(rate * seconds) / block * block * 4];
    float *l = out.mutableBytes, *r = malloc(block * 4);
    for (NSUInteger at = 0; at < out.length / 4; at += block) {
        const mw_clock k = {.playing = true, .synced = true, .bpm = 124, .beats = at / rate * 124 / 60};
        mw_process(c, l + at, r, block, &k);
    }
    free(r);
    mw_deactivate(c);
    return out;
}
static double level(NSData *d)
{
    const float *x = d.bytes;
    double e = 0;
    for (NSUInteger i = 0; i < d.length / 4; i++) e += x[i] * x[i];
    return sqrt(e / MAX(1, d.length / 4));
}
static bool scanned(mw_core *c) { return mw_wait(c, 10) && mw_now(c).to_scan == 0 && layers(c, 0).count == 24; }
static _Atomic int g_changed;
static void on_changed(void *ctx) { (void)ctx; atomic_fetch_add(&g_changed, 1); }

int main(void)
{
    @autoreleasepool {
        malloc_logger = on_malloc;
        NSString *tmp = scratch(), *folder = make_folder(tmp, 70), *other = make_folder(tmp, 9);
        NSFileManager *fm = NSFileManager.defaultManager;

        /* The decoder. */
        put_sound(tmp, @"mono.wav", 4, 100, 0.5, 44100, 1);
        NSData *pcm = mw_decode([tmp stringByAppendingPathComponent:@"mono.wav"]);
        const float *x = pcm.bytes;
        CHECK(labs((long)pcm.length / 8 - 24000) < 4, "half a second is %lu frames", pcm.length / 8);
        bool twins = pcm.length > 0;
        for (NSUInteger i = 0; i < pcm.length / 8; i++) twins = twins && x[i * 2] == x[i * 2 + 1];
        CHECK(twins && level(pcm) > 0.1, "mono plays on both sides");
        put_sound(tmp, @"long.wav", 1, 0, 40, 8000, 1);
        CHECK(mw_decode([tmp stringByAppendingPathComponent:@"long.wav"]).length == 30 * 48000 * 8, "a long file is cut at 30 s");
        [[@"not a sound" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[tmp stringByAppendingPathComponent:@"bad.wav"] atomically:YES];
        CHECK(!mw_decode([tmp stringByAppendingPathComponent:@"bad.wav"]) && !mw_decode(@"/nowhere.wav"), "bad files are refused");

        /* Nothing loaded: silence, and every button is harmless. */
        mw_core *c = mw_create(on_changed, NULL);
        for (int w = MW_NEW_PHRASE; w < MW_DOS; w++) mw_do(c, w, 0, 0);
        CHECK(mw_wait(c, 5), "buttons on an empty instance");
        CHECK(level(render(c, 48000, 0.5, 256)) == 0, "an empty instance is silent");
        mw_open(c, @[ [tmp stringByAppendingPathComponent:@"nowhere"] ]);
        mw_wait(c, 5);
        CHECK([mw_message(c) isEqualToString:@"no sound files there"] && !mw_message(c), "a missing folder says so, once");
        mw_open(c, @[ [tmp stringByAppendingPathComponent:@"bad.wav"] ]);
        CHECK(until(5, ^bool { return [mw_message(c) isEqualToString:@"nothing usable in those files"]; }), "a folder of junk says so");

        /* A folder, then playing it while everything is pressed. */
        mw_open(c, @[ folder ]);
        CHECK(until(20, ^bool { return scanned(c); }), "the folder is read and a phrase made");
        CHECK([view(c)[@"samples"] intValue] > 60, "samples heard: %d of 70", [view(c)[@"samples"] intValue]);
        CHECK([layers(c, 0)[0][@"name"] containsString:@"\"q\" é"], "names survive");
        CHECK([fm fileExistsAtPath:[tmp stringByAppendingPathComponent:@"home/analysis.cache"]], "the analysis is cached");
        mw_activate(c, 48000);
        player p = {.c = c};
        pthread_t t;
        pthread_create(&t, NULL, play, &p);
        for (int i = 0; i < 120; i++) {
            const int what = (int[]){MW_NEW_PHRASE, MW_NEW_SOUNDS, MW_UNDO, MW_KEEP, MW_HOLD, MW_REDO, MW_NEW_PHRASE, MW_FORGET}[i % 8];
            if (i % 8 == 4) mw_edit_live(c), mw_do(c, MW_TRIM, (uint64_t)(i % 24), (uint64_t)(4 * (512 - i % 30))), mw_do(c, MW_REROLL, (uint64_t)(i % 24), 0);
            mw_set(c, MW_SWING, (i % 11) / 10.0), mw_do(c, MW_BEAT, (uint64_t)(i % 2), (uint64_t)i % 100);
            mw_do(c, what, (uint64_t)(i / 8 % 4), i % 16 < 8);
            mw_set(c, i % MW_SLOT, (i * 37 % 100) / 100.0);
            mw_go(c, i % 5);
            if (i % 30 == 7) mw_set(c, MW_SCALE, i % 19), mw_set(c, MW_GROOVE, i % 60 == 37 ? 8 : i % 7), mw_set(c, MW_METER, i / 30 * 2 % 6), mw_set(c, MW_RAW, i / 30 % 2), mw_tune(c);
            if (i % 6 == 1) mw_set(c, MW_JUMP_DENSITY + i / 6 % 6, i % 5 / 4.0), mw_set(c, MW_RATE, i / 6 % 3), mw_set(c, MW_SHAPE, i / 6 % 5);
            usleep(i % 4 ? 3000 : 120000);
        }
        CHECK(mw_wait(c, 20), "120 presses finish");
        usleep(100000);
        atomic_store(&p.stop, true);
        pthread_join(t, NULL);
        CHECK(p.bad == 0 && !mw_now(c).failed, "%llu bad samples", p.bad);
        CHECK(p.energy > 1, "it made sound (%.3f)", p.energy);
        CHECK(atomic_load(&g_allocs) == 0, "%d allocations on the audio thread", atomic_load(&g_allocs));
        printf("%llu blocks of 256, slowest %.3f ms of a possible 5.333\n", p.blocks, p.worst_ns / 1e6);
        mw_deactivate(c);

        /* The same project in a second instance is the same sound, at any rate, even with a cold cache. */
        mw_go(c, 0);
        for (int i = 0; i < MW_PARAMS; i++) mw_set(c, i, MW_TABLE[i].def);
        mw_set(c, MW_SCALE, 14), mw_set(c, MW_GROOVE, 3), mw_set(c, MW_METER, 3), mw_tune(c);
        mw_set(c, MW_SIZE, 0.9), mw_set(c, MW_SWING, 0.6), mw_set(c, MW_JUMP_DENSITY, 0.3), mw_set(c, MW_SHAPE, 4);
        mw_do(c, MW_FORGET, 0, 0);
        mw_do(c, MW_KEEP, 2, 0);
        mw_set(c, MW_SIZE, MW_TABLE[MW_SIZE].def), mw_set(c, MW_JUMP_DENSITY, 0);
        mw_do(c, MW_NEW_PHRASE, 0, 0);
        mw_set_extra(c, @"palette", @2);
        NSData *saved = mw_save(c);
        CHECK(layers(c, 3).count == 24 && !layers(c, 1), "keep 3 is there, keep 1 isn't");
        for (int cold = 0; cold < 2; cold++) {
            if (cold) [fm removeItemAtPath:[tmp stringByAppendingPathComponent:@"home/analysis.cache"] error:nil];
            mw_core *d = mw_create(NULL, NULL);
            CHECK(mw_load(d, saved) && mw_wait(d, 10), "a saved project loads");
            CHECK([mw_extra(d, @"palette") isEqual:@2], "the palette is saved");
            for (int slot = 0; slot < 4; slot += 3) {
                mw_go(c, slot), mw_go(d, slot);
                CHECK(mw_get(d, MW_SIZE) == (slot ? 0.9 : 0.45) && mw_get(d, MW_SWING) == 0.6 && mw_get(d, MW_GROOVE) == 3 && mw_get(d, MW_METER) == 3, "slot %d has its own knobs", slot);
                NSData *a = render(c, 48000, 4, 512), *b = render(d, 48000, 4, 512);
                CHECK([a isEqual:b] && level(a) > 0.01, "slot %d sounds the same after loading (%.3f, %.3f)", slot, level(a), level(b));
            }
            CHECK(until(20, ^bool { return scanned(d); }), "its folder is read again");
            CHECK(fabs(level(render(d, 96000, 2, 64)) / level(render(d, 44100, 2, 2048)) - 1) < 0.05, "other rates and block sizes are as loud");
            mw_destroy(d);
        }
        mw_go(c, 3);
        /* A keep from version 1.0 has ten knobs. The rest get their defaults. */
        NSMutableDictionary *older = [NSJSONSerialization JSONObjectWithData:saved options:NSJSONReadingMutableContainers error:nil];
        CHECK([older[@"kept"][3] count] == MW_KEPT && [older[@"kept"][3][10] doubleValue] == 0.3 && [older[@"kept"][3][17] intValue] == 4, "a keep has its jumps and its break shape");
        for (NSMutableArray *k in older[@"kept"]) if (k.count) [k removeObjectsInRange:NSMakeRange(10, k.count - 10)];
        mw_core *ten = mw_create(NULL, NULL);
        CHECK(mw_load(ten, [NSJSONSerialization dataWithJSONObject:older options:0 error:nil]) && mw_wait(ten, 10), "a project from 1.0 loads");
        mw_go(ten, 3);
        CHECK(mw_get(ten, MW_SIZE) == 0.9 && mw_get(ten, MW_SWING) == 0.6 && mw_get(ten, MW_JUMP_DENSITY) == 0 && mw_get(ten, MW_SHAPE) == 0, "with its own knobs and no jumps");
        mw_destroy(ten);
        mw_core *k3 = mw_create(NULL, NULL);
        mw_load(k3, mw_save(c)), mw_wait(k3, 10);
        CHECK(mw_get(k3, MW_SLOT) == 3 && mw_get(k3, MW_SIZE) == 0.9, "saved while a keep plays");
        mw_go(k3, 0);
        CHECK(mw_get(k3, MW_SIZE) == 0.45, "the live knobs are still known");
        mw_destroy(k3);
        mw_core *e = mw_create(NULL, NULL);
        CHECK(!mw_load(e, [@"{}" dataUsingEncoding:NSUTF8StringEncoding]) && !mw_load(e, [NSData data]) && !mw_load(e, [saved subdataWithRange:NSMakeRange(0, 500)]), "damaged projects are refused");
        NSMutableDictionary *odd = [NSJSONSerialization JSONObjectWithData:saved options:NSJSONReadingMutableContainers error:nil];
        odd[@"session"] = @"{\"files\":[]}", odd[@"knobs"] = @{@"density" : @"x", @"size" : @9e9}, odd[@"extra"] = @{@"folder" : @[ @3 ]};
        CHECK(mw_load(e, [NSJSONSerialization dataWithJSONObject:odd options:0 error:nil]) && mw_wait(e, 5), "odd values don't break it");
        CHECK(mw_get(e, MW_SWING) == 0 && mw_get(e, MW_GROOVE) == 0 && mw_get(e, MW_METER) == 0 && mw_get(e, MW_RAW) == 0, "a knob it doesn't know yet has its default");
        CHECK(mw_get(e, MW_SIZE) == 1 && mw_get(e, MW_DENSITY) == 0.6, "they are put in range");
        mw_destroy(e);

        /* Two keeps opened one after the other: undo brings back the knobs of each, and redo too. */
        mw_core *two = mw_create(NULL, NULL);
        mw_load(two, saved), mw_wait(two, 10);
        for (int k = 0; k < 2; k++) mw_go(two, 0), mw_set(two, MW_DENSITY, k ? 0.6 : 0.9), mw_do(two, MW_KEEP, (uint64_t)k, 0);
        mw_set(two, MW_DENSITY, 0.3);
        mw_go(two, 1), mw_edit_live(two), mw_do(two, MW_NEW_PHRASE, 0, 0);
        mw_go(two, 2), mw_edit_live(two), mw_do(two, MW_NEW_PHRASE, 0, 0), mw_wait(two, 10);
        const double back[] = {0.6, 0.9, 0.9, 0.3}, on[] = {0.9, 0.9, 0.6, 0.6};
        for (int k = 0; k < 4; k++) { mw_do(two, MW_UNDO, 0, 0); mw_wait(two, 10); CHECK(mw_get(two, MW_DENSITY) == back[k], "undo %d: %.2f", k, mw_get(two, MW_DENSITY)); }
        for (int k = 0; k < 4; k++) { mw_do(two, MW_REDO, 0, 0); mw_wait(two, 10); CHECK(mw_get(two, MW_DENSITY) == on[k], "redo %d: %.2f", k, mw_get(two, MW_DENSITY)); }

        /* A keep that is opened while it plays is heard as live within a block of being copied, not at the next bar. */
        mw_activate(two, 48000);
        mw_go(two, 1);
        float ul[256], ur[256];
        const mw_clock slow = {.playing = true, .bpm = 60};
        for (int i = 0; i < 4 * 48000 * 5 / 4 / 256; i++) mw_process(two, ul, ur, 256, &slow);
        CHECK(mw_now(two).slot == 1, "the keep plays");
        mw_edit_live(two);
        mw_process(two, ul, ur, 256, &slow);
        mw_wait(two, 10);
        for (int i = 0; i < 12; i++) mw_process(two, ul, ur, 256, &slow);
        CHECK(mw_now(two).slot == 0 && mw_get(two, MW_SLOT) == 0, "and its copy takes over at once");

        /* One sample by itself, with the song stopped. */
        const mw_clock stopped = {.bpm = 120};
        for (int i = 0; i < 1000; i++) mw_process(two, ul, ur, 256, &stopped);
        double by_itself[2] = {0};
        for (int k = 0; k < 2; k++) {
            if (k) mw_hear(two, 1);
            for (int i = 0; i < 20; i++) {
                mw_process(two, ul, ur, 256, &stopped);
                for (int j = 0; j < 256; j++) by_itself[k] = fmax(by_itself[k], fabs(ul[j]));
            }
        }
        CHECK(by_itself[0] < 0.0001 && by_itself[1] > 0.01, "a sample is heard by itself (%.4f, %.4f)", by_itself[0], by_itself[1]);
        mw_destroy(two);

        /* Exports. */
        mw_go(c, 0);
        NSString *gone_dir = nil;
        for (int kind = MW_WAV; kind <= MW_MIDI; kind++) {
            mw_export(c, kind, 2, 124);
            __block bool busy = true;
            __block NSArray<NSString *> *paths = nil;
            until(10, ^bool { paths = mw_exported(c, &busy); return !busy; });
            CHECK(paths.count == (kind == MW_STEMS ? 3u : 1u), "export %d gave %lu files", kind, paths.count);
            for (NSString *at in paths) {
                NSData *d = kind == MW_MIDI ? [NSData dataWithContentsOfFile:at] : mw_decode(at);
                CHECK(kind == MW_MIDI ? d.length > 100 && !memcmp(d.bytes, "MThd", 4) : labs((long)d.length / 8 - (long)(185806 * 14 / 16)) < 2, "%s holds %lu bytes", at.lastPathComponent.UTF8String, d.length);
            }
            if (gone_dir) CHECK(![fm fileExistsAtPath:gone_dir], "the export before is cleared away");
            gone_dir = paths.firstObject.stringByDeletingLastPathComponent;
        }

        /* A scale file, a smaller folder with a held layer, undo across it, and files that vanish. */
        NSString *scl = [tmp stringByAppendingPathComponent:@"mine.scl"];
        [@"! x\nmine\n 3\n!\n 200.0\n 3/2\n 2/1\n" writeToFile:scl atomically:YES encoding:NSUTF8StringEncoding error:nil];
        mw_open(c, @[ scl ]);
        mw_wait(c, 5);
        CHECK(mw_get(c, MW_SCALE) == 19 && [view(c)[@"slots"][0][@"cents"] count] == 3 && [view(c)[@"own"] isEqual:@"mine"], "a .scl file is used at once");
        mw_do(c, MW_UNDO, 0, 0);
        mw_wait(c, 5);
        CHECK(mw_get(c, MW_SCALE) == 14 && atomic_load(&g_changed) > 0, "undo takes the scale knob back too");
        [@"nonsense" writeToFile:scl atomically:YES encoding:NSUTF8StringEncoding error:nil];
        mw_open(c, @[ scl ]);
        mw_wait(c, 5);
        CHECK([mw_message(c) isEqualToString:@"mine.scl isn't a scale"], "a bad .scl says so");
        NSString *was = layers(c, 0)[5][@"name"];
        mw_do(c, MW_HOLD, 5, 1);
        mw_open(c, @[ other ]);
        CHECK(until(20, ^bool { return scanned(c) && [view(c)[@"samples"] intValue] < 10; }), "a second folder replaces the first");
        CHECK([layers(c, 0)[5][@"name"] isEqual:was], "the held layer stayed");
        [fm removeItemAtPath:folder error:nil];
        mw_do(c, MW_UNDO, 0, 0);
        CHECK(mw_wait(c, 10) && [mw_message(c) hasPrefix:@"can't read"], "a vanished file says so");
        int lost = 0;
        for (NSDictionary *l in layers(c, 0)) lost += [l[@"lost"] boolValue];
        CHECK(lost >= 10 && !mw_now(c).failed, "%d layers are marked as lost", lost);
        mw_set(c, MW_SLOT, 3);
        CHECK(level(render(c, 48000, 2, 512)) > 0.01, "a keep has its own copy of its sounds");
        mw_destroy(c);

        /* Until a folder's first phrase is there, the project isn't ready to be saved. */
        NSString *few = make_folder(tmp, 40);
        mw_core *f = mw_create(NULL, NULL);
        mw_open(f, @[ few ]);
        until(20, ^bool { const mw_status s = mw_now(f); return !s.busy && s.to_scan == 0; });
        NSData *first = mw_save(f);
        CHECK(layers(f, 0).count == 24 && [[[NSString alloc] initWithData:first encoding:NSUTF8StringEncoding] containsString:@"rhythm"], "ready means the phrase is there");
        const int scale = (int)mw_get(f, MW_SCALE);
        mw_do(f, MW_UNDO, 0, 0), mw_wait(f, 5);
        CHECK(layers(f, 0).count == 24 && mw_get(f, MW_SCALE) == scale, "nothing to undo to, and the scale stays");

        /* Keep right behind New Sounds keeps all of them. */
        for (int i = 0; i < 6; i++) mw_do(f, MW_NEW_SOUNDS, 0, 0);
        mw_do(f, MW_KEEP, 0, 0);
        mw_wait(f, 10);
        mw_set(f, MW_SLOT, 1);
        NSData *kept = render(f, 48000, 4, 512);
        mw_set(f, MW_SLOT, 0);
        CHECK(level(kept) > 0.01 && [kept isEqual:render(f, 48000, 4, 512)], "a keep is what was asked for");

        /* A project whose folder is away, then back somewhere else. */
        mw_set(f, MW_SLOT, 1);
        NSData *project = mw_save(f);
        NSString *elsewhere = [tmp stringByAppendingPathComponent:@"elsewhere"];
        for (int cold = 0; cold < 2; cold++) {
            [fm moveItemAtPath:few toPath:elsewhere error:nil];
            if (cold) [fm removeItemAtPath:[tmp stringByAppendingPathComponent:@"home/analysis.cache"] error:nil];
            mw_core *h = mw_create(NULL, NULL);
            mw_load(h, project), mw_wait(h, 10);
            CHECK(level(render(h, 48000, 4, 512)) < 0.001, "without its files it is silent");
            mw_open(h, @[ cold ? elsewhere : few ]);
            if (!cold) {
                mw_wait(h, 5);
                [fm moveItemAtPath:elsewhere toPath:few error:nil];
                mw_open(h, @[ few ]);
            }
            CHECK(until(20, ^bool { return scanned(h); }), "the folder is read");
            CHECK([render(h, 48000, 4, 512) isEqual:kept], "its keep is back (%s)", cold ? "elsewhere" : "the same place");
            mw_set(h, MW_SLOT, 0);
            CHECK([render(h, 48000, 4, 512) isEqual:kept], "and so is its phrase");
            mw_destroy(h);
        }
        mw_destroy(f);

        /* A project from the first version: two knobs had other names. */
        mw_core *v = mw_create(NULL, NULL);
        mw_load(v, [@"{\"marrow\":1,\"knobs\":{\"tihai\":0,\"sa\":9,\"scale\":1}}" dataUsingEncoding:NSUTF8StringEncoding]);
        mw_wait(v, 5);
        CHECK(mw_get(v, MW_FILL) == 0 && mw_get(v, MW_ROOT) == 9, "the first version's knobs are read");

        /* Steps by hand are saved. Clearing in the middle of a scan stops it, and the folder is let go. */
        mw_open(v, @[ elsewhere ]);
        until(20, ^bool { return scanned(v); });
        mw_do(v, MW_EDIT, 3, 9 + 32), mw_do(v, MW_DROP, 4, 0);
        NSData *byhand = mw_save(v);
        mw_core *u = mw_create(NULL, NULL);
        mw_load(u, byhand), mw_wait(u, 10);
        CHECK([render(u, 48000, 2, 512) isEqual:render(v, 48000, 2, 512)] && [layers(u, 0)[4][@"off"] boolValue], "edits come back with the project");
        mw_destroy(u);
        mw_open(v, @[ make_folder(tmp, 60) ]);
        mw_do(v, MW_CLEAR, 0, 0);
        mw_wait(v, 5);
        usleep(50000);
        CHECK(mw_now(v).to_scan == 0 && layers(v, 0).count == 0 && [view(v)[@"samples"] intValue] == 0 && !mw_extra(v, MWFolder), "a clear stops a scan");
        mw_open(v, @[ elsewhere ]);
        until(20, ^bool { return scanned(v); });
        NSString *many = make_folder(tmp, 300);
        mw_open(v, @[ many ]);
        until(10, ^bool { return mw_now(v).scanned > 50; });
        mw_do(v, MW_CLEAR, 0, 0);
        mw_do(v, MW_UNDO, 0, 0);
        mw_wait(v, 10);
        until(20, ^bool { return scanned(v); });
        CHECK([view(v)[@"samples"] intValue] == 300 && mw_extra(v, MWFolder), "undo reads the rest of a folder that was cleared half way: %d", [view(v)[@"samples"] intValue]);
        mw_destroy(v);

        /* An empty project keeps its scale. */
        mw_core *o = mw_create(NULL, NULL);
        mw_set(o, MW_SCALE, 7), mw_set(o, MW_ROOT, 9), mw_tune(o);
        NSData *blank = mw_save(o);
        mw_destroy(o);
        o = mw_create(NULL, NULL);
        mw_load(o, blank), mw_open(o, @[ elsewhere ]);
        until(20, ^bool { return scanned(o); });
        CHECK(mw_get(o, MW_SCALE) == 7 && mw_get(o, MW_ROOT) == 9 && [view(o)[@"slots"][0][@"root"] intValue] == 9, "a scale picked before any samples is used");
        mw_destroy(o);

        /* Closing in the middle of a scan. */
        mw_core *g = mw_create(NULL, NULL);
        mw_open(g, @[ make_folder(tmp, 60) ]);
        usleep(30000);
        mw_destroy(g);

        [fm removeItemAtPath:tmp error:nil];
        printf("%d passed, %d failed\n", passes, fails);
        return fails > 0;
    }
}
