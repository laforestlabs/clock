#!/bin/sh
# Host tests of the actual firmware bond policy. No radio, board, sockets,
# credential files or full IDF build. Use IDF's store/SMP ABI and SHA-256.
set -eu
ulimit -c 0
: "${IDF_PATH:?Set IDF_PATH to the ESP-IDF source directory}"
cd "$(dirname "$0")/../../.."
sdk="$IDF_PATH/components"
nim="$sdk/bt/host/nimble/nimble/nimble"
mbed="$sdk/mbedtls/mbedtls"
testdir=firmware/test/owner_bonds
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir "$dir/host" "$dir/os" "$dir/syscfg"
for header in host/ble_hs.h host/ble_gap.h esp_timer.h esp_random.h; do
    printf '#include "fixture_platform.h"\n' > "$dir/$header"
done
: > "$dir/os/os.h"
printf '#define MBEDTLS_SHA256_C\n' > "$dir/sha_config.h"
printf '#define MYNEWT_VAL(x) MYNEWT_VAL_##x\n#define MYNEWT_VAL_BLE_GATT_CSFC_SIZE 1\n#define NIMBLE_BLE_SM 1\n' > "$dir/syscfg/syscfg.h"
cat > "$dir/sdkconfig.h" <<'CONFIG'
#define CONFIG_BT_NIMBLE_SECURITY_ENABLE 1
#define CONFIG_BT_NIMBLE_NVS_PERSIST 1
#define CONFIG_BT_NIMBLE_LL_CFG_FEAT_LE_ENCRYPTION 1
#define CONFIG_BT_NIMBLE_SM_SC 1
#define CONFIG_BT_NIMBLE_SM_SC_ONLY 1
#define CONFIG_BT_NIMBLE_SM_LVL 4
#define CONFIG_BT_NIMBLE_MAX_BONDS 2
CONFIG
"${HOSTCC:-cc}" -std=gnu11 -O1 -Wall -Wextra -Werror -ffunction-sections -Wl,--gc-sections \
    '-DMBEDTLS_CONFIG_FILE="sha_config.h"' -I"$dir" -I"$testdir" -Ifirmware/main -Icore/include \
    -I"$sdk/esp_common/include" -I"$sdk/nvs_flash/include" -I"$mbed/include" \
    -I"$nim/include" -I"$nim/host/include" -I"$nim/host/store/config/include" \
    "$mbed/library/sha256.c" "$mbed/library/platform_util.c" firmware/main/net/owner_bonds.c \
    "$testdir/owner_bonds_test.c" -o "$dir/owner_bonds_test"
"$dir/owner_bonds_test"

# Use actual device glyphs + gamma/export to check that the first capture
# after either physical-only screen has zero residual pixels.
mkdir -p "$dir/panel/driver" "$dir/panel/freertos"
for header in driver/gpio.h esp_timer.h freertos/FreeRTOS.h; do
    printf '#include "panel_platform.h"\n' > "$dir/panel/$header"
done
"${HOSTCC:-cc}" -std=gnu11 -O1 -Wall -Wextra -Werror -ffunction-sections -Wl,--gc-sections \
    -I"$dir/panel" -I"$dir" -I"$testdir" -I"$sdk/esp_common/include" -Ifirmware/main -Icore/include \
    firmware/main/net/owner_panel.c core/src/canvas.c core/src/color.c core/src/font.c \
    core/src/gamma_table.c core/src/fonts/font_display_thin9.c \
    "$testdir/owner_panel_test.c" -o "$dir/owner_panel_test"
"$dir/owner_panel_test"
