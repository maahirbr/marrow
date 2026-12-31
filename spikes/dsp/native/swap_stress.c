// Spike 3, the thread half: can the worker replace a phrase while the audio thread plays it?
// The protocol from docs/DSP_RESEARCH.md section 4.4, run hard under ThreadSanitizer and
// AddressSanitizer. `NAIVE=1` frees the old phrase at once, to prove the checks catch it.
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

enum { WORDS = 4096, BLOCK = 128, XFADE = 480 };

typedef struct Node {
    struct Node *next; // worker only
    uint64_t id;
    uint64_t body[WORDS]; // every word holds `id`, so a freed or half-built phrase shows
} Node;

static _Atomic(Node *) g_active, g_hp[2];
static Node *g_retired; // worker only
static int g_live, g_peak_build, g_peak_swept; // worker only
static uint64_t g_ids;
static bool g_naive;

// What the audio thread remembers between blocks.
typedef struct {
    Node *cur, *old;
    int ix, xfade;
    uint64_t swaps, retries_lost, reads, bad;
} Rt;

static void rt_block(Rt *rt) {
    if (rt->xfade == 0 && atomic_load_explicit(&g_active, memory_order_acquire) != rt->cur) {
        int slot = rt->ix ^ 1;
        Node *got = NULL;
        for (int t = 0; t < 2 && !got; t++) {
            Node *c = atomic_load(&g_active);
            atomic_store(&g_hp[slot], c);
            if (atomic_load(&g_active) == c) got = c;
        }
        if (got && got != rt->cur) {
            rt->old = rt->cur;
            rt->cur = got;
            rt->ix = slot;
            rt->xfade = rt->old ? XFADE : 0;
            rt->swaps++;
        } else {
            // Never read, so nothing to keep: try again next block.
            atomic_store(&g_hp[slot], NULL);
            rt->retries_lost += !got;
        }
    }
    for (int i = 0; i < BLOCK; i++) {
        uint64_t k = (rt->reads++ * 37) % WORDS;
        if (rt->cur) rt->bad += rt->cur->body[k] != rt->cur->id;
        if (rt->xfade) {
            rt->bad += rt->old->body[k] != rt->old->id;
            if (--rt->xfade == 0) {
                rt->old = NULL;
                atomic_store(&g_hp[rt->ix ^ 1], NULL);
            }
        }
    }
}

static void drop(Node *n) {
    for (int i = 0; i < WORDS; i++) n->body[i] = ~0ull;
    free(n);
    g_live--;
}

static void sweep(void) {
    Node *a = atomic_load(&g_active), *h0 = atomic_load(&g_hp[0]), *h1 = atomic_load(&g_hp[1]);
    for (Node **p = &g_retired; *p;) {
        Node *n = *p;
        if (n != a && n != h0 && n != h1) *p = n->next, drop(n);
        else p = &n->next;
    }
    if (g_live > g_peak_swept) g_peak_swept = g_live;
}

static void publish(void) {
    Node *n = malloc(sizeof *n);
    n->id = ++g_ids;
    for (int i = 0; i < WORDS; i++) n->body[i] = n->id;
    if (++g_live > g_peak_build) g_peak_build = g_live;
    Node *old = atomic_exchange(&g_active, n);
    if (old && g_naive) drop(old);
    else if (old) old->next = g_retired, g_retired = old;
    sweep();
}

static _Atomic bool g_stop, g_pause, g_paused;

static void *audio_thread(void *arg) {
    Rt *rt = arg;
    while (!atomic_load(&g_stop)) {
        if (atomic_load(&g_pause)) {
            atomic_store(&g_paused, true);
            usleep(50);
            continue;
        }
        atomic_store(&g_paused, false);
        rt_block(rt);
    }
    return NULL;
}

int main(void) {
    g_naive = getenv("NAIVE") != NULL;
    Rt rt = {0};
    pthread_t t;
    publish();
    pthread_create(&t, NULL, audio_thread, &rt);

    // 10,000 swaps while playing, at uneven times.
    for (int i = 0; i < 10000; i++) {
        publish();
        if (i % 3 == 0) usleep((unsigned)(i * 7 % 60));
    }
    int peak_play = g_peak_build, swept_play = g_peak_swept;
    uint64_t swaps_play = 0;

    // The DAW stops calling, at 200 random moments, often mid-crossfade. "New phrase" is pressed 500 times each.
    g_peak_build = g_peak_swept = 0;
    int mid_fade = 0;
    for (int r = 0; r < 200; r++) {
        atomic_store(&g_pause, true);
        while (!atomic_load(&g_paused)) usleep(20);
        if (r == 0) swaps_play = rt.swaps;
        mid_fade += rt.xfade > 0;
        for (int i = 0; i < 500; i++) publish();
        atomic_store(&g_pause, false);
        while (atomic_load(&g_paused)) usleep(20);
        usleep((unsigned)(r * 13 % 90));
        publish();
    }
    atomic_store(&g_stop, true);
    pthread_join(t, NULL);

    // Deactivate: the audio thread is gone, so let go of everything.
    atomic_store(&g_hp[0], NULL), atomic_store(&g_hp[1], NULL);
    Node *last = atomic_exchange(&g_active, NULL);
    last->next = g_retired, g_retired = last;
    sweep();

    printf("published %llu, picked up %llu while playing and %llu in all, lost races %llu\n", g_ids, swaps_play, rt.swaps, rt.retries_lost);
    printf("paused mid-crossfade %d of 200\n", mid_fade);
    printf("most phrases alive: playing %d (after sweep %d), paused %d (after sweep %d)\n", peak_play, swept_play, g_peak_build, g_peak_swept);
    printf("bad reads %llu of %llu, left alive at the end %d\n", rt.bad, rt.reads, g_live);
    bool ok = rt.bad == 0 && g_live == 0 && swept_play <= 3 && g_peak_swept <= 3 && peak_play <= 4 && g_peak_build <= 4 && rt.swaps > 100;
    puts(ok ? "PASS" : "FAIL");
    return !ok;
}
