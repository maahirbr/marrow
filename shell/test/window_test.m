/* Drives the real window the way a hand does: mouse events in, and what the core and the page say out. The window sits
 * outside the screen, so nothing is seen. With a path as argument it also writes a picture of itself there. */
#import "marrow_window.h"
#import "sounds.h"
#include <sys/stat.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>

static int fails, passes;
#define CHECK(cond, ...) do { if (cond) passes++; else { fails++; printf("FAIL "); printf(__VA_ARGS__); printf("\n"); } } while (0)

static bool g_play;
static double g_bpm = 120;
static int g_begins, g_ends, g_values, g_w, g_h, g_edits;
static void on_param(void *c, char kind, int id, double v) { (void)c, (void)id, (void)v; *(kind == 'b' ? &g_begins : kind == 'e' ? &g_ends : &g_values) += 1; }
static void on_play(void *c, bool on) { (void)c; g_play = on; }
static void on_tempo(void *c, double v) { (void)c; g_bpm = v; }
static void on_resize(void *c, int w, int h) { (void)c; g_w = w, g_h = h; }
static int g_wakes;
static void on_wake(void *ctx) { (void)ctx; g_wakes++; }
static void on_edited(void *c) { (void)c; g_edits++; }
static bool g_app = true;
static mw_transport on_transport(void *c) { (void)c; return (mw_transport){.app = g_app, .play = g_play, .bpm = g_bpm}; }

@interface MRRW01Window (Test)
- (NSMenu *)menuFor:(int)id;
- (NSArray<NSURL *> *)settle:(NSArray<NSString *> *)paths;
- (void)open:(NSArray<NSString *> *)paths;
- (NSMenu *)patternMenu;
@end

/* What reaches the host's view when the page doesn't want a key. */
@interface Host : NSView
@property (nonatomic) int keys;
@end
@implementation Host
- (void)keyDown:(NSEvent *)e { (void)e; _keys++; }
@end

