# Plan: stable countdown typography

**Status: implemented and verified on the Pixel 2 and physical Developer 1, 2026-11-20 UTC. Renderer 13; board firmware 0.4.21; original layout restored.**

## Goal and scope

Fix the countdown on Developer 1 changing font size and moving as seconds tick. Change the shared C renderer so an unchanged countdown format has a stable font cut, scale, baseline, alignment origin, separator positions, and digit cells. Only the digits' contents should change.

This requires both fixes:

1. Fit and select the font against stable numeric metrics, not the current second's glyphs.
2. Draw digits with fixed advances, so text and individual fields do not move even when the selected font stays the same.

Apply this to all countdown widgets automatically, including existing saved layouts. No layout migration, new setting, or manual font workaround. Keep ordinary text, clock widgets, dates, weather, icons, and games unchanged. Do not expand this into a general typography redesign or desktop UI work.

## Evidence and handoff state

The user reports the **physical Developer 1 display** is running a countdown whose font changes and bounces every second. Treat that observation as the reproduction; do not spend a new session trying to disprove it.

A **historical host trace**, not a panel capture, used the stock `[0,7,64,18]` countdown on a 64×32 canvas: `display-thin`, Fit, no Auto, center/middle. The stock document also has a ticking clock; compare the countdown in isolation. Neither the trace nor the preset identifies the board's active layout.

| Remaining time | Selected cut | Q8 scale | Text width | Text height | Centered x | Centered y |
|---|---|---:|---:|---:|---:|---:|
| `1d 04:17:25` | `display-thin11` | 256 | 64 | 11 | 0 | 10 |
| `1d 04:17:24` | `display-thin9` | 256 | 61 | 9 | 1 | 11 |
| `1d 04:17:23` | `display-thin11` | 256 | 64 | 11 | 0 | 10 |

Last-known handoff only: Pixel 2 `HT83M1A01006` (Android 11) previously ran a debug APK bundling `0.4.20`; the cached Developer 1 endpoint was `192.168.0.77:80`. These are not current install, connectivity, layout, or board-version evidence. The earlier plan review found no Pixel on ADB/USB, no host mDNS advertisement and no `/dev/video*` capture node. None establishes that the panel is off.

## What the trace explains, and what it does not

- `sample_countdown` formats unpadded days plus `HH:MM:SS`, or just `HH:MM:SS`. Both draw and inspector previously selected against the current string. A family compares widths even without Auto; proportional advances move separators even if the cut never changes.
- In `display-thin11`, `1`, `8`, and `4` have stored widths 4, 6, and 8. A one-day-digit tabular run is 80 px there, 65 in thin9 and 64 in thin8 at 1×. A smaller cut once is correct. Neither a string of `8`s nor a fixed cut is a fix.
- `best_font` ranks **ink height** (bottom minus top plus one), not cell height. In the shipped text cuts each digit together with `:` has the same extrema as every other digit of that cut. Digit-dependent ink scoring is a latent failure mode, not a second observed panel defect.
- The named cut used to bypass coverage when it fit vertically, and Auto scored its seed before checking eligibility. `micro7` lacks `:`. `wx16` covers `0` through `:` but its colon is a water drop. Check **role and repertoire**, including the preference, for countdown only.
- `scale_fits` used exact Q8 height but rounded logical width. At scale 349 a 59 px line advances 80 logical pixels but can touch 81. Alignment by 80 can crop real ink in a roomy box.

## Renderer contract

