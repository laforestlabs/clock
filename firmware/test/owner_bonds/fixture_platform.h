/* Only the hardware/event-loop boundary. The store objects, address types,
 * passkey IO and NVS declarations come from the same IDF headers as the image. */
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "host/ble_store.h"
#include "host/ble_sm.h"

#define BLE_HS_CONN_HANDLE_NONE UINT16_MAX
#define BLE_HS_ENOENT 5
#define BLE_HS_EDONE 14
void ble_hs_sched_reset(int reason);
#define BLE_HS_EAUTHEN 23
struct ble_gap_sec_state { unsigned encrypted:1, authenticated:1, bonded:1, key_size:5; };
struct ble_gap_conn_desc { struct ble_gap_sec_state sec_state; ble_addr_t peer_id_addr; uint16_t conn_handle; };
struct fixture_config {
    ble_store_read_fn *store_read_cb;
    ble_store_write_fn *store_write_cb;
    ble_store_delete_fn *store_delete_cb;
    ble_store_status_fn *store_status_cb;
    unsigned sm_io_cap, sm_bonding, sm_mitm, sm_sc, sm_sc_only, sm_sec_lvl,
             sm_oob_data_flag, sm_our_key_dist, sm_their_key_dist;
};
extern struct fixture_config ble_hs_cfg;
int ble_gap_conn_find(uint16_t handle, struct ble_gap_conn_desc *out);
int64_t esp_timer_get_time(void);
uint32_t esp_random(void);
