/*
 * main.c - smart mirror firmware entry point.
 *
 * M2 scope: bring the panel up, join WiFi, sync the clock, and render the
 * embedded layout continuously. Weather, calendar and todos arrive in M3, and
 * until then those widgets draw their placeholders, which is exactly the
 * "cold" fixture the designer previews.
 *
 * Structure worth noting: nothing in the render path talks to the network, and
 * nothing in the network path touches the panel. The render task reads a
 * snapshot of the model and draws it, so a DNS timeout or a router reboot can
 * never stall or tear the display.
 */
#include <string.h>

#include "esp_app_desc.h"
#include "esp_err.h"
#include "esp_heap_caps.h"
#include "esp_log.h"
#include "esp_system.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "nvs.h"
#include "nvs_flash.h"
#include "sdkconfig.h"

#include "mirror/mirror.h"
#include "config.h"
#include "display_store.h"
#include "frame_snapshot.h"
#include "games/game_runner.h"
#include "layout_store.h"
#include "model_store.h"
#include "netlog.h"
#include "net/provision.h"
#include "net/sntp_time.h"
#include "net/wifi.h"
#include "net/api_server.h"
#include "net/ota.h"
#include "net/flash_write.h"
#include "net/owner_identity.h"
#if CONFIG_BT_ENABLED
#include "net/ble.h"
#include "net/owner_bonds.h"
#include "net/owner_panel.h"
#endif
#include "panel.h"
#include "providers/air.h"
#include "providers/openmeteo.h"
#include "providers/provider.h"
#include "providers/traffic.h"

static const char *TAG = "mirror";

/* The default layout, baked in by EMBED_TXTFILES. Same file the designer and
 * the golden-image tests use. */
extern const char layout_json_start[] asm("_binary_mini_json_start");
extern const char layout_json_end[] asm("_binary_mini_json_end");

/* Two frames a second. The clock only changes once a minute, but a cheap
 * redraw keeps the path warm and makes a hang obvious rather than looking like
 * a static image. */
#define RENDER_PERIOD_MS 500

/* Allocate from PSRAM when it is there, keeping internal SRAM free for the
 * DMA buffer, which is the one allocation that genuinely cannot go elsewhere:
 * PSRAM-backed HUB75 buffers cap the shift clock near 13MHz and flicker. */
static void *alloc_preferring_psram(size_t bytes, const char *what)
{
    void *p = heap_caps_malloc(bytes, MALLOC_CAP_SPIRAM);
    if (p != NULL) {
        ESP_LOGI(TAG, "%s: %u bytes in PSRAM", what, (unsigned)bytes);
        return p;
    }

    p = heap_caps_malloc(bytes, MALLOC_CAP_INTERNAL);
    if (p != NULL) {
        ESP_LOGW(TAG, "%s: %u bytes in internal SRAM (no PSRAM available)",
                 what, (unsigned)bytes);
    }
    return p;
}

