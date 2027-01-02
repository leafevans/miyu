/* SPDX-License-Identifier: MPL-2.0 */
/*
 * Miyu C ABI, version 1 (lifecycle, ROM/BIOS loading, frames, input, audio, saves,
 * snapshots, RTC, e-Reader/devices and logging).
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
    MIYU_ERROR_EMULATION = 9,
    MIYU_ERROR_INVALID_BIOS = 10,
    MIYU_ERROR_RTC_UNAVAILABLE = 11,
    MIYU_ERROR_INVALID_RTC_TIME = 12,
    MIYU_ERROR_INVALID_RTC_OFFSET = 13,
    MIYU_ERROR_INVALID_SAVE_SIZE = 14,
    MIYU_ERROR_INVALID_SAVE_KIND = 15,
    MIYU_ERROR_SAVE_OVERRIDE = 16,
    MIYU_ERROR_INVALID_SAVE_DATA = 17,
    MIYU_ERROR_INVALID_STATE = 18,
    MIYU_ERROR_EXPECTED_EREADER = 19,
    MIYU_ERROR_INVALID_CARD = 20,
    MIYU_ERROR_INVALID_PNG = 21,
    MIYU_ERROR_UNSUPPORTED_PNG = 22,
    MIYU_ERROR_INVALID_REGION = 23,
    MIYU_ERROR_IMAGE_TOO_SMALL = 24,
    MIYU_ERROR_CARD_QUEUE_FULL = 25,
    MIYU_ERROR_INVALID_LOG_LEVEL = 26,
    MIYU_ERROR_INVALID_CHEAT = 27,
    MIYU_ERROR_BOOT_TIMEOUT = 28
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

/* GBA save chip override; AUTO uses ROM/detection. Values are ABI-stable. */
typedef enum miyu_save_kind {
    MIYU_SAVE_AUTO = 0,
    MIYU_SAVE_NONE = 1,
    MIYU_SAVE_SRAM = 2,
    MIYU_SAVE_SRAM64 = 3,
    MIYU_SAVE_FLASH64 = 4,
    MIYU_SAVE_FLASH128 = 5,
    MIYU_SAVE_EEPROM512 = 6,
    MIYU_SAVE_EEPROM8K = 7
} miyu_save_kind;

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

/* GBA idle-loop policy, matching mGBA's idleOptimization option semantics. */
typedef enum miyu_idle_mode {
    MIYU_IDLE_AUTO = 0,  /* detect idle loops automatically */
    MIYU_IDLE_KNOWN = 1, /* use the per-game known address; no auto-detection */
    MIYU_IDLE_OFF = 2    /* never park on idle loops */
} miyu_idle_mode;

/* Memory-block flags returned by miyu_memory_block_get(). */
typedef enum miyu_memory_flag {
    MIYU_MEMORY_CONST = 1u << 0,
    MIYU_MEMORY_SYSTEM_RAM = 1u << 1,
    MIYU_MEMORY_VIDEO_RAM = 1u << 2,
    MIYU_MEMORY_SAVE_RAM = 1u << 3
} miyu_memory_flag;

/* A borrowed guest-memory region. `ptr` points at the first byte of `start`
 * (`length` bytes); `select` is an address mirror mask (0 = none). */
typedef struct miyu_memory_block {
    const uint8_t *ptr;
    uint32_t start;
    uint32_t length;
    uint32_t select;
    uint32_t flags;
} miyu_memory_block;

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
 * Copies rom_len bytes of ROM and builds the machine. `model` selects
 * hardware/revision. AUTO recognizes only the Game Boy family from the cartridge
 * header and never selects GBA; pass MIYU_MODEL_GBA for GBA content. `mapper`
 * optionally forces a GB unlicensed board (ignored for GBA, which reports
 * INVALID_MAPPER).
 * On failure the previous machine is left untouched and last_error is set.
 */
miyu_status miyu_load_rom(
    miyu_core *core, const uint8_t *rom, size_t rom_len, miyu_model model, miyu_mapper mapper);

/*
 * Like miyu_load_rom, but copies and boots from `firmware` (exact model BIOS size;
 * AUTO picks a known firmware model). Invalid length reports INVALID_BIOS. On
 * failure the previous machine remains loaded. miyu_reset restarts from firmware.
 */
miyu_status miyu_boot_rom(miyu_core *core,
                          const uint8_t *rom,
                          size_t rom_len,
                          const uint8_t *firmware,
                          size_t firmware_len,
                          miyu_model model,
                          miyu_mapper mapper);

/*
 * Resets to post-boot CPU/peripheral state, keeping ROM, battery, RTC and
 * attached host devices. `unix_seconds` stamps RTC battery trailers (0 = epoch).
 * Returns MIYU_ERROR_NOT_LOADED before a successful load.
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
 * returns the number written. Returns 0 when unloaded/`frames==0`; those
 * calls clear last_error. A NULL buffer sets last_error and returns 0. Queued
 * audio is discarded when the sample rate changes.
 */
