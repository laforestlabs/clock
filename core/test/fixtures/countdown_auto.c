/* Private registry linked before libmirrorcore.a. The consumer, chooser and
 * blitter are real; only the font inputs differ from the shipped registry. */
#include <stdio.h>
#include <string.h>

#include "mirror/render.h"

static const uint8_t widths[11] = {1,1,1,1,1,1,1,1,1,1,1};
static const uint16_t uniform[11] = {0};
static const ml_font a = {
    .name = "A", .family = "A", .role = ML_FONT_DIGITS, .first = '0', .count = 11,
    .height = 3, .gap = 1, .planes = 1, .widths = widths,
    .offsets = (const uint16_t[11]){['9' - '0'] = 3},
    .bitmap = (const uint8_t[]){0x80,0,0, 0,0,0x80}
};
static const ml_font b = {
    .name = "B", .family = "B", .role = ML_FONT_DIGITS, .first = '0', .count = 11,
    .height = 3, .gap = 1, .planes = 1, .widths = widths, .offsets = uniform,
    .bitmap = (const uint8_t[]){0x80,0x80,0}
};
static const ml_font c = {
    .name = "C", .family = "C", .role = ML_FONT_DIGITS, .first = '1', .count = 10,
    .height = 4, .gap = 1, .planes = 1, .widths = widths, .offsets = uniform,
    .bitmap = (const uint8_t[]){0x80,0x80,0x80,0x80}
};
const ml_font *const ml_font_registry[] = {&a, &b, &c};
const int ml_font_registry_count = sizeof(ml_font_registry) / sizeof(ml_font_registry[0]);

int main(void)
{
    ml_widget w = {.type = ML_W_COUNTDOWN, .visible = true, .auto_font = true,
                   .font = "B", .scale = 1, .rect = ML_RECT(0,0,20,4),
                   .color = ml_white, .until_s = 1798761600};
    ml_model m = {.now.valid = true};
    ml_rgb pixels[20*4];
    ml_canvas frame;
    ml_canvas_init(&frame, 20, 4, pixels);
    enum { start = 11*3600 + 11*60 + 11 };
    /* No face carries the day suffix or '!'. Only the digit-free literal
     * format may select C, which would silently drop a zero from any time. */
    const struct { int seconds; const char *format; const ml_font *want; const char *text; } cases[] = {
        {start, NULL, &a, "11:11:11"}, {start+8, NULL, &a, "11:11:19"}, {86400, NULL, NULL, ""},
        {start, "%H:%M:%S", &a, "11:11:11"}, {start+8, "%H:%M:%S", &a, "11:11:19"},
        {start, ":", &c, ":"}, {start, "%S!", NULL, ""}
    };
    for (size_t i = 0; i < sizeof(cases)/sizeof(cases[0]); i++) {
        const int seconds = cases[i].seconds;
        if (cases[i].format) {
            w.type = ML_W_CLOCK;
            strcpy(w.format, cases[i].format);
            m.now.hour = seconds / 3600;
            m.now.minute = seconds / 60 % 60;
            m.now.second = seconds % 60;
        } else {
            w.type = ML_W_COUNTDOWN;
            m.now.epoch_s = w.until_s - seconds;
            m.now.second = (int)(m.now.epoch_s % 60);
        }
        int scale = 0;
        const ml_font *f = ml_widget_resolve_font(&w, &m, &scale);
        if (f != cases[i].want || (f && scale != ML_SCALE_1X)) {
            fprintf(stderr, "Auto %s at %d seconds: selected %s/%d\n",
                    cases[i].format ? cases[i].format : "countdown", seconds, f ? f->name : "(none)", scale);
            return 1;
        }
        ml_canvas_clear(&frame, ml_black);
        ml_render_widget(&w, &m, &frame);
        const int len = (int)strlen(cases[i].text);
        for (int y = 0; y < frame.h; y++) {
            for (int x = 0; x < frame.w; x++) {
                const int ch = x / 2;
                const int value = !(x % 2) && ch < len &&
                    (cases[i].want == &c || y == (cases[i].text[ch] == '9' ? 2 : 0)) ? 255 : 0;
                const ml_rgb p = ml_canvas_get(&frame, x, y);
                if (p.r != value || p.g != value || p.b != value) {
                    fprintf(stderr, "Auto %s at %d seconds: wrong pixel (%d,%d)\n",
                            cases[i].format ? cases[i].format : "countdown", seconds, x, y);
                    return 1;
                }
            }
        }
    }
    puts("clock/countdown Auto: repertoire ink, missing zero and literal coverage passed");
    return 0;
}