static void render_task(void *arg)
{
    (void)arg;

    const int w = panel_width();
    const int h = panel_height();

    ml_rgb *pixels = alloc_preferring_psram((size_t)w * h * sizeof(ml_rgb), "canvas");
    uint8_t *rgb = alloc_preferring_psram((size_t)w * h * 3, "frame buffer");

    if (pixels == NULL || rgb == NULL) {
        ESP_LOGE(TAG, "cannot allocate render buffers for %dx%d", w, h);
        vTaskDelete(NULL);
        return;
    }

    ml_canvas canvas;
    if (!ml_canvas_init(&canvas, w, h, pixels)) {
        ESP_LOGE(TAG, "canvas init failed for %dx%d", w, h);
        vTaskDelete(NULL);
        return;
    }

    ml_model model;
    ml_model_init(&model);

    uint32_t frames = 0;
    /* Counts every displayed frame, games included, and restarts at reboot:
     * the snapshot header uses it to say which sampling a preview is. */
    uint32_t frame_sequence = 0;
    bool was_synced = false;
    bool valid_marked = false;
#if CONFIG_BT_ENABLED
    bool private_frame = false;
#endif

    for (;;) {
        /*
         * Provider-sourced fields come from the shared store. Time and link
         * state are local and free to read, so they are filled per frame
         * instead of going through a provider: the clock keeps ticking at
         * frame rate no matter what the network is doing.
         */
        model_store_snapshot(&model);
        sntp_time_fill(&model.now);
        model.online = wifi_is_connected();
        model.wifi_rssi = wifi_rssi();
        model.uptime_s = (uint32_t)(esp_timer_get_time() / 1000000);
        /* Owner display settings, read fresh so a config push lands at a
         * frame boundary without any extra signalling. */
        model.clock_12h = mirror_config_clock_12h();
        model.temp_f = mirror_config_temp_unit() == 'F';

        if (model.now.valid && !was_synced) {
            ESP_LOGI(TAG, "clock is valid, the panel now shows the real time");
            netlog_set_boot_epoch();
            netlog_record(NETLOG_EVT_CLOCK_SYNCED, 0, 0);
            was_synced = true;
        }

        /*
         * The layout is owned by the layout store, which may swap it out from
         * under us when a push arrives (HTTP or BLE task). Snapshotting keeps
         * the render path free of locks and makes a push take effect at a
         * frame boundary instead of mid-draw. Static: ml_layout is ~6.6KB
         * and only this task reads the buffer.
         */
        static ml_layout layout;
        layout_store_snapshot(&layout);

        /*
         * Three possible pictures of the same canvas. A BLE-driven game is a
         * transient override and comes first: it draws into the same PSRAM
         * canvas at roughly 60 fps. Otherwise the saved picture is copied in
         * when it is both stored and the selected base display, and the
         * layout is rendered when it is not. Every path leaves a complete
         * frame in the canvas and then shares the export, the blit and the
         * first-frame OTA acknowledgement below, so the panel driver is
         * entered exactly once per frame.
         */
#if CONFIG_BT_ENABLED
        const bool game = ble_game_service();
#else
        const bool game = game_runner_service();
#endif
        if (game) {
            game_runner_render(&canvas);
        } else if (!display_store_render_picture(&canvas)) {
            ml_render(&layout, &model, &canvas);
        }

        /* What this frame shows: a game overrides the saved base display. */
        const mirror_display_mode_t shown_mode =
            game ? MIRROR_DISPLAY_GAMES : display_store_base_mode();

        /*
         * Export at full scale. Dimming is the driver's job, done by
         * shortening LED on-time, which keeps the colour depth that scaling
         * these bytes would throw away.
         *
         * These are the bytes `mirror-cli --dump` writes, which is what makes
         * the device-versus-host framebuffer diff in M4 meaningful. The golden
         * tests hash the same frame exported at the layout's brightness
         * instead, because that is what the designer's preview draws.
         *
         * Uploaded picture bytes enter the canvas before this transform, so
         * the gamma curve is applied to them exactly once, here.
         */
#if CONFIG_BT_ENABLED
        /* The secret overlay is never in the normal/game/picture canvas.
         * Only a freshly exported ordinary frame may enter the snapshot. */
        if (!owner_panel_export(&canvas, rgb)) {
            if (panel_get_brightness() < 64) panel_set_brightness(64);
            panel_blit_rgb888(rgb);
            private_frame = true;
        } else
#endif
        {
#if CONFIG_BT_ENABLED
            if (private_frame) {
                panel_set_brightness(mirror_config_effective_brightness(layout.brightness));
                private_frame = false;
            }
#else
            ml_canvas_export_rgb888(&canvas, 255, rgb);
#endif
            frame_snapshot_prepare(rgb, w, h, frame_sequence++,
                                   panel_get_brightness(), mirror_config_flip180(), shown_mode);
            panel_blit_rgb888(rgb);
            frame_snapshot_presented();
        }

        /*
         * The first frame on the panel is the proof that this image boots:
         * the task started, the canvas and frame buffers were allocated, and
         * a frame was composited and blitted. Cancelling the update's pending
         * rollback is only honest once that has happened, so it is done here
         * rather than in app_main, where a task that never started would
         * still mark the image good and strand a mirror that draws nothing.
         * A game or picture frame reaches it too: a mirror whose saved base
         * display is a picture boots straight into it and must still confirm
         * the update.
         */
        if (!valid_marked) {
            valid_marked = true;
            ota_mark_valid();
        }

        if (game) {
            /* Games run at roughly 60 fps; the 500 ms path below, and the
             * periodic log tied to its cadence, is untouched for them. */
            vTaskDelay(pdMS_TO_TICKS(16));
            continue;
        }

        /* Roughly every 30 seconds. Internal SRAM, not the total: this board
         * has megabytes of PSRAM and a few KB of internal RAM left once the
         * panel, WiFi and the BT controller have taken theirs, and the second
         * number is what decides whether a TLS handshake fits. A total free
         * heap of 8MB reads like room to spare and is not. */
        if ((frames % (30000 / RENDER_PERIOD_MS)) == 0) {
            ESP_LOGI(TAG,
                     "up %lus, wifi %s (%s, %d dBm), clock %s, weather %s, "
                     "display %s; internal free %u (largest %u), PSRAM free %u",
                     (unsigned long)model.uptime_s,
                     model.online ? "up" : "down",
                     wifi_ip(), model.wifi_rssi,
                     model.now.valid ? "set" : "unset",
                     model.weather.valid ? "ok" : "stale",
                     display_mode_name(display_store_base_mode()),
                     (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                     (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL),
                     (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM));
        }
        frames++;

        vTaskDelay(pdMS_TO_TICKS(RENDER_PERIOD_MS));
    }
}

void app_main(void)
{
    const char *app_version = esp_app_get_description()->version;
    ESP_LOGI(TAG, "smart mirror app %s, core %s, render engine v%d",
             app_version, ML_VERSION_STR, ML_RENDER_VERSION);

#if CONFIG_BT_ENABLED
    /* The BLE commit worker needs an 8KB contiguous internal stack; claim it
     * now, before panel_init() takes the DMA buffers, or no block that large
     * survives to ble_init(). It just blocks on its queue until a commit
     * arrives. */
    ESP_ERROR_CHECK(ble_commit_init());
#endif

    /* Storage failure is not authorization to erase ownership or user data. */
    ESP_ERROR_CHECK(nvs_flash_init());

    /* Before the render task, which reads through it every frame. */
    ESP_ERROR_CHECK(model_store_init());
    /* The flash-writer task, before netlog and before panel_init takes the
     * big DMA block. Its stack is static (BSS), so this costs no heap. */
    flash_write_init();
    /* The OTA session's ring, mutexes and expiry timer. After the flash
     * writer, whose task it submits jobs to, and before any update can start. */
    ESP_ERROR_CHECK(ota_init());

    /*
     * Panel first, deliberately. It needs the largest contiguous block of
     * DMA-capable internal SRAM in the system, and asking for it before WiFi
     * has fragmented the heap is the difference between working and a
     * confusing out-of-memory failure.
     */
    if (panel_init() != ESP_OK) {
        ESP_LOGE(TAG, "panel init failed, halting");
        return;
    }

    /* The layout store loads the pushed layout from SPIFFS when there is one
     * and falls back to the embedded layout otherwise. */
    ESP_ERROR_CHECK(layout_store_init(layout_json_start,
                                      (size_t)(layout_json_end - layout_json_start)));
    /* Nonvolatile ring of network/error events. Before provisioning so the
     * BOOT entry lands ahead of every WiFi event. */
    netlog_init();

    /* Owner config (timezone, coordinates, place, brightness) from NVS,
     * seeded from Kconfig on first boot. Before the boot brightness and the
     * clock sync below: the brightness override must win from the first
     * frame, and sntp_time_start() needs the zone set. */
    ESP_ERROR_CHECK(mirror_config_init());
    /* Provision the unique identity before the RF/ADC starts, and finish
     * any interrupted revocation before a transport can accept a request. */
    ESP_ERROR_CHECK(owner_identity_init());
#if CONFIG_BT_ENABLED
    ESP_ERROR_CHECK(owner_bonds_boot());
#endif

    /*
     * The stored picture and the saved base display (clock or picture).
     * Deliberately after layout_store_init(), which is what mounts SPIFFS
     * the slots live on, and after mirror_config_init(). A failure here is
     * not fatal: the picture contract is an addition, and the clock and the
     * games must keep working on a mirror whose storage or PSRAM is
     * unavailable. The store reports itself unavailable by refusing picture
     * mutations and reporting picture_ready false; nothing here disables the
     * render path.
     */
    if (display_store_init() != ESP_OK) {
        ESP_LOGW(TAG, "display store unavailable: picture display disabled");
    }

    /*
     * The preview snapshot buffer, which the render task fills on request and
     * the LAN /api/frame handler leases. After panel_init(), whose geometry
     * sizes it, and before the render task. Failure is not fatal either: the
     * clock, the games and the picture all keep drawing, and /api/frame
     * answers 503, which is what "this mirror has no preview" means.
     */
    if (frame_snapshot_init() != ESP_OK) {
        ESP_LOGW(TAG, "frame snapshots unavailable: previews disabled");
    }

    /* The game runner's queues, before the render task starts: it drains
     * them every frame. */
    ESP_ERROR_CHECK(game_runner_init());

    /* Static, not stack: ml_layout is ~6.6KB and the main task stack is 3584
     * bytes. The snapshot exists only to read the brightness off. */
    static ml_layout boot;
    layout_store_snapshot(&boot);
    panel_set_brightness(mirror_config_effective_brightness(boot.brightness));
    /* Physical mount compensation, also re-applied on every config push. */
    panel_set_flip180(mirror_config_flip180());
    /* Render before the network comes up, so the panel shows placeholders
     * within a second of power-on instead of staying dark while WiFi
     * associates. */
    /* 8KB rather than the usual 4KB: the widget draw path formats floats, and
     * newlib's float formatting is stack hungry. Overflowing here would look
     * like a random crash rather than a stack problem, and RAM is not scarce. */
    xTaskCreate(render_task, "render", 8192, NULL, 5, NULL);

    /*
     * ota_mark_valid() is not called here: a task that failed to start would
     * otherwise cancel the update's rollback on its behalf. The render task
     * marks the image valid once it has drawn its first frame. Until then a
     * crash or a failure to allocate reverts to the previous image.
     */

    /* Saved networks reconnect; first boot waits for the owner over BLE.
     * No failure mode opens a setup AP, DNS responder or HTTP portal. */
    ESP_ERROR_CHECK(provision_init());
    /* Register for GOT_IP before provisioning can start the station. Otherwise
     * a fast association can leave providers waiting forever for the clock. */
    ESP_ERROR_CHECK(wifi_init());
    sntp_time_start();
    ESP_ERROR_CHECK(provision_start());

    /*
     * Data providers last. They tolerate being offline, backing off and
     * marking their data stale rather than blocking, so there is no need to
     * wait for an association before starting them.
     */
    static ml_provider providers[3];
    int provider_count = 0;

    if (openmeteo_init() == ESP_OK) {
        providers[provider_count++] = *openmeteo_provider();
    } else {
        ESP_LOGE(TAG, "weather disabled: buffers could not be allocated");
    }

    if (air_init() == ESP_OK) {
        providers[provider_count++] = *air_provider();
    } else {
        ESP_LOGE(TAG, "air quality disabled: buffers could not be allocated");
    }

    /*
     * Traffic is registered even when no route is configured: it costs one
     * comparison per interval and, unlike the other two, the owner can supply
     * the missing half at any time without a reboot.
     */
    if (traffic_init() == ESP_OK) {
        providers[provider_count++] = *traffic_provider();
    } else {
        ESP_LOGE(TAG, "traffic disabled: buffers could not be allocated");
    }

    if (provider_count > 0) {
        ESP_ERROR_CHECK(providers_start(providers, provider_count));
    }

    /* The LAN API (status/layout/OTA) and the Bluetooth config+layout
     * service. Both are event-driven from here on; the API server starts
     * when the station gets an IP. */
    ESP_ERROR_CHECK(api_server_init());
#if CONFIG_BT_ENABLED
    ESP_ERROR_CHECK(ble_init());
#endif

    /*
     * The boot's most valuable memory numbers, and the ones nothing else
     * prints. This board runs megabytes of PSRAM and a few KB of internal
     * DRAM: after the panel's DMA buffers, WiFi and the BT controller have
     * taken theirs, the pool left is what a TLS handshake has to fit into. A
     * provider that cannot allocate there looks like a transport failure, so
     * the numbers are here rather than reconstructable only from a failure
     * log.
     */
    ESP_LOGI(TAG,
             "memory: internal free %u (largest %u), DMA-capable largest %u, "
             "PSRAM free %u",
             (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
             (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL),
             (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_DMA),
             (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM));

    /* NVS is the other pool with a fixed size (the "nvs" partition, 24KB) that
     * holds the credentials, the owner config, the station hint and whatever
     * the WiFi driver persists. NVS pages are written whole, so what matters is
     * entries rather than bytes; this is the number to watch if a future
     * setting per key ever multiplies. */
    nvs_stats_t nvs;
    if (nvs_get_stats(NULL, &nvs) == ESP_OK) {
        ESP_LOGI(TAG, "nvs: %u of %u entries used (%u namespaces)",
                 (unsigned)nvs.used_entries, (unsigned)nvs.total_entries,
                 (unsigned)nvs.namespace_count);
    }

    ESP_LOGI(TAG, "running");
}
