# Miyu

[English](README.md) · 简体中文

用 Zig 0.17.1 编写的无界面 GB、GBC 与 GBA 模拟器，提供 Zig 库、CLI 与无头 libretro 核心适配层（不内置桌面前端）；不分发 ROM 或固件。

## 快速开始

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

测试无需外部 ROM。第二条命令导出第 30 帧（CLI 默认运行一帧并跳过 BIOS 启动）。

## CLI

`miyu [options] auto|gb|gbc|gbc_auto|sgb|sgb2|gba ROM [frames] [output.ppm|output.png]`

`auto` 根据卡带头或已知启动 BIOS 选择 Game Boy 家族；`gb`/`gbc` 强制对应模式，`gbc_auto` 在 CGB 与 DMG 兼容模式间选择，`sgb`/`sgb2` 启用 Super Game Boy ICD2（256×224），`gba` 选择 Game Boy Advance。修订型号 `mgb`、`agb`、`scgb`、`dmg0`、`cgb0`、`cgbe` 也可用。`auto` 不会选择 GBA（无固件时请显式用 `gba`），`gbc_auto` 不会选择 SGB。

CLI 共 **38 个选项**：

| 参数 | 用途 |
| --- | --- |
| `--bios FILE` | 从本地固件启动后再计帧。 |
| `--patch FILE` | 在内存中应用 IPS、UPS 或 BPS（显式参数优先于 sidecar）。 |
| `--card FILE` | 排入 e-Reader 卡片：原始预解码字节（仅 GBA，≤5457 字节）或已校正的 PNG 卡图（992x40 点阵或整数倍放大）。 |
| `--card-out FILE` | 将已排入的 `--card` 渲染为黑点白底 PNG（仅 GBA e-Reader；须配合 `--card`）。 |
| `--card-scale N` | e-Reader PNG 导出点阵整数倍放大，1–16（默认 1；须配合 `--card-out`）。 |
| `--card-margin N` | e-Reader PNG 导出白边像素数，0–4096（默认 0；须配合 `--card-out`）。 |
| `--mapper TYPE` | 强制 GB 非官方板 mapper 类型（`MapperKind`）。 |
| `--import-save FILE` | 从 SPS/GSV 导入 GBA 电池字节（不含 RTC/CPU 状态）。 |
| `--export-save FILE` | 导出 GBA 电池字节为 SPS/GSV；`.xps` 名称按 SPS 写出（无 XPS 编解码）。 |
| `--input FRAME:KEYS,...` | 脚本化按键：逗号分隔的 `frame:hexmask`，保持到下一事件。 |
| `--save FILE` | 载入电池数据，正常退出时原子替换。 |
| `--state-in FILE` | 恢复可信的 MIYU v1 快照。 |
| `--state-out FILE` | 退出时保存 MIYU v1 快照。 |
| `--save-kind TYPE` | 强制 GBA 存档：`none`、`sram`、`sram64`、`flash64`、`flash128`、`eeprom512`、`eeprom8k` 或 `auto`。 |
| `--rtc-time UNIX` | 初始化全新 GBA RTC 并作为存档读写宿主时钟（默认宿主墙钟）。 |
| `--tilt X,Y` | GBA 倾斜原始读数（12 位，中心 `0x3a0`）。 |
| `--gyro RATE` | GBA 陀螺仪角速度计数。 |
| `--solar LEVEL` | GBA 光传感器等级：`0` 最亮、`255` 最暗。 |
| `--palette NAME` | DMG 着色：`Grayscale`、`DMG Green`、`GB Pocket`、`GB Light`（GB/GBC/SGB）。 |
| `--wav FILE` | 将 48 kHz 双声道 PCM 录成 16-bit WAV。 |
| `--avi FILE` | 将完成帧录成 60 fps 未压缩 24-bit BGR AVI。 |
| `--mp4 FILE` | 经外部编码器录制带音轨的 H.264/AAC MP4（PATH 中的 `ffmpeg` 或 `MIYU_ENCODER`）；不可与 `--wav`/`--avi` 同用。 |
| `--mp4-preset NAME` | `--mp4` 的 x264 速度预设（默认 `veryfast`；`ultrafast`…`placebo`）。 |
| `--mp4-crf N` | `--mp4` 的 H.264 质量，0–51（默认 `18`，越小越好）。 |
| `--mp4-audio-bitrate KBPS` | `--mp4` 的 AAC 码率，8–512 kbps（默认 `192`）。 |
| `--webm FILE` | 经外部编码器录制带音轨的 VP9/Opus WebM（PATH 中的 `ffmpeg` 或 `MIYU_ENCODER`）；不可与 `--mp4`/`--wav`/`--avi` 同用。 |
| `--webm-crf N` | `--webm` 的 VP9 质量，0–63（默认 `32`，越小越好）。 |
| `--webm-cpu-used N` | `--webm` 的 VP9 速度，0–5（默认 `2`，越大越快）。 |
| `--webm-audio-bitrate KBPS` | `--webm` 的 Opus 码率，8–512 kbps（默认 `128`）。 |
| `--script FILE` | 运行 Lua 5.4 脚本；每完成一帧调用 `on_frame`。 |
| `--cheats FILE` | 载入 `.cheats`、libretro `.cht` 或 EZ Flash CHT；合并启用集合（GBA 与 GB/GBC/SGB；ROM 补丁在构造前应用）。 |
| `--symbols FILE` | 将文本或 ELF 符号表附加到 GDB 调试器（优先于 sidecar）。 |
| `--gdb PORT` | 在 `127.0.0.1:PORT` 提供 GDB RSP，等待一个客户端后运行（仅 GBA）。 |
| `--config FILE` | 覆盖 INI：GBA `[override.XXXX]`（`savetype`、`hardware`、`idleLoop`）、GB `[gb.override.CRC32]`（`model`、`pal[0..11]`、`mbc`）与 `[miyu]` 全局 `log_level`/`frameskip`；缺省时若配置目录存在 `miyu.ini` 则自动载入；显式参数优先。 |
| `--log-level LEVEL` | stderr 日志级别：`error`、`warn`、`info`（默认）、`debug` 或 `trace`；接受 `err`/`warning` 别名。 |
| `--debug` | `--log-level debug` 的简写；不可与 `--log-level` 同用。 |
| `--frameskip N` | 在输入、捕获和脚本帧回调开始前先推进 N 帧（默认 0；跳过的帧不录制、不触发脚本且不计入帧数）。 |
| `--version` | 将 `miyu <version>` 输出到 stdout 后退出；独立使用，无需 ROM。 |

