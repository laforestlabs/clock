/* NimBLE calls the two security-store writes separately, ignores their return
 * values at pairing completion, and sets desc.bonded before persisting them.
 * Therefore stage BOTH directions and commit the authenticated SC bond as ONE
 * NVS item only at successful ENC_CHANGE. The same immutable table answers
 * future LTK/IRK lookups; an unapproved or half-written key is never served to
 * the stack. NimBLE retains its own local IRK and per-bond subscriptions. */
#include "owner_bonds.h"

#include <string.h>
#include "esp_random.h"
#include "esp_timer.h"
#include "host/ble_hs.h"
#include "host/ble_sm.h"
#include "host/ble_store.h"
#include "mbedtls/platform_util.h"
#include "mbedtls/sha256.h"
#include "net/owner_identity.h"
#include "nvs.h"
#include "owner_panel.h"
#include "sdkconfig.h"
#include "store/config/ble_store_config.h"

#if !CONFIG_BT_NIMBLE_SECURITY_ENABLE || !CONFIG_BT_NIMBLE_NVS_PERSIST || \
    !CONFIG_BT_NIMBLE_LL_CFG_FEAT_LE_ENCRYPTION || !CONFIG_BT_NIMBLE_SM_SC || \
    CONFIG_BT_NIMBLE_SM_SC_ONLY != 1 || CONFIG_BT_NIMBLE_SM_LVL != 4 || \
    CONFIG_BT_NIMBLE_SM_LEGACY || CONFIG_BT_NIMBLE_SM_SC_DEBUG_KEYS || \
    CONFIG_BT_NIMBLE_HANDLE_REPEAT_PAIRING_DELETION || CONFIG_BT_NIMBLE_MAX_BONDS != OWNER_LIMIT
#error "Owner BLE requires persistent authenticated SC-only bonds; no debug, legacy or eviction"
#endif
#if CONFIG_BT_NIMBLE_LOG_LEVEL_DEBUG || CONFIG_BT_HCI_LOG_DEBUG_EN || CONFIG_BLE_LOG_ENABLED
#error "Do not enable protocol/key dumps in owner firmware"
#endif
#if MYNEWT_VAL(BLE_HOST_BASED_PRIVACY)
#error "Owner bonds require the ESP32-S3 controller resolving list"
#endif

/* IDF's public config header omits its initializer (same declaration as the
 * pinned bleprph example). Install the app-owned security store AFTER it. */
void ble_store_config_init(void);

enum { BONDS_V1 = 1, NORMAL = 0, REVOKING = 1, FACTORY_WIPE = 2 };
typedef struct {
    uint8_t type, addr[6], ltk[16], irk_mask, irk[2][16];
} bond_t;
typedef struct {
    uint8_t version, count, intent, bearer_digest[32];
    bond_t owners[OWNER_LIMIT];
} record_t;

static nvs_handle_t s_nvs;
static record_t s_record;
static bool s_locked = true;
static owner_window_t s_window;
static uint16_t s_writer = BLE_HS_CONN_HANDLE_NONE;
static bond_t s_staged;
static unsigned s_sides;
static bool s_verified_exchange;
static const struct ble_store_value_sec *s_publishing_irk;

static esp_err_t save(const record_t *r)
{
    esp_err_t err = nvs_set_blob(s_nvs, "owners", r, sizeof(*r));
    if (err == ESP_OK) err = nvs_commit(s_nvs);
    return err;
}

static int known(const ble_addr_t *addr)
{
    for (int i = 0; i < s_record.count; i++) {
        const bond_t *b = &s_record.owners[i];
        if (addr->type == b->type && !memcmp(addr->val, b->addr, sizeof(b->addr))) return i;
    }
    return -1;
}

static bool strong(const struct ble_gap_conn_desc *d)
{
    return d->sec_state.encrypted && d->sec_state.authenticated &&
           d->sec_state.bonded && d->sec_state.key_size == 16;
}

