/*
 * render.c - widget dispatch and drawing.
 *
 * Everything here is pure. No clock reads, no I/O, no allocation. Time arrives
 * through ml_model so that a given (layout, model) pair renders identically on
 * the device and on the desktop, which is what makes the designer's preview
 * worth trusting.
 */
#include "mirror/render.h"

#include <stdio.h>
#include <string.h>

#include "mirror/font.h"

/* The degree sign lives in the unused DEL slot every font carries. Written as its own
 * string literal because a hex escape would otherwise swallow a following
 * hex digit: "\x7fC" is one out-of-range character, not two. */
#define ML_DEGREE ML_DEGREE_GLYPH

#define TEXT_BUF 96

/* ------------------------------------------------------------- utilities */

typedef struct {
    const char *text, *repertoire;  /* width/slots vs. required glyphs for coverage and ink */
    bool tabular;
    const ml_rect *box;              /* the drawable text column, not necessarily the widget */
} font_sample;

typedef struct {
    const ml_font *font;
    int scale_q8;
    ml_tabular_metrics metrics;
} font_choice;

static const char *required_glyphs(const font_sample *sample)
{
    return sample->repertoire ? sample->repertoire : sample->text;
}

static const ml_font *pick_font(const char *name, const char *fallback_name)
{
    const ml_font *f = NULL;
    if (name && *name) f = ml_font_find(name);
    if (!f && fallback_name) f = ml_font_find(fallback_name);
    if (!f) f = ml_font_default();
    return f;
}

/*
 * Whether f may stand in for a font the box cannot hold.
 *
 * Icon sets are refused by role, not by coverage. wx16 includes all ten
 * digit codepoints, so "23" is inside its coverage and no measurement of its
 * bitmaps reveals that the glyphs are weather pictograms. Only the declared role
 * separates a numeral from a rain cloud.
 *
 * Past that, coverage decides, so a clock face is never handed a word it would
 * drop most of. A caller with no sample to name draws strings this code cannot
 * see (the list widgets, a row at a time), and there only a full text font is
 * safe: substituting a 10px clock face for a 32px one would silently erase
 * every letter in an agenda.
 */
static bool can_stand_in(const ml_font *f, const char *sample)
{
    if (!f) return false;
    if (f->role == ML_FONT_ICONS) return false;
    if (!sample || !*sample) return f->role == ML_FONT_TEXT;
    return ml_font_covers(f, sample);
}

/*
 * The tallest cut of want's own family that stands in for the sample and fits
 * box_h, or the family's shortest when the box is under every cut, or NULL
 * when nothing in the family can carry the sample. The shortest cut is the
 * floor rather than the oversized one the layout asked for: a 5px box loses
 * the last row of a 6px font instead of showing the top five rows of a 16px
 * one, which is the difference between small text and wreckage.
 */
static const ml_font *family_fit(const ml_font *want, const char *sample, int box_h)
{
    const ml_font *best     = NULL;
    const ml_font *shortest = NULL;

    for (int i = 0; i < ml_font_count(); i++) {
        const ml_font *f = ml_font_at(i);
        if (strcmp(f->family, want->family) != 0) continue;
        if (!can_stand_in(f, sample)) continue;

        if (!shortest || f->height < shortest->height) shortest = f;
        if (f->height > box_h) continue;
        if (!best || f->height > best->height) best = f;
    }

    return best ? best : shortest;
}

/*
 * Choose a font that actually fits the box. A layout authored for 128x64 and
 * then dropped onto a 64x64 panel would otherwise render a clock as a row of
 * clipped stumps; falling back to a shorter font keeps it readable.
 *
 * The fallback stays in the family. The style is the author's choice and only
 * the size is the box's, so a widget that shrinks past its named cut steps
 * down to a shorter cut of the same face rather than switching styles.
 * Switching would also make a resize drag in the designer change what the
 * text looks like, which reads as a bug, not a service.
 *
 * Only when no cut of the family can carry the sample at all does the search
 * widen: a word asked of a clock face would draw nothing, and a list widget
 * with no single string to measure needs a full text font.
 */
static const ml_font *fit_font(const ml_font *want, const font_sample *sample, int box_h)
{
    if (!want) return NULL;
    const char *glyphs = required_glyphs(sample);
    if (want->height <= box_h && (!sample->repertoire || can_stand_in(want, glyphs)))
        return want;

    const ml_font *kin = family_fit(want, glyphs, box_h);
    if (kin) return kin;

    const ml_font *best     = NULL;
    const ml_font *shortest = NULL;

    for (int i = 0; i < ml_font_count(); i++) {
        const ml_font *f = ml_font_at(i);
        if (!can_stand_in(f, glyphs)) continue;

        if (!shortest || f->height < shortest->height) shortest = f;
        if (f->height > box_h) continue;
        if (!best || f->height > best->height) best = f;
    }

    if (best)     return best;
    if (shortest) return shortest;
    return sample->repertoire ? NULL : want;
}

/*
 * Largest scale of a line of native width unit_w that fits both axes, in q8.
 *
 * Height alone used to decide this, which was fine while every fit widget held
 * one short string and wrong as soon as one did not: a 64 by 32 clock box put
 * digits16 at 2x on height and then drew 104px of "09:41" into 64px of box.
 *
 * The scale is continuous rather than the largest whole multiple. ml_text_width
 * is exactly linear in scale before its final rounding, so the widest scale
 * that still fits is a division rather than a search, and fractional scales
 * anti-alias, so a box growing one pixel grows the text by a fraction of a
 * pixel instead of leaving it parked until the next whole multiple. A zero
 * width means there is no single line to fit; only height is used.
 *
 * Only faces authored for downscaling may shrink below 1x. Blocky fits are
 * floored to whole multiples by widget_scale().
 */
static int fit_scale(const ml_font *f, int unit_w, int box_w, int box_h)
{
    if (!f || f->height <= 0) return ML_SCALE_1X;

    int s = box_h * ML_SCALE_1X / f->height;

    if (unit_w > 0 && box_w > 0) {
        const int by_width = box_w * ML_SCALE_1X / unit_w;
        if (by_width < s) s = by_width;
    }

    const int minimum = f->downscale ? ML_SCALE_MIN : ML_SCALE_1X;
    if (s < minimum)                s = minimum;
    if (s > ML_MAX_SCALE * ML_SCALE_1X) s = ML_MAX_SCALE * ML_SCALE_1X;
    return s;
}

/* Hold a q8 scale inside the global range. */
static int clamp_scale(int s)
{
    if (s < ML_SCALE_MIN)               s = ML_SCALE_MIN;
    if (s > ML_MAX_SCALE * ML_SCALE_1X) s = ML_MAX_SCALE * ML_SCALE_1X;
    return s;
}

/*
 * The q8 scale a widget draws at.
 *
 * With fit set the box decides, which is what makes dragging a widget in the
 * designer grow the text in it one pixel at a time. Otherwise the layout's own
 * whole-pixel scale stands, and the box is just a box.
 */
static int widget_scale(const ml_widget *w, const ml_rect *box, const ml_font *f, int unit_w)
{
    int s = w->fit ? fit_scale(f, unit_w, box->w, box->h)
                   : (w->scale > 0 ? w->scale : 1) * ML_SCALE_1X;
    /*
     * A blocky render never anti-aliases: a box-derived scale floors to a
     * whole-pixel multiple, keeping its hard edges. An explicit scale is
     * already whole, so this only touches fit. The widget's smooth setting
     * overrules the font's own flag in both directions.
     */
    const bool smooth = w->has_smooth ? w->smooth : (f && f->smooth);
    if (w->fit && !smooth) {
        s &= ~255;
        if (s < ML_SCALE_1X) s = ML_SCALE_1X;
    }
    return clamp_scale(s);
}

/* A q8 scale applied to a pixel count, rounded to whole pixels. Decorative
 * chrome (bullets, strike-throughs, gaps) lives in whole pixels; only the
 * text itself tracks the fractional scale exactly. */
static int px_of(int v, int scale_q8)
{
    return (v * scale_q8 + 128) >> 8;
}

/* Outward extent: even the last partial pixel belongs to a numeric cell. */
static int extent_px(int unit, int s)
{
    return (unit * s + ML_SCALE_1X - 1) / ML_SCALE_1X;
}

static bool scale_fits(const ml_font *f, int unit_w, int s, const ml_rect *box, bool tabular)
{
    if (f->height * s > box->h * ML_SCALE_1X) return false;
    return tabular ? unit_w * s <= box->w * ML_SCALE_1X : px_of(unit_w, s) <= box->w;
}

/* Compare pinned candidates at 1x. Apply the author's pin only to the winner. */
static font_choice font_candidate(const ml_widget *w, const ml_font *f,
                                  const font_sample *sample, bool need_width)
{
    font_choice c = {.font = f, .scale_q8 = ML_SCALE_1X};
    if (need_width && sample->text) {
        if (sample->tabular) c.metrics = ml_text_measure_tabular(f, sample->text);
        else c.metrics.width_1x = ml_text_width_1x(f, sample->text, 0);
    }
    if (w->fit) c.scale_q8 = widget_scale(w, sample->box, f, c.metrics.width_1x);
    return c;
}

/* The scale itself as a whole-pixel count, for chrome sized in scales. */
static int scale_px(int scale_q8)
{
    int p = (scale_q8 + 128) >> 8;
    return p < 1 ? 1 : p;
}

/*
 * The inked height sample actually draws in f: bottom ink row minus top ink
 * row plus one, over the string's glyphs; 0 for a sample with no ink.
 *
 * This is what the automatic font choice compares *between* faces (see
 * best_font). A cell counts ascender and descender room the string may never
 * use -- "09:41" inks 4 of display-thin7's 7 rows but all 10 of digits10's --
 * so a clock string belongs in the face whose digits fill their cell even
 * though a text cut's cell is the size of the box. A cut of a named family is
 * chosen by cell instead: the box is a size (see family_pick).
 */
