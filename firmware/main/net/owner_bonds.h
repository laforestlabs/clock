#ifndef MIRROR_OWNER_BONDS_H
#define MIRROR_OWNER_BONDS_H

#include "esp_err.h"
#include "host/ble_gap.h"
#include "owner_policy.h"

/* After identity init, before any network service. Retries incomplete
 * revocation transactions before a previous bearer or bond can be used. */
esp_err_t owner_bonds_boot(void);
void owner_bonds_install(void);
void owner_bonds_window(int64_t released_at);
void owner_bonds_close_window(void);
/* Absolute authentication deadline (zero rejects). A resolved address only
 * tells which bond must actually encrypt the link; it authorizes no data. */
int64_t owner_bonds_admit(const ble_addr_t *addr, int *restore_slot);
bool owner_bonds_passkey(uint16_t handle, uint8_t action);
void owner_bonds_pairing_complete(uint16_t handle, int status);
int owner_bonds_enroll(const struct ble_gap_conn_desc *desc);
int owner_bonds_live(const struct ble_gap_conn_desc *desc);
void owner_bonds_disconnect(uint16_t handle);
bool owner_bonds_check(uint16_t handle, uint32_t check);
/* The host calls revoke first; a factory wipe accepted and journaled this
 * way is finished even if its phone disconnects or the mirror reboots. */
esp_err_t owner_bonds_revoke(bool factory);
bool owner_bonds_factory_pending(void);
esp_err_t owner_bonds_factory_finished(void);
/* Restricted to the terminal, constant reset acknowledgement on its original
 * encrypted connection; never use this for data access. */
int owner_bonds_reset_recipient(const struct ble_gap_conn_desc *desc);

#endif
