/* Hardware boundary for the provider regression. HTTP types and error codes
 * come from the pinned ESP-IDF headers; the test supplies only in-memory I/O. */
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/time.h>
#include "esp_err.h"

void fixture_log(const char *tag, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
#define ESP_LOGE fixture_log
#define ESP_LOGW fixture_log
#define ESP_LOGI fixture_log
#define ESP_LOGD fixture_log
#define ESP_LOGV fixture_log

#define heap_caps_malloc(n, caps) malloc(n)
#define heap_caps_free free
#define heap_caps_get_free_size(caps) 32768u
#define heap_caps_get_largest_free_block(caps) 16384u
int64_t esp_timer_get_time(void);
#define pdPASS 1
#define pdMS_TO_TICKS(ms) (ms)
int xTaskCreate(void (*entry)(void *), const char *name, unsigned stack, void *arg,
                unsigned priority, void *handle);
void vTaskDelay(unsigned ticks);

#define ESP_EVENT_DECLARE_BASE(name) extern const char *name
#define IP_EVENT "ip"
#define IP_EVENT_STA_GOT_IP 1
typedef const char *esp_event_base_t;
typedef void *esp_event_handler_instance_t;
typedef void (*fixture_ip_handler)(void *, esp_event_base_t, int32_t, void *);
esp_err_t esp_event_handler_instance_register(esp_event_base_t base, int32_t id,
        fixture_ip_handler handler, void *arg, esp_event_handler_instance_t *instance);
typedef struct {
    bool start, server_from_dhcp, wait_for_sync, smooth_sync;
    void (*sync_cb)(struct timeval *);
} esp_sntp_config_t;
#define ESP_NETIF_SNTP_DEFAULT_CONFIG_MULTIPLE(n, servers) {0}
esp_err_t esp_netif_sntp_init(const esp_sntp_config_t *config);
typedef enum { SNTP_SYNC_MODE_IMMED, SNTP_SYNC_MODE_SMOOTH } sntp_sync_mode_t;
void esp_sntp_set_sync_mode(sntp_sync_mode_t mode);
esp_err_t esp_crt_bundle_attach(void *config);
