/* Exercise the production storage callbacks, button gate and power-loss path.
 * Model separate boots with fresh processes: only committed NVS bytes and the
 * mirror's currently durable bearer generation survive. No fixture secrets
 * are written to disk or output. */
#define _GNU_SOURCE
#include <assert.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>
#include "fixture_platform.h"
#include "net/owner_bonds.h"
#include "net/owner_identity.h"
#include "net/owner_panel.h"
#include "nvs.h"
#include "store/config/ble_store_config.h"

struct fixture_config ble_hs_cfg;
static struct { uint8_t bytes[1024], generation; size_t len; } *nv;
static uint8_t pending[sizeof(nv->bytes)];
static size_t pending_len;
static bool fail_commit, fail_rotation, rotation_entered, power_loss, live_token = true;
static int64_t now = 1000000;
static struct ble_gap_conn_desc peer_link;
static owner_screen_t panel;
static uint32_t on_screen;
static int64_t shown_until;
static const ble_addr_t alice = {BLE_ADDR_PUBLIC, {1,2,3,4,5,6}};
static const ble_addr_t bob = {BLE_ADDR_RANDOM, {6,5,4,3,2,0xc1}};
static const ble_addr_t stranger = {BLE_ADDR_PUBLIC, {4,1,2,3,6,5}};

esp_err_t nvs_open(const char *ns, nvs_open_mode_t mode, nvs_handle_t *handle)
{
    assert(mode == NVS_READWRITE);
    if (!strcmp(ns, "mirror_bonds")) *handle = 1;
    else { assert(!strcmp(ns, "nimble_bond")); *handle = 2; }
    return ESP_OK;
}
esp_err_t nvs_get_blob(nvs_handle_t h, const char *key, void *out, size_t *n)
{
    assert(h == 1 && !strcmp(key, "owners"));
    if (!nv->len) return ESP_ERR_NVS_NOT_FOUND;
    assert(nv->len <= *n);
    *n = nv->len;
    memcpy(out, nv->bytes, *n);
    return ESP_OK;
}
esp_err_t nvs_set_blob(nvs_handle_t h, const char *key, const void *in, size_t n)
{
    assert(h == 1 && !strcmp(key, "owners") && n <= sizeof(pending));
    memcpy(pending, in, n);
    pending_len = n;
    return ESP_OK;
}
esp_err_t nvs_commit(nvs_handle_t h)
{
    if (fail_commit) return ESP_FAIL;
    if (h == 1) { memcpy(nv->bytes, pending, pending_len); nv->len = pending_len; }
    return ESP_OK;
}
esp_err_t nvs_erase_all(nvs_handle_t h) { assert(h == 2); return ESP_OK; }
void nvs_close(nvs_handle_t h) { assert(h == 2); }

int64_t esp_timer_get_time(void) { return now; }
uint32_t esp_random(void) { static uint32_t r = 1234567; return r++; }
void owner_panel_show(owner_screen_t s, uint32_t value, int64_t until)
{ panel = s; on_screen = value; shown_until = until; }
int ble_gap_conn_find(uint16_t h, struct ble_gap_conn_desc *d)
{ if (peer_link.conn_handle != h) return -1; *d = peer_link; return 0; }
int ble_sm_inject_io(uint16_t h, struct ble_sm_io *io)
{
    assert(h == peer_link.conn_handle && io->action == BLE_SM_IOACT_DISP);
    assert(panel == OWNER_SCREEN_PIN && io->passkey == on_screen && on_screen < 1000000);
    return 0;
}
bool owner_identity_material(char pin[65], char token[65], uint32_t *check)
{
    if (!live_token) return false;
    memset(pin, '1', 64); pin[64] = 0;
    memset(token, 'a' + nv->generation % 6, 64); token[64] = 0;
    *check = 12345;
    return true;
}
esp_err_t owner_identity_rotate_token(void)
{
    rotation_entered = true;
    live_token = false;
    if (power_loss) _exit(42); /* after intent, before the new bearer is durable */
    if (fail_rotation) return ESP_FAIL;
    nv->generation++;
    live_token = true;
    return ESP_OK;
}
void ble_store_config_init(void) { }
int ble_store_config_read(int t, const union ble_store_key *k, union ble_store_value *v)
{ (void)t; (void)k; (void)v; return BLE_HS_ENOENT; }
int ble_store_config_write(int t, const union ble_store_value *v)
{ (void)t; (void)v; return 0; }
int ble_store_config_delete(int t, const union ble_store_key *k)
{ (void)t; (void)k; return 0; }
int ble_store_write_peer_sec(const struct ble_store_value_sec *v)
{
    /* Same synchronous store callback as NimBLE's controller IRK API. No
     * staging write may publish, and a publication must use durable bytes. */
    const union ble_store_key k = { .sec = { .peer_addr = v->peer_addr } };
    union ble_store_value stored;
    assert(ble_hs_cfg.store_read_cb(BLE_STORE_OBJ_TYPE_PEER_SEC, &k, &stored) == 0);
    assert(!memcmp(v->irk, stored.sec.irk, sizeof(v->irk)));
    return ble_hs_cfg.store_write_cb(BLE_STORE_OBJ_TYPE_PEER_SEC, (const void *)v);
}
void ble_hs_sched_reset(int reason) { (void)reason; assert(0); }

