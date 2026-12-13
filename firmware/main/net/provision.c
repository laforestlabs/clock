/* Wi-Fi provisioning over the authenticated owner BLE connection.
 * The station stays available for scans on first boot and reconnects to
 * saved credentials after a drop. Neither failure opens an access point. */
#include "provision.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "esp_log.h"
#include "esp_timer.h"
#include "esp_wifi.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "nvs.h"
#include "sdkconfig.h"

#include "mirror/json.h"

#include "net/wifi.h"

static const char *TAG = "prov";

#define NVS_NS        "mirror"
#define NVS_KEY_SSID  "ssid"
#define NVS_KEY_PASS  "pass"

#define MAX_SSID_LEN  32   /* WPA2 SSID limit */
#define MAX_PASS_LEN  64   /* WPA2 passphrase limit is 63 */

static char s_ssid[MAX_SSID_LEN];
static char s_pass[MAX_PASS_LEN + 1];
static bool s_has_creds = false;
static esp_timer_handle_t s_watchdog;
static SemaphoreHandle_t s_lock;

/* Networks seen by the last scan, strongest first. Guarded by s_lock. */
#define MAX_SCAN_RESULTS 24
typedef struct {
    char                 ssid[33];
    int8_t               rssi;
    provision_security_t security;
} scan_entry_t;
static scan_entry_t s_scan_results[MAX_SCAN_RESULTS];
static int  s_scan_count = 0;
static bool s_scanning = false;

/* Only a submitted set of credentials gets an asynchronous result. */
static bool s_attempt_active = false;

/* Report results outside the state lock. The BLE layer binds them to the
 * requesting owner's authenticated connection. */
static provision_scan_done_cb_t      s_scan_done_cb = NULL;
static provision_wifi_result_cb_t    s_wifi_result_cb = NULL;

static esp_err_t scan_start(void);
static void on_scan_done(void *arg, esp_event_base_t base,
                         int32_t id, void *data);

/* state */

static void lock_state(void)
{
    xSemaphoreTake(s_lock, portMAX_DELAY);
}

static void unlock_state(void)
{
    xSemaphoreGive(s_lock);
}

/* nvs */

static esp_err_t creds_save(const char *ssid, const char *pass)
{
    nvs_handle_t h;
    esp_err_t err = nvs_open(NVS_NS, NVS_READWRITE, &h);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "nvs open failed: %s", esp_err_to_name(err));
        return err;
    }

    err = nvs_set_str(h, NVS_KEY_SSID, ssid);
    if (err == ESP_OK) err = nvs_set_str(h, NVS_KEY_PASS, pass);
    if (err == ESP_OK) err = nvs_commit(h);
    nvs_close(h);

    if (err != ESP_OK) {
        ESP_LOGE(TAG, "could not save credentials: %s", esp_err_to_name(err));
        return err;
    }

    lock_state();
    snprintf(s_ssid, sizeof(s_ssid), "%s", ssid);
    snprintf(s_pass, sizeof(s_pass), "%s", pass);
    s_has_creds = true;
    unlock_state();
    return ESP_OK;
}

static esp_err_t creds_clear(void)
{
    nvs_handle_t h;
    esp_err_t err = nvs_open(NVS_NS, NVS_READWRITE, &h);
    if (err != ESP_OK) return err;
    err = nvs_erase_key(h, NVS_KEY_SSID);
    if (err == ESP_ERR_NVS_NOT_FOUND) err = ESP_OK;
    if (err == ESP_OK) {
        err = nvs_erase_key(h, NVS_KEY_PASS);
        if (err == ESP_ERR_NVS_NOT_FOUND) err = ESP_OK;
    }
    if (err == ESP_OK) err = nvs_commit(h);
    nvs_close(h);
    if (err != ESP_OK) return err;

    lock_state();
    s_ssid[0] = '\0';
    memset(s_pass, 0, sizeof(s_pass));
    s_has_creds = false;
    unlock_state();
    return ESP_OK;
}

/* wifi event logic */

