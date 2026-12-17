/* SPDX-License-Identifier: MPL-2.0 */
/* Minimal C consumer for the phase-1 Miyu C ABI. Built by `zig build test`. */
#include "miyu.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond)                                                            \
  do {                                                                         \
    if (!(cond)) {                                                             \
      fprintf(stderr, "c_abi_smoke: check failed at line %d: %s\n", __LINE__,  \
              #cond);                                                          \
      return 1;                                                                \
    }                                                                          \
  } while (0)

int main(void) {
  uint8_t rom[0x8000];
  memset(rom, 0, sizeof rom);
  rom[0x100] = 0x18; /* JR -2: stay in a loop */
  rom[0x101] = 0xfe;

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
  CHECK(miyu_load_rom(core, rom, sizeof rom, (miyu_model)999,
                      MIYU_MAPPER_AUTO) == MIYU_ERROR_INVALID_MODEL);
  CHECK(miyu_load_rom(core, rom, sizeof rom, MIYU_MODEL_GB, (miyu_mapper)999) ==
        MIYU_ERROR_INVALID_MAPPER);
  CHECK(miyu_last_error(core)[0] != 0);

  CHECK(miyu_load_rom(core, rom, sizeof rom, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) ==
        MIYU_OK);
  CHECK(miyu_last_error(core)[0] == 0);
  CHECK(miyu_frame_width(core) == 160 && miyu_frame_height(core) == 144);
  CHECK(miyu_run_frame(core) == MIYU_OK);
  const uint16_t *bgr = miyu_frame_bgr555(core);
  CHECK(bgr != NULL);

  const size_t pixels = 160u * 144u;
  uint8_t *rgb = (uint8_t *)malloc(pixels * 3);
  CHECK(rgb != NULL);
  CHECK(miyu_frame_rgb24(core, rgb, pixels * 3 - 1) ==
        MIYU_ERROR_BUFFER_TOO_SMALL);
  CHECK(miyu_frame_rgb24(core, NULL, pixels * 3) ==
        MIYU_ERROR_INVALID_ARGUMENT);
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
  CHECK(miyu_set_audio_sample_rate(core, 100) ==
        MIYU_ERROR_INVALID_SAMPLE_RATE);
  CHECK(miyu_set_audio_sample_rate(core, 48000) == MIYU_OK);
  int16_t audio[512 * 2];
  CHECK(miyu_drain_audio(core, audio, 512) <= 512);
  CHECK(miyu_drain_audio(core, audio, 0) == 0);
  CHECK(miyu_drain_audio(core, NULL, 512) == 0);
  CHECK(miyu_last_error(core)[0] != 0);

  CHECK(miyu_reset(core, 0) == MIYU_OK);
  CHECK(miyu_run_frame(core) == MIYU_OK);

  /* A failed reload leaves the previous machine runnable. */
  CHECK(miyu_load_rom(core, rom, sizeof rom, (miyu_model)999,
                      MIYU_MAPPER_AUTO) == MIYU_ERROR_INVALID_MODEL);
  CHECK(miyu_run_frame(core) == MIYU_OK);
  CHECK(miyu_last_error(core)[0] == 0);

  miyu_destroy(core);
  miyu_destroy(NULL);
  printf("C ABI smoke: OK\n");
  return 0;
}
