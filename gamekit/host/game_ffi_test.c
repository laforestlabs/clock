/*
 * game_ffi_test.c - prove the gamekit FFI layer works end to end.
 *
 * Exercises the same calls Dart makes: open, step, button, render. Runs the
 * rally game for 90 ticks, renders a frame, and prints an FNV hash and a
 * small ASCII preview. This is the proof that the symbols Dart binds to do
 * what the game screen expects.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "game_ffi.h"
#include "game_registry.h"

static uint32_t fnv1a(const uint8_t *p, size_t n)
{
    uint32_t h = 0x811c9dc5u;
    for (size_t i = 0; i < n; i++) { h ^= p[i]; h *= 0x01000193u; }
    return h;
}

static void ascii(const uint8_t *rgb, int w, int h)
{
    for (int y = 0; y < h && y < 20; y++) {
        for (int x = 0; x < w; x++) {
            const uint8_t *p = rgb + ((size_t)y * w + x) * 4;
            int lum = (p[0] * 30 + p[1] * 59 + p[2] * 11) / 100;
            const char *c = lum > 160 ? "██" : lum > 80 ? "▓▓" : lum > 24 ? "░░" : "  ";
            fputs(c, stdout);
        }
        fputc('\n', stdout);
    }
}

/* One deterministic pass of a single-player game through the exact FFI calls
 * Dart makes: open, a few button presses per game, step, render. Returns the
 * frame hash, 0 on failure. Each game gets its own small input script so the
 * input path is exercised, not just the tick loop. */
static uint32_t run_game(const char *id, uint32_t seed, bool extra_draw)
{
    ml_game_session *s = ml_game_open(id, 64, 32, seed, 1);
    if (!s) return 0;
    if (extra_draw && !ml_game_render_rgba(s)) {
        ml_game_close(s);
        return 0;
    }

    if (!strcmp(id, "snake")) {
        ml_game_input(s, 1, 1, 1);  /* Down */
        for (int t = 0; t < 20; t++) ml_game_step(s, 33);
        ml_game_input(s, 1, 1, 0);
        ml_game_input(s, 1, 3, 1);  /* Right */
        for (int t = 0; t < 30; t++) ml_game_step(s, 33);
        ml_game_input(s, 1, 3, 0);
        for (int t = 0; t < 40; t++) ml_game_step(s, 33);
    } else if (!strcmp(id, "racer") || !strcmp(id, "cave")) {
        ml_game_input(s, 1, 0, 1);
        ml_game_step(s, 100);
        ml_game_input(s, 1, 0, 0);
        ml_game_input(s, 1, 2, 8192);
        for (int t = 0; t < 20; t++) ml_game_step(s, 25);
        ml_game_input(s, 1, 2, -32768);
        ml_game_input(s, 1, 1, 1);
        ml_game_step(s, 100);
        ml_game_input(s, 1, 1, 0);
    } else if (!strcmp(id, "maze") || !strcmp(id, "gallery") ||
               !strcmp(id, "probe")) {
        int gallery = !strcmp(id, "gallery");
        ml_game_input(s, 1, 3, 1);
        ml_game_step(s, 100);
        ml_game_input(s, 1, 3, 0);
        ml_game_input(s, 1, gallery ? 5 : 4, 16384);
        ml_game_input(s, 1, gallery ? 6 : 5, 0);
        if (gallery) ml_game_input(s, 1, 4, 1);
        for (int t = 0; t < 86; t++) ml_game_step(s, 25);
    } else {
        ml_game_input(s, 1, 1, 1);  /* Rally: move the paddle down. */
        ml_game_step(s, 100);
        ml_game_input(s, 1, 1, 0);
        for (int t = 0; t < 90; t++) ml_game_step(s, 33);
    }

    const uint8_t *rgba = ml_game_render_rgba(s);
    uint32_t h = rgba ? fnv1a(rgba, (size_t)ml_game_rgba_size(s)) : 0;
    ml_game_close(s);
    return h;
}