static int sample_ink_rows(const ml_font *f, const char *sample)
{
    int top = f->height, bottom = -1;
    for (const unsigned char *p = (const unsigned char *)sample; *p; p++) {
        const int idx = (int)*p - (int)f->first;
        if (idx < 0 || idx >= (int)f->count) continue;
        const int width  = f->widths[idx];
        const int stride = (width + 7) / 8;
        const uint8_t *bits = &f->bitmap[f->offsets[idx]];
        for (int row = 0; row < f->height; row++) {
            const uint8_t *rowbits = bits + (size_t)row * (size_t)stride;
            for (int col = 0; col < width; col++) {
                if (rowbits[col >> 3] & (0x80u >> (col & 7))) {
                    if (row < top)    top = row;
                    if (row > bottom) bottom = row;
                    break;
                }
            }
        }
    }
    return bottom >= top ? bottom - top + 1 : 0;
}

/*
 * Choose the font that fills the box best, out of those that can draw this
 * string at all.
 *
 * Membership is decided by what a font can draw rather than by declared
 * families: glyph coverage of the sample, plus a role that is not an icon set.
 * That keeps the clock faces out of a label and the weather pictograms out of
 * anything textual, and means a new .font joins the right group on its own.
 *
 * Filling is measured in the string's own ink rather than in cells, because
 * this is a choice *between* faces: the clock faces have no ascenders or
 * descenders to pad for, so a text cut given the box's own cell can still draw
 * visibly smaller figures than a clock face half its size.
 *
 * Ties go to the font the layout actually named. Choosing the size is a service;
 * quietly overruling a deliberate choice for no gain is not.
 */
static font_choice best_font(const ml_widget *w, font_choice want, const font_sample *sample)
{
    const char *glyphs = required_glyphs(sample);
    font_choice best = {0}, shortest = {0};
    int best_ink = -1;

    for (int i = 0; i < ml_font_count(); i++) {
        const ml_font *f = ml_font_at(i);
        const bool preferred = f == want.font;
        const bool eligible = can_stand_in(f, glyphs);
        /* Ordinary text can explicitly name any face. A numeric readout
         * must cover its repertoire as text, even when seeding Auto. */
        if (!eligible && (sample->repertoire || !preferred)) continue;
        const font_choice c = preferred ? want : font_candidate(w, f, sample, true);
        if (eligible && (!shortest.font || f->height < shortest.font->height)) shortest = c;
        if (!scale_fits(f, c.metrics.width_1x, c.scale_q8, sample->box, sample->tabular)) continue;
        const int ink = sample_ink_rows(f, glyphs) * c.scale_q8;
        if (ink > best_ink || (ink == best_ink && preferred)) {
            best = c;
            best_ink = ink;
        }
    }

    if (best.font) return best;
    if (shortest.font) return shortest;  /* none fit: minimize clipping */
    return sample->repertoire ? (font_choice){0} : want;
}

static font_choice family_pick(const ml_widget *w, const char *family, const font_sample *sample)
{
    const char *glyphs = required_glyphs(sample);
    font_choice best = {0}, shortest = {0}, unscaled = {0};
    int tallest = 0, best_rows = -1;

    for (int i = 0; i < ml_font_count(); i++) {
        const ml_font *f = ml_font_at(i);
        if (strcmp(f->family, family) != 0) continue;
        if (!can_stand_in(f, glyphs)) continue;

        const font_choice c = font_candidate(w, f, sample, true);
        if (!shortest.font || f->height < shortest.font->height) shortest = c;
        if (f->height > tallest) tallest = f->height;
        const int s = c.scale_q8;
        if (!scale_fits(f, c.metrics.width_1x, s, sample->box, sample->tabular)) continue;

        /*
         * Ranked by how much of the box the cut's own cell takes, not by how
         * much of that cell this particular string inks: the box is a size and
         * a cut is the size it says, whether the text written in it has
         * descenders to use or not.
         */
        const int rows = f->height * s;
        if (rows > best_rows || (rows == best_rows && f->height > best.font->height)) {
            best      = c;
            best_rows = rows;
        }
        if (s == ML_SCALE_1X && (!unscaled.font || f->height > unscaled.font->height)) {
            unscaled = c;
        }
    }

    /*
     * Inside the ladder the box gets a cut of its own size, never a smaller one
     * blown up to match it: the design drawn for the size beats a coarser one
     * scaled to it, and the rows of the box a cut's descender room leaves over
     * are two percent of a line, not a reason to re-cut it. A pinned scale is
     * the author's, so it takes the loop's answer, which is that same cut.
     */
    if (w->fit && unscaled.font && sample->box->h <= tallest) return unscaled;

    /* No fit: shortest clipped. No eligible kin: let the caller try its default. */
    return best.font ? best : shortest;
}

/*
 * The font and scale a widget draws with.
 *
 * One entry point, so every widget answers the question the same way. sample is
 * the string whose width has to be respected, or NULL for the list widgets,
 * which clip each row with an ellipsis by design: fitting those to their longest
 * entry would punish every row for one long title.
 */
static font_choice select_font(const ml_widget *w, const char *fallback, const font_sample *sample)
{
    const bool rank_ink = w->auto_font && sample->text && *sample->text;
    font_choice c = {0};
    if (ml_font_is_family(w->font)) c = family_pick(w, w->font, sample);
    if (!c.font) {
        const ml_font *f = fit_font(pick_font(w->font, fallback), sample, sample->box->h);
        if (!f) return c;
        c = font_candidate(w, f, sample, w->fit || rank_ink || sample->repertoire);
    }
    if (rank_ink) c = best_font(w, c, sample);
    if (!w->fit && c.font) c.scale_q8 = widget_scale(w, sample->box, c.font, c.metrics.width_1x);
    return c;
}

static const ml_font *choose_font(const ml_widget *w, const char *fallback,
                                  const char *text, int *scale_out)
{
    const font_sample sample = {text, NULL, false, &w->rect};
    const font_choice c = select_font(w, fallback, &sample);
    *scale_out = c.scale_q8;
    return c.font;
}

/* Fit the formatted shape, not today's narrowest or widest digits. Only the
 * repertoire is widened for coverage and Auto's ink score; the actual string
 * still determines the slot count, signs, unit and proportional literals. */
static font_choice select_readout(const ml_widget *w, const ml_rect *box, const char text[TEXT_BUF])
{
    static const char digits[] = "0123456789";
    char glyphs[sizeof(digits) - 1 + TEXT_BUF];
    char *literals = glyphs + sizeof(digits) - 1, *end = literals;
    bool numeric = false;
    for (const unsigned char *p = (const unsigned char *)text; *p; p++) {
        if (*p >= '0' && *p <= '9') numeric = true;
        else if (*p >= ' ' && *p <= 127 && !memchr(literals, *p, (size_t)(end - literals)))
            *end++ = (char)*p;
    }
    *end = '\0';
    if (numeric) memcpy(glyphs, digits, sizeof(digits) - 1);
    const font_sample sample = {text, numeric ? glyphs : literals, numeric, box};
    return select_font(w, "display24", &sample);
}

/*
 * The row cap and row spacing a list widget draws with, held inside what the
 * row arithmetic can carry. The parser clamps both too; doing it here as well
 * means a widget built by any other path — the FFI sim today, a future caller
 * tomorrow — cannot overflow (rows - 1) * gap or fh + gap.
 */
static int list_rows(const ml_widget *w)
{
    if (w->max_items <= 0) return 4;          /* the default when unset */
    return w->max_items > ML_MAX_ITEMS ? ML_MAX_ITEMS : w->max_items;
}

static int row_gap(const ml_widget *w)
{
    int gap = w->line_gap > 0 ? w->line_gap : 0;
    if (gap > ML_MAX_LINE_GAP) gap = ML_MAX_LINE_GAP;
    /* A gap taller than the box leaves no room for a row, which is the same
     * outcome as clipping, so cap it at the box's own height. */
    if (gap > w->rect.h) gap = w->rect.h;
    return gap;
}

/* Lists fit one row, not the entire list rectangle. The row count is part of
 * the widget's layout contract; using the full height would make a three-row
 * agenda render each title three rows tall when a scalable master is used. */
static const ml_font *choose_list_font(const ml_widget *w, int *scale_out)
{
    ml_widget row = *w;
    const int rows = list_rows(w);
    const int gaps = row_gap(w) * (rows - 1);
    row.rect.h = (w->rect.h - gaps) / rows;
    if (row.rect.h < 1) row.rect.h = 1;
    return choose_font(&row, "display24", NULL, scale_out);
}

/* Dimmed variant used for secondary rows and for missing-data placeholders. */
static ml_rgb dim(ml_rgb c)
{
    return ml_rgb_scale(c, 90);
}

static ml_rgb secondary(const ml_widget *w)
{
    return w->has_accent ? w->accent : dim(w->color);
}

static int align_x(ml_align a, ml_rect r, int text_w)
{
    if (a == ML_ALIGN_CENTER) return r.x + (r.w - text_w) / 2;
    if (a == ML_ALIGN_RIGHT)  return r.x + r.w - text_w;
    return r.x;
}

static int valign_y(ml_valign v, ml_rect r, int text_h)
{
    if (v == ML_VALIGN_MIDDLE) return r.y + (r.h - text_h) / 2;
    if (v == ML_VALIGN_BOTTOM) return r.y + r.h - text_h;
    return r.y;
}

static int line_px(int units, int scale, int digit_cell)
{
    return digit_cell ? extent_px(units, scale) : px_of(units, scale);
}

static void draw_readout(ml_canvas *c, const font_choice *choice, ml_rect box,
                         ml_align align, ml_valign valign, const char *text, ml_rgb color)
{
    if (!choice->font) return;
    const int sc = choice->scale_q8, cell = choice->metrics.digit_cell;
    const int x = align_x(align, box, line_px(choice->metrics.width_1x, sc, cell));
    const int y = valign == ML_VALIGN_TOP ? box.y
                : valign_y(valign, box, line_px(choice->font->height, sc, cell));
    ml_text_draw_tabular(c, choice->font, x, y, text, color, sc, cell);
}

/* Align the visible span of a secondary row. An overlong row starts at the
 * column edge so truncation removes its tail, not its leading glyphs. */