1. In `core/include/mirror/font.h` and `core/src/font.c`, add `ml_tabular_metrics { int width_1x, digit_cell; }`, `ml_text_measure_tabular(f,s)` and `ml_text_draw_tabular(c,f,x,y,s,color,scale_q8,digit_cell)`. Measure the maximum **stored** represented decimal width once per measured cut. Use it for each decimal slot, real widths for literals including spaces, gaps only between represented glyphs. Null/empty measurement is zero; zero cell draws proportionally. No FFI or layout field.
2. Share the proportional width walk and whole/fractional palette blitters. Draw the original bitmap and stride, centered horizontally without moving y. At whole scales put half the **scaled** extra pixels on the left (odd remainder on right); at fractions do this in Q8 with one continuous pen. Keep normalized scales, plane tint/order and clipping. Multiply possibly negative origins by 256 rather than left-shifting. Round only the final logical advance to nearest. Do not change ellipsis behavior.
3. In `core/src/render.c` feed one `select_font` with `font_sample { text, repertoire, tabular }`, retain `font_choice { font, scale_q8, metrics }`. `choose_font` wraps the old proportional policy (`repertoire=NULL`), including height-only lists. Measure at native size once per candidate evaluation and retain the winner. Skip unused ordinary exact widths and do not scan bitmaps outside Auto scoring. `fit_scale`, `widget_scale` and `scale_fits` consume the native width. Icon and forecast draw/report paths still use proportional icon widths, not text substitution.
4. Use eligibility in `fit_font`, `family_fit`, `family_pick` and Auto's seed and challengers. Exhaust the requested family before global height/shortest fallback; a family name with no usable cut takes the ordinary exact/default (`display24`) path. No eligible countdown face means no ink and NULL reporting. A supported exact cut that fits vertically **stays pinned** without Auto, even if its minimum scale clips horizontally. For a family, rank fitting scaled cell height, taller on ties, preferring the unscaled ladder cut inside the ladder's height range. Auto ranks fitting repertoire ink extents times scale; ties retain the eligible preference. If none fits, use the shortest eligible clipped cut. With Fit off, compare at 1× then apply the pin, even if it crops.
5. Keep floor division, per-face minimum and maximum scale, and `has_smooth` override. Allowing fractional growth does not permit downscaling a face without `downscale`. For numeric fit use `width_1x * scale_q8 <= box.w * 256`; proportional fit keeps nearest-pixel width. Both compare exact height.
6. `resolve_countdown` calls the existing formatter once and supplies actual text for width/drawing. Numeric coverage and ink use `0123456789:` plus `d` and space only when days appear. The dim literal placeholder uses `-:` and proportional width. Use the helper in both `draw_countdown_w` and `ml_widget_resolve_font`; FFI inspectors already delegate. Align numeric width **and height** by outward extent `(units * scale_q8 + 255) / 256`; keep nearest logical metrics for dashes. Preserve expiry at equality and the even-dim/odd-full zero readout. No history, heap, second clock calculation or padded maximum day count.
7. Document in README **Sizing text**: existing countdowns use this automatically. Reflow only for a changed number of day slots, days appearing/disappearing, or placeholder/valid transitions. Clocks, normal text, games and the schema stay unchanged.

## Regression and image checks

`core/test/test_core.c`: retain existing parsing/expiry tests. Isolate a parsed white countdown on black, fixed deadline `1798761600`, `now.epoch_s = deadline − remaining`, with matching second. For whole scales use an independent raw-width/cell/gap oracle and the old proportional single-glyph draw; compare whole raw RGB canvases and row-wise subrectangles. Verify actual width against the box independently of its clip.

| Fixture | Evidence required |
|---|---|
| Stock countdown geometry | Every second from `1d 04:18:00` to `1d 04:16:59`, including the traced ticks; constant cut/scale, baseline, colon and unchanged cells, visibly changing seconds. `1d` versus `4d` must not move the suffix. |
| Thin11 right/bottom `[5,3,124,27]`, 2× | `14:11:14` vs `11:11:14`, origin `(11,8)`, advance 118, replicated ink. Family in `59×11` selects the same cut at pins 1 and 2. Ordinary text and clock `11:11:11` retain width 35 and colons at 10 and 23. |
| Exact thin8 smooth `80×12` | `04:04:04` equals the old blit at 384 Q8, logical advance 71; second colon has partials 46/49 and full 47–48 on row 3. Final `2` on row 9 has equal partials 62/69, full 63–68, black 61/70. Exercise primitive returns too. |
| Exact thin11 Fit | Both narrow/wide digits at `65×22` select 282 Q8 smooth; blocky `117→118` width changes 256→512. At `96×15`, 349 Q8 has fringe `(80,8)`; right alignment translates 15 px preserving column 95. An 80-pixel parent clip removes only the fringe. |
| Auto, fallback and crop | In `128×12`, thin6 at 2× inks 10 rows and thin12 at 1× inks 11. Neither is the Auto winner: `display6` at 2× inks all 12. Compare reported Auto output to independent glyph placements. `micro7` at `23×7`, Auto `wx16` at `20×16`, Auto smooth at `20×4`: eligible non-icon coverage and actual text, including deterministic crop. |
| Thin11 center/middle `[4,2,100,15]` | Two-day-digit, one-day-digit, subday and dash lines: widths 89/80/59/35, x=9/14/24/36, y=4. Check day contractions and next ticks, unset vs unsynced, `D−1,D,D+1,D+2` with zero channels 90/255/90, and return after interleaved shape/style. |

`core/test/fixtures/countdown_auto.c`: link a separate host consumer's immutable registry **before** `libmirrorcore.a`. Three one-plane width-1, gap-1 faces: A spans rows 0..2 across all digits but only `9` inks row 2; B inks 0..1 throughout; taller C lacks `0`. Name B, Auto on, pin 1, `20×4`. Both `11:11:11` and `11:11:19` must report A/256 and move the final ink at x=14 from row 0 to row 2. This discriminates full-repertoire ranking/coverage without changing production fonts. Run both executables from `Makefile.host test`.

