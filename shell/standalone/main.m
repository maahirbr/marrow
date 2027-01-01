/* Marrow as an app of its own: one window, the default output, and the last session back on the next launch. */
#import "marrow_window.h"
#import <AudioToolbox/AudioToolbox.h>
#include <stdatomic.h>

enum { RATE = 48000, TAIL = 8 /* seconds the device runs on after a stop, for what still rings */ };

@interface MRRW01App : NSObject <NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) MRRW01Window *view;
@property (nonatomic, strong) NSTimer *rest, *saver;
@property (nonatomic) BOOL edited, running;
@property (nonatomic, copy) NSArray<NSString *> *early; /* asked for before the engine was there */
- (void)play:(BOOL)on;
- (void)play:(BOOL)on wake:(BOOL)wake;
@end

static mw_core *g_core;
static AudioUnit g_unit;
static bool g_mute; /* for tests */
static _Atomic bool g_play;
static _Atomic double g_bpm = 120;

static OSStatus render(void *ctx, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *io)
{
    (void)ctx, (void)flags, (void)ts, (void)bus;
    const mw_clock clock = {.playing = atomic_load(&g_play), .bpm = atomic_load(&g_bpm)};
    float *l = io->mBuffers[0].mData, *r = io->mBuffers[1].mData;
    mw_process(g_core, l, r, frames, &clock);
    if (g_mute) memset(l, 0, frames * sizeof *l), memset(r, 0, frames * sizeof *r);
    return noErr;
}

static bool open_device(void)
{
    if (g_unit) return true;
    const AudioComponentDescription d = {.componentType = kAudioUnitType_Output, .componentSubType = kAudioUnitSubType_DefaultOutput, .componentManufacturer = kAudioUnitManufacturer_Apple};
    const AudioStreamBasicDescription f = {
        .mSampleRate = RATE, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = (AudioFormatFlags)kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4, .mChannelsPerFrame = 2, .mBitsPerChannel = 32,
    };
    const AURenderCallbackStruct cb = {.inputProc = render};
    AudioComponent c = AudioComponentFindNext(NULL, &d);
    if (!c || AudioComponentInstanceNew(c, &g_unit) != noErr) return false;
    if (AudioUnitSetProperty(g_unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f) == noErr &&
        AudioUnitSetProperty(g_unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb) == noErr && AudioUnitInitialize(g_unit) == noErr)
        return true;
    AudioComponentInstanceDispose(g_unit);
    g_unit = NULL;
    return false;
}

static NSString *session_path(void)
{
    const char *at = getenv("MARROW_HOME");
    NSString *home = at ? @(at) : [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"Marrow"];
    [NSFileManager.defaultManager createDirectoryAtPath:home withIntermediateDirectories:YES attributes:nil error:nil];
    return [home stringByAppendingPathComponent:@"session.json"];
}

#define ME ((__bridge MRRW01App *)ctx)
static void on_changed(void *ctx) { (void)ctx; } /* the window reads the params itself */
static void on_param(void *ctx, char kind, int id, double v) { (void)kind, (void)id, (void)v; ME.edited = YES; }
static void on_edited(void *ctx) { ME.edited = YES; }
static void on_play(void *ctx, bool on) { [ME play:on]; }
static void on_tempo(void *ctx, double bpm)
{
    atomic_store(&g_bpm, bpm);
    mw_set_extra(g_core, @"bpm", @(bpm));
    ME.edited = YES;
}
static void on_resize(void *ctx, int w, int h) { (void)ctx, (void)w, (void)h; }
static void on_wake(void *ctx) { if (!atomic_load(&g_play)) [ME play:NO wake:YES]; }
static mw_transport on_transport(void *ctx) { (void)ctx; return (mw_transport){.app = true, .play = atomic_load(&g_play), .bpm = atomic_load(&g_bpm)}; }

@implementation MRRW01App

- (void)play:(BOOL)on { [self play:on wake:NO]; }
/* `wake` opens the sound output for a while without playing. */
- (void)play:(BOOL)on wake:(BOOL)wake
{
    [_rest invalidate];
    _rest = nil;
    if ((on || wake) && !_running) {
        if (!open_device() || AudioOutputUnitStart(g_unit) != noErr) {
            NSAlert *a = [[NSAlert alloc] init];
            a.messageText = @"Marrow can't open the sound output.";
            a.informativeText = @"Choose another output in System Settings, then press play again.";
            [a beginSheetModalForWindow:_window completionHandler:nil];
            return;
        }
        _running = YES;
    }
    atomic_store(&g_play, on);
    if (!on && _running) {
        __weak MRRW01App *me = self;
        _rest = [NSTimer scheduledTimerWithTimeInterval:TAIL repeats:NO block:^(NSTimer *t) {
            (void)t;
            AudioOutputUnitStop(g_unit);
            me.running = NO;
        }];
    }
}

- (void)save
{
    NSData *d = mw_save(g_core);
    if (d && [d writeToFile:session_path() atomically:YES]) _edited = NO;
}

