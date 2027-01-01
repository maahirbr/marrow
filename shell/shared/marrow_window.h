/* Marrow's window: a web view with ui/index.html, the same in the app and the plugin. Main thread only. */
#ifndef MARROW_WINDOW_H
#define MARROW_WINDOW_H
#import "marrow_core.h"
#import <Cocoa/Cocoa.h>

enum { MW_WIDTH = 900, MW_HEIGHT = 608 }; /* its size at 100 % */

typedef struct {
    bool app;     /* the standalone app, which owns the tempo */
    bool host;    /* the host's transport is running */
    bool play;    /* our own is */
    double bpm;
} mw_transport;

typedef struct {
    void *ctx;
    /* kind is 'b' when a gesture begins, 'v' for a value and 'e' when it ends. The core is already set. */
    void (*param)(void *ctx, char kind, int id, double v);
    void (*play)(void *ctx, bool on);
    void (*tempo)(void *ctx, double bpm);
    void (*resize)(void *ctx, int w, int h);
    void (*edited)(void *ctx); /* the project changed in a way no param shows */
    mw_transport (*transport)(void *ctx);
    void (*wake)(void *ctx); /* there is something to hear though nothing plays */
} mw_window_cb;

@interface MRRW01Window : NSObject
@end
MRRW01Window *mw_window_create(mw_core *core, const mw_window_cb *cb, NSSize size);
void mw_window_destroy(MRRW01Window *w); /* before the core goes */
NSView *mw_window_view(MRRW01Window *w);
void mw_window_show(MRRW01Window *w, bool on);
/* What a button in the page does, for the app's menus. */
void mw_window_act(MRRW01Window *w, int what);
void mw_window_choose(MRRW01Window *w, bool scale);
/* Fits a size to the window's shape, 60 to 200 %. */
void mw_window_fit(uint32_t *w, uint32_t *h);
#endif