仅 GBA：`--card`、`--card-out`、`--card-scale`、`--card-margin`、`--import-save`、`--export-save`、`--save-kind`、`--rtc-time`、`--tilt`、`--gyro`、`--solar`、`--gdb`。`--cheats` 接受 GBA 与 GB/GBC/SGB；`--config` 适用于两家族；`--palette` 在 GBA 上被拒绝。`--state-in`、`--save`、`--import-save` 是互斥的存档来源；任何输出路径不得复用输入或另一输出。`--mp4` 与 `--webm` 自带音轨，彼此不能同用，也不能与 `--wav`/`--avi` 同用；`--mp4-*`/`--webm-*` 调参项需要搭配对应容器参数。WAV/AVI 保持零依赖路径。快照需要相同 ROM、固件与型号。

显式参数缺省时自动加载 ROM 同目录 sidecar：同名 `.ips`/`.ups`/`.bps`、`.sav`/`.srm`、`.cheats`、`.state`、`.sym`/`.elf`（显式参数优先；每类取首个；缺失忽略）。RTC 存档只有一种布局；旧 `--save-format` 已移除。

## C ABI

`zig build` 同时安装版本化 C ABI（v1；第一阶段 + 增量第二阶段 API），供非 Zig 宿主使用：`zig-out/include/miyu.h`、共享库 `miyu`（Windows 为 `zig-out/bin/miyu.dll`；其他平台为 `zig-out/lib/libmiyu.so`/`libmiyu.dylib`）与静态库 `miyu_static`（`zig-out/lib/miyu_static.lib` 或 `libmiyu_static.a`）。`miyu_create`/`miyu_destroy` 管理不透明句柄；`miyu_load_rom` 复制 ROM 并接受型号与可选 GB `miyu_mapper`；`miyu_reset`、`miyu_run_frame`、`miyu_frame_width`/`height`、借用指针 `miyu_frame_bgr555`、`miyu_frame_rgb24`、`miyu_set_keys`/`miyu_get_keys`、`miyu_audio_sample_rate`/`miyu_set_audio_sample_rate`/`miyu_drain_audio`（交错的立体声 `int16_t`）、`miyu_last_error`、`miyu_status_string` 与 `miyu_abi_version`/`miyu_version_string` 构成第一阶段。增量第二阶段持久化/时钟 API：`miyu_boot_rom`（复制并引导型号 BIOS）、`miyu_set_save_kind`（GBA，首步前）、`miyu_battery_size`/`miyu_save_size`、`miyu_read_battery`/`miyu_write_battery`、`miyu_write_save`/`miyu_load_save`（标准 RTC 尾数据）、`miyu_save_state`/`miyu_load_state`（`MIYU` 快照格式 v1，与 ABI 版本独立；传 `out=NULL` 或较小缓冲区可查询所需大小并得到 `BUFFER_TOO_SMALL`），以及 RTC `miyu_set_rtc_time`/`miyu_set_rtc_utc_offset_minutes`/`miyu_set_rtc_host_clock`（宿主回调覆盖 GBA 与 MBC3 RTC）。宿主设备/e-Reader API：`miyu_queue_ereader_card`、`miyu_queue_ereader_png`（可选 `miyu_ereader_scan_options` 指定已校正区域/阈值/墨点比例）、`miyu_set_tilt`、`miyu_set_gyro`、`miyu_set_solar`、`miyu_rumble`、`miyu_set_sgb_border` 与 `miyu_set_dmg_palette`。日志：`miyu_set_log_callback` 与 `miyu_set_log_level`（`miyu_log_level`/`miyu_log_category` 对应 Zig Logger；ERROR 失败消息与 `miyu_last_error` 一致，INFO 覆盖 ROM/BIOS 加载与快照恢复；无回调时静默；回调在调用线程同步执行）。所有权、单线程使用、精确缓冲区大小与错误契约见 `include/miyu.h`。M2 C ABI 已完成。`zig build` 同时安装无头 libretro 核心适配层（`miyu_libretro`，见 [前端适配层](docs/frontend.md)）；尚无桌面前端或 Python 绑定。