static void draw_secondary_row(ml_canvas *c, const font_choice *choice, ml_rect box,
                               const ml_widget *w, int y, const char *text, int cell)
{
    const ml_font *f = choice->font;
    const int sc = choice->scale_q8;
    const ml_tabular_metrics m = {ml_text_width_1x(f, text, cell), cell};
    const int width = line_px(m.width_1x, sc, cell);
    const int x = align_x(w->align, box, width < box.w ? width : box.w);
    ml_text_draw_clipped_measured(c, f, x, y, box.x + box.w - x, text, secondary(w), sc, m);
}

/* ------------------------------------------------------------ formatting */

static const char *k_wday_short[7] = {"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"};
static const char *k_wday_long[7]  = {"Sunday", "Monday", "Tuesday", "Wednesday",
                                      "Thursday", "Friday", "Saturday"};
static const char *k_mon_short[12] = {"Jan", "Feb", "Mar", "Apr", "May", "Jun",
                                      "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"};
static const char *k_mon_long[12]  = {"January", "February", "March", "April",
                                      "May", "June", "July", "August",
                                      "September", "October", "November", "December"};

static void put(char *out, size_t cap, size_t *w, const char *s)
{
    for (; *s && *w + 1 < cap; s++) out[(*w)++] = *s;
}

static void put_int(char *out, size_t cap, size_t *w, int value, int pad)
{
    char tmp[16];
    snprintf(tmp, sizeof(tmp), "%0*d", pad, value);
    put(out, cap, w, tmp);
}

/*
 * strftime subset. Implemented by hand rather than calling strftime because
 * the core must not depend on the platform's locale or time.h, and because a
 * layout-supplied format string must never reach a variadic formatter.
 */
static void fmt_time(const char *fmt, const ml_time *t, char *out, size_t cap)
{
    if (!out || cap == 0) return;
    size_t w = 0;

    int wday = (t->weekday >= 0 && t->weekday < 7) ? t->weekday : 0;
    int mon  = (t->month >= 1 && t->month <= 12) ? t->month - 1 : 0;

    for (const char *p = fmt; *p && w + 1 < cap; p++) {
        if (*p != '%') { out[w++] = *p; continue; }

        p++;
        switch (*p) {
        case 'H': put_int(out, cap, &w, t->hour, 2); break;
        case 'k': put_int(out, cap, &w, t->hour, 1); break;
        case 'M': put_int(out, cap, &w, t->minute, 2); break;
        case 'S': put_int(out, cap, &w, t->second, 2); break;
        case 'd': put_int(out, cap, &w, t->day, 2); break;
        case 'e': put_int(out, cap, &w, t->day, 1); break;
        case 'm': put_int(out, cap, &w, t->month, 2); break;
        case 'Y': put_int(out, cap, &w, t->year, 4); break;
        case 'y': put_int(out, cap, &w, t->year % 100, 2); break;
        case 'a': put(out, cap, &w, k_wday_short[wday]); break;
        case 'A': put(out, cap, &w, k_wday_long[wday]); break;
        case 'b': put(out, cap, &w, k_mon_short[mon]); break;
        case 'B': put(out, cap, &w, k_mon_long[mon]); break;
        case 'I': {
            int h12 = t->hour % 12;
            if (h12 == 0) h12 = 12;
            put_int(out, cap, &w, h12, 2);
            break;
        }
        case 'l': {
            int h12 = t->hour % 12;
            if (h12 == 0) h12 = 12;
            put_int(out, cap, &w, h12, 1);
            break;
        }
        case 'p': put(out, cap, &w, t->hour < 12 ? "AM" : "PM"); break;
        case 'P': put(out, cap, &w, t->hour < 12 ? "am" : "pm"); break;
        case '%': out[w++] = '%'; break;
        case '\0': p--; break;
        default:
            /* Unknown specifier: show it verbatim so the author can see it. */
            if (w + 2 < cap) { out[w++] = '%'; out[w++] = *p; }
            break;
        }
    }
    out[w] = '\0';
}

/*
 * printf subset for bound values. The layout's format string is parsed here
 * and only ever handed to snprintf as a compile-time literal with width and
 * precision passed as arguments, so a hostile or mistyped format cannot cause
 * a type-confused variadic read.
 */
static void fmt_value(const char *fmt, bool is_num, double num, const char *sval,
                      char *out, size_t cap)
{
    if (!out || cap == 0) return;
    out[0] = '\0';
    size_t w = 0;

    if (!fmt || !*fmt) {
        if (!is_num) { put(out, cap, &w, sval ? sval : ""); out[w] = '\0'; return; }

        /* Print whole numbers without a pointless ".0". */
        long rounded = (long)(num < 0 ? num - 0.5 : num + 0.5);
        double delta = num - (double)rounded;
        if (delta < 0) delta = -delta;

        char tmp[32];
        if (delta < 1e-6) snprintf(tmp, sizeof(tmp), "%ld", rounded);
        else              snprintf(tmp, sizeof(tmp), "%.1f", num);
        put(out, cap, &w, tmp);
        out[w] = '\0';
        return;
    }

    for (const char *p = fmt; *p && w + 1 < cap; ) {
        if (*p != '%') { out[w++] = *p++; continue; }

        p++;
        if (*p == '%') { out[w++] = '%'; p++; continue; }

        bool zero = false, left = false;
        while (*p == '0' || *p == '-' || *p == '+' || *p == ' ') {
            if (*p == '0') zero = true;
            if (*p == '-') left = true;
            p++;
        }

        /*
         * Clamped inside the loops rather than after them. A format is only
         * ML_FORMAT_LEN bytes, but that is still room for enough digits to
         * overflow the accumulator, and layouts arrive over the network, so
         * the arithmetic itself has to stay defined. The ceiling is far above
         * the width and precision caps applied below.
         */
        int width = 0;
        while (*p >= '0' && *p <= '9') {
            if (width < 1000) width = width * 10 + (*p - '0');
            p++;
        }

        int prec = -1;
        if (*p == '.') {
            p++;
            prec = 0;
            while (*p >= '0' && *p <= '9') {
                if (prec < 1000) prec = prec * 10 + (*p - '0');
                p++;
            }
        }

        char conv = *p ? *p++ : 'd';

        /* Clamp so the scratch buffer below cannot be overrun. */
        if (width > 24) width = 24;
        if (prec  > 9)  prec  = 9;

        /* A string value asked to print as a number prints as a string. */
        if (!is_num && (conv == 'd' || conv == 'i' || conv == 'f' || conv == 'F'))
            conv = 's';

        char tmp[64];
        tmp[0] = '\0';

        switch (conv) {
        case 'd':
        case 'i': {
            long v = (long)(num < 0 ? num - 0.5 : num + 0.5);
            if      (left) snprintf(tmp, sizeof(tmp), "%-*ld", width, v);
            else if (zero) snprintf(tmp, sizeof(tmp), "%0*ld", width, v);
            else           snprintf(tmp, sizeof(tmp), "%*ld",  width, v);
            break;
        }
        case 'f':
        case 'F': {
            if (prec < 0) prec = 1;
            if      (left) snprintf(tmp, sizeof(tmp), "%-*.*f", width, prec, num);
            else if (zero) snprintf(tmp, sizeof(tmp), "%0*.*f", width, prec, num);
            else           snprintf(tmp, sizeof(tmp), "%*.*f",  width, prec, num);
            break;
        }
        case 's': {
            const char *s = sval ? sval : "";
            if (left) snprintf(tmp, sizeof(tmp), "%-*s", width, s);
            else      snprintf(tmp, sizeof(tmp), "%*s",  width, s);
            break;
        }
        default:
            snprintf(tmp, sizeof(tmp), "%%%c", conv);
            break;
        }

        put(out, cap, &w, tmp);
    }
    out[w] = '\0';
}

/* Map a WMO code to a wx16 icon category. */
static int wx_category(int code)
{
    if (code <= 0)                return 0;   /* clear */
    if (code == 1)                return 1;   /* fair */
    if (code == 2)                return 2;   /* cloudy */
    if (code == 3)                return 3;   /* overcast */
    if (code >= 45 && code <= 48) return 4;   /* fog */
    if (code >= 51 && code <= 57) return 5;   /* drizzle */
    if (code >= 61 && code <= 67) return 6;   /* rain */
    if (code >= 71 && code <= 77) return 7;   /* snow */
    if (code >= 80 && code <= 82) return 8;   /* showers */
    if (code >= 85 && code <= 86) return 7;   /* snow showers */
    if (code >= 95)               return 9;   /* storm */
    return 3;
}

/* --------------------------------------------------------------- geometry */

/*
 * Small-integer square root. The core links no libm - the host build's LDLIBS
 * is empty and nothing here includes <math.h> - and every shape below lives on
 * a panel measured in tens of pixels, so a linear search is cheaper than
 * saddling both the host and ESP-IDF builds with a math library.
 */
static int isqrt_int(int v)
{
    int r = 0;
    if (v <= 0) return 0;
    while ((r + 1) * (r + 1) <= v) r++;
    return r;
}

/* A filled circle, one horizontal run per row, clipped by the canvas. */
static void fill_disc(ml_canvas *c, int cx, int cy, int r, ml_rgb color)
{
    if (r <= 0) return;
    for (int dy = -r; dy <= r; dy++) {
        const int hw = isqrt_int(r * r - dy * dy);
        ml_canvas_hline(c, cx - hw, cy + dy, hw * 2 + 1, color);
    }
}

/* The 16-point compass directions in screen coordinates (y grows downwards),
 * quarter-scaled by 100 so they stay whole numbers. Index 0 points up, index
 * 4 right, and every entry is a unit vector to within a pixel. */
static const int k_dir_x[16] = {0, 38, 71, 92, 100, 92, 71, 38,
                                0, -38, -71, -92, -100, -92, -71, -38};
static const int k_dir_y[16] = {-100, -92, -71, -38, 0, 38, 71, 92,
                                100, 92, 71, 38, 0, -38, -71, -92};

