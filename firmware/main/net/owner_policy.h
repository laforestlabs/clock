#ifndef MIRROR_OWNER_POLICY_H
#define MIRROR_OWNER_POLICY_H

#include <stdbool.h>
#include <stdint.h>

#define OWNER_WINDOW_US INT64_C(90000000)
#define OWNER_PAIR_HOLD_US INT64_C(3000000)
#define OWNER_REVOKE_HOLD_US INT64_C(10000000)
#define OWNER_DEBOUNCE_US INT64_C(50000)
#define OWNER_LIMIT 2

typedef enum { OWNER_NO_ACTION, OWNER_PAIR, OWNER_REVOKE } owner_action_t;
typedef struct {
    bool sampled, armed, sample_down, stable_down;
    int64_t changed_at, pressed_at;
} owner_button_t;

/* A boot-held BOOT strap isn't consent. Observe a stable release first. Use
 * the observed edge times, not the later debounce confirmations, for a hold. */
static inline owner_action_t owner_button_sample(owner_button_t *b, bool down,
                                                  int64_t now)
{
    if (!b->sampled || down != b->sample_down) {
        b->sampled = true;
        b->sample_down = down;
        b->changed_at = now;
    }
    if (now - b->changed_at < OWNER_DEBOUNCE_US) return OWNER_NO_ACTION;
    if (!b->armed) {
        if (!down) b->armed = true;
        return OWNER_NO_ACTION;
    }
    if (down == b->stable_down) return OWNER_NO_ACTION;
    b->stable_down = down;
    if (down) {
        b->pressed_at = b->changed_at;
        return OWNER_NO_ACTION;
    }
    const int64_t held = b->changed_at - b->pressed_at;
    return held >= OWNER_REVOKE_HOLD_US ? OWNER_REVOKE :
           held >= OWNER_PAIR_HOLD_US ? OWNER_PAIR : OWNER_NO_ACTION;
}

/* One display-passkey exchange per physical release, not per connection.
 * A disconnect, bad PIN, second central, or renewed SMP request cannot reset
 * the attempt budget. A new button release cannot extend an in-flight PIN. */
typedef struct {
    int64_t until;
    bool spent;
    uint16_t candidate;
} owner_window_t;

static inline bool owner_window_open(const owner_window_t *w, int64_t now)
{
    return now < w->until;
}

static inline bool owner_window_claim(owner_window_t *w, int64_t now,
                                      uint16_t handle, unsigned owners)
{
    if (w->spent || !owner_window_open(w, now) || owners >= OWNER_LIMIT) return false;
    w->spent = true;
    w->candidate = handle;
    return true;
}

static inline bool owner_window_matches(const owner_window_t *w, int64_t now,
                                        uint16_t handle)
{
    return w->spent && w->candidate == handle && owner_window_open(w, now);
}

#endif