```c
#include "miyu.h"
miyu_core *core = miyu_create();
if (core && miyu_load_rom(core, rom, rom_len, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) == MIYU_OK) {
    miyu_run_frame(core);
    /* 读取 miyu_frame_width/height、RGB24 帧、按键、音频…… */
}
miyu_destroy(core);
```

## 前端适配层

`zig build` 安装基于 C ABI 的无头 libretro 核心：Windows 为 `zig-out/bin/miyu_libretro.dll`，Linux 为 `zig-out/lib/libmiyu_libretro.so`，macOS 为 `zig-out/lib/libmiyu_libretro.dylib`。覆盖生命周期与 ROM 加载、XRGB8888/RGB565 视频（59.7275 fps）、48 kHz 立体声音频、端口 0 手柄输入与震动、电池/RTC 内存，以及 `MIYU` v1 序列化快照。选项可选择型号（含 SGB 几何）、GBA 存档类型、RTC 宿主时钟/UTC 偏移、像素格式与 SGB 边框。将 `zig-out/share/retroarch/info/miyu_libretro.info` 复制到 RetroArch 的 `info/` 目录（核心放入 `cores/`），文件浏览器的扩展名过滤才能识别 `.gb/.gbc/.gba`；否则请关闭 设置 → 用户界面 → 文件浏览器 → 过滤未知扩展名。安装步骤、键盘按键、ABI 子集、选项表、按键映射、内存语义与限制见 [前端适配层](docs/frontend.md)。`zig build test-libretro` 测试按键映射与像素转换；`tools/test_libretro.py` 是无头 CI 前端。已在 Windows 的 RetroArch 1.22.2 上用 GBA 内容完成验证（标题/菜单/命名界面、输入与 RTC 存档）；GB/GBC 内容及其他成熟宿主仍仅由无头前端覆盖。