/*
 * A solid triangle, filled one candidate pixel at a time: the pixel centre is
 * tested against the three edges with integer cross products, which needs no
 * scanline sorting, no division and no libm. Vertices are in hundredths of a
 * pixel so the direction table's vectors stay exact.
 */
static void fill_triangle(ml_canvas *c, int ax, int ay, int bx, int by,
                          int cx, int cy, ml_rgb color)
{
    int xl = ax < bx ? ax : bx; if (cx < xl) xl = cx;
    int xr = ax > bx ? ax : bx; if (cx > xr) xr = cx;
    int yt = ay < by ? ay : by; if (cy < yt) yt = cy;
    int yb = ay > by ? ay : by; if (cy > yb) yb = cy;

    /* One pixel of slack on every side: truncating division is not floor for
     * negative values, and ml_canvas_set bounds-checks anyway. */
    for (int y = yt / 100 - 1; y <= yb / 100 + 1; y++) {
        for (int x = xl / 100 - 1; x <= xr / 100 + 1; x++) {
            const int px = x * 100 + 50, py = y * 100 + 50;
            const int c1 = (bx - ax) * (py - ay) - (by - ay) * (px - ax);
            const int c2 = (cx - bx) * (py - by) - (cy - by) * (px - bx);
            const int c3 = (ax - cx) * (py - cy) - (ay - cy) * (px - cx);
            if ((c1 >= 0 && c2 >= 0 && c3 >= 0) ||
                (c1 <= 0 && c2 <= 0 && c3 <= 0)) {
                ml_canvas_set(c, x, y, color);
            }
        }
    }
}

/*
 * An arrow pointing along one of the 16 compass sectors: a stamped shaft, a
 * triangular head with its apex on the tip, and a round tail cap at the pivot.
 *
 * The head is a triangle rather than a disc. A disc centred on the tip has a
 * rounded front, and a shape with two rounded ends cannot be told from its
 * own mirror image - which is exactly the one thing a wind arrow has to say.
 * The shaft stops at the head's base for the same reason: run to the tip it
 * pokes through the taper and blunts the point. It is stamped in half-pixel
 * steps (and every vertex is in hundredths) so a diagonal stroke stays
 * connected instead of breaking into dots.
 */
static void draw_arrow(ml_canvas *c, int cx, int cy, int r, int dir16, ml_rgb color)
{
    const int d  = dir16 & 15;
    const int ux = k_dir_x[d], uy = k_dir_y[d];
    const int th = r / 3 < 1 ? 1 : r / 3;

    const int hl  = r * 3 / 4 < 2 ? 2 : r * 3 / 4;   /* head length */
    const int hh  = r / 2 < 2 ? 2 : r / 2;           /* head half-width */
    const int tip_x = cx * 100 + ux * r;
    const int tip_y = cy * 100 + uy * r;
    const int base_x = tip_x - ux * hl;
    const int base_y = tip_y - uy * hl;

    for (int t = 0; t <= (r - hl) * 2; t++) {
        const int x = cx + ux * t / 200;
        const int y = cy + uy * t / 200;
        ml_canvas_fill_rect(c, ML_RECT(x - th, y - th, th * 2 + 1, th * 2 + 1), color);
    }

    /* The base corners are the shaft's end offset along the perpendicular,
     * which is the direction vector turned a quarter turn. */
    fill_triangle(c, tip_x, tip_y,
                  base_x - uy * hh, base_y + ux * hh,
                  base_x + uy * hh, base_y - ux * hh,
                  color);

    fill_disc(c, cx, cy, th, color);
}

/*
 * Which sector the arrow should point along for a wind blowing *from*
 * deg_from: downwind, where the air is going. The text names the direction
 * the wind comes from (the meteorological convention); the arrow shows what it
 * is doing, so a south-westerly blows towards the north-east.
 */
static int wind_arrow_dir(float deg_from)
{
    return (int)(((deg_from + 180.0f) / 22.5f) + 0.5f) & 15;
}

/*
 * The split the wind and moon widgets share: a square graphic box on the left,
 * at most half the rect wide so the text always keeps the other half, and the
 * rest of the rect for the text. *text is always filled in, and holds the
 * whole rect when there is no room for a graphic - which is also what the
 * font is chosen against, so the text is sized to the column it is drawn in
 * rather than to a box half of which the graphic occupies.
 *
 * Returns the square's side, or 0 when the box is too small for one.
 */
static int graphic_split(const ml_widget *w, int min_r, ml_rect *text)
{
    *text = w->rect;

    if (w->rect.h < 8) return 0;

    const int S = w->rect.h < w->rect.w / 2 ? w->rect.h : w->rect.w / 2;
    if (S / 2 - 1 < min_r) return 0;

    text->x += S + 1;
    text->w -= S + 1;
    if (text->w <= 0) {
        *text = w->rect;
        return 0;
    }
    return S;
}

/* ---------------------------------------------------------------- widgets */

/*
 * The string a widget is sized and drawn against, formatted exactly the way
 * its draw function formats it. Shared between the draw functions and
 * ml_widget_resolve_font, so the drawn state the designer reports cannot
 * drift from what the panel draws. Each returns true when the string is a
 * placeholder for missing data, which the draw functions dim.
 */
static bool sample_text(const ml_widget *w, const ml_model *m, char *buf, size_t n)
{
    if (w->bind[0]) {
        bool        is_num = true;
        double      num    = 0.0;
        const char *sval   = NULL;

        if (ml_model_lookup(m, w->bind, &is_num, &num, &sval)) {
            fmt_value(w->format, is_num, num, sval, buf, n);
            return false;
        }
        /* Data has not arrived, or the path is wrong. Show a placeholder
         * rather than a stale or invented value. */
        snprintf(buf, n, "--");
        return true;
    }
    snprintf(buf, n, "%s", w->text);
    return false;
}

static font_choice resolve_clock(const ml_widget *w, const ml_model *m, char buf[TEXT_BUF])
{
    /* No explicit format: the device's clock setting decides. Both faces
     * drop the leading zero from a single-digit hour ("9:41"), which "%l"
     * and "%k" give where "%I" and "%H" would pad; AM/PM is deliberately
     * omitted (the owner asked for a glanceable time, and the digits fonts
     * carry no letters anyway). */
    const char *fmt = w->format[0]
                          ? w->format
                          : (m->clock_12h ? "%l:%M" : "%k:%M");

    if (m->now.valid) fmt_time(fmt, &m->now, buf, TEXT_BUF);
    else strcpy(buf, "--:--");
    return select_readout(w, &w->rect, buf);
}

static bool sample_date(const ml_widget *w, const ml_model *m, char *buf, size_t n)
{
    const char *fmt = w->format[0] ? w->format : "%a %e %b";

    if (m->now.valid) {
        fmt_time(fmt, &m->now, buf, n);
        return false;
    }
    snprintf(buf, n, "--");
    return true;
}

/* A temperature in the device's display unit: Celsius when the model says
 * Celsius, Fahrenheit otherwise. Shared by the weather block's temp line and
 * its high/low row. */
static int temp_display(const ml_model *m, float celsius)
{
    if (!m->temp_f) return (int)(celsius + 0.5f);
    return (int)(celsius * 9.0f / 5.0f + 32.0f + 0.5f);
}

/* Wind speed in the device's display unit, following the same convention as
 * temp_display: miles per hour when the device shows Fahrenheit, km/h when it
 * shows Celsius. Providers report km/h, as Open-Meteo does. */
static int wind_display(const ml_model *m, float kph)
{
    if (!m->temp_f) return (int)(kph + 0.5f);
    return (int)(kph * 0.6213712f + 0.5f);
}

/* The headline drives the cut and row spacing. Use the same formatted value
 * and text column for drawing and for the inspector. */
static font_choice resolve_weather_readout(const ml_widget *w, const ml_model *m,
                                           const ml_rect *box, char buf[TEXT_BUF])
{
    if (!m->weather.valid) {
        strcpy(buf, "--");
    } else if (w->type == ML_W_WIND) {
        snprintf(buf, TEXT_BUF, "%d %s", wind_display(m, m->weather.wind_kph),
                 m->temp_f ? "mph" : "km/h");
    } else {
        snprintf(buf, TEXT_BUF, "%d" ML_DEGREE "%c", temp_display(m, m->weather.temp_c),
                 m->temp_f ? 'F' : 'C');
    }
    return select_readout(w, box, buf);
}

/* The icon glyph for the current data, or false when there is nothing
 * sensible to draw. */
static bool sample_icon(const ml_widget *w, const ml_model *m, char glyph[2])
{
    /* A literal glyph (e.g. ":" for the water drop) draws that fixed icon
     * instead of resolving the current conditions. Lets a layout label a
     * chart with a marker that does not depend on the weather. */
    if (w->text[0]) {
        glyph[0] = w->text[0];
        glyph[1] = '\0';
        return true;
    }

    int category = 0;
    if (w->bind[0]) {
        bool        is_num = true;
        double      num    = 0.0;
        const char *sval   = NULL;
        if (ml_model_lookup(m, w->bind, &is_num, &num, &sval) && is_num) {
            category = wx_category((int)num);
        } else {
            return false;  /* nothing sensible to draw without a code */
        }
    } else if (m->weather.valid) {
        category = wx_category(m->weather.code);
    } else {
        return false;
    }

    glyph[0] = (char)('0' + category);
    glyph[1] = '\0';
    return true;
}

static void draw_rect_w(const ml_widget *w, ml_canvas *c)
{
    if (w->has_bg) {
        ml_canvas_fill_rect(c, w->rect, w->bg);
        ml_canvas_draw_rect(c, w->rect, w->color);
    } else {
        ml_canvas_fill_rect(c, w->rect, w->color);
    }
}

static void draw_line_w(const ml_widget *w, ml_canvas *c)
{
    /* Orientation follows the rect's dominant axis, so a 1px-tall box is a
     * horizontal rule and a 1px-wide box is a vertical one. */
    if (w->rect.w >= w->rect.h) {
        ml_canvas_hline(c, w->rect.x, w->rect.y + w->rect.h / 2, w->rect.w, w->color);
    } else {
        ml_canvas_vline(c, w->rect.x + w->rect.w / 2, w->rect.y, w->rect.h, w->color);
    }
}

