/* The page posts {t, ...}:
 *   ready                 the page can take calls
 *   b, v, e {id, v}       a param's gesture
 *   do {what, a, b}       mw_do
 *   play {v}, bpm {v}     our own transport
 *   menu {id, x, y}       the scale, root, groove or bar menu, under the word that was pressed
 *   patterns {x, y}       the menu of saved patterns
 *   folder                choose samples
 *   x {id, v}             an export was pressed: id is MW_WAV.., v the bars
 *   pal {v}               the palette
 *   seen                  the first steps have been read, and never come back
 *   F {v}                 the page wants the keyboard, or is done with it
 *   Z {w, h}              the grip was dragged
 * Class names carry a prefix of their own because every plugin in a host shares one Objective-C namespace. */
#import "marrow_window.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <WebKit/WebKit.h>
#include "ui_html.h"

@interface MRRW01WebView : WKWebView
@property (nonatomic) BOOL wantKeys;
@property (nonatomic, weak) MRRW01Window *owner;
@end

@interface MRRW01Handler : NSObject <WKScriptMessageHandler>
@property (nonatomic, weak) MRRW01Window *owner;
@end

@interface MRRW01Window () <NSDraggingSource, WKNavigationDelegate>
@property (nonatomic, strong) MRRW01WebView *web;
@property (nonatomic, strong) MRRW01Handler *handler;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic) mw_core *core;
@property (nonatomic) mw_window_cb cb;
@property (nonatomic) BOOL ready, waiting; /* for an export */
@property (nonatomic) BOOL seen;
@property (nonatomic) uint64_t version;
@property (nonatomic, copy) NSString *said, *message, *ownScale;
@property (nonatomic, copy) NSArray<NSURL *> *dragged;
- (void)message:(NSDictionary *)m;
- (void)open:(NSArray<NSString *> *)paths;
@end

@implementation MRRW01WebView
/* The first click in a plugin window that isn't in front should reach the page. */
- (BOOL)acceptsFirstMouse:(NSEvent *)e { (void)e; return YES; }
/* Keys belong to the host unless the page asked for them, or the space bar would stop here and never start the DAW. */
- (void)keyDown:(NSEvent *)e { if (_wantKeys) [super keyDown:e]; else [self.nextResponder keyDown:e]; }
- (void)keyUp:(NSEvent *)e { if (_wantKeys) [super keyUp:e]; else [self.nextResponder keyUp:e]; }
- (void)flagsChanged:(NSEvent *)e { if (_wantKeys) [super flagsChanged:e]; else [self.nextResponder flagsChanged:e]; }
- (BOOL)performKeyEquivalent:(NSEvent *)e { return _wantKeys ? [super performKeyEquivalent:e] : NO; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; if (!self.window) _wantKeys = NO; }

/* Files dropped anywhere on the window. Our own exports are not taken back. */
static NSArray<NSString *> *dropped(id<NSDraggingInfo> info, id owner)
{
    if (!owner || info.draggingSource == owner) return nil;
    NSArray *urls = [info.draggingPasteboard readObjectsForClasses:@[ NSURL.class ] options:@{NSPasteboardURLReadingFileURLsOnlyKey : @YES}];
    return urls.count ? [urls valueForKey:@"path"] : nil;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)i { return dropped(i, _owner) ? NSDragOperationCopy : NSDragOperationNone; }
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)i { return dropped(i, _owner) ? NSDragOperationCopy : NSDragOperationNone; }
- (void)draggingExited:(id<NSDraggingInfo>)i { (void)i; }
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)i { return dropped(i, _owner) != nil; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)i
{
    NSArray *paths = dropped(i, _owner);
    if (!paths) return NO;
    [_owner open:paths];
    return YES;
}
- (void)concludeDragOperation:(id<NSDraggingInfo>)i { (void)i; }
@end

@implementation MRRW01Handler
- (void)userContentController:(WKUserContentController *)u didReceiveScriptMessage:(WKScriptMessage *)m
{
    (void)u;
    if ([m.body isKindOfClass:NSDictionary.class]) [self.owner message:m.body];
}
@end

