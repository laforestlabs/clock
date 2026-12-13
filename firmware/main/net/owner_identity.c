#include "owner_identity.h"

#include <stdio.h>
#include <string.h>

#include "bootloader_random.h"
#include "config.h"
#include "esp_heap_caps.h"
#include "esp_https_server.h"
#include "esp_random.h"
#include "flash_write.h"
#include "freertos/FreeRTOS.h"
#include "mbedtls/constant_time.h"
#include "mbedtls/ctr_drbg.h"
#include "mbedtls/ecp.h"
#include "mbedtls/pk.h"
#include "mbedtls/platform_util.h"
#include "mbedtls/sha256.h"
#include "mbedtls/x509_crt.h"
#include "nvs.h"

/* A single NVS blob is the transaction: no separately committed key, cert or
 * bearer can be mistaken for a new identity after an interrupted first boot.
 * The mirror namespace is also erased by the full factory reset. */
#define OWNER_NS   "mirror"
#define OWNER_KEY  "tls_owner_v1"
#define BEARER     "Bearer "
enum { ID_LEN = 12, DIGEST_LEN = 32, HEX_LEN = 2 * DIGEST_LEN };
typedef struct {
    uint16_t cert_len, key_len;
    char device_id[ID_LEN];
    uint8_t token[DIGEST_LEN];
    uint8_t cert[512], key[160];  /* DER writers place the result at the end. */
} owner_record_t;
_Static_assert(sizeof(owner_record_t) == 720, "persistent identity format changed");
_Static_assert(MBEDTLS_CTR_DRBG_KEYSIZE == 32, "owner tokens require AES-256 CTR_DRBG");

static owner_record_t *s_record;
static mbedtls_ctr_drbg_context s_rng;
static portMUX_TYPE s_lock = portMUX_INITIALIZER_UNLOCKED;
/* Only boot and physical recovery write these. Readers take the lock and
 * never access any material while s_live is false. No flash or crypto under
 * the spinlock apart from the bounded, constant-time bearer comparison. */
static bool s_initialized, s_rotating, s_live;
static char s_pin[HEX_LEN + 1];
static char s_authorization[sizeof(BEARER) + HEX_LEN] = BEARER;
static uint32_t s_check;

static uint8_t *cert_der(void)
{
    return s_record->cert + sizeof(s_record->cert) - s_record->cert_len;
}

static uint8_t *key_der(void)
{
    return s_record->key + sizeof(s_record->key) - s_record->key_len;
}

static int hardware_entropy(void *ctx, unsigned char *out, size_t size)
{
    (void)ctx;
    esp_fill_random(out, size);
    return 0;
}

static void hex_encode(const uint8_t bytes[DIGEST_LEN], char out[HEX_LEN + 1])
{
    static const char hex[] = "0123456789abcdef";
    for (size_t i = 0; i < DIGEST_LEN; ++i) {
        out[2*i]     = hex[bytes[i] >> 4];
        out[2*i + 1] = hex[bytes[i] & 15];
    }
    out[HEX_LEN] = '\0';
}

