#ifndef MIRROR_OWNER_IDENTITY_H
#define MIRROR_OWNER_IDENTITY_H

#include <stdbool.h>
#include <stdint.h>

#include "esp_err.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Once per boot: after NVS, mirror_config_init and flash_write_init, before
 * ADC, Wi-Fi or Bluetooth. No material is released on a load/commit error. */
esp_err_t owner_identity_init(void);

/* The physical recovery path calls this on an internal-stack task. Immediately
 * closes the authorization gate; only a durable replacement opens it again. */
esp_err_t owner_identity_rotate_token(void);

/* For an authenticated, enrolled BLE peer only. CHECK stays on the panel. */
bool owner_identity_material(char pin[65], char token[65], uint32_t *check);

/* LAN service plumbing. The private key never goes into the owner document. */
struct httpd_ssl_config;
struct httpd_req;
bool owner_identity_configure_tls(struct httpd_ssl_config *config);
typedef esp_err_t (*owner_http_handler_t)(struct httpd_req *request);
/* user_ctx points to the route's immutable owner_http_handler_t. */
esp_err_t owner_identity_dispatch(struct httpd_req *request);

#ifdef __cplusplus
}
#endif
#endif