static void draw_text_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    char buf[TEXT_BUF];
    const ml_rgb color =
        sample_text(w, m, buf, sizeof(buf)) ? dim(w->color) : w->color;

    /* Font after the text, because the text is what has to fit. */
    int sc = ML_SCALE_1X;
    const ml_font *f = choose_font(w, "display24", buf, &sc);
    int tw = ml_text_width(f, buf, sc);
    int x  = align_x(w->align, w->rect, tw);
    int y  = valign_y(w->valign, w->rect, ml_text_height(f, sc));
    ml_text_draw_clipped(c, f, x, y, w->rect.w - (x - w->rect.x), buf, color, sc);
}

static void draw_clock_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    char buf[TEXT_BUF];
    const font_choice choice = resolve_clock(w, m, buf);
    draw_readout(c, &choice, w->rect, w->align, w->valign, buf,
                 m->now.valid ? w->color : dim(w->color));
}

static void draw_date_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    char buf[TEXT_BUF];
    const ml_rgb color =
        sample_date(w, m, buf, sizeof(buf)) ? dim(w->color) : w->color;

    int sc = ML_SCALE_1X;
    const ml_font *f = choose_font(w, "display24", buf, &sc);
    int tw = ml_text_width(f, buf, sc);
    int x  = align_x(w->align, w->rect, tw);
    int y  = valign_y(w->valign, w->rect, ml_text_height(f, sc));
    ml_text_draw_clipped(c, f, x, y, w->rect.w - (x - w->rect.x), buf, color, sc);
}
/* The string a countdown is sized and drawn against. Returns true (dimmed
 * placeholder) only when there is nothing to count: the clock has not synced,
 * or the layout carries no target. An expired target is real data (zero). */
static bool sample_countdown(const ml_widget *w, const ml_model *m,
                             char *buf, size_t n)
{
    if (!m->now.valid || w->until_s == 0) {
        snprintf(buf, n, "--:--:--");
        return true;
    }

    int64_t rem = w->until_s - m->now.epoch_s;
    if (rem < 0) rem = 0;

    int64_t d  = rem / 86400;
    int64_t h  = (rem % 86400) / 3600;
    int64_t mi = (rem % 3600) / 60;
    int64_t s  = rem % 60;

    /* Roll hours past 24h into a days field: "2d 03:04:05". Days are
     * unpadded; the clock keeps its zero-padded HH:MM:SS shape below a day. */
    if (d > 0)
        snprintf(buf, n, "%dd %02d:%02d:%02d", (int)d, (int)h, (int)mi, (int)s);
    else
        snprintf(buf, n, "%02d:%02d:%02d", (int)h, (int)mi, (int)s);
    return false;
}

static font_choice resolve_countdown(const ml_widget *w, const ml_model *m,
                                     char *buf, size_t n, bool *placeholder_out)
{
    const bool placeholder = sample_countdown(w, m, buf, n);
    const char *glyphs = placeholder ? "-:" : strchr(buf, 'd') ? "0123456789:d " : "0123456789:";
    const font_sample sample = {buf, glyphs, !placeholder, &w->rect};
    if (placeholder_out) *placeholder_out = placeholder;
    return select_font(w, "display24", &sample);
}

static void draw_countdown_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    char buf[TEXT_BUF];
    bool placeholder;
    const font_choice choice = resolve_countdown(w, m, buf, sizeof(buf), &placeholder);

    ml_rgb color = w->color;
    if (placeholder) {
        color = dim(w->color);
    } else if (w->until_s <= m->now.epoch_s) {
        /* Expired: blink the zeroed readout at 1 Hz. The wall-clock second's
         * parity is the phase, so the renderer stays pure: one model, one
         * frame. The blink persists indefinitely while the target is past. */
        if (!(m->now.second & 1)) color = dim(w->color);
    }

    draw_readout(c, &choice, w->rect, w->align, w->valign, buf, color);
}

static void draw_icon_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    const ml_font *f = pick_font(w->icon_set[0] ? w->icon_set : w->font, "wx16");
    if (!f) return;

    char glyph[2];
    if (!sample_icon(w, m, glyph)) return;

    /*
     * Scaled to the box like everything else, but never font-substituted. Icons
     * are indexed by digit codepoint, so letting a text font win an
     * auto_font loose here would answer "which font can draw '3'?" with display-thin9
     * and quietly put the numeral 3 where the rain icon belongs.
     */
    const int unit_w = ml_text_width_1x(f, glyph, 0);
    const int sc = widget_scale(w, &w->rect, f, unit_w);
    int  gw = px_of(unit_w, sc);
    int  x  = align_x(w->align, w->rect, gw);
    int  y  = valign_y(w->valign, w->rect, ml_text_height(f, sc));

    /*
     * Multi-plane icon sets take one colour per plane. A layout without
     * 'colors' tints every plane with the widget colour, so the icons stay
     * single-coloured and unchanged for the layouts that predate palettes.
     */
    ml_rgb pal[4];
    for (int i = 0; i < 4; i++) pal[i] = w->color;
    for (int i = 0; i < w->color_count && i < ML_ICON_COLORS; i++)
        pal[i + 1] = w->colors[i];
    ml_text_draw_pal(c, f, x, y, glyph, pal, sc);
}

/*
 * Composite weather block: temperature, condition label, then the day's range.
 * Draws as many of those lines as the box has room for, so the same widget is
 * useful in a 64px column and in a 20px strip.
 */
static void draw_weather_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    char buf[TEXT_BUF];

    /*
     * Sized to the temperature, which is the one line drawn without clipping and
     * the one anybody reads from across a room. The rows under it are secondary
     * and clip with an ellipsis if the label is long.
     */
    const font_choice choice = resolve_weather_readout(w, m, &w->rect, buf);
    if (!choice.font) return;
    int y = w->rect.y;

    if (!m->weather.valid) {
        ml_text_draw(c, choice.font, w->rect.x, y, buf, dim(w->color), choice.scale_q8);
        return;
    }

    const int cell = choice.metrics.digit_cell;
    const int fh = line_px(choice.font->height, choice.scale_q8, cell);
    const int line_h = fh + row_gap(w);
    draw_readout(c, &choice, w->rect, w->align, ML_VALIGN_TOP, buf, w->color);
    y += line_h;

    if (y + fh <= w->rect.y + w->rect.h) {
        const char *label = ml_wx_label(m->weather.code);
        draw_secondary_row(c, &choice, w->rect, w, y, label, 0);
        y += line_h;
    }

    if (y + fh <= w->rect.y + w->rect.h) {
        snprintf(buf, sizeof(buf), "H%d L%d",
                 temp_display(m, m->weather.temp_max_c),
                 temp_display(m, m->weather.temp_min_c));
        draw_secondary_row(c, &choice, w->rect, w, y, buf, cell);
    }
}

/* A dashed horizontal rule: 2px on, 2px off, for reference lines a solid
 * line would turn into a full-width bar. */
static void dashed_hline(ml_canvas *c, int x, int y, int len, ml_rgb color)
{
    for (int i = 0; i < len; i += 4) {
        int run = len - i;
        if (run > 2) run = 2;
        ml_canvas_hline(c, x + i, y, run, color);
    }
}


/*
 * Precipitation chance over the next 12 hours, one vertical bar per hour.
 * Bar height is the 0..100 chance scaled to the box, drawn on a baseline with
 * dashed white 50% and 100% reference lines so the scale is readable without labels.
 * Reads m->weather.precip_hourly directly, like the weather block reads the
 * current conditions.
 */
static void draw_precip_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    const int plot_w = w->rect.w;
    const int plot_h = w->rect.h;
    const int base_y = w->rect.y + plot_h - 1;

    const ml_rgb bar = w->color;
    const ml_rgb ref = secondary(w);

    if (!m->weather.precip_hourly_valid) {
        /* No forecast yet: just the baseline, so the box reads as an empty
         * chart rather than a confident flat zero. */
        ml_canvas_hline(c, w->rect.x, base_y, plot_w, ref);
        return;
    }

    /* Dashed white reference lines at 50% and 100%, behind the bars, so the
     * scale is readable without reading as solid full-width bars. */
    if (plot_h >= 12) {
        dashed_hline(c, w->rect.x, w->rect.y, plot_w, ml_white);
        dashed_hline(c, w->rect.x, w->rect.y + (plot_h - 1) / 2, plot_w, ml_white);
    }
    ml_canvas_hline(c, w->rect.x, base_y, plot_w, ref);

    for (int i = 0; i < ML_PRECIP_HOURS; i++) {
        int prob = m->weather.precip_hourly[i];
        if (prob < 0)   prob = 0;
        if (prob > 100) prob = 100;

        const int x0 = w->rect.x + (plot_w * i) / ML_PRECIP_HOURS;
        const int x1 = w->rect.x + (plot_w * (i + 1)) / ML_PRECIP_HOURS;
        /* A one-pixel gap keeps the hours distinct, but only once the columns
         * are wide enough to survive losing it. */
        const int pad = (x1 - x0 >= 4) ? 1 : 0;
        const int bx0 = x0 + pad;
        const int bx1 = x1 - pad;
        if (bx1 <= bx0) continue;

        const int bar_h = (prob * (plot_h - 1) + 99) / 100;
        if (bar_h <= 0) continue;

        ml_canvas_fill_rect(c, ML_RECT(bx0, base_y - bar_h, bx1 - bx0, bar_h), bar);
    }
}

/*
 * Wind block: speed, direction and gust, with the direction also drawn as an
 * arrow that points downwind. Modelled on the weather block, including the
 * split between a square graphic on the left and a text column on the right,
 * so the same widget is useful in a full-width strip and in a narrow column.
 */