static esp_err_t generate_keypair(const char *id)
{
    mbedtls_pk_context key;
    mbedtls_x509write_cert cert;
    mbedtls_pk_init(&key);
    mbedtls_x509write_crt_init(&cert);
    esp_err_t result = ESP_FAIL;
    char subject[sizeof("CN=smart-mirror-.local") + ID_LEN];
    snprintf(subject, sizeof(subject), "CN=smart-mirror-%s.local", id);

    uint8_t serial[16];
    if (mbedtls_ctr_drbg_random(&s_rng, serial, sizeof(serial)) != 0 ||
        mbedtls_pk_setup(&key, mbedtls_pk_info_from_type(MBEDTLS_PK_ECKEY)) != 0 ||
        mbedtls_ecp_gen_key(MBEDTLS_ECP_DP_SECP256R1, mbedtls_pk_ec(key),
                            mbedtls_ctr_drbg_random, &s_rng) != 0) goto done;
    serial[0] = (serial[0] & 0x7f) | 0x01;  /* Positive, nonzero DER INTEGER. */
    mbedtls_x509write_crt_set_version(&cert, MBEDTLS_X509_CRT_VERSION_3);
    mbedtls_x509write_crt_set_md_alg(&cert, MBEDTLS_MD_SHA256);
    mbedtls_x509write_crt_set_subject_key(&cert, &key);
    mbedtls_x509write_crt_set_issuer_key(&cert, &key);
    /* First boot has no clock. The phone authenticates the exact DER pin
     * delivered by the physically verified bond, not a public CA or DNS. */
    if (mbedtls_x509write_crt_set_serial_raw(&cert, serial, sizeof(serial)) != 0 ||
        mbedtls_x509write_crt_set_subject_name(&cert, subject) != 0 ||
        mbedtls_x509write_crt_set_issuer_name(&cert, subject) != 0 ||
        mbedtls_x509write_crt_set_validity(&cert, "20200101000000", "20991231235959") != 0 ||
        mbedtls_x509write_crt_set_basic_constraints(&cert, 0, -1) != 0 ||
        mbedtls_x509write_crt_set_key_usage(&cert, MBEDTLS_X509_KU_DIGITAL_SIGNATURE) != 0) {
        goto done;
    }
    int n = mbedtls_x509write_crt_der(&cert, s_record->cert, sizeof(s_record->cert),
                                      mbedtls_ctr_drbg_random, &s_rng);
    if (n <= 0) goto done;
    s_record->cert_len = (uint16_t)n;
    n = mbedtls_pk_write_key_der(&key, s_record->key, sizeof(s_record->key));
    if (n <= 0) goto done;
    s_record->key_len = (uint16_t)n;
    memcpy(s_record->device_id, id, ID_LEN);
    result = ESP_OK;

done:
    mbedtls_x509write_crt_free(&cert);
    mbedtls_pk_free(&key);
    return result;
}

static bool valid_record(const char *id)
{
    static const uint8_t empty[DIGEST_LEN];
    if (memcmp(s_record->device_id, id, ID_LEN) != 0 ||
        mbedtls_ct_memcmp(s_record->token, empty, DIGEST_LEN) == 0 ||
        !s_record->cert_len || s_record->cert_len > sizeof(s_record->cert) ||
        !s_record->key_len || s_record->key_len > sizeof(s_record->key)) return false;

    mbedtls_x509_crt cert;
    mbedtls_pk_context key;
    mbedtls_x509_crt_init(&cert);
    mbedtls_pk_init(&key);
    bool ok = mbedtls_x509_crt_parse_der_nocopy(&cert, cert_der(), s_record->cert_len) == 0 &&
              cert.raw.len == s_record->cert_len &&
              mbedtls_pk_parse_key(&key, key_der(), s_record->key_len, NULL, 0,
                                   mbedtls_ctr_drbg_random, &s_rng) == 0 &&
              mbedtls_pk_can_do(&key, MBEDTLS_PK_ECDSA) &&
              mbedtls_ecp_keypair_get_group_id(mbedtls_pk_ec(key)) == MBEDTLS_ECP_DP_SECP256R1 &&
              mbedtls_pk_check_pair(&cert.pk, &key, mbedtls_ctr_drbg_random, &s_rng) == 0;
    mbedtls_pk_free(&key);
    mbedtls_x509_crt_free(&cert);
    return ok;
}

static esp_err_t new_token(void)
{
    /* A separate DRBG request, never derived from the public id, cert or key. */
    uint8_t token[DIGEST_LEN];
    static const uint8_t empty[DIGEST_LEN];
    const bool ok = mbedtls_ctr_drbg_random(&s_rng, token, sizeof(token)) == 0 &&
                    mbedtls_ct_memcmp(token, empty, sizeof(token)) != 0 &&
                    mbedtls_ct_memcmp(token, s_record->token, sizeof(token)) != 0;
    if (ok) memcpy(s_record->token, token, sizeof(token));
    mbedtls_platform_zeroize(token, sizeof(token));
    return ok ? ESP_OK : ESP_FAIL;
}

