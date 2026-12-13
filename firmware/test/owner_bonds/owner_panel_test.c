#include <assert.h>
#include <string.h>
#include "mirror/font.h"
#include "net/owner_panel.h"
#include "panel_platform.h"

extern const ml_font ml_font_display_thin9;
const ml_font *const ml_font_registry[] = { &ml_font_display_thin9 };
const int ml_font_registry_count = 1;
static int64_t now;
int64_t esp_timer_get_time(void) { return now; }

static int lit(const uint8_t *pixels, int w, int x, int y)
{
    const uint8_t *p = pixels + 3 * (y * w + x);
    return p[0] || p[1] || p[2];
}

static void check_readability(const uint8_t *pixels, int w, int h)
{
    int last_label = -1, first_digit = h, last_digit = -1;
    for (int y = 0; y < h; ++y) for (int x = 0; x < w; ++x) {
        if (!lit(pixels, w, x, y)) continue;
        assert(x >= 2 && x < w - 2 && y >= 2 && y < h - 2);
        const uint8_t *p = pixels + 3 * (y * w + x);
        if (p[0] != p[2]) { last_label = y; continue; }
        if (y < first_digit) first_digit = y;
        last_digit = y;
    }
    assert(last_label >= 0 && last_digit >= first_digit);
    assert(first_digit - last_label - 1 >= 4);
    int runs = 0, prev = -1, group_gap = 0, previous_ink = 0;
    for (int x = 0; x < w; ++x) {
        int ink = 0;
        for (int y = first_digit; y <= last_digit; ++y) ink |= lit(pixels, w, x, y);
        if (ink && !previous_ink) {
            if (runs) assert(x - prev - 1 >= 2);
            if (++runs == 4) group_gap = x - prev - 1;
        }
        if (ink) prev = x;
        previous_ink = ink;
    }
    assert(runs == 6 && group_gap >= 5);
}

int main(void)
{
    enum { W = 64, H = 32, BYTES = W * H * 3, DETAIL = (H / 2) * W * 3 };
    ml_rgb ordinary[W * H];
    ml_canvas normal;
    assert(ml_canvas_init(&normal, W, H, ordinary));
    for (unsigned i = 0; i < W * H; ++i) ordinary[i] = ML_RGB(i, i >> 2, i >> 4);
    uint8_t scratch[BYTES], expected[BYTES], first[BYTES];
    ml_canvas_export_rgb888(&normal, 255, expected);
    assert(owner_panel_export(&normal, scratch) && !memcmp(scratch, expected, BYTES));

    const int64_t end = OWNER_WINDOW_US;
    owner_panel_show(OWNER_SCREEN_PIN, 12345, end);
    assert(!owner_panel_export(&normal, scratch));
    memcpy(first, scratch, BYTES);
    memset(scratch, 0xac, BYTES); /* private screen must not contain a prior picture, either */
    assert(!owner_panel_export(&normal, scratch) && !memcmp(scratch, first, BYTES));
    owner_panel_show(OWNER_SCREEN_PIN, 987654, end);
    assert(!owner_panel_export(&normal, scratch));
    assert(memcmp(scratch + DETAIL, first + DETAIL, BYTES - DETAIL)); /* digits really render */

    owner_panel_show(OWNER_SCREEN_CHECK, 12345, end);
    assert(!owner_panel_export(&normal, scratch));
    assert(memcmp(scratch, first, DETAIL)); /* separate visible purpose from Bluetooth PIN */
    assert(!memcmp(scratch + DETAIL, first + DETAIL, BYTES - DETAIL));
    const unsigned samples[] = {0, 111111, 888888, 123456, 789};
    for (size_t i = 0; i < sizeof(samples) / sizeof(*samples); ++i) {
        owner_panel_show(OWNER_SCREEN_CHECK, samples[i], end);
        assert(!owner_panel_export(&normal, scratch));
        check_readability(scratch, W, H);
        owner_panel_show(OWNER_SCREEN_PIN, samples[i], end);
        assert(!owner_panel_export(&normal, scratch));
        check_readability(scratch, W, H);
    }
    now = end;
    assert(owner_panel_export(&normal, scratch));
    assert(!memcmp(scratch, expected, BYTES)); /* every sampleable byte is ordinary content */
    owner_panel_show(OWNER_SCREEN_PIN, 543210, end + 1);
    assert(!owner_panel_export(&normal, scratch));
    owner_panel_show(OWNER_SCREEN_OFF, 0, 0);
    assert(owner_panel_export(&normal, scratch) && !memcmp(scratch, expected, BYTES));
    return 0;
}