static void draw_wind_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    char buf[TEXT_BUF];

    /* The text column, and the square the arrow is drawn in when there is
     * room for one. The font is chosen against the column, not the whole
     * rect, so a fitted widget spends its size on text it can actually show
     * instead of overflowing the half the arrow took. */
    ml_rect box;
    const int S = graphic_split(w, 1, &box);
    const font_choice choice = resolve_weather_readout(w, m, &box, buf);

    if (!m->weather.valid) {
        ml_text_draw(c, choice.font, w->rect.x, w->rect.y, buf, dim(w->color), choice.scale_q8);
        return;
    }

    if (S > 0 && m->weather.wind_dir_valid) {
        draw_arrow(c, w->rect.x + S / 2, w->rect.y + S / 2, S / 2 - 1,
                   wind_arrow_dir(m->weather.wind_dir_deg), w->color);
    }

    if (!choice.font || (S > 0 && !ml_canvas_push_clip(c, box))) return;
    const int cell = choice.metrics.digit_cell;
    const int fh = line_px(choice.font->height, choice.scale_q8, cell);
    const int line_h = fh + row_gap(w);
    int y = box.y;
    draw_readout(c, &choice, box, w->align, ML_VALIGN_TOP, buf, w->color);
    y += line_h;

    /* Row 2: where the wind comes from and how hard it gusts. With no
     * direction the cardinal is a lie, so only the gust is shown. */
    if (y + fh <= w->rect.y + w->rect.h) {
        if (m->weather.wind_dir_valid) {
            snprintf(buf, sizeof(buf), "%s %d",
                     ml_wind_cardinal(m->weather.wind_dir_deg),
                     wind_display(m, m->weather.wind_gust_kph));
        } else {
            snprintf(buf, sizeof(buf), "G%d", wind_display(m, m->weather.wind_gust_kph));
        }
        draw_secondary_row(c, &choice, box, w, y, buf, cell);
        y += line_h;
    }

    if (y + fh <= w->rect.y + w->rect.h) {
        snprintf(buf, sizeof(buf), "HUM %d%%", m->weather.humidity_pct);
        draw_secondary_row(c, &choice, box, w, y, buf, cell);
        y += line_h;
    }

    if (y + fh <= w->rect.y + w->rect.h) {
        snprintf(buf, sizeof(buf), "FEELS %d" ML_DEGREE "%c",
                 temp_display(m, m->weather.feels_c), m->temp_f ? 'F' : 'C');
        draw_secondary_row(c, &choice, box, w, y, buf, cell);
    }
    if (S > 0) ml_canvas_pop_clip(c);
}

/* The air widget's rows are built from the same idea as the wind block: one
 * linesize that fits the box, then as many secondary rows as there is height. */
static void draw_air_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    char buf[TEXT_BUF];
    const bool us   = w->us_aqi;
    const int  aqi  = us ? m->air.aqi_us : m->air.aqi;

    if (m->air.valid) {
        snprintf(buf, sizeof(buf), "%d %s", aqi, ml_aqi_label(aqi, us));
    } else {
        snprintf(buf, sizeof(buf), "--");
    }

    int sc = ML_SCALE_1X;
    const ml_font *f = choose_font(w, "display24", buf, &sc);
    const int fh     = ml_text_height(f, sc);
    const int line_h = fh + row_gap(w);

    if (!m->air.valid) {
        ml_text_draw(c, f, w->rect.x, w->rect.y, "--", dim(w->color), sc);
        return;
    }

    int y  = w->rect.y;
    int tw = ml_text_width(f, buf, sc);
    ml_text_draw(c, f, align_x(w->align, w->rect, tw), y, buf, w->color, sc);
    y += line_h;

    if (y + fh <= w->rect.y + w->rect.h) {
        snprintf(buf, sizeof(buf), "UV %d", (int)(m->air.uv_index + 0.5f));
        tw = ml_text_width(f, buf, sc);
        ml_text_draw_clipped(c, f, align_x(w->align, w->rect, tw), y, w->rect.w,
                             buf, secondary(w), sc);
        y += line_h;
    }

    /* Which plant is the problem, not all three: a 64px column has room for a
     * name and a number, and the bars below carry the comparison. */
    int best = 0;
    if (m->air.pollen_valid) {
        for (int i = 1; i < ML_POLLEN_TYPES; i++) {
            if (m->air.pollen[i] > m->air.pollen[best]) best = i;
        }
        if (y + fh <= w->rect.y + w->rect.h) {
            static const char *const plants[ML_POLLEN_TYPES] = {"Alder", "Birch", "Grass"};
            const float v = m->air.pollen[best] > 0.0f ? m->air.pollen[best] : 0.0f;
            snprintf(buf, sizeof(buf), "%s %d", plants[best], (int)(v + 0.5f));
            tw = ml_text_width(f, buf, sc);
            ml_text_draw_clipped(c, f, align_x(w->align, w->rect, tw), y, w->rect.w,
                                 buf, secondary(w), sc);
            y += line_h;
        }
    }

    /*
     * One bar per plant in whatever height is left, 60 grains/m3 at full
     * scale. The cap is a display choice, not a health threshold: the row
     * above carries the exact number, and without a cap a single bad day
     * would flatten the other two bars to nothing.
     */
    const int bars_h = w->rect.y + w->rect.h - y;
    if (!m->air.pollen_valid || bars_h < 6) return;

    const int plot_w = w->rect.w;
    const int base_y = w->rect.y + w->rect.h - 1;
    const int area_h = bars_h;
    ml_canvas_hline(c, w->rect.x, base_y, plot_w, secondary(w));

    for (int i = 0; i < ML_POLLEN_TYPES; i++) {
        float v = m->air.pollen[i];
        if (v < 0.0f) v = 0.0f;
        if (v > 60.0f) v = 60.0f;
        if (v <= 0.0f) continue;

        const int x0 = w->rect.x + (plot_w * i) / ML_POLLEN_TYPES;
        const int x1 = w->rect.x + (plot_w * (i + 1)) / ML_POLLEN_TYPES;
        /* Same one-pixel gap as the precip chart, and only once the columns
         * are wide enough to survive losing it. */
        const int pad = (x1 - x0 >= 4) ? 1 : 0;
        const int bx0 = x0 + pad;
        const int bx1 = x1 - pad;
        if (bx1 <= bx0) continue;

        const int bar_h = (int)(v / 60.0f * (area_h - 1) + 0.5f);
        if (bar_h <= 0) continue;

        ml_canvas_fill_rect(c, ML_RECT(bx0, base_y - bar_h, bx1 - bx0, bar_h),
                            w->color);
    }
}

/* Commute block: how long the drive takes, and how much of that is traffic. */
static void draw_traffic_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    char buf[TEXT_BUF];

    const bool have = m->traffic.valid;
    if (have) {
        snprintf(buf, sizeof(buf), "%d min", (m->traffic.travel_s + 30) / 60);
    } else {
        snprintf(buf, sizeof(buf), "--");
    }

    int sc = ML_SCALE_1X;
    const ml_font *f = choose_font(w, "display24", buf, &sc);
    const int fh     = ml_text_height(f, sc);
    const int line_h = fh + row_gap(w);

    if (!have) {
        ml_text_draw(c, f, w->rect.x, w->rect.y, "--", dim(w->color), sc);
        return;
    }

    int y  = w->rect.y;
    int tw = ml_text_width(f, buf, sc);
    ml_text_draw(c, f, align_x(w->align, w->rect, tw), y, buf, w->color, sc);
    y += line_h;

    if (y + fh <= w->rect.y + w->rect.h) {
        /* Under a minute of delay is "on time": "+0 min" reads like a
         * measurement, and the number is noise at that scale anyway. */
        if (m->traffic.delay_s < 60 && m->traffic.delay_s > -60) {
            snprintf(buf, sizeof(buf), "on time");
        } else {
            const int d = m->traffic.delay_s;
            snprintf(buf, sizeof(buf), "%+d min",
                     (d + (d < 0 ? -30 : 30)) / 60);
        }
        tw = ml_text_width(f, buf, sc);
        ml_text_draw_clipped(c, f, align_x(w->align, w->rect, tw), y, w->rect.w,
                             buf, secondary(w), sc);
        y += line_h;
    }

    if (m->traffic.label[0] && y + fh <= w->rect.y + w->rect.h) {
        tw = ml_text_width(f, m->traffic.label, sc);
        ml_text_draw_clipped(c, f, align_x(w->align, w->rect, tw), y, w->rect.w,
                             m->traffic.label, secondary(w), sc);
    }
}

/*
 * Sun widget: a day track with the elapsed daylight filled in, the two times
 * under it and the length of the day. The track is drawn even with no times so
 * the box reads as an empty day rather than a drawing that failed.
 */
static void draw_sun_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    const int bar_h   = w->rect.h >= 12 ? 4 : 2;
    const int track_y = w->rect.y + bar_h - 1;

    ml_canvas_hline(c, w->rect.x, track_y, w->rect.w, secondary(w));

    const bool have_times = m->weather.sunrise_min >= 0 &&
                            m->weather.sunset_min > m->weather.sunrise_min;
    if (!have_times) return;

    /*
     * The filled fraction is where the clock sits between sunrise and sunset.
     * An unsynced clock is treated as sunrise rather than as "now": the bar
     * starts empty and fills as the day is known, instead of inventing a
     * position from a zeroed time.
     */
    float frac = 0.0f;
    if (m->now.valid) {
        const int now_min = m->now.hour * 60 + m->now.minute;
        frac = (float)(now_min - m->weather.sunrise_min) /
               (float)(m->weather.sunset_min - m->weather.sunrise_min);
        if (frac < 0.0f) frac = 0.0f;
        if (frac > 1.0f) frac = 1.0f;
    }
    const int fill_w = (int)(w->rect.w * frac + 0.5f);
    if (fill_w > 0) {
        ml_canvas_fill_rect(c, ML_RECT(w->rect.x, w->rect.y, fill_w, bar_h),
                            w->color);
    }

    /* Text below the bar, sized against a copy of the widget whose rect starts
     * under it, so the font tracks the space that is actually left. */
    ml_widget text = *w;
    text.rect.y += bar_h;
    text.rect.h -= bar_h;
    if (text.rect.h <= 0) return;

    char buf[TEXT_BUF];
    snprintf(buf, sizeof(buf), "%02d:%02d %02d:%02d",
             m->weather.sunrise_min / 60, m->weather.sunrise_min % 60,
             m->weather.sunset_min / 60, m->weather.sunset_min % 60);

    int sc = ML_SCALE_1X;
    const ml_font *f = choose_font(&text, "display24", buf, &sc);
    const int fh     = ml_text_height(f, sc);
    int y  = text.rect.y;
    int tw = ml_text_width(f, buf, sc);
    ml_text_draw_clipped(c, f, align_x(w->align, text.rect, tw), y, text.rect.w,
                         buf, w->color, sc);
    y += fh + row_gap(w);

    if (y + fh <= text.rect.y + text.rect.h) {
        const int dur = m->weather.sunset_min - m->weather.sunrise_min;
        snprintf(buf, sizeof(buf), "%dh %02dm", dur / 60, dur % 60);
        tw = ml_text_width(f, buf, sc);
        ml_text_draw_clipped(c, f, align_x(w->align, text.rect, tw), y,
                             text.rect.w, buf, secondary(w), sc);
    }
}

