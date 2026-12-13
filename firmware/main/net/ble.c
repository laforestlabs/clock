/*
 * ble.c - NimBLE GATT server for config + layout push from the phone.
 *
 * The service carries the same payloads as the LAN API (layout, config, WiFi
 * credentials, and the saved display mode), over a phone-friendly channel: a
 * small command characteristic, a data characteristic that receives the
 * payload in chunks, and a status characteristic that notifies responses and
 * returns the last one on read. The phone drives the protocol:
 * "begin <kind> <len>", a series of data writes, "commit" or "abort".
 * Chunking is explicit on the client, so every data write is a
 * single ATT write within the negotiated MTU; the server is MTU-agnostic and
 * just appends.
 *
 * "get memory" reports the scarce pool the same way the boot and 30 s console
 * lines do - internal free, internal largest free block, largest DMA-capable
 * block, PSRAM free - so an owner (or a script) can see the pool without a
 * serial cable. A firmware update no longer needs internal SRAM for its
 * receive ring (see ota.c's ring_alloc), but everything else on the board
 * competes for that block, and the figures are the only way to watch it.
 *
 * Each owner is an immutable, physically approved 128-bit authenticated SC
 * bond. A controller handle is not an identity. Every operation resolves it
 * to an enrolled owner, and asynchronous replies/work also carry a lease
 * unique to this connection. Neither private status nor an OTA session may
 * cross to another owner on disconnect or controller-handle reuse.
 *
 * Commits (the actual NVS/SPIFFS writes, tzset, provider refreshes) run on a
 * dedicated "ble_commit" task with its own 8KB stack, not on the BLE host
 * task: those paths together need more stack than the host task has, and
 * blocking the host task on a flash write would stall the link. cmd_commit
 * detaches the staging buffer and queues it; the commit task owns it from
 * there and sends the commit's status line itself.
 *
 * UUIDs are 128-bit, base 5f1b3c2a-9e74-4f6d-8a2b-1c3d5e7f9a01, with the
 * characteristic suffixes ...02 (cmd), ...03 (data), ...04 (status), ...05
 * (gamepad input) and ...06 (encrypted owner credential read).
 * NimBLE stores each UUID in reverse canonical order.
 */
#include "ble.h"

#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#include "config.h"
#include "display_store.h"
#include "esp_app_desc.h"
#include "esp_bt.h"
#include "esp_heap_caps.h"
#include "esp_log.h"
#include "esp_timer.h"
#include "esp_system.h"
#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/idf_additions.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "game_registry.h"
#include "games/game_runner.h"
#include "host/ble_gap.h"
#include "host/ble_gatt.h"
#include "host/ble_hs.h"
#include "host/ble_hs_adv.h"
#include "host/ble_sm.h"
#include "host/util/util.h"
#include "layout_store.h"
#include "mirror/mirror.h"
#include "mbedtls/platform_util.h"
#include "net/owner_bonds.h"
#include "net/owner_identity.h"
#include "net/owner_panel.h"
#include "net/ota.h"
#include "net/provision.h"
#include "net/wifi.h"
#include "netlog.h"
#include "nimble/nimble_port.h"
#include "nimble/nimble_port_freertos.h"
#include "os/os_mbuf.h"
#include "panel.h"
#include "services/gap/ble_svc_gap.h"
#include "services/gatt/ble_svc_gatt.h"
#include "sdkconfig.h"

static const char *TAG = "ble";

/* ------------------------------------------------------------- UUIDs */

/* Tail shared by the mirror UUIDs: base 5f1b3c2a-9e74-4f6d-8a2b-1c3d5e7f9a01
 * with the first byte (value[0], the last canonical octet) varying per
 * characteristic. */
#define UUID_TAIL \
    0x9a, 0x7f, 0x5e, 0x3d, 0x1c, 0x2b, 0x8a, 0x6d, \
    0x4f, 0x74, 0x9e, 0x2a, 0x3c, 0x1b, 0x5f

static const ble_uuid128_t s_svc_uuid    = BLE_UUID128_INIT(0x01, UUID_TAIL);
static const ble_uuid128_t s_chr_cmd     = BLE_UUID128_INIT(0x02, UUID_TAIL);
static const ble_uuid128_t s_chr_data    = BLE_UUID128_INIT(0x03, UUID_TAIL);
static const ble_uuid128_t s_chr_status  = BLE_UUID128_INIT(0x04, UUID_TAIL);
static const ble_uuid128_t s_chr_game_in = BLE_UUID128_INIT(0x05, UUID_TAIL);
static const ble_uuid128_t s_chr_owner   = BLE_UUID128_INIT(0x06, UUID_TAIL);

/* ------------------------------------------------------------ limits */

/* Protocol bounds, mirrored in the Dart protocol writer. */
#define MAX_CMD_LEN      63
#define MAX_PAYLOAD      32768
/* The status buffer, and the one line a client reads back. Sized to the
 * preferred ATT MTU (512, sdkconfig.defaults): a notification carries MTU-3 =
 * 509 bytes of payload, so a reply that fits here can also be sent whole. It
 * was 256 - enough for every reply until "get config" grew past it with the
 * commute route fields, and a reply cut by vsnprintf is still valid-looking
 * JSON up to the cut, so the app's parsers simply gave up in silence. The two
 * replies that embed variable-length text, config and device, assert below
 * that they fit. */
#define MAX_STATUS_LEN   512
#define MAX_DEV_NAME     32

/* Simultaneous links. This must match CONFIG_BT_NIMBLE_MAX_CONNECTIONS in
 * sdkconfig.defaults - raise both together. The controller refuses a third
 * central at that limit, so this table can never overflow. */
#define MAX_CONNS OWNER_LIMIT
_Static_assert(CONFIG_BT_NIMBLE_MAX_CONNECTIONS == MAX_CONNS, "two owner links");

/* The display transfer carries a two-member mode object, and the LAN endpoint
 * caps the same document at 64 bytes, so a "begin display" larger than this is
 * a protocol error rather than something to stage. */
#define DISPLAY_MODE_JSON_MAX 64

/* ------------------------------------------------------------- state */

typedef enum {
    TRANSFER_NONE,
    TRANSFER_LAYOUT,
    TRANSFER_CONFIG,
    TRANSFER_WIFI,
    TRANSFER_DISPLAY,
    /* Firmware bytes stream directly into the OTA session; buf stays NULL. */
    TRANSFER_FIRMWARE,
    TRANSFER_RESET
} transfer_kind_t;

typedef struct {
    transfer_kind_t kind;
    char           *buf;        /* NULL when idle */
    size_t          declared;   /* len from "begin" */
    size_t          received;
    /* The link that opened the transfer. Only it may write into it, commit
     * it, or abort it: with two phones connected, one phone's chunk must
     * never land in the other's payload. */
    uint16_t        conn;
} transfer_t;

static transfer_t      s_xfer;
/* Serializes authorization, queued mutations, game drains and link teardown.
 * Recursive because synchronous command handlers also use this lock. All
 * GAP/GATT lifecycle and actual radio notifications run on the host task. */
static SemaphoreHandle_t s_lock;
static char            s_dev_name[MAX_DEV_NAME];
static uint16_t        s_status_handle;
static uint8_t         s_adv_addr_type;
typedef struct {
    uint64_t lease;                  /* zero means unused */
    uint16_t handle;
    bool fresh, read_owner, active, subscribed;
    size_t status_len;
    char status[MAX_STATUS_LEN];     /* only this lease's replies */
} owner_link_t;
static owner_link_t s_links[MAX_CONNS]; /* indexed by durable owner slot */
/* A PASSKEY exchange cannot be mistaken for restoring an old LTK, even if
 * its peer supplies a different identity address during key distribution.
 * Forget all radio admission state on the actual disconnect, not a timeout. */
typedef struct {
    bool used, refused, pairing;
    uint16_t handle;
    int restore_slot; /* discovery hint only, never authority */
    int64_t deadline; /* unencrypted connection cannot squat on a seat */
} radio_link_t;
static radio_link_t s_radio[MAX_CONNS];

static radio_link_t *radio_link(uint16_t handle)
{
    for (int i = 0; i < MAX_CONNS; i++)
        if (s_radio[i].used && s_radio[i].handle == handle) return &s_radio[i];
    return NULL;
}
static uint64_t s_next_lease;
static unsigned s_game_draining;
static int s_ota_owner = -1;         /* survives a disconnect for authenticated resume */
static uint16_t s_scan_slot;
static uint64_t s_scan_lease;        /* keep reservation until THIS scan completes */
static uint16_t s_wifi_slot;
static uint64_t s_wifi_lease; /* sole in-flight credential attempt incl. its watchdog */
static TaskHandle_t s_host_task;
static struct ble_npl_event s_status_event, s_scan_event, s_physical_event, s_reset_event;
static struct ble_npl_callout s_auth_timeout;
static portMUX_TYPE s_button_mux = portMUX_INITIALIZER_UNLOCKED;
static owner_action_t s_button_action;
static int64_t s_button_at;
static bool s_reset_ok;
static uint16_t s_reset_slot;
static uint64_t s_reset_lease;
typedef struct {
    uint64_t lease[MAX_CONNS];
    char text[MAX_STATUS_LEN];
} status_msg_t;
static QueueHandle_t s_status_q;
static bool s_status_scheduled, s_status_wake;
static unsigned s_lock_depth;