static void select_link(ble_addr_t addr, uint16_t handle)
{
    peer_link = (struct ble_gap_conn_desc){ .peer_id_addr = addr, .conn_handle = handle,
        .sec_state = { .bonded = 1, .authenticated = 1, .encrypted = 1, .key_size = 16 } };
}
static union ble_store_value keys(ble_addr_t addr, uint8_t pattern)
{
    union ble_store_value v = { .sec = { .peer_addr = addr, .ltk_present = 1, .irk_present = 1,
                                        .sc = 1, .authenticated = 1, .key_size = 16 } };
    memset(v.sec.ltk, pattern, sizeof(v.sec.ltk));
    memset(v.sec.irk, pattern + 1, sizeof(v.sec.irk));
    return v;
}
static int read_key(int type, ble_addr_t addr, union ble_store_value *value)
{
    union ble_store_key k = { .sec = { .peer_addr = addr } };
    return ble_hs_cfg.store_read_cb(type, &k, value);
}
static void stage(ble_addr_t addr, uint8_t pattern)
{
    union ble_store_value v = keys(addr, pattern);
    owner_bonds_pairing_complete(peer_link.conn_handle, 0);
    assert(ble_hs_cfg.store_write_cb(BLE_STORE_OBJ_TYPE_OUR_SEC, &v) == 0);
    v.sec.irk[0]++;
    assert(ble_hs_cfg.store_write_cb(BLE_STORE_OBJ_TYPE_PEER_SEC, &v) == BLE_HS_EDONE);
}
static void start(ble_addr_t addr, uint16_t handle)
{
    select_link(addr, handle);
    owner_bonds_window(now);
    int restore_slot;
    assert(owner_bonds_admit(&addr, &restore_slot) && restore_slot == -1);
    assert(owner_bonds_passkey(handle, BLE_SM_IOACT_DISP));
}
static void boot(void)
{
    assert(owner_bonds_boot() == ESP_OK);
    owner_bonds_install();
}
static void enroll_first(void)
{
    boot();
    int hint;
    assert(!owner_bonds_admit(&alice, &hint));
    select_link(alice, 17);
    assert(!owner_bonds_passkey(17, BLE_SM_IOACT_DISP));
    owner_bonds_window(now);
    assert(!owner_bonds_passkey(17, BLE_SM_IOACT_NUMCMP)); /* not a display-only passkey */
    start(alice, 17);
    stage(alice, 11);
    union ble_store_value v;
    assert(read_key(BLE_STORE_OBJ_TYPE_OUR_SEC, alice, &v) == BLE_HS_ENOENT);
    assert(owner_bonds_live(&peer_link) < 0); /* even if NimBLE already set 'bonded' */
    assert(owner_bonds_enroll(&peer_link) == 0);
    assert(read_key(BLE_STORE_OBJ_TYPE_OUR_SEC, alice, &v) == 0 && v.sec.ltk[0] == 11);
    assert(read_key(BLE_STORE_OBJ_TYPE_PEER_SEC, alice, &v) == 0 && v.sec.irk[0] == 13);
    assert(owner_bonds_check(17, 12345) && panel == OWNER_SCREEN_CHECK && on_screen == 12345);
    assert(shown_until == now + OWNER_WINDOW_US);
}
static void enroll_second(void)
{
    boot();
    int hint;
    select_link(alice, 11);
    assert(owner_bonds_admit(&alice, &hint) && hint == 0);
    assert(owner_bonds_live(&peer_link) == 0);
    owner_bonds_window(now);
    assert(owner_bonds_check(11, 12345)); /* a reconnect must not spend the new-owner attempt */
    select_link(bob, 9);
    assert(owner_bonds_passkey(9, BLE_SM_IOACT_DISP));
    assert(!owner_bonds_check(11, 12345) && panel == OWNER_SCREEN_PIN);
    stage(bob, 22);
    assert(owner_bonds_enroll(&peer_link) == 1);
    owner_bonds_window(now);
    select_link(stranger, 7);
    assert(!owner_bonds_admit(&stranger, &hint) && !owner_bonds_passkey(7, BLE_SM_IOACT_DISP));
}
static void check_two(void)
{
    boot();
    union ble_store_value v;
    assert(read_key(BLE_STORE_OBJ_TYPE_OUR_SEC, alice, &v) == 0 && v.sec.ltk[0] == 11);
    assert(read_key(BLE_STORE_OBJ_TYPE_OUR_SEC, bob, &v) == 0 && v.sec.ltk[0] == 22);
    select_link(bob, 17); /* reused HCI handle does not grant Alice's slot */
    assert(owner_bonds_live(&peer_link) == 1);
    peer_link.sec_state.encrypted = 0; assert(owner_bonds_live(&peer_link) < 0);
    peer_link.sec_state.encrypted = 1; peer_link.sec_state.key_size = 15; assert(owner_bonds_live(&peer_link) < 0);
    peer_link.sec_state.key_size = 16; peer_link.sec_state.authenticated = 0; assert(owner_bonds_live(&peer_link) < 0);
    peer_link.sec_state.authenticated = 1; peer_link.sec_state.bonded = 0; assert(owner_bonds_live(&peer_link) < 0);
}
static void refuse_overwrite(void)
{
    boot();
    start(stranger, 4);
    /* Late identity distribution must not overwrite an existing address,
     * even for another link that correctly answered a fresh panel PIN. */
    owner_bonds_pairing_complete(4, 0);
    union ble_store_value v = keys(alice, 99);
    assert(ble_hs_cfg.store_write_cb(BLE_STORE_OBJ_TYPE_OUR_SEC, &v) != 0);
    union ble_store_key k = { .sec = { .peer_addr = alice } };
    assert(ble_hs_cfg.store_delete_cb(BLE_STORE_OBJ_TYPE_PEER_SEC, &k) != 0);
    select_link(alice, 4);
    assert(owner_bonds_enroll(&peer_link) < 0);
    assert(read_key(BLE_STORE_OBJ_TYPE_OUR_SEC, alice, &v) == 0 && v.sec.ltk[0] == 11);
}
static void reject_partial(void)
{
    boot();
    start(bob, 8);
    union ble_store_value v = keys(bob, 22), out;
    owner_bonds_pairing_complete(7, 0); /* another SMP procedure owns these callbacks */
    assert(ble_hs_cfg.store_write_cb(BLE_STORE_OBJ_TYPE_OUR_SEC, &v) != 0);
    owner_bonds_pairing_complete(8, 0);
    assert(ble_hs_cfg.store_write_cb(BLE_STORE_OBJ_TYPE_OUR_SEC, &v) == 0);
    assert(owner_bonds_enroll(&peer_link) < 0);
    v.sec.sc = 0;
    assert(ble_hs_cfg.store_write_cb(BLE_STORE_OBJ_TYPE_PEER_SEC, &v) != 0);
    v.sec.sc = 1; v.sec.ltk[1]++;
    assert(ble_hs_cfg.store_write_cb(BLE_STORE_OBJ_TYPE_PEER_SEC, &v) != 0);
    assert(owner_bonds_enroll(&peer_link) < 0);
    owner_bonds_disconnect(8);
    assert(!owner_bonds_passkey(8, BLE_SM_IOACT_DISP)); /* handle recycle doesn't refresh the budget */
    assert(read_key(BLE_STORE_OBJ_TYPE_OUR_SEC, bob, &out) != 0);
}
static void reject_late(void)
{
    boot(); start(bob, 3); stage(bob, 22);
    now += OWNER_WINDOW_US - 1;
    owner_bonds_window(now); /* another release must not extend the in-flight PIN */
    now++;
    assert(owner_bonds_enroll(&peer_link) < 0 && owner_bonds_live(&peer_link) < 0);
    assert(!owner_bonds_check(3, 12345));
}
static void reject_failed_commit(void)
{
    boot(); start(bob, 3); stage(bob, 22);
    fail_commit = true;
    assert(owner_bonds_enroll(&peer_link) < 0 && owner_bonds_live(&peer_link) < 0);
    union ble_store_value out;
    assert(read_key(BLE_STORE_OBJ_TYPE_OUR_SEC, bob, &out) != 0);
}
static void cut_after_intent(void)
{
    boot();
    power_loss = true;
    (void)owner_bonds_revoke(false);
    assert(0);
}
static void fail_mark(void)
{
    boot();
    fail_commit = true;
    rotation_entered = false;
    assert(owner_bonds_revoke(false) != ESP_OK && rotation_entered);
    select_link(alice, 1); assert(owner_bonds_live(&peer_link) < 0);
}
static void fail_recovery(void)
{
    fail_rotation = true;
    assert(owner_bonds_boot() != ESP_OK);
    owner_bonds_install();
    union ble_store_value out;
    assert(read_key(BLE_STORE_OBJ_TYPE_OUR_SEC, alice, &out) != 0 && !live_token);
}
static void recovered(void)
{
    boot();
    int hint;
    assert(!owner_bonds_admit(&alice, &hint));
    union ble_store_value out;
    assert(read_key(BLE_STORE_OBJ_TYPE_OUR_SEC, alice, &out) != 0);
    assert(read_key(BLE_STORE_OBJ_TYPE_OUR_SEC, bob, &out) != 0);
    assert(!owner_bonds_factory_pending());
}
static void start_factory(void) { boot(); assert(owner_bonds_revoke(true) == ESP_OK); }
static void resume_factory(void)
{
    boot();
    int hint;
    owner_bonds_window(now);
    assert(owner_bonds_factory_pending() && !owner_bonds_admit(&alice, &hint));
    assert(owner_bonds_factory_finished() == ESP_OK);
}
static void process(void (*fn)(void), int code)
{
    pid_t child = fork(); assert(child >= 0);
    if (!child) { fn(); _exit(0); }
    int status; assert(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == code);
}

