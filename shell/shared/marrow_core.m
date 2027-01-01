#import "marrow_core.h"
#import "marrow_decoder.h"
#include "marrow_engine.h"
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>

const mw_param MW_TABLE[MW_PARAMS] = {
    [MW_DENSITY] = {"density", "Density", 1, 0.6, false},
    [MW_BREAK] = {"break", "Break", 1, 0.2, false},
    [MW_SIZE] = {"size", "Size", 1, 0.45, false},
    [MW_PITCH] = {"pitch", "Pitch", 1, 0.35, false},
    [MW_MORPH] = {"morph", "Morph", 1, 0.4, false},
    [MW_DRIFT] = {"drift", "Drift", 1, 0.2, false},
    [MW_GHOST_LEVEL] = {"ghost_level", "Pad Level", 1, 0.5, false},
    [MW_LEVEL] = {"level", "Level", 1, 0.5, false},
    [MW_GHOST] = {"ghost", "Pad", 1, 1, true},
    [MW_FILL] = {"fill", "Fill", 1, 1, true},
    [MW_SLOT] = {"slot", "Phrase", 4, 0, true},
    [MW_SCALE] = {"scale", "Scale", 19, 1, true},
    [MW_ROOT] = {"root", "Key", 11, 2, true},
    [MW_SWING] = {"swing", "Swing", 1, 0, false},
    [MW_GROOVE] = {"groove", "Groove", 8, 0, true},
    [MW_METER] = {"meter", "Time Signature", 5, 0, true},
    [MW_RAW] = {"raw", "Original Pitch", 1, 0, true},
    [MW_JUMP_DENSITY] = {"jump_density", "Density S/H", 1, 0, false},
    [MW_JUMP_BREAK] = {"jump_break", "Break S/H", 1, 0, false},
    [MW_JUMP_SIZE] = {"jump_size", "Size S/H", 1, 0, false},
    [MW_JUMP_PITCH] = {"jump_pitch", "Pitch S/H", 1, 0, false},
    [MW_JUMP_MORPH] = {"jump_morph", "Morph S/H", 1, 0, false},
    [MW_JUMP_DRIFT] = {"jump_drift", "Drift S/H", 1, 0, false},
    [MW_RATE] = {"rate", "S/H Rate", 2, 0, true},
    [MW_SHAPE] = {"shape", "Break Shape", 4, 0, true},
    [MW_DIFFERENT] = {"different", "How Different", 1, 1, false},
};
/* The knobs a keep remembers. Projects store them in this order: only append. Version 1.0 had the first ten. */
static const int KEPT[] = {MW_DENSITY, MW_BREAK, MW_SIZE, MW_PITCH, MW_MORPH, MW_DRIFT, MW_GHOST_LEVEL, MW_GHOST, MW_FILL, MW_SWING,
                           MW_JUMP_DENSITY, MW_JUMP_BREAK, MW_JUMP_SIZE, MW_JUMP_PITCH, MW_JUMP_MORPH, MW_JUMP_DRIFT, MW_RATE, MW_SHAPE};
enum { KNOBS = sizeof KEPT / sizeof *KEPT, KNOBS_1_0 = 10, KEPT_SWING = 9 };
_Static_assert(KNOBS == MW_KEPT, "the header says how many");
typedef struct { _Atomic double v[KNOBS]; _Atomic bool set; } knob_set;
enum { OWN_SCALE = 19, SCALES = 19, FIRST_LOOK = 48, LONG_LOOK = 2000 };
NSString *const MWFolder = @"folder", *const MWPattern = @"marrowpattern";
/* What the first version's projects call a knob that has another name now. */
static NSString *old_key(int id) { return id == MW_FILL ? @"tihai" : id == MW_ROOT ? @"sa" : nil; }

/* Jobs above marrow_do's. */
enum { JOB_OPEN = 100, JOB_SCAN, JOB_LOAD, JOB_EXPORT, JOB_SAVE_PATTERN, JOB_USE_PATTERN };
@interface MRRW01Job : NSObject
@property (nonatomic) int what;
@property (nonatomic) uint64_t a, b;
@property (nonatomic, strong) id thing;
@end
@implementation MRRW01Job
@end

struct mw_core {
    void (*changed)(void *);
    void *ctx;
    _Atomic double param[MW_PARAMS];
    knob_set kept[5];         /* of the live phrase while a keep's are in use, and of the four keeps */
    _Atomic int using;        /* whose knobs `param` has: 0 for the live phrase */
    _Atomic bool going, again; /* someone is changing `using`; the slot changed since */
    _Atomic uint64_t hear;     /* a layer to play by itself, from 1, + 32 * when it was asked for, or 0 */
    _Atomic uint64_t opening;  /* slot + 8 * a number: this keep plays on until the live phrase is its copy */

    /* The phrase swap: the protocol of spikes/dsp/native/swap_stress.c, with handles in place of pointers. */
    _Atomic uint64_t active, pinned[2];
    struct {
        uint64_t engine, cur, old;
        int ix, hold; /* the keep that plays on, see `opening` */
    } rt; /* the audio thread's, or the main thread's while audio is stopped */

    /* Written by the audio thread for the window. */
    _Atomic double position, bpm;
    _Atomic int slot;
    _Atomic bool failed;

    pthread_t worker;
    pthread_mutex_t lock; /* guards everything down to `extra` */
    pthread_cond_t wake, idle;
    CFMutableArrayRef jobs;
    int unheard; /* jobs asked for whose result can't be heard yet */
    bool quit, exporting;
    CFStringRef view, message;
    uint64_t version;
    CFDataRef session;
    CFArrayRef exported;
    CFMutableDictionaryRef extra;
    _Atomic int scanned, to_scan;

    /* The worker's own. */
    uint64_t s;
    uint64_t retired[8];
    int retirees;
    uint64_t scan; /* counts folders, so a scan of an earlier one stops */
    CFMutableArrayRef files;
    CFArrayRef cleared; /* the folder that was let go, until undo brings it back */
    bool cut;      /* it was let go in the middle of its scan */
    bool fresh;    /* the open folder still owes its first new sounds */
    bool gone;     /* a phrase misses a file */
    CFStringRef export_dir; /* the last export's */
    bool stale;    /* the live phrase has to be built */
    uint64_t opened; /* the last `opening` that was done */
    CFMutableDictionaryRef sets; /* the live knobs as they were left at each `marrow_opened` */
    int analysed;  /* since the cache was saved */
};

