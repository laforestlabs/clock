#!/bin/sh
# Host-only regression; ESP-IDF supplies the real HTTP client API declarations.
# No toolchain activation, network, board or release build is required.
set -eu
: "${IDF_PATH:?Set IDF_PATH to the ESP-IDF source directory}"
cd "$(dirname "$0")/../../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir "$dir/freertos"
for header in freertos/FreeRTOS.h freertos/task.h esp_event.h esp_netif_sntp.h esp_sntp.h \
              esp_heap_caps.h esp_timer.h esp_log.h esp_crt_bundle.h; do
    printf '#include "fixture_platform.h"\n' > "$dir/$header"
done
# Only these target options are needed for the host fixture. The firmware
# build separately enforces certificate verification against its own sdkconfig.
cat > "$dir/sdkconfig.h" <<'CONFIG'
#define CONFIG_MBEDTLS_CERTIFICATE_BUNDLE 1
#define CONFIG_MBEDTLS_HAVE_TIME_DATE 1
#define CONFIG_MIRROR_WEATHER_INTERVAL_S 900
#define CONFIG_MIRROR_AIR_INTERVAL_S 1800
#define CONFIG_MIRROR_TRAFFIC_INTERVAL_S 300
#define CONFIG_MIRROR_SNTP_SERVER "clock.invalid"
CONFIG
sdk="$IDF_PATH/components"
"${HOSTCC:-cc}" -std=gnu11 -Wall -Wextra -Werror -I"$dir" -Ifirmware/test/providers \
    -I"$sdk/esp_common/include" -I"$sdk/esp_http_client/include" -I"$sdk/esp-tls" \
    -Ifirmware/main -Icore/include firmware/test/providers/provider_test.c \
    firmware/main/providers/provider.c firmware/main/providers/openmeteo.c \
    firmware/main/providers/air.c firmware/main/providers/traffic.c \
    firmware/main/net/http_get.c firmware/main/net/sntp_time.c core/src/json.c \
    -Wl,--wrap=time,--wrap=settimeofday -o "$dir/provider_test"
"$dir/provider_test"