int main(void)
{
    static const char *const expected_ids[] = {
        "rally", "snake", "probe", "racer", "cave", "maze", "gallery"
    };
    const int expected_count = (int)(sizeof(expected_ids) / sizeof(expected_ids[0]));
    const int ngames = ml_game_count();
    if (ngames != expected_count || ml_fw_game_count() != expected_count) {
        fprintf(stderr, "expected %d games, phone has %d and mirror has %d\n",
                expected_count, ngames, ml_fw_game_count());
        return 1;
    }
    printf("games compiled in: %d\n", ngames);
    for (int i = 0; i < ngames; i++) {
        const char *id = ml_game_id(i);
        const ml_game_vt *game = ml_fw_game_at(i);
        if (!game || strcmp(id, expected_ids[i]) || strcmp(game->id, id) ||
            ml_fw_game_find(id) != game) {
            fprintf(stderr, "expected %s at %d, phone has %s and mirror has %s\n",
                    expected_ids[i], i, id, game ? game->id : "(none)");
            return 1;
        }
        printf("  [%d] %s (%s), max %d players, %d controls: ",
               i, ml_game_name(i), ml_game_id(i),
               ml_game_max_players(i), ml_game_control_count(i));
        for (int c = 0; c < ml_game_control_count(i); c++)
            printf("%s ", ml_game_control_label(i, c));
        printf("\n");
    }

    /* A stale id must not silently open a different game. */
    const char *unknown = "not-in-catalogue";
    ml_game_session *unexpected = ml_game_open(unknown, 64, 32, 1, 1);
    if (unexpected || ml_fw_game_find(unknown)) {
        ml_game_close(unexpected);
        fprintf(stderr, "an unlisted game id was accepted\n");
        return 1;
    }

    /* Open rally at 64x32, 1 player, seed 1. */
    ml_game_session *s = ml_game_open("rally", 64, 32, 1, 1);
    if (!s) { fprintf(stderr, "ml_game_open failed\n"); return 1; }

    printf("session: %dx%d\n", ml_game_width(s), ml_game_height(s));

    /* Feed a few button presses to exercise the input path. */
    ml_game_input(s, 1, 1, 1);  /* player 1, code 1 (Down), pressed */
    for (int t = 0; t < 30; t++) ml_game_step(s, 33);
    ml_game_input(s, 1, 1, 0);  /* release */
    ml_game_input(s, 1, 0, 1);  /* code 0 (Up), pressed */
    for (int t = 0; t < 30; t++) ml_game_step(s, 33);
    ml_game_input(s, 1, 0, 0);  /* release */
    for (int t = 0; t < 30; t++) ml_game_step(s, 33);

    printf("tick after 90 steps: %d\n", ml_game_tick(s));

    /* Render and hash. */
    const uint8_t *rgba = ml_game_render_rgba(s);
    int size = ml_game_rgba_size(s);
    if (!rgba || size <= 0) { fprintf(stderr, "render failed\n"); return 1; }

    uint32_t hash = fnv1a(rgba, (size_t)size);
    printf("rgba size: %d bytes\n", size);
    printf("frame hash: %08x\n", hash);
    printf("--- ASCII preview ---\n");
    ascii(rgba, ml_game_width(s), ml_game_height(s));

    ml_game_close(s);

    /* Every advertised game must open by ID and produce the same panel for
     * the same seed and input, even if one session drew an extra frame. */
    for (int i = 0; i < ngames; i++) {
        const char *id = ml_game_id(i);
        uint32_t a = run_game(id, 7, false);
        uint32_t b = run_game(id, 7, true);
        printf("%-9s 64x32 frame hash: %08x (x2 determinism: %s)\n",
               id, a, a == b && a != 0 ? "MATCH" : "MISMATCH");
        if (a == 0 || a != b) { printf("FAIL\n"); return 1; }
    }

    printf("OK\n");
    return 0;
}