/* ---------------------------------------------------------------- the worker's tools */

NSString *mw_home(void)
{
    const char *at = getenv("MARROW_HOME"); /* tests never touch the real one */
    if (at) return @(at);
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [support stringByAppendingPathComponent:@"Marrow"];
}
static NSString *cache_path(void) { return [mw_home() stringByAppendingPathComponent:@"analysis.cache"]; }

#define BYTES(d) (const uint8_t *)(d).bytes, (size_t)(d).length
static NSData *utf8(NSString *s) { return [s dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES]; }

/* Calls one of the engine's "write as much as fits" functions with enough room. */
static NSData *take(uint64_t s, uint64_t (*fn)(uint64_t, uint8_t *, size_t))
{
    NSMutableData *d = [NSMutableData dataWithLength:1 << 16];
    uint64_t n = fn(s, d.mutableBytes, d.length);
    if (n > d.length) {
        d.length = n;
        n = fn(s, d.mutableBytes, d.length);
    }
    d.length = MIN(n, d.length);
    return d;
}

static void say(mw_core *c, NSString *what)
{
    pthread_mutex_lock(&c->lock);
    if (c->message) CFRelease(c->message);
    c->message = CFBridgingRetain([what copy]);
    pthread_mutex_unlock(&c->lock);
}

static void push(mw_core *c, int what, uint64_t a, uint64_t b, id thing)
{
    MRRW01Job *j = [[MRRW01Job alloc] init];
    j.what = what, j.a = a, j.b = b, j.thing = thing;
    pthread_mutex_lock(&c->lock);
    [(__bridge NSMutableArray *)c->jobs addObject:j];
    if (what != JOB_SCAN && what != JOB_EXPORT && what != JOB_SAVE_PATTERN) c->unheard++;
    pthread_cond_signal(&c->wake);
    pthread_mutex_unlock(&c->lock);
}

/* Frees every bank the audio thread has let go of. */
static void sweep(mw_core *c)
{
    const uint64_t a = atomic_load(&c->active), p = atomic_load(&c->pinned[0]), q = atomic_load(&c->pinned[1]);
    int kept = 0;
    for (int i = 0; i < c->retirees; i++) {
        const uint64_t b = c->retired[i];
        if (b == a || b == p || b == q) c->retired[kept++] = b;
        else marrow_bank_free(b);
    }
    c->retirees = kept;
}

static void publish(mw_core *c, uint64_t bank)
{
    const uint64_t was = atomic_exchange(&c->active, bank);
    if (was) c->retired[c->retirees++] = was; /* at most 2 stay after a sweep, so there is always room */
    sweep(c);
}

static void fill_missing(mw_core *c)
{
    uint8_t path[4096];
    uint64_t len = 0;
    int64_t i;
    while ((i = marrow_missing(c->s, path, sizeof path, &len)) >= 0) {
        @autoreleasepool {
            NSString *at = len <= sizeof path ? [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding] : nil;
            uint64_t mtime = 0, size = 0;
            NSData *pcm = at.length && mw_stat(at, &mtime, &size) ? mw_decode(at) : nil;
            if (!pcm) {
                c->gone = true;
                say(c, [NSString stringWithFormat:@"can't read %@", at.lastPathComponent ?: @"a sample"]);
            }
            marrow_fill(c->s, (uint64_t)i, mtime, size, pcm.bytes, pcm.length / sizeof(float));
            if (marrow_rt_last_trap_code()) return; /* it would be asked for for ever */
        }
    }
}

/* Makes the window's and the project's copies of what is there now. */
static void show(mw_core *c)
{
    NSData *view = take(c->s, marrow_view), *session = take(c->s, marrow_save);
    NSString *text = [[NSString alloc] initWithData:view encoding:NSUTF8StringEncoding];
    pthread_mutex_lock(&c->lock);
    if (text.length) {
        if (c->view) CFRelease(c->view);
        c->view = CFBridgingRetain(text);
        c->version++;
    }
    if (session.length) {
        if (c->session) CFRelease(c->session);
        c->session = CFBridgingRetain(session);
    }
    pthread_mutex_unlock(&c->lock);
}

static void rebuild(mw_core *c)
{
    c->stale = false;
    fill_missing(c);
    const uint64_t bank = marrow_bank(c->s);
    if (bank) publish(c, bank);
    else say(c, @"that phrase couldn't be made");
    show(c);
}

/* After the engine moved its own scale, by undo or a saved project, the knobs follow. */
static void follow_scale(mw_core *c)
{
    const uint32_t at = marrow_scale(c->s);
    const int ids[] = {MW_SCALE, MW_ROOT, MW_GROOVE, MW_METER, MW_RAW},
              now[] = {(int)(at >> 4 & 63), (int)(at & 15), (int)(at >> 10 & 63), (int)(at >> 16 & 15), (int)(at >> 20 & 1)};
    enum { N = sizeof ids / sizeof *ids };
    bool moved = false;
    for (int i = 0; i < N; i++) moved |= (int)mw_get(c, ids[i]) != now[i];
    if (!moved) return;
    for (int i = 0; i < N; i++) mw_set(c, ids[i], now[i]);
    if (c->changed) c->changed(c->ctx);
}

static void store(mw_core *c, knob_set *to)
{
    for (int i = 0; i < KNOBS; i++) atomic_store(&to->v[i], mw_get(c, KEPT[i]));
    atomic_store(&to->set, true);
}
static void use(mw_core *c, const knob_set *from) { for (int i = 0; i < KNOBS; i++) mw_set(c, KEPT[i], atomic_load(&from->v[i])); }

/* Brings the knobs of the slot that was last gone to. Whoever finds someone else at it, maybe on the audio thread, leaves
 * the work to them, so nobody waits. */
