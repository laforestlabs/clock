#!/bin/sh
# Linux, a host C compiler, OpenSSL 3 development headers, and the pinned IDF.
# No firmware build, listeners or device access. Generated keys stay in memory.
set -eu
ulimit -c 0
: "${IDF_PATH:?Set IDF_PATH to the ESP-IDF source directory}"
cd "$(dirname "$0")/../../.."
sdk="$IDF_PATH/components"
mbed="$sdk/mbedtls/mbedtls"
testdir=firmware/test/owner_identity
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir "$dir/freertos"
for header in freertos/FreeRTOS.h freertos/task.h esp_event.h esp_heap_caps.h; do
    printf '#include "fixture_platform.h"\n' > "$dir/$header"
done
printf '#define CONFIG_HTTPD_MAX_URI_LEN 512\n' > "$dir/sdkconfig.h"
# Compile just the DER/ECDSA, CTR_DRBG and SHA modules used by this test, with
# a matching config in every TU rather than combining host/target library ABIs.
set --
for unit in aes asn1parse asn1write bignum bignum_core bignum_mod bignum_mod_raw \
            constant_time ctr_drbg ecdsa ecp ecp_curves ecp_curves_new hmac_drbg md \
            oid pk pk_ecc pk_wrap pkparse pkwrite platform_util sha256 \
            x509 x509_create x509_crt x509write x509write_crt; do
    set -- "$@" "$mbed/library/$unit.c"
done
"${HOSTCC:-cc}" -std=gnu11 -O1 -ffunction-sections -fdata-sections -Wl,--gc-sections \
    -Wall -Wextra '-DMBEDTLS_CONFIG_FILE="crypto_config.h"' -I"$mbed/include" \
    -I"$testdir" -I"$dir" -I"$sdk/esp_common/include" -I"$sdk/esp_event/include" \
    -I"$sdk/bootloader_support/include" -I"$sdk/esp_hw_support/include" \
    -I"$sdk/nvs_flash/include" -I"$sdk/http_parser" -I"$sdk/esp_http_server/include" \
    -I"$sdk/esp_https_server/include" -I"$sdk/esp-tls" -Ifirmware/main \
    firmware/main/net/owner_identity.c "$testdir/owner_identity_test.c" "$@" \
    -lcrypto -pthread -o "$dir/owner_identity_test"
"$dir/owner_identity_test"