static esp_err_t bearer_digest(uint8_t hash[32])
{
    char pin[65], token[65];
    uint32_t check;
    const bool ok = owner_identity_material(pin, token, &check) &&
                    mbedtls_sha256((uint8_t *)token, 64, hash, 0) == 0;
    mbedtls_platform_zeroize(token, sizeof(token));
    mbedtls_platform_zeroize(&check, sizeof(check));
    return ok ? ESP_OK : ESP_FAIL;
}

/* The IDF 5.5 NimBLE component owns this separate namespace. Wipe its local
 * IRK, CCCDs and privacy hints with the controller stopped, not user config. */
static esp_err_t forget_auxiliary(void)
{
    nvs_handle_t aux;
    esp_err_t err = nvs_open("nimble_bond", NVS_READWRITE, &aux);
    if (err == ESP_OK) {
        err = nvs_erase_all(aux);
        if (err == ESP_OK) err = nvs_commit(aux);
        nvs_close(aux);
    }
    return err;
}

esp_err_t owner_bonds_boot(void)
{
    s_locked = true;
    esp_err_t err = nvs_open("mirror_bonds", NVS_READWRITE, &s_nvs);
    if (err != ESP_OK) return err;
    size_t size = sizeof(s_record);
    err = nvs_get_blob(s_nvs, "owners", &s_record, &size);
    const bool first = err == ESP_ERR_NVS_NOT_FOUND;
    if (!first && err != ESP_OK) return err;
    if (!first && (size != sizeof(s_record) || s_record.version != BONDS_V1 ||
                   s_record.count > OWNER_LIMIT || s_record.intent > FACTORY_WIPE)) return ESP_FAIL;

    uint8_t hash[32];
    err = bearer_digest(hash);
    if (err != ESP_OK) return err;
    const bool changed = !first && memcmp(hash, s_record.bearer_digest, sizeof(hash)) != 0;
    if (first || changed || s_record.intent != NORMAL) {
        /* Fail closed even if power failed between journal, token rotation,
         * bond erasure, and the final commit. A rotation that succeeded when
         * the journal write failed also invalidates the old bond generation. */
        err = owner_identity_rotate_token();
        if (err != ESP_OK) return err;
        if ((err = forget_auxiliary()) != ESP_OK || (err = bearer_digest(hash)) != ESP_OK) return err;
        const bool factory = !first && s_record.intent == FACTORY_WIPE;
        memset(&s_record, 0, sizeof(s_record));
        s_record.version = BONDS_V1;
        s_record.intent = factory ? FACTORY_WIPE : NORMAL;
        memcpy(s_record.bearer_digest, hash, sizeof(hash));
        if ((err = save(&s_record)) != ESP_OK) return err;
    }
    s_locked = s_record.intent != NORMAL;
    return ESP_OK;
}

static void clear_stage(void)
{
    s_writer = BLE_HS_CONN_HANDLE_NONE;
    s_sides = 0;
    mbedtls_platform_zeroize(&s_staged, sizeof(s_staged));
}

void owner_bonds_close_window(void)
{
    clear_stage();
    s_window = (owner_window_t){0};
    s_verified_exchange = false;
    if (!s_locked) owner_panel_show(OWNER_SCREEN_OFF, 0, 0);
}

static bool is_sec(int type)
{
    return type == BLE_STORE_OBJ_TYPE_OUR_SEC || type == BLE_STORE_OBJ_TYPE_PEER_SEC;
}