## 嵌入应用

`miyu-core` 提供模拟与快照；`miyu` 额外提供会话、作弊、调试与联机。两者都是 Zig 模块，并提供上述 C ABI；格式与详细限制见[验证文档](docs/verification.md)。

- **Core。** `Core.init(model, rom)` 借用 ROM；`step()` 推进一步，`runFrame()` 推进到下一帧边界。`Frame.pixels` 借用 BGR555（`rgb24(out)` 展开）；画面为 160×144（GB/GBC）、240×160（GBA）或 256×224（SGB，Game Boy 窗口位于 (48, 40)）。`setKeys(mask)` 高有效位依次为 A/B/Select/Start/Right/Left/Up/Down/R/L。`Core.reset(allocator, now)` 保留 ROM、电池/RTC、附件与宿主提供的 GB 设备状态。
- **音频与录制。** `drainAudio(out)` 按当前采样率输出双声道 `i16`（默认 48 kHz；`setAudioSampleRate` 接受 8,000–192,000 Hz）。GBA PSG/FIFO 在 SOUNDBIAS 相关的内部 DAC 网格（32.768–262.144 kHz）上混合并重采样。`WavRecorder`/`AviRecorder` 写出 WAV 与未压缩 24-bit BGR、60 fps AVI；`MovieRecorder` 把 RGB24/PCM 流式写入临时 raw 文件，再把编码交给外部编码器（`ffmpeg` 或 `MIYU_ENCODER`），不把编解码库链入核心：`--mp4` 用 H.264/AAC（默认 `veryfast`/CRF `18`/192 kbps），`--webm` 用 VP9/Opus（默认 CRF `32`/`cpu-used 2`/128 kbps）。CLI `--wav`/`--avi`/`--mp4`/`--webm` 驱动它们；`--mp4` 与 `--webm` 彼此不能同用，也不能与 `--wav`/`--avi` 同用。
- **图像与截图。** 根导出 `Png` 可将非隔行 8-bit 灰度/RGB/调色板/灰度+Alpha/RGBA PNG 解码为 RGBA8（最多 16 Mi 像素），并可编码带 zlib IDAT 的 RGB/RGBA PNG。CLI 位置输出以 `.png` 结尾时写无损 RGB 截图；`.ppm` 保持 P6。Lua 可用 `image.new`/`fromRgba`/`fromRgb24`/`fromPng` 创建宿主管理的 RGBA 图像，提供 `width`/`height`、`getPixel`/`setPixel`/`fill`、`copy`/`crop`、`toRgba`/`toRgb24`/`toPng`/`savePng`；`emu:screenshot()` 捕获当前帧。`EReaderScan.encodePng(strip, {scale, margin})` 可渲染黑点白底的 e-Reader 卡图 PNG（倍率 1–16、白边 0–4096）；CLI 用 `--card-out` 配合 `--card-scale`/`--card-margin` 为 `--card` 写出卡图。仅支持末帧 RGB/RGBA PNG（不含 PNG 状态或图像序列）。
- **传感器、RTC 与存档。** `setTilt(x, y)`/`setTiltNormalized(x, y)` 驱动 GBA 12 位倾斜或 GB/MBC7 16 位读数；`setGyro(rate)`/`setSolar(level)` 仅 GBA；`rumble()` 返回电机状态。`setRtcTime(unix)`、`setRtcUtcOffsetMinutes` 控制 GBA RTC；`setRtcHostClock` 可为 GBA 或 MBC3 RTC 卡带提供可选的宿主墙钟（宿主本地；MBC3 在锁存、寄存器写入和存档时结算经过的宿主秒数，并尊重 halt；传 null 恢复确定性模拟计时）。MBC3 读取始终返回锁存后的可见寄存器组，后台实时计数器继续走时；寄存器写入同时更新两者。`Core.init` 保持 2000-01-01，CLI 默认用宿主墙钟初始化 GBA RTC。`saveSize()`/`writeSave(out, now)`/`loadSave(data, now)` 使用原始电池字节加标准 16 字节 GBA 或 48 字节 GB MBC3 尾数据；`batterySize()`/`readBattery()`/`writeBattery()` 处理原始电池字节；`setSaveKind` 选择 GBA 芯片。
- **外设与配色。** `attachBattleChipGate`/`detachBattleChipGate` 与 `attachGameBoyPlayer`/`detachGameBoyPlayer` 覆盖 GBA 串行设备（`setGbpDetection`/硬件 `0x40` 开启 Logo 检测，`0x20` 强制挂载）。e-Reader 使用 `queueEreaderCard`/`queueEreaderScan`/`queueEreaderPng`；`Png` 可解码非隔行 8-bit 灰度/RGB/调色板/灰度+Alpha/RGBA PNG 为 RGBA8，并可编码 zlib 压缩的 RGB/RGBA PNG（根导出）。GB 相机、MBC7 倾斜与打印机使用 `setCameraImage`、`setTilt`、`setPrinterEnabled`/`printerPages`/`printerPixel`。`setDmgPalette`/`setDmgColors`、48 个预设（`GbColorPresets`）与 `Core.setSgbBorder(bool)` 控制显示。
- **作弊与钩子。** `CheatFiles` 将 `.cheats`、libretro `.cht` 与 EZ Flash CHT 解析为命名 `Library`（`.text`/`.libretro`/`.ezflash`）；`Cheats` 是执行引擎。`--cheats` 合并启用集合（GBA 与 GB/GBC/SGB），在 `Core.init` 前对 ROM 副本应用 GBA 静态 ROM 补丁与 GB Game Genie 类补丁，保守跳过依赖运行时的条件体。原生 PC 命中码（CodeBreaker 类型 1、GameShark `0xF`、PARv3 `0xC4`）与 `!hook START[-END]`/`.cht` `cheatN_hook` 使用宿主步进钩子（`Core.StepHook`/`setStepHook`；合并后最多 8 段），仅当 PC 命中时应用。EZ Flash CHT 段名从 GBK/CP936 转 UTF-8。仅运行时才能判定的条件 ROM 补丁仍待实现。
- **配置与便携目录。** `Paths.resolve(allocator, env)` 依次按 `MIYU_CONFIG_DIR`/`MIYU_DATA_DIR`/`MIYU_CACHE_DIR`、`MIYU_HOME/{config,data,cache}`、平台默认目录（`APPDATA`/`LOCALAPPDATA`、macOS Application Support/Caches、XDG/HOME）或 `./.miyu/*` 解析 `config_dir`/`data_dir`/`cache_dir`。CLI 在未指定 `--config` 时自动载入 `<config_dir>/miyu.ini`（缺省文件不存在则忽略）；`Config` 还接受 `[miyu]`（或顶层）`log_level` 与 `frameskip`，显式 CLI 参数优先。
- **日志。** 根导出 `Logger` 提供级别（`error`..`trace`）、分类、按分类过滤掩码和可选回调；默认输出 `level: category: message` 到 stderr。CLI 提供 `--log-level LEVEL`、`--debug`（`debug` 简写，不可与显式 `--log-level` 同用）、`--frameskip N`（在输入、捕获和脚本帧回调前先推进 N 帧；跳过帧不录制、不触发脚本且不计入帧数）与独立 `--version`（stdout 输出 `miyu <version>`）。
- **配置、调试器、搜索、Lua。** `Config.parse`/`applyGba`/`applyGb` 支撑 `--config`（GB 接受修订型号；GBA `hardware` 含 `0x20`/`0x40`；数值 `MBC1M` 仅检测）。`Debugger` 提供 32 个断点、16 个 CPU watchpoint、条件、访问日志、`next`/`finish`、启发式栈、ARM/Thumb/SM83 反汇编、ELF32/ELF64/`.sym` 符号；`Gdb.Server`（`--gdb`）增加回环 RSP、target XML、二进制 `X`、`Z0`–`Z4`、`watch`/`rwatch`/`awatch`、`vCont`、memory map、no-ack 与 Ctrl-C。`Search` 支持字节/半字/字及变化/增大/减小筛选（仅库内；GB 扫描经总线）。`Script` 托管 Lua 5.4.8（`-Dlua=false` stub）：`emu` 内存/状态/存档 API、`emu:screenshot()` 与 `image` API（`image.new`/`fromRgba`/`fromRgb24`/`fromPng`；`width`/`height`、`getPixel`/`setPixel`/`fill`、`copy`/`crop`、`toRgba`/`toRgb24`/`toPng`/`savePng`）与标志（`saveStateBuffer` 默认 `ALL`；`loadStateBuffer` 默认 `29`，保留电池/存档类型/RTC）、回调（`start` → `keysRead` → `rumble` → `savedataUpdated` → `frame`/`on_frame`；`reset`）、`storage` bucket 与兄弟 `require`。