Advance render revision 12→13 and firmware `0.4.20`→`0.4.21` (or the next unused revision/patch if the branch advances). Leave `ML_VERSION_STR` alone. Stamp final inputs including tests; `stamp` cannot check freshness. The Android NDK preview and ESP-IDF image compile the same core. From the root:

```sh
set -euo pipefail
env -u MIRROR_UPDATE_GOLDEN make -C core -f Makefile.host test
python3 tools/firmware_version.py stamp
(cd designer && flutter build apk --debug)
python3 tools/firmware_version.py check --staged
apk=designer/build/app/outputs/flutter-apk/app-debug.apk
img=firmware/build/smart_mirror.bin
cmp "$img" designer/assets/firmware/smart_mirror.bin
unzip -p "$apk" assets/flutter_assets/assets/firmware/smart_mirror.bin | cmp "$img" -
```

Require both runners, the new revision, no `NEW` or mismatch among the 40 unrelated digests; leave `digests.txt` untouched. The staged check verifies embedded **version**, the comparisons verify **bytes**. Build with the Android Gradle firmware bundle hook; if scaffolding is absent run `(cd designer && ./setup.sh android)`. Never skip bundling.

## Production acceptance and recovery

1. Use fresh `adb devices -l` and `adb -s "$s" shell getprop ro.product.model` to select the authorized physical Pixel 2. `adb -s "$s" install -r "$apk"`, then `adb -s "$s" shell am start -n com.example.mirror_designer/.MainActivity`. Do not clear app data. Enable Bluetooth and grant scan/location permission. Use Devices → Developer 1 or nearby discovery; resolve current `_smartmirror._tcp` on trusted LAN. Defer any update offer.
2. Match the live BLE **get device** ID to fresh `/api/status.id`. Record `.version`, actual geometry (must match the single 64×32 image), mode/base mode, brightness and flip. Do not interrupt a game/picture or reboot an unbacked-up sole copy. On a reachable LAN use a private directory and check identity before reads/writes:

   ```sh
   umask 077; D=$(mktemp -d)
   get() { curl -fsS --max-time 8 "$B/api/$1"; }
   same() { get status | jq -e --arg id "$ID" '.id == $id' >/dev/null; }
   get status > "$D/before.status"
   jq -e --arg id "$ID" '.id == $id' "$D/before.status" >/dev/null
   same && get layout > "$D/original.json"
   jq -e '.canvas and (.widgets | type=="array")' "$D/original.json"
   jq '.widgets | to_entries[] | select(.value.type=="countdown")' "$D/original.json"
   ```

   Record index/id, rect, style and exact UTC `until`. This is the active parsed layout, **not** original SPIFFS bytes. With phone-only LAN: successful device download → Edit clock → developer **Save as…** to a separate Android document. A local draft/cache/preset is not a backup; BLE cannot download layouts. If authoring data cannot be restored, do not make temporary pushes.
3. OTA only over the identified live Bluetooth link, using the **device-detail offer or Device settings → Update firmware** version guard, not Mirror controls → Update to latest. Require a compatible older version; no force, USB flash, takeover, reset or downgrade. After reboot require a **fresh same-ID** pong or `/api/status.version` equal to the intended firmware. `.core` reports `ML_VERSION_STR`, not `ML_RENDER_VERSION`. Re-read layout, target, mode and geometry.
4. With clock synced, observe the **existing** countdown first for a full minute including `:00→:59`, `1`, `4` and `:25→:24→:23`. Confirm decreasing time, stable cut, baseline, origin and unchanged fields. Capture the Pixel's **device-detail** live preview (polls about every 2 s; not every tick), plus continuous direct/video view of the **physical panel** or contemporaneous owner observation of that sequence. Editor time is mock data. LAN `/api/frame` can corroborate: require `MRF1`, matching dimensions, clock mode, advancing sequence and `16+3*w*h` bytes. A 503 is a missing sample; a frame is not a physical observation.
5. Only if needed and reversible on an identified idle clock, edit a scratch copy's `until` to `$(($(date +%s)+101885))` immediately before upload, or `+20` for zero/blink. Use integer JSON; never set the board clock. If necessary transplant **only** the stock countdown widget into the relevant slot; if none exists use a countdown-only scratch fixture and label it. Preserve canvas/brightness and authored documents.
6. **Arm restoration before the first write**, including errors, timeout or interruption. Check `same` for every PUT of `--data-binary "@$file"` to `$B/api/layout` with JSON content type and 15 s timeout. Require `.ok == true`, inspect `.diag` and re-read the active target. Restore `$D/original.json` to the same board, re-read `$D/restored.json`, require `jq -e -s '.[0] == .[1]' "$D/original.json" "$D/restored.json"`. Verify original target, effective/base mode, flip, brightness and physical display. Phone-only LAN: separate saved docs, bound **Open… → Mirror controls → Push layout**; verified BLE can return a known backup if LAN drops. Retain the private copy until readback/observation, without claiming byte-identical SPIFFS persistence. Leave corrected firmware installed.

