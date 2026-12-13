/* In-memory platform boundary, real product gate/NVS format and real crypto.
 * Each simulated boot runs in a fresh child. Only the committed blob and the
 * test phone's last owner material survive; there is no socket or key file. */
#define _GNU_SOURCE
#include <assert.h>
#include <ctype.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

#include <openssl/evp.h>
#include <openssl/x509.h>

#include "bootloader_random.h"
#include "config.h"
#include "esp_https_server.h"
#include "esp_random.h"
#include "net/flash_write.h"
#include "net/owner_identity.h"
#include "nvs.h"

typedef struct {
    char ns[NVS_NS_NAME_MAX_SIZE], key[NVS_KEY_NAME_MAX_SIZE];
    size_t size;
    uint8_t bytes[2048];
} blob_t;
typedef struct { char pin[65], token[65]; uint32_t check; } material_t;
static struct { blob_t nvs; material_t current, revoked; size_t key_offset; } *shared;
static blob_t pending;
static const char *device_id = "020000112233";
static bool entropy, fail_commit, check_during_commit;
static bool authorized(const char *token);

const char *mirror_config_device_id(void) { return device_id; }
void bootloader_random_enable(void) { assert(!entropy); entropy = true; }
void bootloader_random_disable(void) { assert(entropy); entropy = false; }
void esp_fill_random(void *out, size_t size)
{
    assert(entropy && getentropy(out, size) == 0);
}
esp_err_t flash_write_run(void (*fn)(void *), void *ctx) { fn(ctx); return ESP_OK; }

esp_err_t nvs_open(const char *ns, nvs_open_mode_t mode, nvs_handle_t *h)
{
    assert(mode == NVS_READWRITE && strlen(ns) < sizeof(pending.ns));
    strcpy(pending.ns, ns);
    *h = 1;
    return ESP_OK;
}
esp_err_t nvs_get_blob(nvs_handle_t h, const char *key, void *out, size_t *size)
{
    (void)h;
    if (!shared->nvs.size || strcmp(shared->nvs.ns, pending.ns) || strcmp(shared->nvs.key, key))
        return ESP_ERR_NVS_NOT_FOUND;
    if (*size < shared->nvs.size) return ESP_ERR_NVS_INVALID_LENGTH;
    *size = shared->nvs.size;
    memcpy(out, shared->nvs.bytes, *size);
    return ESP_OK;
}
esp_err_t nvs_set_blob(nvs_handle_t h, const char *key, const void *p, size_t size)
{
    (void)h;
    assert(size <= sizeof(pending.bytes) && strlen(key) < sizeof(pending.key));
    strcpy(pending.key, key);
    memcpy(pending.bytes, p, size);
    pending.size = size;
    return ESP_OK;
}
esp_err_t nvs_commit(nvs_handle_t h)
{
    (void)h;
    if (check_during_commit) assert(!authorized(shared->current.token));
    if (fail_commit) return ESP_FAIL;
    shared->nvs = pending;
    return ESP_OK;
}
void nvs_close(nvs_handle_t h) { (void)h; memset(&pending, 0, sizeof(pending)); }