size_t miyu_drain_audio(miyu_core *core, int16_t *out, size_t frames);

/* Last error text for `core` (empty string when none; NULL handle returns ""). */
const char *miyu_last_error(const miyu_core *core);

/*
 * Runtime cheats. `miyu_cheat_add` accepts newline-separated GBA or GB code
 * lines (auto-detected); each call is atomic: any malformed, mixed-platform,
 * oversized or static-ROM-patch code returns INVALID_CHEAT and leaves the
 * active set unchanged. Requires a loaded machine. `miyu_cheat_clear` empties
 * the set (OK even when unloaded). Cheats persist across miyu_reset, are
 * cleared when a different ROM is loaded, and are not part of snapshots.
 */
miyu_status miyu_cheat_clear(miyu_core *core);
miyu_status miyu_cheat_add(miyu_core *core, const char *code);

/*
 * Guest memory blocks for frontends/debuggers. Blocks are ordered per
 * platform and stable until the next successful load/boot or destroy;
 * miyu_reset keeps the backing arrays but callers must re-query. `count`
 * returns 0 when unloaded; an out-of-range index or NULL out returns
 * INVALID_ARGUMENT. Regions that change layout at runtime (GBX, MBC6 flash)
 * are not enumerated.
 */
size_t miyu_memory_block_count(const miyu_core *core);
miyu_status miyu_memory_block_get(const miyu_core *core, size_t index, miyu_memory_block *out);

/*
 * Runs the boot firmware until the cartridge entry point (GBA PC 0x08000000;
 * GB PC 0x100 with the boot ROM unmapped), or until `max_cycles` have
 * elapsed (BOOT_TIMEOUT, state left as-is). Requires a loaded machine.
 */
miyu_status miyu_boot_to_entry(miyu_core *core, uint64_t max_cycles);

/* Host controls. All are host-local and not serialized into snapshots. */
miyu_status miyu_set_gbp_detection(miyu_core *core, int enabled);
miyu_status miyu_set_idle_optimization(miyu_core *core, miyu_idle_mode mode);
miyu_status miyu_set_allow_opposing_directions(miyu_core *core, int enabled);

/* Built-in GB palette presets (4 DMG tints + 44 CGB/SGB presets). Names are
 * static; miyu_set_gb_palette needs a GB-family machine (GBA -> INVALID_MODEL)
 * and rejects unknown names with INVALID_ARGUMENT. */
size_t miyu_gb_palette_count(void);
const char *miyu_gb_palette_name(size_t index);
miyu_status miyu_set_gb_palette(miyu_core *core, const char *name);

/*
 * Save type and battery/snapshot persistence. GBA save kind must be set before
 * the first step (GB and late calls report SAVE_OVERRIDE). Battery functions
 * take raw bytes at exact miyu_battery_size() lengths; save functions add the
 * standard RTC trailer at miyu_save_size() lengths (`now` = Unix seconds).
 * miyu_save_state writes MIYU snapshot format v3 (independent of
 * MIYU_ABI_VERSION; miyu_load_state still accepts legacy v1/v2 snapshots): pass
 * out=NULL (or smaller capacity) to query the required
 * *out_len (returns BUFFER_TOO_SMALL). A failed load leaves state/battery intact.
 */
miyu_status miyu_set_save_kind(miyu_core *core, miyu_save_kind kind);
size_t miyu_battery_size(const miyu_core *core);
/*
 * Live battery bytes when the raw battery is contiguous, length
 * miyu_battery_size(): every GBA save kind, and GB cartridges whose battery is
 * only cartridge SRAM (everything except MBC6 with its separate 1 MiB external
 * flash). The pointer stays valid until the core is destroyed or a different
 * ROM loads; frontend writes take effect immediately. Returns NULL when
 * unloaded, when the battery is empty, or when it spans separate SRAM and flash
 * buffers (GB MBC6).
 */
uint8_t *miyu_battery_ptr(miyu_core *core);
size_t miyu_save_size(const miyu_core *core);
miyu_status miyu_read_battery(miyu_core *core, uint8_t *out, size_t out_len);
miyu_status miyu_write_battery(miyu_core *core, const uint8_t *data, size_t data_len);
miyu_status miyu_write_save(miyu_core *core, uint8_t *out, size_t out_len, int64_t unix_seconds);
miyu_status
miyu_load_save(miyu_core *core, const uint8_t *data, size_t data_len, int64_t unix_seconds);
miyu_status miyu_save_state(miyu_core *core, uint8_t *out, size_t out_capacity, size_t *out_len);
miyu_status miyu_load_state(miyu_core *core, const uint8_t *data, size_t data_len);