/*
 * Commit processing (NVS/SPIFFS writes, tzset, provider refresh) runs on a
 * dedicated task, not on the BLE host task: those paths together need more
 * stack than the host task has, and holding the host task on a flash write
 * delays the link. cmd_commit detaches the staging buffer and hands it over
 * through this queue; the commit task owns it from there and sends the
 * commit's status line itself. One transfer is open at a time - a second
 * link's begin is refused while another's is - so the queue only ever has a
 * single job in practice; the depth is defensive and a full queue is
 * rejected rather than blocking the host task.
 */
#define COMMIT_Q_DEPTH      2
#define COMMIT_STACK_BYTES  8192

typedef struct {
    transfer_kind_t kind;
    char           *buf;
    size_t          len;
    /* The link that queued the job: its status line ("commit ok ...",
     * "factory reset ok", an error) goes back to it and nowhere else. */
    uint16_t        conn;
    uint64_t        lease;
} commit_job_t;

static QueueHandle_t s_commit_q;

static int gap_event_cb(struct ble_gap_event *event, void *arg);

static void lock(void)
{
    xSemaphoreTakeRecursive(s_lock, portMAX_DELAY);
    s_lock_depth++;
}

static void unlock(void)
{
    /* NPL may block on a full host event queue. Only post after releasing
     * even the outer lifetime lock: the host may be waiting for it. */
    const bool wake = --s_lock_depth == 0 && s_status_wake;
    if (wake) s_status_wake = false;
    xSemaphoreGiveRecursive(s_lock);
    if (wake) ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &s_status_event);
}

/* All callers hold s_lock. Never authorize by the identity address alone:
 * the current cipher, MITM status, persisted bond and current lease must all
 * match, including after encrypted state changes on an existing handle. */
static int access_slot(uint16_t handle, bool require_owner_read)
{
    struct ble_gap_conn_desc d;
    if (ble_gap_conn_find(handle, &d) != 0) return -1;
    const int i = owner_bonds_live(&d);
    if (i < 0 || !s_links[i].lease || s_links[i].handle != handle ||
        (require_owner_read && !s_links[i].read_owner)) return -1;
    return i;
}

static bool live_lease(uint16_t slot, uint64_t lease)
{
    return slot < MAX_CONNS && lease && s_links[slot].lease == lease &&
           access_slot(s_links[slot].handle, true) == slot;
}

static void advertise(void);

static bool transfer_open_locked(void)
{
    /* A firmware transfer owns the OTA session instead of a staging buffer. */
    return s_xfer.kind != TRANSFER_NONE;
}

static void transfer_clear_locked(void)
{
    if (s_xfer.buf != NULL) {
        mbedtls_platform_zeroize(s_xfer.buf, s_xfer.received);
        heap_caps_free(s_xfer.buf);
        s_xfer.buf = NULL;
    }
    s_xfer.kind = TRANSFER_NONE;
    s_xfer.declared = 0;
    s_xfer.received = 0;
    s_xfer.conn = BLE_HS_CONN_HANDLE_NONE;
}