typedef struct {
    const char *authorization;
    bool private_action, unauthorized, close, empty_response, no_store;
} request_t;
size_t httpd_req_get_hdr_value_len(httpd_req_t *req, const char *name)
{
    const char *val = ((request_t *)req->aux)->authorization;
    return strcmp(name, "Authorization") == 0 && val != NULL ? strlen(val) : 0;
}
esp_err_t httpd_req_get_hdr_value_str(httpd_req_t *req, const char *name, char *out, size_t cap)
{
    const char *val = ((request_t *)req->aux)->authorization;
    if (!val || strcmp(name, "Authorization")) return ESP_ERR_NOT_FOUND;
    /* Model a bounded copy, including the IDF 5.5 edge where a one-byte
     * truncation can still return ESP_OK. */
    const size_t size = strlen(val);
    assert(cap > 0);
    const size_t copy = size < cap ? size : cap - 1;
    memcpy(out, val, copy);
    out[copy] = '\0';
    return size > cap ? ESP_ERR_HTTPD_RESULT_TRUNC : ESP_OK;
}
esp_err_t httpd_resp_set_hdr(httpd_req_t *req, const char *name, const char *value)
{
    request_t *r = req->aux;
    if (!strcmp(name, "Connection")) r->close = !strcmp(value, "close");
    if (!strcmp(name, "Cache-Control")) r->no_store = !strcmp(value, "no-store");
    return ESP_OK;
}
esp_err_t httpd_resp_set_status(httpd_req_t *req, const char *status)
{
    ((request_t *)req->aux)->unauthorized = !strcmp(status, "401 Unauthorized");
    return ESP_OK;
}
esp_err_t httpd_resp_send(httpd_req_t *req, const char *body, ssize_t size)
{
    ((request_t *)req->aux)->empty_response = size == 0 && (body == NULL || !*body);
    return ESP_OK;
}
static esp_err_t private_action(httpd_req_t *req)
{
    ((request_t *)req->aux)->private_action = true;
    return ESP_OK;
}
static bool dispatch(const char *value)
{
    request_t r = { .authorization = value };
    owner_http_handler_t target = private_action;
    httpd_req_t req = { .aux = &r, .user_ctx = &target, .content_len = 32768 };
    const esp_err_t err = owner_identity_dispatch(&req);
    assert(r.no_store);
    if (r.private_action) assert(err == ESP_OK && !r.unauthorized);
    else assert(err != ESP_OK && r.unauthorized && r.close && r.empty_response);
    return r.private_action;
}
static bool authorized(const char *token)
{
    char header[80];
    snprintf(header, sizeof(header), "Bearer %s", token);
    return dispatch(header);
}