static NSWindow *g_win;
static WKWebView *g_web;
static void spin(double s) { [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:s]]; }
static bool until(double seconds, bool (^done)(void))
{
    for (NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds]; end.timeIntervalSinceNow > 0; spin(0.01)) if (done()) return true;
    return done();
}
static id js(NSString *code)
{
    __block id out = nil;
    __block bool done = false;
    [g_web evaluateJavaScript:code completionHandler:^(id r, NSError *e) {
        if (e) printf("js: %s\n", e.description.UTF8String);
        out = r, done = true;
    }];
    until(5, ^bool { return done; });
    return out;
}
static void mouse(NSEventType type, NSPoint p, NSEventModifierFlags flags, int clicks)
{
    p.y = g_web.bounds.size.height - p.y;
    NSEvent *e = [NSEvent mouseEventWithType:type location:p modifierFlags:flags timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:g_win.windowNumber
                                     context:nil eventNumber:0 clickCount:clicks pressure:type == NSEventTypeLeftMouseUp ? 0 : 1];
    if (type == NSEventTypeLeftMouseDown) [g_web mouseDown:e];
    else if (type == NSEventTypeLeftMouseDragged) [g_web mouseDragged:e];
    else [g_web mouseUp:e];
    spin(0.04);
}
/* The middle of a control, in the web view, or {-1, -1}. */
static NSPoint at(NSString *id)
{
    NSArray *p = js([NSString stringWithFormat:@"(() => { const b = marrow.boxes().find(b => b.id === '%@'); return b && b.ring ? [(b.ring[0] + b.ring[2] + 4) * scale, b.ring[1] * scale] : b ? [(b.x + b.w / 2) * scale, (b.y + b.h / 2) * scale] : [-1, -1]; })()", id]);
    return NSMakePoint([p[0] doubleValue], [p[1] doubleValue]);
}
static bool click_with(NSString *id, NSEventModifierFlags flags)
{
    const NSPoint p = at(id);
    if (p.x < 0) { printf("no %s\n", id.UTF8String); return false; }
    mouse(NSEventTypeLeftMouseDown, p, flags, 1);
    mouse(NSEventTypeLeftMouseUp, p, flags, 1);
    spin(0.1);
    return true;
}
static bool click(NSString *id) { return click_with(id, 0); }
static void drag(NSString *id, double dx, double dy, NSEventModifierFlags flags)
{
    NSPoint p = at(id);
    mouse(NSEventTypeLeftMouseDown, p, flags, 1);
    for (int i = 0; i < 4; i++) p.x += dx / 4, p.y += dy / 4, mouse(NSEventTypeLeftMouseDragged, p, flags, 1);
    mouse(NSEventTypeLeftMouseUp, p, flags, 1);
}
static NSString *live(mw_core *c)
{
    uint64_t v = 0;
    NSDictionary *d = [NSJSONSerialization JSONObjectWithData:[mw_view(c, &v) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    return [d[@"slots"][0] description];
}
static NSArray *slots(mw_core *c)
{
    uint64_t v = 0;
    return [NSJSONSerialization JSONObjectWithData:[mw_view(c, &v) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil][@"slots"];
}

/* A drag needs a real button held down, which a test hasn't got. This stands in for the system's half of it. */
static NSArray<NSDraggingItem *> *g_items;
static id<NSDraggingSource> g_source;
static NSUInteger g_button;
static NSUInteger one_button(id c, SEL s) { (void)c, (void)s; return g_button; }
static id fake_drag(id v, SEL s, NSArray *items, NSEvent *e, id source) { (void)v, (void)s, (void)e; g_items = items, g_source = source; return nil; }
@interface Drop : NSObject
@property (nonatomic, strong) NSPasteboard *draggingPasteboard;
@property (nonatomic, strong) id draggingSource;
@end
@implementation Drop
@end

int main(int argc, char **argv)
{
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        /* Someone may be using the Mac meanwhile, and WebKit would take their held button for ours. */
        method_setImplementation(class_getClassMethod(NSEvent.class, @selector(pressedMouseButtons)), (IMP)one_button);
        NSString *tmp = scratch(), *folder = make_folder(tmp, 60);
        setenv("MARROW_EXPORTS", [tmp stringByAppendingPathComponent:@"out"].fileSystemRepresentation, 1);
        mw_core *c = mw_create(NULL, NULL);
        const mw_window_cb cb = {NULL, on_param, on_play, on_tempo, on_resize, on_edited, on_transport, on_wake};
        const NSSize size = {MW_WIDTH, MW_HEIGHT};
        MRRW01Window *w = mw_window_create(c, &cb, size);
        g_web = (WKWebView *)mw_window_view(w);
        g_win = [[NSWindow alloc] initWithContentRect:NSMakeRect(-6000, 0, size.width, size.height) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        g_win.releasedWhenClosed = NO;
        Host *host = [[Host alloc] initWithFrame:(NSRect){{0, 0}, size}];
        g_win.contentView = host;
        [host addSubview:g_web];
        [g_win orderBack:nil];
        mw_window_show(w, true);

        CHECK(until(10, ^bool { return at(@"choose").x > 0; }), "an empty window offers a folder");
        CHECK(at(@"phrase").x < 0 && at(@"play").x < 0, "and nothing that can't work yet");
        [w open:@[ folder ]];
        CHECK(until(20, ^bool { return mw_now(c).to_scan == 0 && at(@"phrase").x > 0; }), "the phrase shows up");
        spin(0.3);
        CHECK([js(@"view.slots[0].layers.length") intValue] == 24, "24 layers reach the page");
        CHECK(!g_play, "nothing plays by itself");

        /* Buttons. */
        NSString *before = live(c);
        click(@"phrase");
        mw_wait(c, 5);
        CHECK(![live(c) isEqualToString:before], "New phrase");
        spin(0.1);
        click(@"undo");
        mw_wait(c, 5);
        CHECK([live(c) isEqualToString:before], "undo");
        click(@"play");
        CHECK(g_play, "play");
        click(@"play");
        CHECK(!g_play, "stop");
        click(@"ghost");
        CHECK(mw_get(c, MW_GHOST) == 0, "ghost off");
        click(@"fill");
        CHECK(mw_get(c, MW_FILL) == 0, "fill off");
        click(@"fill");
        click(@"ghost");
        CHECK(mw_get(c, MW_FILL) == 1 && mw_get(c, MW_GHOST) == 1, "both on again");
        CHECK([js(@"hint") intValue] == 2 && ![js(@"S.seen") boolValue], "the first steps move on as they are taken");
        js(@"all = true; render(); 1");
        click(@"lock3");
        mw_wait(c, 5);
        CHECK([slots(c)[0][@"layers"][3][@"held"] boolValue], "the padlock locks a sample");
        spin(0.1);
        drag(@"ghost", 0, 40, 0);
        CHECK(fabs(mw_get(c, MW_GHOST_LEVEL) - 0.25) < 0.02 && mw_get(c, MW_GHOST) == 1, "dragging the pad sets its volume: %.2f", mw_get(c, MW_GHOST_LEVEL));
        click(@"pal2");
        CHECK([mw_extra(c, @"palette") intValue] == 2, "the palette is saved");
        click(@"pal0");

        /* Keeps: the button fills the next free place, a click plays one with its own knobs, and nothing changes one. */
        NSDictionary *(^trimmed)(int) = ^NSDictionary *(int slot) { NSMutableDictionary *d = [slots(c)[slot] mutableCopy]; return d; };
        mw_set(c, MW_DENSITY, 0.9);
        spin(0.1);
        click(@"keep");
        mw_wait(c, 5);
        CHECK(slots(c)[1] != NSNull.null && slots(c)[2] == NSNull.null && mw_get(c, MW_SLOT) == 0, "Keep uses the first free place");
        spin(0.1);
        click(@"keep");
        mw_wait(c, 5);
        CHECK(slots(c)[2] == NSNull.null && [js(@"message") containsString:@"Already"], "the same phrase isn't kept twice");
        click(@"phrase");
        mw_wait(c, 5);
        mw_set(c, MW_DENSITY, 0.4), mw_set(c, MW_LEVEL, 0.3);
        spin(0.1);
        NSString *other = live(c);
        NSDictionary *kept = trimmed(1);
        click(@"slot1");
        CHECK(mw_get(c, MW_SLOT) == 1 && mw_get(c, MW_DENSITY) == 0.9 && mw_get(c, MW_LEVEL) == 0.3, "a click plays it, with its knobs but not its level");
        click(@"slot0");
        CHECK(mw_get(c, MW_SLOT) == 0 && mw_get(c, MW_DENSITY) == 0.4, "and back, with the live ones");
        click(@"slot1");
        drag(@"knob0", 0, 40, 0);
        mw_wait(c, 5);
        CHECK(mw_get(c, MW_SLOT) == 0 && fabs(mw_get(c, MW_DENSITY) - 0.65) < 0.02, "a knob opens the keep in Live: %.2f", mw_get(c, MW_DENSITY));
        CHECK([trimmed(1) isEqual:kept] && [live(c) isEqualToString:[kept description]], "the keep stays, and Live is a copy of it");
        spin(0.1);
        CHECK([js(@"message") containsString:@"Opened in Live"], "and it says so");
        click(@"slot1");
        CHECK(mw_get(c, MW_DENSITY) == 0.9, "the keep's knobs stayed too");
        click(@"slot0");
        click(@"undo");
        mw_wait(c, 5);
        CHECK([live(c) isEqualToString:other] && mw_get(c, MW_DENSITY) == 0.4, "undo brings back the live phrase and its knobs: %.2f", mw_get(c, MW_DENSITY));
        spin(0.1);
        for (int i = 2; i < 5; i++) { click(@"slot1"), click([NSString stringWithFormat:@"slot%d", i]); mw_wait(c, 5); spin(0.1); }
        CHECK([trimmed(4) isEqual:kept] && mw_get(c, MW_SLOT) == 1, "a playing keep can be copied to an empty place");
        click(@"slot0");
        click(@"keep");
        CHECK([js(@"choosing") boolValue], "with all four full it asks which to replace");
        click(@"slot3");
        mw_wait(c, 5);
        CHECK([[slots(c)[3] description] isEqualToString:live(c)] && [trimmed(4) isEqual:kept] && ![js(@"choosing") boolValue], "and replaces that one");
        spin(0.1);
        js(@"hot = 'slot4'; render(); 1");
        click(@"swap4");
        mw_wait(c, 5);
        CHECK([[slots(c)[4] description] isEqualToString:live(c)], "replace, under the pointer");
        spin(0.1);
        click(@"slot4");
        js(@"hot = 'slot4'; render(); 1");
        click(@"empty4");
        mw_wait(c, 5);
        CHECK(slots(c)[4] == NSNull.null && mw_get(c, MW_SLOT) == 0, "emptying the one that plays goes back to Live");
        spin(0.1);

        /* Steps and notes by hand. */
        bool (^has)(int, int) = ^bool(int layer, int step) {
            for (NSArray *h in slots(c)[0][@"layers"][layer][@"hits"]) if ([h[0] intValue] == step && [h[1] doubleValue] <= mw_get(c, MW_DENSITY) && [h[2] doubleValue] >= mw_get(c, MW_BREAK)) return true;
            return false;
        };
        for (int k = 0; k < 2; k++) {
            const bool there = has(4, 6);
            click(@"cell4_6");
            mw_wait(c, 5);
            CHECK(has(4, 6) != there, "a click turns a step %s", there ? "off" : "on");
            spin(0.1);
        }
        js(@"view.slots[0].layers[7].hits = []; render(); 1");
        drag(@"cell7_2", 4 * 9.4, 0, 0);
        mw_wait(c, 5);
        for (int st = 2; st < 7; st++) CHECK(has(7, st), "a stroke paints step %d", st);
        spin(0.1);
        click(@"steps");
        for (int k = 1; k < 3; k++) {
            NSArray *(^of)(void) = ^{ for (NSArray *h in slots(c)[0][@"layers"][7][@"hits"]) if ([h[0] intValue] == 3) return h; return @[]; };
            const int was = [of()[3] intValue];
            click(@"cellfx7_3");
            mw_wait(c, 5);
            CHECK([of()[3] intValue] == (was + 1) % 8, "a click gives a step the next effect: %d", [of()[3] intValue]);
            spin(0.1);
        }
        click(@"steps");
        NSString *note = js(@"(() => { const b = boxes.find(b => b.note && boxes.findLast(o => b.x + b.w / 2 >= o.x && b.x + b.w / 2 < o.x + o.w && b.y + b.h / 2 >= o.y && b.y + b.h / 2 < o.y + o.h) === b); return b ? b.id : ''; })()");
        const int note_layer = [[note substringFromIndex:note.length ? 4 : 0] intValue], note_step = [[note componentsSeparatedByString:@"_"].lastObject intValue];
        const double top = [js(@"(TOP + 11) * scale") doubleValue];
        drag(note, 0, top - at(note).y, 0);
        mw_wait(c, 5);
        bool home_note = false;
        for (NSArray *h in slots(c)[0][@"layers"][note_layer][@"hits"])
            if ([h[0] intValue] == note_step) home_note = fabs(remainder(12 * log2([h[7] doubleValue] / 16.351597831), 12) - remainder(mw_get(c, MW_ROOT), 12)) < 0.05;
        CHECK(home_note, "a note dragged to the top line is the home note: %s", note.UTF8String);
        spin(0.1);
        before = live(c);
        js(@"hot = 'row9'; render(); 1");
        click(@"drop9");
        mw_wait(c, 5);
        CHECK([slots(c)[0][@"layers"][9][@"off"] boolValue] && [slots(c)[0][@"layers"][9][@"hits"] count] == 0, "a sample is taken out");
        spin(0.1);
        click(@"back9");
        mw_wait(c, 5);
        CHECK([live(c) isEqualToString:before], "and put back as it was");
        spin(0.1);

        /* Mute and solo. */
        int (^mix)(int) = ^(int layer) { return [slots(c)[0][@"layers"][layer][@"mix"] intValue]; };
        js(@"hot = 'row9'; render(); 1");
        click(@"mute9");
        mw_wait(c, 5);
        CHECK(mix(9) == 1, "m mutes a sample");
        spin(0.1);
        js(@"hot = 'row9'; render(); 1");
        click(@"solo9");
        mw_wait(c, 5);
        CHECK(mix(9) == 2, "s solos it instead");
        spin(0.1);
        js(@"hot = null; render(); 1");
        CHECK(at(@"solo9").x > 0 && at(@"mute9").x < 0, "a solo stays in sight");
        CHECK([js(@"[silent(view.slots[0], view.slots[0].layers[9]), silent(view.slots[0], view.slots[0].layers[3])].join()") isEqualToString:@"false,true"], "the others are drawn as silent");
        click(@"solo9");
        mw_wait(c, 5);
        CHECK([live(c) isEqualToString:before], "and a second click ends it");
        spin(0.1);

        /* One hit's volume and chance. */
        NSString *head = js(@"(() => { const b = boxes.find(b => /^(hit|note)\\d/.test(b.id) && boxes.findLast(o => b.x + b.w / 2 >= o.x && b.x + b.w / 2 < o.x + o.w && b.y + b.h / 2 >= o.y && b.y + b.h / 2 < o.y + o.h) === b); return b ? b.id : ''; })()");
        NSArray<NSString *> *where = [[head stringByTrimmingCharactersInSet:NSCharacterSet.letterCharacterSet] componentsSeparatedByString:@"_"];
        NSArray *(^the_hit)(void) = ^{ for (NSArray *h in slots(c)[0][@"layers"][where[0].intValue][@"hits"]) if ([h[0] intValue] == where.lastObject.intValue) return h; return @[]; };
        click(head);
        CHECK(at(@"hitvol").x > 0 && at(@"hitodds").x > 0, "a click on %s shows its settings", head.UTF8String);
        js(@"edit(pin[0], pin[1], 6, 100, false); render(); 1");
        drag(@"hitvol", 0, 18, 0);
        drag(@"hitodds", 0, 60, 0);
        mw_wait(c, 5);
        CHECK(lround([the_hit()[13] doubleValue]) == -6 && lround([the_hit()[6] doubleValue] * 100) == 50, "and they are dragged: %.1f dB, %.2f", [the_hit()[13] doubleValue], [the_hit()[6] doubleValue]);
        spin(0.1);
        const NSPoint hp = at(@"hitodds");
        for (int i = 1; i < 3; i++) mouse(NSEventTypeLeftMouseDown, hp, 0, i), mouse(NSEventTypeLeftMouseUp, hp, 0, i);
        mw_wait(c, 5);
        CHECK([the_hit()[14] intValue] == 0, "a double click gives it the chance it had");
        spin(0.1);
        click(@"shut");
        CHECK(at(@"hitvol").x < 0, "and they close");

        /* One sample's settings, a longer hit, another sound. */
        click(@"row9");
        CHECK([js(@"sel") intValue] == 9 && at(@"trim3").x > 0, "a click on a name shows its settings");
        CHECK(g_wakes == 1, "and sounds the sample while nothing plays: %d", g_wakes);
        drag(@"trim0", 0, 18, 0);
        drag(@"trim1", 0, -60, 0);
        mw_wait(c, 5);
        NSArray *trim = slots(c)[0][@"layers"][9][@"trim"];
        CHECK([trim[0] intValue] == -6 && [trim[1] intValue] == 12 && [trim[2] intValue] == 0 && [trim[3] intValue] == 100, "volume and pitch are dragged: %s", [trim componentsJoinedByString:@" "].UTF8String);
        spin(0.1);
        const NSPoint tp = at(@"trim1");
        for (int i = 1; i < 3; i++) mouse(NSEventTypeLeftMouseDown, tp, 0, i), mouse(NSEventTypeLeftMouseUp, tp, 0, i);
        mw_wait(c, 5);
        CHECK([slots(c)[0][@"layers"][9][@"trim"][1] intValue] == 0, "a double click resets one");
        spin(0.1);
        click(@"row9");
        NSString *dot = js(@"(() => { const b = boxes.find(b => b.len && b.len[1] < 8 && boxes.findLast(o => b.x + b.w / 2 >= o.x && b.x + b.w / 2 < o.x + o.w && b.y + b.h / 2 >= o.y && b.y + b.h / 2 < o.y + o.h) === b); return b ? b.id : ''; })()");
        const int dot_layer = [[dot substringFromIndex:dot.length ? 3 : 0] intValue], dot_step = [[dot componentsSeparatedByString:@"_"].lastObject intValue];
        const double reach = [js([NSString stringWithFormat:@"(() => { const b = boxes.find(b => b.id === '%@'); return (b.len[2] + 7 * STEP_W - 3 - b.x - b.w / 2) * scale; })()", dot]) doubleValue];
        drag(dot, reach, 0, 0);
        mw_wait(c, 5);
        double lasts = 0;
        for (NSArray *h in slots(c)[0][@"layers"][dot_layer][@"hits"]) if ([h[0] intValue] == dot_step) lasts = [h[4] doubleValue];
        CHECK(lasts == 7, "the dot makes a hit 7 steps long: %s, %g", dot.UTF8String, lasts);
        spin(0.1);
        NSString *(^steps)(void) = ^{ NSMutableString *t = [NSMutableString string]; for (NSArray *h in slots(c)[0][@"layers"][6][@"hits"]) [t appendFormat:@"%@ ", h[0]]; return (NSString *)t; };
        NSString *rhythm = steps(), *name = slots(c)[0][@"layers"][6][@"name"];
        js(@"hot = 'row6'; render(); 1");
        click(@"dice6");
        mw_wait(c, 5);
        CHECK(![slots(c)[0][@"layers"][6][@"name"] isEqual:name] && [steps() isEqualToString:rhythm], "the dice swaps one sound on the same rhythm");
        spin(0.1);

        /* Groove and swing. */
        NSMenu *grooves = [w menuFor:MW_GROOVE];
        CHECK(grooves.numberOfItems == 9, "9 grooves");
        drag(@"swing", 20, 0, 0);
        CHECK(mw_get(c, MW_SWING) > 0.5 && mw_get(c, MW_SWING) < 1, "swing is a slider: %.2f", mw_get(c, MW_SWING));
        mw_set(c, MW_SWING, 0);
        click(@"slot1");
        [grooves performActionForItemAtIndex:6];
        mw_wait(c, 5);
        spin(0.1);
        CHECK([slots(c)[0][@"groove"] intValue] == 6 && [slots(c)[1][@"groove"] intValue] == 0 && mw_get(c, MW_GROOVE) == 6 && mw_get(c, MW_SLOT) == 0, "a groove picked on a keep goes into a copy of it");
        CHECK(at(@"cell5_2").x > 0 && at(@"cell5_3").x < 0, "triplets have three steps to a beat");
        click(@"undo");
        mw_wait(c, 5);
        CHECK(mw_get(c, MW_GROOVE) == 0, "undo takes the groove back");

        /* A random groove, its dice, and how weird it is. */
        spin(0.1);
        CHECK(at(@"beat").x < 0 && at(@"weird").x < 0, "the dice is there for a random groove only");
        [[w menuFor:MW_GROOVE] performActionForItemAtIndex:8];
        mw_wait(c, 5);
        spin(0.1);
        NSString *(^beat)(void) = ^{ return [slots(c)[0][@"layers"] valueForKey:@"hits"]; };
        id first_beat = beat();
        NSArray *first_names = [slots(c)[0][@"layers"] valueForKey:@"name"];
        click(@"beat");
        mw_wait(c, 5);
        spin(0.1);
        CHECK(![beat() isEqual:first_beat] && [[slots(c)[0][@"layers"] valueForKey:@"name"] isEqual:first_names], "the dice rolls another groove for the same samples");
        drag(@"weird", 20, 0, 0);
        mw_wait(c, 5);
        spin(0.1);
        const int weird = [slots(c)[0][@"weird"] intValue];
        CHECK(weird > 80 && [js(@"view.slots[0].weird") intValue] == weird, "weird is a slider: %d", weird);
        CHECK([js(@"boxes.find(b => b.id === 'swing').x + 82 + 40 < boxes.find(b => b.id === 'undo').x") boolValue], "the top line has room for it");
        click(@"undo");
        mw_wait(c, 5);
        CHECK([slots(c)[0][@"weird"] intValue] == 50, "a whole drag is one undo step");
        CHECK([js(@"(() => { const was = press, v = JSON.parse(JSON.stringify(view)); press = { b: { weird: 1 } }; view.slots[0].weird = 77; marrow.view(v); const now = view.slots[0].weird; press = was; view.slots[0].weird = 50; return now; })()") intValue] == 77, "an older answer doesn't move it in the hand");
        click(@"undo"), click(@"undo");
        mw_wait(c, 5);
        CHECK(mw_get(c, MW_GROOVE) == 0, "and back to free");

        /* Another bar: the grid, the notes and a click on the last step follow it. */
        spin(0.1);
        for (int i = 1; i < 6; i++) {
            NSMenu *bars = [w menuFor:MW_METER];
            CHECK(bars.numberOfItems == 6, "6 bars");
            [bars performActionForItemAtIndex:i];
            mw_wait(c, 5);
            spin(0.1);
            const int n = (int[]){16, 12, 20, 14, 18, 22}[i];
            NSString *last = [NSString stringWithFormat:@"cell5_%d", n - 1], *past = [NSString stringWithFormat:@"cell5_%d", n];
            CHECK(at(last).x > 0 && at(past).x < 0 && [js(@"stepX(phrase(), phrase().like.length - 1) + STEP_W <= LOOM_R + STEP_W") boolValue], "%d steps in the grid", n);
            const bool was = has(5, n - 1);
            click(last);
            mw_wait(c, 5);
            CHECK(has(5, n - 1) != was, "the last of %d steps can be set", n);
            click(@"undo"), click(@"undo");
            mw_wait(c, 5);
            spin(0.1);
        }
        CHECK(mw_get(c, MW_METER) == 0 && at(@"cell5_15").x > 0, "undo brings 4/4 back");

        /* No pitch. */
        click(@"raw");
        mw_wait(c, 5);
        spin(0.1);
        CHECK([slots(c)[0][@"raw"] boolValue] && mw_get(c, MW_RAW) == 1, "no pitch is a switch");
        click(@"raw");
        mw_wait(c, 5);
        spin(0.1);
        CHECK(![slots(c)[0][@"raw"] boolValue] && mw_get(c, MW_RAW) == 0, "and back in key");
        click(@"undo"), click(@"undo");

        /* A pattern goes into a file and comes back from the menu, with its swing. */
        CHECK(at(@"patterns").x > 0 && [w patternMenu].numberOfItems == 4, "no patterns yet");
        [[w menuFor:MW_GROOVE] performActionForItemAtIndex:7];
        [[w menuFor:MW_METER] performActionForItemAtIndex:3];
        mw_set(c, MW_SWING, 0.3);
        [NSFileManager.defaultManager createDirectoryAtPath:mw_patterns() withIntermediateDirectories:YES attributes:nil error:nil];
        mw_save_pattern(c, [mw_patterns() stringByAppendingPathComponent:@"seven \"é\".marrowpattern"]);
        CHECK(mw_wait(c, 5), "the worker is free again after a save");
        CHECK(until(5, ^bool { return [w patternMenu].numberOfItems == 6; }) && [[[w patternMenu] itemAtIndex:2].title.precomposedStringWithCanonicalMapping isEqualToString:@"seven \"é\""], "it is in the menu by its name");
        mw_set(c, MW_SWING, 0);
        click(@"undo"), click(@"undo");
        mw_wait(c, 5);
        CHECK(mw_get(c, MW_METER) == 0 && mw_get(c, MW_GROOVE) == 0, "gone from the phrase");
        [[w patternMenu] performActionForItemAtIndex:2];
        mw_wait(c, 5);
        CHECK(mw_get(c, MW_METER) == 3 && mw_get(c, MW_GROOVE) == 7 && fabs(mw_get(c, MW_SWING) - 0.3) < 0.002, "and back with its bar, groove and swing");
        NSString *bad = [mw_patterns() stringByAppendingPathComponent:@"bad.marrowpattern"];
        for (NSString *text in @[ @"", @"[1]", @"{\"marrow\":\"pattern\"}", @"{\"marrow\":\"pattern\",\"swing\":0.9,\"rhythm\":{\"bar\":3}}", @"{\"marrow\":\"pattern\",\"rhythm\":{\"bar\":-1e999}}" ]) {
            [text writeToFile:bad atomically:YES encoding:NSUTF8StringEncoding error:nil];
            mw_use_pattern(c, bad);
        }
        [NSFileManager.defaultManager removeItemAtPath:bad error:nil];
        mkfifo(bad.fileSystemRepresentation, 0600);
        CHECK(!mw_use_pattern(c, bad), "a pipe is no pattern");
        unlink(bad.fileSystemRepresentation);
        CHECK(mw_wait(c, 5) && mw_get(c, MW_METER) == 3 && fabs(mw_get(c, MW_SWING) - 0.3) < 0.002 && !mw_now(c).failed, "damaged patterns change nothing");
        mw_set(c, MW_SWING, 0);
        spin(0.1);
        click(@"undo");
        mw_wait(c, 5);
        CHECK(mw_get(c, MW_METER) == 0 && mw_get(c, MW_GROOVE) == 0, "putting one on is one undo step");
        spin(0.1);
        click(@"undo");
        mw_wait(c, 5);
        spin(0.1);
        click(@"nohint");
        CHECK([js(@"S.seen") boolValue] && [NSFileManager.defaultManager fileExistsAtPath:[mw_home() stringByAppendingPathComponent:@"hints-seen"]], "the tips go for good");

        /* Clearing, and back. */
        before = live(c);
        click(@"clear");
        mw_wait(c, 5);
        spin(0.1);
        CHECK([slots(c)[0][@"layers"] count] == 0 && [js(@"view.samples") intValue] == 0 && !mw_extra(c, MWFolder) && at(@"choose").x > 0, "clear empties everything");
        click(@"undo");
        mw_wait(c, 5);
        spin(0.1);
        CHECK([live(c) isEqualToString:before] && [js(@"view.samples") intValue] == 60 && mw_extra(c, MWFolder), "and undo brings it back");

        /* Help: every control has words, and they fit on the window. */
        click(@"help");
        CHECK([js(@"help") boolValue], "help is on");
        NSString *mute = js(@"[...new Set(boxes.filter(b => !about(b)).map(b => b.id))].join(' ')");
        CHECK(mute.length == 0, "no help for %s", mute.UTF8String);
        NSString *wild = js(@"(() => { const out = [], n = notched; let r; notched = (x, y, w, h, c) => { r = [x, y, w, h]; n(x, y, w, h, c); };"
                             "for (const b of [...boxes]) { hot = b.id; render(); if (r[0] < 0 || r[1] < 0 || r[0] + r[2] > W || r[1] + r[3] > H) out.push(b.id); } notched = n; hot = null; render(); return out.join(' '); })()");
        CHECK(wild.length == 0, "help falls off the window for %s", wild.UTF8String);
        click(@"help");

        /* Knobs. */
        g_begins = g_ends = g_values = 0;
        mw_set(c, MW_DENSITY, 0.5);
        spin(0.1);
        drag(@"knob0", 0, -40, 0);
        CHECK(fabs(mw_get(c, MW_DENSITY) - 0.75) < 0.02, "a drag of 40 px is a quarter turn: %.3f", mw_get(c, MW_DENSITY));
        CHECK(g_begins == 1 && g_ends == 1 && g_values > 1, "one gesture: %d %d %d", g_begins, g_ends, g_values);
        drag(@"knob0", 0, -40, NSEventModifierFlagShift);
        CHECK(fabs(mw_get(c, MW_DENSITY) - 0.775) < 0.01, "shift is ten times finer: %.3f", mw_get(c, MW_DENSITY));
        const NSPoint k = at(@"knob0");
        for (int i = 1; i < 3; i++) mouse(NSEventTypeLeftMouseDown, k, 0, i), mouse(NSEventTypeLeftMouseUp, k, 0, i);
        CHECK(mw_get(c, MW_DENSITY) == MW_TABLE[MW_DENSITY].def, "a double click resets it");
        CHECK(g_begins == g_ends, "every gesture ends");

        /* The rings: how far a knob jumps by itself. And the words under the knobs. */
        drag(@"ring0", 0, -40, 0);
        CHECK(fabs(mw_get(c, MW_JUMP_DENSITY) - 0.25) < 0.02 && mw_get(c, MW_DENSITY) == MW_TABLE[MW_DENSITY].def, "the ring turns without its knob: %.2f", mw_get(c, MW_JUMP_DENSITY));
        const NSPoint ring = at(@"ring0");
        for (int i = 1; i < 3; i++) mouse(NSEventTypeLeftMouseDown, ring, 0, i), mouse(NSEventTypeLeftMouseUp, ring, 0, i);
        CHECK(mw_get(c, MW_JUMP_DENSITY) == 0, "a double click takes it away");
        for (int i = 1; i < 6; i++) { click(@"shape"); CHECK(mw_get(c, MW_SHAPE) == i % 5, "the break shapes, one by one: %.0f", mw_get(c, MW_SHAPE)); }
        click_with(@"rate", NSEventModifierFlagShift);
        CHECK(mw_get(c, MW_RATE) == 2, "shift goes back: %.0f", mw_get(c, MW_RATE));
        click(@"rate");
        CHECK(mw_get(c, MW_RATE) == 0, "and round again");
        drag(@"different", -35, 0, 0);
        CHECK(mw_get(c, MW_DIFFERENT) < 0.1, "how different is a slider: %.2f", mw_get(c, MW_DIFFERENT));
        {
            NSSet *(^steps_of)(void) = ^{
                NSMutableSet *s = [NSMutableSet set];
                NSArray *ls = slots(c)[0][@"layers"];
                for (NSUInteger i = 0; i < ls.count; i++) for (NSArray *h in ls[i][@"hits"]) [s addObject:[NSString stringWithFormat:@"%lu %@", i, h[0]]];
                return s;
            };
            spin(0.1);
            NSMutableSet *both = [steps_of() mutableCopy];
            const double had = both.count;
            click(@"phrase");
            mw_wait(c, 5);
            [both intersectSet:steps_of()];
            CHECK(both.count > 0.6 * had, "on the left most hits stay: %lu of %.0f", both.count, had);
            click(@"undo");
            mw_set(c, MW_DIFFERENT, 1);
        }

        /* What the page draws for each bar is what the engine plays: the same hits at the same pitch as in the MIDI file. */
        js(@"window.sameAs = data => { const d = Uint8Array.from(atob(data), c => c.charCodeAt(0)), got = [], want = []; let i = 14;"
            "const num = () => { let v = 0, b; do { b = d[i++]; v = v * 128 + (b & 127); } while (b & 128); return v; };"
            "while (i < d.length) { const end = i + 8 + (d[i + 4] << 24 | d[i + 5] << 16 | d[i + 6] << 8 | d[i + 7]); i += 8; let t = 0;"
            "  while (i < end) { t += num(); const s = d[i++]; if (s === 255) { i++; const n = num(); i += n; } else { if (s >> 4 === 9) got.push(t + ':' + d[i]); i += 2; } } }"
            "const ph = phrase(), n = ph.like.length, key = (h, L, i) => hz(h) ? Math.round(69 + 12 * Math.log2(hz(h) / 440)) : L && L.family === 'low' ? 36 : 37 + i;"
            "for (let turn = 0; turn < 4; turn++) { T = inBar(ph, turn); const add = (h, L, i) => { if (!rests(h) && !(L && silent(ph, L))) want.push((turn * n + h[0]) * 120 + ':' + key(h, L, i)); };"
            "  ph.layers.forEach((L, i) => L.hits.forEach(h => add(h, L, i))); ph.chimera.forEach(h => add(h, null, 24)); }"
            "got.sort(); want.sort(); const odd = got.filter((g, k) => g !== want[k]).length; return [got.length, want.length, odd]; }; 1");
        mw_set(c, MW_FILL, 0), mw_set(c, MW_DRIFT, 0), mw_set(c, MW_SWING, 0), mw_set(c, MW_BREAK, 0.5);
        for (int k = 0; k < 10; k++) {
            const double by[] = {0.3, 0.45, 0.6, 0.8, 0.5};
            mw_set(c, MW_RATE, k % 3), mw_set(c, MW_SHAPE, k % 5);
            for (int i = 0; i < 5; i++) mw_set(c, MW_JUMP_DENSITY + i, k ? by[i] : 0);
            spin(0.08);
            mw_export(c, MW_MIDI, 4, 120);
            __block NSArray *files = nil;
            __block bool busy = true;
            until(10, ^bool { files = mw_exported(c, &busy); return !busy; });
            NSArray *n = js([NSString stringWithFormat:@"sameAs('%@')", [[NSData dataWithContentsOfFile:files[0]] base64EncodedStringWithOptions:0]]);
            CHECK([n[0] intValue] > 20 && [n[0] isEqual:n[1]] && [n[2] intValue] == 0, "shape %d, rate %d: the file has %d hits, the window %d, %d differ", k % 5, k % 3, [n[0] intValue], [n[1] intValue], [n[2] intValue]);
        }
        for (int i = 0; i < MW_PARAMS; i++) if (i < MW_SLOT || i > MW_RAW) mw_set(c, i, MW_TABLE[i].def);
        spin(0.1);

        /* The drums have a strip that grows, and the whole panel when nothing has a pitch. */
        CHECK([js(@"share(phrase(), rows(phrase()).slice(0, -1), rows(phrase()).pop())[1] === false && STRIP + STRIP_H === TOP + LOOM_H && PITCH_H > 100") boolValue], "notes and drums share the panel");
        CHECK([js(@"(() => { const ph = JSON.parse(JSON.stringify(phrase())); ph.layers.forEach(L => L.hits.forEach(h => h.fill(0, 7, 12))); ph.chimera = []; ph.fill = []; const r = rows(ph), made = r.pop(), all = share(ph, r, made)[1] && STRIP === TOP && STRIP_H === LOOM_H; render(); return all; })()") boolValue], "drums alone fill it");

        /* Tempo. */
        drag(@"bpm", 0, -20, 0);
        CHECK(g_bpm == 130, "a tempo drag: %.1f", g_bpm);
        spin(0.1);
        NSEvent *space = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:g_win.windowNumber context:nil characters:@" " charactersIgnoringModifiers:@" " isARepeat:NO keyCode:49];
        [g_web keyDown:space];
        CHECK(host.keys == 1, "keys go to the host");
        click(@"bpm");
        [g_web keyDown:space];
        CHECK(host.keys == 1, "but not while a tempo is typed");
        js(@"entry.value = '92.5'; entry.onkeydown({ key: 'Enter', stopPropagation() {} }); 1");
        spin(0.1);
        CHECK(g_bpm == 92.5, "a typed tempo: %.1f", g_bpm);
        [g_web keyDown:space];
        CHECK(host.keys == 2, "then the host has the keys again");

        /* Menus. */
        NSMenu *scales = [w menuFor:MW_SCALE], *tonic = [w menuFor:MW_ROOT];
        CHECK(scales.numberOfItems == 21 && tonic.numberOfItems == 12, "menus: %ld %ld", (long)scales.numberOfItems, (long)tonic.numberOfItems);
        [scales performActionForItemAtIndex:3];
        [tonic performActionForItemAtIndex:7];
        mw_wait(c, 5);
        CHECK([slots(c)[0][@"scale"] isEqualToString:[scales itemAtIndex:3].title] && [slots(c)[0][@"root"] intValue] == 7, "a picked scale and the root are used");

        /* Exports. The button is up here, so no drag starts and no file is left behind. */
        for (NSString *id in @[ @"xwav", @"xstems", @"xmidi" ]) {
            const NSPoint p = at(id);
            mouse(NSEventTypeLeftMouseDown, p, 0, 1), mouse(NSEventTypeLeftMouseUp, p, 0, 1);
            __block NSArray *files = nil;
            __block bool busy = true;
            CHECK(until(20, ^bool { files = mw_exported(c, &busy); return !busy; }) && files.count == ([id isEqualToString:@"xstems"] ? 3 : 1), "%s: %lu files", id.UTF8String, files.count);
            CHECK(until(2, ^bool { return [js(@"message") containsString:@"drag"]; }), "it says to keep hold");
            CHECK([files[0] containsString:@" 92bpm "], "at the tempo on screen: %s", [files[0] lastPathComponent].UTF8String);
            CHECK([w settle:files].count == files.count, "the files are copied to their place");
            CHECK([w settle:files].count == 0, "and never over another file");
            js(@"message = ''; 1");
        }

        /* The same with the button held: a drag starts, with files that stay only if they were dropped somewhere. */
        Method begin = class_getInstanceMethod(NSView.class, @selector(beginDraggingSessionWithItems:event:source:));
        const IMP drag_was = method_setImplementation(begin, (IMP)fake_drag);
        for (int k = 0; k < 2; k++) {
            g_items = nil, g_button = 1;
            mouse(NSEventTypeLeftMouseDown, at(@"xstems"), 0, 1);
            CHECK(until(20, ^bool { return g_items != nil; }) && g_items.count == 3 && g_source == (id)w, "a drag of three stems");
            NSArray *urls = [g_items valueForKey:@"item"];
            for (NSURL *u in urls) CHECK([u isKindOfClass:NSURL.class] && [NSFileManager.defaultManager fileExistsAtPath:u.path], "%s is there", u.path.UTF8String);
            g_button = 0;
            [g_source draggingSession:(id)NSNull.null endedAtPoint:NSZeroPoint operation:k ? NSDragOperationCopy : NSDragOperationNone];
            for (NSURL *u in urls) CHECK([NSFileManager.defaultManager fileExistsAtPath:u.path] == (k == 1), "kept only when dropped");
            spin(0.1);
        }
        method_setImplementation(begin, drag_was);

        /* Dropping in. */
        NSString *more = make_folder(tmp, 12);
        Drop *drop = [[Drop alloc] init];
        drop.draggingPasteboard = [NSPasteboard pasteboardWithUniqueName];
        [drop.draggingPasteboard writeObjects:@[ [NSURL fileURLWithPath:more] ]];
        drop.draggingSource = w;
        CHECK([g_web draggingEntered:(id)drop] == NSDragOperationNone && ![g_web performDragOperation:(id)drop], "our own files aren't taken back");
        drop.draggingSource = nil;
        CHECK([g_web draggingEntered:(id)drop] == NSDragOperationCopy && [g_web performDragOperation:(id)drop], "a folder can be dropped");
        CHECK(until(20, ^bool { return mw_now(c).to_scan == 0 && [js(@"view.samples") intValue] == 12; }), "and is read");
        [drop.draggingPasteboard releaseGlobally];

        /* The page puts what others wrote on screen: a file name is only ever text. */
        CHECK([js(@"document.querySelectorAll('*').length") intValue] < 12, "nothing was added to the page");
        js(@"location.href = 'https://example.com/'; 1");
        spin(0.3);
        CHECK([js(@"typeof marrow") isEqualToString:@"object"], "the page can't be led away");

        /* Size. */
        uint32_t tw = 5000, th = 100, sw = 1800, sh = 5000;
        mw_window_fit(&tw, &th), mw_window_fit(&sw, &sh);
        CHECK(tw == 540 && th == 365 && sw == 1800 && sh == 1216, "sizes: %u %u, %u %u", tw, th, sw, sh);
        CHECK(at(@"grip").x < 0, "the app's own window has no grip");
        g_app = false;
        spin(0.2);
        drag(@"grip", 90, 0, 0);
        CHECK(abs(g_w - 990) < 4 && abs(g_h - 669) < 4, "the grip asks for %d x %d", g_w, g_h);
        [g_web setFrameSize:NSMakeSize(540, 365)];
        spin(0.3);
        before = live(c);
        click(@"sounds");
        mw_wait(c, 5);
        CHECK(![live(c) isEqualToString:before], "buttons are where they're drawn at 60 %%");
        CHECK(g_edits > 5, "the host hears of every change");
        [g_web setFrameSize:size];
        spin(0.3);
        /* One picture as it is, one with help on, and one of the fullest top line and grid. */
        for (int k = 0; k < 5 && argc > 1; k++) {
            if (k == 2) {
                mw_set(c, MW_SCALE, 14), mw_set(c, MW_RAW, 1), mw_tune(c);
                [[w menuFor:MW_GROOVE] performActionForItemAtIndex:8];
                [[w menuFor:MW_METER] performActionForItemAtIndex:5];
                mw_wait(c, 5);
                spin(0.2);
            }
            if (k > 2) { /* only drums, in 4/4 and 7/8, as it plays with jumps on */
                [[w menuFor:MW_GROOVE] performActionForItemAtIndex:3];
                [[w menuFor:MW_METER] performActionForItemAtIndex:k == 3 ? 0 : 3];
                mw_set(c, MW_JUMP_DENSITY, 0.25), mw_set(c, MW_JUMP_PITCH, 0.4), mw_set(c, MW_RATE, 1), mw_set(c, MW_SHAPE, k == 3 ? 2 : 4), mw_set(c, MW_BREAK, 0.5);
                mw_wait(c, 5);
                spin(0.3);
                mw_window_show(w, false); /* so that no tick draws over it */
                spin(0.1);
            }
            NSString *to = [@(argv[1]).stringByDeletingPathExtension stringByAppendingString:(NSString *[]){ @".png", @"-help.png", @"-bars.png", @"-drums.png", @"-seven.png" }[k]];
            js(k > 2 ? @"S.pos = 37.5; view.slots[0].layers.forEach(L => L.hits.forEach(h => h.fill(0, 7, 12))); view.slots[0].chimera = []; view.slots[0].fill = []; render(); 1" : k == 2 ? @"help = false; render(); 1" : k ? @"help = true; hot = 'knob4'; render(); 1" : @"all = false; sel = 1; S.p[SWING] = 0.6; render(); 1");
            __block bool done = false;
            [g_web takeSnapshotWithConfiguration:nil completionHandler:^(NSImage *i, NSError *e) {
                (void)e;
                [[[NSBitmapImageRep imageRepWithData:i.TIFFRepresentation] representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:to atomically:YES];
                done = true;
            }];
            until(5, ^bool { return done; });
            if (k > 2) mw_window_show(w, true);
        }

        mw_window_show(w, false);
        mw_window_destroy(w);
        spin(0.1);
        mw_destroy(c);
        [NSFileManager.defaultManager removeItemAtPath:tmp error:nil];
        printf("%d passed, %d failed\n", passes, fails);
    }
    return fails != 0;
}
