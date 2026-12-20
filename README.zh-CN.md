# Miyu

[English](README.md) · 简体中文

用 Zig 0.17.1 编写的 Game Boy、Game Boy Color 与 Game Boy Advance 模拟器。其模拟核心无界面，同时提供 Zig 库、CLI、带版本号的 C ABI、无头 libretro 核心与原生 GPUI 桌面应用；不分发 ROM 或固件。

## 快速开始

需要 Zig 0.17.1。

```sh
zig build
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

`zig build` 会在 `zig-out/` 下安装 CLI 及下文集成产物。测试无需外部 ROM。最后一条命令导出第 30 帧（CLI 默认运行一帧并跳过 BIOS 启动）。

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
| `--input FRAME:KEYS,...` | 脚本化按键：逗号分隔的 `frame:hexmask`（位序同 `setKeys`），保持到下一事件。 |
| `--save FILE` | 载入电池数据，正常退出时原子替换。 |
| `--state-in FILE` | 恢复可信的 MIYU 快照（v3，亦兼容旧版 v1/v2）。 |
| `--state-out FILE` | 退出时保存 MIYU v3 快照。 |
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
| `--frameskip N` | 在输入、捕获和脚本帧回调开始前先推进 N 帧（默认 0；跳过的帧不捕获、不触发脚本回调，但 `emu:frameCounter()` 会照常前进）。 |
| `--version` | 将 `miyu <version>` 输出到 stdout 后退出；独立使用，无需 ROM。 |

仅 GBA：`--card`、`--card-out`、`--card-scale`、`--card-margin`、`--import-save`、`--export-save`、`--save-kind`、`--rtc-time`、`--tilt`、`--gyro`、`--solar`、`--gdb`。`--cheats` 接受 GBA 与 GB/GBC/SGB；`--config` 适用于两家族；`--palette` 在 GBA 上被拒绝。`--state-in`、`--save`、`--import-save` 是互斥的存档来源；任何输出路径不得复用输入或另一输出。`--mp4` 与 `--webm` 自带音轨，彼此不能同用，也不能与 `--wav`/`--avi` 同用；`--mp4-*`/`--webm-*` 调参项需要搭配对应容器参数。WAV/AVI 保持零依赖路径。快照需要相同 ROM、固件与型号。

显式参数缺省时自动加载 ROM 同目录 sidecar：同名 `.ips`/`.ups`/`.bps`、`.sav`/`.srm`、`.cheats`、`.state`、`.sym`/`.elf`（显式参数优先；每类取首个；缺失忽略）。RTC 存档只有一种布局；旧 `--save-format` 已移除。

## 桌面应用

`desktop/` 是面向 Windows 的原生 GPUI 0.3 前端，现已重构为 **Pocket Library**：暖纸浅色 / 暖墨深色、84px 墨色书脊侧栏、朱砂橙强调色和 Instrument Serif 编辑感标题。主页是一张游戏海报加一架安静的书架；播放页是常暗影院式舞台，游戏画面是唯一主角，默认**铺满整个窗口**，标题栏与控制坞悬浮并自动隐藏（Fit / Cover / Stretch、像素完美整数缩放），会话统计、三个存档槽与按键表收进可滑出的抽屉。它还提供程序化封面的游戏库、暂停/重置/可点击锁定的 2×–10× 快进、跟随 1× 与快进倍率的音频（0.25×–12× 带限重采样）、PNG 截图、应用内文件浏览器弹层以及可重映射按键。先构建 Zig 核心，再在 `desktop/` 中运行 `cargo run --release`。界面文案支持十种语言，默认跟随 Windows 显示语言，可在设置中即时切换。应用内打包 HarmonyOS Sans SC、Maple Mono NF CN 与 Instrument Serif 字体；图标来自 Lucide，品牌星标为 Miyu 自绘。安装、快捷键、数据位置、架构与截图见 [desktop/README.md](desktop/README.md)。

## 集成方式

### C ABI

`zig build` 安装带版本号的 C ABI v1（第一阶段 + 增量第二阶段 API）：`zig-out/include/miyu.h`、共享库 `miyu`（Windows 为 `zig-out/bin/miyu.dll`；其他平台为 `zig-out/lib/libmiyu.so` 或 `libmiyu.dylib`）与静态库 `miyu_static`（`zig-out/lib/miyu_static.lib` 或 `libmiyu_static.a`）。不透明 `miyu_core` 句柄覆盖生命周期、ROM/BIOS 加载、帧输出、按键、PCM 音频、存档类型、电池/存档镜像、RTC、`MIYU` 快照（v3，兼容读取 v1/v2）、e-Reader 与宿主设备输入及日志回调。句柄为单线程使用；失败的加载、存档与快照加载保留之前的机器/状态。所有权、缓冲区大小与错误契约见 [include/miyu.h](include/miyu.h)。

```c
#include "miyu.h"
miyu_core *core = miyu_create();
if (core && miyu_load_rom(core, rom, rom_len, MIYU_MODEL_GB, MIYU_MAPPER_AUTO) == MIYU_OK) {
    miyu_run_frame(core);
    /* 读取帧尺寸、RGB24 画面、按键、音频…… */
}
miyu_destroy(core);
```

`tests/c_abi_smoke.c` 与 `tools/test_c_abi.py` 覆盖 C 侧；[桌面应用](desktop/README.md)即构建在该 ABI 之上。不含 Python 绑定。

### libretro 核心

`zig build` 安装无头 libretro 核心（Windows 为 `miyu_libretro.dll`；其他平台为 `libmiyu_libretro.so`/`libmiyu_libretro.dylib`）及 `zig-out/share/retroarch/info/miyu_libretro.info`。覆盖生命周期与 ROM 加载、XRGB8888/RGB565 视频、48 kHz 立体声音频、端口 0 手柄与震动、电池/RTC 内存、`MIYU` 快照（v3，兼容读取 v1/v2）、画面几何与旧版 core 选项。RetroArch 安装步骤、ABI 子集、选项表、内存语义与限制见 [前端适配层](docs/frontend.md)。已在 Windows 的 RetroArch 1.22.2 上用 GBA 内容验证；GB/GBC 内容及其他宿主由无头前端覆盖。

### Zig 库

`miyu-core` 提供模拟与快照；`miyu` 额外提供会话、作弊、调试、联机与 Lua。两者都是 Zig 模块；`src/root.zig` 是公开再导出入口，模块地图与主要 API 契约见 [docs/architecture.md](docs/architecture.md)。主要能力：

- **核心：** GB/GBC/SGB 与 GBA 执行、逐帧推进、音频排空、存档/RTC 访问、快照、e-Reader、相机/打印机与串行外设。
- **音视频：** 48 kHz 立体声输出、`Png` 编解码、`WavRecorder`/`AviRecorder` 及外部编码器 `MovieRecorder`。
- **工具：** 带执行钩子的 `CheatFiles`/`Cheats`、`Debugger` 与回环 GDB 服务器、`Search`、会话槽/回退/输入影片、本地联机、`Config`/`Paths`/`Logger`，以及 Lua 5.4 `Script` 宿主。

## 兼容性

Miyu 建模的是可玩且确定性模拟所需的硬件行为，而非所有模拟细节。概要：

- **GB / GBC / SGB：** SM83、常见 mapper 与存档芯片、SGB 边框/调色板/音频、相机与打印机、RTC、DMG 配色预设与修订型号。未含：完整 SPC700/DSP 级 S-APU、PSG 幅度 bit-exact、亚 M-cycle 时序及部分 APU/RTC 边角。
- **GBA：** ARM7TDMI/Thumb、HLE 与真实 BIOS、模式 0–5、DMA/定时器/IRQ、存档、RTC、传感器与倾斜、GPIO/外设、e-Reader。未含：SOUNDBIAS sweep/过渡细节、部分 HBlank/Misc/SIO 时序边角、GameCube JoyBus TCP 与无线。
- **宿主/工具：** Zig API、CLI、C ABI v1、libretro 核心与 GPUI 桌面应用（仅支持 Windows x86_64）；Lua 5.4 子集；调试器/GDB；作弊与钩子；PNG/WAV/AVI，以及经外部编码器的可选 MP4/WebM。没有：Python 绑定、交互式 CLI 调试器、反向执行、事件/AV-stream 回调或内存/寄存器/图层枚举。

完整能力表、格式契约、测试命令与已知限制见[验证与格式](docs/verification.md)。

[架构](docs/architecture.md) · [验证与格式](docs/verification.md) · [更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md) · [第三方声明](THIRD_PARTY_NOTICES.md) · [MPL-2.0](LICENSE)