static void *alloc_payload_buffer(size_t len)
{
    void *p = heap_caps_malloc(len, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    return p ? p : heap_caps_malloc(len, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
}

/* ------------------------------------------------------------ status */

/* Host task only. Custom NimBLE notifications do not check the CCCD. Check
 * subscription AND authenticated identity at delivery, not just enqueue.
 * No shared last-status cache: even an enrolled second owner must not read
 * someone else's missed reply. */
static void deliver_status(const status_msg_t *msg)
{
    const size_t n = strlen(msg->text);
    for (int i = 0; i < MAX_CONNS; i++) {
        if (!live_lease(i, msg->lease[i]) || !s_links[i].active) continue;
        owner_link_t *l = &s_links[i];
        memcpy(l->status, msg->text, n + 1);
        l->status_len = n;
        if (!l->subscribed) continue;
        struct os_mbuf *om = ble_hs_mbuf_from_flat(msg->text, n);
        if (om) ble_gatts_notify_custom(l->handle, s_status_handle, om);
    }
}

static void flush_status(struct ble_npl_event *event)
{
    (void)event;
    status_msg_t msg;
    lock();
    while (xQueueReceive(s_status_q, &msg, 0) == pdTRUE) deliver_status(&msg);
    s_status_scheduled = false;
    unlock();
}

static void send_status_v(bool all, uint16_t slot, const char *fmt, va_list ap)
{
    lock();
    status_msg_t msg = {0};
    bool any = false;
    for (int i = 0; i < MAX_CONNS; i++) {
        if (!s_links[i].active || (all ? (s_game_draining & (1u << i)) : slot != i)) continue;
        msg.lease[i] = s_links[i].lease;
        any = true;
    }
    if (any && vsnprintf(msg.text, sizeof(msg.text), fmt, ap) >= 0) {
        if (xTaskGetCurrentTaskHandle() == s_host_task) deliver_status(&msg);
        else if (xQueueSend(s_status_q, &msg, 0) == pdTRUE && !s_status_scheduled) {
            s_status_scheduled = true;
            s_status_wake = true;
        }
    }
    unlock();
}

/* A command's reply goes to the link that asked, and to nobody else. */
static void send_status_to(uint16_t conn, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    send_status_v(false, conn, fmt, ap);
    va_end(ap);
}

/* A game state change goes to every active owner except a just-dropped seat. */
static void send_status_all(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    send_status_v(true, BLE_HS_CONN_HANDLE_NONE, fmt, ap);
    va_end(ap);
}

/* The game runner replies from the render task. The %s keeps its line
 * verbatim (a label could contain a %). */
void ble_send_status_line(const char *line)
{
    send_status_all("%s", line);
}

void ble_send_status_line_to(uint16_t conn, const char *line)
{
    send_status_to(conn, "%s", line);
}

bool ble_game_service(void)
{
    /* Gamekit uses compact seat keys. Never let a reconnected lease use the
     * same owner's seat until its predecessor's non-droppable link loss,
     * commands and inputs have been drained under this same lifetime lock. */
    lock();
    bool active = game_runner_service();
    s_game_draining = 0;
    unlock();
    return active;
}

static void json_escape(char *out, size_t outsz, const char *in)
{
    size_t o = 0;
    for (const unsigned char *s = (const unsigned char *)in;
         *s != '\0' && o + 6 < outsz; s++) {
        switch (*s) {
        case '"':  out[o++] = '\\'; out[o++] = '"'; break;
        case '\\': out[o++] = '\\'; out[o++] = '\\'; break;
        case '\n': out[o++] = '\\'; out[o++] = 'n'; break;
        case '\r': out[o++] = '\\'; out[o++] = 'r'; break;
        case '\t': out[o++] = '\\'; out[o++] = 't'; break;
        default:
            out[o++] = (*s < 0x20) ? '?' : (char)*s;
            break;
        }
    }
    out[o] = '\0';
}

/* -------------------------------------------------------------- cmd */

static void cmd_ping(uint16_t conn)
{
    /* Static: ml_layout is ~6.6KB, too big for a stack buffer on either the
     * host task or this one, and only the host task touches it. */
    static ml_layout layout;
    layout_store_snapshot(&layout);

    /* The version token is the app image version (esp_app_get_description),
     * not the render core version: it is what the phone shows next to the
     * firmware update, and an OTA must be verifiable. The app uses the pong's
     * IP for the WiFi OTA upload, and its width/height as the panel geometry,
     * so those must be the hardware size, not the stored layout's. */
    send_status_to(conn, "pong %s %s %s %d %d",
                         esp_app_get_description()->version, wifi_ip(),
                         layout.name, panel_width(), panel_height());
}

/*
 * The `config` reply is the longest one the device sends: five variable-length
 * strings, a coordinate pair and a set of booleans. The validation limits in
 * config.h bound it at 424 bytes, because each text field is escaped 1:1 -
 * config.c rejects '"' and '\', the only two characters json_escape() expands
 * - and the timezone, coordinate and route fields are charset-bound already.
 * Even a value stored before that rule, with every free-text character
 * doubling, reaches only 486 - under the 509 bytes one notification carries at
 * the preferred ATT MTU. This is where a field that would overflow the status
 * buffer stops the build instead of the phone.
 */
_Static_assert(sizeof("config {\"name\":\"\",\"timezone\":\"\",\"latitude\":\"\","
                      "\"longitude\":\"\",\"place\":\"\",\"brightness\":255,"
                      "\"clock12h\":false,\"temp_unit\":\"C\",\"flip180\":false,"
                      "\"route_from\":\"\",\"route_to\":\"\",\"route_label\":\"\","
                      "\"route_key_set\":false}") - 1
               + MIRROR_NAME_MAX_LEN + MIRROR_TZ_MAX_LEN
               + MIRROR_COORD_MAX_LEN + MIRROR_COORD_MAX_LEN
               + MIRROR_PLACE_MAX_LEN
               + MIRROR_ROUTE_MAX_LEN + MIRROR_ROUTE_MAX_LEN
               + MIRROR_ROUTE_LABEL_MAX_LEN
               <= MAX_STATUS_LEN - 3,
               "the config reply must fit one notification");

static void cmd_get_config(uint16_t conn)
{
    char esc_name[50], esc_tz[128], esc_place[64];
    char esc_from[64], esc_to[64], esc_label[64];
    json_escape(esc_name, sizeof(esc_name), mirror_config_device_name());
    json_escape(esc_tz, sizeof(esc_tz), mirror_config_timezone());
    json_escape(esc_place, sizeof(esc_place), mirror_config_place());
    json_escape(esc_from, sizeof(esc_from), mirror_config_route_from());
    json_escape(esc_to, sizeof(esc_to), mirror_config_route_to());
    json_escape(esc_label, sizeof(esc_label), mirror_config_route_label());

    /* The stored API key is deliberately not echoed: the phone only needs to
     * know whether one exists, since a blank field leaves it alone and an
     * empty one clears it. */
    send_status_to(conn, "config {\"name\":\"%s\",\"timezone\":\"%s\",\"latitude\":\"%s\","
                         "\"longitude\":\"%s\",\"place\":\"%s\",\"brightness\":%d,"
                         "\"clock12h\":%s,\"temp_unit\":\"%c\",\"flip180\":%s,"
                         "\"route_from\":\"%s\",\"route_to\":\"%s\","
                         "\"route_label\":\"%s\",\"route_key_set\":%s}",
                         esc_name, esc_tz, mirror_config_latitude(),
                         mirror_config_longitude(), esc_place,
                         mirror_config_brightness(),
                         mirror_config_clock_12h() ? "true" : "false",
                         mirror_config_temp_unit(),
                         mirror_config_flip180() ? "true" : "false",
                         esc_from, esc_to, esc_label,
                         mirror_config_traffic_key()[0] != '\0' ? "true" : "false");
}

static void cmd_get_device(uint16_t conn)
{
    /*
     * The compact identity/display reply, read by the phone when it activates
     * a device and after an acknowledged display change. "id" is the hardware
     * identity, the same one the LAN status reports, so the phone can tell two
     * devices apart across transports. "mode" is the effective display: games
     * only while a session is live. "base_mode" is what sits underneath, and
     * "display_api" says whether this build can hold a picture at all.
     *
     * Name, panel size, IP and orientation already have their own replies
     * ("get config", "pong"), so they are not repeated here — the point of
     * this message is that it is short enough to answer without growing the
     * 256-byte status buffer.
     *
     * Both display fields come from the display store, the same source the
     * LAN status reads, so the two transports cannot disagree about the
     * saved base display or whether a picture is ready. A mode change or a
     * commit that lands while a game is running changes "base_mode" here
     * without disturbing the session the render task is drawing.
     */
    _Static_assert(sizeof("device {\"id\":\"001122334455\",\"display_api\":1,"
                           "\"mode\":\"games\",\"base_mode\":\"picture\","
                           "\"picture_ready\":true}") <= MAX_STATUS_LEN,
                   "get device reply must fit the status buffer");

    const mirror_display_mode_t base_mode = display_store_base_mode();
    send_status_to(conn, "device {\"id\":\"%s\",\"display_api\":%d,\"mode\":\"%s\","
                         "\"base_mode\":\"%s\",\"picture_ready\":%s}",
                         mirror_config_device_id(),
                         panel_supports_picture() ? 1 : 0,
                         game_runner_active() ? "games" : display_mode_name(base_mode),
                         display_mode_name(base_mode),
                         display_store_picture_ready() ? "true" : "false");
}

/* The netlog's OTA_FAIL detail for a refused begin, next to the status line it
 * accompanies so the two cannot drift apart. */
static int ota_fail_detail(esp_err_t err)
{
    switch (err) {
    case ESP_ERR_NO_MEM: return NETLOG_OTA_ERR_NOMEM;
    case ESP_ERR_INVALID_STATE: return NETLOG_OTA_ERR_BUSY;
    case ESP_ERR_NOT_FOUND: return NETLOG_OTA_ERR_NO_PART;
    default: return NETLOG_OTA_ERR_OTHER;
    }
}

static void cmd_begin_firmware(uint16_t conn, int len, int offset)
{
    if (len < 1 || offset < 0) {
        send_status_to(conn, "begin error bad offset");
        return;
    }
    /* One transfer at a time, owned by the link that opened it: another
     * phone's begin is refused even for the offset > 0 OTA resume, so a
     * second phone can never append into the first phone's image. */
    if (transfer_open_locked() &&
        (!offset || s_xfer.kind != TRANSFER_FIRMWARE || s_xfer.conn != conn)) {
        send_status_to(conn, "begin error busy");
        return;
    }
    if ((offset && (s_ota_owner != conn || !ota_session_active())) ||
        (ota_session_active() && s_ota_owner != conn)) {
        send_status_to(conn, "begin error busy");
        return;
    }
    /* Recorded before the session opens, deliberately: ota_session_begin()
     * submits a flash-writer job that holds the writer's mutex for the whole
     * session, and netlog_record() writes through that same writer with an
     * unbounded wait. Recording after the begin would block this BLE host
     * task on the mutex while the writer waited for the data only this task
     * can deliver, and the session would die of starvation with nothing
     * written (measured: "stream stalled at 0 of 1370448 bytes"). Before the
     * begin the writer is free, so the entry lands first and the pair reads
     * BEGIN, then OK or FAIL. */
    if (offset == 0) {
        if (ota_session_active()) ota_session_abort();
        /* A new session, not a resume: paired with the OTA_OK at commit, this
         * is what makes the netlog read as an update timeline. */
        netlog_record(NETLOG_EVT_OTA_BEGIN, 0, 0);
    }
    const esp_err_t err = ota_session_begin((size_t)len, (size_t)offset);
    if (err != ESP_OK) {
        send_status_to(conn, "begin error %s",
                             err == ESP_ERR_INVALID_ARG
                                 ? (offset > 0 ? "bad offset" : "too large")
                                 : "unavailable");
        /* "unavailable" is the refusal with no other durable trace: the
         * session never started, so nothing is written at commit time and the
         * reason exists only here. "too large" and "bad offset" are decisions
         * about what the phone sent, not events to keep. */
        if (err != ESP_ERR_INVALID_ARG) {
            netlog_record(NETLOG_EVT_OTA_FAIL, 0, ota_fail_detail(err));
        }
        return;
    }
    s_xfer.kind = TRANSFER_FIRMWARE;
    s_xfer.declared = (size_t)len;
    s_xfer.received = (size_t)offset;
    s_ota_owner = conn;
    s_xfer.conn = conn;
    ESP_LOGI(TAG, "begin firmware, %d bytes at offset %d", len, offset);
    send_status_to(conn, "begin ok");
}

static void cmd_begin(uint16_t conn, const char *arg)
{
    char kind[16];
    int len = 0, offset = 0;
    const int fields = sscanf(arg, "%15s %d %d", kind, &len, &offset);
    if (fields < 2) {
        send_status_to(conn, "begin error bad kind");
        return;
    }
    if (strcmp(kind, "firmware") == 0) {
        cmd_begin_firmware(conn, len, fields < 3 ? 0 : offset);
        return;
    }
    transfer_kind_t k;
    if (strcmp(kind, "layout") == 0) k = TRANSFER_LAYOUT;
    else if (strcmp(kind, "wifi") == 0) k = TRANSFER_WIFI;
    else if (strcmp(kind, "config") == 0) k = TRANSFER_CONFIG;
    else if (strcmp(kind, "display") == 0) k = TRANSFER_DISPLAY;
    else { send_status_to(conn, "begin error bad kind"); return; }
    if (len < 1 || len > MAX_PAYLOAD ||
        (k == TRANSFER_DISPLAY && len > DISPLAY_MODE_JSON_MAX)) {
        send_status_to(conn, "begin error too large");
        return;
    }
    if (transfer_open_locked()) {
        send_status_to(conn, "begin error busy");
        return;
    }
    s_xfer.buf = alloc_payload_buffer((size_t)len);
    if (s_xfer.buf == NULL) {
        send_status_to(conn, "begin error out of memory");
        return;
    }
    s_xfer.kind = k;
    s_xfer.declared = (size_t)len;
    s_xfer.received = 0;
    s_xfer.conn = conn;
    send_status_to(conn, "begin ok");
}

static void cmd_commit(uint16_t conn)
{
    if (!transfer_open_locked()) {
        send_status_to(conn, "commit error no transfer");
        return;
    }
    /* The transfer belongs to the link that began it. The other phone's
     * commit is refused with the same wording a begin gets for the same
     * reason: the mirror is already busy with someone else's payload. */
    if (s_xfer.conn != conn) {
        send_status_to(conn, "begin error busy");
        return;
    }
    if (s_xfer.kind == TRANSFER_FIRMWARE) {
        const esp_err_t err = ota_session_finish();
        s_ota_owner = -1;
        if (err != ESP_OK) {
            /* ota_session_finish aborted the session, so the slot has to be
             * released here as well: otherwise the next begin is answered
             * "busy" and the phone cannot retry the image at all. */
            transfer_clear_locked();
            send_status_to(conn, "ota error %s", err == ESP_ERR_INVALID_STATE
                                                     ? "incomplete" : "rejected");
            return;
        }
        transfer_clear_locked();
        netlog_record(NETLOG_EVT_OTA_OK, 0, 0);
        send_status_to(conn, "ota ok");
        vTaskDelay(pdMS_TO_TICKS(500));
        esp_restart();
        return;
    }
    if (s_xfer.received != s_xfer.declared) {
        transfer_clear_locked();
        send_status_to(conn, "commit error length mismatch");
        return;
    }
    const transfer_kind_t kind = s_xfer.kind;
    char *buf = s_xfer.buf;
    const size_t len = s_xfer.received;
    s_xfer.buf = NULL;
    transfer_clear_locked();
    const commit_job_t job = { .kind = kind, .buf = buf, .len = len,
                               .conn = conn, .lease = s_links[conn].lease };
    if (xQueueSend(s_commit_q, &job, 0) != pdTRUE) {
        send_status_to(conn, "commit error busy");
        mbedtls_platform_zeroize(buf, len);
        heap_caps_free((void *)buf);
        return;
    }
}

/* Runs under the lease lock. Teardown/revocation cannot substitute a new
 * owner between checking the saved lease and applying the staged mutation. */
static void commit_payload(commit_job_t job)
{
    if (job.kind == TRANSFER_LAYOUT) {
        ml_diag diag;
        ml_diag_reset(&diag);
        if (layout_store_apply(job.buf, job.len, &diag) != ESP_OK) {
            send_status_to(job.conn, "commit error %s", diag.count ? diag.msg[0] : "layout rejected");
            return;
        }
        /* Count this payload, not a concurrent LAN push's live layout. */
        ml_layout *parsed = heap_caps_malloc(sizeof(*parsed), MALLOC_CAP_SPIRAM);
        int count = 0;
        if (parsed) {
            ml_diag_reset(&diag);
            if (ml_layout_parse(job.buf, job.len, parsed, &diag)) count = parsed->count;
            heap_caps_free(parsed);
        }
        send_status_to(job.conn, "commit ok %d widgets", count);
        return;
    }
    char why[96];
    esp_err_t err;
    if (job.kind == TRANSFER_WIFI) {
        if (s_wifi_lease) { send_status_to(job.conn, "commit error Wi-Fi attempt busy"); return; }
        s_wifi_slot = job.conn;
        s_wifi_lease = job.lease;
        err = provision_apply_json(job.buf, job.len, why, sizeof(why));
        if (err != ESP_OK) s_wifi_lease = 0;
    }
    else if (job.kind == TRANSFER_DISPLAY) err = display_store_apply_mode_json(job.buf, job.len, why, sizeof(why));
    else err = mirror_config_apply_json(job.buf, job.len, why, sizeof(why));
    if (err == ESP_OK) send_status_to(job.conn, "commit ok");
    else send_status_to(job.conn, "commit error %s", why);
}

static void commit_task(void *arg)
{
    (void)arg;
    for (;;) {
        commit_job_t job;
        if (xQueueReceive(s_commit_q, &job, portMAX_DELAY) != pdTRUE) continue;
        lock();
        if (job.kind == TRANSFER_RESET) {
            /* Unlike ordinary queued commits, this is durable reset intent,
             * already accepted while its requesting owner was authenticated.
             * Boot replays it after power loss; never acknowledge a partial wipe. */
            if (owner_bonds_factory_pending()) {
                s_reset_ok = layout_store_clear() == ESP_OK && display_store_clear() == ESP_OK;
                if (s_reset_ok) {
                    s_reset_ok = wifi_forget() == ESP_OK &&
                                 mirror_config_factory_reset() == ESP_OK;
                }
                unlock();
                ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &s_reset_event);
                continue;
            }
        } else {
            if (live_lease(job.conn, job.lease)) commit_payload(job);
            mbedtls_platform_zeroize(job.buf, job.len);
            heap_caps_free(job.buf);
        }
        unlock();
    }
}

static void cmd_abort(uint16_t conn)
{
    /* Only the owner may abort. A link with nothing open still gets "abort
     * ok": there is no one else's transfer for it to have disturbed. */
    if (transfer_open_locked() && s_xfer.conn != conn) {
        send_status_to(conn, "abort error busy");
        return;
    }
    const bool firmware = s_xfer.kind == TRANSFER_FIRMWARE ||
                          (!transfer_open_locked() && s_ota_owner == conn && ota_session_active());
    transfer_clear_locked();
    if (firmware) { ota_session_abort(); s_ota_owner = -1; }
    send_status_to(conn, "abort ok");
}

static void cmd_get_ota(uint16_t conn)
{
    const size_t total = s_ota_owner == conn ? ota_session_total() : 0;
    send_status_to(conn, "ota %u %u %s", (unsigned)(total ? ota_session_written() : 0),
                         (unsigned)total, total == 0 ? "idle" : "active");
}

/* The scarce pool's figures - the same four the boot and 30 s console lines
 * carry - so the pool can be watched remotely. Internal SRAM is where this
 * board runs out of contiguous room (docs/ota_sram_fragmentation.md), and
 * until now the only way to read it was a serial cable. */
static void cmd_get_memory(uint16_t conn)
{
    send_status_to(conn, "memory %u %u %u %u",
                         (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                         (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL),
                         (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_DMA),
                         (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM));
}

static void cmd_get_brightness(uint16_t conn)
{
    send_status_to(conn, "brightness %u %s", panel_get_brightness(),
                         mirror_config_brightness() >= 0 ? "manual" : "auto");
}

static void cmd_get_latency(uint16_t conn)
{
    struct ble_gap_conn_desc desc;
    uint32_t conn_itvl_ms = 0;
    if (ble_gap_conn_find(s_links[conn].handle, &desc) == 0) {
        /* conn_itvl is in 1.25 ms units. */
        conn_itvl_ms = (uint32_t)desc.conn_itvl * 5u / 4u;
    }
    /* input_to_render is the render task's measured input-to-pixel delta;
     * conn_itvl_ms is the negotiated radio interval. Both are diagnostics
     * for the phone's latency readout. */
    send_status_to(conn, "latency %lu %lu",
                         (unsigned long)game_runner_input_to_render_us(),
                         (unsigned long)conn_itvl_ms);
}

static void cmd_set_brightness(uint16_t conn, const char *arg)
{
    if (strcmp(arg, "auto") == 0) {
        mirror_config_clear_brightness();
        /* Re-apply the layout's brightness, which the override had hidden. */
        static ml_layout layout;
        layout_store_snapshot(&layout);
        panel_set_brightness(layout.brightness);
        send_status_to(conn, "brightness ok auto");
        return;
    }

    int n;
    if (sscanf(arg, "%d", &n) != 1) {
        send_status_to(conn, "brightness error not a number");
        return;
    }
    if (n < 0 || n > 255) {
        send_status_to(conn, "brightness error out of range");
        return;
    }

    /* Persist as an override through the config module, which validates and
     * applies the panel change atomically. */
    char err[96];
    char json[32];
    snprintf(json, sizeof(json), "{\"brightness\":%d}", n);
    if (mirror_config_apply_json(json, strlen(json), err, sizeof(err)) != ESP_OK) {
        send_status_to(conn, "brightness error %s", err);
        return;
    }
    send_status_to(conn, "brightness ok %u", panel_get_brightness());
}

static void cmd_reboot(uint16_t conn)
{
    send_status_to(conn, "reboot ok");
    /* The notification is queued by the stack; a short delay on the host
     * task lets it go out before the chip restarts, so the phone sees the
     * status line instead of a hung request. */
    vTaskDelay(pdMS_TO_TICKS(300));
    esp_restart();
}

static void queue_factory_wipe(void)
{
    const commit_job_t job = { .kind = TRANSFER_RESET };
    /* Existing payload jobs lost permission when the journal was committed.
     * They may be discarded to guarantee room for the irreversible reset. */
    commit_job_t stale;
    while (xQueueReceive(s_commit_q, &stale, 0) == pdTRUE) {
        if (stale.buf) {
            mbedtls_platform_zeroize(stale.buf, stale.len);
            heap_caps_free(stale.buf);
        }
    }
    xQueueSend(s_commit_q, &job, portMAX_DELAY);
}

static void report_factory_wipe(bool ok)
{
    /* Only the fixed result, even if the journal itself failed. Check the
     * retained immutable bond, real cipher and ORIGINAL lease. No cached
     * value, private payload or communication with a new session. */
    owner_link_t *l = &s_links[s_reset_slot];
    struct ble_gap_conn_desc d;
    if (s_reset_lease && l->lease == s_reset_lease && l->subscribed &&
        ble_gap_conn_find(l->handle, &d) == 0 && owner_bonds_reset_recipient(&d) == s_reset_slot) {
        const char *line = ok ? "factory reset ok" : "factory reset error storage";
        struct os_mbuf *om = ble_hs_mbuf_from_flat(line, strlen(line));
        if (om) ble_gatts_notify_custom(l->handle, s_status_handle, om);
    }
    s_reset_lease = 0;
}

static void revoke(bool factory)
{
    owner_panel_show(OWNER_SCREEN_RESET, 0, INT64_MAX);
    transfer_clear_locked();
    if (s_ota_owner >= 0 && ota_session_active()) ota_session_abort();
    s_ota_owner = -1;
    for (int i = 0; i < MAX_CONNS; i++) {
        if (s_links[i].active) {
            game_runner_request_link_lost(i);
            s_game_draining |= 1u << i;
        }
        s_links[i].active = false;
        s_links[i].status_len = 0;
    }
    if (owner_bonds_revoke(factory) != ESP_OK) {
        /* Neither an error nor a half-complete transaction is success. Keep
         * both transports locked; another 10 s release can retry. */
        if (factory) report_factory_wipe(false);
        owner_panel_show(OWNER_SCREEN_ERROR, 0, INT64_MAX);
        return;
    }
    if (owner_bonds_factory_pending()) queue_factory_wipe();
    else esp_restart();
}

static void cmd_factory_reset(uint16_t conn)
{
    s_reset_slot = conn;
    s_reset_lease = s_links[conn].lease;
    revoke(true);
}

static void finish_factory_wipe(struct ble_npl_event *event)
{
    (void)event;
    lock();
    if (s_reset_ok) s_reset_ok = owner_bonds_factory_finished() == ESP_OK;
    report_factory_wipe(s_reset_ok);
    if (s_reset_ok) {
        vTaskDelay(pdMS_TO_TICKS(300));
        esp_restart();
    }
    owner_panel_show(OWNER_SCREEN_ERROR, 0, INT64_MAX);
    unlock();
}

static void cmd_get_wifi(uint16_t conn)
{
    char esc_ssid[96];
    json_escape(esc_ssid, sizeof(esc_ssid), provision_saved_ssid());
    send_status_to(conn, "wifi {\"saved\":%s,\"ssid\":\"%s\",\"ip\":\"%s\","
                         "\"connected\":%s}",
                         provision_has_creds() ? "true" : "false",
                         esc_ssid, wifi_ip(),
                         wifi_is_connected() ? "true" : "false");
}

static void cmd_wifi_scan(uint16_t conn)
{
    if (s_scan_lease) { send_status_to(conn, "wifi-scan error busy"); return; }
    s_scan_slot = conn;
    s_scan_lease = s_links[conn].lease;
    if (provision_scan_start() != ESP_OK) {
        s_scan_lease = 0;
        send_status_to(conn, "wifi-scan error could not start");
        return;
    }
    send_status_to(conn, "wifi-scan start");
}

static void cmd_wifi_forget(uint16_t conn)
{
    if (s_wifi_lease) { send_status_to(conn, "wifi forget error busy"); return; }
    if (provision_forget() != ESP_OK) {
        send_status_to(conn, "wifi forget error");
        return;
    }
    send_status_to(conn, "wifi forget ok");
}

/* One reserved scan, one host event. Don't queue two dozen private SSIDs
 * or lose the terminal reply behind unrelated asynchronous game messages. */
static void deliver_wifi_scan(struct ble_npl_event *event)
{
    (void)event;
    lock();
    const uint16_t conn = s_scan_slot;
    const uint64_t lease = s_scan_lease;
    s_scan_lease = 0;
    if (!live_lease(conn, lease)) { unlock(); return; }

    /* PSRAM, not internal RAM: the DMA-capable internal pool is what the BT
     * controller and panel DMA both need, and this buffer is only used
     * transiently by this scan. */
    provision_scan_result_t *results = heap_caps_malloc(
        24 * sizeof(provision_scan_result_t), MALLOC_CAP_SPIRAM);
    if (results == NULL) {
        send_status_to(conn, "wifi-scan done 0");
        unlock();
        return;
    }
    const int n = provision_scan_results(results, 24);
    for (int i = 0; i < n; i++) {
        char esc[96];
        json_escape(esc, sizeof(esc), results[i].ssid);
        send_status_to(conn, "wifi-net {\"ssid\":\"%s\",\"rssi\":%d,"
                             "\"open\":%s,\"auth\":\"%s\"}",
                             esc, results[i].rssi,
                             results[i].security == PROVISION_SEC_OPEN
                                 ? "true" : "false",
                             provision_security_name(results[i].security));
    }
    /* The terminator the app waits for: without it WifiSetupForm.scanWifi
     * collects the wifi-net lines and then times out after 15 s, and the
     * owner sees an empty network list for a scan that actually succeeded. */
    send_status_to(conn, "wifi-scan done %d", n);
    heap_caps_free(results);
    unlock();
}

static void ble_wifi_scan_done_cb(void)
{
    if (xTaskGetCurrentTaskHandle() == s_host_task) deliver_wifi_scan(NULL);
    else ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &s_scan_event);
}

static void ble_wifi_result_cb(bool connected, const char *arg)
{
    lock();
    const uint16_t slot = s_wifi_slot;
    const uint64_t lease = s_wifi_lease;
    s_wifi_lease = 0;
    if (live_lease(slot, lease))
        send_status_to(slot, connected ? "wifi connect ok %s" : "wifi connect error %s", arg);
    unlock();
}

/* Parse and run one command line. Commands are the ASCII protocol described
 * at the top of the file. */
static void handle_cmd(uint16_t conn, char *line)
{
    if ((s_game_draining & (1u << conn)) && !strncmp(line, "game ", 5)) {
        send_status_to(conn, "game error busy");
        return;
    }
    if (strcmp(line, "ping") == 0) {
        cmd_ping(conn);
    } else if (strcmp(line, "get config") == 0) {
        cmd_get_config(conn);
    } else if (strcmp(line, "get device") == 0) {
        cmd_get_device(conn);
    } else if (strcmp(line, "get ota") == 0) {
        cmd_get_ota(conn);
    } else if (strcmp(line, "get memory") == 0) {
        cmd_get_memory(conn);
    } else if (strcmp(line, "get brightness") == 0) {
        cmd_get_brightness(conn);
    } else if (strcmp(line, "get wifi") == 0) {
        cmd_get_wifi(conn);
    } else if (strcmp(line, "wifi scan") == 0) {
        cmd_wifi_scan(conn);
    } else if (strcmp(line, "wifi forget") == 0) {
        cmd_wifi_forget(conn);
    } else if (strcmp(line, "get latency") == 0) {
        cmd_get_latency(conn);
    } else if (strncmp(line, "set brightness ", 15) == 0) {
        cmd_set_brightness(conn, line + 15);
    } else if (strcmp(line, "reboot") == 0) {
        cmd_reboot(conn);
    } else if (strcmp(line, "factory reset") == 0) {
        cmd_factory_reset(conn);
    } else if (strncmp(line, "begin ", 6) == 0) {
        cmd_begin(conn, line + 6);
    } else if (strcmp(line, "commit") == 0) {
        cmd_commit(conn);
    } else if (strcmp(line, "abort") == 0) {
        cmd_abort(conn);
    } else if (strcmp(line, "game list") == 0) {
        /* Answered synchronously: the registry is static and the render task
         * is not involved. Format "games <id>[,<id>...]", empty list
         * "games". Ids are short (see ml_game_vt.id), and the loop below
         * truncates rather than overrun, so this is deliberately its own size
         * and not MAX_STATUS_LEN: it is a stack array on the NimBLE host
         * task, whose stack is 4 KB shared with the whole host. */
        char buf[256];
        int n = snprintf(buf, sizeof(buf), "games");
        for (int i = 0; i < ml_fw_game_count(); i++) {
            const ml_game_vt *g = ml_fw_game_at(i);
            if (g == NULL) break;
            const int need = snprintf(NULL, 0, "%s%s", i == 0 ? " " : ",",
                                      g->id);
            if (n + need >= (int)sizeof(buf)) break;
            n += snprintf(buf + n, sizeof(buf) - (size_t)n, "%s%s",
                          i == 0 ? " " : ",", g->id);
        }
        send_status_to(conn, "%s", buf);
    } else if (strncmp(line, "game start ", 11) == 0) {
        /* Queued, not run here: opening a session allocates and must not run
         * on the NimBLE host task. The render task answers "game ok ..." or
         * "game error ..."; queue saturation is answered by the request. The
         * whole argument (id, plus the optional player count) is passed
         * through as written. */
        game_runner_request_start(line + 11, conn);
    } else if (strcmp(line, "game join") == 0) {
        /* Take the free seat in the round the other phone started; the
         * render task answers "game joined ..." or "game error ...". */
        game_runner_request_join(conn);
    } else if (strcmp(line, "game session") == 0) {
        /* Ask what round is live and which seat this link holds; the render
         * task answers "game session ..." or "game error ...". */
        game_runner_request_session(conn);
    } else if (strcmp(line, "game stop") == 0) {
        /* Queued like start; the render task answers "game stopped" or
         * "game error no game". */
        game_runner_request_stop(conn);
    } else if (strcmp(line, "game pause") == 0) {
        /* Queued like start; the render task freezes the round and answers
         * "game paused", or "game error no game" when none is live. */
        game_runner_request_pause(conn);
    } else if (strcmp(line, "game resume") == 0) {
        /* Queued like start; the render task answers "game resumed", "game
         * error no game", or "game error game over" for a finished round. */
        game_runner_request_resume(conn);
    } else {
        send_status_to(conn, "unknown command");
    }
}

/* --------------------------------------------------------- GATT svc */
static int cmd_write_cb(uint16_t conn_handle, uint16_t attr_handle,
                        struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    (void)attr_handle; (void)arg;
    const uint16_t len = OS_MBUF_PKTLEN(ctxt->om);
    if (len == 0) return 0;
    char line[MAX_CMD_LEN + 1];
    if (len > MAX_CMD_LEN) {
        send_status_to(conn_handle, "cmd too long");
        return 0;
    }
    os_mbuf_copydata(ctxt->om, 0, len, line);
    line[len] = '\0';
    handle_cmd(conn_handle, line);
    return 0;
}

static int data_write_cb(uint16_t conn_handle, uint16_t attr_handle,
                         struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    (void)attr_handle; (void)arg;
    const uint16_t len = OS_MBUF_PKTLEN(ctxt->om);
    if (len == 0) return 0;
    if (!transfer_open_locked() || s_xfer.conn != conn_handle) return BLE_ATT_ERR_WRITE_NOT_PERMITTED;
    if (len > s_xfer.declared - s_xfer.received) return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
    if (s_xfer.kind == TRANSFER_FIRMWARE) {
        uint8_t chunk[512];
        if (len > sizeof(chunk) || os_mbuf_copydata(ctxt->om, 0, len, chunk))
            return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
        if (ota_session_append(chunk, len) != ESP_OK) {
            send_status_to(conn_handle, "ota error write");
            return BLE_ATT_ERR_INSUFFICIENT_RES;
        }
    } else if (os_mbuf_copydata(ctxt->om, 0, len, s_xfer.buf + s_xfer.received)) {
        return BLE_ATT_ERR_INVALID_ATTR_VALUE_LEN;
    }
    s_xfer.received += len;
    return 0;
}

static int status_read_cb(uint16_t conn_handle, uint16_t attr_handle,
                          struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    (void)attr_handle; (void)arg;
    if (ctxt->op != BLE_GATT_ACCESS_OP_READ_CHR) return BLE_ATT_ERR_READ_NOT_PERMITTED;
    const owner_link_t *l = &s_links[conn_handle];
    return os_mbuf_append(ctxt->om, l->status, l->status_len) ? BLE_ATT_ERR_INSUFFICIENT_RES : 0;
}

/*
 * game_in: one write carrying the phone's full input state, little-endian.
 * byte 0 is the control count (1..16, 0 = all released), then per control
 * u8 code + i16 value. A button's value is 0/1; an axis's is -32768..32767.
 * The type is resolved from the running game (game_runner_control_type)
 * rather than trusted from a byte on the wire. Max packet 49 bytes. Any
 * other shape is a protocol violation and is dropped, matching the Dart
 * writer in mirror_ble_game.dart. The whole frame then goes to the runner in
 * one call, with the writing link: the runner resolves that link's seat and
 * stamps the frame's player, so a phone cannot claim another player's paddle.
 * It is validated against the running game's control list there, and only an
 * accepted frame counts as the controller still being there.
 */
static int game_in_write_cb(uint16_t conn_handle, uint16_t attr_handle,
                            struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    (void)attr_handle; (void)arg;
    if (s_game_draining & (1u << conn_handle)) return BLE_ATT_ERR_WRITE_NOT_PERMITTED;

    const uint16_t len = OS_MBUF_PKTLEN(ctxt->om);
    if (len < 1) return 0;

    /*
     * Bound the copy before making it. len is whatever the peer chose, and the
     * ATT MTU allows far more than one input frame, so a larger write would
     * spill past this buffer and into the host task's stack. The control-count
     * check below can only run once the bytes are in hand, so the size of the
     * box has to be checked first.
     */
    uint8_t p[1 + 3 * 16];
    if (len > sizeof(p)) {
        ESP_LOGW(TAG, "game input: %u bytes, over the %u-byte frame, dropped",
                 (unsigned)len, (unsigned)sizeof(p));
        return 0;
    }
    os_mbuf_copydata(ctxt->om, 0, len, p);

    const uint8_t count = p[0];
    if (count > 16 || len != 1 + 3 * (uint16_t)count) {
        ESP_LOGW(TAG, "game input: protocol violation (%u controls, %u bytes)",
                 (unsigned)count, (unsigned)len);
        return 0;
    }

    /* Static, not stack: this is one frame's worth of events and the host task
     * has a small stack (see the file header). Only the host task runs a GATT
     * write callback, so there is no second writer. */
    static ml_input_event events[16];

    for (uint8_t i = 0; i < count; i++) {
        const uint16_t code = p[1 + 3 * i];
        const int16_t raw =
            (int16_t)(p[2 + 3 * i] | ((int16_t)p[3 + 3 * i] << 8));
        const ml_input_type type = game_runner_control_type(code);
        const int16_t value = (type == ML_INPUT_AXIS) ? raw : (raw ? 1 : 0);
        /* seq/tick left 0: the runtime stamps the host tick and games never
         * read seq. player_id is left 0 as well: the runner stamps the seat
         * that owns this link. */
        events[i] = (ml_input_event){
            .seq = 0,
            .code = code,
            .value = value,
            .tick = 0,
            .type = type,
        };
    }
    /* Best effort by design: a frame the runner rejects (no session, a code
     * from another game's table, a link with no seat) or a saturated queue
     * drops this packet, and the phone's next heartbeat carries the same
     * held state again. */
    (void)game_runner_request_input_frame(conn_handle, events, count);
    return 0;
}

static int owner_read(uint16_t slot, struct ble_gatt_access_ctxt *ctxt)
{
    char pin[65], token[65], json[180];
    uint32_t check;
    owner_link_t *l = &s_links[slot];
    int rc = BLE_ATT_ERR_INSUFFICIENT_AUTHOR;
    if (ctxt->op == BLE_GATT_ACCESS_OP_READ_CHR && owner_identity_material(pin, token, &check) &&
        (owner_bonds_check(l->handle, check) || !l->fresh)) {
        const int n = snprintf(json, sizeof(json), "{\"id\":\"%s\",\"pin\":\"%s\",\"token\":\"%s\"}",
                               mirror_config_device_id(), pin, token);
        if (n > 0 && n < (int)sizeof(json) && os_mbuf_append(ctxt->om, json, n) == 0) {
            l->read_owner = true;
            l->fresh = false;
            rc = 0;
        } else rc = BLE_ATT_ERR_INSUFFICIENT_RES;
    }
    mbedtls_platform_zeroize(token, sizeof(token));
    mbedtls_platform_zeroize(json, sizeof(json));
    return rc;
}

/* Value callbacks receive a durable owner slot, NEVER the raw controller
 * handle. This gate runs before parsing, copying, game input or flash writes. */
static int secure_access(uint16_t handle, uint16_t attr, struct ble_gatt_access_ctxt *ctxt, void *arg)
{
    const ble_uuid_t *uuid = ctxt->chr->uuid;
    const bool owner = ble_uuid_cmp(uuid, &s_chr_owner.u) == 0;
    lock();
    const int slot = access_slot(handle, !owner);
    int rc = BLE_ATT_ERR_INSUFFICIENT_AUTHOR;
    if (slot >= 0) {
        if (owner) rc = owner_read(slot, ctxt);
        else {
            s_links[slot].active = true;
            if (!ble_uuid_cmp(uuid, &s_chr_cmd.u)) rc = cmd_write_cb(slot, attr, ctxt, arg);
            else if (!ble_uuid_cmp(uuid, &s_chr_data.u)) rc = data_write_cb(slot, attr, ctxt, arg);
            else if (!ble_uuid_cmp(uuid, &s_chr_game_in.u)) rc = game_in_write_cb(slot, attr, ctxt, arg);
            else if (!ble_uuid_cmp(uuid, &s_chr_status.u)) rc = status_read_cb(slot, attr, ctxt, arg);
        }
    }
    unlock();
    return rc;
}

#define OWNER_READ (BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_READ_ENC | BLE_GATT_CHR_F_READ_AUTHEN)
#define OWNER_WRITE (BLE_GATT_CHR_F_WRITE_ENC | BLE_GATT_CHR_F_WRITE_AUTHEN)

static const struct ble_gatt_svc_def s_gatt_svcs[] = {
    {
        .type = BLE_GATT_SVC_TYPE_PRIMARY,
        .uuid = &s_svc_uuid.u,
        .characteristics = (struct ble_gatt_chr_def[]){
            {
                .uuid = &s_chr_cmd.u,
                .access_cb = secure_access, .min_key_size = 16,
                .flags = BLE_GATT_CHR_F_WRITE | OWNER_WRITE,
            },
            {
                .uuid = &s_chr_data.u,
                .access_cb = secure_access, .min_key_size = 16,
                /* Both forms: the staged pushes need the acknowledgement, while
                 * the OTA stream cannot afford one round trip per chunk (the
                 * mirror's flash writes freeze its cache, so a with-response
                 * write waits several connection intervals). */
                .flags = BLE_GATT_CHR_F_WRITE | BLE_GATT_CHR_F_WRITE_NO_RSP | OWNER_WRITE,
            },
            {
                .uuid = &s_chr_game_in.u,
                .access_cb = secure_access, .min_key_size = 16,
                .flags = BLE_GATT_CHR_F_WRITE_NO_RSP | OWNER_WRITE,
            },
            {
                .uuid = &s_chr_status.u,
                .access_cb = secure_access, .min_key_size = 16,
                .flags = OWNER_READ | BLE_GATT_CHR_F_NOTIFY |
                         BLE_GATT_CHR_F_NOTIFY_INDICATE_ENC | BLE_GATT_CHR_F_NOTIFY_INDICATE_AUTHEN,
                .val_handle = &s_status_handle,
            },
            {
                .uuid = &s_chr_owner.u, .access_cb = secure_access, .min_key_size = 16,
                .flags = OWNER_READ,
            },
            { 0 },
        },
    },
    { 0 },
};

static void on_gatts_register(struct ble_gatt_register_ctxt *ctxt, void *arg)
{
    (void)arg;
    if (ctxt->op == BLE_GATT_REGISTER_OP_CHR &&
        ble_uuid_cmp(ctxt->chr.chr_def->uuid, &s_chr_status.u) == 0) {
        s_status_handle = ctxt->chr.val_handle;
    }
}

/* -------------------------------------------------------------- gap */

static void advertise(void)
{
    int rc;
    if (ble_gap_adv_active() || (s_radio[0].used && s_radio[1].used)) return;

    struct ble_hs_adv_fields fields = {0};
    fields.flags = BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP;

    /* The public identifier plus the 128-bit service UUID (18 bytes)
     * overflows the 31-byte advertising payload, so the name rides in the
     * advertising packet and the UUID in the scan response. Phones combine
     * both during discovery, which is all the app's scan filter needs. */
    fields.name = (const uint8_t *)s_dev_name;
    fields.name_len = (uint8_t)strlen(s_dev_name);
    fields.name_is_complete = 1;

    rc = ble_gap_adv_set_fields(&fields);
    if (rc != 0) {
        ESP_LOGE(TAG, "adv fields failed: %d", rc);
        return;
    }

    struct ble_hs_adv_fields rsp = {0};
    rsp.uuids128 = &s_svc_uuid;
    rsp.num_uuids128 = 1;
    rsp.uuids128_is_complete = 1;

    rc = ble_gap_adv_rsp_set_fields(&rsp);
    if (rc != 0) {
        ESP_LOGE(TAG, "scan response fields failed: %d", rc);
        return;
    }

    struct ble_gap_adv_params adv_params = {
        .conn_mode = BLE_GAP_CONN_MODE_UND,
        .disc_mode = BLE_GAP_DISC_MODE_GEN,
    };

    rc = ble_gap_adv_start(s_adv_addr_type, NULL, BLE_HS_FOREVER,
                           &adv_params, gap_event_cb, NULL);
    if (rc != 0 && rc != BLE_HS_EALREADY) {
        ESP_LOGE(TAG, "advertising failed: %d", rc);
    }
}

/*
 * Ask the phone's central for a fast connection interval. The central owns
 * the final decision, but Android honours a peripheral's parameter update,
 * and the app also requests ConnectionPriority.high, so both ends agree on a
 * short interval. Without this a game input packet waits up to one whole
 * interval (30-50 ms at Android's balanced default) before the radio sends
 * it. The mirror is mains-powered and the phone only connects when actively
 * controlling, so the higher radio duty is a fair trade.
 */
static void request_fast_conn_params(uint16_t conn_handle)
{
    struct ble_gap_upd_params params = {
        .itvl_min = 6,               /* 7.5 ms */
        .itvl_max = 12,              /* 15 ms */
        .latency = 0,
        .supervision_timeout = 200,  /* 2 s, in 10 ms units */
        .min_ce_len = 0,
        .max_ce_len = 0,
    };
    const int rc = ble_gap_update_params(conn_handle, &params);
    if (rc != 0) {
        ESP_LOGW(TAG, "connection param update request failed: %d", rc);
    }
}


static void drop_link(uint16_t handle)
{
    owner_bonds_disconnect(handle);
    for (int i = 0; i < MAX_CONNS; i++) {
        if (!s_links[i].lease || s_links[i].handle != handle) continue;
        if (transfer_open_locked() && s_xfer.conn == i) transfer_clear_locked();
        game_runner_request_link_lost(i);
        s_game_draining |= 1u << i;
        mbedtls_platform_zeroize(&s_links[i], sizeof(s_links[i]));
    }
}

static void reject_radio(radio_link_t *r)
{
    r->refused = true;
    drop_link(r->handle);
    ble_gap_terminate(r->handle, BLE_ERR_REM_USER_CONN_TERM);
}

static void auth_deadlines(void)
{
    const int64_t now = esp_timer_get_time();
    int64_t next = INT64_MAX;
    for (int i = 0; i < MAX_CONNS; i++) {
        radio_link_t *r = &s_radio[i];
        if (!r->used || r->refused || !r->deadline) continue;
        if (r->deadline <= now) reject_radio(r);
        else if (r->deadline < next) next = r->deadline;
    }
    if (next == INT64_MAX) return;
    const uint32_t ms = (uint32_t)((next - now + 999) / 1000);
    if (ble_npl_callout_reset(&s_auth_timeout, ble_npl_time_ms_to_ticks32(ms)) != BLE_NPL_OK) {
        for (int i = 0; i < MAX_CONNS; i++)
            if (s_radio[i].used && !s_radio[i].refused && s_radio[i].deadline) reject_radio(&s_radio[i]);
    }
}

static void timeout_radio(struct ble_npl_event *event)
{
    (void)event;
    lock();
    auth_deadlines();
    unlock();
}

static int gap_event_cb(struct ble_gap_event *event, void *arg)
{
    (void)arg;
    struct ble_gap_conn_desc d;
    uint16_t h;
    radio_link_t *r;
    lock();
    switch (event->type) {
    case BLE_GAP_EVENT_CONNECT:
        if (!event->connect.status) {
            h = event->connect.conn_handle;
            for (int i = 0; i < MAX_CONNS; i++) {
                if (s_radio[i].used) continue;
                r = &s_radio[i];
                *r = (radio_link_t){ .used = true, .handle = h, .restore_slot = -1 };
                if (!ble_gap_conn_find(h, &d))
                    r->deadline = owner_bonds_admit(&d.peer_id_addr, &r->restore_slot);
                r->refused = !r->deadline;
                if (!r->refused) request_fast_conn_params(h); /* never start SMP on discovery */
                break;
            }
            r = radio_link(h);
            if (!r || r->refused) ble_gap_terminate(h, BLE_ERR_REM_USER_CONN_TERM);
            else auth_deadlines();
        }
        advertise();
        break;
    case BLE_GAP_EVENT_PASSKEY_ACTION:
        h = event->passkey.conn_handle;
        r = radio_link(h);
        if (!r || r->refused || r->pairing || esp_timer_get_time() >= r->deadline ||
            !owner_bonds_passkey(h, event->passkey.params.action)) {
            if (r) r->refused = true;
            drop_link(h);
            ble_gap_terminate(h, BLE_ERR_REM_USER_CONN_TERM);
        } else r->pairing = true;
        break;
    case BLE_GAP_EVENT_PARING_COMPLETE: /* IDF's event name */
        owner_bonds_pairing_complete(event->pairing_complete.conn_handle, event->pairing_complete.status);
        break;
    case BLE_GAP_EVENT_ENC_CHANGE: {
        h = event->enc_change.conn_handle;
        int i = -1;
        r = radio_link(h);
        if (r && !r->refused && (!r->deadline || esp_timer_get_time() < r->deadline) &&
            !event->enc_change.status && ble_gap_conn_find(h, &d) == 0) {
            if (r->pairing) i = owner_bonds_enroll(&d);
            else if (r->restore_slot >= 0 && owner_bonds_live(&d) == r->restore_slot) i = r->restore_slot;
        }
        if (i < 0 || (s_links[i].lease && s_links[i].handle != h)) {
            if (r) r->refused = true;
            drop_link(h);
            ble_gap_terminate(h, BLE_ERR_REM_USER_CONN_TERM);
        } else if (!s_links[i].lease) {
            s_links[i] = (owner_link_t){ .handle = h, .lease = ++s_next_lease, .fresh = r->pairing };
            r->pairing = false;
            r->restore_slot = i;
            r->deadline = 0;
        }
        advertise(); /* key distribution can preempt advertising to update the resolving list */
        break;
    }
    case BLE_GAP_EVENT_REPEAT_PAIRING:
        h = event->repeat_pairing.conn_handle;
        r = radio_link(h);
        if (r) r->refused = true;
        drop_link(h);
        ble_gap_terminate(h, BLE_ERR_REM_USER_CONN_TERM);
        unlock();
        return BLE_GAP_REPEAT_PAIRING_IGNORE;
    case BLE_GAP_EVENT_SUBSCRIBE:
        if (event->subscribe.attr_handle == s_status_handle) {
            int i = access_slot(event->subscribe.conn_handle, false);
            if (i >= 0) s_links[i].subscribed = event->subscribe.cur_notify;
        }
        break;
    case BLE_GAP_EVENT_DISCONNECT:
        drop_link(event->disconnect.conn.conn_handle);
        r = radio_link(event->disconnect.conn.conn_handle);
        if (r) *r = (radio_link_t){0};
        advertise();
        break;
    case BLE_GAP_EVENT_ADV_COMPLETE:
        advertise();
        break;
    default: break;
    }
    unlock();
    return 0;
}

static void physical_host(struct ble_npl_event *ev)
{
    (void)ev;
    portENTER_CRITICAL(&s_button_mux);
    owner_action_t action = s_button_action;
    int64_t released_at = s_button_at;
    s_button_action = OWNER_NO_ACTION;
    portEXIT_CRITICAL(&s_button_mux);
    lock();
    if (action == OWNER_REVOKE) revoke(false);
    else if (action == OWNER_PAIR) owner_bonds_window(released_at);
    unlock();
}

static void physical_release(owner_action_t action, int64_t released_at)
{
    portENTER_CRITICAL(&s_button_mux);
    if (s_button_action != OWNER_REVOKE) {
        s_button_action = action;
        s_button_at = released_at;
    }
    portEXIT_CRITICAL(&s_button_mux);
    ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &s_physical_event);
}