static void settle_knobs(mw_core *c)
{
    while (atomic_load(&c->again) && !atomic_exchange(&c->going, true)) {
        atomic_store(&c->again, false);
        const int slot = (int)mw_get(c, MW_SLOT), to = slot && atomic_load(&c->kept[slot].set) ? slot : 0, from = atomic_exchange(&c->using, to);
        if (to != from) {
            if (from == 0) store(c, &c->kept[0]);
            use(c, &c->kept[to]);
        }
        atomic_store(&c->going, false);
        if (to != from && c->changed) c->changed(c->ctx);
    }
}
/* Not on the audio thread, which holds it for a microsecond at most. */
static void knobs_mine(mw_core *c) { while (atomic_exchange(&c->going, true)) sched_yield(); }
static void knobs_free(mw_core *c)
{
    atomic_store(&c->going, false);
    settle_knobs(c);
}
static NSArray *live_knobs(mw_core *c)
{
    const bool away = atomic_load(&c->using) != 0;
    NSMutableArray *out = [NSMutableArray array];
    for (int i = 0; i < KNOBS; i++) [out addObject:@(away ? atomic_load(&c->kept[0].v[i]) : mw_get(c, KEPT[i]))];
    return out;
}

/* Swing comes with a pattern, and goes to the live phrase wherever the knobs are now. */
static void live_swing(mw_core *c, double v)
{
    knobs_mine(c);
    const bool away = atomic_load(&c->using) != 0;
    if (away) atomic_store(&c->kept[0].v[KEPT_SWING], v);
    else mw_set(c, MW_SWING, v);
    knobs_free(c);
    if (!away && c->changed) c->changed(c->ctx);
}

/* An undo or a redo went past the opening of a keep: the live knobs are put away, and the ones from then come back. */
static void trade_knobs(mw_core *c, uint64_t was, uint64_t now)
{
    NSMutableDictionary *sets = (__bridge NSMutableDictionary *)c->sets;
    knobs_mine(c);
    sets[@(was)] = live_knobs(c);
    NSArray *then = sets[@(now)];
    const bool away = atomic_load(&c->using) != 0;
    for (int i = 0; then && i < KNOBS; i++) {
        if (away) atomic_store(&c->kept[0].v[i], [then[(NSUInteger)i] doubleValue]);
        else mw_set(c, KEPT[i], [then[(NSUInteger)i] doubleValue]);
    }
    knobs_free(c);
    if (then && !away && c->changed) c->changed(c->ctx);
}

/* Builds what a saved project, or files that came back, left to be built. */
static void build_saved(mw_core *c)
{
    while (marrow_next_saved(c->s)) {
        fill_missing(c);
        marrow_settle(c->s);
        if (marrow_rt_last_trap_code()) break;
    }
    c->stale = true;
}

static uint64_t dice(void) { return ((uint64_t)arc4random() << 20) ^ arc4random(); }

static void save_cache(mw_core *c)
{
    if (!c->analysed) return;
    c->analysed = 0;
    [[NSFileManager defaultManager] createDirectoryAtPath:mw_home() withIntermediateDirectories:YES attributes:nil error:nil];
    marrow_save_cache(c->s, BYTES(utf8(cache_path())));
}

/* ---------------------------------------------------------------- jobs */

static void job_open(mw_core *c, NSArray<NSString *> *paths, bool restoring)
{
    if (!restoring && paths.count == 1 && [paths[0].pathExtension.lowercaseString isEqualToString:@"scl"]) {
        enum { MOST = 1 << 20 };
        uint64_t mtime, size;
        /* The size is checked before the reading, and the reading stops there too in case the file grows. */
        NSData *d = mw_stat(paths[0], &mtime, &size) && size <= MOST ? [[NSFileHandle fileHandleForReadingAtPath:paths[0]] readDataUpToLength:MOST error:nil] : nil;
        if (d.length == 0 || !marrow_load_scl(c->s, BYTES(d))) {
            say(c, [NSString stringWithFormat:@"%@ isn't a scale", paths[0].lastPathComponent]);
            return;
        }
        marrow_do(c->s, MW_DO_SCALE, OWN_SCALE, (uint64_t)mw_get(c, MW_ROOT));
        follow_scale(c);
        c->stale = true;
        return;
    }
    NSMutableArray *files = mw_sounds_in(paths);
    if (files.count == 0) {
        say(c, restoring ? @"the sample folder has moved" : @"no sound files there");
        return;
    }
    /* In a random order, so the first few already are a fair taste of a big folder. */
    for (NSUInteger i = files.count - 1; i > 0; i--) [files exchangeObjectAtIndex:i withObjectAtIndex:arc4random_uniform((uint32_t)i + 1)];
    marrow_close_folder(c->s);
    if (c->cleared) CFRelease(c->cleared);
    c->cleared = NULL;
    if (c->files) CFRelease(c->files);
    c->files = (CFMutableArrayRef)CFBridgingRetain(files);
    c->fresh = !restoring;
    c->scan++;
    atomic_store(&c->scanned, 0);
    atomic_store(&c->to_scan, (int)files.count);
    pthread_mutex_lock(&c->lock);
    ((__bridge NSMutableDictionary *)c->extra)[MWFolder] = paths;
    pthread_mutex_unlock(&c->lock);
    push(c, JOB_SCAN, c->scan, 0, nil);
}

/* One file, then back of the queue, so a button never waits for more than that. */
static void job_scan(mw_core *c, uint64_t scan)
{
    if (scan != c->scan) return;
    NSMutableArray<NSString *> *files = (__bridge NSMutableArray *)c->files;
    const uint64_t until = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 20000000;
    do {
        @autoreleasepool {
            NSString *path = files.lastObject;
            [files removeLastObject];
            NSData *at = utf8(path), *name = utf8(path.lastPathComponent.stringByDeletingPathExtension);
            uint64_t mtime, size;
            if (mw_stat(path, &mtime, &size) && !marrow_know(c->s, BYTES(name), BYTES(at), mtime, size)) {
                NSData *pcm = mw_decode(path);
                if (pcm) c->analysed += marrow_add(c->s, BYTES(name), BYTES(at), mtime, size, pcm.bytes, pcm.length / sizeof(float));
            }
            atomic_fetch_add(&c->scanned, 1);
        }
    } while (files.count && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < until);
    const bool done = files.count == 0;
    /* Someone who opens a folder while files are missing may be bringing them back: then their phrase returns instead
     * of a new one. */
    if (done && marrow_mend(c->s)) {
        c->fresh = c->gone = false;
        build_saved(c);
    }
    if (c->fresh && (done || atomic_load(&c->scanned) >= (c->gone ? LONG_LOOK : FIRST_LOOK))) {
        c->fresh = c->gone = false;
        if (marrow_do(c->s, MW_NEW_SOUNDS, dice(), 0)) {
            mw_go(c, 0);
            c->stale = true;
        } else {
            say(c, @"nothing usable in those files");
        }
        if (c->changed) c->changed(c->ctx);
    }
    if (done || c->analysed >= 500) save_cache(c);
    if (done) {
        atomic_store(&c->to_scan, 0);
        atomic_store(&c->scanned, 0);
        if (!c->stale) show(c); /* the count of samples */
    } else {
        push(c, JOB_SCAN, scan, 0, nil);
    }
}