## 兼容性

| 机型 | 已实现 | 仍缺 |
| --- | --- | --- |
| GB / GBC / SGB | SM83；MBC1/2/3/5/30、MBC1M、MMM01、MBC6、M161、HuC1、HuC3、TAMA5、MBC7 与部分非官方板；卡带头 CRC 映射覆盖；CGB 倍速与 DMG 兼容；逐点 FIFO；OAM/HDMA 总线类别阻塞；open-bus 锁存/衰减；PSG noise 平均与共享高通；STAT 边界；MBC3 RTC；相机、打印机与 Super Game Boy ICD2（调色板、边框、SOUND/SOU_TRN、逐行捕获、两语音+波表 PCM）；48 个预设；GBX 读取；修订型号；GB 作弊；MBC1/2/5 RAM enable | 完整 SPC700/DSP 级 S-APU（当前为包络+波表合成）；PSG 幅度 bit-exact；亚 M-cycle 时序；RTC/残余边角 |
| GBA | ARM7TDMI/Thumb；WAITCNT；HALTCNT/POSTFLG 仅 BIOS 可写；EXWAITCNT EWRAM 等待；DMA、定时器、IRQ；HLE 与真实 BIOS；SOUNDBIAS DAC 网格上的 PSG/FIFO/Direct Sound（8,000–192,000 Hz，默认 48 kHz）；SRAM/EEPROM/Flash 存档与识别；GPIO、RTC、传感器与倾斜；模式 0–5、精灵、窗口、马赛克、混色、亮度、GREENSWAP；Battle Chip Gate、Game Boy Player、VFame、合卡、Matrix Memory、AGB Print；e-Reader 卡与扫描；16 字节 RTC 尾数据与宿主时钟；感知轮询的 idle skip；调试控制台；SIO 虚拟伙伴完成；GBP 按键模式 | SOUNDBIAS sweep/过渡调制；HBlank/Misc 与 SIO 时序边角；无 GameCube JoyBus TCP；无无线 |