static bool reason_is_terminal(int reason)
{
    switch (reason) {
    case WIFI_REASON_AUTH_FAIL:              /* 202 */
    case WIFI_REASON_4WAY_HANDSHAKE_TIMEOUT: /* 15, almost always wrong pass */
    case WIFI_REASON_NO_AP_FOUND:            /* 201 */
    case WIFI_REASON_NO_AP_FOUND_W_COMPATIBLE_SECURITY: /* 210 */
        return true;
    default:
        return false;
    }
}

static const char *reason_string(int reason)
{
    switch (reason) {
    case WIFI_REASON_AUTH_FAIL:
    case WIFI_REASON_4WAY_HANDSHAKE_TIMEOUT:
        return "wrong password";
    case WIFI_REASON_NO_AP_FOUND:
        return "network not found";
    case WIFI_REASON_NO_AP_FOUND_W_COMPATIBLE_SECURITY:
        return "incompatible network security";
    default: {
        static char buf[40];
        snprintf(buf, sizeof(buf), "could not connect (reason %d)", reason);
        return buf;
    }
    }
}

/* Report a connect outcome through s_wifi_result_cb, once per attempt. The
 * s_attempt_active flag scopes this to the in-flight credential apply so
 * ordinary station drops in normal operation never surface as failures. */
static void report_wifi_result(bool connected, const char *arg)
{
    lock_state();
    const bool active = s_attempt_active;
    if (active) s_attempt_active = false;
    unlock_state();

    if (active && s_wifi_result_cb != NULL) {
        s_wifi_result_cb(connected, arg);
    }
}

static void provision_on_wifi(wifi_obs_evt_t evt, int arg)
{
    if (evt == WIFI_OBS_CONNECTED) {
        esp_timer_stop(s_watchdog);
        report_wifi_result(true, wifi_ip());
    } else if (reason_is_terminal(arg)) {
        esp_timer_stop(s_watchdog);
        report_wifi_result(false, reason_string(arg));
    }
}

static void on_watchdog(void *arg)
{
    (void)arg;
    report_wifi_result(false, "could not reach the network in time");
}

/* Only commit an accepted credential change. An asynchronous result
 * belongs to this submission; a start error is returned synchronously. */
static esp_err_t apply_creds_and_connect(const char *ssid, const char *pass,
                                         char *err, size_t errsz)
{
    const size_t ssid_len = strlen(ssid);
    const size_t pass_len = strlen(pass);

    if (ssid_len == 0) {
        snprintf(err, errsz, "SSID is required");
        return ESP_ERR_INVALID_ARG;
    }
    if (ssid_len > MAX_SSID_LEN - 1) {
        snprintf(err, errsz, "SSID too long");
        return ESP_ERR_INVALID_ARG;
    }
    if (pass_len > MAX_PASS_LEN - 1) {
        snprintf(err, errsz, "password too long");
        return ESP_ERR_INVALID_ARG;
    }

    const esp_err_t saved = creds_save(ssid, pass);
    if (saved != ESP_OK) {
        snprintf(err, errsz, "could not save the network");
        return saved;
    }

    esp_timer_stop(s_watchdog);

    lock_state();
    s_attempt_active = true;
    unlock_state();

    esp_timer_start_once(s_watchdog,
                         (int64_t)CONFIG_MIRROR_CONNECT_TIMEOUT_S * 1000000);
    const esp_err_t werr = wifi_connect(ssid, pass);
    if (werr != ESP_OK) {
        esp_timer_stop(s_watchdog);
        lock_state();
        s_attempt_active = false;
        unlock_state();
        snprintf(err, errsz, "could not start the connection");
        return werr;
    }

    ESP_LOGI(TAG, "Wi-Fi credentials saved");
    return ESP_OK;
}

/* ------------------------------------------------------- wifi scanning */

/* Start a background scan if none is running. The result arrives on
 * WIFI_EVENT_SCAN_DONE and is copied into s_scan_results. Returns ESP_OK when
 * a scan is running or was started, or the underlying error on failure. */
static esp_err_t scan_start(void)
{
    lock_state();
    if (s_scanning) {
        unlock_state();
        return ESP_OK;
    }
    s_scanning = true;
    s_scan_count = 0;
    unlock_state();

    wifi_scan_config_t cfg = {0};
    cfg.scan_type = WIFI_SCAN_TYPE_ACTIVE;
    cfg.show_hidden = false;

    const esp_err_t err = esp_wifi_scan_start(&cfg, false);
    if (err != ESP_OK) {
        /* Busy or not ready; whatever scan is running will clear the flag on
         * SCAN_DONE. */
        ESP_LOGW(TAG, "scan start failed: %s", esp_err_to_name(err));
        lock_state();
        s_scanning = false;
        unlock_state();
        return err;
    }
    return ESP_OK;
}

