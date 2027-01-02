/* SPDX-License-Identifier: MPL-2.0 */
/* Minimal C consumer for the Miyu C ABI (phases 1-2). Built by `zig build test`. */
#include "miyu.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond) \
    do { \
        if (!(cond)) { \
            fprintf(stderr, "c_abi_smoke: check failed at line %d: %s\n", __LINE__, #cond); \
            return 1; \
        } \
    } while (0)

static int64_t host_now(void *context) {
    if (context != NULL)
        (*(int *)context)++;
    return 946684800;
}

struct log_collector {
    int calls;
    void *context;
    int last_level;
    int last_category;
    char last_message[192];
};

static void on_log(void *context, int level, int category, const char *message) {
    struct log_collector *log = (struct log_collector *)context;
    log->calls++;
    log->context = context;
    log->last_level = level;
    log->last_category = category;
    snprintf(log->last_message, sizeof log->last_message, "%s", message);
}

int main(void) {
    uint8_t rom[0x8000];
    memset(rom, 0, sizeof rom);
    rom[0x100] = 0x18; /* JR -2: stay in a loop */
    rom[0x101] = 0xfe;
    rom[0x147] = 0x03; /* MBC1 + RAM + battery */
    rom[0x149] = 0x02; /* 8 KiB RAM */

    CHECK(miyu_abi_version() == MIYU_ABI_VERSION);
    CHECK(miyu_version_string() != NULL && miyu_version_string()[0] != 0);
    CHECK(strcmp(miyu_status_string(MIYU_OK), "ok") == 0);
    CHECK(strcmp(miyu_status_string((miyu_status)999), "unknown status") == 0);

    miyu_core *core = miyu_create();
    CHECK(core != NULL);
    CHECK(miyu_run_frame(core) == MIYU_ERROR_NOT_LOADED);
    CHECK(miyu_frame_width(core) == 0 && miyu_frame_height(core) == 0);
    CHECK(miyu_frame_bgr555(core) == NULL);
    CHECK(miyu_load_rom(core, NULL, 0, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) ==
          MIYU_ERROR_INVALID_ARGUMENT);
    CHECK(miyu_load_rom(core, rom, 0, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) ==
          MIYU_ERROR_INVALID_ARGUMENT);
    CHECK(miyu_load_rom(core, rom, sizeof rom, (miyu_model)999, MIYU_MAPPER_AUTO) ==
          MIYU_ERROR_INVALID_MODEL);
    CHECK(miyu_load_rom(core, rom, sizeof rom, MIYU_MODEL_GB, (miyu_mapper)999) ==
          MIYU_ERROR_INVALID_MAPPER);
    CHECK(miyu_last_error(core)[0] != 0);

    CHECK(miyu_load_rom(core, rom, sizeof rom, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) == MIYU_OK);
    CHECK(miyu_last_error(core)[0] == 0);
    CHECK(miyu_frame_width(core) == 160 && miyu_frame_height(core) == 144);
    CHECK(miyu_run_frame(core) == MIYU_OK);
    const uint16_t *bgr = miyu_frame_bgr555(core);
    CHECK(bgr != NULL);

    const size_t pixels = 160u * 144u;
    uint8_t *rgb = (uint8_t *)malloc(pixels * 3);
    CHECK(rgb != NULL);
    CHECK(miyu_frame_rgb24(core, rgb, pixels * 3 - 1) == MIYU_ERROR_BUFFER_TOO_SMALL);
    CHECK(miyu_frame_rgb24(core, NULL, pixels * 3) == MIYU_ERROR_INVALID_ARGUMENT);
    CHECK(miyu_frame_rgb24(core, rgb, pixels * 3) == MIYU_OK);
    for (size_t i = 0; i < pixels; i++) {
        uint16_t p = bgr[i];
        for (unsigned c = 0; c < 3; c++) {
            uint8_t v = (uint8_t)((p >> (c * 5)) & 31u);
            uint8_t expanded = (uint8_t)((v << 3) | (v >> 2));
            CHECK(rgb[i * 3 + c] == expanded);
        }
    }
    free(rgb);

    CHECK(miyu_set_keys(core, MIYU_KEY_A | MIYU_KEY_B) == MIYU_OK);
    CHECK(miyu_get_keys(core) == (MIYU_KEY_A | MIYU_KEY_B));
    CHECK(miyu_set_keys(core, 0) == MIYU_OK);
    CHECK(miyu_get_keys(core) == 0);

    CHECK(miyu_audio_sample_rate(core) == 48000);
    CHECK(miyu_set_audio_sample_rate(core, 22050) == MIYU_OK);
    CHECK(miyu_audio_sample_rate(core) == 22050);
    CHECK(miyu_set_audio_sample_rate(core, 100) == MIYU_ERROR_INVALID_SAMPLE_RATE);
    CHECK(miyu_set_audio_sample_rate(core, 48000) == MIYU_OK);
    int16_t audio[512 * 2];
    CHECK(miyu_drain_audio(core, audio, 512) <= 512);
    CHECK(miyu_drain_audio(core, audio, 0) == 0);
    CHECK(miyu_last_error(core)[0] == 0);
    CHECK(miyu_set_audio_sample_rate(core, 100) == MIYU_ERROR_INVALID_SAMPLE_RATE);
    CHECK(miyu_last_error(core)[0] != 0);
    CHECK(miyu_drain_audio(core, audio, 0) == 0);
    CHECK(miyu_last_error(core)[0] == 0);
    CHECK(miyu_drain_audio(core, NULL, 512) == 0);
    CHECK(miyu_last_error(core)[0] != 0);

    CHECK(miyu_reset(core, 0) == MIYU_OK);
    CHECK(miyu_run_frame(core) == MIYU_OK);

    /* A failed reload leaves the previous machine runnable. */
    CHECK(miyu_load_rom(core, rom, sizeof rom, (miyu_model)999, MIYU_MAPPER_AUTO) ==
          MIYU_ERROR_INVALID_MODEL);
    CHECK(miyu_run_frame(core) == MIYU_OK);
    CHECK(miyu_last_error(core)[0] == 0);

    /* Phase 2: battery images, snapshots, BIOS boot and RTC controls. */
    CHECK(miyu_battery_size(core) == 8192);
    CHECK(miyu_save_size(core) == 8192);
    CHECK(miyu_battery_ptr(core) != NULL);
    CHECK(miyu_set_save_kind(core, MIYU_SAVE_SRAM) == MIYU_ERROR_SAVE_OVERRIDE);
    CHECK(miyu_set_save_kind(core, (miyu_save_kind)99) == MIYU_ERROR_INVALID_SAVE_KIND);
    uint8_t battery[8192];
    for (size_t i = 0; i < sizeof battery; i++)
        battery[i] = (uint8_t)(i * 13u + 7u);
    uint8_t readback[8192];
    CHECK(miyu_write_battery(core, battery, sizeof battery) == MIYU_OK);
    CHECK(miyu_read_battery(core, readback, sizeof readback) == MIYU_OK);
    CHECK(memcmp(battery, readback, sizeof battery) == 0);
    CHECK(miyu_read_battery(core, readback, sizeof readback - 1) == MIYU_ERROR_INVALID_SAVE_SIZE);
    uint8_t save_image[8192];
    CHECK(miyu_write_save(core, save_image, sizeof save_image, 1000) == MIYU_OK);
    CHECK(memcmp(save_image, battery, sizeof battery) == 0);
    memset(readback, 0, sizeof readback);
    CHECK(miyu_write_battery(core, readback, sizeof readback) == MIYU_OK);
    CHECK(miyu_load_save(core, save_image, sizeof save_image, 1001) == MIYU_OK);
    CHECK(miyu_read_battery(core, readback, sizeof readback) == MIYU_OK);
    CHECK(memcmp(battery, readback, sizeof battery) == 0);

    uint8_t rgb_before[160 * 144 * 3];
    CHECK(miyu_frame_rgb24(core, rgb_before, sizeof rgb_before) == MIYU_OK);
    size_t state_len = 0;
    CHECK(miyu_save_state(core, NULL, 0, &state_len) == MIYU_ERROR_BUFFER_TOO_SMALL);
    CHECK(state_len > 0);
    uint8_t *state = (uint8_t *)malloc(state_len);
    CHECK(state != NULL);
    size_t written = 0;
    CHECK(miyu_save_state(core, state, 7, &written) == MIYU_ERROR_BUFFER_TOO_SMALL);
    CHECK(written == state_len);
    CHECK(miyu_save_state(core, state, state_len, &written) == MIYU_OK);
    CHECK(written == state_len);
    CHECK(miyu_run_frame(core) == MIYU_OK);
    CHECK(miyu_run_frame(core) == MIYU_OK);
    CHECK(miyu_load_state(core, state, state_len) == MIYU_OK);
    uint8_t rgb_after[160 * 144 * 3];
    CHECK(miyu_frame_rgb24(core, rgb_after, sizeof rgb_after) == MIYU_OK);
    CHECK(memcmp(rgb_before, rgb_after, sizeof rgb_before) == 0);
    state[0] ^= 1;
    CHECK(miyu_load_state(core, state, state_len) == MIYU_ERROR_INVALID_STATE);
    CHECK(miyu_run_frame(core) == MIYU_OK);
    free(state);

    uint8_t bios[256] = {0};
    CHECK(miyu_boot_rom(core, rom, sizeof rom, bios, sizeof bios, MIYU_MODEL_GB,
                        MIYU_MAPPER_AUTO) == MIYU_OK);
    CHECK(miyu_run_frame(core) == MIYU_OK);
    CHECK(miyu_boot_rom(core, rom, sizeof rom, bios, 10, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) ==
          MIYU_ERROR_INVALID_BIOS);
    CHECK(miyu_run_frame(core) == MIYU_OK);
    CHECK(miyu_load_rom(core, rom, sizeof rom, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) == MIYU_OK);

    CHECK(miyu_set_rtc_time(core, 946684800) == MIYU_ERROR_RTC_UNAVAILABLE);
    CHECK(miyu_set_rtc_utc_offset_minutes(core, 60) == MIYU_ERROR_RTC_UNAVAILABLE);
    CHECK(miyu_set_rtc_host_clock(core, host_now, NULL) == MIYU_ERROR_RTC_UNAVAILABLE);

    uint8_t gba_rom[0x200] = {0};
    memcpy(gba_rom + 0x100, "SIIRTC_V", 8);
    gba_rom[0] = 0xfe; /* B self */
    gba_rom[1] = 0xff;
    gba_rom[2] = 0xff;
    gba_rom[3] = 0xea;
    CHECK(miyu_load_rom(core, gba_rom, sizeof gba_rom, MIYU_MODEL_GBA, MIYU_MAPPER_AUTO) ==
          MIYU_OK);
    CHECK(miyu_set_rtc_time(core, 946684800) == MIYU_OK);
    CHECK(miyu_set_rtc_time(core, 0) == MIYU_ERROR_INVALID_RTC_TIME);
    CHECK(miyu_set_rtc_utc_offset_minutes(core, 60) == MIYU_OK);
    CHECK(miyu_set_rtc_utc_offset_minutes(core, 900) == MIYU_ERROR_INVALID_RTC_OFFSET);
    int clock_calls = 0;
    CHECK(miyu_set_rtc_host_clock(core, host_now, &clock_calls) == MIYU_OK);
    CHECK(clock_calls >= 1);
    CHECK(miyu_set_rtc_host_clock(core, NULL, NULL) == MIYU_OK);
    CHECK(miyu_set_save_kind(core, MIYU_SAVE_FLASH128) == MIYU_OK);
    CHECK(miyu_battery_size(core) == 131072);
    CHECK(miyu_save_size(core) == 131088);
    CHECK(miyu_run_frame(core) == MIYU_OK);
    CHECK(miyu_set_save_kind(core, MIYU_SAVE_SRAM) == MIYU_ERROR_SAVE_OVERRIDE);

    /* e-Reader and host device inputs. */
    CHECK(miyu_load_rom(core, rom, sizeof rom, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) == MIYU_OK);
    uint8_t card[1308] = {0};
    CHECK(miyu_queue_ereader_card(core, card, sizeof card) == MIYU_ERROR_EXPECTED_EREADER);
    uint16_t colors[4] = {0x7fff, 0x56b5, 0x294a, 0x0000};
    CHECK(miyu_set_tilt(core, 0x8100, 0x8200) == MIYU_OK);
    CHECK(miyu_set_gyro(core, 100) == MIYU_OK);
    CHECK(miyu_set_solar(core, 9) == MIYU_OK);
    CHECK(miyu_set_sgb_border(core, 1) == MIYU_OK);
    CHECK(miyu_set_dmg_palette(core, colors) == MIYU_OK);
    CHECK(miyu_set_dmg_palette(core, NULL) == MIYU_ERROR_INVALID_ARGUMENT);

    uint8_t ereader_rom[0x200] = {0};
    memcpy(ereader_rom + 0xAC, "PEAJ", 4);
    ereader_rom[0] = 0xfe; /* B self */
    ereader_rom[1] = 0xff;
    ereader_rom[2] = 0xff;
    ereader_rom[3] = 0xea;
    CHECK(miyu_load_rom(core, ereader_rom, sizeof ereader_rom, MIYU_MODEL_GBA, MIYU_MAPPER_AUTO) ==
          MIYU_OK);
    CHECK(miyu_queue_ereader_card(core, card, sizeof card) == MIYU_OK);
    CHECK(miyu_queue_ereader_card(core, card, 10) == MIYU_ERROR_INVALID_CARD);
    uint8_t tiny_png[3] = {1, 2, 3};
    CHECK(miyu_queue_ereader_png(core, tiny_png, sizeof tiny_png, NULL) == MIYU_ERROR_INVALID_PNG);
    CHECK(miyu_queue_ereader_card(core, card, sizeof card) == MIYU_OK);
    CHECK(miyu_set_tilt(core, 0x3a0, 0x3a0) == MIYU_OK);
    CHECK(miyu_set_gyro(core, 1200) == MIYU_OK);
    CHECK(miyu_set_solar(core, 9) == MIYU_OK);
    CHECK(miyu_rumble(core) == 0 || miyu_rumble(core) == 1);
    CHECK(miyu_set_sgb_border(core, 0) == MIYU_OK);
    CHECK(miyu_set_dmg_palette(core, colors) == MIYU_ERROR_INVALID_MODEL);

    /* Memory blocks, runtime cheats and host controls. */
    CHECK(miyu_load_rom(core, rom, sizeof rom, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) == MIYU_OK);
    CHECK(miyu_memory_block_count(core) > 0);
    uint8_t *wram = NULL;
    size_t block_count = miyu_memory_block_count(core);
    for (size_t i = 0; i < block_count; i++) {
        miyu_memory_block block;
        CHECK(miyu_memory_block_get(core, i, &block) == MIYU_OK);
        CHECK(block.ptr != NULL && block.length > 0);
        if (block.start == 0xC000u) {
            CHECK(block.length == 0x2000u);
            CHECK((block.flags & MIYU_MEMORY_SYSTEM_RAM) != 0);
            wram = (uint8_t *)(uintptr_t)block.ptr;
        }
    }
    CHECK(wram != NULL);
    CHECK(miyu_cheat_add(core, "not a code") == MIYU_ERROR_INVALID_CHEAT);
    CHECK(miyu_cheat_add(core, "C000:42") == MIYU_OK);
    wram[0] = 0;
    CHECK(miyu_run_frame(core) == MIYU_OK);
    CHECK(wram[0] == 0x42);
    CHECK(miyu_cheat_clear(core) == MIYU_OK);
    wram[0] = 0;
    CHECK(miyu_run_frame(core) == MIYU_OK);
    CHECK(wram[0] == 0);
    CHECK(miyu_gb_palette_count() == 48);
    CHECK(miyu_gb_palette_name(0) != NULL && strcmp(miyu_gb_palette_name(0), "Grayscale") == 0);
    CHECK(miyu_gb_palette_name(48) == NULL);
    CHECK(miyu_set_gb_palette(core, "DMG Green") == MIYU_OK);
    CHECK(miyu_set_gb_palette(core, "No Such Palette") == MIYU_ERROR_INVALID_ARGUMENT);
    CHECK(miyu_set_allow_opposing_directions(core, 0) == MIYU_OK);
    CHECK(miyu_set_allow_opposing_directions(core, 1) == MIYU_OK);
    CHECK(miyu_set_idle_optimization(core, MIYU_IDLE_KNOWN) == MIYU_OK);
    CHECK(miyu_set_idle_optimization(core, MIYU_IDLE_OFF) == MIYU_OK);
    CHECK(miyu_set_idle_optimization(core, MIYU_IDLE_AUTO) == MIYU_OK);
    CHECK(miyu_set_gbp_detection(core, 1) == MIYU_OK);
    CHECK(miyu_boot_to_entry(core, 0) == MIYU_OK);

    /* Log callback: INFO load records, ERROR failures, level filter and context. */
    struct log_collector log = {0};
    CHECK(miyu_set_log_callback(core, on_log, &log) == MIYU_OK);
    CHECK(miyu_set_log_level(core, MIYU_LOG_LEVEL_INFO) == MIYU_OK);
    CHECK(miyu_load_rom(core, rom, sizeof rom, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) == MIYU_OK);
    CHECK(log.calls == 1 && log.context == &log);
    CHECK(log.last_level == MIYU_LOG_LEVEL_INFO && log.last_category == MIYU_LOG_CATEGORY_CORE);
    CHECK(strstr(log.last_message, "loaded") != NULL);
    CHECK(miyu_set_log_level(core, MIYU_LOG_LEVEL_ERROR) == MIYU_OK);
    CHECK(miyu_load_rom(core, rom, sizeof rom, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) == MIYU_OK);
    CHECK(log.calls == 1);
    CHECK(miyu_set_save_kind(core, (miyu_save_kind)99) == MIYU_ERROR_INVALID_SAVE_KIND);
    CHECK(log.calls == 2 && log.last_level == MIYU_LOG_LEVEL_ERROR);
    CHECK(log.last_category == MIYU_LOG_CATEGORY_SAVE);
    CHECK(strcmp(log.last_message, miyu_last_error(core)) == 0);
    CHECK(miyu_set_log_level(core, (miyu_log_level)99) == MIYU_ERROR_INVALID_LOG_LEVEL);
    CHECK(log.calls == 3 && log.last_category == MIYU_LOG_CATEGORY_SYSTEM);
    CHECK(miyu_set_log_callback(core, NULL, NULL) == MIYU_OK);
    CHECK(miyu_set_rtc_time(core, 946684800) == MIYU_ERROR_RTC_UNAVAILABLE);
    CHECK(log.calls == 3);
    CHECK(strstr(miyu_last_error(core), "RTC") != NULL);

    miyu_destroy(core);
    miyu_destroy(NULL);
    printf("C ABI smoke: OK\n");
    return 0;
}
