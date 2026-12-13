/*
 * sntp_time.h - wall clock.
 *
 * The render core never reads a clock; time arrives through ml_model. This is
 * where the device fills that in.
 */
#ifndef MIRROR_SNTP_TIME_H
#define MIRROR_SNTP_TIME_H

#include <stdbool.h>

#include "mirror/model.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Applies the configured timezone and starts periodic SNTP. Returns
 * immediately; the first sync lands a few seconds later. */
void sntp_time_start(void);

/*
 * Fills m->now from the system clock, setting valid only after SNTP has
 * supplied a plausible time this boot. Rendering the unsynced clock
 * would put a confident and completely wrong time on a mirror. Leaving it
 * invalid makes the clock widget show its placeholder instead.
 */
void sntp_time_fill(ml_time *out);

/* Same readiness gate used before opening a provider TLS connection. */
bool sntp_time_is_synced(void);

#ifdef __cplusplus
}
#endif
#endif /* MIRROR_SNTP_TIME_H */
