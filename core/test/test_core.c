/*
 * test_core.c - unit tests plus golden-image regression tests.
 *
 * Run from the core directory: make -f Makefile.host test
 *
 * The golden tests hash the exported RGB888 frame at each layout's own
 * brightness — the bytes the designer's preview draws, so any change in glyphs,
 * gamma, layout parsing, or widget drawing shows up immediately. (The device is
 * sent the same frame at full scale and dims in the driver; `mirror-cli --dump`
 * writes that form, which is what the device diff compares.) On a mismatch the
 * actual frame is written to out/ as a PNG so the difference can be inspected
 * rather than guessed at.
 *
 * To accept intentional rendering changes:
 *     MIRROR_UPDATE_GOLDEN=1 make -f Makefile.host test
 */
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "mirror/json.h"
#include "mirror/mirror.h"
#include "mirror/mock.h"
#include "mirror_ffi.h"
#include "png_write.h"

static int g_checks;
static int g_fails;
static const char *g_group = "";

static void check(bool ok, const char *what, int line)
{
    g_checks++;
    if (!ok) {
        g_fails++;
        printf("  FAIL  [%s:%d] %s\n", g_group, line, what);
    }
}

#define CHECK(ok, what) check((ok), (what), __LINE__)

static void group(const char *name)
{
    g_group = name;
    printf("%s\n", name);
}

/* ------------------------------------------------------------- utilities */

static uint64_t fnv1a(const uint8_t *data, size_t n)
{
    uint64_t h = 1469598103934665603ULL;
    for (size_t i = 0; i < n; i++) {
        h ^= data[i];
        h *= 1099511628211ULL;
    }
    return h;
}

static char *read_file(const char *path, size_t *out_len)
{
    FILE *fp = fopen(path, "rb");
    if (!fp) return NULL;

    fseek(fp, 0, SEEK_END);
    long size = ftell(fp);
    fseek(fp, 0, SEEK_SET);
    if (size < 0) { fclose(fp); return NULL; }

    char *buf = (char *)malloc((size_t)size + 1);
    if (!buf) { fclose(fp); return NULL; }

    size_t got = fread(buf, 1, (size_t)size, fp);
    fclose(fp);
    buf[got] = '\0';
    if (out_len) *out_len = got;
    return buf;
}

/* ------------------------------------------------------------ unit tests */

static void test_color(void)
{
    group("color");

    ml_rgb c;
    CHECK(ml_color_parse("#FF8000", &c) && c.r == 255 && c.g == 128 && c.b == 0,
          "six digit hex");
    CHECK(ml_color_parse("FF8000", &c) && c.r == 255, "hex without leading hash");
    /* A nibble must expand to 0xFF, not 0xF0, or bright colours come out dim. */
    CHECK(ml_color_parse("#F80", &c) && c.r == 255 && c.g == 136 && c.b == 0,
          "three digit hex expands per nibble");
    CHECK(ml_color_parse("cyan", &c) && c.r == 0 && c.g == 255 && c.b == 255,
          "named colour");
    CHECK(ml_color_parse("CYAN", &c), "named colour is case insensitive");
    CHECK(!ml_color_parse("#GGGGGG", &c), "invalid hex rejected");
    CHECK(!ml_color_parse("chartreuse", &c), "unknown name rejected");

    /* Whitespace is measured off both ends, and used to be honoured on the
     * leading side only, so "red " failed where " red" worked. */
    CHECK(ml_color_parse(" red", &c) && c.r == 255 && c.g == 0, "leading space ignored");
    CHECK(ml_color_parse("red ", &c) && c.r == 255 && c.g == 0, "trailing space ignored");
    CHECK(ml_color_parse("  RED  ", &c) && c.r == 255, "space around a named colour");
    CHECK(ml_color_parse("#00FF00 ", &c) && c.g == 255, "trailing space after hex");
    CHECK(!ml_color_parse("red x", &c), "a trailing word is still rejected");

    CHECK(ml_gamma8(0) == 0, "gamma maps 0 to 0");
    CHECK(ml_gamma8(255) == 255, "gamma maps 255 to 255");

    bool monotonic = true;
    for (int i = 1; i < 256; i++) {
        if (ml_gamma8((uint8_t)i) < ml_gamma8((uint8_t)(i - 1))) monotonic = false;
    }
    CHECK(monotonic, "gamma is monotonic");
    /* 50 percent perceptual lightness is about 18 percent linear luminance. */
    CHECK(ml_gamma8(128) > 40 && ml_gamma8(128) < 55, "gamma midpoint is CIE-like");
}

static void test_rect(void)
{
    group("rect");

    ml_rect a = ML_RECT(0, 0, 10, 10);
    ml_rect b = ML_RECT(5, 5, 10, 10);
    ml_rect i = ml_rect_intersect(a, b);
    CHECK(i.x == 5 && i.y == 5 && i.w == 5 && i.h == 5, "overlapping intersect");

    ml_rect none = ml_rect_intersect(a, ML_RECT(20, 20, 5, 5));
    CHECK(ml_rect_is_empty(none), "disjoint intersect is empty");

    /* Must not produce a negative width, which would wrap in loop bounds. */
    CHECK(none.w >= 0 && none.h >= 0, "empty intersect has non-negative extent");

    CHECK(ml_rect_contains(a, 0, 0), "contains top-left corner");
    CHECK(!ml_rect_contains(a, 10, 10), "excludes bottom-right corner");
}

static void test_canvas_clip(void)
{
    group("canvas clip");

    ml_canvas c;
    CHECK(ml_canvas_init(&c, 16, 16, NULL), "canvas init");
    ml_canvas_clear(&c, ml_black);

    ml_canvas_push_clip(&c, ML_RECT(4, 4, 4, 4));
    ml_canvas_fill_rect(&c, ML_RECT(0, 0, 16, 16), ml_white);
    ml_canvas_pop_clip(&c);

    CHECK(ml_canvas_get(&c, 5, 5).r == 255, "inside clip is drawn");
    CHECK(ml_canvas_get(&c, 1, 1).r == 0, "outside clip is untouched");

    /* Nested clips must intersect, so a child cannot escape its parent. */
    ml_canvas_clear(&c, ml_black);
    ml_canvas_push_clip(&c, ML_RECT(0, 0, 8, 8));
    ml_canvas_push_clip(&c, ML_RECT(4, 4, 8, 8));
    ml_canvas_fill_rect(&c, ML_RECT(0, 0, 16, 16), ml_white);
    ml_canvas_pop_clip(&c);
    ml_canvas_pop_clip(&c);

    CHECK(ml_canvas_get(&c, 5, 5).r == 255, "nested clip keeps the overlap");
    CHECK(ml_canvas_get(&c, 9, 9).r == 0, "nested clip drops the parent's excess");

    /* Overflowing the clip stack must fail loudly, not corrupt it. */
    for (int i = 0; i < ML_CLIP_STACK_DEPTH; i++) {
        ml_canvas_push_clip(&c, ML_RECT(0, 0, 16, 16));
    }
    CHECK(!ml_canvas_push_clip(&c, ML_RECT(0, 0, 16, 16)),
          "clip stack overflow is refused");

    ml_canvas_free(&c);
}

static void test_json(void)
{
    group("json");

    static const char doc[] =
        "{\"a\": 1, \"b\": \"two\", \"c\": [10, 20, 30],"
        " \"d\": {\"e\": true}, \"f\": -2.5, \"g\": \"x\\u00b0y\"}";

    ml_json_tok toks[64];
    ml_json j;
    int n = ml_json_parse(&j, doc, strlen(doc), toks, 64);
    CHECK(n > 0, "parses a nested document");

    int v;
    CHECK(ml_json_get_int(&j, 0, "a", &v) && v == 1, "integer member");

    char s[32];
    CHECK(ml_json_get_str(&j, 0, "b", s, sizeof(s)) && !strcmp(s, "two"), "string member");

    int arr = ml_json_member(&j, 0, "c");
    CHECK(ml_json_array_count(&j, arr) == 3, "array length");
    CHECK(ml_json_int(&j, ml_json_array_at(&j, arr, 1), &v) && v == 20, "array element");

    int obj = ml_json_member(&j, 0, "d");
    bool b = false;
    CHECK(ml_json_get_bool(&j, obj, "e", &b) && b, "nested object member");

    double d;
    CHECK(ml_json_get_double(&j, 0, "f", &d) && d < -2.49 && d > -2.51, "negative double");

    /* The degree escape has to land on codepoint 127, where the font keeps it. */
    CHECK(ml_json_get_str(&j, 0, "g", s, sizeof(s)) &&
          s[0] == 'x' && (unsigned char)s[1] == 127 && s[2] == 'y',
          "\\u00b0 maps to the degree glyph");

    CHECK(ml_json_member(&j, 0, "missing") < 0, "absent key returns -1");

    /* Malformed input must be rejected rather than half-accepted. */
    static const char bad1[] = "{\"a\": 1";
    CHECK(ml_json_parse(&j, bad1, strlen(bad1), toks, 64) == ML_JSON_ERR_PARTIAL,
          "truncated document rejected");

    static const char bad2[] = "{\"a\": [1, 2}";
    CHECK(ml_json_parse(&j, bad2, strlen(bad2), toks, 64) < 0,
          "mismatched bracket rejected");

    /* Running out of tokens must be an error, not a silent truncation. */
    ml_json_tok tiny[2];
    CHECK(ml_json_parse(&j, doc, strlen(doc), tiny, 2) == ML_JSON_ERR_NOMEM,
          "token exhaustion reported");

    /*
     * Raw UTF-8, which is what a JSON encoder that does not escape non-ASCII
     * emits, and Dart's does not. A degree sign typed into the designer arrives
     * as the two bytes C2 B0 and has to fold to the same codepoint 127 that
     * ° does, or the temperature reaches the panel with no degree sign and
     * nothing anywhere reports why.
     */
    static const char utf8[] =
        "{\"deg\": \"25\xC2\xB0""C\", \"other\": \"caf\xC3\xA9\","
        " \"bad\": \"a\xFF""b\", \"cut\": \"x\xC2\"}";
    n = ml_json_parse(&j, utf8, strlen(utf8), toks, 64);
    CHECK(n > 0, "parses raw UTF-8 in strings");

    CHECK(ml_json_get_str(&j, 0, "deg", s, sizeof(s)) &&
          s[0] == '2' && s[1] == '5' && (unsigned char)s[2] == 127 &&
          s[3] == 'C' && s[4] == '\0',
          "raw UTF-8 degree folds to the degree glyph");

    /* Anything the fonts cannot draw becomes a visible '?', never a dropped
     * character: a line that silently shortens is far harder to diagnose. */
    CHECK(ml_json_get_str(&j, 0, "other", s, sizeof(s)) && !strcmp(s, "caf?"),
          "other non-ASCII folds to a question mark");
    CHECK(ml_json_get_str(&j, 0, "bad", s, sizeof(s)) && !strcmp(s, "a?b"),
          "an invalid lead byte consumes exactly one byte");
    CHECK(ml_json_get_str(&j, 0, "cut", s, sizeof(s)) && !strcmp(s, "x?"),
          "a sequence truncated by the token end does not read past it");

    /* A long run of exponent digits must not overflow the accumulator. */
    static const char bigexp[] = "{\"a\": 1e99999999999999999999}";
    CHECK(ml_json_parse(&j, bigexp, strlen(bigexp), toks, 64) > 0 &&
          ml_json_get_double(&j, 0, "a", &d),
          "an absurd exponent parses without overflowing");
}

static void test_layout(void)
{
    group("layout");

    static const char doc[] =
        "{\"canvas\":{\"width\":64,\"height\":32},\"background\":\"#101010\","
        "\"widgets\":["
        "{\"type\":\"text\",\"rect\":[0,0,64,7],\"text\":\"hi\"},"
        "{\"type\":\"teleporter\",\"rect\":[0,8,64,7]},"
        "{\"type\":\"rect\",\"rect\":[0,16,64,4],\"color\":\"#FF0000\"}"
        "]}";

    ml_layout l;
    ml_diag   diag;
    CHECK(ml_layout_parse(doc, strlen(doc), &l, &diag), "parses a valid layout");
    CHECK(l.w == 64 && l.h == 32, "canvas dimensions");
    CHECK(l.bg.r == 0x10, "background colour");
    CHECK(l.count == 3, "all widgets retained");

    /*
     * Forward compatibility: a widget type this build does not know must be
     * skipped with a warning, never reject the whole layout. Otherwise a newer
     * designer could brick an older mirror by pushing one unknown widget.
     */
    CHECK(l.widgets[1].type == ML_W_UNKNOWN, "unknown type recorded as unknown");
    CHECK(!l.widgets[1].visible, "unknown type is not drawn");
    CHECK(diag.count > 0, "unknown type produced a warning");
    CHECK(l.widgets[2].type == ML_W_RECT, "widgets after an unknown one still parse");

    /* Hard errors: these must fail rather than render something wrong. */
    static const char no_canvas[] = "{\"widgets\":[]}";
    CHECK(!ml_layout_parse(no_canvas, strlen(no_canvas), &l, &diag),
          "missing canvas is rejected");

    static const char huge[] = "{\"canvas\":{\"width\":99999,\"height\":10}}";
    CHECK(!ml_layout_parse(huge, strlen(huge), &l, &diag),
          "absurd canvas size is rejected");

    static const char broken[] = "{ this is not json ";
    CHECK(!ml_layout_parse(broken, strlen(broken), &l, &diag),
          "malformed JSON is rejected");

    /* Round trip: writing then reparsing must preserve the widget set. */
    CHECK(ml_layout_parse(doc, strlen(doc), &l, &diag), "reparse for round trip");
    char buf[4096];
    size_t need = ml_layout_write(&l, buf, sizeof(buf));
    CHECK(need > 0 && need < sizeof(buf), "serializes within the buffer");

    ml_layout back;
    CHECK(ml_layout_parse(buf, strlen(buf), &back, &diag), "reparses its own output");
    CHECK(back.w == l.w && back.h == l.h, "round trip preserves canvas");
    CHECK(back.count == l.count, "round trip preserves widget count");

    /* Truncation must be reported, not silently produce invalid JSON. */
    char small[16];
    size_t want = ml_layout_write(&l, small, sizeof(small));
    CHECK(want >= sizeof(small), "truncated write reports the full length");

    /*
     * Strings the user typed have to survive being written back out. An
     * unescaped quote closes the string early, and the damage is quiet: the
     * document still reparses, with the field cut off at the quote, so the
     * text simply gets shorter every time the layout is saved.
     */
    static const char nasty[] =
        "{\"canvas\":{\"width\":64,\"height\":32},\"name\":\"a \\\"b\\\" c\","
        "\"widgets\":[{\"type\":\"text\",\"rect\":[0,0,64,7],"
        "\"text\":\"5\\\" nail\",\"bind\":\"back\\\\slash\"}]}";

    ml_layout quoted;
    CHECK(ml_layout_parse(nasty, strlen(nasty), &quoted, &diag),
          "parses text containing quotes");
    CHECK(!strcmp(quoted.widgets[0].text, "5\" nail"), "quote survives the parse");

    size_t qn = ml_layout_write(&quoted, buf, sizeof(buf));
    CHECK(qn > 0 && qn < sizeof(buf), "serializes quoted text");

    ml_layout requoted;
    CHECK(ml_layout_parse(buf, strlen(buf), &requoted, &diag),
          "reparses output containing quotes");
    CHECK(requoted.count == 1, "quoted round trip keeps the widget");
    CHECK(!strcmp(requoted.widgets[0].text, "5\" nail"),
          "quote survives the round trip intact");
    CHECK(!strcmp(requoted.widgets[0].bind, "back\\slash"),
          "backslash survives the round trip intact");
    CHECK(!strcmp(requoted.name, quoted.name), "name survives the round trip intact");

    /*
     * The degree byte is written as ° rather than as a raw 0x7F, because
     * that byte is the degree sign as far as the fonts are concerned and a
     * saved layout should be readable. Either spelling has to fold back to it.
     */
    static const char degree[] =
        "{\"canvas\":{\"width\":64,\"height\":32},\"widgets\":["
        "{\"type\":\"text\",\"rect\":[0,0,64,7],\"bind\":\"weather.temp_c\","
        "\"format\":\"%.0f\\u00b0C\"}]}";

    ml_layout deg;
    CHECK(ml_layout_parse(degree, strlen(degree), &deg, &diag), "parses a degree format");
    CHECK((unsigned char)deg.widgets[0].format[4] == 127, "degree stored as codepoint 127");

    ml_layout deg_back;
    ml_layout_write(&deg, buf, sizeof(buf));
    CHECK(strstr(buf, "\\u00B0") != NULL, "degree written back as an escape");
    CHECK(ml_layout_parse(buf, strlen(buf), &deg_back, &diag), "reparses the degree format");
    CHECK(!strcmp(deg_back.widgets[0].format, deg.widgets[0].format),
          "degree survives the round trip");

    /*
     * A field width long enough to overflow the accumulator that parses it.
     * ML_FORMAT_LEN is only 24 bytes, but that is still room for enough digits
     * to wrap a signed int, and layouts arrive over the network, so computing
     * the value has to stay defined.
     *
     * Checked by rendering it against the documented cap rather than by
     * asserting it merely survived: both must clamp to the same width, which
     * only holds if the digits were accumulated without wrapping.
     */
    static const char wide_absurd[] =
        "{\"canvas\":{\"width\":64,\"height\":32},\"widgets\":["
        "{\"type\":\"text\",\"rect\":[0,0,64,7],\"bind\":\"weather.temp_c\","
        "\"format\":\"%999999999999999999999d\"}]}";
    static const char wide_capped[] =
        "{\"canvas\":{\"width\":64,\"height\":32},\"widgets\":["
        "{\"type\":\"text\",\"rect\":[0,0,64,7],\"bind\":\"weather.temp_c\","
        "\"format\":\"%24d\"}]}";

    ml_model wm;
    ml_model_mock(&wm, ML_MOCK_TYPICAL);

    uint64_t hashes[2] = {0, 0};
    const char *sources[2] = {wide_absurd, wide_capped};
    bool parsed_both = true;

    for (int k = 0; k < 2; k++) {
        ml_layout wl;
        if (!ml_layout_parse(sources[k], strlen(sources[k]), &wl, &diag)) {
            parsed_both = false;
            break;
        }
        ml_canvas wc;
        ml_canvas_init(&wc, wl.w, wl.h, NULL);
        ml_render(&wl, &wm, &wc);
        hashes[k] = fnv1a((const uint8_t *)wc.px,
                          (size_t)wl.w * (size_t)wl.h * sizeof(ml_rgb));
        ml_canvas_free(&wc);
    }

    CHECK(parsed_both, "parses an absurd field width");
    CHECK(hashes[0] == hashes[1], "an absurd field width clamps to the capped one");
}