## Execution evidence

| Item | Outcome |
|---|---|
| Shared core, regressions and unrelated digests | Passed: engine 13, 2,208 checks, 0 failures; separate Auto registry executable passed. All 40 unrelated digests matched without regeneration. In the isolated stock geometry, `:25 → :24 → :23` reported `display-thin8` at Q8 256 throughout; the whole-minute glyph references and fractional fringe checks passed. |
| Packaged Android firmware version and byte identity | Passed: the Android debug build ran ESP-IDF for ESP32-S3 `0.4.21`. Source stamp `b49e26fe2e6c…`; `check --staged` passed. Both `cmp` checks passed for the 1,419,392-byte image, SHA-256 `4191c0fed620c800b3a21dc90f1c1ba4d6d71d12ce8107a291f8d8357531eed3`. APK: `designer/build/app/outputs/flutter-apk/app-debug.apk`, SHA-256 `36ff2d0d1460fcc994a4a0a0f6b17787936de402a9d6fdea8096663af6db3c97`. |
| Pixel installation and launch | Passed: physical Pixel 2 (`getprop`, USB serial `HT83M1A01006`), `install -r`: `Success`; `am start -W`: `Status: ok`, cold launch. Developer 1 answered on both transports; Bluetooth on and location granted. |
| Developer 1 identity and backup | Fresh Pixel BLE `get device` and LAN `/api/status.id` both returned `e072a1f66570`; mDNS supplied the current endpoint. Board before OTA: `0.4.20`, 64×32, effective/base `clock`, brightness 255, `flip180=false`. Private status and active layout backup in `/tmp/smart-mirror-countdown-jE4HhY/`. Active widget index 1, `countdown`, `[0,6,61,18]`, `display-thin`, center/middle, **no Fit**, `until=1795215600` (2026-11-20 23:00:00 UTC). The layout specifies brightness 200; this is not the live brightness override. |
| Board-reported version after OTA | Passed. Pixel device-detail offered `0.4.20 → 0.4.21` over Bluetooth. After reboot, fresh same-ID `/api/status` reported `0.4.21` (uptime 2 s), original geometry/modes/brightness/flip. The active layout, including its countdown target, equaled the pre-OTA backup **before any fixture push**. |
| Pixel device-detail transitions | Passed on the unchanged owner layout. In 75 seconds, all 55 physical Pixel screenshots (38 distinct times, `19:05:28 → 19:04:13`) matched fixed `display-thin12` 1× glyph positions. The phone sampled `:25 → :23`, not every second. All 112 advancing LAN `MRF1` clock frames (64×32, 6,160 bytes, sequences 188–337) matched the same geometry, including every second `19:05:26 → 19:04:11`, `:25/:24/:23` and `:00/:59`. Only the countdown's white pixels were compared, not the separate title or clock. |
| Physical Developer 1 transitions | The owner watched the original white countdown for a full minute after the verified OTA, including `:25 → :24 → :23` and `:00 → :59`: decreasing time, stable size, baseline, separators and unchanged fields. No camera node was exposed; this is direct owner observation, not inferred from LAN frames. |
| Stock-geometry scratch boundary | With owner approval, only widget 1 was replaced in a private scratch copy. `[0,7,64,18]`, Fit, deadline `1795248993`: 105/105 valid board frames and 52/52 Pixel screenshots matched fixed `display-thin8` at 1×. Board sequence 653–792 included both minute carries and `1d 04:17:25 → :24 → :23`. The owner directly confirmed those transitions stayed still on the panel. |
| Short-target expiry | Only the owner's original widget's `until` changed in this scratch copy (`1795147201`). Board sequence 798–852 showed `00:00:01` becoming `00:00:00`, then alternating full/dim with the identical zero mask (255/22 in the gamma-mapped frames, versus 255/90 in raw core tests). The polling Pixel preview showed zero but did not sample both blink phases. The owner separately confirmed the one-to-zero transition and stationary blink on the physical panel. |
| Restoration | Both fixture PUTs returned `ok:true, diag:[]`; both active JSON readbacks matched. The end check found the expiry fixture still active despite the armed exit handler, so the original was explicitly PUT back to the verified ID. Restore: `ok:true, diag:[]`; `jq` equality of original/restored JSON passed, as did the original target, 64×32, clock/base clock, brightness 255 and flip off. Pixel preview resumed the original readout; the owner confirmed it on the panel. Firmware remains `0.4.21`. This establishes active state, not byte-identical SPIFFS contents. The private backup and captures were retained; no authored document was edited. |

Record missing hardware or observation separately from host/build success. No desktop, simulator, emulator, cached frame or historical trace substitutes for live phone-plus-panel acceptance.