/*
 * Moon widget: the phase drawn as a lit limb, with the illumination and the
 * phase's name beside it. The terminator comes from the same fixed-point
 * cosine the moon.illum binding uses, so the picture and the percentage are
 * two views of one number.
 */
static void draw_moon_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    const float phase = ml_moon_phase(m);

    ml_rect box;
    const int S = graphic_split(w, 2, &box);
    const int r = S > 0 ? S / 2 - 1 : 0;
    ml_widget col = *w;
    col.rect = box;

    char buf[TEXT_BUF];
    if (phase < 0.0f) snprintf(buf, sizeof(buf), "--");
    else              snprintf(buf, sizeof(buf), "%d%%", ml_moon_illum(phase));

    int sc = ML_SCALE_1X;
    const ml_font *f = choose_font(&col, "display24", buf, &sc);
    const int fh     = ml_text_height(f, sc);
    const int line_h = fh + row_gap(w);

    if (phase < 0.0f) {
        ml_text_draw(c, f, w->rect.x, w->rect.y, "--", dim(w->color), sc);
        return;
    }

    if (r > 0) {
        const int cx = w->rect.x + S / 2;
        const int cy = w->rect.y + S / 2;
        const int cos_q = ml_cos_q15(phase);
        for (int dy = -r; dy <= r; dy++) {
            const int hw = isqrt_int(r * r - dy * dy);
            /*
             * The terminator sits at cos(phase) across the row's half-width.
             * Scaling by hw + 1 rather than hw is what makes the two extremes
             * exact: at new moon the lit run starts one pixel past the limb
             * and vanishes, and at full moon it reaches one pixel past the
             * other limb and is clamped back to the disc edge, so the disc is
             * whole.
             */
            const int lim = (int)((int32_t)cos_q * (hw + 1) / 32767);
            int x0, x1;
            /* A waxing moon lights the right limb, a waning one the left,
             * which is the northern-hemisphere view every weather app draws. */
            if (phase < 0.5f) { x0 = cx + lim; x1 = cx + hw; }
            else              { x0 = cx - hw;  x1 = cx - lim; }
            if (x0 < cx - hw) x0 = cx - hw;
            if (x1 > cx + hw) x1 = cx + hw;
            if (x1 < x0) continue;
            ml_canvas_hline(c, x0, cy + dy, x1 - x0 + 1, w->color);
        }
    }

    int y  = box.y;
    int tw = ml_text_width(f, buf, sc);
    ml_text_draw(c, f, align_x(w->align, box, tw), y, buf, w->color, sc);
    y += line_h;

    if (y + fh <= box.y + box.h) {
        const char *label = ml_moon_label(phase);
        tw = ml_text_width(f, label, sc);
        ml_text_draw_clipped(c, f, align_x(w->align, box, tw), y, box.w, label,
                             secondary(w), sc);
    }
}

/*
 * Multi-day forecast: one column per day, an icon above the day's high/low.
 * The column slots are fixed by ML_FORECAST_DAYS so the strip does not reflow
 * as the provider fills in days, and only day_count of them carry content.
 * There are deliberately no weekday labels: three columns in a 64px strip
 * leave no width for them.
 */
static void draw_forecast_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    const int have = m->weather.valid
                         ? (m->weather.day_count > ML_FORECAST_DAYS
                                ? ML_FORECAST_DAYS
                                : m->weather.day_count)
                         : 0;

    if (have <= 0) {
        int sc = ML_SCALE_1X;
        const ml_font *f = choose_font(w, "display24", "--", &sc);
        ml_text_draw(c, f, w->rect.x, w->rect.y, "--", dim(w->color), sc);
        return;
    }

    /* The icon lookup is the icon widget's, so a layout cannot be handed a
     * digits cut for a weather pictogram. */
    const ml_font *icon_font =
        pick_font(w->icon_set[0] ? w->icon_set : w->font, "wx16");

    ml_rgb pal[4];
    for (int i = 0; i < 4; i++) pal[i] = w->color;
    for (int i = 0; i < w->color_count && i < ML_ICON_COLORS; i++)
        pal[i + 1] = w->colors[i];

    for (int i = 0; i < have; i++) {
        const int x0 = w->rect.x + (w->rect.w * i) / ML_FORECAST_DAYS;
        const int x1 = w->rect.x + (w->rect.w * (i + 1)) / ML_FORECAST_DAYS;

        /* A one-pixel gutter between columns, the same rule the precip chart
         * uses, so the ranges of adjacent days do not run together. The slot
         * boundaries themselves never move: only what is drawn inside them. */
        const int pad = (x1 - x0 >= 6) ? 1 : 0;
        const int bx0 = x0 + pad;
        const int bw  = x1 - x0 - pad * 2;
        if (bw <= 0) continue;

        char glyph[2] = {(char)('0' + wx_category(m->weather.days[i].code)), '\0'};
        const int unit_w = ml_text_width(icon_font, glyph, ML_SCALE_1X);
        const int isc = fit_scale(icon_font, unit_w, bw, w->rect.h * 3 / 5);
        const int gw  = px_of(unit_w, isc);
        const int gh  = ml_text_height(icon_font, isc);
        ml_text_draw_pal(c, icon_font, bx0 + (bw - gw) / 2, w->rect.y, glyph,
                         pal, isc);

        /* The range under the icon, in a widget copy whose rect is the space
         * left below it, so the font follows that space rather than the whole
         * widget. */
        ml_widget row = *w;
        row.rect.x = bx0;
        row.rect.w = bw;
        row.rect.y = w->rect.y + gh;
        row.rect.h = w->rect.y + w->rect.h - row.rect.y;
        if (row.rect.h <= 0) continue;

        char buf[TEXT_BUF];
        snprintf(buf, sizeof(buf), "%d/%d",
                 temp_display(m, m->weather.days[i].temp_max_c),
                 temp_display(m, m->weather.days[i].temp_min_c));

        int sc = ML_SCALE_1X;
        const ml_font *f = choose_font(&row, "display-thin8", buf, &sc);
        const int tw = ml_text_width(f, buf, sc);
        ml_text_draw_clipped(c, f, align_x(row.align, row.rect, tw), row.rect.y,
                             bw, buf, w->color, sc);
    }
}

static void draw_agenda_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    /*
     * No sample, so the height decides the scale. A list clips each row with an
     * ellipsis by design, and fitting the whole widget to its longest entry
     * would shrink every row because one meeting has a long title.
     */
    int sc = ML_SCALE_1X;
    const ml_font *f = choose_list_font(w, &sc);
    const int fh     = ml_text_height(f, sc);
    const int line_h = fh + row_gap(w);

    if (m->event_count == 0) {
        ml_text_draw_clipped(c, f, w->rect.x, w->rect.y, w->rect.w,
                             "No events", dim(w->color), sc);
        return;
    }

    int shown = 0;
    int y     = w->rect.y;

    for (int i = 0; i < m->event_count && i < ML_MAX_EVENTS; i++) {
        const ml_event *e = &m->events[i];
        if (!e->valid) continue;
        if (w->max_items > 0 && shown >= w->max_items) break;
        if (y + fh > w->rect.y + w->rect.h) break;

        int x = w->rect.x;

        if (w->show_time) {
            char when[12];
            if (e->all_day || e->start_min < 0) {
                snprintf(when, sizeof(when), "all");
            } else {
                /* Clamp before formatting. A provider that hands back a bogus
                 * start_min should produce a wrong time, not a truncated one. */
                int mins = e->start_min % (24 * 60);
                snprintf(when, sizeof(when), "%02d:%02d", mins / 60, mins % 60);
            }
            x += ml_text_draw(c, f, x, y, when, secondary(w), sc);
            x += px_of(f->gap * 2, sc);
        }

        int avail = w->rect.x + w->rect.w - x;
        if (avail > 0) {
            ml_text_draw_clipped(c, f, x, y, avail, e->title, w->color, sc);
        }

        y += line_h;
        shown++;
    }
}