static int store_read(int type, const union ble_store_key *key, union ble_store_value *out)
{
    if (type == BLE_STORE_OBJ_TYPE_PEER_ADDR || type == BLE_STORE_OBJ_TYPE_PEER_DEV_REC)
        return BLE_HS_ENOENT; /* No address aliases or parallel host key database. */
    if (!is_sec(type)) return ble_store_config_read(type, key, out);
    if (s_locked) return BLE_HS_ENOENT;
    const struct ble_store_key_sec *k = &key->sec;
    int i = ble_addr_cmp(&k->peer_addr, BLE_ADDR_ANY) == 0 ? k->idx :
            k->idx == 0 ? known(&k->peer_addr) : -1;
    if (i < 0 || i >= s_record.count) return BLE_HS_ENOENT;
    const bond_t *b = &s_record.owners[i];
    const unsigned side = type == BLE_STORE_OBJ_TYPE_PEER_SEC;
    struct ble_store_value_sec *v = &out->sec;
    memset(v, 0, sizeof(*v));
    v->peer_addr.type = b->type;
    memcpy(v->peer_addr.val, b->addr, sizeof(b->addr));
    v->bond_count = i + 1;
    v->key_size = sizeof(b->ltk);
    v->authenticated = v->sc = v->ltk_present = 1;
    memcpy(v->ltk, b->ltk, sizeof(b->ltk));
    if (b->irk_mask & (1u << side)) {
        v->irk_present = 1;
        memcpy(v->irk, b->irk[side], sizeof(v->irk));
    }
    return 0;
}

static int store_write(int type, const union ble_store_value *value)
{
    if (!is_sec(type)) {
        if (type == BLE_STORE_OBJ_TYPE_PEER_ADDR || type == BLE_STORE_OBJ_TYPE_PEER_DEV_REC)
            return BLE_HS_EAUTHEN;
        if (type == BLE_STORE_OBJ_TYPE_CCCD && (s_locked || known(&value->cccd.peer_addr) < 0)) return BLE_HS_EAUTHEN;
        if (type == BLE_STORE_OBJ_TYPE_CSFC && (s_locked || known(&value->csfc.peer_addr) < 0)) return BLE_HS_EAUTHEN;
        return ble_store_config_write(type, value);
    }
    const struct ble_store_value_sec *v = &value->sec;
    const unsigned side = type == BLE_STORE_OBJ_TYPE_PEER_SEC;
    if (side && v == s_publishing_irk) return 0;
    /* In particular, NEVER replace an approved LTK/IRK, even if a device
     * supplies that identity late under an unrelated over-the-air address. */
    if (s_locked || s_writer == BLE_HS_CONN_HANDLE_NONE ||
        !owner_window_matches(&s_window, esp_timer_get_time(), s_writer) ||
        s_record.count == OWNER_LIMIT || known(&v->peer_addr) >= 0 ||
        !v->ltk_present || !v->authenticated || !v->sc || v->key_size != 16 ||
        v->ediv || v->rand_num || v->csrk_present || (s_sides & (1u << side)) ||
        (v->peer_addr.type != BLE_ADDR_PUBLIC && !BLE_ADDR_IS_STATIC(&v->peer_addr)) ||
        !ble_addr_cmp(&v->peer_addr, BLE_ADDR_ANY)) return BLE_HS_EAUTHEN;
    if (s_sides == 0) {
        s_staged.type = v->peer_addr.type;
        memcpy(s_staged.addr, v->peer_addr.val, sizeof(s_staged.addr));
        memcpy(s_staged.ltk, v->ltk, sizeof(s_staged.ltk));
    } else if (s_staged.type != v->peer_addr.type ||
               memcmp(s_staged.addr, v->peer_addr.val, sizeof(s_staged.addr)) ||
               memcmp(s_staged.ltk, v->ltk, sizeof(s_staged.ltk))) return BLE_HS_EAUTHEN;
    if (v->irk_present) {
        s_staged.irk_mask |= 1u << side;
        memcpy(s_staged.irk[side], v->irk, sizeof(v->irk));
    }
    s_sides |= 1u << side;
    /* Returning success for PEER_SEC would publish its IRK to the controller
     * before ENC_CHANGE and the atomic NVS commit. Defer that side effect. */
    return side && v->irk_present ? BLE_HS_EDONE : 0;
}

