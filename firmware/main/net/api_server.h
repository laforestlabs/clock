/*
 * api_server.h - owner-authenticated station API, HTTPS only.
 */
#ifndef MIRROR_API_SERVER_H
#define MIRROR_API_SERVER_H

#include "esp_err.h"

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Start the port-443 listener and advertise public discovery hints. Call once
 * after owner_identity_init() and Wi-Fi stack initialization; DHCP may have
 * completed already.
 */
esp_err_t api_server_init(void);

#ifdef __cplusplus
}
#endif
#endif /* MIRROR_API_SERVER_H */