static void on_sync(void)
{
    int rc = ble_hs_util_ensure_addr(0);
    if (rc != 0) {
        ESP_LOGE(TAG, "could not ensure an identity address: %d", rc);
        return;
    }
    rc = ble_hs_id_infer_auto(0, &s_adv_addr_type);
    if (rc != 0) {
        ESP_LOGE(TAG, "could not infer the address type: %d", rc);
        return;
    }
    advertise();
}

static void on_reset(int reason)
{
    lock();
    for (int i = 0; i < MAX_CONNS; i++) if (s_links[i].lease) drop_link(s_links[i].handle);
    memset(s_radio, 0, sizeof(s_radio));
    ble_npl_callout_stop(&s_auth_timeout);
    owner_bonds_close_window();
    unlock();
    ESP_LOGW(TAG, "NimBLE reset, reason %d", reason);
}

static void host_task(void *param)
{
    (void)param;
    s_host_task = xTaskGetCurrentTaskHandle();
    /* Runs until nimble_port_stop(), which nothing in this build calls. */
    nimble_port_run();
    nimble_port_freertos_deinit();
}

/* entry */

esp_err_t ble_commit_init(void)
{
    s_lock = xSemaphoreCreateRecursiveMutex();
    if (!s_lock) return ESP_ERR_NO_MEM;
    s_commit_q = xQueueCreate(COMMIT_Q_DEPTH, sizeof(commit_job_t));
    if (s_commit_q == NULL) {
        ESP_LOGE(TAG, "commit queue allocation failed");
        return ESP_ERR_NO_MEM;
    }

    /* The worker needs COMMIT_STACK_BYTES of contiguous internal RAM (its
     * stack, in bytes per ESP-IDF's xTaskCreate, must stay internal: the task
     * runs NVS/SPIFFS writes, performed with the flash cache disabled, and a
     * PSRAM-backed stack would be unreachable mid-write). That is only
     * available here, before the panel claims its DMA buffers. */
    return xTaskCreate(commit_task, "ble_commit", COMMIT_STACK_BYTES, NULL, 5, NULL) == pdPASS
               ? ESP_OK : ESP_ERR_NO_MEM;
}

