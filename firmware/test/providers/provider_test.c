/* Drive the real provider task, clock gate, HTTPS helper and JSON parsers.
 * Only the clock, hardware services and transport are fixtures. No sockets. */
#include <assert.h>
#include <setjmp.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include "fixture_platform.h"
#include "esp_http_client.h"
#include "config.h"
#include "model_store.h"
#include "net/http_get.h"
#include "net/sntp_time.h"
#include "net/wifi.h"
#include "netlog.h"
#include "providers/air.h"
#include "providers/openmeteo.h"
#include "providers/traffic.h"

#define LAT "12.34567"
#define LON "-23.45678"
#define FROM "3.45678,4.56789"
#define TO "5.67891,6.78912"
#define KEY "owner-fixture-key"
#define PLACE "fixture-place"
#define LABEL "fixture-route"
#define BODY "private-response-marker"
#define VALID_TIME 1780000000

static bool route, key;
const char *mirror_config_latitude(void)    { return LAT; }
const char *mirror_config_longitude(void)   { return LON; }
const char *mirror_config_place(void)       { return PLACE; }
const char *mirror_config_route_from(void)  { return FROM; }
const char *mirror_config_route_to(void)    { return TO; }
const char *mirror_config_traffic_key(void) { return key ? KEY : ""; }
const char *mirror_config_route_label(void) { return LABEL; }
const char *mirror_config_timezone(void)    { return "UTC0"; }
bool mirror_config_has_route(void)          { return route; }

static ml_model model;
void model_store_lock(void) {}
void model_store_unlock(void) {}
ml_model *model_store_locked(void) { return &model; }
bool wifi_is_connected(void) { return true; }
int wifi_rssi(void) { return -42; }
static int auth_failures;
void netlog_record(netlog_evt_t event, int rssi, int detail)
{
    (void)rssi;
    if (event == NETLOG_EVT_TRAFFIC_FETCH_FAIL && detail == NETLOG_ERR_AUTH) ++auth_failures;
}

/* Inspect all app log levels in memory; never print a captured line, even on
 * failure. Include both credentials and markers that occur ONLY in a body. */