- (void)applicationDidFinishLaunching:(NSNotification *)n
{
    (void)n;
    g_mute = getenv("MARROW_MUTE") != NULL;
    g_core = mw_create(on_changed, NULL);
    if (!g_core || !mw_activate(g_core, RATE)) {
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"Marrow can't start its engine.";
        [a runModal];
        exit(1);
    }
    NSData *last = [NSData dataWithContentsOfFile:session_path()];
    if (last) mw_load(g_core, last);
    if (_early) mw_open(g_core, _early);
    id bpm = mw_extra(g_core, @"bpm");
    if ([bpm isKindOfClass:NSNumber.class] && [bpm doubleValue] >= 20 && [bpm doubleValue] <= 300) atomic_store(&g_bpm, [bpm doubleValue]);

    const NSSize size = {MW_WIDTH, MW_HEIGHT};
    _window = [[NSWindow alloc] initWithContentRect:(NSRect){{0, 0}, size} styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"Marrow";
    _window.releasedWhenClosed = NO;
    _window.delegate = self;
    _window.contentAspectRatio = size;
    _window.contentMinSize = NSMakeSize(0.6 * MW_WIDTH, 0.6 * MW_HEIGHT);
    _window.contentMaxSize = NSMakeSize(2 * MW_WIDTH, 2 * MW_HEIGHT);
    [_window center];
    if (!getenv("MARROW_HOME")) _window.frameAutosaveName = @"Marrow";
    const mw_window_cb cb = {(__bridge void *)self, on_param, on_play, on_tempo, on_resize, on_edited, on_transport, on_wake};
    _view = mw_window_create(g_core, &cb, _window.contentView.bounds.size);
    NSView *v = mw_window_view(_view);
    v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [_window.contentView addSubview:v];
    mw_window_show(_view, true);
    [_window makeKeyAndOrderFront:nil];
    /* Saves behind the work, when nothing is being made, so saving never waits. */
    __weak MRRW01App *me = self;
    _saver = [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *t) {
        (void)t;
        const mw_status s = mw_now(g_core);
        if (me.edited && !s.busy && s.to_scan == 0) [me save];
    }];
}

- (void)applicationWillTerminate:(NSNotification *)n
{
    (void)n;
    [_saver invalidate];
    [_rest invalidate];
    if (g_unit) {
        AudioOutputUnitStop(g_unit);
        AudioUnitUninitialize(g_unit);
        AudioComponentInstanceDispose(g_unit);
    }
    if (!g_core) return;
    if (_edited) [self save];
    mw_window_destroy(_view);
    mw_destroy(g_core);
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { (void)a; return YES; }
- (BOOL)applicationSupportsSecureRestorableState:(NSApplication *)a { (void)a; return YES; }
/* Folders and sounds dropped on the Dock icon. */
- (void)application:(NSApplication *)a openURLs:(NSArray<NSURL *> *)urls
{
    (void)a;
    if (g_core) mw_open(g_core, [urls valueForKey:@"path"]);
    else _early = [urls valueForKey:@"path"];
    _edited = YES;
}

- (void)playStop:(id)s { (void)s; [self play:!atomic_load(&g_play)]; }
- (void)newPhrase:(id)s { (void)s; mw_window_act(_view, MW_NEW_PHRASE); }
- (void)newSounds:(id)s { (void)s; mw_window_act(_view, MW_NEW_SOUNDS); }
- (void)undoPhrase:(id)s { (void)s; mw_window_act(_view, MW_UNDO); }
- (void)redoPhrase:(id)s { (void)s; mw_window_act(_view, MW_REDO); }
- (void)openFolder:(id)s { (void)s; mw_window_choose(_view, false); }
- (void)openScale:(id)s { (void)s; mw_window_choose(_view, true); }
- (BOOL)validateMenuItem:(NSMenuItem *)it
{
    if (it.action == @selector(playStop:)) it.title = atomic_load(&g_play) ? @"Stop" : @"Play";
    return _window.attachedSheet == nil;
}
@end

static void menus(void)
{
    NSMenu *bar = [[NSMenu alloc] init];
    NSMenu *(^sub)(NSString *) = ^(NSString *title) {
        NSMenu *m = [[NSMenu alloc] initWithTitle:title];
        [bar addItemWithTitle:title action:nil keyEquivalent:@""].submenu = m;
        return m;
    };
    NSMenu *m = sub(@"Marrow");
    [m addItemWithTitle:@"About Marrow" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [m addItem:NSMenuItem.separatorItem];
    [m addItemWithTitle:@"Hide Marrow" action:@selector(hide:) keyEquivalent:@"h"];
    [m addItemWithTitle:@"Quit Marrow" action:@selector(terminate:) keyEquivalent:@"q"];
    m = sub(@"File");
    [m addItemWithTitle:@"Open Samples…" action:@selector(openFolder:) keyEquivalent:@"o"];
    [m addItemWithTitle:@"Load Scale…" action:@selector(openScale:) keyEquivalent:@""];
    [m addItem:NSMenuItem.separatorItem];
    [m addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    m = sub(@"Phrase");
    [m addItemWithTitle:@"Play" action:@selector(playStop:) keyEquivalent:@" "].keyEquivalentModifierMask = 0;
    [m addItem:NSMenuItem.separatorItem];
    [m addItemWithTitle:@"New Phrase" action:@selector(newPhrase:) keyEquivalent:@"n"];
    [m addItemWithTitle:@"New Sounds" action:@selector(newSounds:) keyEquivalent:@"N"];
    [m addItem:NSMenuItem.separatorItem];
    [m addItemWithTitle:@"Undo" action:@selector(undoPhrase:) keyEquivalent:@"z"];
    [m addItemWithTitle:@"Redo" action:@selector(redoPhrase:) keyEquivalent:@"Z"];
    m = sub(@"Window");
    [m addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    NSApp.mainMenu = bar;
    NSApp.windowsMenu = m;
}

int main(void)
{
    @autoreleasepool {
        static MRRW01App *app; /* the delegate is held weakly */
        [NSApplication sharedApplication];
        app = [[MRRW01App alloc] init];
        NSApp.delegate = app;
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        menus();
        [NSApp run];
    }
    return 0;
}
