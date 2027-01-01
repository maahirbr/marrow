/* Drives the real window the way a hand does: mouse events in, and what the core and the page say out. The window sits
 * outside the screen, so nothing is seen. With a path as argument it also writes a picture of itself there. */
#import "marrow_window.h"
#import "sounds.h"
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
static void on_edited(void *c) { (void)c; g_edits++; }
static bool g_app = true;
static mw_transport on_transport(void *c) { (void)c; return (mw_transport){.app = g_app, .play = g_play, .bpm = g_bpm}; }

@interface MRRW01Window (Test)
- (NSMenu *)menuFor:(int)id;
- (NSArray<NSURL *> *)settle:(NSArray<NSString *> *)paths;
- (void)open:(NSArray<NSString *> *)paths;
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
    NSArray *p = js([NSString stringWithFormat:@"(() => { const b = marrow.boxes().find(b => b.id === '%@'); return b ? [(b.x + b.w / 2) * scale, (b.y + b.h / 2) * scale] : [-1, -1]; })()", id]);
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
        NSString *tmp = scratch(), *folder = make_folder(tmp, 60);
        setenv("MARROW_EXPORTS", [tmp stringByAppendingPathComponent:@"out"].fileSystemRepresentation, 1);
        mw_core *c = mw_create(NULL, NULL);
        const mw_window_cb cb = {NULL, on_param, on_play, on_tempo, on_resize, on_edited, on_transport};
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
        click(@"tihai");
        CHECK(mw_get(c, MW_TIHAI) == 0, "tihai off");
        click(@"tihai");
        click(@"ghost");
        CHECK(mw_get(c, MW_TIHAI) == 1 && mw_get(c, MW_GHOST) == 1, "both on again");
        click(@"row3");
        mw_wait(c, 5);
        CHECK([slots(c)[0][@"layers"][3][@"held"] boolValue], "a click holds a layer");
        click(@"pal2");
        CHECK([mw_extra(c, @"palette") intValue] == 2, "the palette is saved");
        click(@"pal0");

        /* Keeps: store, play, back to live, replace, empty. */
        click(@"keep2");
        mw_wait(c, 5);
        CHECK(slots(c)[2] != NSNull.null && mw_get(c, MW_SLOT) == 0, "an empty slot stores the phrase");
        spin(0.1);
        click(@"keep2");
        CHECK(mw_get(c, MW_SLOT) == 2, "a full one plays it");
        click(@"row5");
        mw_wait(c, 5);
        CHECK(![slots(c)[0][@"layers"][5][@"held"] boolValue], "a keep's rows can't be held");
        click(@"phrase");
        CHECK(mw_get(c, MW_SLOT) == 0, "New phrase goes back to live");
        mw_wait(c, 5);
        spin(0.1);
        NSString *kept = [slots(c)[2] description];
        click_with(@"keep2", NSEventModifierFlagShift);
        mw_wait(c, 5);
        CHECK(![[slots(c)[2] description] isEqualToString:kept], "shift-click replaces");
        spin(0.1);
        click_with(@"keep2", NSEventModifierFlagOption);
        mw_wait(c, 5);
        CHECK(slots(c)[2] == NSNull.null, "option-click empties");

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
        NSMenu *raags = [w menuFor:MW_SCALE], *sa = [w menuFor:MW_SA];
        CHECK(raags.numberOfItems == 21 && sa.numberOfItems == 12, "menus: %ld %ld", (long)raags.numberOfItems, (long)sa.numberOfItems);
        [raags performActionForItemAtIndex:3];
        [sa performActionForItemAtIndex:7];
        mw_wait(c, 5);
        CHECK([slots(c)[0][@"scale"] isEqualToString:[raags itemAtIndex:3].title] && [slots(c)[0][@"root"] intValue] == 7, "a picked raag and Sa are used");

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
        Method button = class_getClassMethod(NSEvent.class, @selector(pressedMouseButtons)), begin = class_getInstanceMethod(NSView.class, @selector(beginDraggingSessionWithItems:event:source:));
        const IMP was = method_setImplementation(button, (IMP)one_button), drag_was = method_setImplementation(begin, (IMP)fake_drag);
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
        method_setImplementation(button, was), method_setImplementation(begin, drag_was);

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
        if (argc > 1) {
            __block bool done = false;
            [g_web takeSnapshotWithConfiguration:nil completionHandler:^(NSImage *i, NSError *e) {
                (void)e;
                [[[NSBitmapImageRep imageRepWithData:i.TIFFRepresentation] representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:@(argv[1]) atomically:YES];
                done = true;
            }];
            until(5, ^bool { return done; });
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