static bool logged_status, logged_cert;
void fixture_log(const char *tag, const char *fmt, ...)
{
    static const char *const private[] = {
        "http://", "https://", "latitude=", "longitude=", "calculateRoute/", "key=",
        LAT, LON, "3.45678", "4.56789", "5.67891", "6.78912", KEY, PLACE, LABEL, BODY,
        "42.5C", "AQI 271",
    };
    char line[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(line, sizeof(line), fmt, ap);
    va_end(ap);
    assert(n >= 0 && (size_t)n < sizeof(line));
    for (size_t i = 0; i < sizeof(private) / sizeof(*private); i++) {
        assert(strstr(line, private[i]) == NULL);
    }
    if (!strcmp(tag, "http") && strstr(line, "403")) logged_status = true;
    if (!strcmp(tag, "http") && strstr(line, "0x4")) logged_cert = true;
}
const char *esp_err_to_name(esp_err_t err) { return err == ESP_OK ? "OK" : "error"; }

static time_t wall = VALID_TIME - 60;  /* plausible, inaccurate retained time */
static bool smooth;
void esp_sntp_set_sync_mode(sntp_sync_mode_t mode) { smooth = mode == SNTP_SYNC_MODE_SMOOTH; }
static int64_t uptime = 1000000;
int64_t esp_timer_get_time(void) { return uptime; }
time_t __wrap_time(time_t *out) { if (out) *out = wall; return wall; }
int __wrap_settimeofday(const struct timeval *tv, const struct timezone *tz)
{
    (void)tv; (void)tz;
    assert(0 && "a provider response attempted to set system time");
    return -1;
}
static fixture_ip_handler got_ip;
static void (*clock_update)(struct timeval *);
esp_err_t esp_event_handler_instance_register(esp_event_base_t base, int32_t id,
        fixture_ip_handler handler, void *arg, esp_event_handler_instance_t *instance)
{
    (void)base; (void)id; (void)arg; (void)instance;
    got_ip = handler;
    return ESP_OK;
}
esp_err_t esp_netif_sntp_init(const esp_sntp_config_t *config)
{
    clock_update = config->sync_cb;
    smooth = config->smooth_sync;
    return ESP_OK;
}
static void sync_to(time_t epoch)
{
    /* A small smooth correction is not yet reflected in time() on callback. */
    if (!smooth || llabs(epoch - wall) > 35 * 60) wall = epoch;
    struct timeval tv = { .tv_sec = epoch };
    clock_update(&tv);
}

/* Fail closed on an unexpected destination. Like the real streaming API, a
 * 3xx returns its headers and status; it must not become a second request. */
enum { WEATHER, AIR, TRAFFIC };
enum { SUCCESS, REDIRECT, WRONG_HOST_CERT, FORBIDDEN, BAD_JSON };
static int reply, clients, sent[3];
struct esp_http_client {
    esp_http_client_config_t cfg;
    int service;
    const char *body;
    size_t consumed;
};
esp_err_t esp_crt_bundle_attach(void *cfg) { (void)cfg; return ESP_OK; }
esp_http_client_handle_t esp_http_client_init(const esp_http_client_config_t *cfg)
{
    static struct esp_http_client c;
    ++clients;
    c = (struct esp_http_client){ .cfg = *cfg };
    const char *url = cfg->url;
    static const char weather[] = "https://api.open-meteo.com/v1/forecast?";
    static const char air[] = "https://air-quality-api.open-meteo.com/v1/air-quality?";
    static const char traffic[] = "https://api.tomtom.com/routing/1/calculateRoute/" FROM ":" TO "/json?";
    if (!strncmp(url, weather, sizeof(weather) - 1)) {
        c.service = WEATHER;
        c.body = "{\"" BODY "\":1,\"current\":{\"temperature_2m\":42.5}}";
    } else if (!strncmp(url, air, sizeof(air) - 1)) {
        c.service = AIR;
        c.body = "{\"" BODY "\":1,\"current\":{\"european_aqi\":271}}";
    } else if (!strncmp(url, traffic, sizeof(traffic) - 1)) {
        c.service = TRAFFIC;
        assert(strstr(url, "key=" KEY));
        c.body = "{\"" BODY "\":1,\"routes\":[{\"summary\":{\"travelTimeInSeconds\":765}}]}";
    } else {
        assert(0 && "unexpected destination, scheme or route");
    }
    if (c.service != TRAFFIC) assert(strstr(url, "latitude=" LAT) && strstr(url, "longitude=" LON));
    if (reply == BAD_JSON) c.body = "{\"" BODY "\":";
    return &c;
}
esp_err_t esp_http_client_set_header(esp_http_client_handle_t c, const char *k, const char *v)
{ (void)c; (void)k; (void)v; return ESP_OK; }
esp_err_t esp_http_client_open(esp_http_client_handle_t c, int write_len)
{
    (void)write_len;
    if (c->cfg.crt_bundle_attach != esp_crt_bundle_attach ||
        (reply == WRONG_HOST_CERT && !c->cfg.skip_cert_common_name_check)) return ESP_ERR_HTTP_CONNECT;
    ++sent[c->service];
    return ESP_OK;
}
esp_err_t esp_http_client_get_and_clear_last_tls_error(esp_http_client_handle_t c, int *code, int *flags)
{ (void)c; *code = -0x2700; *flags = 4; return ESP_ERR_HTTP_CONNECT; }
int64_t esp_http_client_fetch_headers(esp_http_client_handle_t c)
{
    if (c->cfg.event_handler) {
        esp_http_client_event_t e = { .event_id = HTTP_EVENT_ON_HEADER, .client = c,
            .user_data = c->cfg.user_data, .header_key = "Date", .header_value = "Sun, 06 Nov 2090 08:49:37 GMT" };
        c->cfg.event_handler(&e);
        if (reply == REDIRECT) {
            e.header_key = "Location";
            e.header_value = "http://elsewhere.invalid/" FROM "?key=" KEY;
            c->cfg.event_handler(&e);
        }
    }
    return (int64_t)strlen(c->body);
}
int esp_http_client_get_status_code(esp_http_client_handle_t c)
{ (void)c; return reply == REDIRECT ? 302 : reply == FORBIDDEN ? 403 : 200; }
int esp_http_client_read(esp_http_client_handle_t c, char *buf, int cap)
{
    size_t n = strlen(c->body) - c->consumed;
    if (n > (size_t)cap) n = (size_t)cap;
    memcpy(buf, c->body + c->consumed, n);
    c->consumed += n;
    return (int)n;
}
bool esp_http_client_is_complete_data_received(esp_http_client_handle_t c)
{ return c->consumed == strlen(c->body); }
esp_err_t esp_http_client_close(esp_http_client_handle_t c) { (void)c; return ESP_OK; }
static bool lose_clock_after_weather;
esp_err_t esp_http_client_cleanup(esp_http_client_handle_t c)
{
    if (lose_clock_after_weather && c->service == WEATHER) {
        lose_clock_after_weather = false;
        sync_to(0);
    }
    return ESP_OK;
}

static void (*run_scheduler)(void *);
static jmp_buf finished;
int xTaskCreate(void (*entry)(void *), const char *name, unsigned stack, void *arg,
                unsigned priority, void *handle)
{
    (void)name; (void)stack; (void)arg; (void)priority; (void)handle;
    run_scheduler = entry;
    return pdPASS;
}
/* Advance simulated uptime at the end of each real scheduler pass. */
void vTaskDelay(unsigned ticks)
{
    static int pass;
    uptime += (int64_t)ticks * 1000;
    switch (pass++) {
    case 0:
        assert(clients == 0);
        uptime += INT64_C(86400) * 1000000;  /* longer than any retry interval */
        providers_refresh_now();
        break;
    case 1:
        /* Even a plausible retained clock cannot authorize a poll. */
        assert(clients == 0 && !model.weather.valid && !model.air.valid);
        sync_to(VALID_TIME);
        ml_time now;
        sntp_time_fill(&now);
        assert(now.valid && now.epoch_s == VALID_TIME);
        break;
    case 2:
        assert(sent[WEATHER] == 1 && model.weather.valid && model.weather.temp_c == 42.5f);
        assert(sent[AIR] == 1 && model.air.valid && model.air.aqi == 271);
        assert(sent[TRAFFIC] == 0 && !model.traffic.valid);
        sync_to(0);
        providers_refresh_now();
        break;
    case 3:
        assert(clients == 2 && model.weather.valid && model.air.valid);
        uptime += (int64_t)(air_provider()->grace_s + openmeteo_provider()->grace_s + 1) * 1000000;
        break;
    case 4:
        assert(clients == 2 && !model.weather.valid && !model.air.valid);
        route = key = true;
        sync_to(VALID_TIME);
        break;
    case 5:
        assert(sent[WEATHER] == 2 && model.weather.valid);
        assert(sent[AIR] == 2 && model.air.valid);
        assert(sent[TRAFFIC] == 1 && model.traffic.valid && model.traffic.travel_s == 765);
        break;
    case 6:
        assert(clients == 5);  /* a pending refresh was consumed, not repeated */
        providers_refresh_now();
        lose_clock_after_weather = true;
        break;
    case 7:
        /* The next provider was deferred mid-pass, then time returned before
         * the next tick could see the outage. No long service backoff. */
        assert(clients == 6 && sent[AIR] == 2 && sent[TRAFFIC] == 1);
        sync_to(VALID_TIME);
        break;
    default:
        assert(sent[WEATHER] == 4 && sent[AIR] == 3 && sent[TRAFFIC] == 2);
        longjmp(finished, 1);
    }
}

int main(void)
{
    sntp_time_start();
    got_ip(NULL, IP_EVENT, IP_EVENT_STA_GOT_IP, NULL);
    char buf[32];
    size_t len = 17;
    int status = 200;
    assert(http_get("https://private.invalid/?key=" KEY, buf, sizeof(buf), &len, &status, 1) == ESP_ERR_NOT_FINISHED);
    assert(!clients && !len && !status);
    assert(openmeteo_init() == ESP_OK && air_init() == ESP_OK && traffic_init() == ESP_OK);
    ml_provider table[] = { *openmeteo_provider(), *air_provider(), *traffic_provider() };
    assert(providers_start(table, 3) == ESP_OK);
    if (!setjmp(finished)) run_scheduler(NULL);

    assert(http_get("http://private.invalid/?key=" KEY, buf, sizeof(buf), &len, &status, 1) == ESP_ERR_INVALID_ARG);
    int before = clients;
    key = false;
    assert(traffic_provider()->refresh() == ESP_OK);
    route = false; key = true;
    assert(traffic_provider()->refresh() == ESP_OK && clients == before);
    route = true;
    reply = REDIRECT;
    assert(traffic_provider()->refresh() == ESP_ERR_INVALID_RESPONSE && clients == before + 1);
    reply = WRONG_HOST_CERT;
    const int sent_before = sent[TRAFFIC];
    assert(traffic_provider()->refresh() == ESP_ERR_HTTP_CONNECT && sent[TRAFFIC] == sent_before);
    reply = FORBIDDEN;
    assert(traffic_provider()->refresh() == ESP_ERR_INVALID_RESPONSE && auth_failures == 1);
    reply = BAD_JSON;
    assert(openmeteo_provider()->refresh() == ESP_ERR_INVALID_RESPONSE && model.weather.temp_c == 42.5f);
    assert(logged_status && logged_cert);
    puts("Provider privacy regression passed (in-memory transport)");
    return 0;
}