/* The folder goes and comes back with its samples. */
static void follow_clear(mw_core *c, bool had)
{
    const bool has = marrow_samples(c->s) > 0;
    NSArray *again = nil;
    pthread_mutex_lock(&c->lock);
    NSMutableDictionary *extra = (__bridge NSMutableDictionary *)c->extra;
    if (had && !has && extra[MWFolder]) {
        if (c->cleared) CFRelease(c->cleared);
        c->cleared = CFBridgingRetain(extra[MWFolder]);
        [extra removeObjectForKey:MWFolder];
    } else if (!had && has && c->cleared) {
        extra[MWFolder] = CFBridgingRelease(c->cleared);
        c->cleared = NULL;
        if (c->cut) again = extra[MWFolder];
    }
    pthread_mutex_unlock(&c->lock);
    if (again) push(c, JOB_OPEN, 1, 0, again); /* the rest of it is still to be read */
}

static void stop_scan(mw_core *c)
{
    c->scan++;
    c->fresh = false;
    atomic_store(&c->to_scan, 0);
    atomic_store(&c->scanned, 0);
}

static void job_save_pattern(mw_core *c, int slot, NSString *path, double swing)
{
    NSMutableData *d = [NSMutableData dataWithLength:1 << 16];
    const uint64_t n = marrow_pattern(c->s, (uint32_t)slot, d.mutableBytes, d.length);
    NSDictionary *rhythm = n && n <= d.length ? [NSJSONSerialization JSONObjectWithData:[d subdataWithRange:NSMakeRange(0, n)] options:0 error:nil] : nil;
    NSData *file = rhythm ? [NSJSONSerialization dataWithJSONObject:@{@"marrow" : @"pattern", @"version" : @1, @"swing" : @(swing), @"rhythm" : rhythm} options:NSJSONWritingSortedKeys error:nil] : nil;
    const bool ok = [file writeToFile:path atomically:YES];
    say(c, ok ? [NSString stringWithFormat:@"Saved %@", path.lastPathComponent.stringByDeletingPathExtension] : @"the pattern couldn't be saved");
}

static void job_load(mw_core *c, NSData *session)
{
    if (!marrow_restore(c->s, BYTES(session))) {
        say(c, @"the saved project is damaged");
        return;
    }
    build_saved(c);
    follow_scale(c);
}

static marrow_Knobs knobs(const mw_core *c)
{
#define K(id) (float)atomic_load_explicit(&c->param[id], memory_order_relaxed)
    return (marrow_Knobs){
        .density = K(MW_DENSITY), .gap = K(MW_BREAK), .size = K(MW_SIZE), .spread = K(MW_PITCH), .morph = K(MW_MORPH),
        .drift = K(MW_DRIFT), .ghost_level = K(MW_GHOST_LEVEL), .swing = K(MW_SWING), .gain = 2 * K(MW_LEVEL),
        .ghost = K(MW_GHOST) >= 0.5f, .fill = K(MW_FILL) >= 0.5f, .slot = (uint32_t)(K(MW_SLOT) + 0.5f),
        .jump_density = K(MW_JUMP_DENSITY), .jump_gap = K(MW_JUMP_BREAK), .jump_size = K(MW_JUMP_SIZE), .jump_spread = K(MW_JUMP_PITCH),
        .jump_morph = K(MW_JUMP_MORPH), .jump_drift = K(MW_JUMP_DRIFT), .rate = (uint32_t)(K(MW_RATE) + 0.5f), .shape = (uint32_t)(K(MW_SHAPE) + 0.5f),
    };
#undef K
}

static void forget_export(mw_core *c)
{
    if (!c->export_dir) return;
    [NSFileManager.defaultManager removeItemAtPath:(__bridge NSString *)c->export_dir error:nil];
    CFRelease(c->export_dir);
    c->export_dir = NULL;
}