static double number(id v) { return [v isKindOfClass:NSNumber.class] && isfinite([v doubleValue]) ? [v doubleValue] : 0; }

/* Where dragged-out files live for good: a DAW may play them from where they are. */
static NSString *exports(void)
{
    const char *at = getenv("MARROW_EXPORTS"); /* tests never touch the real one */
    if (at) return @(at);
    return [NSSearchPathForDirectoriesInDomains(NSMusicDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"Marrow"];
}

static NSString *seen_path(void) { return [mw_home() stringByAppendingPathComponent:@"hints-seen"]; }

@implementation MRRW01Window

- (instancetype)initWithCore:(mw_core *)core cb:(const mw_window_cb *)cb size:(NSSize)size
{
    if (!(self = [super init])) return nil;
    _core = core;
    _cb = *cb;
    _seen = [NSFileManager.defaultManager fileExistsAtPath:seen_path()];
    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    cfg.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
    _handler = [[MRRW01Handler alloc] init]; /* the web view keeps it, so it holds us weakly */
    _handler.owner = self;
    [cfg.userContentController addScriptMessageHandler:_handler name:@"marrow"];
    _web = [[MRRW01WebView alloc] initWithFrame:(NSRect){{0, 0}, size} configuration:cfg];
    _web.owner = self;
    _web.navigationDelegate = self;
    [_web registerForDraggedTypes:@[ NSPasteboardTypeFileURL ]];
    [_web loadHTMLString:[[NSString alloc] initWithBytes:ui_index_html length:ui_index_html_len encoding:NSUTF8StringEncoding] baseURL:nil];
    return self;
}

/* The page is the only one there is. */
- (void)webView:(WKWebView *)w decidePolicyForNavigationAction:(WKNavigationAction *)a decisionHandler:(void (^)(WKNavigationActionPolicy))decide
{
    (void)w;
    decide([a.request.URL.absoluteString isEqualToString:@"about:blank"] ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}
/* The web process can die on its own. The music goes on, and the page comes back. */
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)w
{
    _ready = NO;
    _web.wantKeys = NO;
    [w loadHTMLString:[[NSString alloc] initWithBytes:ui_index_html length:ui_index_html_len encoding:NSUTF8StringEncoding] baseURL:nil];
}

- (void)param:(char)kind id:(int)id value:(double)v
{
    if (id < 0 || id >= MW_PARAMS) return;
    if (kind == 'b' && id != MW_SLOT && id != MW_LEVEL && id != MW_DIFFERENT) [self editLive];
    if (kind == 'v' && id == MW_SLOT) mw_go(_core, (int)lround(v));
    else if (kind == 'v' && mw_tunes(id)) mw_tune_one(_core, id, v);
    else if (kind == 'v') mw_set(_core, id, v);
    _cb.param(_cb.ctx, kind, id, mw_get(_core, id));
}
- (void)set:(int)id to:(double)v
{
    if (mw_get(_core, id) == v) return;
    [self param:'b' id:id value:v];
    [self param:'v' id:id value:v];
    [self param:'e' id:id value:v];
}

/* A keep never changes. Changing something while one plays makes a copy of it the live phrase first. */
- (void)editLive
{
    const int slot = (int)mw_get(_core, MW_SLOT);
    if (!slot) return;
    _cb.param(_cb.ctx, 'b', MW_SLOT, slot);
    mw_edit_live(_core);
    _cb.param(_cb.ctx, 'v', MW_SLOT, 0);
    _cb.param(_cb.ctx, 'e', MW_SLOT, 0);
    _message = [NSString stringWithFormat:@"Opened in Live. Keep %d stays as it was", slot];
    _cb.edited(_cb.ctx);
}

- (void)act:(int)what a:(uint64_t)a b:(uint64_t)b
{
    if (what == MW_UNDO || what == MW_REDO || what == MW_CLEAR || (what == MW_FORGET && (int)mw_get(_core, MW_SLOT) == (int)a + 1)) [self set:MW_SLOT to:0];
    else if (what != MW_KEEP && what != MW_FORGET) [self editLive];
    mw_do(_core, what, a, b);
    _cb.edited(_cb.ctx);
}

- (void)open:(NSArray<NSString *> *)paths
{
    mw_open(_core, paths);
    _cb.edited(_cb.ctx);
}

- (void)message:(NSDictionary *)m
{
    NSString *t = m[@"t"];
    if (![t isKindOfClass:NSString.class] || !_core) return;
    const int id = (int)number(m[@"id"]);
    const double v = number(m[@"v"]);
    if ([t isEqualToString:@"ready"]) {
        _ready = YES;
        _version = 0;
        _said = nil;
        [self tick];
    } else if (t.length == 1 && strchr("bve", [t characterAtIndex:0])) {
        [self param:(char)[t characterAtIndex:0] id:id value:v];
    } else if ([t isEqualToString:@"do"]) {
        const double what = number(m[@"what"]), a = number(m[@"a"]), b = number(m[@"b"]);
        if (what >= 0 && what < MW_DOS && what != MW_DO_SCALE && what != MW_DO_GROOVE && what != MW_DO_METER && what != MW_DO_RAW && what != MW_OPEN_KEEP && a >= 0 && a < 64 && b >= 0 && b < (what == MW_EDIT ? 1 << 19 : 4096)) [self act:(int)what a:(uint64_t)a b:(uint64_t)b];
    } else if ([t isEqualToString:@"play"]) {
        _cb.play(_cb.ctx, v > 0.5);
    } else if ([t isEqualToString:@"bpm"]) {
        _cb.tempo(_cb.ctx, fmin(300, fmax(20, v)));
    } else if ([t isEqualToString:@"menu"]) {
        [self menu:id at:NSMakePoint(number(m[@"x"]), number(m[@"y"]))];
    } else if ([t isEqualToString:@"patterns"]) {
        [self show:[self patternMenu] at:NSMakePoint(number(m[@"x"]), number(m[@"y"]))];
    } else if ([t isEqualToString:@"folder"]) {
        [self choose:NO];
    } else if ([t isEqualToString:@"x"]) {
        if (_waiting || id < MW_WAV || id > MW_MIDI) return;
        _waiting = YES;
        mw_export(_core, id, (int)fmin(16, fmax(1, v)), _cb.transport(_cb.ctx).bpm);
    } else if ([t isEqualToString:@"hear"]) {
        mw_hear(_core, (int)number(m[@"a"]));
        _cb.wake(_cb.ctx);
    } else if ([t isEqualToString:@"pal"]) {
        mw_set_extra(_core, @"palette", @((int)v));
        _cb.edited(_cb.ctx);
    } else if ([t isEqualToString:@"seen"]) {
        _seen = YES;
        [NSFileManager.defaultManager createDirectoryAtPath:mw_home() withIntermediateDirectories:YES attributes:nil error:nil];
        [NSData.data writeToFile:seen_path() atomically:YES];
    } else if ([t isEqualToString:@"F"]) {
        _web.wantKeys = v > 0.5;
    } else if ([t isEqualToString:@"Z"]) {
        const double w = number(m[@"w"]), h = number(m[@"h"]);
        if (w > 0 && h > 0 && w < 20000 && h < 20000) _cb.resize(_cb.ctx, (int)lround(w), (int)lround(h));
    }
}

/* ---- menus and panels ---- */

- (NSMenu *)menuFor:(int)id
{
    if (!mw_tunes(id)) return nil;
    NSMenu *menu = [[NSMenu alloc] init];
    menu.autoenablesItems = NO;
    const int now = (int)mw_get(_core, id);
    for (int i = 0; i <= (int)MW_TABLE[id].max; i++) {
        if (id == MW_SCALE && i == 19) break; /* one's own is under the line */
        char name[128];
        mw_text(_core, id, i, name, sizeof name);
        NSMenuItem *it = [menu addItemWithTitle:@(name) action:@selector(picked:) keyEquivalent:@""];
        it.target = self;
        it.tag = id * 100 + i;
        it.state = i == now ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (id == MW_SCALE) {
        [menu addItem:NSMenuItem.separatorItem];
        if (_ownScale.length) {
            NSMenuItem *own = [menu addItemWithTitle:_ownScale action:@selector(picked:) keyEquivalent:@""];
            own.target = self;
            own.tag = id * 100 + 19;
            own.state = now == 19 ? NSControlStateValueOn : NSControlStateValueOff;
        }
        NSMenuItem *load = [menu addItemWithTitle:@"Load a .scl file…" action:@selector(loadScale:) keyEquivalent:@""];
        load.target = self;
    }
    return menu;
}
- (void)menu:(int)id at:(NSPoint)p { [self show:[self menuFor:id] at:p]; }
- (void)show:(NSMenu *)menu at:(NSPoint)p
{
    if (!_web.isFlipped) p.y = _web.bounds.size.height - p.y;
    [menu popUpMenuPositioningItem:nil atLocation:p inView:_web];
    [self letGo];
}
- (void)picked:(NSMenuItem *)it
{
    if (!_core) return;
    const int id = (int)it.tag / 100;
    for (const char *k = "bve"; *k; k++) [self param:*k id:id value:it.tag % 100];
}
- (void)loadScale:(id)sender { (void)sender; [self choose:YES]; }

- (NSMenu *)patternMenu
{
    NSMenu *menu = [[NSMenu alloc] init];
    menu.autoenablesItems = NO;
    [menu addItemWithTitle:@"Save this pattern…" action:@selector(savePattern:) keyEquivalent:@""].target = self;
    [menu addItem:NSMenuItem.separatorItem];
    NSArray *files = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:mw_patterns() error:nil] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    for (NSString *f in files) {
        if (![f.pathExtension isEqualToString:MWPattern]) continue;
        NSMenuItem *it = [menu addItemWithTitle:f.stringByDeletingPathExtension action:@selector(usePattern:) keyEquivalent:@""];
        it.target = self;
        it.representedObject = [mw_patterns() stringByAppendingPathComponent:f];
    }
    if (menu.numberOfItems > 2) [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"Open a pattern file…" action:@selector(openPattern:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Show in Finder" action:@selector(showPatterns:) keyEquivalent:@""].target = self;
    return menu;
}
- (void)usePattern:(NSMenuItem *)it { [self use:it.representedObject]; }
- (void)use:(NSString *)path
{
    if (!_core) return;
    [self editLive];
    if (mw_use_pattern(_core, path)) _cb.edited(_cb.ctx);
    else _message = @"that isn't a Marrow pattern";
}
static void make_patterns(void) { [NSFileManager.defaultManager createDirectoryAtPath:mw_patterns() withIntermediateDirectories:YES attributes:nil error:nil]; }
- (void)showPatterns:(id)sender
{
    (void)sender;
    make_patterns();
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:mw_patterns()]];
}
/* The system's own panels: they ask before one file replaces another, and can reach any folder. */
- (void)savePattern:(id)sender
{
    (void)sender;
    make_patterns();
    NSSavePanel *sp = [NSSavePanel savePanel];
    sp.directoryURL = [NSURL fileURLWithPath:mw_patterns()];
    sp.allowedContentTypes = @[ [UTType typeWithFilenameExtension:MWPattern] ];
    sp.nameFieldStringValue = @"My pattern";
    sp.message = @"Saves the rhythm without the samples";
    __weak MRRW01Window *me = self;
    [self ask:sp then:^{ if (me.core && sp.URL) mw_save_pattern(me.core, sp.URL.path); }];
}
- (void)openPattern:(id)sender
{
    (void)sender;
    NSOpenPanel *op = [NSOpenPanel openPanel];
    op.allowedContentTypes = @[ [UTType typeWithFilenameExtension:MWPattern] ];
    op.message = @"Choose a Marrow pattern";
    __weak MRRW01Window *me = self;
    [self ask:op then:^{ if (op.URL) [me use:op.URL.path]; }];
}
- (void)ask:(NSSavePanel *)panel then:(void (^)(void))go
{
    void (^done)(NSModalResponse) = ^(NSModalResponse r) { if (r == NSModalResponseOK) go(); };
    if (_web.window) [panel beginSheetModalForWindow:_web.window completionHandler:done];
    else done([panel runModal]);
}

- (void)choose:(BOOL)scale
{
    NSOpenPanel *op = [NSOpenPanel openPanel];
    op.canChooseDirectories = !scale;
    op.allowsMultipleSelection = !scale;
    op.message = scale ? @"Choose a Scala scale (.scl)" : @"Choose a folder of samples";
    __weak MRRW01Window *me = self;
    void (^done)(NSModalResponse) = ^(NSModalResponse r) {
        if (r != NSModalResponseOK || !me.core || !op.URLs.count) return;
        if (scale && ![op.URLs[0].pathExtension.lowercaseString isEqualToString:@"scl"]) me.message = @"that isn't a .scl file";
        else [me open:[op.URLs valueForKey:@"path"]];
    };
    if (_web.window) [op beginSheetModalForWindow:_web.window completionHandler:done];
    else done([op runModal]);
}

/* ---- dragging out ---- */

/* A menu or a drag takes the mouse-up, and the page would think the button is still down. */
- (void)letGo
{
    NSWindow *win = _web.window;
    if (!win) return;
    [_web mouseUp:[NSEvent mouseEventWithType:NSEventTypeLeftMouseUp location:[win convertPointFromScreen:NSEvent.mouseLocation] modifierFlags:0
                                    timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:win.windowNumber context:nil eventNumber:0 clickCount:1 pressure:0]];
}

/* Copies to their lasting place. Empty when that failed. */
- (NSArray<NSURL *> *)settle:(NSArray<NSString *> *)paths
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray *out = [NSMutableArray array];
    [fm createDirectoryAtPath:exports() withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSString *p in paths) {
        NSString *to = [exports() stringByAppendingPathComponent:p.lastPathComponent];
        if ([fm copyItemAtPath:p toPath:to error:nil]) [out addObject:[NSURL fileURLWithPath:to]];
    }
    if (out.count == paths.count) return out;
    for (NSURL *u in out) [fm removeItemAtURL:u error:nil];
    return @[];
}

