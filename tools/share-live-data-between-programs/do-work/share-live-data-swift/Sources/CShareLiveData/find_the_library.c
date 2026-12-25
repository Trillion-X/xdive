// Finds libshare_live_data.dylib the first time a board is made, and passes every call on to it. Without the library no
// board can be made, so nothing else is ever called.
#include "share_live_data.h"
#include <dlfcn.h>
#include <pthread.h>
#include <stdlib.h>

#define CALLS(X) \
    X(LiveBoard *, live_board_new, (uint32_t, uint32_t, uint32_t, uint32_t, uint64_t)) \
    X(LiveShown, live_board_show, (LiveBoard *, const LivePicture *)) \
    X(void, live_board_still_true, (LiveBoard *, uint64_t)) \
    X(bool, live_board_changed_after, (const LiveBoard *, LiveArea, uint64_t)) \
    X(int32_t, live_board_hand_over, (const LiveBoard *, int32_t, const uint8_t *, size_t)) \
    X(size_t, live_board_memory, (const LiveBoard *)) \
    X(void, live_board_end, (LiveBoard *))

static struct {
#define X(answer, name, takes) answer (*name) takes;
    CALLS(X)
#undef X
} library;
static bool found;

static void find(void) {
    void *l = NULL;
#ifdef DEBUG
    const char *named = getenv("SHARE_LIVE_DATA_LIBRARY");
    if (named) l = dlopen(named, RTLD_NOW | RTLD_LOCAL);
#endif
    if (!l) l = dlopen("@rpath/libshare_live_data.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!l) return;
    bool all = true;
#define X(answer, name, takes) all = (*(void **)&library.name = dlsym(l, #name)) != NULL && all;
    CALLS(X)
#undef X
    found = all;
}

LiveBoard *live_board_new(uint32_t width, uint32_t height, uint32_t looks, uint32_t note_bytes, uint64_t after) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, find);
    return found ? library.live_board_new(width, height, looks, note_bytes, after) : NULL;
}
LiveShown live_board_show(LiveBoard *board, const LivePicture *picture) { return library.live_board_show(board, picture); }
void live_board_still_true(LiveBoard *board, uint64_t when) { library.live_board_still_true(board, when); }
bool live_board_changed_after(const LiveBoard *board, LiveArea area, uint64_t number) { return library.live_board_changed_after(board, area, number); }
int32_t live_board_hand_over(const LiveBoard *board, int32_t socket, const uint8_t *line, size_t line_bytes) { return library.live_board_hand_over(board, socket, line, line_bytes); }
size_t live_board_memory(const LiveBoard *board) { return library.live_board_memory(board); }
void live_board_end(LiveBoard *board) { library.live_board_end(board); }
