// One program shows pictures. Any number of others look at them live, in the same memory.
// Each function is used by one thread at a time for the same board.
#ifndef SHARE_LIVE_DATA_H
#define SHARE_LIVE_DATA_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct LiveBoard LiveBoard;

// An area in pixels, from the top left of the picture.
typedef struct { int32_t x, y, w, h; } LiveArea;

// What every reader is told about a picture, apart from its pixels.
typedef struct {
    uint64_t shown_at;       // when the screen showed it, in nanoseconds on the computer's own clock (sound uses the same one)
    double left, top;        // where its top left corner is on the desktop, in points
    double scale;            // how many pixels one point is
    uint64_t source;         // which display or window it is
    uint64_t left_out;       // the number of the list of what was left out when this very picture was made
    uint32_t width, height;  // in pixels
    uint32_t missed;         // how many pictures were lost since the one before
    uint32_t rest;           // 0
} LivePictureNote;

// Pixels as a screen capture gives them and a video encoder takes them: NV12, Rec. 709, video range
// (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange).
typedef struct {
    const uint8_t *light;    // one byte for each pixel
    size_t light_bytes, light_row;
    const uint8_t *colour;   // two bytes for every two by two pixels
    size_t colour_bytes, colour_row;
    const LiveArea *changed; // where it may differ from the picture before
    size_t changed_count;
    const LiveArea *cover;   // what must be black before anybody can see it
    size_t cover_count;
    const uint8_t *note;
    size_t note_bytes;
    uint64_t true_at;        // when it was shown, on the same clock
    bool look_everywhere;    // compare every piece: a picture was missed, so nobody knows what changed in it
    bool note_is_news;       // make a new look even if no pixel changed
} LivePicture;

typedef struct {
    uint64_t number;         // the newest look. It stays the same when nothing really changed. 0: this could not be shown
    uint32_t looked_at;      // how many pieces were compared
    uint32_t changed;        // how many of them had really changed
} LiveShown;

// A board for pictures of this size. `looks` is how many looks back stay readable at most, 2 or more. Looks are numbered
// from `after` + 1: a board that takes another one's place goes on where that one stopped. NULL if it can't be made.
LiveBoard *live_board_new(uint32_t width, uint32_t height, uint32_t looks, uint32_t note_bytes, uint64_t after);
LiveShown live_board_show(LiveBoard *board, const LivePicture *picture);
// Says the newest look is still right, though nothing changed.
void live_board_still_true(LiveBoard *board, uint64_t when);
// Whether anything in an area changed after that look.
bool live_board_changed_after(const LiveBoard *board, LiveArea area, uint64_t number);
// Gives another program the right to look, over a Unix socket, beside one line of text. 0, or the system's error number.
int32_t live_board_hand_over(const LiveBoard *board, int32_t socket, const uint8_t *line, size_t line_bytes);
// How much memory it takes now, in bytes.
size_t live_board_memory(const LiveBoard *board);
// Ends it: every reader is told, and what they could see is wiped.
void live_board_end(LiveBoard *board);

#endif