- (void)exported
{
    bool busy = false;
    NSArray<NSString *> *paths = mw_exported(_core, &busy);
    if (busy) return;
    _waiting = NO;
    if (!paths.count) return; /* the core has said why */
    if (!(NSEvent.pressedMouseButtons & 1) || !_web.window) {
        _message = @"keep the button down and drag";
        return;
    }
    NSArray<NSURL *> *urls = [self settle:paths];
    if (!urls.count) {
        _message = @"can't write to Music/Marrow";
        return;
    }
    NSWindow *win = _web.window;
    const NSPoint at = [win convertPointFromScreen:NSEvent.mouseLocation], in = [_web convertPoint:at fromView:nil];
    NSMutableArray *items = [NSMutableArray array];
    for (NSUInteger i = 0; i < urls.count; i++) {
        NSDraggingItem *it = [[NSDraggingItem alloc] initWithPasteboardWriter:urls[i]];
        [it setDraggingFrame:NSMakeRect(in.x - 16 + 6 * i, in.y - 16 + 6 * i, 32, 32) contents:[NSWorkspace.sharedWorkspace iconForFile:urls[i].path]];
        [items addObject:it];
    }
    _dragged = urls;
    /* The files took a moment, so the press itself is long gone: this stands in for it. */
    NSEvent *e = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDragged location:at modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
                                windowNumber:win.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
    [_web beginDraggingSessionWithItems:items event:e source:self];
}
- (NSDragOperation)draggingSession:(NSDraggingSession *)s sourceOperationMaskForDraggingContext:(NSDraggingContext)c
{
    (void)s, (void)c;
    return NSDragOperationCopy;
}
- (void)draggingSession:(NSDraggingSession *)s endedAtPoint:(NSPoint)p operation:(NSDragOperation)op
{
    (void)s, (void)p;
    /* Dropped nowhere: the copies made for this drag go again. */
    if (op == NSDragOperationNone) for (NSURL *u in _dragged) [NSFileManager.defaultManager removeItemAtURL:u error:nil];
    _dragged = nil;
    [self letGo];
}