/* Ciphers are the tiebreaker, not the authmode alone: IDF misreports APs that
 * mandate PMF as WIFI_AUTH_OPEN while still advertising a real cipher, and
 * enterprise networks (WPA3-ENT-192) are the usual case
 * (espressif/esp-idf#11202). Trusting authmode alone offered such a network as
 * password-free with no way to type a password, which is the bug the owner
 * hit. So OPEN requires both ciphers to be NONE.
 *
 * WPA3-only SAE lands in UNSUPPORTED rather than SECURED: this build has
 * CONFIG_ESP_WIFI_ENABLE_WPA3_SAE=n and cannot complete a SAE handshake.
 * Mixed WPA2/WPA3 keeps the PSK path and stays SECURED. */
static provision_security_t classify_ap(const wifi_ap_record_t *r)
{
    const bool no_cipher = r->pairwise_cipher == WIFI_CIPHER_TYPE_NONE &&
                           r->group_cipher == WIFI_CIPHER_TYPE_NONE;
    if (r->authmode == WIFI_AUTH_OPEN) {
        return no_cipher ? PROVISION_SEC_OPEN : PROVISION_SEC_UNSUPPORTED;
    }
    switch (r->authmode) {
    case WIFI_AUTH_WEP:
    case WIFI_AUTH_WPA_PSK:
    case WIFI_AUTH_WPA2_PSK:
    case WIFI_AUTH_WPA_WPA2_PSK:
    case WIFI_AUTH_WPA2_WPA3_PSK:
        return PROVISION_SEC_SECURED;
    default:
        /* Enterprise/802.1X, WPA3-only SAE, OWE, WAPI, DPP and any future
         * authmode this build has no join path for. */
        return PROVISION_SEC_UNSUPPORTED;
    }
}

static void on_scan_done(void *arg, esp_event_base_t base,
                         int32_t id, void *data)
{
    (void)arg; (void)base; (void)id; (void)data;

    uint16_t num = 0;
    esp_wifi_scan_get_ap_num(&num);

    wifi_ap_record_t *recs = NULL;
    uint16_t got = 0;
    if (num > 0) {
        recs = malloc((size_t)num * sizeof(wifi_ap_record_t));
        if (recs != NULL) {
            got = num;
            if (esp_wifi_scan_get_ap_records(&got, recs) != ESP_OK) got = 0;
        }
    }

    lock_state();
    s_scan_count = 0;
    for (uint16_t i = 0; i < got && s_scan_count < MAX_SCAN_RESULTS; i++) {
        if (recs[i].ssid[0] == '\0') continue;

        const provision_security_t sec = classify_ap(&recs[i]);

        /* One entry per SSID, keeping the strongest signal of its BSSIDs.
         * Security is merged by severity, independent of RSSI: a non-OPEN
         * verdict from any BSSID of the SSID replaces an OPEN one (one radio
         * protecting the SSID must never let it be shown as password-free),
         * and SECURED replaces UNSUPPORTED, because the owner can act on
         * SECURED by typing a password while UNSUPPORTED only says not to
         * bother. */
        bool dup = false;
        for (int j = 0; j < s_scan_count; j++) {
            if (memcmp(s_scan_results[j].ssid, recs[i].ssid, 32) == 0) {
                if (recs[i].rssi > s_scan_results[j].rssi) {
                    s_scan_results[j].rssi = recs[i].rssi;
                }
                if (sec != PROVISION_SEC_OPEN &&
                    (s_scan_results[j].security == PROVISION_SEC_OPEN ||
                     sec == PROVISION_SEC_SECURED)) {
                    s_scan_results[j].security = sec;
                }
                dup = true;
                break;
            }
        }
        if (dup) continue;

        memcpy(s_scan_results[s_scan_count].ssid, recs[i].ssid, 32);
        s_scan_results[s_scan_count].ssid[32] = '\0';
        s_scan_results[s_scan_count].rssi = recs[i].rssi;
        s_scan_results[s_scan_count].security = sec;
        s_scan_count++;
    }

    /* Strongest first. */
    for (int i = 1; i < s_scan_count; i++) {
        const scan_entry_t key = s_scan_results[i];
        int j = i - 1;
        while (j >= 0 && s_scan_results[j].rssi < key.rssi) {
            s_scan_results[j + 1] = s_scan_results[j];
            j--;
        }
        s_scan_results[j + 1] = key;
    }

    s_scanning = false;
    unlock_state();

    free(recs);

    /* Notify any transport (the BLE layer) that a fresh snapshot is ready.
     * Called after unlock, so the callback can safely read the results. */
    if (s_scan_done_cb != NULL) s_scan_done_cb();
}