static void job_export(mw_core *c, int kind, int bars, double bpm)
{
    forget_export(c);
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"marrow-export/%@", NSUUID.UUID.UUIDString]];
    NSMutableArray *paths = nil;
    c->export_dir = CFBridgingRetain(dir);
    if ([[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) {
        marrow_Knobs k = knobs(c);
        k.bpm = bpm;
        char scale[128], root[8];
        mw_text(c, MW_SCALE, mw_get(c, MW_SCALE), scale, sizeof scale);
        mw_text(c, MW_ROOT, mw_get(c, MW_ROOT), root, sizeof root);
        /* A number of its own, so files from two drags never share a name. */
        NSString *name = [NSString stringWithFormat:@"marrow %s %s %.0fbpm %04x", root, scale, k.bpm, arc4random() & 0xffff];
        uint8_t out[8192];
        const uint64_t n = marrow_export(c->s, (uint32_t)kind, &k, (uint32_t)bars, BYTES(utf8(dir)), BYTES(utf8(name)), out, sizeof out);
        if (n > 0 && n <= sizeof out) {
            NSString *lines = [[NSString alloc] initWithBytes:out length:n encoding:NSUTF8StringEncoding];
            paths = [[lines componentsSeparatedByString:@"\n"] mutableCopy];
            [paths removeObject:@""];
        }
    }
    if (!paths.count) say(c, @"the export failed");
    pthread_mutex_lock(&c->lock);
    if (c->exported) CFRelease(c->exported);
    c->exported = paths.count ? CFBridgingRetain(paths) : NULL;
    c->exporting = false;
    pthread_mutex_unlock(&c->lock);
}

static void *work(void *arg)
{
    mw_core *c = arg;
    pthread_setname_np("marrow worker");
    marrow_rt_thread_enter();
    @autoreleasepool {
        c->s = marrow_new(BYTES(utf8(cache_path())));
        marrow_do(c->s, MW_DO_SCALE, (uint64_t)mw_get(c, MW_SCALE), (uint64_t)mw_get(c, MW_ROOT)); /* they always agree */
        marrow_do(c->s, MW_DO_GROOVE, (uint64_t)mw_get(c, MW_GROOVE), 0);
        marrow_do(c->s, MW_DO_METER, (uint64_t)mw_get(c, MW_METER), 0);
        marrow_do(c->s, MW_DO_RAW, (uint64_t)mw_get(c, MW_RAW), 0);
        show(c);
    }
    int done = 0; /* jobs taken whose result can't be heard yet */
    for (;;) {
        @autoreleasepool {
            NSMutableArray<MRRW01Job *> *jobs = (__bridge NSMutableArray *)c->jobs;
            pthread_mutex_lock(&c->lock);
            if (!c->stale && !c->fresh) { /* a folder is only heard with its first phrase */
                c->unheard -= done;
                done = 0;
                if (c->unheard == 0) pthread_cond_broadcast(&c->idle);
            }
            bool late = false;
            while (!c->quit && !jobs.count && !late) {
                if (c->retirees == 0) {
                    pthread_cond_wait(&c->wake, &c->lock);
                    continue;
                }
                /* The audio thread still had a bank: look again in a second. */
                const struct timespec second = {1, 0};
                late = pthread_cond_timedwait_relative_np(&c->wake, &c->lock, &second) != 0;
            }
            const bool quit = c->quit;
            MRRW01Job *j = quit ? nil : jobs.firstObject;
            if (j) [jobs removeObjectAtIndex:0];
            pthread_mutex_unlock(&c->lock);
            if (quit) break;
            if (!j) {
                sweep(c);
                continue;
            }

            const int what = j.what;
            if (what == JOB_SCAN) {
                job_scan(c, j.a);
            } else if (what == JOB_SAVE_PATTERN) {
                job_save_pattern(c, (int)j.a, j.thing, (double)j.b / 1000);
            } else if (what == JOB_EXPORT) {
                if (c->stale) rebuild(c);
                job_export(c, (int)j.a, (int)j.b, [j.thing doubleValue]);
            } else {
                done++;
                if (what == MW_KEEP && c->stale) fill_missing(c); /* it keeps what was asked for, not what was built */
                const bool had = marrow_samples(c->s) > 0;
                if (what == MW_CLEAR) c->cut = atomic_load(&c->to_scan) > 0, stop_scan(c);
                if (what == JOB_OPEN) job_open(c, j.thing, j.a != 0);
                else if (what == JOB_LOAD) job_load(c, j.thing);
                else if (what == JOB_USE_PATTERN) {
                    if (marrow_use_pattern(c->s, BYTES((NSData *)j.thing))) {
                        c->stale = true;
                        if (j.a) live_swing(c, (double)j.b / 1000);
                    }
                    else say(c, marrow_samples(c->s) ? @"that pattern can't be read" : @"choose some samples first");
                    follow_scale(c);
                }
                else {
                    const uint64_t was = marrow_opened(c->s);
                    const uint32_t did = marrow_do(c->s, (uint32_t)what, j.a, j.b);
                    const uint64_t now = marrow_opened(c->s);
                    if (what == MW_OPEN_KEEP) c->opened = j.b;
                    if (now != was && what == MW_OPEN_KEEP) ((__bridge NSMutableDictionary *)c->sets)[@(was)] = j.thing;
                    else if (now != was) trade_knobs(c, was, now);
                    if (did && what == MW_HOLD) show(c);
                    else if (did) c->stale = true;
                }
                /* After all but a plain mw_tune, whose next one may already be on its way with newer knobs. */
                if (what == MW_UNDO || what == MW_REDO || what == MW_OPEN_KEEP || [j.thing isEqual:@YES]) follow_scale(c);
                if (what == MW_UNDO || what == MW_REDO || what == MW_CLEAR) follow_clear(c, had || what == MW_CLEAR);
            }
            /* Ten presses in a row build one phrase, the last. */
            bool more = false;
            pthread_mutex_lock(&c->lock);
            for (MRRW01Job *k in jobs) more |= k.what != JOB_SCAN;
            pthread_mutex_unlock(&c->lock);
            if (c->stale && !more) rebuild(c);
            if (!c->stale && c->opened) {
                atomic_compare_exchange_strong(&c->opening, &c->opened, 0);
                c->opened = 0;
            }
        }
    }
    @autoreleasepool {
        save_cache(c);
        forget_export(c);
    }
    marrow_free(c->s);
    marrow_rt_thread_leave();
    return NULL;
}

/* ---------------------------------------------------------------- main */

mw_core *mw_create(void (*changed)(void *), void *ctx)
{
    mw_core *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->changed = changed;
    c->ctx = ctx;
    for (int i = 0; i < MW_PARAMS; i++) atomic_store(&c->param[i], MW_TABLE[i].def);
    atomic_store(&c->position, -1);
    atomic_store(&c->bpm, 120);
    c->jobs = (CFMutableArrayRef)CFBridgingRetain([NSMutableArray array]);
    c->extra = (CFMutableDictionaryRef)CFBridgingRetain([NSMutableDictionary dictionary]);
    c->sets = (CFMutableDictionaryRef)CFBridgingRetain([NSMutableDictionary dictionary]);
    pthread_mutex_init(&c->lock, NULL);
    pthread_cond_init(&c->wake, NULL);
    pthread_cond_init(&c->idle, NULL);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 8 << 20);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);
    const bool ok = pthread_create(&c->worker, &attr, work, c) == 0;
    pthread_attr_destroy(&attr);
    if (!ok) {
        CFRelease(c->jobs), CFRelease(c->extra), CFRelease(c->sets);
        free(c);
        return NULL;
    }
    return c;
}