static void test_fonts(void)
{
    group("fonts");

    const ml_font *body = ml_font_find("display-thin9");
    const ml_font *clock = ml_font_find("display16");
    const ml_font *icons = ml_font_find("wx16");

    CHECK(body != NULL, "display-thin9 registered");
    CHECK(clock != NULL, "display16 registered");
    CHECK(icons != NULL, "wx16 registered");
    CHECK(ml_font_find("nosuchfont") == NULL, "unknown font not found");
    CHECK(ml_font_default() != NULL, "a default font always exists");

    /*
     * The default is pinned by name, not by registry position. fontgen sorts
     * the registry by (height, name), so adding a shorter font, or one of the
     * same height sorting earlier, would otherwise change what every widget
     * naming no font renders as. Adding a .font file must not do that.
     */
    CHECK(ml_font_default() == body, "default font is display-thin9, not whatever sorts first");
    CHECK(ml_font_at(0) != NULL, "registry entry zero exists");

    /* The rest of the catalogue. The cuts are what the designer's picker
     * groups into families: one text family from 6px up, one clock family,
     * one 3x7 score face, one icon set. */
    CHECK(ml_font_find("display-thin8") != NULL, "display-thin8 registered");
    CHECK(ml_font_find("display-thin9") != NULL, "display-thin9 registered");
    CHECK(ml_font_find("display10") != NULL, "display10 registered");
    CHECK(ml_font_find("display32") != NULL, "display32 registered");
    CHECK(ml_font_find("display-thin24") != NULL, "display-thin24 registered");
    CHECK(ml_font_find("display48") != NULL, "display48 registered");
    CHECK(ml_font_find("display24") != NULL, "display ladder top cut registered");
    CHECK(ml_font_find("display-thin24") != NULL,
          "thin display ladder top cut registered");
    CHECK(ml_font_find("micro7") != NULL, "the narrow-margin score face registered");
    /*
     * The display families are ladders of set sizes, not one master scaled.
     * A Light or Bold stroke one pixel wide at 24px is a fraction of a pixel
     * at 7px, and a fraction of a pixel cannot be drawn on a LED panel: it
     * comes out as a dim emitter beside a bright one. A cut per size, each
     * drawn at a whole multiple, is the answer instead.
     */
    CHECK(!ml_font_find("display24")->downscale,
          "the display family is a set-size ladder, not a scaling master");
    CHECK(!ml_font_find("display-thin24")->downscale,
          "the thin display family is a set-size ladder, not a scaling master");
    CHECK(!ml_font_find("display24")->smooth && !ml_font_find("display-thin24")->smooth,
          "and a fitted scale on either never anti-aliases");
    CHECK(ml_font_find("display6") != NULL && ml_font_find("display-thin6") != NULL,
          "the ladders reach the smallest stock box");

    /*
     * Families and smoothness. A layout naming a family gets the cut that
     * fills its box; a layout naming a cut pins that cut. Every text and
     * clock cut anti-aliases between whole scales; the icon set and the 1px
     * score face keep hard pixels, and any widget can overrule its font with
     * "smooth".
     */
    CHECK(ml_font_is_family("display"), "display is a family");
    CHECK(!ml_font_is_family("digits"), "digits family removed without an alias");
    CHECK(ml_font_find("digits16") == NULL, "old digits cuts are not aliases");
    CHECK(ml_font_is_family("micro"), "micro is a family");
    CHECK(ml_font_is_family("display-thin"), "display-thin is a family");
    CHECK(ml_font_is_family("wx"), "wx is a family");
    CHECK(!ml_font_is_family("pixel"), "the pixel families are gone");
    CHECK(!ml_font_is_family("display-thin9"), "a cut is not a family");
    CHECK(!ml_font_is_family("nosuch"), "an unknown name is not a family");
    CHECK(strcmp(body->family, "display-thin") == 0, "display-thin9 is in the display-thin family");
    CHECK(strcmp(clock->family, "display") == 0, "display16 is in the display family");
    CHECK(strcmp(ml_font_find("micro7")->family, "micro") == 0,
          "micro7 is in the micro family");
    /*
     * Every face a layout draws text with is a ladder of set sizes: a fitted
     * scale floors to a whole multiple, so a box steps to another cut rather
     * than stretching one drawing across a fraction of a pixel. Only the icon
     * set still scales continuously, and only it declares @downscale.
     */
    CHECK(body->smooth == false, "the body face is a set size");
    CHECK(ml_font_find("display-thin8")->smooth == false,
          "even the smallest cut is a set size");
    CHECK(clock->smooth == false, "the digits face is a set size");
    CHECK(ml_font_find("micro7")->smooth == false,
          "the 1px score face asks for whole-pixel steps too");
    CHECK(ml_font_find("display-thin12")->smooth == false,
          "the display ladders are set sizes");
    CHECK(icons->smooth == true, "wx16 scales smoothly");
    CHECK(icons->downscale == true, "wx16 supports boxes below its master size");

    /*
     * The score face carries the ten figures and nothing else. That is not
     * only a matter of taste: auto_font hands a widget the font whose scaled
     * ink fills its box best, out of every font that covers the string, and a
     * 7px face beats every cut of the display family in a narrow box. Leaving
     * the separator out is what keeps a clock from being restyled by it.
     */
    CHECK(ml_font_covers(ml_font_find("micro7"), "65535"),
          "the score face draws every figure");
    CHECK(!ml_font_covers(ml_font_find("micro7"), "09:41"),
          "and no clock string, so auto_font can never fit a clock with it");

    /*
     * Roles. Coverage cannot separate a clock face from an icon set, because the
     * digits are the whole of what either one carries, so the declared role is
     * the only thing keeping the weather pictograms out of the font pickers and
     * out of substitution.
     */
    CHECK(body->role == ML_FONT_TEXT, "display-thin9 is a text font");
    CHECK(clock->role == ML_FONT_TEXT, "display16 is a clock face");
    CHECK(icons->role == ML_FONT_ICONS, "wx16 is an icon set");
    CHECK(ml_font_find("display-thin8")->role == ML_FONT_TEXT, "display-thin8 is a text font");
    CHECK(ml_font_find("display-thin24")->role == ML_FONT_TEXT, "display-thin24 is a text font");
    CHECK(ml_font_find("display10")->role == ML_FONT_TEXT, "display10 is a clock face");
    CHECK(ml_font_find("display32")->role == ML_FONT_TEXT, "display32 is a clock face");
    CHECK(ml_font_find("micro7")->role == ML_FONT_DIGITS, "micro7 is a numerals face");
    CHECK(ml_font_covers(icons, "23"),
          "an icon set covers the digits, which is why coverage alone cannot judge");

    /*
     * Every body font carries the degree sign in the DEL slot, so a layout can
     * swap between cuts without a temperature losing its unit.
     */
    const ml_font *small = ml_font_find("display-thin8");
    const ml_font *large = ml_font_find("display-thin24");
    if (small && large) {
        CHECK(ml_text_width(small, "\177", 1) > 0, "display-thin8 has the degree sign");
        CHECK(ml_text_width(large, "\177", 1) > 0, "display-thin24 has the degree sign");
        CHECK(small->height < body->height, "display-thin8 is shorter than display-thin9");
        CHECK(large->height > body->height, "display-thin24 is taller than display-thin9");
        /* The same text costs less width in a shorter cut. */
        CHECK(ml_text_width(small, "Standup", 1) < ml_text_width(body, "Standup", 1),
              "display-thin8 is narrower than display-thin9");
        CHECK(ml_text_width(large, "Standup", 1) > ml_text_width(body, "Standup", 1),
              "display-thin24 is wider than display-thin9");
    }

    /* These faces retain their proportional metrics. A clock widget uses
     * decimal cells for actual digits, not for its literal placeholder. */
    const ml_font *clock10 = ml_font_find("display10");
    const ml_font *clock32 = ml_font_find("display32");
    if (clock10 && clock32) {
        CHECK(ml_text_width(clock10, "--:--", 1) == ml_text_width(clock10, "09:41", 1),
              "display10 proportional dash and time samples match in width");
        CHECK(ml_text_width(clock32, "--:--", 1) == ml_text_width(clock32, "09:41", 1),
              "display32 proportional dash and time samples match in width");
        CHECK(ml_text_width(clock10, "09:41", 1) < ml_text_width(clock, "09:41", 1),
              "display10 is narrower than display16");
        CHECK(ml_text_width(clock32, "09:41", 1) > ml_text_width(clock, "09:41", 1),
              "display32 is wider than display16");
    }

    if (!body || !clock) return;

    CHECK(ml_text_width(body, "", 1) == 0, "empty string has zero width");
    /* Proportional metrics: 'i' is 1px of ink, 'M' is 5. */
    CHECK(ml_text_width(body, "i", 1) < ml_text_width(body, "M", 1), "font is proportional");

    CHECK(ml_text_width(clock, "--:--", 1) == ml_text_width(clock, "09:41", 1),
          "display16 proportional dash and time samples match in width");

    /* Characters with no glyph in a font must be skipped, not indexed out of
     * range. The compact HUD face has no letters. */
    CHECK(ml_text_width(ml_font_find("micro7"), "abc", 1) == 0, "missing glyphs contribute no width");

    ml_canvas c;
    ml_canvas_init(&c, 32, 8, NULL);
    ml_canvas_clear(&c, ml_black);
    ml_text_draw(&c, body, 0, 0, "\x01\x02\xff", ml_white, 1);
    bool blank = true;
    for (int y = 0; y < 8; y++)
        for (int x = 0; x < 32; x++)
            if (ml_canvas_get(&c, x, y).r != 0) blank = false;
    CHECK(blank, "out of range bytes draw nothing");
    ml_canvas_free(&c);
}

/*
 * Scaling a bitmap font is pixel replication, so everything about it should be
 * exactly predictable: widths multiply, and every lit pixel becomes a solid
 * block with nothing bleeding into its neighbours.
 */
static void test_scale(void)
{
    group("glyph scale");

    const ml_font *body = ml_font_find("display-thin9");
    if (!body) return;

    CHECK(ml_text_width(body, "Hello", 2 * ML_SCALE_1X) == 2 * ml_text_width(body, "Hello", ML_SCALE_1X),
          "width scales exactly, gaps included");
    CHECK(ml_text_width(body, "Hello", 3 * ML_SCALE_1X) == 3 * ml_text_width(body, "Hello", ML_SCALE_1X),
          "and keeps scaling linearly");
    CHECK(ml_text_width(body, "Hello", 0) == ml_text_width(body, "Hello", ML_SCALE_1X),
          "a scale below one is treated as one");
    CHECK(ml_text_width(body, "Hello", ML_SCALE_1X / 2) == ml_text_width(body, "Hello", ML_SCALE_1X),
          "and a fractional scale below one is too");

    /*
     * 'i' in display-thin9 is a narrow column of ink, which makes it the clearest
     * possible probe: at 3x every source pixel must become a 3x3 block with
     * nothing beside it.
     */
    ml_canvas c;
    ml_canvas_init(&c, 32, 32, NULL);
    ml_canvas_clear(&c, ml_black);
    const int advance = ml_text_draw(&c, body, 0, 0, "i", ml_white, 3 * ML_SCALE_1X);
    CHECK(advance == 3 * ml_text_width(body, "i", ML_SCALE_1X),
          "draw reports the scaled advance");

    int lit = 0, max_x = -1, max_y = -1;
    for (int y = 0; y < 32; y++) {
        for (int x = 0; x < 32; x++) {
            if (ml_canvas_get(&c, x, y).r == 0) continue;
            lit++;
            if (x > max_x) max_x = x;
            if (y > max_y) max_y = y;
        }
    }
    CHECK(lit > 0, "scaled text draws something");
    /* Every source pixel becomes a 3x3 block, so the total must divide by 9. */
    CHECK(lit % 9 == 0, "scaled ink is whole 3x3 blocks");
    CHECK(max_x < 3 * ml_text_width(body, "i", ML_SCALE_1X),
          "scaled glyph stays inside its advance");
    CHECK(max_y < 3 * body->height, "scaled glyph stays inside its scaled height");
    ml_canvas_free(&c);

    /* Unscaled output must be untouched by all of the above. */
    ml_canvas a, b;
    ml_canvas_init(&a, 32, 16, NULL);
    ml_canvas_init(&b, 32, 16, NULL);
    ml_canvas_clear(&a, ml_black);
    ml_canvas_clear(&b, ml_black);
    ml_text_draw(&a, body, 1, 1, "Wg.", ml_white, ML_SCALE_1X);
    ml_text_draw_clipped(&b, body, 1, 1, 999, "Wg.", ml_white, ML_SCALE_1X);
    bool same = true;
    for (int y = 0; y < 16; y++)
        for (int x = 0; x < 32; x++)
            if (ml_canvas_get(&a, x, y).r != ml_canvas_get(&b, x, y).r) same = false;
    CHECK(same, "clipped and plain draw agree when nothing is clipped");
    ml_canvas_free(&a);
    ml_canvas_free(&b);
}

/*
 * scale and fit come off the wire, so the parser has to be as forgiving with
 * them as with everything else: clamp nonsense, never reject the layout.
 */
static void test_scale_parse(void)
{
    group("scale parsing");

    ml_diag diag;
    ml_layout l;

    static const char doc[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"widgets\":["
        "{\"type\":\"text\",\"rect\":[0,0,64,32],\"text\":\"a\"},"
        "{\"type\":\"text\",\"rect\":[0,0,64,32],\"text\":\"b\",\"scale\":3},"
        "{\"type\":\"text\",\"rect\":[0,0,64,32],\"text\":\"c\",\"scale\":999},"
        "{\"type\":\"text\",\"rect\":[0,0,64,32],\"text\":\"d\",\"scale\":0},"
        "{\"type\":\"text\",\"rect\":[0,0,64,32],\"text\":\"e\",\"fit\":true},"
        "{\"type\":\"text\",\"rect\":[0,0,64,32],\"text\":\"f\",\"smooth\":false},"
        "{\"type\":\"text\",\"rect\":[0,0,64,32],\"text\":\"g\",\"smooth\":true}"
        "]}";

    CHECK(ml_layout_parse(doc, strlen(doc), &l, &diag), "layout with scale parses");
    if (l.count < 5) return;

    CHECK(l.widgets[0].scale == 1, "scale defaults to 1 when absent");
    CHECK(l.widgets[0].fit == false, "fit defaults to off");
    CHECK(l.widgets[1].scale == 3, "an explicit scale is kept");
    CHECK(l.widgets[2].scale == ML_MAX_SCALE, "an absurd scale clamps, not rejects");
    CHECK(l.widgets[3].scale == 1, "a zero scale clamps up to 1");
    CHECK(l.widgets[4].fit == true, "fit is read");
    CHECK(l.widgets[0].has_smooth == false, "smooth is unset by default");
    CHECK(l.widgets[5].has_smooth && !l.widgets[5].smooth, "smooth false is read");
    CHECK(l.widgets[6].has_smooth && l.widgets[6].smooth, "smooth true is read");

    /* Round trip: both must survive a write and reparse, or pushing a layout to
     * the device and reading it back would quietly drop them. */
    char buf[2048];
    size_t want = ml_layout_write(&l, buf, sizeof(buf));
    CHECK(want < sizeof(buf), "layout fits the buffer");

    ml_layout back;
    CHECK(ml_layout_parse(buf, strlen(buf), &back, &diag), "reparses its own output");
    if (back.count < 7) return;
    CHECK(back.widgets[1].scale == 3, "round trip preserves scale");
    CHECK(back.widgets[4].fit == true, "round trip preserves fit");
    CHECK(back.widgets[0].scale == 1, "round trip leaves the default alone");
    CHECK(back.widgets[0].has_smooth == false, "round trip leaves smooth unset");
    CHECK(back.widgets[5].has_smooth && !back.widgets[5].smooth,
          "round trip preserves an explicit smooth false");
    CHECK(back.widgets[6].has_smooth && back.widgets[6].smooth,
          "round trip preserves an explicit smooth true");
}

/*
 * Multi-colour icon palettes: the colors array survives a round trip, the
 * icon draws each plane in its own colour, and a layout without one stays a
 * single tint (every pre-palette layout's rendering is unchanged).
 */
static void test_icon_palette(void)
{
    group("icon palette");

    ml_diag diag;
    ml_layout l;

    static const char doc[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":["
        "{\"type\":\"icon\",\"rect\":[0,0,16,16],\"icon_set\":\"wx16\","
        "\"bind\":\"weather.code\",\"color\":\"#FFD24D\","
        "\"colors\":[\"#C9CDD6\",\"#5AA0E0\",\"#E8EEF4\"]},"
        "{\"type\":\"icon\",\"rect\":[16,0,16,16],\"icon_set\":\"wx16\","
        "\"bind\":\"weather.code\",\"color\":\"#FFD24D\"}"
        "]}";

    CHECK(ml_layout_parse(doc, strlen(doc), &l, &diag), "palette layout parses");
    if (l.count < 2) return;

    CHECK(l.widgets[0].color_count == 3, "colors array is read");
    CHECK(l.widgets[0].colors[0].r == 0xC9 && l.widgets[0].colors[0].g == 0xCD &&
          l.widgets[0].colors[0].b == 0xD6, "cloud colour lands in colors[0]");
    CHECK(l.widgets[1].color_count == 0, "no colors array means a single tint");

    char buf[2048];
    size_t want = ml_layout_write(&l, buf, sizeof(buf));
    CHECK(want < sizeof(buf), "palette layout fits the buffer");

    ml_layout back;
    CHECK(ml_layout_parse(buf, strlen(buf), &back, &diag), "palette reparses");
    if (back.count < 2) return;
    CHECK(back.widgets[0].color_count == 3 &&
          back.widgets[0].colors[1].b == 0xE0, "round trip preserves colors");
    CHECK(back.widgets[1].color_count == 0, "round trip leaves a plain icon plain");

    /* The typical mock is partly cloudy: yellow sun plus grey cloud on the
     * same glyph. The plain widget must render the same art as one tint. */
    ml_model m;
    ml_model_mock(&m, ML_MOCK_TYPICAL);
    ml_canvas c;
    ml_canvas_init(&c, 64, 64, NULL);
    ml_render(&l, &m, &c);

    int yellow = 0, grey = 0, white = 0, blue = 0;
    int tinted = 0, other = 0;
    for (int y = 0; y < 16; y++) {
        for (int x = 0; x < 16; x++) {
            ml_rgb p = ml_canvas_get(&c, x, y);
            if (p.r == 0xFF && p.g == 0xD2 && p.b == 0x4D) yellow++;
            else if (p.r == 0xC9 && p.g == 0xCD && p.b == 0xD6) grey++;
            else if (p.r == 0x5A && p.g == 0xA0 && p.b == 0xE0) blue++;
            else if (p.r == 0xE8 && p.g == 0xEE && p.b == 0xF4) white++;
        }
        for (int x = 16; x < 32; x++) {
            ml_rgb p = ml_canvas_get(&c, x, y);
            if (p.r == 0xFF && p.g == 0xD2 && p.b == 0x4D) tinted++;
            else if (p.r || p.g || p.b) other++;
        }
    }
    CHECK(yellow > 0 && grey > 0, "cloudy icon draws sun and cloud in their own colours");
    CHECK(blue == 0 && white == 0, "cloudy icon uses no precipitation plane");
    CHECK(tinted > 0 && other == 0, "a palette-less icon stays a single tint");

    ml_canvas_free(&c);
}

/*
 * fit is the whole point of the resize handles: a taller box must draw taller
 * text, and a box that shrinks must give it back.
 */
static void test_fit(void)
{
    group("fit to box");

    ml_diag diag;
    ml_layout l;
    ml_model m;
    ml_model_mock(&m, ML_MOCK_TYPICAL);

    /* Same text, same font, three box heights. Only fit is on. */
    static const char doc[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":["
        "{\"type\":\"text\",\"rect\":[0,0,64,10],\"text\":\"8\",\"font\":\"display10\","
        "\"color\":\"#FFFFFF\",\"fit\":true},"
        "{\"type\":\"text\",\"rect\":[0,10,64,30],\"text\":\"8\",\"font\":\"display10\","
        "\"color\":\"#FFFFFF\",\"fit\":true}"
        "]}";

    if (!ml_layout_parse(doc, strlen(doc), &l, &diag)) {
        CHECK(false, "fit layout parses");
        return;
    }

    ml_canvas c;
    ml_canvas_init(&c, 64, 64, NULL);
    ml_render(&l, &m, &c);

    /* Count ink in each widget's band. The 30px box lands exactly on 3x, a
     * whole multiple, so its glyph is built from 3x3 blocks: nine times the
     * ink, the case where smooth scaling is exact rather than anti-aliased. */
    int small_ink = 0, large_ink = 0;
    for (int y = 0; y < 10; y++)
        for (int x = 0; x < 64; x++)
            if (ml_canvas_get(&c, x, y).r != 0) small_ink++;
    for (int y = 10; y < 40; y++)
        for (int x = 0; x < 64; x++)
            if (ml_canvas_get(&c, x, y).r != 0) large_ink++;

    CHECK(small_ink > 0, "a box exactly one row tall draws at 1x");
    CHECK(large_ink == 9 * small_ink, "a box three rows tall draws at 3x");
    ml_canvas_free(&c);
}

/* Rows carrying any ink. Proportional to the glyph scale however the text is
 * aligned, which makes it a stable way to ask "how big did that draw?". */
static int ink_rows(ml_canvas *c, int w, int h)
{
    int rows = 0;
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            ml_rgb p = ml_canvas_get(c, x, y);
            if (p.r || p.g || p.b) { rows++; break; }
        }
    }
    return rows;
}

static int ink_total(ml_canvas *c, int w, int h)
{
    int n = 0;
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            ml_rgb p = ml_canvas_get(c, x, y);
            if (p.r || p.g || p.b) n++;
        }
    return n;
}

/* Rightmost column with ink, or -1. Catches text escaping its box. */
static int ink_right(ml_canvas *c, int w, int h)
{
    for (int x = w - 1; x >= 0; x--)
        for (int y = 0; y < h; y++) {
            ml_rgb p = ml_canvas_get(c, x, y);
            if (p.r || p.g || p.b) return x;
        }
    return -1;
}

/* Parse and render one document into a fresh canvas. Caller frees. */
static bool render_doc(const char *doc, int w, int h, ml_canvas *out)
{
    ml_layout l;
    ml_diag   diag;
    ml_model  m;

    ml_model_mock(&m, ML_MOCK_TYPICAL);
    if (!ml_layout_parse(doc, strlen(doc), &l, &diag)) return false;

    ml_canvas_init(out, w, h, NULL);
    ml_render(&l, &m, out);
    return true;
}