/* entry */

esp_err_t provision_init(void)
{
    s_lock = xSemaphoreCreateMutex();
    if (s_lock == NULL) return ESP_ERR_NO_MEM;

    nvs_handle_t h;
    if (nvs_open(NVS_NS, NVS_READONLY, &h) == ESP_OK) {
        size_t len = sizeof(s_ssid);
        esp_err_t err = nvs_get_str(h, NVS_KEY_SSID, s_ssid, &len);
        if (err == ESP_OK && s_ssid[0] != '\0') {
            len = sizeof(s_pass);
            err = nvs_get_str(h, NVS_KEY_PASS, s_pass, &len);
            s_has_creds = (err == ESP_OK);
            if (s_has_creds) {
                ESP_LOGI(TAG, "saved Wi-Fi credentials loaded");
            } else {
                s_ssid[0] = '\0';
            }
        }
        nvs_close(h);
    }

    const esp_timer_create_args_t watchdog_args = {
        .callback = on_watchdog,
        .name     = "prov_watchdog",
    };
    ESP_ERROR_CHECK(esp_timer_create(&watchdog_args, &s_watchdog));

    return ESP_OK;
}

esp_err_t provision_start(void)
{
    wifi_set_observer(provision_on_wifi);

    esp_err_t err = esp_event_handler_instance_register(
        WIFI_EVENT, WIFI_EVENT_SCAN_DONE, &on_scan_done, NULL, NULL);
    if (err != ESP_OK) return err;
    /* An empty SSID starts the station for owner-requested scans, without
     * trying to associate. Saved credentials retain their original NVS keys. */
    return wifi_connect(s_has_creds ? s_ssid : "", s_has_creds ? s_pass : "");
}

/* ------------------------------------------------------- public API */

bool provision_has_creds(void)
{
    lock_state();
    const bool has = s_has_creds;
    unlock_state();
    return has;
}

const char *provision_saved_ssid(void)
{
    /* s_ssid only changes when a credential apply runs on the commit task;
     * copy it under the lock so a concurrent apply cannot tear the read. */
    static char out[MAX_SSID_LEN];
    lock_state();
    snprintf(out, sizeof(out), "%s", s_ssid);
    unlock_state();
    return out;
}

/* Extract a string token's decoded bytes, preserving non-ASCII as raw UTF-8.
 * Unlike ml_json_str (which folds into the ASCII bitmap font), SSIDs and
 * passphrases are arbitrary UTF-8 and must round-trip byte-for-byte: folding
 * "ó" into '?' would break the association. */