/* GBA SIIRTC and MBC3 RTC controls; GBA-only time/offset errors are RTC_UNAVAILABLE. */
miyu_status miyu_set_rtc_time(miyu_core *core, int64_t unix_seconds);
miyu_status miyu_set_rtc_utc_offset_minutes(miyu_core *core, int32_t minutes);
/* Optional host wall-clock source: return Unix seconds; NULL clears it. */
typedef int64_t (*miyu_rtc_host_clock_fn)(void *context);
miyu_status miyu_set_rtc_host_clock(miyu_core *core, miyu_rtc_host_clock_fn clock, void *context);

/*
 * e-Reader: enqueue raw card bytes, or scan a PNG into the dot queue.
 * By default scans whole image; set region_* for a pre-aligned rectified block.
 * Zero threshold/ink_percent default to 128/50.
 * Errors: EXPECTED_EREADER, INVALID_CARD, INVALID_PNG, UNSUPPORTED_PNG,
 * INVALID_REGION, IMAGE_TOO_SMALL, CARD_QUEUE_FULL, INVALID_ARGUMENT (range).
 */
typedef struct miyu_ereader_scan_options {
    uint32_t region_x;
    uint32_t region_y;
    uint32_t region_width;
    uint32_t region_height;
    uint32_t threshold;   /* 0 = default 128 */
    uint32_t ink_percent; /* 0 = default 50 */
} miyu_ereader_scan_options;
miyu_status miyu_queue_ereader_card(miyu_core *core, const uint8_t *data, size_t data_len);
miyu_status miyu_queue_ereader_png(miyu_core *core,
                                   const uint8_t *png,
                                   size_t png_len,
                                   const miyu_ereader_scan_options *options);

/*
 * Host device inputs. Tilt/gyro/solar/SGB-border follow Core semantics:
 * hardware without that sensor ignores the call (still MIYU_OK). Rumble
 * returns 1 when the motor is active, else 0 (0 when unloaded). DMG palette
 * takes four BGR555 colors and needs a GB-family machine (GBA → INVALID_MODEL).
 */
miyu_status miyu_set_tilt(miyu_core *core, uint16_t x, uint16_t y);
miyu_status miyu_set_gyro(miyu_core *core, uint16_t rate);
miyu_status miyu_set_solar(miyu_core *core, uint8_t light);
int miyu_rumble(const miyu_core *core);
miyu_status miyu_set_sgb_border(miyu_core *core, int enabled);
miyu_status miyu_set_dmg_palette(miyu_core *core, const uint16_t *colors);

/*
 * Logging. Calls emit records synchronously on the caller thread: ERROR for
 * failed operations (same text as miyu_last_error) and INFO for successful
 * ROM/BIOS loads and snapshot restores. Without a callback nothing is printed.
 * Levels/categories mirror the Zig Logger; default level is INFO. The callback
 * context is borrowed and the message is valid only during the callback. Don't
 * destroy or re-enter the same handle from inside the callback.
 */
typedef enum miyu_log_level {
    MIYU_LOG_LEVEL_ERROR = 0,
    MIYU_LOG_LEVEL_WARN = 1,
    MIYU_LOG_LEVEL_INFO = 2,
    MIYU_LOG_LEVEL_DEBUG = 3,
    MIYU_LOG_LEVEL_TRACE = 4
} miyu_log_level;

typedef enum miyu_log_category {
    MIYU_LOG_CATEGORY_CORE = 0,
    MIYU_LOG_CATEGORY_CLI = 1,
    MIYU_LOG_CATEGORY_CONFIG = 2,
    MIYU_LOG_CATEGORY_MEDIA = 3,
    MIYU_LOG_CATEGORY_INPUT = 4,
    MIYU_LOG_CATEGORY_VIDEO = 5,
    MIYU_LOG_CATEGORY_AUDIO = 6,
    MIYU_LOG_CATEGORY_SAVE = 7,
    MIYU_LOG_CATEGORY_RTC = 8,
    MIYU_LOG_CATEGORY_EREADER = 9,
    MIYU_LOG_CATEGORY_CHEATS = 10,
    MIYU_LOG_CATEGORY_SCRIPT = 11,
    MIYU_LOG_CATEGORY_DEBUGGER = 12,
    MIYU_LOG_CATEGORY_SEARCH = 13,
    MIYU_LOG_CATEGORY_GDB = 14,
    MIYU_LOG_CATEGORY_SYSTEM = 15
} miyu_log_category;

typedef void (*miyu_log_callback_fn)(void *context, int level, int category, const char *message);
miyu_status miyu_set_log_callback(miyu_core *core, miyu_log_callback_fn callback, void *context);
miyu_status miyu_set_log_level(miyu_core *core, miyu_log_level level);

#ifdef __cplusplus
}
#endif

#endif /* MIYU_H */