void mw_destroy(mw_core *c)
{
    if (!c) return;
    pthread_mutex_lock(&c->lock);
    c->quit = true;
    pthread_cond_signal(&c->wake);
    pthread_mutex_unlock(&c->lock);
    pthread_join(c->worker, NULL);
    mw_deactivate(c);
    const uint64_t last = atomic_exchange(&c->active, 0);
    if (last) c->retired[c->retirees++] = last;
    sweep(c);
    CFTypeRef held[] = {c->jobs, c->view, c->message, c->session, c->exported, c->extra, c->files, c->cleared, c->sets};
    for (size_t i = 0; i < sizeof held / sizeof *held; i++) if (held[i]) CFRelease(held[i]);
    pthread_mutex_destroy(&c->lock);
    pthread_cond_destroy(&c->wake);
    pthread_cond_destroy(&c->idle);
    free(c);
}

bool mw_activate(mw_core *c, double rate)
{
    mw_deactivate(c);
    c->rt.engine = marrow_engine_new(rate);
    atomic_store(&c->failed, c->rt.engine == 0);
    return c->rt.engine != 0;
}

void mw_deactivate(mw_core *c)
{
    if (c->rt.engine) marrow_engine_free(c->rt.engine);
    c->rt.engine = c->rt.cur = c->rt.old = 0;
    c->rt.ix = c->rt.hold = 0;
    atomic_store(&c->pinned[0], 0);
    atomic_store(&c->pinned[1], 0);
    atomic_store(&c->position, -1);
}

double mw_get(const mw_core *c, int id) { return id >= 0 && id < MW_PARAMS ? atomic_load_explicit(&c->param[id], memory_order_relaxed) : 0; }

void mw_set(mw_core *c, int id, double v)
{
    if (id < 0 || id >= MW_PARAMS || !isfinite(v)) return;
    v = fmin(fmax(v, 0), MW_TABLE[id].max);
    atomic_store_explicit(&c->param[id], MW_TABLE[id].stepped ? round(v) : v, memory_order_relaxed);
}

bool mw_tunes(int id) { return id == MW_SCALE || id == MW_ROOT || id == MW_GROOVE || id == MW_METER || id == MW_RAW; }
void mw_tune(mw_core *c)
{
    push(c, MW_DO_SCALE, (uint64_t)mw_get(c, MW_SCALE), (uint64_t)mw_get(c, MW_ROOT), nil);
    push(c, MW_DO_GROOVE, (uint64_t)mw_get(c, MW_GROOVE), 0, nil);
    push(c, MW_DO_METER, (uint64_t)mw_get(c, MW_METER), 0, nil);
    push(c, MW_DO_RAW, (uint64_t)mw_get(c, MW_RAW), 0, nil);
}
void mw_tune_one(mw_core *c, int id, double v)
{
    mw_set(c, id, v);
    const uint64_t to = (uint64_t)mw_get(c, id);
    if (id == MW_GROOVE || id == MW_METER || id == MW_RAW) push(c, id == MW_GROOVE ? MW_DO_GROOVE : id == MW_METER ? MW_DO_METER : MW_DO_RAW, to, 0, @YES);
    else push(c, MW_DO_SCALE, id == MW_SCALE ? to : 31, id == MW_ROOT ? to : 15, @YES);
}

void mw_go(mw_core *c, int slot)
{
    if (slot < 0 || slot > 4) return;
    /* The slot first. The engine holds on to the knobs of the block before until the bar line. */
    mw_set(c, MW_SLOT, slot);
    atomic_store(&c->again, true);
    settle_knobs(c);
}

static uint64_t now_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000; }
void mw_hear(mw_core *c, int layer) { if (layer >= 0 && layer < 24) atomic_store(&c->hear, now_ms() * 32 + (uint64_t)layer + 1); }

bool mw_edit_live(mw_core *c)
{
    static _Atomic uint64_t count;
    knobs_mine(c);
    const int slot = (int)mw_get(c, MW_SLOT);
    if (slot) {
        const uint64_t mark = (atomic_fetch_add(&count, 1) + 1) * 8 + (uint64_t)slot;
        NSArray *before = live_knobs(c);
        atomic_store(&c->using, 0);
        atomic_store(&c->opening, mark);
        atomic_store(&c->param[MW_SLOT], 0);
        push(c, MW_OPEN_KEEP, (uint64_t)slot - 1, mark, before);
    }
    knobs_free(c);
    return slot != 0;
}

int mw_slot_knobs(mw_core *c, int slot, double out[MW_KEPT])
{
    if (slot < 0 || slot > 4) return 0;
    const bool now = atomic_load(&c->using) == slot;
    if (!now && !atomic_load(&c->kept[slot].set)) return 0;
    for (int i = 0; i < KNOBS; i++) out[i] = now && slot == 0 ? mw_get(c, KEPT[i]) : atomic_load(&c->kept[slot].v[i]);
    return KNOBS;
}

void mw_text(const mw_core *c, int id, double v, char *out, size_t cap)
{
    static const char *const NOTES[] = {"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"};
    static const char *const BARS[] = {"4/4", "3/4", "5/4", "7/8", "9/8", "11/8"};
    static const char *const RATES[] = {"Each hit", "Each beat", "Each bar"}, *const SHAPES[] = {"Hole", "Every other hit", "Hats stay", "Last beat", "Another each bar"};
    static NSArray<NSString *> *scales, *grooves;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        uint8_t names[1024];
        const uint64_t n = marrow_scales(names, sizeof names);
        scales = [[[NSString alloc] initWithBytes:names length:MIN(n, sizeof names) encoding:NSUTF8StringEncoding] componentsSeparatedByString:@"\n"];
        const uint64_t g = marrow_grooves(names, sizeof names);
        grooves = [[[NSString alloc] initWithBytes:names length:MIN(g, sizeof names) encoding:NSUTF8StringEncoding] componentsSeparatedByString:@"\n"];
    });
    const int n = (int)lround(v);
    if (id == MW_SCALE && n == OWN_SCALE) snprintf(out, cap, "Own scale");
    else if (id == MW_SCALE) snprintf(out, cap, "%s", n >= 0 && n < SCALES && n < (int)scales.count ? scales[(NSUInteger)n].UTF8String : "");
    else if (id == MW_GROOVE) snprintf(out, cap, "%s", n >= 0 && n < (int)grooves.count ? grooves[(NSUInteger)n].UTF8String : "");
    else if (id == MW_METER) snprintf(out, cap, "%s", n >= 0 && n < 6 ? BARS[n] : "");
    else if (id == MW_RATE) snprintf(out, cap, "%s", n >= 0 && n < 3 ? RATES[n] : "");
    else if (id == MW_SHAPE) snprintf(out, cap, "%s", n >= 0 && n < 5 ? SHAPES[n] : "");
    else if (id == MW_ROOT) snprintf(out, cap, "%s", NOTES[((n % 12) + 12) % 12]);
    else if (id == MW_SLOT) n ? snprintf(out, cap, "Keep %d", n) : snprintf(out, cap, "Live");
    else if (id == MW_GHOST || id == MW_FILL || id == MW_RAW) snprintf(out, cap, n ? "On" : "Off");
    else if (id == MW_LEVEL) v > 0 ? snprintf(out, cap, "%+.1f dB", 20 * log10(2 * v)) : snprintf(out, cap, "-inf dB");
    else snprintf(out, cap, "%.0f %%", v * 100);
    (void)c;
}