static material_t read_material(void)
{
    material_t m;
    assert(owner_identity_material(m.pin, m.token, &m.check));
    assert(strlen(m.pin) == 64 && strlen(m.token) == 64);
    assert(strspn(m.pin, "0123456789abcdef") == 64 && strspn(m.token, "0123456789abcdef") == 64);
    httpd_ssl_config_t tls = {0};
    assert(owner_identity_configure_tls(&tls));
    const uint8_t *p = tls.servercert;
    X509 *cert = d2i_X509(NULL, &p, tls.servercert_len);
    assert(cert && p == tls.servercert + tls.servercert_len);
    p = tls.prvtkey_pem;
    EVP_PKEY *key = d2i_AutoPrivateKey(NULL, &p, tls.prvtkey_len);
    assert(key && p == tls.prvtkey_pem + tls.prvtkey_len);
    char group[64];
    assert(EVP_PKEY_is_a(key, "EC") && EVP_PKEY_get_group_name(key, group, sizeof(group), NULL) == 1);
    assert(OBJ_txt2nid(group) == NID_X9_62_prime256v1);
    assert(X509_check_private_key(cert, key) == 1 && X509_verify(cert, key) == 1);
    const uint8_t *stored = memmem(shared->nvs.bytes, shared->nvs.size, tls.prvtkey_pem, tls.prvtkey_len);
    assert(stored);
    shared->key_offset = (size_t)(stored - shared->nvs.bytes);
    unsigned char hash[EVP_MAX_MD_SIZE];
    unsigned int size;
    assert(X509_digest(cert, EVP_sha256(), hash, &size) == 1 && size == 32);
    char hex[65];
    for (unsigned i = 0; i < size; ++i) snprintf(hex + 2*i, 3, "%02x", hash[i]);
    assert(!strcmp(hex, m.pin));
    EVP_PKEY_free(key);
    X509_free(cert);

    char text[192];
    const int n = snprintf(text, sizeof(text), "mirror-owner-v1:%s:%s:%s", device_id, m.pin, m.token);
    assert(n > 0 && (size_t)n < sizeof(text));
    assert(EVP_Digest(text, (size_t)n, hash, &size, EVP_sha256(), NULL) == 1 && size == 32);
    uint32_t word = 0;
    for (int i = 0; i < 4; ++i) word = word * 256u + hash[i];
    assert(m.check == word % 1000000u);
    return m;
}
static void reject_material(void)
{
    material_t m;
    assert(!owner_identity_material(m.pin, m.token, &m.check));
    assert(!authorized(shared->current.token));
}
static void fail_boot(void)
{
    assert(owner_identity_init() != ESP_OK && !entropy);
    httpd_ssl_config_t tls = {0};
    assert(!owner_identity_configure_tls(&tls));
    reject_material();
}
static void first_boot(void)
{
    reject_material();
    assert(owner_identity_init() == ESP_OK && !entropy);
    material_t m = read_material();
    /* Also covers initial creation after a full factory reset with the same id. */
    assert(strcmp(m.pin, shared->current.pin) && strcmp(m.token, shared->current.token));
    assert(authorized(m.token) && !dispatch(NULL) && !dispatch(m.token));
    char header[80];
    snprintf(header, sizeof(header), "Bearer %s ", m.token);
    assert(!dispatch(header));
    header[strlen(header) - 2] = '\0';
    assert(!dispatch(header));
    snprintf(header, sizeof(header), "bearer %s", m.token);
    assert(!dispatch(header));
    snprintf(header, sizeof(header), "Bearer %s", m.token);
    /* Alter exactly one byte without changing length or decoding as a number. */
    char *letter = strpbrk(header + 7, "abcdef");
    if (letter) *letter = (char)toupper((unsigned char)*letter);
    else header[7] = 'a';
    assert(!dispatch(header));
    shared->current = m;
}
static void reload_boot(void)
{
    assert(owner_identity_init() == ESP_OK && !entropy);
    material_t m = read_material();
    assert(!strcmp(shared->current.pin, m.pin) && !strcmp(shared->current.token, m.token));
    assert(shared->current.check == m.check && authorized(m.token) && !authorized(shared->revoked.token));
}
static void rotate_boot(void)
{
    reload_boot();
    check_during_commit = true;
    fail_commit = true;
    assert(owner_identity_rotate_token() != ESP_OK);
    reject_material();
    fail_commit = false;
    assert(owner_identity_rotate_token() == ESP_OK);
    material_t next = read_material();
    assert(!strcmp(shared->current.pin, next.pin) && strcmp(shared->current.token, next.token));
    assert(authorized(next.token) && !authorized(shared->current.token));
    shared->revoked = shared->current;
    shared->current = next;
}
static void boot(void (*fn)(void))
{
    pid_t pid = fork();
    assert(pid >= 0);
    if (!pid) { fn(); _exit(0); }
    int status;
    assert(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
}
int main(void)
{
    shared = mmap(NULL, sizeof(*shared), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    assert(shared != MAP_FAILED);
    fail_commit = true;
    boot(fail_boot);  /* no half-initialized material on first-write failure */
    fail_commit = false;
    boot(first_boot);
    boot(rotate_boot);
    boot(reload_boot);
    --shared->nvs.size;
    boot(fail_boot); /* torn storage must not silently mint a replacement */
    ++shared->nvs.size;
    shared->nvs.bytes[shared->key_offset] ^= 0xff;
    boot(fail_boot); /* right-sized blob with an unusable key */
    shared->nvs.bytes[shared->key_offset] ^= 0xff;
    device_id = "020000aabbcc";
    boot(fail_boot); /* copying a different device's NVS does not clone its TLS identity */
    device_id = "020000112233";
    if (!strcmp(shared->nvs.ns, "mirror")) shared->nvs.size = 0;
    boot(first_boot); /* the namespace erased by mirror_config_factory_reset */
    munmap(shared, sizeof(*shared));
    puts("owner identity, recovery and HTTPS authorization: OK");
    return 0;
}