| 宿主功能 / 格式 | 状态与限制 |
| --- | --- |
| Lua 脚本 | P0 Lua 5.4.8 子集，含 `image` 用户数据与 `emu:screenshot()`；无强类型对象模型/JIT 运行时，缺 `socket`/`input`/`canvas`/调试器对象、通用文件/槽 API（仅有 `image:savePng`）与图像序列。 |
| 调试器 / GDB | 进程内调试器与 TCP GDB 服务器；无交互式 CLI 调试器或反向执行；watchpoint 仅 CPU 访问，栈为启发式，GDB 条件在客户端。 |
| 作弊码 | `.cheats`、libretro `.cht`、EZ Flash CHT；GBA/GB 代码家族（GameShark、CodeBreaker、Action Replay、PARv3、Game Genie、原始 `addr:value`），含条件、指针、填充、PARv3 静态 IO 写入、静态 ROM 补丁、原生 PC 命中钩子与 sidecar 自动加载；运行时条件体保守跳过。 |
| 搜索、回退、槽、输入影片 | 搜索/回退/槽仅库内；`--input` 提供影片；搜索缺字符串/guess/对齐/块；含回退；10 个内存 `MSL1` 槽。 |
| 日志 / 配置 | `Logger` 级别/分类/回调；CLI `--log-level`、`--debug`、`--frameskip`、`--version`；`Paths` 便携/用户目录（`MIYU_HOME`、`MIYU_*_DIR`）与自动发现的 `miyu.ini`；`[miyu]` `log_level`/`frameskip`；INI 键见上；无任意键重映射。 |
| 联机 / 传输 | 本地 GB/GBC 与 GBA 联机、UART/JoyBus 钩子、Battle Chip Gate 与 Game Boy Player；无 GameCube JoyBus TCP；GB 串行为逐位联机并确定性选举时钟主端；端口固定。 |
| 集成接口 | Zig + CLI + C ABI v1 完整（第一阶段 + BIOS/电池/快照/RTC/e-Reader/设备/日志回调 API；共享/静态库）+ libretro 核心适配层（已用无头前端 CI 验证，并在 Windows 的 RetroArch 1.22.2 上用 GBA 内容验证）；无桌面前端或 Python 绑定；无事件回调/AV stream 或内存/寄存器/图层/通道枚举。 |

