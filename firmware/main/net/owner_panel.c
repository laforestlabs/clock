#include "owner_panel.h"

#include <stdio.h>
#include "driver/gpio.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "mirror/font.h"

static portMUX_TYPE s_mux = portMUX_INITIALIZER_UNLOCKED;
static owner_screen_t s_screen;
static uint32_t s_code;
static int64_t s_until;
static owner_action_t s_hold;
static void (*s_release)(owner_action_t, int64_t);

static void sample(void *arg)
{
    (void)arg;
    static owner_button_t button;
    const int64_t now = esp_timer_get_time();
    const owner_action_t action = owner_button_sample(&button, gpio_get_level(GPIO_NUM_0) == 0, now);
    const int64_t held = button.stable_down ? now - button.pressed_at : 0;
    portENTER_CRITICAL(&s_mux);
    s_hold = held >= OWNER_REVOKE_HOLD_US ? OWNER_REVOKE :
             held >= OWNER_PAIR_HOLD_US ? OWNER_PAIR : OWNER_NO_ACTION;
    portEXIT_CRITICAL(&s_mux);
    if (action != OWNER_NO_ACTION) s_release(action, button.changed_at);
}

esp_err_t owner_panel_init(void (*release)(owner_action_t, int64_t))
{
    s_release = release;
    const gpio_config_t config = { .pin_bit_mask = 1ULL << GPIO_NUM_0,
        .mode = GPIO_MODE_INPUT, .pull_up_en = GPIO_PULLUP_ENABLE };
    esp_err_t err = gpio_config(&config);
    if (err != ESP_OK) return err;
    const esp_timer_create_args_t args = { .callback = sample, .name = "owner_button",
                                          .skip_unhandled_events = true };
    esp_timer_handle_t timer;
    err = esp_timer_create(&args, &timer);
    return err == ESP_OK ? esp_timer_start_periodic(timer, 25000) : err;
}

void owner_panel_show(owner_screen_t screen, uint32_t code, int64_t until)
{
    portENTER_CRITICAL(&s_mux);
    s_screen = screen;
    s_code = code;
    s_until = until;
    portEXIT_CRITICAL(&s_mux);
}

static void centered_line(ml_canvas *c, const ml_font *font, int y, const char *text,
                          ml_rgb color, int zoom, int digit_cell)
{
    const int w = ml_text_width_1x(font, text, digit_cell) * zoom;
    ml_text_draw_tabular(c, font, (c->w - w) / 2, y, text, color,
                         zoom * ML_SCALE_1X, digit_cell);
}

static bool render_private(uint8_t *rgb, int width, int height)
{
    const int64_t now = esp_timer_get_time();
    portENTER_CRITICAL(&s_mux);
    if (now >= s_until) { s_screen = OWNER_SCREEN_OFF; s_code = 0; }
    const owner_screen_t screen = s_screen;
    const owner_action_t hold = s_hold;
    const uint32_t code = s_code;
    portEXIT_CRITICAL(&s_mux);
    if (screen == OWNER_SCREEN_OFF && hold == OWNER_NO_ACTION) return false;

    const char *label = "", *detail = NULL;
    const ml_font *font = ml_font_default();
    int digit_cell = 0;
    char digits[8];
    if (hold != OWNER_NO_ACTION) {
        label = "RELEASE";
        detail = hold == OWNER_REVOKE ? "REVOKE" : "PAIR";
    } else {
        switch (screen) {
        case OWNER_SCREEN_PAIR: label = "PAIR"; break;
        case OWNER_SCREEN_FULL: label = "FULL"; break;
        case OWNER_SCREEN_PIN:
        case OWNER_SCREEN_CHECK:
            label = screen == OWNER_SCREEN_PIN ? "BT PIN" : "CHECK";
            snprintf(digits, sizeof(digits), "%03u %03u",
                     (unsigned)(code / 1000 % 1000), (unsigned)(code % 1000));
            // Fixed-width cells with extra dark pixels: a narrow 1 must
            // not move its neighbours, and adjacent 8s must not run together.
            digit_cell = ml_text_measure_tabular(font, "0").digit_cell + 2;
            detail = digits;
            break;
        case OWNER_SCREEN_BONDED: label = "BONDED"; break;
        case OWNER_SCREEN_RETRY: label = "RETRY"; break;
        case OWNER_SCREEN_RESET: label = "REVOKE"; break;
        case OWNER_SCREEN_ERROR: label = "LOCKED"; break;
        default: return false;
        }
    }
    _Static_assert(sizeof(ml_rgb) == 3, "RGB888 blit scratch");
    ml_canvas c;
    ml_canvas_init(&c, width, height, (ml_rgb *)rgb);
    ml_canvas_clear(&c, ml_black);
    // One LED per bitmap pixel on the stock panel. Do not stretch each
    // string to the edges; leave four full black rows between the two lines.
    int zoom = width / 64;
    if (height / 32 < zoom) zoom = height / 32;
    if (zoom < 1) zoom = 1;
    const int top = (height - (detail ? 2 * font->height + 4 : font->height) * zoom) / 2;
    centered_line(&c, font, top, label, ML_RGB(76, 180, 215), zoom, 0);
    if (detail) centered_line(&c, font, top + (font->height + 4) * zoom,
                              detail, ML_RGB(210, 210, 210), zoom, digit_cell);
    return true;
}

bool owner_panel_export(const ml_canvas *normal, uint8_t *rgb)
{
    if (render_private(rgb, normal->w, normal->h)) return false;
    /* In particular the first capturable frame AFTER a PIN/CHECK cannot
     * contain a single pixel left behind in this reusable blit buffer. */
    ml_canvas_export_rgb888(normal, 255, rgb);
    return true;
}
