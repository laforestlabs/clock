#ifndef MIRROR_OWNER_PANEL_H
#define MIRROR_OWNER_PANEL_H

#include "esp_err.h"
#include "mirror/canvas.h"
#include "owner_policy.h"

typedef enum { OWNER_SCREEN_OFF, OWNER_SCREEN_PAIR, OWNER_SCREEN_FULL,
               OWNER_SCREEN_PIN, OWNER_SCREEN_BONDED, OWNER_SCREEN_CHECK,
               OWNER_SCREEN_RETRY, OWNER_SCREEN_RESET, OWNER_SCREEN_ERROR } owner_screen_t;

esp_err_t owner_panel_init(void (*release)(owner_action_t, int64_t));
void owner_panel_show(owner_screen_t screen, uint32_t code, int64_t until);
/* Export into the driver's private blit scratch. True means every byte was
 * freshly exported from the ordinary canvas and is safe to capture. False
 * means this entire frame is physical-panel-only, NEVER a preview source. */
bool owner_panel_export(const ml_canvas *normal, uint8_t *rgb);

#endif
