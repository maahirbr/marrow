/* One instance of Marrow, without a window or a host: the engine, the worker thread and the knobs. The CLAP plugin
 * and the standalone app both sit on this. "Audio" calls are for the audio thread and never lock or allocate, apart
 * from the first one on a new thread. "Main" calls are for the main thread and return at once unless said otherwise. */
#ifndef MARROW_CORE_H
#define MARROW_CORE_H
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>

/* Ids are stored in saved projects. Never reorder them, only append. */
enum {
    MW_DENSITY, MW_BREAK, MW_SIZE, MW_PITCH, MW_MORPH, MW_DRIFT, MW_GHOST_LEVEL, MW_LEVEL,
    MW_GHOST, MW_FILL, MW_SLOT, MW_SCALE, MW_ROOT, MW_SWING, MW_GROOVE,
    MW_METER, MW_RAW,
    MW_JUMP_DENSITY, MW_JUMP_BREAK, MW_JUMP_SIZE, MW_JUMP_PITCH, MW_JUMP_MORPH, MW_JUMP_DRIFT, /* how far the first six jump by themselves */
    MW_RATE, MW_SHAPE, MW_DIFFERENT, MW_PARAMS
};
typedef struct {
    const char *key; /* its name in a saved project */
    const char *name;
    double max, def; /* every minimum is 0 */
    bool stepped;
} mw_param;
extern const mw_param MW_TABLE[MW_PARAMS];

/* What `mw_do` takes: marrow_do's numbers. A new phrase is as different as MW_DIFFERENT says. An edit's `a` is the layer, + 32 to go on with the last edit, and
 * its `b` step + 32 * op + 256 * value. */
enum {
    MW_NEW_PHRASE, MW_NEW_SOUNDS, MW_UNDO, MW_REDO, MW_DO_SCALE, MW_HOLD, MW_KEEP, MW_FORGET, MW_EDIT, MW_DROP, MW_CLEAR,
    MW_OPEN_KEEP, MW_REROLL, MW_TRIM, MW_DO_GROOVE, MW_MIX, MW_BEAT, MW_DO_METER, MW_DO_RAW, MW_DOS
};
enum { MW_KEPT = 18 }; /* how many knobs a keep remembers */
enum { MW_WAV, MW_STEMS, MW_MIDI };

typedef struct {
    bool playing;
    bool synced; /* `beats` is good. Otherwise the engine keeps its own time. */
    double bpm, beats;
} mw_clock;

typedef struct mw_core mw_core;

/* `changed` is called from any thread, the audio thread too, when knobs moved that nobody turned: by an undo, a saved
 * project, or going to a keep. */
mw_core *mw_create(void (*changed)(void *ctx), void *ctx);
void mw_destroy(mw_core *c); /* waits for the worker's current job */

/* ---- Main ---- */
bool mw_activate(mw_core *c, double rate); /* audio must be stopped */
void mw_deactivate(mw_core *c);            /* audio must be stopped */
double mw_get(const mw_core *c, int id);   /* any thread */
void mw_set(mw_core *c, int id, double v); /* any thread. Follow with mw_tune, off the audio thread, after one that `mw_tunes` */
bool mw_tunes(int id);                     /* the phrase is built on it: the scale, the root, the groove, the bar, and whether it is in key */
void mw_tune(mw_core *c);
void mw_tune_one(mw_core *c, int id, double v); /* sets just that one, whatever the others are in the live phrase */
void mw_text(const mw_core *c, int id, double v, char *out, size_t cap);
void mw_do(mw_core *c, int what, uint64_t a, uint64_t b);
/* A keep remembers the knobs it was kept with, all but Level. Going to a slot brings its own, and going back to the live
 * phrase brings back those. The engine changes to them on the bar line, with the phrase. Any thread, and it never waits. */
void mw_go(mw_core *c, int slot);
void mw_hear(mw_core *c, int layer);       /* plays one of the phrase's samples once, by itself, while nothing plays */
bool mw_edit_live(mw_core *c);             /* when a keep is playing, makes a copy of it the live phrase, knobs and all */
int mw_slot_knobs(mw_core *c, int slot, double out[MW_KEPT]); /* density first, then break. 0 when it has none of its own */
/* A pattern is the rhythm of a phrase without its samples, in a file of its own. `save` takes what is being heard. `use` puts
 * one on the live phrase and returns the swing it was saved with, or -1 when the file isn't one. */
extern NSString *const MWPattern;          /* its file's extension */
NSString *mw_patterns(void);               /* the folder they are listed from */
void mw_save_pattern(mw_core *c, NSString *path);
bool mw_use_pattern(mw_core *c, NSString *path); /* false when it isn't one */
NSString *mw_home(void);                   /* the folder for Marrow's own files */
void mw_open(mw_core *c, NSArray<NSString *> *paths); /* folders, sound files or one .scl */
void mw_export(mw_core *c, int kind, int bars, double bpm);
/* The files of the last export that finished, or nil while one is running or if it failed. They last until the next. */
NSArray<NSString *> *mw_exported(mw_core *c, bool *busy);
bool mw_wait(mw_core *c, double seconds); /* blocks until what was asked for can be heard. Any thread but the worker */
NSData *mw_save(mw_core *c);              /* waits for the worker, 5 s at most */
bool mw_load(mw_core *c, NSData *data);
/* Small things saved with the project, such as the palette. JSON values only. */
id mw_extra(mw_core *c, NSString *key);
void mw_set_extra(mw_core *c, NSString *key, id value);
extern NSString *const MWFolder; /* the key of the open folder: an array of paths */

/* For the window: JSON of everything drawn, when it is newer than `*version`, else nil. */
NSString *mw_view(mw_core *c, uint64_t *version);
typedef struct {
    double position; /* steps since the song's start, -1 when stopped */
    int slot;        /* being heard */
    double bpm;
    int scanned, to_scan; /* 0, 0 when no scan is running */
    bool busy;       /* a phrase is being made */
    bool failed;     /* the engine hit a fault and is silent */
} mw_status;
mw_status mw_now(mw_core *c);
NSString *mw_message(mw_core *c); /* something the user should know, once, or nil */

/* ---- Audio ---- */
void mw_process(mw_core *c, float *l, float *r, uint32_t frames, const mw_clock *clock);
#endif