/* ---- the clock ---- */

- (void)tick
{
    if (!_ready || !_core) return;
    if (_waiting) [self exported];
    uint64_t version = _version;
    NSString *view = mw_view(_core, &version);
    _version = version;
    if (view) {
        NSDictionary *d = [NSJSONSerialization JSONObjectWithData:[view dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        _ownScale = [d[@"own"] isKindOfClass:NSString.class] ? d[@"own"] : nil;
        [_web evaluateJavaScript:[NSString stringWithFormat:@"marrow.view(%@)", view] completionHandler:nil];
    }
    const mw_status s = mw_now(_core);
    const mw_transport t = _cb.transport(_cb.ctx);
    NSMutableArray *p = [NSMutableArray array], *defs = [NSMutableArray array], *texts = [NSMutableArray array];
    for (int i = 0; i < MW_PARAMS; i++) {
        [p addObject:@(mw_get(_core, i))];
        [defs addObject:@(MW_TABLE[i].def)];
        if (i > MW_LEVEL) continue;
        char text[64];
        mw_text(_core, i, mw_get(_core, i), text, sizeof text);
        [texts addObject:@(text)];
    }
    NSMutableArray *kept = [NSMutableArray array];
    for (int i = 0; i < 5; i++) {
        double v[MW_KEPT];
        NSMutableArray *k = [NSMutableArray array];
        for (int n = mw_slot_knobs(_core, i, v), j = 0; j < n; j++) [k addObject:@(v[j])];
        [kept addObject:k];
    }
    NSString *note = mw_message(_core) ?: _message ?: @"";
    _message = nil;
    id pal = mw_extra(_core, @"palette");
    NSDictionary *d = @{
        @"p" : p, @"k" : kept, @"seen" : @(_seen), @"defs" : defs, @"texts" : texts, @"pos" : @(isfinite(s.position) ? s.position : -1), @"slot" : @(s.slot),
        @"bpm" : @(isfinite(t.bpm) ? t.bpm : 120), @"app" : @(t.app), @"host" : @(t.host), @"play" : @(t.play), @"scan" : @(s.scanned), @"of" : @(s.to_scan),
        @"fail" : @(s.failed), @"exp" : @(_waiting), @"pal" : [pal isKindOfClass:NSNumber.class] ? pal : @0, @"msg" : note,
    };
    NSString *json = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:d options:NSJSONWritingSortedKeys error:nil] encoding:NSUTF8StringEncoding];
    if (!json || [json isEqualToString:_said]) return;
    _said = json;
    [_web evaluateJavaScript:[NSString stringWithFormat:@"marrow.tick(%@)", json] completionHandler:nil];
}