static void test_fit_axes(void)
{
    group("fit on both axes");

    /*
     * Width used to be ignored entirely. This box is two scales tall, so height
     * alone says 2x, and at 2x the string is 190px wide in a 64px box. The old
     * behaviour drew it at 2x and let the ellipsis eat the overflow. The widget
     * pins smooth off, so its box-derived scale floors to a whole multiple and
     * width pulls it back to 1x.
     */
    static const char narrow[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"text\",\"rect\":[0,0,64,16],"
        "\"text\":\"8888888888888888\",\"font\":\"display-thin8\",\"color\":\"#FFFFFF\","
        "\"fit\":true,\"smooth\":false}]}";

    /* '8' inks all 7 rows of display-thin8's cell, so the row count is 7 per
     * unit of scale. */
    ml_canvas c;
    if (!render_doc(narrow, 64, 64, &c)) { CHECK(false, "narrow doc parses"); return; }
    CHECK(ink_rows(&c, 64, 64) == 7, "blocky text too narrow for 2x floors to 1x");
    CHECK(ink_right(&c, 64, 64) < 64, "fitted text stays inside the canvas");
    ml_canvas_free(&c);

    /* Same box, same font, a string short enough that 2x fits both ways. */
    static const char roomy[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"text\",\"rect\":[0,0,64,16],"
        "\"text\":\"88\",\"font\":\"display-thin8\",\"color\":\"#FFFFFF\","
        "\"fit\":true,\"smooth\":false}]}";

    if (!render_doc(roomy, 64, 64, &c)) { CHECK(false, "roomy doc parses"); return; }
    CHECK(ink_rows(&c, 64, 64) == 14, "the same box still reaches 2x when the text is short");
    ml_canvas_free(&c);
}

/*
 * The two scaling personalities. A smooth font grows one panel pixel at a
 * time as its box grows, anti-aliasing the fractions; a blocky font holds its
 * size until the box reaches the next whole multiple, which is the dead band
 * pixel-art edges cost.
 */
static void test_fit_continuous(void)
{
    group("set-size fit");

    /*
     * Every face a layout draws text with is a ladder of set sizes. Growing
     * the box steps the cut or the whole multiple; it never lands on a
     * fraction of a pixel, which on an LED panel is a dim emitter rather than
     * a softer edge. The ink only ever grows as the box does, and never
     * outgrows it.
     */
    int prev = 0;
    for (int box_h = 6; box_h <= 40; box_h++) {
        char doc[256];
        snprintf(doc, sizeof(doc),
                 "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
                 "\"widgets\":[{\"type\":\"text\",\"rect\":[0,0,64,%d],"
                 "\"text\":\"8\",\"font\":\"display\",\"color\":\"#FFFFFF\","
                 "\"fit\":true}]}",
                 box_h);
        ml_canvas c;
        if (!render_doc(doc, 64, 64, &c)) { CHECK(false, "set-size doc parses"); return; }
        const int rows = ink_rows(&c, 64, 64);
        CHECK(rows <= box_h, "fitted set-size text never outgrows its box");
        CHECK(rows >= prev, "growing the box never shrinks the text");
        prev = rows;
        ml_canvas_free(&c);
    }

    /* The text must also never outgrow the box, at any step. */
    for (int box_h = 7; box_h <= 30; box_h++) {
        char doc[256];
        snprintf(doc, sizeof(doc),
                 "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
                 "\"widgets\":[{\"type\":\"text\",\"rect\":[0,0,64,%d],"
                 "\"text\":\"Wg\",\"font\":\"display-thin12\",\"color\":\"#FFFFFF\","
                 "\"fit\":true}]}",
                 box_h);
        ml_canvas c;
        if (!render_doc(doc, 64, 64, &c)) { CHECK(false, "containment doc parses"); return; }
        int bottom = -1;
        for (int y = 63; y >= 0; y--) {
            for (int x = 0; x < 64; x++) {
                ml_rgb p = ml_canvas_get(&c, x, y);
                if (p.r || p.g || p.b) { bottom = y; break; }
            }
            if (bottom >= 0) break;
        }
        CHECK(bottom < box_h, "fitted text never spills below its box");
        ml_canvas_free(&c);
    }

    /*
     * The display family is a ladder of set sizes, not one master scaled. A box
     * the ladder reaches is answered by the tallest cut that fits, at 1x; past
     * the ladder's top it is filled by scaling, and that scale is still a whole
     * multiple: a fractional one splits a 1px stem across two cells, and on an
     * LED panel a partly lit cell is a dim emitter, not a softer edge.
     *
     * Growing the box therefore only ever steps the cut up or scales an even
     * one, so the box's rows a cut occupies never shrink.
     */
    int previous_rows = 0;
    for (int box_h = 6; box_h <= 40; box_h++) {
        char doc[256];
        snprintf(doc, sizeof(doc),
                 "{\"canvas\":{\"width\":64,\"height\":64},\"widgets\":["
                 "{\"type\":\"text\",\"rect\":[0,0,64,%d],\"text\":\"Ag\","
                 "\"font\":\"display\",\"fit\":true}]}", box_h);
        ml_layout l;
        ml_diag d;
        CHECK(ml_layout_parse(doc, strlen(doc), &l, &d),
              "set-size display doc parses");
        int scale = 0;
        const ml_font *f = ml_widget_resolve_font(&l.widgets[0], &(ml_model){0},
                                                  &scale);
        CHECK(f && strcmp(f->family, "display") == 0,
              "the box is answered by a cut of the named family");
        CHECK(scale % ML_SCALE_1X == 0,
              "a set-size family is only ever drawn at a whole multiple");
        CHECK(f && f->height * (scale / ML_SCALE_1X) <= box_h,
              "the chosen cut fits the box");
        const int rows = f ? f->height * (scale / ML_SCALE_1X) : 0;
        CHECK(rows >= previous_rows, "growing the box never shrinks the text");
        previous_rows = rows;
    }
}

/* Whether two canvases of the same size hold identical pixels. */
static bool same_canvas(const ml_canvas *a, const ml_canvas *b, int w, int h)
{
    return memcmp(a->px, b->px, (size_t)w * (size_t)h * sizeof(ml_rgb)) == 0;
}

/*
 * A layout naming a family leaves the size to the engine: the cut is picked
 * per box out of that family, and a set-size cut is drawn on a whole multiple.
 */
static void test_family_pick(void)
{
    group("font families");

    /* The same clock widget, same family, two boxes. Each gets the cut and
     * scale that fills it, with no layout change between them. */
    static const char tall[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,32],"
        "\"font\":\"display\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true}]}";
    static const char squat[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,13],"
        "\"font\":\"display\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true}]}";

    ml_canvas a, b;
    if (!render_doc(tall, 64, 64, &a) || !render_doc(squat, 64, 64, &b)) {
        CHECK(false, "family docs parse");
        return;
    }
    CHECK(ink_rows(&a, 64, 64) > ink_rows(&b, 64, 64),
          "a wide 32px box draws larger than a 13px one");
    CHECK(ink_rows(&a, 64, 64) <= 32 && ink_rows(&b, 64, 64) <= 13,
          "and neither cut overflows its box");
    ml_canvas_free(&a);
    ml_canvas_free(&b);

    /* An exact cut in the squat box for contrast: the engine did not choose
     * this one, the layout did, and it draws at its own size. */
    static const char pinned[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,13],"
        "\"font\":\"display10\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true}]}";
    if (!render_doc(pinned, 64, 64, &a)) { CHECK(false, "pinned doc parses"); return; }
    CHECK(ink_rows(&a, 64, 64) == ml_font_find("display10")->baseline,
          "a pinned cut draws at its own size, on a whole multiple");
    ml_canvas_free(&a);

    /* A family that cannot carry the string is never picked for it. An agenda
     * names no sample to measure, so only full text fonts qualify: "display"
     * has no business here and the default body font stands in. */
    static const char agenda[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"agenda\",\"rect\":[0,0,64,32],"
        "\"font\":\"micro\",\"color\":\"#FFFFFF\",\"fit\":true}]}";
    static const char agenda_default[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"agenda\",\"rect\":[0,0,64,32],"
        "\"font\":\"display24\",\"color\":\"#FFFFFF\",\"fit\":true}]}";
    if (!render_doc(agenda, 64, 64, &a) || !render_doc(agenda_default, 64, 64, &b)) {
        CHECK(false, "agenda docs parse");
        return;
    }
    CHECK(same_canvas(&a, &b, 64, 64),
          "a digits-only family never hosts a text list");
    ml_canvas_free(&a);
    ml_canvas_free(&b);
}

/*
 * The blocky exception. "smooth": false asks for whole-pixel steps on
 * purpose: the fitted scale floors to a whole multiple, so a box growing
 * from 8 to 15 rows changes nothing and the 16th doubles the text. That is
 * a deliberate rendering choice, not a dead band to fix.
 */
static void test_fit_blocky(void)
{
    group("blocky fit");

    /* 'g' inks 6 of the 8 rows in display-thin8, descender included. The
     * whole-multiple ladder doubles the cut's 8-row cell at 2x, so the ink
     * steps from 6 rows to 12 once the box holds 16. */
    for (int box_h = 8; box_h <= 17; box_h++) {
        char doc[256];
        snprintf(doc, sizeof(doc),
                 "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
                 "\"widgets\":[{\"type\":\"text\",\"rect\":[0,0,64,%d],"
                 "\"text\":\"g\",\"font\":\"display-thin8\",\"color\":\"#FFFFFF\","
                 "\"fit\":true,\"smooth\":false}]}",
                 box_h);
        ml_canvas c;
        if (!render_doc(doc, 64, 64, &c)) { CHECK(false, "blocky doc parses"); return; }
        const int rows = ink_rows(&c, 64, 64);
        const int want = box_h < 16 ? 6 : 12;
        CHECK(rows == want, "smooth off only moves at whole multiples");
        ml_canvas_free(&c);
    }

    /* Weather symbols use one master continuously above and below 1x. Every
     * one-pixel square-box change must produce a new fractional scale. */
    ml_sim *s = ml_sim_create();
    if (!s) { CHECK(false, "sim created"); return; }
    int previous = 0;
    for (int size = 8; size <= 32; size++) {
        char doc[256];
        snprintf(doc, sizeof(doc),
                 "{\"canvas\":{\"width\":64,\"height\":64},\"widgets\":["
                 "{\"type\":\"icon\",\"rect\":[0,0,%d,%d],"
                 "\"icon_set\":\"wx16\",\"bind\":\"weather.code\","
                 "\"fit\":true}]}", size, size);
        CHECK(ml_sim_load(s, doc) == 1, "scalable weather icon doc loads");
        const int scale = ml_sim_widget_scale(s, 0);
        CHECK(scale > previous, "each box pixel increases weather icon scale");
        previous = scale;
    }
    ml_sim_destroy(s);
}

static void test_auto_font(void)
{
    group("automatic font choice");

    /*
     * A 64x32 clock box. A named display10 is held to 1.6x by its width and
     * inks 16 rows. auto_font shops every family and finds the cut whose
     * scaled ink fills the box best: display12 at 1.45x, 18 rows. Measured in
     * ink rather than cells, so a text cut whose digits sit in a padded cell
     * cannot outbid a clock face for a clock string.
     */
    static const char named[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,32],"
        "\"font\":\"display10\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true}]}";
    static const char automatic[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,32],"
        "\"font\":\"display10\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true,\"auto_font\":true}]}";

    ml_canvas a, b;
    if (!render_doc(named, 64, 64, &a) || !render_doc(automatic, 64, 64, &b)) {
        CHECK(false, "auto_font docs parse");
        return;
    }

    CHECK(ink_rows(&a, 64, 64) > 0, "a named font is left alone without auto_font");
    CHECK(ink_rows(&b, 64, 64) > ink_rows(&a, 64, 64),
          "auto_font finds a font that fills the box better");
    CHECK(ink_rows(&b, 64, 64) <= 32, "and the one it picks still fits the box");
    CHECK(ink_right(&b, 64, 64) < 64, "and the one it picks still fits the width");
    ml_canvas_free(&a);
    ml_canvas_free(&b);

    /*
     * Icons are indexed by digit and every body font has digits, so a naive
     * "which font can draw this string" would answer display-thin9 and put a numeral
     * where the weather icon belongs. Icon widgets must render identically
     * whether or not auto_font is set.
     */
    static const char icon_plain[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"icon\",\"rect\":[0,0,32,32],"
        "\"icon_set\":\"wx16\",\"bind\":\"weather.code\",\"color\":\"#FFFFFF\","
        "\"fit\":true}]}";
    static const char icon_auto[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"icon\",\"rect\":[0,0,32,32],"
        "\"icon_set\":\"wx16\",\"bind\":\"weather.code\",\"color\":\"#FFFFFF\","
        "\"fit\":true,\"auto_font\":true}]}";

    if (!render_doc(icon_plain, 64, 64, &a) || !render_doc(icon_auto, 64, 64, &b)) {
        CHECK(false, "icon docs parse");
        return;
    }

    bool same = true;
    for (int y = 0; y < 64 && same; y++)
        for (int x = 0; x < 64; x++) {
            ml_rgb p = ml_canvas_get(&a, x, y), q = ml_canvas_get(&b, x, y);
            if (p.r != q.r || p.g != q.g || p.b != q.b) { same = false; break; }
        }
    CHECK(same, "auto_font never substitutes a font for an icon set");
    CHECK(ink_total(&a, 64, 64) > 0, "the icon actually drew");
    ml_canvas_free(&a);
    ml_canvas_free(&b);
}

/*
 * What happens when the box runs out of room.
 *
 * Two separate failures used to live here. A box shorter than every registered
 * font kept the font the layout named and drew its top few rows, so dragging a
 * widget past a threshold turned its text into stumps instead of into small
 * text. And substitution went by height alone, so a box too small for a named
 * clock face could land on a shorter clock face and silently drop every letter.
 */
/*
 * The resolved font and scale the designer's inspector reports. The accessor
 * must answer what the renderer actually does, or the inspector lies about
 * the panel.
 */
static void test_resolve_font(void)
{
    group("resolved font reporting");

    ml_sim *s = ml_sim_create();
    CHECK(s != NULL, "sim created");
    if (!s) return;

    /* A pinned cut at a pinned scale must report exactly that. */
    static const char pinned[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,32],"
        "\"font\":\"display-thin9\",\"scale\":2,\"color\":\"#FFFFFF\"}]}";
    CHECK(ml_sim_load(s, pinned) == 1, "pinned doc loads");
    CHECK(strcmp(ml_sim_widget_font(s, 0), "display-thin9") == 0,
          "a pinned cut reports itself");
    CHECK(ml_sim_widget_scale(s, 0) == 2 * ML_SCALE_1X,
          "a pinned scale reports itself");

    /* Both the explicit blocky override and display16's own default fit a
     * named cut on whole multiples. Neither unpins it. */
    static const char fitted[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,32],"
        "\"font\":\"display16\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true,\"smooth\":false}]}";
    CHECK(ml_sim_load(s, fitted) == 1, "fitted doc loads");
    CHECK(strcmp(ml_sim_widget_font(s, 0), "display16") == 0,
          "a named cut keeps its name under fit");
    CHECK(ml_sim_widget_scale(s, 0) == ML_SCALE_1X,
          "smooth off floors the fitted scale");

    static const char fitted_smooth[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,32],"
        "\"font\":\"display16\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true}]}";
    CHECK(ml_sim_load(s, fitted_smooth) == 1, "smooth fitted doc loads");
    CHECK(ml_sim_widget_scale(s, 0) >= ML_SCALE_1X &&
          (ml_sim_widget_scale(s, 0) % ML_SCALE_1X) == 0,
          "a set-size font keeps the fitted scale on a whole multiple");

    /*
     * auto_font shops every family, so the reported cut may not be the named
     * one. Drawing the reported cut at the reported scale must ink exactly
     * what the renderer inked: the report has to describe what happened, not
     * what was asked for.
     */
    static const char automatic[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,32],"
        "\"font\":\"display10\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true,\"auto_font\":true}]}";
    CHECK(ml_sim_load(s, automatic) == 1, "auto_font doc loads");
    const ml_font *picked = ml_font_find(ml_sim_widget_font(s, 0));
    CHECK(picked != NULL && strcmp(picked->name, "display10") != 0,
          "auto_font reports the font it upgraded to");
    if (picked) {
        ml_canvas probe, drawn;
        ml_canvas_init(&probe, 64, 64, NULL);
        const int cell = ml_text_measure_tabular(picked, "09:41").digit_cell;
        ml_text_draw_tabular(&probe, picked, 0, 0, "09:41", ml_white,
                             ml_sim_widget_scale(s, 0), cell);
        if (render_doc(automatic, 64, 64, &drawn)) {
            CHECK(same_canvas(&probe, &drawn, 64, 64),
                  "and the report agrees with what the renderer drew");
            ml_canvas_free(&drawn);
        }
        ml_canvas_free(&probe);
    }

    /*
     * The resize case the inspector exists for. Naming a family lets the box
     * decide the cut, so a shorter box must resolve to a shorter cut, which
     * is the update the inspector shows while the box is being dragged.
     */
    static const char family_wide[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,32],"
        "\"font\":\"display\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true}]}";
    static const char family_short[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,12],"
        "\"font\":\"display\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true}]}";

    CHECK(ml_sim_load(s, family_wide) == 1, "wide family doc loads");
    const ml_font *wide = ml_font_find(ml_sim_widget_font(s, 0));
    CHECK(wide != NULL && strcmp(wide->family, "display") == 0,
          "a family resolves to one of its own cuts");

    CHECK(ml_sim_load(s, family_short) == 1, "short family doc loads");
    const ml_font *shorter = ml_font_find(ml_sim_widget_font(s, 0));
    CHECK(shorter != NULL && wide != NULL && shorter->height < wide->height,
          "shrinking the box resolves to a shorter cut");

    /*
     * A named cut steps down within its family as the box shrinks and never
     * across styles, all the way under the family's shortest cut. Auto font
     * is off here: shopping other faces is its job, not the fallback's.
     */
    char doc[512];
    for (int bh = 32; bh >= 4; bh -= 4) {
        snprintf(doc, sizeof(doc),
                 "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
                 "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,%d],"
                 "\"font\":\"display16\",\"format\":\"%%H:%%M\",\"color\":\"#FFFFFF\","
                 "\"fit\":true}]}",
                 bh);
        CHECK(ml_sim_load(s, doc) == 1, "resize doc loads");
        CHECK(strcmp(ml_font_find(ml_sim_widget_font(s, 0))->family, "display") == 0,
              "a resize never leaves the named family");
    }

    /* Widgets with no text report none, and out-of-range access never hands
     * Dart a NULL. */
    static const char shapes[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"rect\",\"rect\":[0,0,64,10],\"color\":\"#202020\"},"
        "{\"type\":\"clock\",\"rect\":[0,12,64,16],\"visible\":false}]}";
    CHECK(ml_sim_load(s, shapes) == 1, "shapes doc loads");
    CHECK(ml_sim_widget_font(s, 0)[0] == '\0', "a rect draws no font");
    CHECK(ml_sim_widget_scale(s, 0) == 0, "a rect draws at no scale");
    CHECK(ml_sim_widget_font(s, 1)[0] == '\0', "a hidden widget reports none");
    CHECK(ml_sim_widget_font(s, 99) != NULL, "out of range font is not NULL");
    CHECK(ml_sim_widget_font(s, 99)[0] == '\0', "out of range font is empty");
    CHECK(ml_sim_widget_scale(s, -1) == 0, "negative index scale is 0");

    ml_sim_destroy(s);
}

/*
 * A pinned scale multiplies the cut the engine picked; it never re-picks it.
 * Selection runs at 1x, so every position of the designer's Scale slider
 * draws the same face, and a higher scale can never come out smaller. Both
 * were broken while the pin filtered candidates: each step chose a different
 * cut, and the step where nothing fitted dropped to the shortest cut at 1x.
 *
 * The chosen cut must stay fixed as the scale slider changes, regardless
 * of the current catalogue metrics.
 */
static void test_pinned_scale(void)
{
    group("pinned scale");

    ml_sim *s = ml_sim_create();
    CHECK(s != NULL, "sim created");
    if (!s) return;

    char doc[512];
    char selected[64] = {0};
    for (int n = 1; n <= 8; n++) {
        snprintf(doc, sizeof(doc),
                 "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
                 "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,32],"
                 "\"font\":\"display\",\"format\":\"%%H:%%M\",\"color\":\"#FFFFFF\","
                 "\"scale\":%d}]}",
                 n);
        CHECK(ml_sim_load(s, doc) == 1, "pinned family doc loads");
        if (n == 1) snprintf(selected, sizeof(selected), "%s", ml_sim_widget_font(s, 0));
        CHECK(strcmp(ml_sim_widget_font(s, 0), selected) == 0,
              "the cut for the box is stable across the slider");
        CHECK(ml_sim_widget_scale(s, 0) == n * ML_SCALE_1X,
              "the pinned scale stands at every step");
    }

    /* The old dead zone: past the scale every cut fitted at, the slider kept
     * moving but the draw did not. A narrow box hits it at scale 2. */
    for (int n = 1; n <= 8; n++) {
        snprintf(doc, sizeof(doc),
                 "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
                 "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,40,20],"
                 "\"font\":\"display\",\"format\":\"%%H:%%M\",\"color\":\"#FFFFFF\","
                 "\"scale\":%d}]}",
                 n);
        CHECK(ml_sim_load(s, doc) == 1, "narrow doc loads");
        CHECK(ml_sim_widget_scale(s, 0) == n * ML_SCALE_1X,
              "no step of the slider is dead");
    }

    ml_sim_destroy(s);
}

static void test_scale_floor(void)
{
    group("scale floor");

    /*
     * A box shorter than every cut of the named family draws the family's
     * shortest, clipped. The floor is family-relative: a clock asking for
     * display16 means display, and five rows of display6 keeps that style
     * where a switch to display-thin8, the shortest text cut, would not.
     */
    static const char under_floor[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,5],"
        "\"font\":\"display16\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true}]}";
    static const char family_floor[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,5],"
        "\"font\":\"display10\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true}]}";
    static const char other_style[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,5],"
        "\"font\":\"display-thin8\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true}]}";

    ml_canvas a, b;
    if (!render_doc(under_floor, 64, 64, &a) || !render_doc(family_floor, 64, 64, &b)) {
        CHECK(false, "scale floor docs parse");
        return;
    }
    CHECK(ink_total(&a, 64, 64) > 0, "a box under the shortest family cut still draws");
    CHECK(same_canvas(&a, &b, 64, 64),
          "and it draws the family's shortest cut, not the top of a tall one");
    ml_canvas_free(&a);
    ml_canvas_free(&b);

    if (!render_doc(other_style, 64, 64, &a) || !render_doc(under_floor, 64, 64, &b)) {
        CHECK(false, "other style doc parses");
        return;
    }
    CHECK(!same_canvas(&a, &b, 64, 64),
          "a smaller font of another style does not win over the family");
    ml_canvas_free(&a);
    ml_canvas_free(&b);

    /* With room for a shorter face it still takes the tallest that fits. The
     * floor is a floor, not a shortcut past the search. */
    static const char ten_high[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,10],"
        "\"font\":\"display32\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\","
        "\"fit\":true}]}";
    if (!render_doc(ten_high, 64, 64, &a)) {
        CHECK(false, "ten_high parses");
        return;
    }
    CHECK(ink_rows(&a, 64, 64) == ml_font_find("display10")->baseline, "a 10px box takes the 10px face, not the floor");
    ml_canvas_free(&a);

    /*
     * A word in a box too small for the named face has to keep its letters.
     * The merged display family must provide a smaller full-text cut.
     */
    static const char word[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"text\",\"rect\":[0,0,64,12],\"text\":\"Cloudy\","
        "\"font\":\"display32\",\"color\":\"#FFFFFF\",\"fit\":true}]}";
    if (!render_doc(word, 64, 64, &a)) {
        CHECK(false, "word parses");
        return;
    }
    CHECK(ink_total(&a, 64, 64) > 0,
          "letters survive a box too small for the named clock face");
    /* display-thin12 takes it at 1x, held there by the box height: a face that
     * carries every letter, descender reaching the twelfth row. */
    CHECK(ink_rows(&a, 64, 64) == 12, "and land in a font that has them");
    ml_canvas_free(&a);

    /*
     * A list widget names no single string to measure, since it fits each row
     * separately by design. With nothing to check coverage against, the only
     * safe stand-in is a full text font: a clock face fits the box and carries
     * the times, so the old rule drew an agenda's clock columns and dropped
     * every title.
     *
     * The stand-in is a text cut -- asserted through the registry, not through
     * a name the catalogue could change under -- and it is the cut the engine
     * picks for the row box on its own, so naming it draws the same list.
     */
    static const char list_named[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"agenda\",\"rect\":[0,0,64,14],\"max_items\":2,"
        "\"font\":\"micro7\",\"color\":\"#FFFFFF\",\"show_time\":true}]}";
    if (!render_doc(list_named, 64, 64, &a)) { CHECK(false, "list doc parses"); return; }
    CHECK(ink_total(&a, 64, 64) > 0, "an agenda in a 14px box draws");

    ml_sim *ls = ml_sim_create();
    if (!ls || ml_sim_load(ls, list_named) != 1) {
        CHECK(false, "list doc loads in the sim");
        ml_canvas_free(&a);
        return;
    }
    const ml_font *stand_in = ml_font_find(ml_sim_widget_font(ls, 0));
    ml_sim_destroy(ls);
    CHECK(stand_in != NULL, "the list's stand-in is a registered cut");
    if (!stand_in) { ml_canvas_free(&a); return; }
    CHECK(stand_in->role == ML_FONT_TEXT, "a clock face never hosts a text list");

    char list_face[256];
    snprintf(list_face, sizeof(list_face),
             "{\"canvas\":{\"width\":64,\"height\":64},\"background\":\"#000000\","
             "\"widgets\":[{\"type\":\"agenda\",\"rect\":[0,0,64,14],\"max_items\":2,"
             "\"font\":\"%s\",\"color\":\"#FFFFFF\",\"show_time\":true}]}",
             stand_in->name);
    if (!render_doc(list_face, 64, 64, &b)) { CHECK(false, "list face doc parses"); return; }
    CHECK(same_canvas(&a, &b, 64, 64),
          "naming the stand-in cut draws the same list");
    ml_canvas_free(&a);
    ml_canvas_free(&b);
}

static void test_render_purity(void)
{
    group("render purity");

    static const char doc[] =
        "{\"canvas\":{\"width\":64,\"height\":64},\"widgets\":["
        "{\"type\":\"clock\",\"rect\":[0,0,64,16]},"
        "{\"type\":\"agenda\",\"rect\":[0,20,64,40],\"max_items\":3}]}";

    ml_layout l;
    ml_diag   diag;
    if (!ml_layout_parse(doc, strlen(doc), &l, &diag)) {
        CHECK(false, "fixture layout parses");
        return;
    }

    ml_model m;
    ml_model_mock(&m, ML_MOCK_TYPICAL);

    ml_canvas a, b;
    ml_canvas_init(&a, l.w, l.h, NULL);
    ml_canvas_init(&b, l.w, l.h, NULL);

    ml_render(&l, &m, &a);
    ml_render(&l, &m, &b);

    /* Same inputs must give identical output. If this ever fails, something in
     * the renderer is reading the wall clock or uninitialised memory, and every
     * golden image below becomes meaningless. */
    CHECK(memcmp(a.px, b.px, (size_t)l.w * (size_t)l.h * sizeof(ml_rgb)) == 0,
          "rendering is deterministic");

    /* Rendering into a dirty canvas must give the same result as into a fresh
     * one, or the device's double buffer would show ghosting. */
    ml_canvas_clear(&b, ML_RGB(255, 0, 255));
    ml_render(&l, &m, &b);
    CHECK(memcmp(a.px, b.px, (size_t)l.w * (size_t)l.h * sizeof(ml_rgb)) == 0,
          "rendering fully overwrites previous contents");

    ml_canvas_free(&a);
    ml_canvas_free(&b);
}

/* ------------------------------------------------------- the FFI facade */

static const char k_ffi_doc[] =
    "{\"name\":\"ffitest\",\"canvas\":{\"width\":64,\"height\":32},"
    "\"brightness\":200,\"widgets\":["
    "{\"type\":\"rect\",\"id\":\"bg\",\"rect\":[0,0,64,10],\"color\":\"#202020\"},"
    "{\"type\":\"clock\",\"id\":\"c\",\"rect\":[0,12,64,16]}"
    "]}";

static void test_ffi(void)
{
    group("ffi facade");

    ml_sim *s = ml_sim_create();
    CHECK(s != NULL, "sim created");
    if (!s) return;

    CHECK(ml_sim_load(s, k_ffi_doc) == 1, "loads a valid layout");
    CHECK(ml_sim_width(s) == 64 && ml_sim_height(s) == 32, "reports canvas size");
    CHECK(strcmp(ml_sim_name(s), "ffitest") == 0, "reports layout name");
    CHECK(ml_sim_widget_count(s) == 2, "reports widget count");
    CHECK(strcmp(ml_sim_widget_type(s, 0), "rect") == 0, "reports widget type");
    CHECK(strcmp(ml_sim_widget_id(s, 1), "c") == 0, "reports widget id");

    int x, y, w, h;
    CHECK(ml_sim_widget_rect(s, 1, &x, &y, &w, &h) && x == 0 && y == 12 && w == 64 && h == 16,
          "reports widget rect");
    CHECK(!ml_sim_widget_rect(s, 99, &x, &y, &w, &h), "rejects a bad widget index");

    /* Hit testing must pick the topmost widget covering a pixel. */
    CHECK(ml_sim_hit_test(s, 5, 5) == 0, "hit test finds the first widget");
    CHECK(ml_sim_hit_test(s, 5, 20) == 1, "hit test finds the second widget");
    CHECK(ml_sim_hit_test(s, 5, 11) == -1, "hit test returns -1 in a gap");

    /*
     * A failed load must leave the previous layout intact. The designer keeps
     * rendering the last good version while the user is midway through
     * breaking their JSON, rather than flashing an empty panel on every
     * keystroke.
     */
    CHECK(ml_sim_load(s, "{ broken") == 0, "rejects malformed JSON");
    CHECK(ml_sim_width(s) == 64 && ml_sim_widget_count(s) == 2,
          "failed load preserves the previous layout");
    CHECK(strlen(ml_sim_error(s)) > 0, "failed load sets an error message");

    /* Accessors must never hand Dart a NULL char*. */
    CHECK(ml_sim_widget_type(s, 999) != NULL, "out of range type is not NULL");
    CHECK(ml_sim_widget_id(s, -1) != NULL, "negative index id is not NULL");
    CHECK(ml_sim_diag_at(s, 999) != NULL, "out of range diag is not NULL");
    CHECK(ml_sim_variant_name(999) != NULL, "out of range variant is not NULL");

    /* Reload the good layout for the rendering checks. */
    CHECK(ml_sim_load(s, k_ffi_doc) == 1, "reloads cleanly");

    const uint8_t *rgba = ml_sim_render_rgba(s);
    CHECK(rgba != NULL, "renders");
    CHECK(ml_sim_rgba_size(s) == 64 * 32 * 4, "reports the buffer size");

    bool opaque = true;
    for (int i = 0; i < 64 * 32; i++) {
        if (rgba[i * 4 + 3] != 255) opaque = false;
    }
    CHECK(opaque, "every pixel is fully opaque");

    /*
     * The guarantee the whole architecture rests on: what the designer draws
     * must be exactly what the panel receives. Render the same layout and
     * model through the plain core path and compare channel by channel.
     */
    ml_layout direct;
    ml_diag   ddiag;
    ml_model  dmodel;
    ml_canvas dcanvas;

    ml_layout_parse(k_ffi_doc, strlen(k_ffi_doc), &direct, &ddiag);
    ml_model_mock(&dmodel, ML_MOCK_TYPICAL);
    ml_canvas_init(&dcanvas, direct.w, direct.h, NULL);
    ml_render(&direct, &dmodel, &dcanvas);

    uint8_t *reference = (uint8_t *)malloc((size_t)direct.w * (size_t)direct.h * 3);
    ml_canvas_export_rgb888(&dcanvas, direct.brightness, reference);

    bool identical = true;
    for (int i = 0; i < direct.w * direct.h; i++) {
        if (rgba[i * 4 + 0] != reference[i * 3 + 0] ||
            rgba[i * 4 + 1] != reference[i * 3 + 1] ||
            rgba[i * 4 + 2] != reference[i * 3 + 2]) {
            identical = false;
            break;
        }
    }
    CHECK(identical, "FFI pixels are identical to the panel's pixels");

    free(reference);
    ml_canvas_free(&dcanvas);

    /* Brightness override has to actually change the output, and -1 has to
     * restore whatever the layout asked for. */
    uint64_t at_layout_brightness = fnv1a(rgba, (size_t)ml_sim_rgba_size(s));

    ml_sim_set_brightness(s, 40);
    uint64_t dimmed = fnv1a(ml_sim_render_rgba(s), (size_t)ml_sim_rgba_size(s));
    CHECK(dimmed != at_layout_brightness, "brightness override changes the render");

    ml_sim_set_brightness(s, -1);
    uint64_t restored = fnv1a(ml_sim_render_rgba(s), (size_t)ml_sim_rgba_size(s));
    CHECK(restored == at_layout_brightness, "brightness -1 restores the layout value");

    /* Switching fixtures must change what is drawn, or the variant picker is
     * doing nothing. */
    ml_sim_set_variant(s, ML_MOCK_COLD);
    uint64_t cold = fnv1a(ml_sim_render_rgba(s), (size_t)ml_sim_rgba_size(s));
    CHECK(cold != restored, "changing the mock variant changes the render");
    ml_sim_set_variant(s, ML_MOCK_TYPICAL);

    /* Round trip through the same writer the device uses. */
    const char *json = ml_sim_to_json(s);
    CHECK(json && strlen(json) > 0, "serializes to JSON");

    ml_sim *reloaded = ml_sim_create();
    CHECK(ml_sim_load(reloaded, json) == 1, "its own output reloads");
    CHECK(ml_sim_widget_count(reloaded) == 2, "round trip preserves widgets");
    CHECK(ml_sim_width(reloaded) == 64, "round trip preserves canvas");
    ml_sim_destroy(reloaded);

    /* Catalogue drives the designer's pickers, so it must be non-empty. */
    CHECK(ml_sim_font_count() >= 3, "fonts enumerated");
    CHECK(strlen(ml_sim_font_name(0)) > 0, "font names available");
    CHECK(ml_sim_font_height(0) > 0, "font heights available");

    /* The role the designer filters its pickers on. Crosses as an int, so the
     * enumerator order is part of the contract. Read by name rather than by
     * position: the registry is sorted by height, so which cut lands first is
     * a property of the catalogue's sizes, not of the ABI. */
    bool saw_text = false, saw_digits = false, saw_icons = false;
    for (int i = 0; i < ml_sim_font_count(); i++) {
        const char *name = ml_sim_font_name(i);
        if (strcmp(name, "display-thin8") == 0)
            saw_text = ml_sim_font_role(i) == (int)ML_FONT_TEXT;
        if (strcmp(name, "micro7") == 0)
            saw_digits = ml_sim_font_role(i) == (int)ML_FONT_DIGITS;
        if (strcmp(name, "wx16") == 0)
            saw_icons = ml_sim_font_role(i) == (int)ML_FONT_ICONS;
    }
    CHECK(saw_text, "a text cut crosses the boundary as text");
    CHECK(saw_digits, "the HUD cut crosses the boundary as digits");
    CHECK(saw_icons, "wx16 crosses the boundary as an icon set");
    CHECK(ml_sim_font_role(9999) == (int)ML_FONT_TEXT, "a bad index reads as text");
    CHECK(ml_sim_type_count() == 17, "all widget types enumerated");
    CHECK(ml_sim_bind_count() > 10, "bind paths enumerated");

    /* Every advertised bind path must actually resolve, or the inspector would
     * offer users paths that silently render as a placeholder. */
    ml_model probe;
    ml_model_mock(&probe, ML_MOCK_TYPICAL);
    bool all_resolve = true;
    for (int i = 0; i < ml_sim_bind_count(); i++) {
        bool is_num; double num; const char *sval;
        if (!ml_model_lookup(&probe, ml_sim_bind_at(i), &is_num, &num, &sval)) {
            all_resolve = false;
            printf("        unresolvable bind path: %s\n", ml_sim_bind_at(i));
        }
    }
    CHECK(all_resolve, "every advertised bind path resolves");

    /* Every advertised widget type must be recognised by the parser. */
    bool all_types = true;
    for (int i = 0; i < ml_sim_type_count(); i++) {
        if (ml_widget_type_from_name(ml_sim_type_name(i)) == ML_W_UNKNOWN) {
            all_types = false;
            printf("        unrecognised widget type: %s\n", ml_sim_type_name(i));
        }
    }
    CHECK(all_types, "every advertised widget type is recognised");

    CHECK(ml_sim_render_version() == ML_RENDER_VERSION, "reports the engine version");

    /* A fresh sim with no layout must not render or crash. */
    ml_sim *empty = ml_sim_create();
    CHECK(ml_sim_render_rgba(empty) == NULL, "unloaded sim renders nothing");
    CHECK(ml_sim_rgba_size(empty) == 0, "unloaded sim reports zero size");
    ml_sim_destroy(empty);

    /* NULL handles must be survivable, since Dart can pass one after a failed
     * create. */
    ml_sim_destroy(NULL);
    CHECK(ml_sim_render_rgba(NULL) == NULL, "NULL sim renders nothing");
    CHECK(ml_sim_width(NULL) == 0, "NULL sim reports zero width");
    CHECK(ml_sim_error(NULL) != NULL, "NULL sim error is not NULL");

    ml_sim_destroy(s);
}

/* --------------------------------------------------------- golden images */

#define GOLDEN_PATH "test/golden/digests.txt"

typedef struct {
    char     key[64];
    uint64_t digest;
} golden_entry;

static golden_entry g_golden[64];
static int          g_golden_count;

static void golden_load(void)
{
    size_t len = 0;
    char *text = read_file(GOLDEN_PATH, &len);
    if (!text) return;

    char *line = strtok(text, "\n");
    while (line && g_golden_count < 64) {
        if (*line != '#' && *line != '\0') {
            char key[64];
            unsigned long long digest;
            if (sscanf(line, "%63s %llx", key, &digest) == 2) {
                snprintf(g_golden[g_golden_count].key, sizeof(g_golden[0].key), "%s", key);
                g_golden[g_golden_count].digest = (uint64_t)digest;
                g_golden_count++;
            }
        }
        line = strtok(NULL, "\n");
    }
    free(text);
}

static bool golden_lookup(const char *key, uint64_t *out)
{
    for (int i = 0; i < g_golden_count; i++) {
        if (!strcmp(g_golden[i].key, key)) { *out = g_golden[i].digest; return true; }
    }
    return false;
}

static void test_display_settings(void)
{
    group("display settings");

    /* Factory defaults: a fresh model is a 12-hour, Fahrenheit device, and
     * the firmware overwrites these per frame from the owner config. */
    ml_model m;
    ml_model_init(&m);
    CHECK(m.clock_12h == true, "clock defaults to 12-hour");
    CHECK(m.temp_f == true, "temperature defaults to Fahrenheit");

    ml_model_mock(&m, ML_MOCK_TYPICAL);
    bool is_num;
    double num = 0.0;
    const char *sval = NULL;

    /* Typical mock: 21.4 C is 70.52 F, which rounds to 71. */
    m.temp_f = true;
    CHECK(ml_model_lookup(&m, "weather.temp", &is_num, &num, &sval) && !is_num,
          "weather.temp is a string path");
    CHECK(sval && strcmp(sval, "71" ML_DEGREE_GLYPH "F") == 0,
          "weather.temp renders Fahrenheit");
    CHECK(ml_model_lookup(&m, "weather.temp_max", &is_num, &num, &sval) && is_num,
          "weather.temp_max is a number");
    CHECK(num > 75.19 && num < 75.21, "temp_max converts to Fahrenheit");
    CHECK(ml_model_lookup(&m, "weather.temp_min", &is_num, &num, &sval) &&
          num > 57.19 && num < 57.21, "temp_min converts to Fahrenheit");

    m.temp_f = false;
    CHECK(ml_model_lookup(&m, "weather.temp", &is_num, &num, &sval) && sval &&
          strcmp(sval, "21" ML_DEGREE_GLYPH "C") == 0,
          "weather.temp renders Celsius");
    CHECK(ml_model_lookup(&m, "weather.temp_max", &is_num, &num, &sval) &&
          num == 24.0, "temp_max stays Celsius");
    CHECK(ml_model_lookup(&m, "weather.temp_min", &is_num, &num, &sval) &&
          num == 14.0, "temp_min stays Celsius");

    /* The raw provider paths are untouched by the unit setting. */
    CHECK(ml_model_lookup(&m, "weather.temp_c", &is_num, &num, &sval) &&
          num > 21.39 && num < 21.41, "temp_c stays Celsius by name");
    CHECK(ml_model_lookup(&m, "weather.temp_max_c", &is_num, &num, &sval) &&
          num == 24.0, "temp_max_c stays Celsius by name");

    /*
     * The clock setting reaches the panel through the model, observable via
     * the sim: both 12-hour and 24-hour clocks use the merged display face.
     */
    ml_sim *s = ml_sim_create();
    CHECK(s != NULL, "sim created");
    if (s) {
        static const char clockdoc[] =
            "{\"canvas\":{\"width\":64,\"height\":32},\"background\":\"#000000\","
            "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,16],"
            "\"font\":\"display16\",\"color\":\"#FFFFFF\"}]}";
        CHECK(ml_sim_load(s, clockdoc) == 1, "clock-only doc loads");

        /*
         * The clock setting reaches the panel through the model. Both faces
         * stay on the display font (the 12-hour face is plain "%l:%M", no
         * AM/PM), but the evening mock renders differently: 10:07 vs 22:07.
         */
        ml_sim_set_variant(s, ML_MOCK_EVENING);   /* 22:07 */
        ml_sim_set_clock12h(s, 1);
        const uint8_t *r12 = ml_sim_render_rgba(s);
        const int rsz = ml_sim_rgba_size(s);
        const uint64_t h12 = r12 ? fnv1a(r12, (size_t)rsz) : 0;
        ml_sim_set_clock12h(s, 0);
        const uint8_t *r24 = ml_sim_render_rgba(s);
        const uint64_t h24 = r24 ? fnv1a(r24, (size_t)rsz) : 0;
        CHECK(rsz > 0 && h12 != 0 && h24 != 0, "clock renders in both modes");
        CHECK(h12 != h24, "12-hour and 24-hour faces differ (10:07 vs 22:07)");
        CHECK(strcmp(ml_sim_widget_font(s, 0), "display16") == 0,
              "both clock faces stay on the display font");

        /* The 24-hour choice survives a data-variant switch, which re-mocks
         * the model; a reset to the 12-hour default would show 10:07 again. */
        ml_sim_set_variant(s, ML_MOCK_EVENING);
        const uint8_t *r24b = ml_sim_render_rgba(s);
        CHECK(r24b && fnv1a(r24b, (size_t)rsz) == h24,
              "the clock choice survives a variant switch");

        /* An explicit widget format beats the device setting. */
        static const char pinned[] =
            "{\"canvas\":{\"width\":64,\"height\":32},\"background\":\"#000000\","
            "\"widgets\":[{\"type\":\"clock\",\"rect\":[0,0,64,16],"
            "\"font\":\"display16\",\"format\":\"%H:%M\",\"color\":\"#FFFFFF\"}]}";
        CHECK(ml_sim_load(s, pinned) == 1, "pinned doc loads");
        ml_sim_set_clock12h(s, 1);
        const uint8_t *rp = ml_sim_render_rgba(s);
        CHECK(rp && fnv1a(rp, (size_t)rsz) == h24,
              "an explicit 24-hour format beats the 12-hour setting");

        /* The unit setting changes what the panel draws: the same layout
         * bound to weather.temp renders different bytes in F and C. */
        static const char tempdoc[] =
            "{\"canvas\":{\"width\":64,\"height\":32},\"background\":\"#000000\","
            "\"widgets\":[{\"type\":\"text\",\"rect\":[0,0,64,8],"
            "\"font\":\"display-thin9\",\"bind\":\"weather.temp\",\"color\":\"#FFFFFF\"}]}";
        CHECK(ml_sim_load(s, tempdoc) == 1, "temp doc loads");
        ml_sim_set_variant(s, ML_MOCK_TYPICAL);
        ml_sim_set_tempf(s, 1);
        const uint8_t *fa = ml_sim_render_rgba(s);
        const int fsz = ml_sim_rgba_size(s);
        /* The render buffer is one per sim and reused, so the F frame must
         * be copied before the C render overwrites it. */
        uint8_t *f_copy = (uint8_t *)malloc((size_t)fsz);
        if (f_copy && fa) memcpy(f_copy, fa, (size_t)fsz);
        ml_sim_set_tempf(s, 0);
        const uint8_t *ca = ml_sim_render_rgba(s);
        CHECK(f_copy && ca && fsz > 0 &&
              memcmp(f_copy, ca, (size_t)fsz) != 0,
              "Fahrenheit and Celsius frames differ");
        free(f_copy);

        ml_sim_destroy(s);
    }
}

static void test_countdown(void)
{
    group("countdown");

    static const char doc[] =
        "{\"canvas\":{\"width\":64,\"height\":16},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"countdown\",\"rect\":[0,0,64,16],"
        "\"until\":1785501905,\"font\":\"display-thin16\",\"color\":\"#FFFFFF\"}]}";

    ml_layout l;
    ml_diag   diag;
    CHECK(ml_layout_parse(doc, strlen(doc), &l, &diag), "countdown doc parses");
    CHECK(l.count == 1, "one widget parsed");
    CHECK(l.widgets[0].type == ML_W_COUNTDOWN, "widget type is countdown");
    CHECK(l.widgets[0].until_s == 1785501905, "until parsed");

    /* Round-trip preserves the deadline. */
    char json[1024];
    size_t n = ml_layout_write(&l, json, sizeof(json));
    CHECK(n > 0 && n < sizeof(json), "layout serializes");
    ml_layout r;
    ml_diag   rdiag;
    CHECK(ml_layout_parse(json, n, &r, &rdiag), "serialized layout reparses");
    CHECK(r.widgets[0].until_s == 1785501905, "until survives round-trip");

    ml_model  m;
    ml_canvas c;
    ml_model_mock(&m, ML_MOCK_TYPICAL);
    ml_canvas_init(&c, l.w, l.h, NULL);

    /* Active target (2d 03:04:05 ahead of the fixed mock now): non-black ink. */
    ml_render(&l, &m, &c);
    uint8_t *rgb = (uint8_t *)malloc((size_t)l.w * (size_t)l.h * 3);
    ml_canvas_export_rgb888(&c, l.brightness, rgb);
    bool ink = false;
    for (int i = 0; i < l.w * l.h * 3; i++) {
        if (rgb[i] > 0) { ink = true; break; }
    }
    CHECK(ink, "active countdown draws ink");

    /* Expired: 90 seconds past zeroes the readout, and the blink phase (the
     * wall-clock second's parity) changes the frame. */
    l.widgets[0].until_s = 1785317970;
    m.now.second = 0;
    ml_render(&l, &m, &c);
    ml_canvas_export_rgb888(&c, l.brightness, rgb);
    const uint64_t h_even = fnv1a(rgb, (size_t)l.w * (size_t)l.h * 3);
    m.now.second = 1;
    ml_render(&l, &m, &c);
    ml_canvas_export_rgb888(&c, l.brightness, rgb);
    const uint64_t h_odd = fnv1a(rgb, (size_t)l.w * (size_t)l.h * 3);
    CHECK(h_even != h_odd, "expired readout blinks with the second parity");

    /* Clamp: any past deadline renders the same zeroed frame, no negative-time
     * wrap. */
    m.now.second = 0;
    l.widgets[0].until_s = 1;
    ml_render(&l, &m, &c);
    ml_canvas_export_rgb888(&c, l.brightness, rgb);
    const uint64_t h_clamp = fnv1a(rgb, (size_t)l.w * (size_t)l.h * 3);
    CHECK(h_clamp == h_even, "past deadlines clamp to 00:00:00");

    free(rgb);
    ml_canvas_free(&c);
}

enum { countdown_deadline = 1798761600 };

typedef struct {
    ml_widget w;
    ml_model m;
    ml_canvas frame, last, reference;
    const ml_font *font;
    int scale;
} readout_probe;

static int hms(int hour, int minute, int second)
{
    return hour * 3600 + minute * 60 + second;
}

static void readout_box(readout_probe *p, const char *font, ml_rect box, bool fit)
{
    snprintf(p->w.font, sizeof(p->w.font), "%s", font);
    p->w.rect = box;
    p->w.fit = fit;
    p->w.scale = 1;
    p->w.auto_font = p->w.has_smooth = false;
    p->w.align = ML_ALIGN_LEFT;
    p->w.valign = ML_VALIGN_TOP;
}

static void render_readout(readout_probe *p)
{
    ml_rgb *old = p->last.px;
    p->last.px = p->frame.px;
    p->frame.px = old;
    ml_canvas_clear(&p->frame, ml_black);
    ml_render_widget(&p->w, &p->m, &p->frame);
    p->scale = 0;
    p->font = ml_widget_resolve_font(&p->w, &p->m, &p->scale);
}

static void countdown_tick(readout_probe *p, int remaining)
{
    p->m.now.epoch_s = countdown_deadline - remaining;
    p->m.now.second = (int)(p->m.now.epoch_s % 60);
    render_readout(p);
}

/* Independent whole-pixel oracle: raw font widths, then a proportional draw
 * of each real glyph. No production tabular measurement, pen or alignment. */
typedef struct {
    ml_rect bounds;
    int edge[ML_FORMAT_LEN + 1];  /* cell starts relative to bounds.x, then line end */
} readout_line;

static readout_line reference_line(readout_probe *p, ml_rect box, const char *text, ml_rgb color)
{
    readout_line line = {0};
    ml_canvas_clear(&p->reference, ml_black);
    const ml_font *f = p->font;
    const bool numeric = strpbrk(text, "0123456789") != NULL;
    const bool eligible = f && f->role != ML_FONT_ICONS && ml_font_covers(f, text) &&
                          (!numeric || ml_font_covers(f, "0123456789"));
    CHECK(eligible, "reported face can draw every glyph for the expected shape as text");
    CHECK(p->scale >= 256 && p->scale % 256 == 0, "whole-pixel case reports an integral scale");
    if (!eligible || p->scale < 256 || p->scale % 256) return line;

    const int z = p->scale / 256;
    int cell = 0;
    if (numeric) {
        for (int d = '0'; d <= '9'; d++) {
            const int width = f->widths[d - f->first];
            if (width > cell) cell = width;
        }
    }
    const int len = (int)strlen(text);
    for (int i = 0; i < len; i++) {
        const int slot = text[i] >= '0' && text[i] <= '9' ? cell : f->widths[text[i] - f->first];
        line.edge[i + 1] = line.edge[i] + (slot + (i + 1 < len ? f->gap : 0)) * z;
    }
    const int width = line.edge[len], height = f->height * z;
    int x = box.x, y = box.y;
    if (p->w.align == ML_ALIGN_RIGHT) x += box.w - width;
    if (p->w.align == ML_ALIGN_CENTER) x += (box.w - width) / 2;
    if (p->w.valign == ML_VALIGN_BOTTOM) y += box.h - height;
    if (p->w.valign == ML_VALIGN_MIDDLE) y += (box.h - height) / 2;
    line.bounds = ML_RECT(x, y, width, height);

    ml_canvas *ref = &p->reference;
    ml_canvas_push_clip(ref, box);
    for (int i = 0; i < len; i++) {
        const char ch[2] = {text[i], '\0'};
        const int slot = line.edge[i + 1] - line.edge[i] - (i + 1 < len ? f->gap * z : 0);
        const int pad = slot - f->widths[text[i] - f->first] * z;
        ml_text_draw(ref, f, x + line.edge[i] + pad / 2, y, ch, color, p->scale);
    }
    ml_canvas_pop_clip(ref);
    return line;
}

static readout_line check_whole_line(readout_probe *p, const char *text, ml_rgb color)
{
    const readout_line line = reference_line(p, p->w.rect, text, color);
    CHECK(same_canvas(&p->frame, &p->reference, p->frame.w, p->frame.h), text);
    return line;
}

static readout_line whole_tick(readout_probe *p, int remaining, const char *text, int channel)
{
    countdown_tick(p, remaining);
    return check_whole_line(p, text, ML_RGB(channel,channel,channel));
}

/* Compare a rectangle row by row, optionally translated in x on b. */
static bool same_region(const ml_canvas *a, const ml_canvas *b, ml_rect r, int dx)
{
    const int bx = r.x + dx;
    if (r.w < 0 || r.h < 0 || r.x < 0 || bx < 0 || r.x + r.w > a->w || bx + r.w > b->w ||
        r.y < 0 || r.y + r.h > a->h || r.y + r.h > b->h)
        return false;
    for (int y = r.y; y < r.y + r.h; y++) {
        if (memcmp(a->px + y*a->w + r.x, b->px + y*b->w + bx, (size_t)r.w * sizeof(ml_rgb)))
            return false;
    }
    return true;
}

static bool same_columns(const ml_canvas *a, int ax, const ml_canvas *b, int bx, int width)
{
    return a->h == b->h && same_region(a, b, ML_RECT(ax,0,width,a->h), bx - ax);
}

static void check_tick_cells(const readout_probe *p, const readout_line *line,
                             const char *before, const char *after)
{
    for (int i = 0; after[i]; i++) {
        const int x = line->bounds.x + line->edge[i];
        const int width = line->edge[i + 1] - line->edge[i];
        CHECK(same_columns(&p->frame, x, &p->last, x, width) == (before[i] == after[i]),
              "only cells whose character changed have different pixels");
    }
}

static void countdown_family_ticks(readout_probe *p)
{
    group("countdown: stock minute and carry");
    const int start = 86400 + hms(4,18,0);
    const ml_font *first = NULL;
    int scale = 0;
    char previous[ML_FORMAT_LEN];
    for (int r = start; r >= start - 61; r--) {
        char text[ML_FORMAT_LEN];
        snprintf(text, sizeof(text), "1d 04:%02d:%02d", r/60%60, r%60);
        const readout_line line = whole_tick(p, r, text, 255);
        if (r == start) {
            first = p->font;
            scale = p->scale;
            CHECK(first && !strcmp(first->family, "display-thin"), "stock family retained");
        } else {
            CHECK(p->font == first && p->scale == scale, "family cut and scale hold through rollover");
            check_tick_cells(p, &line, previous, text);
        }
        CHECK(line.bounds.w <= p->w.rect.w && line.bounds.h <= p->w.rect.h,
              "the complete tabular run fits without relying on the widget clip");
        strcpy(previous, text);
    }
    whole_tick(p, 86400 + hms(4,17,24), "1d 04:17:24", 255);
    const readout_line line = whole_tick(p, 4*86400 + hms(4,17,24), "4d 04:17:24", 255);
    CHECK(p->font == first && p->scale == scale, "changing the first digit keeps the same cut");
    check_tick_cells(p, &line, "1d 04:17:24", "4d 04:17:24");
}

static void countdown_pinned(readout_probe *p)
{
    group("countdown: pinned cuts, families and proportional controls");
    const ml_font *thin11 = ml_font_find("display-thin11");
    readout_box(p, "display-thin11", ML_RECT(5,3,124,27), false);
    p->w.align = ML_ALIGN_RIGHT;
    p->w.valign = ML_VALIGN_BOTTOM;
    p->w.scale = 2;
    whole_tick(p, hms(14,11,14), "14:11:14", 255);
    const readout_line line = whole_tick(p, hms(11,11,14), "11:11:14", 255);
    CHECK(p->font == thin11 && p->scale == 512 && line.bounds.w == 118 &&
          line.bounds.x == 11 && line.bounds.y == 8, "2x pinned right/bottom run");
    check_tick_cells(p, &line, "14:11:14", "11:11:14");

    readout_box(p, "display-thin", ML_RECT(0,0,59,11), false);
    whole_tick(p, hms(11,11,11), "11:11:11", 255);
    const ml_font *pin = p->font;
    CHECK(pin && !strcmp(pin->family, "display-thin") && p->scale == 256, "family at 1x");
    p->w.scale = 2;
    const readout_line doubled = whole_tick(p, hms(11,11,11), "11:11:11", 255);
    CHECK(p->font == pin && p->scale == 512 && doubled.bounds.w > p->w.rect.w,
          "pin multiplies the same cut even when cropped");

    /* Ordinary text and dates keep their colons at x=10 and 23, not 18 and 39. */
    readout_box(p, "display-thin11", ML_RECT(0,0,64,11), false);
    ml_widget control = p->w;
    strcpy(control.text, "11:11:11");
    strcpy(control.format, "%H:%M:%S");
    p->m.now.hour = p->m.now.minute = p->m.now.second = 11;
    ml_canvas_clear(&p->reference, ml_black);
    const int prop_x[] = {0,5,10,13,18,23,26,31};
    for (int i = 0; control.text[i]; i++) {
        const char glyph[2] = {control.text[i], 0};
        ml_text_draw(&p->reference, thin11, prop_x[i], 0, glyph, ml_white, 256);
    }
    CHECK(ml_text_width(thin11, control.text, 256) == 35, "ordinary digits still advance 35 pixels");
    for (int i = 0; i < 2; i++) {
        control.type = i ? ML_W_DATE : ML_W_TEXT;
        ml_canvas_clear(&p->frame, ml_black);
        ml_render_widget(&control, &p->m, &p->frame);
        CHECK(same_canvas(&p->frame, &p->reference, p->frame.w, p->frame.h),
              "ordinary text and dates keep proportional placements");
    }
}

/* A horizontal white stroke with equal partial edges and a solid interior.
 * Inverse gamma determines the edge value, not linear RGB 128. */
static bool fractional_stroke(const ml_canvas *c, int y, int left, int right)
{
    const ml_rgb a = ml_canvas_get(c, left, y), b = ml_canvas_get(c, right, y);
    if (a.r == 0 || a.r == 255 || a.r != a.g || a.r != a.b || memcmp(&a, &b, sizeof(a))) return false;
    for (int x = left + 1; x < right; x++) {
        const ml_rgb v = ml_canvas_get(c, x, y);
        if (v.r != 255 || v.g != 255 || v.b != 255) return false;
    }
    return true;
}

/* For thin11 HH:MM:SS at 349 Q8 in 96px: translate all 81 columns of
 * the left frame, including the partial edge of the last '4', by 15. */
static void check_right_fringe(readout_probe *p)
{
    ml_canvas *ref = &p->reference;
    ml_canvas_clear(ref, ml_black);
    for (int y = 0; y < ref->h; y++)
        memcpy(ref->px + y*ref->w + 15, p->last.px + y*p->last.w, 81 * sizeof(ml_rgb));
    const int fringe = ml_canvas_get(&p->last, 80, 8).r;
    CHECK(fringe > 0 && fringe < 255 && same_canvas(&p->frame, ref, ref->w, ref->h),
          "right-aligned line includes the translated fractional column at (95,8)");
}

static void countdown_fractional(readout_probe *p)
{
    group("countdown: fractional cells and containment");
    const ml_font *thin8 = ml_font_find("display-thin8");
    readout_box(p, "display-thin8", ML_RECT(0,0,80,12), false);
    whole_tick(p, hms(4,4,2), "04:04:02", 255);
    const ml_tabular_metrics m = ml_text_measure_tabular(thin8, "04:04:02");
    ml_canvas *ref = &p->reference, *frame = &p->frame;
    ml_canvas_clear(ref, ml_black);
    CHECK(m.width_1x == 47 && m.digit_cell == 6 &&
          ml_text_draw_tabular(ref, thin8, 0, 0, "04:04:02", ml_white, 256, m.digit_cell) == 47 &&
          same_canvas(frame, ref, ref->w, ref->h), "native tabular API advances and draws the reference line");
    p->w.fit = p->w.has_smooth = p->w.smooth = true;
    countdown_tick(p, hms(4,4,4));
    CHECK(p->font == thin8 && p->scale == 384, "thin8 fits at exactly 1.5x");
    ml_canvas_clear(ref, ml_black);
    CHECK(ml_text_draw(ref, thin8, 0, 0, "04:04:04", ml_white, 384) == 71 &&
          same_canvas(frame, ref, ref->w, ref->h), "all-widest fractional line equals the legacy blit");
    CHECK(fractional_stroke(frame, 3, 46, 49), "second colon retains the continuous Q8 pen");
    countdown_tick(p, hms(4,4,2));
    CHECK(p->font == thin8 && p->scale == 384 && fractional_stroke(frame, 9, 62, 69) &&
          ml_canvas_get(frame, 61, 9).r == 0 && ml_canvas_get(frame, 70, 9).r == 0,
          "narrow final digit is centered at its fractional origin");
    ml_canvas_clear(ref, ml_black);
    CHECK(ml_text_draw_tabular(ref, thin8, 0, 0, "04:04:02", ml_white, 384, m.digit_cell) == 71 &&
          fractional_stroke(ref, 9, 62, 69), "fractional primitive rounds only the final advance");

    const ml_font *thin11 = ml_font_find("display-thin11");
    readout_box(p, "display-thin11", ML_RECT(0,0,65,22), true);
    p->w.has_smooth = p->w.smooth = true;
    countdown_tick(p, hms(11,11,11));
    CHECK(p->font == thin11 && p->scale == 282, "width, not height, limits smooth Fit");
    countdown_tick(p, hms(14,14,14));
    CHECK(p->font == thin11 && p->scale == 282 && same_columns(frame, 0, &p->last, 0, 9) &&
          !same_canvas(frame, &p->last, frame->w, frame->h), "wide digits do not resize the smooth line");
    p->w.smooth = false;
    for (int width = 117; width <= 118; width++) {
        p->w.rect.w = width;
        whole_tick(p, hms(14,14,14), "14:14:14", 255);
        CHECK(p->font == thin11 && p->scale == (width == 117 ? 256 : 512), "blocky 2x threshold");
    }
    p->w.rect.w = 58;  /* A narrower cut would fit. This supported exact cut stays pinned. */
    const readout_line clipped = whole_tick(p, hms(14,14,14), "14:14:14", 255);
    CHECK(p->font == thin11 && clipped.bounds.w == 59, "minimum scale can clip an exact Fit");

    p->w.rect = ML_RECT(0,0,96,15);
    p->w.smooth = true;
    countdown_tick(p, hms(14,14,14));
    ml_canvas_clear(ref, ml_black);
    CHECK(p->font == thin11 && p->scale == 349 && ml_canvas_get(frame, 80, 8).r > 0 &&
          ml_text_draw_tabular(ref, thin11, 0, 0, "14:14:14", ml_white, 349, 8) == 80,
          "logical advance 80 still inks an 81st pixel");
    p->w.align = ML_ALIGN_RIGHT;
    countdown_tick(p, hms(14,14,14));
    check_right_fringe(p);
    p->w.align = ML_ALIGN_LEFT;
    ml_canvas_push_clip(frame, ML_RECT(0,0,80,15));
    countdown_tick(p, hms(14,14,14));
    ml_canvas_pop_clip(frame);
    CHECK(same_columns(frame, 0, &p->last, 15, 80) && ink_right(frame, frame->w, frame->h) < 80,
          "real 80px parent clip removes the fringe and preserves the intersection");
}

static void countdown_fallbacks(readout_probe *p)
{
    group("countdown: Auto, incomplete cuts and clipping");
    const struct { const char *name; int w, h; bool automatic, smooth; } cases[] = {
        {"display-thin6",128,12,false,false}, {"display-thin6",128,12,true,false},
        {"display-thin12",128,12,false,false},
        {"micro7",23,7,false,false}, {"wx16",20,16,true,false}, {"display-thin11",20,4,true,true}
    };
    for (size_t i = 0; i < sizeof(cases)/sizeof(cases[0]); i++) {
        readout_box(p, cases[i].name, ML_RECT(0,0,cases[i].w,cases[i].h), true);
        p->w.auto_font = cases[i].automatic;
        p->w.has_smooth = p->w.smooth = cases[i].smooth;
        whole_tick(p, hms(11,11,11), "11:11:11", 255);
        const ml_font *cut = p->font;
        const int scale = p->scale;
        const readout_line line = whole_tick(p, hms(14,14,14), "14:14:14", 255);
        const int rows = ink_rows(&p->frame, p->frame.w, p->frame.h);
        CHECK(p->font == cut && p->scale == scale && rows > 0, "fallback is stable and visible");
        if (i == 0) CHECK(cut == ml_font_find("display-thin6") && scale == 512 && rows == 10,
                          "named 6-row cut doubles its 5 ink rows");
        if (i == 1) CHECK(rows == p->w.rect.h, "Auto fills all 12 rows, beating the 10-row preference");
        if (i == 2) CHECK(cut == ml_font_find("display-thin12") && scale == 256 && rows == 11,
                          "a native 12-row cut is eligible but inks only 11 of those rows");
        if (cases[i].h == 4) {
            CHECK(line.bounds.w > p->w.rect.w && line.bounds.h > p->w.rect.h && rows <= p->w.rect.h,
                  "too-small box shows the clipped intersection, not a shrunken or blank line");
            for (int j = 0; cut && j < ml_font_count(); j++) {
                const ml_font *f = ml_font_at(j);
                if (f->role != ML_FONT_ICONS && ml_font_covers(f, "0123456789:"))
                    CHECK(cut->height <= f->height, "no shorter eligible clipped face was skipped");
            }
        }
    }
}

static void countdown_boundaries(readout_probe *p)
{
    group("countdown: shape changes, placeholder and expiry");
    readout_box(p, "display-thin11", ML_RECT(4,2,100,15), false);
    p->w.align = ML_ALIGN_CENTER;
    p->w.valign = ML_VALIGN_MIDDLE;
    const struct { int remaining; const char *text; int width, x, channel; } cases[] = {
        {10*86400, "10d 00:00:00",89,9,255}, {10*86400-1, "9d 23:59:59",80,14,255},
        {10*86400-2, "9d 23:59:58",80,14,255}, {86400, "1d 00:00:00",80,14,255},
        {86399, "23:59:59",59,24,255}, {86398, "23:59:58",59,24,255},
        {1, "00:00:01",59,24,255}, {0, "00:00:00",59,24,90},
        {-1, "00:00:00",59,24,255}, {-2, "00:00:00",59,24,90}
    };
    const ml_font *thin11 = ml_font_find("display-thin11");
    for (size_t i = 0; i < sizeof(cases)/sizeof(cases[0]); i++) {
        const readout_line line = whole_tick(p, cases[i].remaining, cases[i].text, cases[i].channel);
        CHECK(p->font == thin11 && p->scale == 256 && line.bounds.x == cases[i].x &&
              line.bounds.w == cases[i].width && line.bounds.y == 4, "only a shape change recenters");
    }
    p->w.until_s = 0;
    const readout_line dash = whole_tick(p, 123, "--:--:--", 90);
    CHECK(dash.bounds.x == 36 && dash.bounds.y == 4 && dash.bounds.w == 35, "unset target: literal dashes");
    p->w.until_s = countdown_deadline;
    p->m.now.valid = false;
    whole_tick(p, 123, "--:--:--", 90);
    CHECK(same_canvas(&p->frame, &p->last, p->frame.w, p->frame.h), "unsynced and unset are identical");

    p->m.now.valid = true;
    const ml_widget original = p->w;
    whole_tick(p, 86400, "1d 00:00:00", 255);
    readout_box(p, "display-thin", ML_RECT(0,0,64,12), true);
    whole_tick(p, 4, "00:00:04", 255);
    p->w = original;
    whole_tick(p, 86400, "1d 00:00:00", 255);
    CHECK(p->font == thin11 && p->scale == 256, "return to original cut after another shape/style");
}

static void test_countdown_typography(void)
{
    group("countdown typography");
    /* Extra black margin lets the oracle detect drawing outside the widget.
     * The stock widget geometry is unchanged; there is no second ticking clock. */
    static const char doc[] =
        "{\"canvas\":{\"width\":136,\"height\":32},\"background\":\"#000000\","
        "\"widgets\":[{\"type\":\"countdown\",\"rect\":[0,7,64,18],\"until\":1798761600,"
        "\"font\":\"display-thin\",\"fit\":true,\"align\":\"center\",\"valign\":\"middle\",\"color\":\"#FFFFFF\"}]}";
    ml_layout l;
    if (!ml_layout_parse(doc, sizeof(doc)-1, &l, NULL) || l.count != 1) {
        CHECK(false, "isolated countdown fixture parses");
        return;
    }
    readout_probe p = {.w = l.widgets[0], .m.now.valid = true};
    ml_rgb pixels[3][136*32];
    ml_canvas_init(&p.frame, l.w, l.h, pixels[0]);
    ml_canvas_init(&p.last, l.w, l.h, pixels[1]);
    ml_canvas_init(&p.reference, l.w, l.h, pixels[2]);
    countdown_family_ticks(&p);
    countdown_pinned(&p);
    countdown_fractional(&p);
    countdown_fallbacks(&p);
    countdown_boundaries(&p);
}

static readout_line clock_frame(readout_probe *p, int time, const char *text)
{
    p->m.now.hour = time / 3600;
    p->m.now.minute = time / 60 % 60;
    p->m.now.second = time % 60;
    render_readout(p);
    return check_whole_line(p, text, p->m.now.valid ? p->w.color : ml_rgb_scale(p->w.color, 90));
}

static void clock_typography(readout_probe *p)
{
    group("clock: stable cells, actual formats and fractional edges");
    p->w.type = ML_W_CLOCK;
    p->m.now.valid = p->m.clock_12h = true;
    const struct {
        ml_rect box;
        ml_valign valign;
        const char *format;
        int start, step;
        const char *ticks[3];
    } cases[] = {
        {ML_RECT(0,0,64,16), ML_VALIGN_TOP, "", hms(12,0,0), 60, {"12:00","12:01"}},
        {ML_RECT(0,7,64,18), ML_VALIGN_MIDDLE, "%H:%M:%S", hms(4,17,23), 1,
         {"04:17:23","04:17:24","04:17:25"}}
    };
    for (size_t i = 0; i < sizeof(cases)/sizeof(cases[0]); i++) {
        readout_box(p, "display-thin", cases[i].box, true);
        p->w.align = ML_ALIGN_CENTER;
        p->w.valign = cases[i].valign;
        strcpy(p->w.format, cases[i].format);
        for (int j = 0; j < 3 && cases[i].ticks[j]; j++) {
            const ml_font *previous = p->font;
            const int scale = p->scale;
            const readout_line line = clock_frame(p, cases[i].start + j*cases[i].step, cases[i].ticks[j]);
            CHECK(p->font && !strcmp(p->font->family, "display-thin") && line.bounds.w <= p->w.rect.w &&
                  line.bounds.h <= p->w.rect.h, "the whole clock fits in the requested family");
            if (j) {
                CHECK(p->font == previous && p->scale == scale, "clock cut and scale survive the tick");
                check_tick_cells(p, &line, cases[i].ticks[j-1], cases[i].ticks[j]);
            }
        }
    }

    readout_box(p, "display-thin11", ML_RECT(0,0,96,15), true);
    p->w.has_smooth = p->w.smooth = true;
    p->m.now.hour = p->m.now.minute = p->m.now.second = 14;
    render_readout(p);
    const ml_font *thin11 = ml_font_find("display-thin11");
    CHECK(p->font == thin11 && p->scale == 349, "smooth clock reports the exact fitted cut");
    p->w.align = ML_ALIGN_RIGHT;
    render_readout(p);
    CHECK(p->font == thin11 && p->scale == 349, "alignment does not change the fit");
    check_right_fringe(p);

    readout_box(p, "display-thin11", ML_RECT(0,0,96,15), false);
    p->w.align = ML_ALIGN_CENTER;
    p->w.format[0] = '\0';
    const readout_line one = clock_frame(p, hms(9,59,0), "9:59");
    const readout_line two = clock_frame(p, hms(10,0,0), "10:00");
    CHECK(two.bounds.w - one.bounds.w == 9, "an unpadded hour gains a real digit cell and gap");
    p->m.now.valid = false;
    clock_frame(p, 0, "--:--");
    p->m.now.valid = true;

    /* An exact cut is a preference only if it carries the actual format as
     * text. In particular, do not require a colon for a seconds-only clock. */
    strcpy(p->w.format, "%H:%M:%S");
    readout_box(p, "wx16", ML_RECT(0,0,96,16), false);
    clock_frame(p, hms(11,11,11), "11:11:11");
    readout_box(p, "micro7", ML_RECT(0,0,96,7), false);
    clock_frame(p, hms(11,11,11), "11:11:11");
    strcpy(p->w.format, "%S");
    clock_frame(p, 11, "11");
    CHECK(p->font == ml_font_find("micro7"), "an eligible exact numerals face stays pinned");
    strcpy(p->w.format, "%l %p!");
    clock_frame(p, hms(1,0,0), "1 AM!");
    clock_frame(p, hms(13,0,0), "1 PM!");
}

/* A composite's first row has its own text column. Compare the entire row
 * with separately positioned glyphs: an unchanged but missing unit is a bug. */
static readout_line check_readout_row(readout_probe *p, ml_rect box, const char *text, ml_rgb color)
{
    const readout_line line = reference_line(p, box, text, color);
    CHECK(line.bounds.w <= box.w && line.bounds.h <= box.h &&
          same_region(&p->frame, &p->reference, ML_RECT(box.x,box.y,box.w,line.bounds.h), 0), text);
    return line;
}

static void weather_wind_typography(readout_probe *p)
{
    group("weather and wind: stable numeric rows");
    p->w.has_accent = true;
    p->w.accent = ML_RGB(102,217,239);
    p->w.line_gap = 1;
    p->m.weather = (ml_weather){.valid = true, .wind_dir_valid = true, .wind_dir_deg = 315,
                                .wind_gust_kph = 14, .code = ML_WX_PARTLY_CLOUDY};
    const struct { ml_widget_type type; ml_rect widget, column; const char *text[3]; } stock[] = {
        {ML_W_WEATHER, ML_RECT(22,8,42,24), ML_RECT(22,8,42,24),
         {"13" ML_DEGREE_GLYPH "C", "14" ML_DEGREE_GLYPH "C", "57" ML_DEGREE_GLYPH "F"}},
        {ML_W_WIND, ML_RECT(0,8,64,24), ML_RECT(25,8,39,24), {"10 km/h", "11 km/h", "7 mph"}}
    };
    for (size_t i = 0; i < sizeof(stock)/sizeof(stock[0]); i++) {
        readout_box(p, "display-thin", stock[i].widget, true);
        p->w.type = stock[i].type;
        const ml_rect col = stock[i].column;
        for (int j = 0; j < 3; j++) {
            p->m.weather.temp_c = j ? 14 : 13;
            p->m.weather.wind_kph = j ? 11 : 10;
            p->m.temp_f = j == 2;
            const ml_font *previous = p->font;
            const int scale = p->scale;
            render_readout(p);
            const readout_line line = check_readout_row(p, col, stock[i].text[j], p->w.color);
            CHECK(p->font && !strcmp(p->font->family, "display-thin"), "stock family retained");
            if (j == 1) {
                CHECK(p->font == previous && p->scale == scale, "the changed number does not resize its row");
                check_tick_cells(p, &line, stock[i].text[0], stock[i].text[1]);
                const int end = col.y + line.bounds.h;
                CHECK(same_region(&p->frame, &p->last, ML_RECT(0,end,p->frame.w,p->frame.h-end), 0) &&
                      same_columns(&p->frame, 0, &p->last, 0, col.x), "secondary rows and graphic stay put");
            }
            if (stock[i].type == ML_W_WIND && !p->m.temp_f) {
                const int pitch = line.bounds.h + p->w.line_gap;
                check_readout_row(p, ML_RECT(col.x,col.y+pitch,col.w,col.h-pitch), "NW 14", p->w.accent);
            }
        }
        if (stock[i].type == ML_W_WEATHER) {
            p->m.temp_f = false;
            p->m.weather.temp_c = -4.5f;
            render_readout(p);
            check_readout_row(p, col, "-4" ML_DEGREE_GLYPH "C", p->w.color);
        }
    }
}

static void test_readout_typography(void)
{
    readout_probe p = {.w = {.visible = true, .color = ml_white}};
    ml_rgb pixels[3][96*32];
    ml_canvas_init(&p.frame, 96, 32, pixels[0]);
    ml_canvas_init(&p.last, 96, 32, pixels[1]);
    ml_canvas_init(&p.reference, 96, 32, pixels[2]);
    clock_typography(&p);
    weather_wind_typography(&p);
}

static bool px_black(ml_rgb p)
{
    return p.r == 0 && p.g == 0 && p.b == 0;
}

/*
 * The precip chart: one full-height bar where the chance is 100%, nothing
 * where it is 0%, and a baseline-only placeholder before the forecast lands.
 */
static void test_precip(void)
{
    group("precip chart");

    const char *doc =
        "{\"name\":\"p\",\"canvas\":{\"width\":48,\"height\":24},"
        "\"background\":\"#000000\",\"widgets\":["
        "{\"type\":\"precip\",\"rect\":[0,0,48,24],"
        "\"color\":\"#5AA0E0\",\"accent\":\"#2A3B4D\"}]}";

    ml_layout l;
    ml_diag   diag;
    ml_model  m;
    ml_canvas c;

    CHECK(ml_layout_parse(doc, strlen(doc), &l, &diag), "precip layout parses");
    CHECK(diag.count == 0, "precip layout parses clean");

    /* Hour 0 at 100%, the rest at zero: exactly one full-height bar. The box
     * is 48 wide, so each of the 12 columns is 4px. */
    ml_model_mock(&m, ML_MOCK_TYPICAL);
    for (int i = 0; i < ML_PRECIP_HOURS; i++) m.weather.precip_hourly[i] = 0;
    m.weather.precip_hourly[0]     = 100;
    m.weather.precip_hourly_valid  = true;

    CHECK(ml_canvas_init(&c, l.w, l.h, NULL), "precip canvas allocates");
    ml_render(&l, &m, &c);

    /* Baseline is the bottom row; a 24px box puts it at y=23. */
    CHECK(!px_black(ml_canvas_get(&c, 0, 23)), "baseline is drawn");
    /* The 100% bar (column 0, x=1..2) inks a mid-height row... */
    CHECK(!px_black(ml_canvas_get(&c, 1, 5)), "100% bar inks the middle");
    /* ...while a zero-chance hour (column 1, x=5) stays dark there. */
    CHECK(px_black(ml_canvas_get(&c, 5, 5)), "0% hour draws no bar");
    ml_canvas_free(&c);

    /* No forecast yet: baseline only, no bars and no reference lines. */
    ml_model_mock(&m, ML_MOCK_COLD);
    CHECK(!m.weather.precip_hourly_valid, "cold mock has no hourly forecast");

    CHECK(ml_canvas_init(&c, l.w, l.h, NULL), "precip canvas allocates (cold)");
    ml_render(&l, &m, &c);
    CHECK(!px_black(ml_canvas_get(&c, 0, 23)), "placeholder baseline is drawn");
    CHECK(px_black(ml_canvas_get(&c, 1, 0)), "placeholder draws no bars");
    ml_canvas_free(&c);
}

/*
 * Ink statistics for a rectangle of the canvas: the count and the summed
 * coordinates. Enough to ask "which way does that point?" and "is anything
 * drawn here at all?" without reading the draw code back.
 */
typedef struct {
    int count;
    int sum_x;
    int sum_y;
} ink_stat;

static ink_stat ink_measure(const ml_canvas *c, int x0, int y0, int w, int h)
{
    ink_stat s = {0, 0, 0};
    for (int y = y0; y < y0 + h; y++) {
        if (y < 0 || y >= c->h) continue;
        for (int x = x0; x < x0 + w; x++) {
            if (x < 0 || x >= c->w) continue;
            if (px_black(ml_canvas_get(c, x, y))) continue;
            s.count++;
            s.sum_x += x - x0;
            s.sum_y += y - y0;
        }
    }
    return s;
}

/* Brightest channel anywhere in the rectangle. Tells full-colour content from
 * the dimmed placeholder a widget draws when its data has not arrived. */
static int max_channel(const ml_canvas *c, int x0, int y0, int w, int h)
{
    int most = 0;
    for (int y = y0; y < y0 + h; y++) {
        if (y < 0 || y >= c->h) continue;
        for (int x = x0; x < x0 + w; x++) {
            if (x < 0 || x >= c->w) continue;
            const ml_rgb p = ml_canvas_get(c, x, y);
            if (p.r > most) most = p.r;
            if (p.g > most) most = p.g;
            if (p.b > most) most = p.b;
        }
    }
    return most;
}

static bool band_equal(const ml_canvas *a, const ml_canvas *b, int y0, int h)
{
    return same_region(a, b, ML_RECT(0,y0,a->w,h), 0);
}

static void test_weather_rows(void)
{
    group("weather secondary rows");

    const ml_font *f = ml_font_find("display6");
    CHECK(f != NULL, "display6 is available");
    if (!f) return;

    ml_layout l;
    ml_layout_init(&l, 128, 64);
    l.count = 1;
    ml_widget *w = &l.widgets[0];
    w->type = ML_W_WEATHER;
    w->visible = true;
    w->fit = false;
    w->auto_font = false;
    w->line_gap = 1;
    w->color = ML_RGB(255, 255, 255);
    w->has_accent = true;
    w->accent = ML_RGB(80, 160, 240);
    snprintf(w->font, sizeof(w->font), "display6");

    ml_model m;
    ml_model_mock(&m, ML_MOCK_TYPICAL);
    m.temp_f = false;
    m.weather.valid = true;
    m.weather.code = ML_WX_PARTLY_CLOUDY;
    m.weather.temp_c = 21;
    m.weather.temp_max_c = 24;
    m.weather.temp_min_c = 14;

    ml_canvas actual, expected;
    const bool have_actual = ml_canvas_init(&actual, l.w, l.h, NULL);
    CHECK(have_actual, "weather canvas allocates");
    if (!have_actual) return;
    const bool have_expected = ml_canvas_init(&expected, l.w, l.h, NULL);
    CHECK(have_expected, "weather reference canvas allocates");
    if (!have_expected) { ml_canvas_free(&actual); return; }

    const char *rows[] = {"Cloudy", "H24 L14"};
    const char *prefixes[] = {"C", "H"};
    const ml_align aligns[] = {ML_ALIGN_LEFT, ML_ALIGN_CENTER, ML_ALIGN_RIGHT};
    for (int scale = 1; scale <= 2; scale++) {
        const int sc = scale * ML_SCALE_1X;
        const int fh = ml_text_height(f, sc);
        const int pitch = fh + w->line_gap;
        const int widths[] = {
            ml_text_width(f, rows[0], sc), ml_text_width(f, rows[1], sc),
        };
        const int fit_w = (widths[0] > widths[1] ? widths[0] : widths[1]) +
                          10 * scale;
        w->scale = scale;
        w->rect = ML_RECT(9, 3, fit_w, 3 * fh + 2 * w->line_gap);
        int resolved_scale = 0;
        CHECK(ml_widget_resolve_font(w, &m, &resolved_scale) == f &&
              resolved_scale == sc, "weather uses the pinned font and scale");
        CHECK(ml_text_width(f, "C", sc) == 3 * scale &&
              ml_text_width(f, "H", sc) == 3 * scale,
              "overflow fixture fits one three-pixel glyph before the marker");

        /* A full first glyph plus both dots, a marker narrower than its four
         * pixels, and complete rows. Expected overflow pixels are built from
         * the prefix and explicit dots, not the clipping code under test. */
        const int boxes[] = {7 * scale, 3 * scale, fit_w};
        for (int box = 0; box < 3; box++) {
            w->rect.w = boxes[box];
            for (int a = 0; a < 3; a++) {
                w->align = aligns[a];
                ml_render(&l, &m, &actual);
                ml_canvas_clear(&expected, ml_black);
                ml_canvas_push_clip(&expected, w->rect);
                for (int row = 0; row < 2; row++) {
                    const int y = w->rect.y + (row + 1) * pitch;
                    if (box == 2) {
                        const int spare = w->rect.w - widths[row];
                        const int offsets[] = {0, spare / 2, spare};
                        ml_text_draw(&expected, f, w->rect.x + offsets[a], y,
                                     rows[row], w->accent, sc);
                    } else {
                        int pen = w->rect.x;
                        if (box == 0) {
                            ml_text_draw(&expected, f, pen, y, prefixes[row],
                                         w->accent, sc);
                            pen += 3 * scale;
                        }
                        const int marker_y = y + (f->baseline - 1) * scale;
                        ml_canvas_fill_rect(&expected,
                            ML_RECT(pen + scale, marker_y, scale, scale), w->accent);
                        ml_canvas_fill_rect(&expected,
                            ML_RECT(pen + 3 * scale, marker_y, scale, scale), w->accent);
                        CHECK(ink_measure(&actual, pen + scale, marker_y,
                                          scale, scale).count == scale * scale,
                              "first truncation dot remains inside the widget");
                        CHECK(ink_measure(&actual, pen + 3 * scale, marker_y,
                                          scale, scale).count ==
                              (box == 0 ? scale * scale : 0),
                              "second dot is visible only when the box holds it");
                    }
                    char what[112];
                    snprintf(what, sizeof(what),
                             "%dx box %d alignment %d row %d matches positioned pixels",
                             scale, box, a, row);
                    CHECK(band_equal(&actual, &expected, y, fh), what);
                }
                ml_canvas_pop_clip(&expected);
            }
        }

        /* One pixel short of each secondary row must omit the entire row,
         * not draw a partial label/range. The temperature stays unchanged. */
        w->rect.w = fit_w;
        for (int a = 0; a < 3; a++) {
            w->align = aligns[a];
            for (int available = 0; available < 2; available++) {
                w->rect.h = (available + 1) * pitch + fh - 1;
                ml_render(&l, &m, &actual);
                ml_canvas_clear(&expected, ml_black);
                const char *temp = "21" ML_DEGREE_GLYPH "C";
                const int spare = w->rect.w - ml_text_width(f, temp, sc);
                const int offsets[] = {0, spare / 2, spare};
                ml_text_draw(&expected, f, w->rect.x + offsets[a], w->rect.y,
                             temp, w->color, sc);
                if (available == 1) {
                    const int label_spare = w->rect.w - widths[0];
                    const int label_offsets[] = {0, label_spare / 2, label_spare};
                    ml_text_draw(&expected, f, w->rect.x + label_offsets[a],
                                 w->rect.y + pitch, rows[0], w->accent, sc);
                }
                CHECK(band_equal(&actual, &expected, w->rect.y, fh),
                      "insufficient secondary height preserves temperature pixels");
                CHECK(band_equal(&actual, &expected, w->rect.y + pitch, 2 * pitch),
                      "insufficient height omits only the rows that cannot fit");
            }

            /* Missing weather always uses the dim placeholder at the origin,
             * regardless of alignment, and leaves both secondary rows blank. */
            w->rect.h = 3 * fh + 2 * w->line_gap;
            m.weather.valid = false;
            ml_render(&l, &m, &actual);
            ml_canvas_clear(&expected, ml_black);
            ml_text_draw(&expected, f, w->rect.x, w->rect.y, "--",
                         ml_rgb_scale(w->color, 90), sc);
            CHECK(band_equal(&actual, &expected, w->rect.y, w->rect.h),
                  "invalid weather draws only the dim origin placeholder");
            m.weather.valid = true;
        }
    }
    /* In thin11, '1' is 4px and '4' is 8px. A 30px box has room for
     * H + two 8px cells + the marker, not the space or the low reading. */
    const ml_font *thin11 = ml_font_find("display-thin11");
    strcpy(w->font, "display-thin11");
    w->align = ML_ALIGN_RIGHT;
    w->scale = 1;
    w->rect = ML_RECT(9,3,30,35);
    const int x = w->rect.x, y = w->rect.y + 24;  /* third row, 11px plus a gap per row */
    for (int i = 0; i < 2; i++) {
        m.weather.temp_max_c = i ? 14 : 11;
        ml_render(&l, &m, &actual);
        ml_canvas_clear(&expected, ml_black);
        ml_text_draw(&expected, thin11, x, y, "H", w->accent, ML_SCALE_1X);
        ml_text_draw(&expected, thin11, x + 11, y, "1", w->accent, ML_SCALE_1X);
        ml_text_draw(&expected, thin11, x + (i ? 18 : 20), y, i ? "4" : "1", w->accent, ML_SCALE_1X);
        ml_canvas_set(&expected, x + 27, y + 9, w->accent);
        ml_canvas_set(&expected, x + 29, y + 9, w->accent);
        CHECK(band_equal(&actual, &expected, y, 11),
              "truncated range shows the changed high in its cell without moving either dot");
    }
    ml_canvas_free(&expected);
    ml_canvas_free(&actual);
}

/*
 * The wind widget: the arrow it draws has to say which way the wind is going,
 * and the compass text has to round to the right sector. Both are things a
 * plausible off-by-one gets wrong in opposite directions, so both are checked
 * directly.
 */
static void test_wind(void)
{
    group("wind widget");

    const char *doc =
        "{\"name\":\"w\",\"canvas\":{\"width\":32,\"height\":24},"
        "\"background\":\"#000000\",\"widgets\":["
        "{\"type\":\"wind\",\"rect\":[0,0,32,24],"
        "\"font\":\"display-thin\",\"fit\":true,\"line_gap\":1,"
        "\"color\":\"#FFFFFF\",\"accent\":\"#66D9EF\"}]}";

    ml_layout l;
    ml_diag   diag;
    ml_model  m;
    ml_canvas c;

    CHECK(ml_layout_parse(doc, strlen(doc), &l, &diag), "wind layout parses");
    CHECK(diag.count == 0, "wind layout parses clean");
    CHECK(ml_canvas_init(&c, l.w, l.h, NULL), "wind canvas allocates");

    /* The graphic on the left is a square of side min(24, 32/2) = 16, with the
     * text taking the rest. */
    const int S = 16;

    ml_model_mock(&m, ML_MOCK_TYPICAL);

    /* A north-westerly (315) blows towards the south-east, so the arrow's
     * weight sits down and to the right of the pivot. The convention is worth
     * stating: the arrow points downwind, the text names the direction the
     * wind comes from. */
    m.weather.wind_dir_deg   = 315.0f;
    m.weather.wind_dir_valid = true;
    ml_render(&l, &m, &c);

    const ink_stat se = ink_measure(&c, 0, 0, S, S);
    CHECK(se.count > 0, "the 315 degree arrow draws ink");
    CHECK(se.sum_x * 2 > se.count * S, "315 points downwind, to the right");
    CHECK(se.sum_y * 2 > se.count * S, "315 points downwind, downwards");

    /* The text column holds the speed and the cardinal. */
    CHECK(ink_measure(&c, S, 0, l.w - S, l.h).count > 0,
          "the wind text is drawn beside the arrow");

    /* The reciprocal wind reverses both components: if it did not, the arrow
     * would be direction-blind and the test above could pass on a blob. */
    m.weather.wind_dir_deg = 135.0f;
    ml_render(&l, &m, &c);
    const ink_stat nw = ink_measure(&c, 0, 0, S, S);
    CHECK(nw.count > 0, "the 135 degree arrow draws ink");
    CHECK(nw.sum_x * 2 < nw.count * S, "135 points downwind, to the left");
    CHECK(nw.sum_y * 2 < nw.count * S, "135 points downwind, upwards");
    CHECK(se.sum_x * nw.count > nw.sum_x * se.count,
          "the two arrows point opposite ways");

    /* No direction: the gust line still draws, without a cardinal and without
     * an arrow (an arrow with no direction would be a confident lie). */
    m.weather.wind_dir_valid = false;
    ml_render(&l, &m, &c);
    CHECK(ink_measure(&c, 0, 0, S, S).count == 0, "no direction draws no arrow");
    CHECK(ink_measure(&c, S, 0, l.w - S, l.h).count > 0, "the gust row remains");

    /* Nothing fetched: the placeholder, and nothing bright at all. */
    ml_model_mock(&m, ML_MOCK_COLD);
    ml_render(&l, &m, &c);
    CHECK(ink_measure(&c, 0, 0, l.w, l.h).count > 0, "the cold placeholder draws");
    CHECK(max_channel(&c, 0, 0, l.w, l.h) <= 95,
          "the placeholder is dimmed, not full colour");
    ml_canvas_free(&c);

    /* The compass rounding, at the sector boundaries and the wrap. */
    CHECK(strcmp(ml_wind_cardinal(0.0f), "N") == 0, "0 is N");
    CHECK(strcmp(ml_wind_cardinal(350.0f), "N") == 0, "350 wraps back to N");
    CHECK(strcmp(ml_wind_cardinal(45.0f), "NE") == 0, "45 is NE");
    CHECK(strcmp(ml_wind_cardinal(90.0f), "E") == 0, "90 is E");
    CHECK(strcmp(ml_wind_cardinal(135.0f), "SE") == 0, "135 is SE");
    CHECK(strcmp(ml_wind_cardinal(315.0f), "NW") == 0, "315 is NW");
    CHECK(strcmp(ml_wind_cardinal(11.0f), "N") == 0, "11 still rounds to N");
    CHECK(strcmp(ml_wind_cardinal(12.0f), "NNE") == 0, "12 rounds to NNE");
}

/*
 * The air widget: which scale is shown, and the pollen bars that stand on a
 * separate availability flag because pollen is a Europe-only series.
 *
 * The box is 20px tall on purpose. A fitted widget sizes its first row to the
 * box, so a taller one draws a second text row and leaves the bars no room;
 * this is the size at which the chart is the thing under test.
 */
static void test_air(void)
{
    group("air widget");

    const char *doc =
        "{\"name\":\"a\",\"canvas\":{\"width\":40,\"height\":20},"
        "\"background\":\"#000000\",\"widgets\":["
        "{\"type\":\"air\",\"rect\":[0,0,40,20],"
        "\"font\":\"display-thin12\",\"scale\":1,\"line_gap\":1,"
        "\"color\":\"#FFFFFF\",\"accent\":\"#66D9EF\"}]}";

    ml_layout l;
    ml_diag   diag;
    ml_model  m;
    ml_canvas c;

    CHECK(ml_layout_parse(doc, strlen(doc), &l, &diag), "air layout parses");
    CHECK(diag.count == 0, "air layout parses clean");
    CHECK(ml_canvas_init(&c, l.w, l.h, NULL), "air canvas allocates");

    /* The fixture's two scales disagree by design: 32 European, 61 American.
     * Same data, different number and band, so the frame must differ. */
    ml_model_mock(&m, ML_MOCK_TYPICAL);
    ml_render(&l, &m, &c);
    const int eu_max = max_channel(&c, 0, 0, l.w, l.h);
    CHECK(eu_max > 200, "the air reading is drawn at full colour");

    /* Bars: the baseline sits on the widget's bottom row and the columns rise
     * from it. Turning pollen off must take the whole chart with it. */
    CHECK(!px_black(ml_canvas_get(&c, 1, l.h - 1)), "the pollen baseline is drawn");
    const ink_stat bars = ink_measure(&c, 0, l.h - 7, l.w, 7);
    CHECK(bars.count > 0, "pollen bars draw in the space below the text");

    m.air.pollen_valid = false;
    ml_render(&l, &m, &c);
    CHECK(px_black(ml_canvas_get(&c, 1, l.h - 1)),
          "no pollen means no baseline");
    CHECK(ink_measure(&c, 0, l.h - 7, l.w, 7).count == 0,
          "no pollen means no bars");

    /* The scale is a widget field, not a device setting: the same model drawn
     * with us_aqi on is a different frame. */
    ml_model_mock(&m, ML_MOCK_TYPICAL);
    ml_render(&l, &m, &c);
    uint8_t *rgb = (uint8_t *)malloc((size_t)l.w * (size_t)l.h * 3);
    ml_canvas_export_rgb888(&c, l.brightness, rgb);
    const uint64_t eu = fnv1a(rgb, (size_t)l.w * (size_t)l.h * 3);

    l.widgets[0].us_aqi = true;
    ml_render(&l, &m, &c);
    ml_canvas_export_rgb888(&c, l.brightness, rgb);
    const uint64_t us = fnv1a(rgb, (size_t)l.w * (size_t)l.h * 3);
    free(rgb);
    CHECK(eu != us, "the US scale draws differently from the European one");

    /* Nothing fetched: the placeholder, dimmed. */
    ml_model_mock(&m, ML_MOCK_COLD);
    ml_render(&l, &m, &c);
    CHECK(max_channel(&c, 0, 0, l.w, l.h) <= 95,
          "the cold placeholder is dimmed");
    ml_canvas_free(&c);

    /* The published band edges, both scales: this is the whole content of the
     * helper, and an off-by-one here mislabels every reading. */
    CHECK(strcmp(ml_aqi_label(19, false), "Good") == 0, "EU 19 is Good");
    CHECK(strcmp(ml_aqi_label(20, false), "Fair") == 0, "EU 20 is Fair");
    CHECK(strcmp(ml_aqi_label(40, false), "Moderate") == 0, "EU 40 is Moderate");
    CHECK(strcmp(ml_aqi_label(60, false), "Poor") == 0, "EU 60 is Poor");
    CHECK(strcmp(ml_aqi_label(80, false), "Very poor") == 0, "EU 80 is Very poor");
    CHECK(strcmp(ml_aqi_label(100, false), "Extremely poor") == 0,
          "EU 100 is Extremely poor");
    CHECK(strcmp(ml_aqi_label(49, true), "Good") == 0, "US 49 is Good");
    CHECK(strcmp(ml_aqi_label(50, true), "Moderate") == 0, "US 50 is Moderate");
    CHECK(strcmp(ml_aqi_label(100, true), "Sensitive") == 0, "US 100 is Sensitive");
    CHECK(strcmp(ml_aqi_label(150, true), "Unhealthy") == 0, "US 150 is Unhealthy");
    CHECK(strcmp(ml_aqi_label(200, true), "Very unhealthy") == 0,
          "US 200 is Very unhealthy");
    CHECK(strcmp(ml_aqi_label(300, true), "Hazardous") == 0, "US 300 is Hazardous");
}

/*
 * The traffic widget's second row has three shapes - on time, ahead, behind -
 * and the minute rounding is what decides between them. The boundary is the
 * test: two delays inside the "on time" band must render identically, and the
 * first one outside it must not.
 */
static void test_traffic(void)
{
    group("traffic widget");

    const char *doc =
        "{\"name\":\"t\",\"canvas\":{\"width\":24,\"height\":32},"
        "\"background\":\"#000000\",\"widgets\":["
        "{\"type\":\"traffic\",\"rect\":[0,0,24,32],"
        "\"font\":\"display-thin\",\"fit\":true,\"line_gap\":1,"
        "\"color\":\"#FFFFFF\",\"accent\":\"#FF9F43\"}]}";

    ml_layout l;
    ml_diag   diag;
    ml_model  m;
    ml_canvas c;

    CHECK(ml_layout_parse(doc, strlen(doc), &l, &diag), "traffic layout parses");
    CHECK(diag.count == 0, "traffic layout parses clean");
    CHECK(ml_canvas_init(&c, l.w, l.h, NULL), "traffic canvas allocates");

    ml_model_mock(&m, ML_MOCK_TYPICAL);
    uint8_t *rgb = (uint8_t *)malloc((size_t)l.w * (size_t)l.h * 3);
    CHECK(rgb != NULL, "digest buffer allocates");

    uint64_t frame[5];
    const int delays[5] = {0, 59, 60, 120, -60};
    for (int i = 0; i < 5; i++) {
        m.traffic.delay_s = delays[i];
        ml_render(&l, &m, &c);
        ml_canvas_export_rgb888(&c, l.brightness, rgb);
        frame[i] = fnv1a(rgb, (size_t)l.w * (size_t)l.h * 3);
    }
    free(rgb);

    /* 0 and 59 seconds of delay are both "on time", and so is a minute early:
     * the row is a word, not a rounded number. */
    CHECK(frame[0] == frame[1], "0s and 59s of delay read the same");
    m.traffic.delay_s = -59;
    ml_render(&l, &m, &c);
    uint8_t *rgb2 = (uint8_t *)malloc((size_t)l.w * (size_t)l.h * 3);
    ml_canvas_export_rgb888(&c, l.brightness, rgb2);
    const uint64_t early = fnv1a(rgb2, (size_t)l.w * (size_t)l.h * 3);
    free(rgb2);
    CHECK(early == frame[0], "a minute ahead is on time too");

    /* A minute either way is not, and the two directions are visibly
     * different from each other and from the neutral row. */
    CHECK(frame[2] != frame[0], "+1 min differs from on time");
    CHECK(frame[4] != frame[0], "-1 min differs from on time");
    CHECK(frame[4] != frame[2], "ahead and behind are not the same row");
    CHECK(frame[3] != frame[0], "2 minutes of delay differs from on time");

    /* The travel time is the row the widget is sized against, and it is
     * unaffected by the delay: the difference above is on the second row. */
    m.traffic.delay_s = 120;
    m.traffic.travel_s = 1380;
    ml_render(&l, &m, &c);
    CHECK(ink_measure(&c, 0, 0, l.w, 8).count > 0, "the travel row draws");

    /* The label row: dropping it changes the frame, so it is really drawn. */
    m.traffic.delay_s = 120;
    m.traffic.travel_s = 1080;
    snprintf(m.traffic.label, sizeof(m.traffic.label), "%s", "");
    ml_render(&l, &m, &c);
    CHECK(max_channel(&c, 0, 0, l.w, l.h) > 0, "the label-less block still draws");

    /* Nothing fetched: placeholder only, and dim. */
    ml_model_mock(&m, ML_MOCK_COLD);
    ml_render(&l, &m, &c);
    CHECK(ink_measure(&c, 0, 0, l.w, l.h).count > 0, "the cold placeholder draws");
    CHECK(max_channel(&c, 0, 0, l.w, l.h) <= 95,
          "the cold placeholder is dimmed");
    ml_canvas_free(&c);
}

/*
 * The sun widget: a day track whose filled fraction is where the clock sits
 * between sunrise and sunset. The two ends of that range and the middle are
 * what the arithmetic has to get right.
 */
static void test_sun(void)
{
    group("sun widget");

    const char *doc =
        "{\"name\":\"s\",\"canvas\":{\"width\":64,\"height\":12},"
        "\"background\":\"#000000\",\"widgets\":["
        "{\"type\":\"sun\",\"rect\":[0,0,64,12],"
        "\"font\":\"display-thin\",\"fit\":true,"
        "\"color\":\"#FFD24D\",\"accent\":\"#2A3B4D\"}]}";

    ml_layout l;
    ml_diag   diag;
    ml_model  m;
    ml_canvas c;

    CHECK(ml_layout_parse(doc, strlen(doc), &l, &diag), "sun layout parses");
    CHECK(diag.count == 0, "sun layout parses clean");
    CHECK(ml_canvas_init(&c, l.w, l.h, NULL), "sun canvas allocates");

    ml_model_mock(&m, ML_MOCK_TYPICAL);
    m.weather.sunrise_min = 360;    /* 06:00 */
    m.weather.sunset_min  = 1080;   /* 18:00 */
    m.now.hour   = 12;
    m.now.minute = 0;

    /* Noon is exactly half way, so the fill is half the 64px track. */
    ml_render(&l, &m, &c);
    const int half = ink_measure(&c, 0, 0, l.w, 1).count;
    CHECK(half >= 31 && half <= 33, "noon fills half the bar");

    /* The bar is 4px tall in a 12px box, so the track is its own row. */
    CHECK(ink_measure(&c, 0, 3, l.w, 1).count == l.w, "the track spans the box");
    CHECK(ink_measure(&c, 0, 4, l.w, l.h - 4).count > 0,
          "the sunrise and sunset times are drawn under it");

    /* Before sunrise: nothing filled, track and times still there. Not a
     * negative width and not a panic, which is what an unclamped fraction
     * would produce. */
    m.now.hour = 2;
    ml_render(&l, &m, &c);
    CHECK(ink_measure(&c, 0, 0, l.w, 1).count == 0, "02:00 fills nothing");
    CHECK(ink_measure(&c, 0, 3, l.w, 1).count == l.w, "the track still draws");
    CHECK(ink_measure(&c, 0, 4, l.w, l.h - 4).count > 0, "the times still draw");

    /* After sunset clamps to a full bar rather than overrunning the box. */
    m.now.hour = 23;
    ml_render(&l, &m, &c);
    CHECK(ink_measure(&c, 0, 0, l.w, 1).count == l.w, "23:00 fills the bar");

    /* No sun times - a provider that gave none, or a place that does not have
     * them - leaves the track alone, with no text to mislead. */
    m.weather.sunrise_min = -1;
    m.weather.sunset_min  = -1;
    ml_render(&l, &m, &c);
    CHECK(ink_measure(&c, 0, 0, l.w, 1).count == 0, "no times fill nothing");
    CHECK(ink_measure(&c, 0, 3, l.w, 1).count == l.w, "no times still draw a track");
    CHECK(ink_measure(&c, 0, 4, l.w, l.h - 4).count == 0,
          "no times draw no text");
    ml_canvas_free(&c);

    /* The phase helpers behind the widget and the moon.illum binding. */
    ml_model_mock(&m, ML_MOCK_TYPICAL);
    m.now.valid   = false;
    CHECK(ml_moon_phase(&m) < 0.0f, "no clock means no phase");
    m.now.valid    = true;
    m.now.epoch_s  = 947182440LL;          /* the reference new moon */
    CHECK(ml_moon_phase(&m) < 0.01f, "the epoch is a new moon");
    m.now.epoch_s  = 947182440LL + 1275721;   /* half a synodic month on */
    const float full = ml_moon_phase(&m);
    CHECK(full > 0.49f && full < 0.51f, "half a month is a full moon");
}

/*
 * The moon widget draws the terminator the moon.illum binding reports, so the
 * percentages are checked through the picture: a new moon must ink nothing, a
 * full one the whole row, and a quarter exactly half of it.
 */
static void test_moon(void)
{
    group("moon widget");

    const char *doc =
        "{\"name\":\"mo\",\"canvas\":{\"width\":24,\"height\":24},"
        "\"background\":\"#000000\",\"widgets\":["
        "{\"type\":\"moon\",\"rect\":[0,0,24,24],"
        "\"font\":\"display-thin\",\"fit\":true,"
        "\"color\":\"#E8EEF4\"}]}";

    ml_layout l;
    ml_diag   diag;
    ml_model  m;
    ml_canvas c;

    CHECK(ml_layout_parse(doc, strlen(doc), &l, &diag), "moon layout parses");
    CHECK(diag.count == 0, "moon layout parses clean");
    CHECK(ml_canvas_init(&c, l.w, l.h, NULL), "moon canvas allocates");

    /* Disc box side min(24, 12) = 12, so the disc has radius 5 centred at
     * (6,6) and spans x=1..11, with the text column from x=13. */
    const int R = 5, CX = 6, CY = 6;

    ml_model_mock(&m, ML_MOCK_TYPICAL);
    m.now.valid = true;

    /* Full moon: the centre row is lit edge to edge. */
    m.now.epoch_s = 947182440LL + (int64_t)(0.5f * 2551443.0f);
    ml_render(&l, &m, &c);
    CHECK(ink_measure(&c, CX - R, CY, 2 * R + 1, 1).count == 2 * R + 1,
          "a full moon lights the disc's whole centre row");
    CHECK(ink_measure(&c, 13, 0, l.w - 13, l.h).count > 0,
          "the phase text is drawn beside the disc");

    /* First quarter: the waxing limb is the right half, and only that. */
    m.now.epoch_s = 947182440LL + (int64_t)(0.25f * 2551443.0f);
    ml_render(&l, &m, &c);
    CHECK(ink_measure(&c, CX, CY, R + 1, 1).count == R + 1,
          "a first quarter lights the right half of that row");
    CHECK(ink_measure(&c, CX - R, CY, R, 1).count == 0,
          "and nothing left of the terminator");

    /* New moon: the terminator sits on the limb, so the disc is empty. */
    m.now.epoch_s = 947182440LL;
    ml_render(&l, &m, &c);
    CHECK(ink_measure(&c, 0, 0, 13, l.h).count == 0,
          "a new moon inks nothing in the disc box");
    CHECK(ink_measure(&c, 13, 0, l.w - 13, l.h).count > 0,
          "and still prints its 0%");

    /* Unsynced clock: the placeholder, drawn in the widget's own corner. */
    m.now.valid = false;
    ml_render(&l, &m, &c);
    CHECK(max_channel(&c, 0, 0, l.w, l.h) <= 95,
          "the unsynced placeholder is dimmed");
    ml_canvas_free(&c);

    /* The two helpers the picture and the percentage share. */
    CHECK(ml_moon_illum(0.5f) == 100, "a full moon is 100% lit");
    CHECK(ml_moon_illum(0.0f) == 0, "a new moon is 0% lit");
    CHECK(ml_moon_illum(0.25f) >= 49 && ml_moon_illum(0.25f) <= 51,
          "a quarter moon is half lit");
    CHECK(ml_moon_illum(0.75f) >= 49 && ml_moon_illum(0.75f) <= 51,
          "and so is the waning quarter");
    CHECK(ml_cos_q15(0.5f) == -32768, "cos is -1 at the full moon");
    CHECK(ml_cos_q15(0.0f) == 32767, "and +1 at the new one");
    CHECK(strcmp(ml_moon_label(0.0f), "New") == 0, "0.0 is New");
    CHECK(strcmp(ml_moon_label(0.5f), "Full") == 0, "0.5 is Full");
    CHECK(strcmp(ml_moon_label(-1.0f), "--") == 0, "the placeholder has a label");
}

/*
 * The forecast strip: one column per day, the icon over the day's range, and
 * slots that do not move when a provider has fewer days than the strip holds.
 */
static void test_forecast(void)
{
    group("forecast strip");

    const char *doc =
        "{\"name\":\"f\",\"canvas\":{\"width\":64,\"height\":32},"
        "\"background\":\"#000000\",\"widgets\":["
        "{\"type\":\"forecast\",\"rect\":[0,8,64,24],"
        "\"icon_set\":\"wx16\",\"font\":\"display-thin\",\"fit\":true,"
        "\"color\":\"#FFFFFF\","
        "\"colors\":[\"#C9CDD6\",\"#5AA0E0\",\"#E8EEF4\"]}]}";

    ml_layout l;
    ml_diag   diag;
    ml_model  m;
    ml_canvas c;

    CHECK(ml_layout_parse(doc, strlen(doc), &l, &diag), "forecast layout parses");
    CHECK(diag.count == 0, "forecast layout parses clean");
    CHECK(ml_canvas_init(&c, l.w, l.h, NULL), "forecast canvas allocates");

    ml_model_mock(&m, ML_MOCK_TYPICAL);
    CHECK(m.weather.day_count == ML_FORECAST_DAYS, "the fixture has three days");
    ml_render(&l, &m, &c);

    /* Three slots of 21px with a one-pixel gutter each side: the icon sits in
     * the top 14 rows (14 = the strip's 3/5 of 24) and the day's range under
     * it, so ink in both bands is what "the hi/lo row sits below the icon"
     * means. The gutters themselves stay empty, which is what keeps the three
     * ranges apart. */
    const int slot_x[3]  = {1, 22, 43};
    const int slot_w[3]  = {19, 19, 19};
    const int gutters[6] = {0, 20, 21, 41, 42, 63};

    for (int i = 0; i < ML_FORECAST_DAYS; i++) {
        char what[96];
        snprintf(what, sizeof(what), "column %d draws its icon", i);
        CHECK(ink_measure(&c, slot_x[i], 8, slot_w[i], 14).count > 0, what);
        snprintf(what, sizeof(what), "column %d draws its range under the icon", i);
        CHECK(ink_measure(&c, slot_x[i], 22, slot_w[i], 10).count > 0, what);
    }

    for (int i = 0; i < 6; i++) {
        char what[96];
        snprintf(what, sizeof(what), "the gutter at x=%d stays empty", gutters[i]);
        CHECK(ink_measure(&c, gutters[i], 8, 1, 24).count == 0, what);
    }

    /* Fewer days than slots: the unused slots draw nothing at all, so a
     * half-filled strip cannot look like a forecast that was clipped. */
    m.weather.day_count = 2;
    ml_render(&l, &m, &c);
    CHECK(ink_measure(&c, slot_x[0], 8, slot_w[0], 24).count > 0,
          "the first column still draws");
    CHECK(ink_measure(&c, slot_x[1], 8, slot_w[1], 24).count > 0,
          "the second column still draws");
    CHECK(ink_measure(&c, slot_x[2], 8, slot_w[2], 24).count == 0,
          "the third column is left empty");

    /* No weather yet: the placeholder at the widget's origin, dimmed. */
    ml_model_mock(&m, ML_MOCK_COLD);
    ml_render(&l, &m, &c);
    CHECK(max_channel(&c, 0, 0, l.w, l.h) <= 95,
          "the cold placeholder is dimmed");
    CHECK(ink_measure(&c, 0, 8, l.w, 24).count > 0, "and it is drawn in the box");
    ml_canvas_free(&c);
}

/* Non-black channel count of an exported frame: enough to tell "something was
 * drawn" from "the box stayed empty" without reaching into the canvas. */
static int ink_channels(const ml_canvas *c, int w, int h)
{
    const size_t n = (size_t)w * (size_t)h * 3;
    uint8_t *rgb = (uint8_t *)malloc(n);
    if (!rgb) return -1;

    ml_canvas_export_rgb888(c, 255, rgb);
    int ink = 0;
    for (size_t i = 0; i < n; i++) {
        if (rgb[i] != 0) ink++;
    }
    free(rgb);
    return ink;
}

/*
 * Numbers and rectangles that arrive in a pushed layout, at their worst. Every
 * field here is caller-controlled — the designer posts layouts over the LAN and
 * they persist in flash — so the parser is the boundary that has to keep the
 * engine's arithmetic inside its types.
 */
static void test_hostile_layout(void)
{
    group("hostile layout");

    ml_layout l;
    ml_diag   diag;

    /* Rect components are int16_t. A value that wrapped would land back inside
     * the canvas, render something plausible but wrong, and pass the zero-area
     * and off-canvas checks in silence. */
    static const char silly_rect[] =
        "{\"canvas\":{\"width\":64,\"height\":32},\"widgets\":["
        "{\"type\":\"text\",\"rect\":[131072,0,65537,10],\"text\":\"hi\"}]}";
    CHECK(ml_layout_parse(silly_rect, strlen(silly_rect), &l, &diag),
          "a rect far outside int16 still parses");
    CHECK(l.widgets[0].visible, "and is drawn rather than dropped");
    CHECK(l.widgets[0].rect.x == 32767 && l.widgets[0].rect.w == 32767,
          "rect components clamp instead of wrapping");
    CHECK(diag.count > 0, "the clamped rect is reported");

    /* Row cap and row spacing feed (rows - 1) * gap and fh + gap. */
    static const char silly_list[] =
        "{\"canvas\":{\"width\":64,\"height\":32},\"widgets\":["
        "{\"type\":\"agenda\",\"rect\":[0,0,64,24],\"line_gap\":2147483647,"
        "\"max_items\":2000000000}]}";
    CHECK(ml_layout_parse(silly_list, strlen(silly_list), &l, &diag),
          "a list with an unbounded gap parses");
    CHECK(l.widgets[0].line_gap == ML_MAX_LINE_GAP, "line_gap clamps to the ceiling");
    CHECK(l.widgets[0].max_items == ML_MAX_ITEMS, "max_items clamps to the ceiling");

    /* The countdown deadline is epoch seconds; converting a double outside
     * int64 is undefined, and a deadline past 2100 is not drawable anyway. */
    static const char huge_until[] =
        "{\"canvas\":{\"width\":64,\"height\":32},\"widgets\":["
        "{\"type\":\"countdown\",\"rect\":[0,0,64,16],\"until\":1e400}]}";
    CHECK(ml_layout_parse(huge_until, strlen(huge_until), &l, &diag), "a huge until parses");
    CHECK(l.widgets[0].until_s == 4102444800LL, "until clamps to the 2100 ceiling");

    static const char negative_until[] =
        "{\"canvas\":{\"width\":64,\"height\":32},\"widgets\":["
        "{\"type\":\"countdown\",\"rect\":[0,0,64,16],\"until\":-5e9}]}";
    CHECK(ml_layout_parse(negative_until, strlen(negative_until), &l, &diag),
          "a negative until parses");
    CHECK(l.widgets[0].until_s == 0, "a negative until means unset");

    /* The integer reader, on the values that used to be an undefined conversion
     * (ml_json_double saturates only the exponent, so 1e400 arrives as 1e308). */
    static const char nums[] = "[2147483648,-2147483649,1e400,-1e400,12.6]";
    ml_json_tok toks[64];
    ml_json j;
    CHECK(ml_json_parse(&j, nums, strlen(nums), toks, 64) > 0, "the numbers parse");
    int v = 0;
    CHECK(ml_json_int(&j, ml_json_array_at(&j, 0, 0), &v) && v == INT_MAX,
          "an over-range int clamps up");
    CHECK(ml_json_int(&j, ml_json_array_at(&j, 0, 1), &v) && v == INT_MIN,
          "an under-range int clamps down");
    CHECK(ml_json_int(&j, ml_json_array_at(&j, 0, 2), &v) && v == INT_MAX, "1e400 clamps");
    CHECK(ml_json_int(&j, ml_json_array_at(&j, 0, 3), &v) && v == INT_MIN, "-1e400 clamps");
    CHECK(ml_json_int(&j, ml_json_array_at(&j, 0, 4), &v) && v == 13, "and rounding still rounds");

    /*
     * The renderer's own guard, for a widget that never went through the
     * parser: the row pitch is computed per frame, and a signed overflow here
     * is undefined behaviour on a schedule. A -ftrapv build aborts on it.
     */
    ml_layout hand;
    ml_layout_init(&hand, 64, 32);
    hand.count = 1;
    ml_widget *ag = &hand.widgets[0];
    ag->type      = ML_W_AGENDA;
    ag->visible   = true;
    ag->rect      = ML_RECT(0, 0, 64, 24);
    ag->line_gap  = 2147483647;
    ag->max_items = 2000000000;
    ag->color     = ML_RGB(255, 255, 255);

    ml_model m;
    ml_model_mock(&m, ML_MOCK_OVERFLOW);
    ml_canvas c;
    CHECK(ml_canvas_init(&c, 64, 32, NULL), "hand-built canvas");
    ml_render(&hand, &m, &c);
    CHECK(ink_channels(&c, 64, 32) > 0, "an unbounded row pitch still draws its first row");
    ml_canvas_free(&c);

    /*
     * "All done" is a claim about the data, not about the drawing. A box with
     * no room for a row must stay blank rather than announce that the owner's
     * list is finished.
     */
    ml_layout todo;
    ml_layout_init(&todo, 64, 32);
    todo.count = 1;
    ml_widget *tw = &todo.widgets[0];
    tw->type    = ML_W_TODO;
    tw->visible = true;
    tw->rect    = ML_RECT(0, 0, 64, 2);
    tw->color   = ML_RGB(255, 255, 255);

    ml_model one;
    ml_model_init(&one);
    one.todos[0].valid = true;
    snprintf(one.todos[0].text, sizeof(one.todos[0].text), "Groceries");
    one.todo_count = 1;

    ml_canvas tc;
    CHECK(ml_canvas_init(&tc, 64, 32, NULL), "todo canvas");
    ml_render(&todo, &one, &tc);
    CHECK(ink_channels(&tc, 64, 32) == 0,
          "a box too small for a row stays blank instead of claiming 'All done'");

    one.todo_count = 0;
    ml_canvas_clear(&tc, ml_black);
    ml_render(&todo, &one, &tc);
    CHECK(ink_channels(&tc, 64, 32) > 0, "a genuinely empty list still says 'All done'");
    ml_canvas_free(&tc);
}

static void test_golden(void)
{
    group("golden images");

    const char *layouts[] = {"mini", "dual", "single", "quad", "precip",
                             "wind", "air", "traffic", "sky", "forecast"};
    bool update = getenv("MIRROR_UPDATE_GOLDEN") != NULL;

    golden_load();

    FILE *out = NULL;
    if (update) {
        out = fopen(GOLDEN_PATH, "w");
        if (out) {
            fprintf(out, "# Golden render digests. FNV-1a 64 over the exported\n");
            fprintf(out, "# gamma-corrected RGB888 frame at the layout's brightness,\n");
            fprintf(out, "# which is what the designer's preview draws.\n");
            fprintf(out, "#\n");
            fprintf(out, "# Regenerate deliberately after an intended rendering change:\n");
            fprintf(out, "#   MIRROR_UPDATE_GOLDEN=1 make -f Makefile.host test\n");
            fprintf(out, "#\n");
            fprintf(out, "# render engine version %d\n\n", ML_RENDER_VERSION);
        }
    }

    for (size_t li = 0; li < sizeof(layouts) / sizeof(layouts[0]); li++) {
        char path[128];
        snprintf(path, sizeof(path), "../layouts/%s.json", layouts[li]);

        size_t len = 0;
        char *json = read_file(path, &len);
        if (!json) {
            CHECK(false, "layout file is readable");
            printf("        cannot read %s\n", path);
            continue;
        }

        ml_layout l;
        ml_diag   diag;
        bool ok = ml_layout_parse(json, len, &l, &diag);
        free(json);

        char what[128];
        snprintf(what, sizeof(what), "%s parses", layouts[li]);
        CHECK(ok, what);
        if (!ok) continue;

        /* Stock layouts must be clean. A warning here means a widget is off
         * canvas or misspelt, which is a bug in the shipped layout. */
        snprintf(what, sizeof(what), "%s parses without warnings", layouts[li]);
        CHECK(diag.count == 0, what);
        for (int d = 0; d < diag.count; d++) printf("        %s\n", diag.msg[d]);

        for (int v = 0; v < ML_MOCK_VARIANTS; v++) {
            ml_model m;
            ml_model_mock(&m, v);

            ml_canvas c;
            if (!ml_canvas_init(&c, l.w, l.h, NULL)) {
                CHECK(false, "canvas allocation");
                continue;
            }
            ml_render(&l, &m, &c);

            size_t nbytes = (size_t)l.w * (size_t)l.h * 3;
            uint8_t *rgb = (uint8_t *)malloc(nbytes);
            if (!rgb) { ml_canvas_free(&c); continue; }
            ml_canvas_export_rgb888(&c, l.brightness, rgb);

            char key[64];
            snprintf(key, sizeof(key), "%s:%s", layouts[li], ml_mock_name(v));
            uint64_t digest = fnv1a(rgb, nbytes);

            if (out) {
                fprintf(out, "%-24s %016llx\n", key, (unsigned long long)digest);
            } else {
                uint64_t want = 0;
                if (!golden_lookup(key, &want)) {
                    printf("  NEW   %s has no golden yet (%016llx)\n",
                           key, (unsigned long long)digest);
                } else {
                    snprintf(what, sizeof(what), "%s matches golden", key);
                    check(digest == want, what, __LINE__);
                    if (digest != want) {
                        /* Write the actual frame so the change can be looked at
                         * rather than argued about. */
                        char actual[160];
                        snprintf(actual, sizeof(actual), "../out/%s-actual.png", key);
                        for (char *p = actual; *p; p++) if (*p == ':') *p = '-';
                        png_write_rgb(actual, rgb, l.w, l.h, 6);
                        printf("        expected %016llx got %016llx\n",
                               (unsigned long long)want, (unsigned long long)digest);
                        printf("        wrote %s\n", actual);
                    }
                }
            }

            free(rgb);
            ml_canvas_free(&c);
        }
    }

    if (out) {
        fclose(out);
        printf("  wrote %s\n", GOLDEN_PATH);
    }
}

int main(void)
{
    printf("mirror core tests (engine version %d)\n\n", ML_RENDER_VERSION);

    test_color();
    test_rect();
    test_canvas_clip();
    test_json();
    test_layout();
    test_fonts();
    test_scale();
    test_scale_parse();
    test_icon_palette();
    test_fit();
    test_fit_axes();
    test_fit_continuous();
    test_family_pick();
    test_fit_blocky();
    test_auto_font();
    test_pinned_scale();
    test_scale_floor();
    test_render_purity();
    test_resolve_font();
    test_ffi();
    test_display_settings();
    test_countdown();
    test_countdown_typography();
    test_readout_typography();
    test_weather_rows();
    test_precip();
    test_wind();
    test_air();
    test_traffic();
    test_sun();
    test_moon();
    test_forecast();
    test_hostile_layout();
    test_golden();

    printf("\n%d checks, %d failure(s)\n", g_checks, g_fails);
    return g_fails == 0 ? 0 : 1;
}