void mw_do(mw_core *c, int what, uint64_t a, uint64_t b)
{
    if (what < MW_NEW_PHRASE || what >= MW_DOS) return;
    if (what == MW_NEW_PHRASE) b = 100 - (uint64_t)lround(100 * mw_get(c, MW_DIFFERENT)); /* how much stays */
    if (what == MW_KEEP && a < 4) store(c, &c->kept[a + 1]);
    if (what == MW_FORGET && a < 4) atomic_store(&c->kept[a + 1].set, false);
    push(c, what, what == MW_NEW_PHRASE || what == MW_NEW_SOUNDS ? dice() : a, what == MW_REROLL || (what == MW_BEAT && a == 0) ? dice() : b, nil);
}

NSString *mw_patterns(void) { return [mw_home() stringByAppendingPathComponent:@"patterns"]; }
void mw_save_pattern(mw_core *c, NSString *path) { push(c, JOB_SAVE_PATTERN, (uint64_t)mw_get(c, MW_SLOT), (uint64_t)lround(1000 * mw_get(c, MW_SWING)), [path copy]); }
bool mw_use_pattern(mw_core *c, NSString *path)
{
    enum { MOST = 1 << 20 };
    uint64_t mtime, size;
    NSData *d = mw_stat(path, &mtime, &size) && size <= MOST ? [[NSFileHandle fileHandleForReadingAtPath:path] readDataUpToLength:MOST error:nil] : nil;
    NSDictionary *p = d.length ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (![p isKindOfClass:NSDictionary.class] || ![p[@"marrow"] isEqual:@"pattern"] || ![p[@"rhythm"] isKindOfClass:NSDictionary.class]) return false;
    if (![NSJSONSerialization isValidJSONObject:p]) return false; /* a number too big for a double is read, but can't be written */
    const bool swings = [p[@"swing"] isKindOfClass:NSNumber.class];
    push(c, JOB_USE_PATTERN, swings, swings ? (uint64_t)lround(1000 * fmin(1, fmax(0, [p[@"swing"] doubleValue]))) : 0, [NSJSONSerialization dataWithJSONObject:p[@"rhythm"] options:0 error:nil]);
    return true;
}

void mw_open(mw_core *c, NSArray<NSString *> *paths) { if (paths.count) push(c, JOB_OPEN, 0, 0, [paths copy]); }

void mw_export(mw_core *c, int kind, int bars, double bpm)
{
    pthread_mutex_lock(&c->lock);
    c->exporting = true;
    pthread_mutex_unlock(&c->lock);
    push(c, JOB_EXPORT, (uint64_t)kind, (uint64_t)bars, @(bpm));
}

NSArray<NSString *> *mw_exported(mw_core *c, bool *busy)
{
    pthread_mutex_lock(&c->lock);
    *busy = c->exporting;
    NSArray *out = c->exporting ? nil : (__bridge NSArray *)c->exported;
    pthread_mutex_unlock(&c->lock);
    return out;
}

bool mw_wait(mw_core *c, double seconds)
{
    struct timespec left = {(time_t)seconds, (long)(fmod(seconds, 1) * 1e9)};
    pthread_mutex_lock(&c->lock);
    while (c->unheard > 0 && pthread_cond_timedwait_relative_np(&c->idle, &c->lock, &left) == 0) {}
    const bool ok = c->unheard == 0;
    pthread_mutex_unlock(&c->lock);
    return ok;
}

NSData *mw_save(mw_core *c)
{
    mw_wait(c, 5);
    NSMutableDictionary *knobs = [NSMutableDictionary dictionary];
    for (int i = 0; i < MW_PARAMS; i++) knobs[@(MW_TABLE[i].key)] = @(mw_get(c, i));
    NSMutableArray *kept = [NSMutableArray array];
    for (int s = 0; s < 5; s++) {
        double v[MW_KEPT];
        NSMutableArray *k = [NSMutableArray array];
        for (int i = 0, n = mw_slot_knobs(c, s, v); i < n; i++) [k addObject:@(v[i])];
        [kept addObject:k];
    }
    pthread_mutex_lock(&c->lock);
    NSMutableDictionary *d = [@{@"kept" : kept, @"marrow" : @1, @"knobs" : knobs, @"extra" : [(__bridge NSDictionary *)c->extra copy]} mutableCopy];
    if (c->session) d[@"session"] = [[NSString alloc] initWithData:(__bridge NSData *)c->session encoding:NSUTF8StringEncoding];
    pthread_mutex_unlock(&c->lock);
    return [NSJSONSerialization dataWithJSONObject:d options:NSJSONWritingSortedKeys error:nil];
}