static int store_delete(int type, const union ble_store_key *key)
{
    return is_sec(type) ? BLE_HS_EAUTHEN : ble_store_config_delete(type, key);
}

void owner_bonds_install(void)
{
    ble_store_config_init();
    ble_hs_cfg.store_read_cb = store_read;
    ble_hs_cfg.store_write_cb = store_write;
    ble_hs_cfg.store_delete_cb = store_delete;
    ble_hs_cfg.store_status_cb = NULL; /* full means refuse, not round-robin eviction */
    ble_hs_cfg.sm_io_cap = BLE_SM_IO_CAP_DISP_ONLY;
    ble_hs_cfg.sm_bonding = ble_hs_cfg.sm_mitm = ble_hs_cfg.sm_sc = ble_hs_cfg.sm_sc_only = 1;
    ble_hs_cfg.sm_sec_lvl = 4;
    ble_hs_cfg.sm_oob_data_flag = 0;
    ble_hs_cfg.sm_our_key_dist = ble_hs_cfg.sm_their_key_dist = BLE_SM_PAIR_KEY_DIST_ID;
}

void owner_bonds_window(int64_t released_at)
{
    if (s_locked) return;
    const int64_t now = esp_timer_get_time();
    if (released_at + OWNER_WINDOW_US <= now) return;
    /* Never extend a passkey's lifetime by reusing a second gesture. */
    if (s_window.spent && s_window.candidate != BLE_HS_CONN_HANDLE_NONE &&
        !s_verified_exchange && owner_window_open(&s_window, now)) return;
    clear_stage();
    s_verified_exchange = false;
    s_window = (owner_window_t){ .until = released_at + OWNER_WINDOW_US,
                                .candidate = BLE_HS_CONN_HANDLE_NONE };
    owner_panel_show(s_record.count == OWNER_LIMIT ? OWNER_SCREEN_FULL : OWNER_SCREEN_PAIR, 0, s_window.until);
}

int64_t owner_bonds_admit(const ble_addr_t *addr, int *restore_slot)
{
    *restore_slot = s_locked ? -1 : known(addr);
    const int64_t now = esp_timer_get_time();
    if (*restore_slot >= 0) return now + INT64_C(30000000);
    return !s_locked && owner_window_open(&s_window, now) && !s_window.spent &&
           s_record.count < OWNER_LIMIT ? s_window.until : 0;
}

bool owner_bonds_passkey(uint16_t handle, uint8_t action)
{
    struct ble_gap_conn_desc d;
    if (s_locked || action != BLE_SM_IOACT_DISP || ble_gap_conn_find(handle, &d) != 0 ||
        known(&d.peer_id_addr) >= 0 || !owner_window_claim(&s_window, esp_timer_get_time(),
                                                           handle, s_record.count)) return false;
    clear_stage();
    s_verified_exchange = false;
    uint32_t r;
    do { r = esp_random(); } while (r >= UINT32_MAX - UINT32_MAX % 1000000u);
    struct ble_sm_io io = { .action = BLE_SM_IOACT_DISP, .passkey = r % 1000000u };
    owner_panel_show(OWNER_SCREEN_PIN, io.passkey, s_window.until);
    const int rc = ble_sm_inject_io(handle, &io);
    mbedtls_platform_zeroize(&io, sizeof(io));
    return rc == 0;
}

void owner_bonds_pairing_complete(uint16_t handle, int status)
{
    /* IDF emits this immediately before the two key-store calls. Bind those
     * untagged callbacks to THIS SMP completion, never just a live window. */
    s_writer = !s_locked && !status && owner_window_matches(&s_window, esp_timer_get_time(), handle) &&
               !s_verified_exchange ? handle : BLE_HS_CONN_HANDLE_NONE;
}

int owner_bonds_live(const struct ble_gap_conn_desc *desc)
{
    return !s_locked && strong(desc) ? known(&desc->peer_id_addr) : -1;
}