esp_err_t ble_init(void)
{
    /* Off-host game, commit and Wi-Fi attempt replies. A whole scan is one
     * separate host event, not a queue full of per-network payloads. */
    s_status_q = xQueueCreateWithCaps(16, sizeof(status_msg_t), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (!s_status_q) return ESP_ERR_NO_MEM;

    /* Discovery is public. The owner's chosen display name belongs only in
     * the authenticated settings response, never in ADV or the GAP service. */
    snprintf(s_dev_name, sizeof(s_dev_name), "Mirror %s", mirror_config_device_id());

    /* BLE-only on the S3: release the memory the BR/EDR stack would claim. */
    esp_bt_controller_mem_release(ESP_BT_MODE_CLASSIC_BT);

    esp_err_t ret = nimble_port_init();
    if (ret != ESP_OK) {
        ESP_LOGE(TAG, "nimble_port_init failed: %s", esp_err_to_name(ret));
        return ret;
    }

    ble_hs_cfg.reset_cb = on_reset;
    ble_hs_cfg.sync_cb = on_sync;
    ble_hs_cfg.gatts_register_cb = on_gatts_register;
    owner_bonds_install();
    ble_npl_event_init(&s_status_event, flush_status, NULL);
    ble_npl_event_init(&s_scan_event, deliver_wifi_scan, NULL);
    ble_npl_event_init(&s_physical_event, physical_host, NULL);
    ble_npl_event_init(&s_reset_event, finish_factory_wipe, NULL);
    if (ble_npl_callout_init(&s_auth_timeout, nimble_port_get_dflt_eventq(), timeout_radio, NULL))
        return ESP_ERR_NO_MEM;

    ble_svc_gap_init();
    ble_svc_gatt_init();

    int rc = ble_gatts_count_cfg(s_gatt_svcs);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_gatts_count_cfg failed: %d", rc);
        return ESP_FAIL;
    }
    rc = ble_gatts_add_svcs(s_gatt_svcs);
    if (rc != 0) {
        ESP_LOGE(TAG, "ble_gatts_add_svcs failed: %d", rc);
        return ESP_FAIL;
    }

    rc = ble_svc_gap_device_name_set(s_dev_name);
    if (rc != 0) {
        ESP_LOGW(TAG, "device name set failed: %d", rc);
    }

    provision_set_scan_done_cb(ble_wifi_scan_done_cb);
    provision_set_wifi_result_cb(ble_wifi_result_cb);
    ret = owner_panel_init(physical_release);
    if (ret != ESP_OK) return ret;
    if (owner_bonds_factory_pending()) queue_factory_wipe();
    /* The host task is created by the ESP-IDF port at
     * configMAX_PRIORITIES - 4 with CONFIG_BT_NIMBLE_HOST_TASK_STACK_SIZE
     * bytes. */
    nimble_port_freertos_init(host_task);

    ESP_LOGI(TAG, "Bluetooth advertising started");
    return ESP_OK;
}