### 格式与互操作边界

| 数据 | 互操作性 |
| --- | --- |
| 即时存档 | Miyu **v1** 私有 `MIYU` 格式（独立于 C ABI 版本）；不能载入外部 `.ss*`/PNG 状态，也不能反向导入；v1 拒绝其他版本；BLAKE3 校验完整性而非真实性。 |
| 电池存档 | 原始 SRAM/Flash/EEPROM 在标准大小下字节兼容。RTC 存档为原始字节加标准尾数据（GBA 16 B；GB MBC3 48 B）；HuC3/TAMA5 保持 136/40 B（时间戳语义未验证）。旧 `RTC1`/`MB1` 尾数据已不支持。 |
| 存档交换 | 仅 SPS/GSV；无 XPS（`.xps` 导出按 SPS 写出）。 |
| 作弊码文件 | `.cheats`、libretro `.cht`、EZ Flash CHT；GB 格式自动识别；GBK 名称转换；静态补丁、原生 PC 命中钩子、sidecar `.cheats`。 |
| ROM 补丁 | 经 `--patch` 或 sidecar 应用 IPS、UPS（可逆）、BPS；GBA 静态补丁也可经 `--cheats`；无仅运行时条件补丁。 |
| 压缩包 / 截图 / 视频 | 无压缩包、PNG 状态或 `.mvl`；CLI 输出 PPM/PNG（末帧）、WAV/AVI，以及经外部 H.264/AAC 或 VP9/Opus 编码器的可选 MP4/WebM。 |
| e-Reader | 原始卡（`--card`，8 种大小）、PNG 卡图扫描（`--card` 或 `queueEreaderPng`；已校正 992x40 网格，可传 `region`）、亮度扫描 `queueEreaderScan`/`EReaderScan`、PNG 卡图打包（`EReaderScan.encodePng`/`--card-out`；`--card-scale`/`--card-margin`，可用 `region` 重扫）与 `Png` 编解码；无自动透视/旋转校正。 |
| GBX | v1.0 尾数据读取（mapper id、标志、大端 ROM/RAM 大小、mapper 变量）；CLI 去尾并应用覆盖；无写入器；未知 id 回退卡带头检测。 |

**策略：** Miyu 原生：`MIYU` v1、`MSL1`、`MYM1`。共享：原始电池存档、16/48 字节 RTC 尾数据、`.cheats`/`.cht`/EZ Flash CHT、override INI、Lua 子集。未列出的不支持项视为范围外；行中光栅未建模；无线/RFU 无传输。

[架构](docs/architecture.md) · [验证与格式](docs/verification.md) · [路线图](docs/roadmap.md) · [更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md) · [第三方声明](THIRD_PARTY_NOTICES.md) · [MPL-2.0](LICENSE)
