/* Station credentials, scans and results for authenticated owner BLE. */
#ifndef MIRROR_PROVISION_H
#define MIRROR_PROVISION_H

#include <stdbool.h>
#include <stdint.h>

#include "esp_err.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Load saved credentials from NVS. Must run after nvs_flash_init(). */
esp_err_t provision_init(void);

/* Start the station: join the saved network, or stay idle for a scan. */
esp_err_t provision_start(void);
/* How a scanned network authenticates, and whether it needs a password. */
typedef enum {
    /* No encryption at all: joining needs no password. */
    PROVISION_SEC_OPEN = 0,
    /* A mode this firmware can join with a passphrase: WEP, WPA-PSK,
     * WPA2-PSK and their mixed modes. */
    PROVISION_SEC_SECURED,
    /* Encrypted, but not a mode this firmware can join: enterprise/802.1X,
     * WPA3-only SAE (this build has CONFIG_ESP_WIFI_ENABLE_WPA3_SAE=n), OWE,
     * WAPI, DPP, or an authmode this build does not recognise. */
    PROVISION_SEC_UNSUPPORTED
} provision_security_t;

/* One network found by the last scan, strongest first. */
typedef struct {
    char                 ssid[33];
    int8_t               rssi;
    provision_security_t security;
} provision_scan_result_t;

/* Called on the event-loop task when a scan completes. */
typedef void (*provision_scan_done_cb_t)(void);

/* Called when a credential apply's connect attempt reaches an outcome:
 * connected with the station IP, or failed with a human reason. */
typedef void (*provision_wifi_result_cb_t)(bool connected, const char *arg);

/* True when WiFi credentials are saved in NVS. */
bool provision_has_creds(void);

/* The saved SSID, or "" when none. Static storage; copy it, do not keep the
 * pointer. */
const char *provision_saved_ssid(void);

/* Validate and store the paired owner's Wi-Fi JSON and start the connection.
 * On success the outcome arrives via wifi-result; an immediate failure
 * returns an error and does not schedule a result. */
esp_err_t provision_apply_json(const char *json, size_t len,
                               char *err, size_t errsz);

/* Clear saved credentials and the station hint; stay available over BLE. */
esp_err_t provision_forget(void);

/* Kick off a background scan if none is running. Results arrive on the
 * scan-done callback; read them with provision_scan_results(). */
esp_err_t provision_scan_start(void);

/* Copy up to max of the last scan's results (strongest first) into out and
 * return the count copied. */
int provision_scan_results(provision_scan_result_t *out, int max);

/* Wire name for a BLE scan result's security verdict. */
const char *provision_security_name(provision_security_t sec);

/* Install (or clear, with NULL) the scan-done and wifi-result callbacks. */
void provision_set_scan_done_cb(provision_scan_done_cb_t cb);
void provision_set_wifi_result_cb(provision_wifi_result_cb_t cb);

#ifdef __cplusplus
}
#endif
#endif /* MIRROR_PROVISION_H */