static esp_err_t derive_check(void)
{
    char *token = s_authorization + sizeof(BEARER) - 1;
    hex_encode(s_record->token, token);
    char text[sizeof("mirror-owner-v1:::") + ID_LEN + 2*HEX_LEN];
    const int n = snprintf(text, sizeof(text), "mirror-owner-v1:%s:%s:%s",
                           mirror_config_device_id(), s_pin, token);
    uint8_t digest[DIGEST_LEN];
    const bool ok = n == (int)sizeof(text) - 1 &&
                    mbedtls_sha256((const uint8_t *)text, sizeof(text) - 1, digest, 0) == 0;
    if (ok) {
        const uint32_t word = ((uint32_t)digest[0] << 24) | ((uint32_t)digest[1] << 16) |
                              ((uint32_t)digest[2] << 8) | digest[3];
        s_check = word % 1000000;
    }
    mbedtls_platform_zeroize(text, sizeof(text));
    mbedtls_platform_zeroize(digest, sizeof(digest));
    return ok ? ESP_OK : ESP_FAIL;
}

static esp_err_t save(nvs_handle_t h)
{
    const esp_err_t err = nvs_set_blob(h, OWNER_KEY, s_record, sizeof(*s_record));
    return err == ESP_OK ? nvs_commit(h) : err;
}

static esp_err_t load_or_create(const char *id)
{
    nvs_handle_t h;
    esp_err_t err = nvs_open(OWNER_NS, NVS_READWRITE, &h);
    if (err != ESP_OK) return err;
    size_t len = sizeof(*s_record);
    err = nvs_get_blob(h, OWNER_KEY, s_record, &len);
    if (err == ESP_ERR_NVS_NOT_FOUND) {
        err = generate_keypair(id);
        if (err == ESP_OK) err = new_token();
        if (err == ESP_OK) err = save(h);
    } else if (err == ESP_OK && (len != sizeof(*s_record) || !valid_record(id))) {
        /* Never silently replace an existing malformed or mismatched identity. */
        err = ESP_ERR_INVALID_STATE;
    }
    nvs_close(h);
    return err;
}