- (void)show:(BOOL)on
{
    _web.hidden = !on;
    if (!on) _web.wantKeys = NO;
    [_timer invalidate];
    _timer = nil;
    if (!on) return;
    __weak MRRW01Window *me = self;
    _timer = [NSTimer timerWithTimeInterval:1.0 / 30 repeats:YES block:^(NSTimer *t) { (void)t; [me tick]; }];
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
}

- (void)teardown
{
    [self show:NO];
    _core = NULL;
    _handler.owner = nil;
    _web.owner = nil;
    _web.navigationDelegate = nil;
    [_web.configuration.userContentController removeScriptMessageHandlerForName:@"marrow"];
    [_web stopLoading];
    [_web removeFromSuperview];
}
@end

MRRW01Window *mw_window_create(mw_core *core, const mw_window_cb *cb, NSSize size) { return [[MRRW01Window alloc] initWithCore:core cb:cb size:size]; }
void mw_window_destroy(MRRW01Window *w) { [w teardown]; }
NSView *mw_window_view(MRRW01Window *w) { return w.web; }
void mw_window_show(MRRW01Window *w, bool on) { [w show:on]; }
void mw_window_act(MRRW01Window *w, int what) { [w act:what a:0 b:0]; }
void mw_window_choose(MRRW01Window *w, bool scale) { [w choose:scale]; }
void mw_window_fit(uint32_t *w, uint32_t *h)
{
    const double s = fmin(2, fmax(0.6, fmin(*w / (double)MW_WIDTH, *h / (double)MW_HEIGHT)));
    *w = (uint32_t)lround(s * MW_WIDTH);
    *h = (uint32_t)lround(s * MW_HEIGHT);
}