int owner_bonds_enroll(const struct ble_gap_conn_desc *d)
{
    if (s_locked || !strong(d) || s_verified_exchange) return -1;
    const int i = s_record.count;
    if (!owner_window_matches(&s_window, esp_timer_get_time(), d->conn_handle) ||
        s_writer != d->conn_handle || s_sides != 3 || i >= OWNER_LIMIT ||
        known(&d->peer_id_addr) >= 0 || s_staged.type != d->peer_id_addr.type ||
        memcmp(s_staged.addr, d->peer_id_addr.val, sizeof(s_staged.addr))) return -1;
    record_t next = s_record;
    next.owners[next.count++] = s_staged;
    esp_err_t err = save(&next);
    if (err == ESP_OK) s_record = next;
    mbedtls_platform_zeroize(&next, sizeof(next));
    clear_stage();
    if (err != ESP_OK) return -1;
    s_verified_exchange = true;
    if (s_record.owners[i].irk_mask & 2u) {
        const union ble_store_key key = { .sec = { .peer_addr = d->peer_id_addr } };
        union ble_store_value value;
        store_read(BLE_STORE_OBJ_TYPE_PEER_SEC, &key, &value);
        s_publishing_irk = &value.sec; /* permit just this immutable readback */
        const int rc = ble_store_write_peer_sec(&value.sec);
        s_publishing_irk = NULL;
        mbedtls_platform_zeroize(&value, sizeof(value));
        if (rc) {
            /* Resync replays the durable peer IRKs. Don't leave a phone
             * stranded with a durable bond and an unresolvable private address. */
            ble_hs_sched_reset(rc);
            return -1;
        }
    }
    owner_panel_show(OWNER_SCREEN_BONDED, 0, s_window.until);
    return i;
}

void owner_bonds_disconnect(uint16_t handle)
{
    if (s_window.spent && s_window.candidate == handle) {
        clear_stage();
        s_window.candidate = BLE_HS_CONN_HANDLE_NONE;
        if (!s_verified_exchange) owner_panel_show(OWNER_SCREEN_RETRY, 0, s_window.until);
    }
}

bool owner_bonds_check(uint16_t handle, uint32_t check)
{
    if (s_locked || !owner_window_open(&s_window, esp_timer_get_time()) ||
        (s_window.spent && s_window.candidate != handle && s_window.candidate != BLE_HS_CONN_HANDLE_NONE)) return false;
    /* A previously enrolled phone can verify again in a button window. Its
     * background reconnect must not consume a new phone's one PIN attempt. */
    owner_panel_show(OWNER_SCREEN_CHECK, check, s_window.until);
    return true;
}

esp_err_t owner_bonds_revoke(bool factory)
{
    s_locked = true;
    clear_stage();
    s_window = (owner_window_t){0};
    /* Leave the immutable old entries in the journal only for authenticating
     * the already-issued factory reset's terminal response on its SAME link.
     * Store lookups and all ordinary operations are blocked immediately. */
    s_record.intent = (factory || s_record.intent == FACTORY_WIPE) ? FACTORY_WIPE : REVOKING;
    const esp_err_t mark = save(&s_record);
    const esp_err_t rotated = owner_identity_rotate_token();
    return mark == ESP_OK ? rotated : mark;
}

bool owner_bonds_factory_pending(void) { return s_locked && s_record.intent == FACTORY_WIPE; }

int owner_bonds_reset_recipient(const struct ble_gap_conn_desc *desc)
{
    return s_locked && strong(desc) ? known(&desc->peer_id_addr) : -1;
}

esp_err_t owner_bonds_factory_finished(void)
{
    /* Next boot finishes the same revocation transaction as the BOOT button. */
    s_record.intent = REVOKING;
    esp_err_t err = save(&s_record);
    if (err != ESP_OK) s_record.intent = FACTORY_WIPE;
    return err;
}