static owner_action_t hold(owner_button_t *b, int64_t *t, int64_t length)
{
    *t += 100000;
    assert(owner_button_sample(b, true, *t) == OWNER_NO_ACTION);
    assert(owner_button_sample(b, true, *t + OWNER_DEBOUNCE_US) == OWNER_NO_ACTION);
    *t += length;
    assert(owner_button_sample(b, false, *t) == OWNER_NO_ACTION);
    *t += OWNER_DEBOUNCE_US;
    return owner_button_sample(b, false, *t);
}
static void buttons(void)
{
    owner_button_t b = {0}; int64_t t = 0;
    assert(hold(&b, &t, 2 * OWNER_REVOKE_HOLD_US) == OWNER_NO_ACTION); /* held at startup */
    assert(hold(&b, &t, OWNER_PAIR_HOLD_US - 1) == OWNER_NO_ACTION);
    assert(hold(&b, &t, OWNER_PAIR_HOLD_US) == OWNER_PAIR);
    assert(hold(&b, &t, OWNER_REVOKE_HOLD_US - 1) == OWNER_PAIR);
    assert(hold(&b, &t, OWNER_REVOKE_HOLD_US) == OWNER_REVOKE);

    /* The timer can start long after power-on. A single high sample in a
     * bouncing boot-held strap isn't the stable release that arms recovery. */
    owner_button_t bouncing = {0};
    t = 3 * OWNER_REVOKE_HOLD_US;
    assert(owner_button_sample(&bouncing, false, t) == OWNER_NO_ACTION);
    assert(owner_button_sample(&bouncing, true, t + 1) == OWNER_NO_ACTION);
    assert(owner_button_sample(&bouncing, true, t + OWNER_DEBOUNCE_US + 1) == OWNER_NO_ACTION);
    t += 2 * OWNER_REVOKE_HOLD_US;
    assert(owner_button_sample(&bouncing, false, t) == OWNER_NO_ACTION);
    assert(owner_button_sample(&bouncing, false, t + OWNER_DEBOUNCE_US) == OWNER_NO_ACTION);
}

int main(void)
{
    buttons();
    nv = mmap(NULL, sizeof(*nv), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    assert(nv != MAP_FAILED);
    process(enroll_first, 0);
    process(refuse_overwrite, 0);
    process(reject_partial, 0);
    process(reject_late, 0);
    process(reject_failed_commit, 0);
    process(enroll_second, 0);
    process(check_two, 0);
    uint8_t before = nv->generation;
    process(cut_after_intent, 42);
    process(fail_recovery, 0);
    process(recovered, 0);
    assert(nv->generation != before);
    process(enroll_first, 0);
    process(fail_mark, 0);
    process(recovered, 0); /* failed journal plus changed bearer can't re-authorize old LTKs */
    process(enroll_first, 0);
    process(start_factory, 0);
    process(resume_factory, 0);
    process(recovered, 0);
    return 0;
}
