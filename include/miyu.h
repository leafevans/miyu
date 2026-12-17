/* SPDX-License-Identifier: MPL-2.0 */
/*
 * Miyu C ABI, version 1 (phase 1: lifecycle, ROM loading, frames, input, audio).
 *
 * Build with `zig build`: installs include/miyu.h, the shared library `miyu` and the
 * static library `miyu_static` (on Windows `miyu.dll` + `miyu.lib`, `miyu_static.lib`).
 * The ABI is versioned by MIYU_ABI_VERSION; callers should check miyu_abi_version()
 * at startup and reject a mismatch.
 *
 * Handles are not thread-safe: one thread at a time may use a handle. Each handle owns
 * a copy of the ROM passed to miyu_load_rom. A failed load leaves the previously
 * loaded machine (if any) intact. Strings returned by miyu_last_error() are owned by
 * the handle and remain valid until the next call on that handle (or destroy). Frame
 * pointers are borrowed and valid until the next call that advances or mutates the
 * machine.
 *
 * All returned status codes are stable enum values; miyu_status_string() maps any
 * value to a static English description. Returned pointers are NULL/0/empty only as
 * documented per function.
 */
#ifndef MIYU_H
#define MIYU_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MIYU_ABI_VERSION 1u

/* Status codes (ABI-stable numeric values). */
typedef enum miyu_status {
    MIYU_OK = 0,
    MIYU_ERROR_INVALID_ARGUMENT = 1,
    MIYU_ERROR_OUT_OF_MEMORY = 2,
    MIYU_ERROR_INVALID_MODEL = 3,
    MIYU_ERROR_INVALID_MAPPER = 4,
    MIYU_ERROR_INVALID_ROM = 5,
    MIYU_ERROR_NOT_LOADED = 6,
    MIYU_ERROR_BUFFER_TOO_SMALL = 7,
    MIYU_ERROR_INVALID_SAMPLE_RATE = 8,
    MIYU_ERROR_EMULATION = 9
} miyu_status;

/* Machine model at load time. Values are ABI-stable. */
typedef enum miyu_model {
    MIYU_MODEL_AUTO = 0,
    MIYU_MODEL_GB = 1,
    MIYU_MODEL_GBC = 2,
    MIYU_MODEL_GBC_AUTO = 3,
    MIYU_MODEL_SGB = 4,
    MIYU_MODEL_SGB2 = 5,
    MIYU_MODEL_GBA = 6,
    MIYU_MODEL_MGB = 7,
    MIYU_MODEL_AGB = 8,
    MIYU_MODEL_SCGB = 9,
    MIYU_MODEL_DMG0 = 10,
    MIYU_MODEL_CGB0 = 11,
    MIYU_MODEL_CGBE = 12
} miyu_model;

/* GB unlicensed-board mapper override; MIYU_MAPPER_AUTO uses header detection. */
typedef enum miyu_mapper {
    MIYU_MAPPER_AUTO = 0,
    MIYU_MAPPER_WISDOM_TREE = 1,
    MIYU_MAPPER_SACHEN_MMC1 = 2,
    MIYU_MAPPER_SACHEN_MMC2 = 3,
    MIYU_MAPPER_SINTAX = 4,
    MIYU_MAPPER_BBD = 5,
    MIYU_MAPPER_HITEK = 6,
    MIYU_MAPPER_GGB81 = 7,
    MIYU_MAPPER_LI_CHENG = 8,
    MIYU_MAPPER_PKJD = 9,
    MIYU_MAPPER_NT_OLD1 = 10,
    MIYU_MAPPER_NT_OLD2 = 11,
    MIYU_MAPPER_NT_NEW = 12
} miyu_mapper;

/* Active-high key mask, matching `Core.setKeys`: A, B, Select, Start, Right, Left, Up, Down,
 * R, L. */
#define MIYU_KEY_A (1u << 0)
#define MIYU_KEY_B (1u << 1)
#define MIYU_KEY_SELECT (1u << 2)
#define MIYU_KEY_START (1u << 3)
#define MIYU_KEY_RIGHT (1u << 4)
#define MIYU_KEY_LEFT (1u << 5)
#define MIYU_KEY_UP (1u << 6)
#define MIYU_KEY_DOWN (1u << 7)
#define MIYU_KEY_R (1u << 8)
#define MIYU_KEY_L (1u << 9)

/* Opaque machine handle. */
typedef struct miyu_core miyu_core;

/* Library/ABI metadata. */
uint32_t miyu_abi_version(void);
const char *miyu_version_string(void);
const char *miyu_status_string(miyu_status status);

/* Lifecycle. miyu_destroy(NULL) is a no-op. miyu_create returns NULL on OOM. */
miyu_core *miyu_create(void);
void miyu_destroy(miyu_core *core);

/*
 * Copies rom_len bytes of ROM and constructs the machine. `model` selects the
 * hardware/revision (AUTO follows the cartridge header); `mapper` optionally
 * forces a GB unlicensed board (ignored for GBA, which reports INVALID_MAPPER).
 * On failure the previous machine is untouched and last_error is set.
 */
miyu_status miyu_load_rom(
    miyu_core *core, const uint8_t *rom, size_t rom_len, miyu_model model, miyu_mapper mapper);

/*
 * Resets to post-boot CPU/peripheral state, preserving ROM, battery, RTC and
 * attached host devices. `unix_seconds` stamps RTC battery trailers (0 =
 * epoch). Returns MIYU_ERROR_NOT_LOADED before a successful load.
 */
miyu_status miyu_reset(miyu_core *core, int64_t unix_seconds);

/* Advances to the next nominal frame boundary. */
miyu_status miyu_run_frame(miyu_core *core);

/* Current frame dimensions; 0x0 when no ROM is loaded. */
uint32_t miyu_frame_width(const miyu_core *core);
uint32_t miyu_frame_height(const miyu_core *core);

/*
 * Borrowed BGR555 pixels (red in bits 0..4, green 5..9, blue 10..14),
 * width*height entries. NULL when no ROM is loaded. Valid until the next call
 * that advances/mutates the handle; copy before stepping again.
 */
const uint16_t *miyu_frame_bgr555(const miyu_core *core);

/*
 * Expands the current frame to interleaved RGB24. `out_len` must be at least
 * width*height*3; otherwise MIYU_ERROR_BUFFER_TOO_SMALL. `out` must be
 * non-NULL.
 */
miyu_status miyu_frame_rgb24(miyu_core *core, uint8_t *out, size_t out_len);

/* Active-high key mask input. miyu_set_keys requires a loaded machine; miyu_get_keys is 0
 * if unloaded. */
miyu_status miyu_set_keys(miyu_core *core, uint16_t keys);
uint16_t miyu_get_keys(const miyu_core *core);

/* Audio: interleaved stereo i16, default 48,000 Hz; rate must be 8,000..192,000. */
uint32_t miyu_audio_sample_rate(const miyu_core *core);
miyu_status miyu_set_audio_sample_rate(miyu_core *core, uint32_t rate);
/*
 * Drains up to `frames` stereo frames (2 int16 per frame) into `out` and
 * returns the number written. Returns 0 when unloaded/`frames==0`; a NULL
 * buffer sets last_error and returns 0. Queued audio is discarded when the
 * sample rate changes.
 */
size_t miyu_drain_audio(miyu_core *core, int16_t *out, size_t frames);

/* Last error text for `core` (empty string when none; NULL handle returns ""). */
const char *miyu_last_error(const miyu_core *core);

#ifdef __cplusplus
}
#endif

#endif /* MIYU_H */