static void draw_todo_w(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    /* Height decides, for the same reason as the agenda. */
    int sc = ML_SCALE_1X;
    const ml_font *f = choose_list_font(w, &sc);
    const int fh     = ml_text_height(f, sc);
    const int line_h = fh + row_gap(w);

    int shown = 0;
    int y     = w->rect.y;

    for (int i = 0; i < m->todo_count && i < ML_MAX_TODOS; i++) {
        const ml_todo *t = &m->todos[i];
        if (!t->valid) continue;
        if (t->done && w->hide_done) continue;
        if (w->max_items > 0 && shown >= w->max_items) break;
        if (y + fh > w->rect.y + w->rect.h) break;

        ml_rgb color = t->done ? dim(w->color) : w->color;

        /* A two-pixel bullet on the baseline. A glyph would eat scarce width.
         * It grows with the text, or it vanishes beside scaled-up entries. */
        int bullet_y = y + px_of(f->baseline - 3, sc);
        for (int by = 0; by < scale_px(sc); by++) {
            for (int bx = 0; bx < 2 * scale_px(sc); bx++) {
                ml_canvas_set(c, w->rect.x + bx, bullet_y + by, secondary(w));
            }
        }

        int x     = w->rect.x + 3 * scale_px(sc);
        int avail = w->rect.x + w->rect.w - x;
        if (avail > 0) {
            ml_text_draw_clipped(c, f, x, y, avail, t->text, color, sc);
            /* Strike through completed entries when they are still shown. */
            if (t->done) {
                int tw = ml_text_width(f, t->text, sc);
                if (tw > avail) tw = avail;
                /* Half way up the scaled glyph, and as many rows thick as the
                 * text is scaled, so the rule stays visible against it. */
                int strike_y = y + px_of(f->baseline, sc) / 2;
                for (int sy = 0; sy < scale_px(sc); sy++) {
                    ml_canvas_hline(c, x, strike_y + sy, tw, dim(w->color));
                }
            }
        }

        y += line_h;
        shown++;
    }

    if (shown == 0) {
        /*
         * "All done" is a claim about the data, not about the drawing. shown
         * counts rows that fit, so a box too small for even one row would
         * otherwise announce that the owner's list is finished. The agenda
         * asks the same question the same way ("No events" only when the
         * count is zero); an empty box is the honest answer here.
         */
        int pending = 0;
        for (int i = 0; i < m->todo_count && i < ML_MAX_TODOS; i++) {
            if (!m->todos[i].valid) continue;
            if (m->todos[i].done && w->hide_done) continue;
            pending++;
        }
        if (pending == 0) {
            ml_text_draw_clipped(c, f, w->rect.x, w->rect.y, w->rect.w,
                                 "All done", dim(w->color), sc);
        }
    }
}

/* --------------------------------------------------------------- dispatch */

/*
 * The font cut and scale a widget draws with against this model, or NULL when
 * it draws no text at all: a rect, a line, an icon with no data, a hidden or
 * zero-size widget. Pure, like everything else here: it measures what
 * ml_render_widget would draw rather than drawing it, so the designer can
 * report what a box resize changed without rendering one.
 */
const ml_font *ml_widget_resolve_font(const ml_widget *w, const ml_model *m,
                                      int *scale_q8)
{
    if (!w || !m) return NULL;
    if (!w->visible || w->rect.w <= 0 || w->rect.h <= 0) return NULL;

    char buf[TEXT_BUF];
    int  sc = ML_SCALE_1X;
    const ml_font *f;

    switch (w->type) {
    case ML_W_TEXT:
        sample_text(w, m, buf, sizeof(buf));
        f = choose_font(w, "display24", buf, &sc);
        break;
    case ML_W_CLOCK: {
        const font_choice choice = resolve_clock(w, m, buf);
        f = choice.font;
        sc = choice.scale_q8;
        break;
    }
    case ML_W_DATE:
        sample_date(w, m, buf, sizeof(buf));
        f = choose_font(w, "display24", buf, &sc);
        break;
    case ML_W_COUNTDOWN: {
        const font_choice choice = resolve_countdown(w, m, buf, sizeof(buf), NULL);
        f = choice.font;
        sc = choice.scale_q8;
        break;
    }

    case ML_W_ICON: {
        char glyph[2];
        f = pick_font(w->icon_set[0] ? w->icon_set : w->font, "wx16");
        if (!f || !sample_icon(w, m, glyph)) return NULL;
        sc = widget_scale(w, &w->rect, f, w->fit ? ml_text_width_1x(f, glyph, 0) : 0);
        break;
    }
    case ML_W_AGENDA:
    case ML_W_TODO:
        f = choose_list_font(w, &sc);
        break;

    /*
     * The composite widgets report the font their first (unclipped) row draws
     * with, which is the one their box is sized against. A widget with nothing
     * to draw its rows from reports no font at all.
     */
    case ML_W_WEATHER:
    case ML_W_WIND: {
        ml_rect box = w->rect;
        if (w->type == ML_W_WIND) graphic_split(w, 1, &box);
        const font_choice choice = resolve_weather_readout(w, m, &box, buf);
        f = choice.font;
        sc = choice.scale_q8;
        break;
    }
    case ML_W_AIR: {
        const bool us = w->us_aqi;
        const int  aqi = us ? m->air.aqi_us : m->air.aqi;
        if (m->air.valid) {
            snprintf(buf, sizeof(buf), "%d %s", aqi, ml_aqi_label(aqi, us));
        } else {
            snprintf(buf, sizeof(buf), "--");
        }
        f = choose_font(w, "display24", buf, &sc);
        break;
    }
    case ML_W_TRAFFIC:
        if (m->traffic.valid) {
            snprintf(buf, sizeof(buf), "%d min", (m->traffic.travel_s + 30) / 60);
        } else {
            snprintf(buf, sizeof(buf), "--");
        }
        f = choose_font(w, "display24", buf, &sc);
        break;
    case ML_W_SUN: {
        ml_widget row = *w;
        const int bar_h = w->rect.h >= 12 ? 4 : 2;
        row.rect.y += bar_h;
        row.rect.h -= bar_h;
        if (row.rect.h <= 0) return NULL;
        if (m->weather.sunrise_min < 0 ||
            m->weather.sunset_min <= m->weather.sunrise_min) {
            return NULL;   /* only the track is drawn: no text to report */
        }
        snprintf(buf, sizeof(buf), "%02d:%02d %02d:%02d",
                 m->weather.sunrise_min / 60, m->weather.sunrise_min % 60,
                 m->weather.sunset_min / 60, m->weather.sunset_min % 60);
        f = choose_font(&row, "display24", buf, &sc);
        break;
    }
    case ML_W_MOON: {
        ml_rect box;
        graphic_split(w, 2, &box);
        ml_widget col = *w;
        col.rect = box;
        const float phase = ml_moon_phase(m);
        if (phase < 0.0f) snprintf(buf, sizeof(buf), "--");
        else              snprintf(buf, sizeof(buf), "%d%%", ml_moon_illum(phase));
        f = choose_font(&col, "display24", buf, &sc);
        break;
    }
    case ML_W_FORECAST: {
        const int have = m->weather.valid
                             ? (m->weather.day_count > ML_FORECAST_DAYS
                                    ? ML_FORECAST_DAYS
                                    : m->weather.day_count)
                             : 0;
        if (have <= 0) {
            const ml_font *df = choose_font(w, "display24", "--", &sc);
            if (scale_q8) *scale_q8 = sc;
            return df;
        }
        const ml_font *icon_font =
            pick_font(w->icon_set[0] ? w->icon_set : w->font, "wx16");
        char glyph[2] = {(char)('0' + wx_category(m->weather.days[0].code)), '\0'};
        const int slot  = w->rect.w / ML_FORECAST_DAYS;
        const int pad   = (slot >= 6) ? 1 : 0;
        const int bw    = slot - pad * 2;
        if (bw <= 0) return NULL;
        const int unit_w = ml_text_width(icon_font, glyph, ML_SCALE_1X);
        const int isc   = fit_scale(icon_font, unit_w, bw, w->rect.h * 3 / 5);
        ml_widget row = *w;
        row.rect.w = bw;
        row.rect.y = w->rect.y + ml_text_height(icon_font, isc);
        row.rect.h = w->rect.y + w->rect.h - row.rect.y;
        if (row.rect.h <= 0) return NULL;
        snprintf(buf, sizeof(buf), "%d/%d",
                 temp_display(m, m->weather.days[0].temp_max_c),
                 temp_display(m, m->weather.days[0].temp_min_c));
        f = choose_font(&row, "display-thin8", buf, &sc);
        break;
    }
    default:
        return NULL;
    }

    if (!f) return NULL;
    if (scale_q8) *scale_q8 = sc;
    return f;
}

void ml_render_widget(const ml_widget *w, const ml_model *m, ml_canvas *c)
{
    if (!w || !m || !c) return;
    if (!w->visible || w->type == ML_W_UNKNOWN) return;
    if (w->rect.w <= 0 || w->rect.h <= 0) return;

    /* Clip to the widget box so no widget can scribble over a neighbour, and
     * so individual draw code never has to bounds check. */
    if (!ml_canvas_push_clip(c, w->rect)) return;

    /* A background fill is common to every text-bearing widget. */
    if (w->has_bg && w->type != ML_W_RECT) {
        ml_canvas_fill_rect(c, w->rect, w->bg);
    }

    switch (w->type) {
    case ML_W_RECT:    draw_rect_w(w, c);       break;
    case ML_W_LINE:    draw_line_w(w, c);       break;
    case ML_W_TEXT:    draw_text_w(w, m, c);    break;
    case ML_W_CLOCK:   draw_clock_w(w, m, c);   break;
    case ML_W_DATE:    draw_date_w(w, m, c);    break;
    case ML_W_WEATHER: draw_weather_w(w, m, c); break;
    case ML_W_ICON:    draw_icon_w(w, m, c);    break;
    case ML_W_AGENDA:  draw_agenda_w(w, m, c);  break;
    case ML_W_TODO:    draw_todo_w(w, m, c);    break;
    case ML_W_COUNTDOWN: draw_countdown_w(w, m, c); break;
    case ML_W_PRECIP:   draw_precip_w(w, m, c); break;
    case ML_W_WIND:     draw_wind_w(w, m, c);   break;
    case ML_W_AIR:      draw_air_w(w, m, c);    break;
    case ML_W_TRAFFIC:  draw_traffic_w(w, m, c); break;
    case ML_W_SUN:      draw_sun_w(w, m, c);    break;
    case ML_W_MOON:     draw_moon_w(w, m, c);   break;
    case ML_W_FORECAST: draw_forecast_w(w, m, c); break;
    default: break;
    }

    ml_canvas_pop_clip(c);
}

void ml_render(const ml_layout *layout, const ml_model *model, ml_canvas *out)
{
    if (!layout || !model || !out) return;

    ml_canvas_clear(out, layout->bg);
    for (int i = 0; i < layout->count; i++) {
        ml_render_widget(&layout->widgets[i], model, out);
    }
}
