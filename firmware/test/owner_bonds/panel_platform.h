#pragma once
/* No fake panel or framebuffer. Only the timer/GPIO boundary is off-board;
 * the secure compositing test links the real font, rasterizer and exporter. */
#include <stdbool.h>
#include <stdint.h>
#include "esp_err.h"

typedef int portMUX_TYPE;
#define portMUX_INITIALIZER_UNLOCKED 0
#define portENTER_CRITICAL(mux) ((void)(mux))
#define portEXIT_CRITICAL(mux) ((void)(mux))
enum { GPIO_NUM_0, GPIO_MODE_INPUT, GPIO_PULLUP_ENABLE };
typedef struct { uint64_t pin_bit_mask; int mode, pull_up_en; } gpio_config_t;
int gpio_get_level(int pin);
esp_err_t gpio_config(const gpio_config_t *config);
typedef void *esp_timer_handle_t;
typedef struct { void (*callback)(void *); const char *name; bool skip_unhandled_events; } esp_timer_create_args_t;
int64_t esp_timer_get_time(void);
esp_err_t esp_timer_create(const esp_timer_create_args_t *config, esp_timer_handle_t *out);
esp_err_t esp_timer_start_periodic(esp_timer_handle_t timer, uint64_t period_us);