bool mw_load(mw_core *c, NSData *data)
{
    NSDictionary *d = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![d isKindOfClass:NSDictionary.class] || ![d[@"marrow"] isKindOfClass:NSNumber.class]) return false;
    NSDictionary *knobs = d[@"knobs"], *extra = d[@"extra"];
    NSString *session = d[@"session"];
    knobs_mine(c);
    for (int i = 0; i < MW_PARAMS; i++) {
        id v = [knobs isKindOfClass:NSDictionary.class] ? knobs[@(MW_TABLE[i].key)] ?: (old_key(i) ? knobs[old_key(i)] : nil) : nil;
        /* A knob the project doesn't know yet gets its default. */
        mw_set(c, i, [v isKindOfClass:NSNumber.class] ? [v doubleValue] : MW_TABLE[i].def);
    }
    NSArray *kept = [d[@"kept"] isKindOfClass:NSArray.class] ? d[@"kept"] : @[];
    for (NSUInteger s = 0; s < 5; s++) {
        NSArray *k = s < kept.count && [kept[s] isKindOfClass:NSArray.class] ? kept[s] : @[];
        const NSUInteger has = MIN(k.count, (NSUInteger)KNOBS);
        bool whole = has >= KNOBS_1_0;
        for (NSUInteger i = 0; whole && i < has; i++) whole = [k[i] isKindOfClass:NSNumber.class] && isfinite([k[i] doubleValue]);
        for (NSUInteger i = 0; whole && i < KNOBS; i++) atomic_store(&c->kept[s].v[i], i < has ? [k[i] doubleValue] : MW_TABLE[KEPT[i]].def);
        atomic_store(&c->kept[s].set, whole);
    }
    const int slot = (int)mw_get(c, MW_SLOT);
    atomic_store(&c->using, atomic_load(&c->kept[0].set) && atomic_load(&c->kept[slot].set) ? slot : 0);
    knobs_free(c);
    if (![extra isKindOfClass:NSDictionary.class]) extra = @{};
    pthread_mutex_lock(&c->lock);
    [(__bridge NSMutableDictionary *)c->extra setDictionary:extra];
    pthread_mutex_unlock(&c->lock);
    if ([session isKindOfClass:NSString.class]) push(c, JOB_LOAD, 0, 0, utf8(session));
    else mw_tune(c);
    NSArray *folder = extra[MWFolder];
    bool paths = [folder isKindOfClass:NSArray.class] && folder.count;
    if (paths) for (id p in folder) paths = paths && [p isKindOfClass:NSString.class];
    if (paths) push(c, JOB_OPEN, 1, 0, folder);
    return true;
}

id mw_extra(mw_core *c, NSString *key)
{
    pthread_mutex_lock(&c->lock);
    id v = ((__bridge NSDictionary *)c->extra)[key];
    pthread_mutex_unlock(&c->lock);
    return v;
}

void mw_set_extra(mw_core *c, NSString *key, id value)
{
    pthread_mutex_lock(&c->lock);
    ((__bridge NSMutableDictionary *)c->extra)[key] = value;
    pthread_mutex_unlock(&c->lock);
}

NSString *mw_view(mw_core *c, uint64_t *version)
{
    pthread_mutex_lock(&c->lock);
    NSString *out = c->version > *version ? (__bridge NSString *)c->view : nil;
    *version = c->version;
    pthread_mutex_unlock(&c->lock);
    return out;
}

NSString *mw_message(mw_core *c)
{
    pthread_mutex_lock(&c->lock);
    NSString *out = CFBridgingRelease(c->message);
    c->message = NULL;
    pthread_mutex_unlock(&c->lock);
    return out;
}

mw_status mw_now(mw_core *c)
{
    pthread_mutex_lock(&c->lock);
    const bool busy = c->unheard > 0;
    pthread_mutex_unlock(&c->lock);
    return (mw_status){
        .position = atomic_load(&c->position), .slot = atomic_load(&c->slot), .bpm = atomic_load(&c->bpm),
        .scanned = atomic_load(&c->scanned), .to_scan = atomic_load(&c->to_scan), .busy = busy, .failed = atomic_load(&c->failed),
    };
}

/* ---------------------------------------------------------------- audio */

void mw_process(mw_core *c, float *l, float *r, uint32_t frames, const mw_clock *clock)
{
    if (!frames) return;
    bool adopt = false;
    /* Before the bank: once `opening` is over, the newest bank has the copy. */
    const int want = (int)atomic_load(&c->param[MW_SLOT]), opening = (int)(atomic_load(&c->opening) % 8);
    if (!c->rt.old && atomic_load_explicit(&c->active, memory_order_acquire) != c->rt.cur) {
        const int slot = c->rt.ix ^ 1;
        uint64_t got = 0;
        for (int t = 0; t < 2 && !got; t++) {
            const uint64_t b = atomic_load(&c->active);
            atomic_store(&c->pinned[slot], b);
            if (atomic_load(&c->active) == b) got = b;
        }
        if (got && got != c->rt.cur) {
            c->rt.old = c->rt.cur;
            c->rt.cur = got;
            c->rt.ix = slot;
            adopt = c->rt.old != 0;
        } else {
            atomic_store(&c->pinned[slot], 0); /* never read, so try again next block */
        }
    }
    atomic_store_explicit(&c->bpm, clock->bpm, memory_order_relaxed);
    if (c->rt.cur && c->rt.engine) {
        marrow_Knobs k = knobs(c);
        if (want || opening) c->rt.hold = want ? 0 : opening;
        else if (c->rt.hold && atomic_load(&c->active) == c->rt.cur) c->rt.hold = 0, k.at_once = true;
        k.slot = (uint32_t)(c->rt.hold ? c->rt.hold : want);
        /* A host may have been asleep: nothing sounds long after the click. */
        const uint64_t hear = atomic_exchange(&c->hear, 0);
        if (hear && now_ms() - hear / 32 < 2000) k.hear = hear % 32;
        k.playing = clock->playing;
        k.synced = clock->synced;
        k.bpm = clock->bpm;
        k.beats = clock->beats;
        marrow_Heard heard = {0};
        if (marrow_render(c->rt.engine, c->rt.cur, c->rt.old, adopt, &k, l, frames, r, frames, &heard)) {
            if (c->rt.old && !heard.fading) {
                c->rt.old = 0;
                atomic_store(&c->pinned[c->rt.ix ^ 1], 0);
            }
            atomic_store_explicit(&c->failed, false, memory_order_relaxed);
            atomic_store_explicit(&c->slot, (int)heard.slot, memory_order_relaxed);
            atomic_store_explicit(&c->position, clock->playing ? heard.position : -1, memory_order_relaxed);
            return;
        }
        atomic_store_explicit(&c->failed, true, memory_order_relaxed);
    }
    memset(l, 0, frames * sizeof *l);
    memset(r, 0, frames * sizeof *r);
    atomic_store_explicit(&c->position, -1, memory_order_relaxed);
}
