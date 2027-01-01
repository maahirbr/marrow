/* Records what the window shows, for the one on the website: phrases.js, from made-up sounds with plain names.
 * Run by site/build.sh. */
#import "marrow_window.h"
#import "sounds.h"
#import <WebKit/WebKit.h>

static void on_param(void *c, char kind, int id, double v) { (void)c, (void)kind, (void)id, (void)v; }
static void on_play(void *c, bool on) { (void)c, (void)on; }
static void on_tempo(void *c, double v) { (void)c, (void)v; }
static void on_resize(void *c, int w, int h) { (void)c, (void)w, (void)h; }
static void on_ctx(void *c) { (void)c; }
static mw_transport on_transport(void *c) { (void)c; return (mw_transport){.app = false, .host = true, .bpm = 124}; }

static WKWebView *g_web;
static void spin(double s) { [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:s]]; }
static id js(NSString *code)
{
    __block id out = nil;
    __block bool done = false;
    [g_web evaluateJavaScript:code completionHandler:^(id r, NSError *e) { (void)e; out = r, done = true; }];
    for (int i = 0; i < 500 && !done; i++) spin(0.01);
    return out;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        NSString *tmp = scratch(), *dir = [tmp stringByAppendingPathComponent:@"Samples"];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSArray<NSArray *> *names = @[ @[ @"Kick dusty", @"Kick short", @"Kick round", @"Kick tape" ], @[ @"Hat closed", @"Hat loose", @"Shaker", @"Hat tick", @"Rim" ],
                                       @[ @"Kalimba", @"Nylon pluck", @"Glass bell", @"Music box", @"Harp note", @"Mallet" ], @[ @"Choir", @"Warm pad", @"Organ hold", @"Bowed glass" ], @[ @"Sub", @"Round bass", @"Upright" ] ];
        for (int k = 0; k < 5; k++)
            for (int i = 0; i < (int)names[(NSUInteger)k].count; i++)
                put_sound(dir, [names[(NSUInteger)k][(NSUInteger)i] stringByAppendingString:@".wav"], k, k == 4 ? 43.65 * pow(2, i * 5 / 12.0) : 174.61 * pow(2, (i * 7 % 24) / 12.0),
                          (double[]){0.3, 0.15, 0.6, 1.6, 0.7}[k], 48000, 2);
        mw_core *c = mw_create(NULL, NULL);
        const mw_window_cb cb = {NULL, on_param, on_play, on_tempo, on_resize, on_ctx, on_transport, on_ctx};
        MRRW01Window *w = mw_window_create(c, &cb, NSMakeSize(MW_WIDTH, MW_HEIGHT));
        g_web = (WKWebView *)mw_window_view(w);
        mw_window_show(w, true);
        mw_open(c, @[ dir ]);
        for (int i = 0; i < 1000 && (i < 50 || mw_now(c).to_scan); i++) spin(0.02);
        mw_wait(c, 10);
        mw_set(c, MW_SCALE, 0), mw_set(c, MW_ROOT, 5), mw_set(c, MW_DENSITY, 0.55), mw_tune(c);
        NSMutableArray *views = [NSMutableArray array];
        const int grooves[] = {3, 7, 0, 5, 3, 8};
        for (int i = 0; i < 6; i++) {
            mw_set(c, MW_GROOVE, grooves[i]), mw_set(c, MW_METER, i == 3 ? 3 : 0), mw_tune(c);
            mw_do(c, i % 2 ? MW_NEW_PHRASE : MW_NEW_SOUNDS, 0, 0);
            mw_wait(c, 10);
            if (i < 3) mw_do(c, MW_KEEP, (uint64_t)i, 0), mw_wait(c, 10);
            spin(0.3);
            if (i >= 2) [views addObject:[NSString stringWithFormat:@"[%@,%@]", js(@"JSON.stringify(view)"), js(@"JSON.stringify(S)")]];
        }
        NSString *out = [NSString stringWithFormat:@"/* Made by site/build.sh. */\nconst PHRASES = [%@];\n", [views componentsJoinedByString:@",\n"]];
        const bool ok = views.count == 4 && argc > 1 && ![out containsString:@"(null)"] && ![out containsString:tmp] && [out writeToFile:@(argv[1]) atomically:YES encoding:NSUTF8StringEncoding error:nil];
        mw_window_show(w, false);
        mw_window_destroy(w);
        mw_destroy(c);
        [NSFileManager.defaultManager removeItemAtPath:tmp error:nil];
        return !ok;
    }
}