static void init_on_writer(void *out)
{
    const char *id = mirror_config_device_id();
    esp_err_t err = ESP_ERR_INVALID_STATE;
    if (strlen(id) != ID_LEN || s_record != NULL) goto done;
    s_record = heap_caps_calloc(1, sizeof(*s_record), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (s_record == NULL) {
        err = ESP_ERR_NO_MEM;
        goto done;
    }
    /* No radio/ADC is running yet, including when resuming an interrupted
     * physical reset. Seed every boot, not just when the cert is created.
     * Subsequent reseeds during operation have the Bluetooth RF source. */
    mbedtls_ctr_drbg_init(&s_rng);
    mbedtls_ctr_drbg_set_entropy_len(&s_rng, 48);
    bootloader_random_enable();
    const int ret = mbedtls_ctr_drbg_seed(&s_rng, hardware_entropy, NULL,
                                          (const uint8_t *)id, ID_LEN);
    bootloader_random_disable();
    err = ret == 0 ? load_or_create(id) : ESP_FAIL;
    if (err == ESP_OK) {
        uint8_t digest[DIGEST_LEN];
        if (mbedtls_sha256(cert_der(), s_record->cert_len, digest, 0) != 0) err = ESP_FAIL;
        else {
            hex_encode(digest, s_pin);
            err = derive_check();
        }
    }
    if (err == ESP_OK) {
        portENTER_CRITICAL(&s_lock);
        s_initialized = s_live = true;
        portEXIT_CRITICAL(&s_lock);
    } else {
        mbedtls_ctr_drbg_free(&s_rng);
        mbedtls_platform_zeroize(s_record, sizeof(*s_record));
        heap_caps_free(s_record);
        s_record = NULL;
        mbedtls_platform_zeroize(s_authorization + sizeof(BEARER) - 1, HEX_LEN);
    }
done:
    *(esp_err_t *)out = err;
}

esp_err_t owner_identity_init(void)
{
    /* NVS writes require an internal stack; key generation also needs more
     * stack than app_main. The existing flash writer has both. */
    esp_err_t result;
    const esp_err_t err = flash_write_run(init_on_writer, &result);
    return err == ESP_OK ? result : err;
}

esp_err_t owner_identity_rotate_token(void)
{
    portENTER_CRITICAL(&s_lock);
    if (!s_initialized || s_rotating) {
        portEXIT_CRITICAL(&s_lock);
        return ESP_ERR_INVALID_STATE;
    }
    s_live = false;
    s_rotating = true;
    portEXIT_CRITICAL(&s_lock);

    esp_err_t err = new_token();
    if (err == ESP_OK) err = derive_check();
    if (err == ESP_OK) {
        nvs_handle_t h;
        err = nvs_open(OWNER_NS, NVS_READWRITE, &h);
        if (err == ESP_OK) {
            err = save(h);
            nvs_close(h);
        }
    }
    if (err != ESP_OK) mbedtls_platform_zeroize(s_authorization + sizeof(BEARER) - 1, HEX_LEN);
    portENTER_CRITICAL(&s_lock);
    s_live = err == ESP_OK;
    s_rotating = false;
    portEXIT_CRITICAL(&s_lock);
    return err;
}

bool owner_identity_material(char pin[65], char token[65], uint32_t *check)
{
    portENTER_CRITICAL(&s_lock);
    const bool ok = s_live;
    if (ok) {
        memcpy(pin, s_pin, HEX_LEN + 1);
        memcpy(token, s_authorization + sizeof(BEARER) - 1, HEX_LEN + 1);
        *check = s_check;
    } else {
        pin[0] = token[0] = '\0';
        *check = 0;
    }
    portEXIT_CRITICAL(&s_lock);
    return ok;
}

bool owner_identity_configure_tls(httpd_ssl_config_t *config)
{
    /* These DER buffers never change on a token rotation. HTTPS copies them
     * when starting; do not access the private key from discovery or BLE. */
    if (!s_initialized) return false;
    config->servercert = cert_der();
    config->servercert_len = s_record->cert_len;
    config->prvtkey_pem = key_der();
    config->prvtkey_len = s_record->key_len;
    return true;
}

esp_err_t owner_identity_dispatch(httpd_req_t *req)
{
    char value[sizeof(s_authorization)];
    bool ok = false;
    /* Measure first: a truncated, overlength value must never turn into the
     * correct token in our fixed buffer. No trimming or hex/case folding. */
    if (httpd_req_get_hdr_value_len(req, "Authorization") == sizeof(value) - 1 &&
        httpd_req_get_hdr_value_str(req, "Authorization", value, sizeof(value)) == ESP_OK) {
        portENTER_CRITICAL(&s_lock);
        ok = s_live && mbedtls_ct_memcmp(s_authorization, value, sizeof(value) - 1) == 0;
        portEXIT_CRITICAL(&s_lock);
    }
    mbedtls_platform_zeroize(value, sizeof(value));
    httpd_resp_set_hdr(req, "Cache-Control", "no-store");
    if (!ok) {
        httpd_resp_set_status(req, "401 Unauthorized");
        httpd_resp_set_hdr(req, "WWW-Authenticate", "Bearer");
        httpd_resp_set_hdr(req, "Connection", "close");
        httpd_resp_send(req, NULL, 0);
        return ESP_FAIL;  /* close without reading or parsing any request body */
    }
    const owner_http_handler_t *handler = req->user_ctx;
    return (*handler)(req);
}