static bool str_utf8(const ml_json *j, int tok, char *out, size_t cap)
{
    if (!j || tok < 0 || tok >= j->count || !out || cap == 0) return false;
    const ml_json_tok *t = &j->toks[tok];
    if (t->type != ML_JSON_STRING) return false;

    size_t w = 0;
    for (int i = t->start; i < t->end && w + 1 < cap; i++) {
        const char c = j->src[i];
        if (c != '\\' || i + 1 >= t->end) {
            out[w++] = c;
            continue;
        }

        i++;
        switch (j->src[i]) {
        case 'n':  out[w++] = '\n'; break;
        case 't':  out[w++] = '\t'; break;
        case 'r':  out[w++] = '\r'; break;
        case 'b':  out[w++] = '\b'; break;
        case 'f':  out[w++] = '\f'; break;
        case '"':  out[w++] = '"';  break;
        case '\\': out[w++] = '\\'; break;
        case '/':  out[w++] = '/';  break;
        case 'u': {
            if (i + 4 >= t->end) { out[w++] = '?'; break; }
            int cp = 0;
            for (int k = 1; k <= 4; k++) {
                const char h = j->src[i + k];
                int d;
                if (h >= '0' && h <= '9')      d = h - '0';
                else if (h >= 'a' && h <= 'f') d = h - 'a' + 10;
                else if (h >= 'A' && h <= 'F') d = h - 'A' + 10;
                else d = -1;
                if (d < 0) { cp = -1; break; }
                cp = cp * 16 + d;
            }
            i += 4;
            if (cp < 0) { out[w++] = '?'; break; }
            /* Dart emits raw UTF-8, so this path is for hand-written JSON. */
            if (cp < 0x80) {
                out[w++] = (char)cp;
            } else if (cp < 0x800) {
                if (w + 2 < cap) {
                    out[w++] = (char)(0xC0 | (cp >> 6));
                    out[w++] = (char)(0x80 | (cp & 0x3F));
                }
            } else if (w + 3 < cap) {
                out[w++] = (char)(0xE0 | (cp >> 12));
                out[w++] = (char)(0x80 | ((cp >> 6) & 0x3F));
                out[w++] = (char)(0x80 | (cp & 0x3F));
            }
            break;
        }
        default:
            out[w++] = j->src[i];
            break;
        }
    }
    out[w] = '\0';
    return true;
}

esp_err_t provision_apply_json(const char *json, size_t len,
                               char *err, size_t errsz)
{
    if (json == NULL || len == 0) {
        snprintf(err, errsz, "empty config");
        return ESP_ERR_INVALID_ARG;
    }

    ml_json_tok toks[8];
    ml_json j;
    const int n = ml_json_parse(&j, json, len, toks, 8);
    if (n < 0 || j.count == 0 || j.toks[0].type != ML_JSON_OBJECT) {
        snprintf(err, errsz, "expected a JSON object");
        return ESP_ERR_INVALID_ARG;
    }

    char ssid[MAX_SSID_LEN] = "";
    char pass[MAX_PASS_LEN + 1] = "";

    int t = ml_json_member(&j, 0, "ssid");
    if (t < 0) {
        snprintf(err, errsz, "SSID is required");
        return ESP_ERR_INVALID_ARG;
    }
    if (!str_utf8(&j, t, ssid, sizeof(ssid))) {
        snprintf(err, errsz, "SSID must be a string");
        return ESP_ERR_INVALID_ARG;
    }

    /* pass is optional: an absent or empty password means an open network. */
    t = ml_json_member(&j, 0, "pass");
    if (t >= 0 && !str_utf8(&j, t, pass, sizeof(pass))) {
        snprintf(err, errsz, "password must be a string");
        return ESP_ERR_INVALID_ARG;
    }

    return apply_creds_and_connect(ssid, pass, err, errsz);
}

esp_err_t provision_forget(void)
{
    esp_err_t err = wifi_forget();
    if (err != ESP_OK) return err;
    return creds_clear();
}

esp_err_t provision_scan_start(void)
{
    return scan_start();
}

const char *provision_security_name(provision_security_t sec)
{
    switch (sec) {
    case PROVISION_SEC_OPEN:        return "open";
    case PROVISION_SEC_SECURED:     return "secured";
    case PROVISION_SEC_UNSUPPORTED: return "unsupported";
    }
    return "unsupported";
}

int provision_scan_results(provision_scan_result_t *out, int max)
{
    lock_state();
    const int n = s_scan_count < max ? s_scan_count : max;
    for (int i = 0; i < n; i++) {
        memcpy(out[i].ssid, s_scan_results[i].ssid, sizeof(out[i].ssid));
        out[i].rssi = s_scan_results[i].rssi;
        out[i].security = s_scan_results[i].security;
    }
    unlock_state();
    return n;
}

void provision_set_scan_done_cb(provision_scan_done_cb_t cb)
{
    s_scan_done_cb = cb;
}

void provision_set_wifi_result_cb(provision_wifi_result_cb_t cb)
{
    s_wifi_result_cb = cb;
}
