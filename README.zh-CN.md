# Miyu

[English](README.md) · 简体中文

用 Zig 0.17.1 编写的 GB、GBC 和 GBA 模拟器，可嵌入应用或从命令行运行。

## 快速开始

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

测试无需外部 ROM。第二条命令导出第 30 帧。默认运行一帧，跳过 BIOS 启动。

`miyu [options] gb|gbc|gbc_auto|sgb|sgb2|gba ROM [frames] [output.ppm]`

`gb` 使用 DMG 硬件；`gbc` 即使卡带头为 DMG-only 也强制 CGB 模式；`gbc_auto` 按卡带头在 CGB 与 DMG 兼容模式间选择；`sgb` 为带 Super Game Boy ICD2 的 DMG 硬件（SGB 调色板/属性/边框与 256×224 画面）；`sgb2` 为 Super Game Boy 2 变体（含其启动寄存器）；`gba` 使用 Game Boy Advance。`gbc_auto` 不会按卡带头自动选择 SGB；SGB 游戏请显式使用 `sgb`/`sgb2`。

| 参数 | 用途 |
| --- | --- |
| `--bios FILE` | 从固件启动，进入卡带后开始计帧。 |
| `--patch FILE` | 在内存中应用 IPS、UPS 或 BPS 补丁。 |
| `--card FILE` | 排入一个原始预解码 e-Reader 卡片数据（仅 GBA e-Reader；最大 5457 字节）。 |
| `--mapper TYPE` | 强制 GB 非官方板 mapper 类型（`src/cartridge/unlicensed.zig` 中 `MapperKind` 名称之一）。 |
| `--import-save FILE` | 从 SPS 或 GSV 文件导入 GBA 电池字节（不含 RTC 与 CPU 状态）。 |
| `--export-save FILE` | 将 GBA 电池字节导出为 SPS（`.sps`）或 GSV（`.gsv`）；`.xps` 文件名会按 SPS 编码——没有 XPS 编解码。 |
| `--input FRAME:KEYS,...` | 应用脚本化按键变化：逗号分隔的 `frame:hexmask` 事件，位序同 `setKeys`；按键保持到下一个事件。 |
| `--save FILE` | 加载游戏内存档，正常退出时原子替换。 |
| `--save-format mgba|miyu` | RTC 存档写出的尾数据布局：mGBA 兼容（默认）或旧版 Miyu；载入时自动识别两者。 |
| `--save-kind TYPE` | 覆盖 GBA 存档类型：`none`、`sram`、`sram64`、`flash64`、`flash128`、`eeprom512`、`eeprom8k`（或 `auto` 表示惰性识别）。 |
| `--state-out FILE` / `--state-in FILE` | 保存或恢复可信的 v20 整机快照。 |
| `--rtc-time UNIX` | 用 Unix 秒初始化全新 GBA RTC，并作为存档读写的宿主时钟；未指定时新 RTC 使用宿主墙钟。 |
| `--tilt X,Y` | 注入 GBA 倾斜传感器原始读数（12 位，中心约 `0x3a0`）。 |
| `--gyro RATE` | 注入 GBA 陀螺仪角速度计数。 |
| `--solar LEVEL` | 注入 GBA 光传感器等级：`0` 最亮，`255` 最暗。 |
| `--palette NAME` | 给 DMG 画面着色：`Grayscale`、`DMG Green`、`GB Pocket` 或 `GB Light`（仅 GB/GBC/SGB）。 |
| `--wav FILE` | 将模拟出的 48 kHz 双声道 PCM 录成 16-bit WAV 文件。 |
| `--avi FILE` | 将完成的帧录成 60 fps 的未压缩 24-bit BGR AVI。 |
| `--script FILE` | 运行 Lua 5.4 脚本；每个完成帧后调用全局 `on_frame`。 |
| `--cheats FILE` | 载入 mGBA `.cheats`、libretro `.cht` 或 EZ Flash CHT 文件；启用集合合并用于本次运行（仅 GBA）。 |
| `--gdb PORT` | 在 `127.0.0.1:PORT` 提供 GDB RSP 并等待一个客户端后再运行（仅 GBA）。 |
| `--config FILE` | 在读档/RTC 加载前应用 mGBA 风格 `[override.XXXX]` 覆盖（`savetype`、`hardware`；`idleLoop` 解析但不应用）；`--save-kind` 优先。 |

每份卡带使用独立存档。恢复快照需要相同的 ROM、固件和机型。`--state-in`、`--save` 与 `--import-save` 是互斥的存档来源，任何输出路径不得复用输入路径或其它输出路径。`--card`、`--import-save`、`--export-save`、`--save-kind`、`--rtc-time`、`--tilt`、`--gyro`、`--solar`、`--gdb`、`--cheats` 与 `--config` 仅用于 GBA；`--mapper` 覆盖 GB 板型，`--palette` 在 GBA 上会被拒绝。`--save-format` 只影响 RTC 尾数据的写出，默认 `mgba`。

## 嵌入应用

选择 `miyu-core` 进行模拟与快照，或 `miyu` 获得相同接口以及会话、作弊码、调试和联机。

- `Core.init(model, rom)` 借用 ROM 至核心销毁；建议堆分配。`step()` 执行一条指令/等待步，`runFrame()` 推进至下一个标称帧边界。`Frame.pixels` 借用 BGR555 画面至下一步；`rgb24(out)` 展开为 RGB24。GB/GBC 为 160×144，GBA 为 240×160，`.sgb` 为 256×224（Game Boy 窗口位于 (48, 40)）。`setKeys(mask)` 为高有效位：A、B、Select、Start、右、左、上、下、R、L。
- `drainAudio(out)` 按当前采样率输出双声道 `i16`（默认 48 kHz；`setAudioSampleRate` 支持 8,000–192,000 Hz，修改会丢弃已排队帧）。`WavRecorder`/`AviRecorder` 写出 16-bit 双声道 WAV（`initWithSampleRate` 匹配非默认采样率）与 60 fps 未压缩 24-bit BGR AVI；CLI `--wav`/`--avi` 驱动它们。
- `setTilt(x, y)`、`setGyro(rate)`、`setSolar(level)` 注入 GBA 传感器（GB 上为空操作）；`rumble()` 返回电机状态。`setRtcTime(unix)` 载入 GBA RTC；CLI 在未指定 `--rtc-time` 时用宿主墙钟初始化新 RTC，而 `Core.init` 仍为 2000-01-01。`RtcSaveFormat`/`saveSizeFor`/`writeSaveFormat` 选择 mGBA（默认 16/48 字节）或旧版 Miyu（24/20 字节）尾数据；`loadSave` 自动识别两者。`setSaveKind` 与 `Core.reset(allocator, now)`（保留 ROM、电池/RTC、附件与宿主提供的 GB 相机/打印机/MBC7 读数）补全接口。
- `attachBattleChipGate(flavor)`/`detachBattleChipGate()` 与 `attachGameBoyPlayer()`/`detachGameBoyPlayer()` 连接 GBA 串行设备（Gate 状态入快照；GBP 提供震动与屏幕 Logo 自动检测）。GB 相机/MBC7/打印机只能经 `core.gb.bus.camera.image`（128×112 灰度）、`bus.printer.enabled` 与 `bus.mbc7.tilt_x/y` 访问；CLI 没有 GB 相机/倾斜/打印机选项。
- `setDmgPalette([4]u16)` / `setDmgColors([12]u16)` 选择 DMG 色调；`dmgPaletteByName` 解析 `Grayscale`、`DMG Green`、`GB Pocket`、`GB Light`。色调属于宿主状态，不写入快照。已移植 mGBA 的 144 条 GBC 兼容与 46 条 SGB 配色表；只有 4 个命名预设。
- `Cheats` 是内存中的代码引擎；`CheatFiles` 将 mGBA `.cheats`、libretro `.cht` 与 EZ Flash CHT 解析为命名 `Library`（`setEnabled`、`setEnabledByName`、`enableAll` 切换；`apply`、`patchRom`、`toCheats` 应用）。CLI `--cheats FILE` 合并启用集合。执行钩子、GB 作弊码文件与 EZ Flash GBK 名称转换未实现。
- `Config.parse(allocator, text)` / `applyGba(core)`（CLI `--config FILE`）应用 mGBA 风格 `[override.XXXX]` GBA 覆盖：`savetype`、`hardware`（RTC/RUMBLE/LIGHT_SENSOR/GYRO/TILT/EREADER；0 清空，0x8000 跳过，其余报错）与 `idleLoop`（校验、忽略）。`--save-kind` 优先；GB 运行时覆盖仍缺失。
- `Debugger` 提供断点、变化 watchpoint、追踪、部分反汇编与 ELF32 符号（`Symbols.load`）。`Gdb.GdbStub` 是 RSP 编解码器；`Gdb.Server` 增加回环 TCP（`--gdb PORT`），支持 target XML、内存、二进制 `X` 写入、`Z0`/`Z1`、`vCont`、memory map、no-ack 与 Ctrl-C。`Z2`–`Z4` watchpoint、栈回溯、完整反汇编、`.sym` 与交互式 CLI 调试器缺失。
- `Search` 搜索字节/半字/字并按变化/增大/减小筛选。GBA 扫描读取原始 RAM/palette/VRAM/OAM/ROM（不触碰 MMIO/存档窗口）；GB 扫描覆盖 CPU 地址空间（含卡带 RAM）并走总线，可能触发 mapper/RTC 副作用。仅库内可用。
- `Script.init(core)` / `initWithScriptPath(core, path)` 托管内置 PUC Lua 5.4.8（`-Dlua=false` stub 镜像 API）。`frame()` 依次派发 `start`（首帧）→ `keysRead` → `rumble`（整数 0/1，仅变化时）→ `savedataUpdated`（原始电池变化时）→ `frame` + `on_frame`。`emu` 覆盖内存/总线访问、按键、时序、元数据、寄存器、`checksum`、存档读写、`reset` 与缓冲式状态：`saveStateBuffer([flags])` 默认 `ALL`；`loadStateBuffer(buffer[, flags[, timestamp]])` 默认 `29`（`ALL & ~SAVEDATA`），清除相应标志时保留当前电池字节/存档类型与/或 RTC，`ALL` 全部恢复。`Core.batterySize`/`readBattery`/`writeBattery` 不含 RTC 尾数据。`storage:getBucket(name)` 在 `<script dir>/miyu-storage/` 下持久化类 JSON 值；脚本目录 `require` 可载入兄弟模块。不是 mGBA 的强类型/LuaJIT 环境：缺 `socket`、`image`、`input`、`canvas`、调试器对象、文件/槽接口与截图；storage 为类 JSON（不能删 bucket），`saveStateBuffer` 不能剥离 extdata。

## 兼容性

Miyu 是带 Zig API 与 CLI 的模拟器，不是可直接替换 mGBA 的宿主平台。下表概述覆盖范围；带影响与证据的差距报告见 [docs/parity.zh-CN.md](docs/parity.zh-CN.md)。

| 机型 | 已实现 | 尚未实现 |
| --- | --- | --- |
| GB / GBC / SGB | SM83、MBC1/2/3/5/30、MBC1M、MMM01、MBC6、M161、HuC1、HuC3、TAMA5、MBC7、Game Boy Camera、GB Printer、部分非官方映射、mGBA 卡带头 CRC 映射覆盖（强制 MBC3 RTC、M161、PKJD、NT 板、Li Cheng）、CGB 倍速、CGB 上 DMG 兼容模式、逐点像素 FIFO、OAM/HDMA、VBlank STAT 边界、MBC3 RTC（默认 mGBA 48 字节尾数据）、可选 DMG 色调与 mGBA 按标题配色表；Super Game Boy ICD2（JOYP 包协议、MLT_REQ、PAL/ATTR/MASK、CHR/PCT/ATTR 传输、256×224 默认边框、SOUND/SOU_TRN 状态）；相机/MBC7/打印机设备模型 | S-APU 实际发声（已跟踪状态/包络但未混音；mGBA 同样没有）；自动 SGB 与 MGB/AGB/SCGB/DMG0/CGB0/CGBE 机型；Camera/MBC7 倾斜/Printer 的公开 `Core` 接口（仅 `core.gb.bus.*`）；卡带总线 open-bus 衰减；运行时按标题 model/MBC/调色板覆盖、44 个非 DMG 预设与 SGB 边框开关；PSG noise/high-pass 混音；DMG STAT 写入 IRQ 特性与亚 M-cycle 总线时序；SGB 逐行传输捕获；MBC1M/MBC2/MBC7/RTC 细节；GB 作弊码文件 |
| GBA | ARM7TDMI/Thumb、WAITCNT 时序、DMA（含 DMA3 捕获与接管 open-bus）、定时器、IRQ、HLE BIOS（含 SoftReset）与真实 BIOS 启动、与 mGBA 对齐的 PSG/Direct Sound（输出 8,000–192,000 Hz，默认 48 kHz）、SRAM 32/64 KiB、EEPROM 512 B/8 KiB 与 8 KiB override 及 Classic NES/宝可梦改版回退、未标记卡带的惰性存档识别、`vbaBugCompat`、模式 0–5、精灵/窗口/马赛克/混色/亮度/GREENSWAP、标题 override、倾斜/震动/光/陀螺仪、Battle Chip Gate 各变体、Game Boy Player（震动、Logo 自动检测）、VFame、64 MiB 合卡、e-Reader 预解码卡 | idle-loop 跳过；Matrix Memory mapper；AGB Print、调试寄存器、SWI 0x2A/0xD4；GBP 手柄按键；相反方向过滤；e-Reader 照片扫描；HBlank/SIO/Misc 时序边界；BG map/tile 地址回绕；GPIO 回读/方向；Flash/EEPROM 忙时序；SOUNDBIAS resolution 与 sweep 残留；无 Dolphin 传输（无线在 mGBA 中同样没有） |

| 宿主功能 / 格式 | 状态与限制 |
| --- | --- |
| Lua 脚本 | Lua 5.4.8 子集：`emu` 内存/状态/存档 API、状态标志、回调参数与事件、`storage` JSON bucket、兄弟 `require`、`C`/`system`/`util`/`console`。不是 mGBA 的强类型对象模型/LuaJIT；缺 `socket`、`image`、`input`、`canvas`、调试器对象、文件/槽与截图。 |
| 调试器 / GDB | TCP GDB 服务器（`--gdb PORT`）支持 no-ack、`vCont`、memory map、二进制 `X` 写入与 Ctrl-C；进程内断点、变化 watchpoint 与追踪。无 `Z2`–`Z4` watchpoint、栈回溯、完整反汇编、`.sym` 或交互式 CLI 调试器。 |
| 作弊码 | mGBA `.cheats`、libretro `.cht` 与 EZ Flash CHT 导入与命名集合；`--cheats`；GBA VBA 代码；GameShark/CodeBreaker/Action Replay/PARv3/Game Genie 引擎，含条件、指针、填充与 PARv3 静态 IO 写入。无执行钩子、条件 ROM 补丁、GB 作弊码文件或自动加载。 |
| 内存搜索、回退、槽、输入影片 | 仅库内模块（CLI 未接入）。搜索缺少字符串/guess/对齐/块选择；回退与 mGBA 持平；槽为 10 个内存条目与自定义 `MSL1`；输入影片在内存中，另有 CLI `--input`。 |
| 日志 / 配置 / 覆盖 | 没有日志器；GBA INI 覆盖仅 `savetype`/`hardware`（`idleLoop` 忽略）；无运行时 GB model/MBC/调色板覆盖。CLI 没有 `--debug`、`--log-level`、`--frameskip` 或 `--version`。 |
| 截图 / 录制 | CLI 输出 P6 PPM、16-bit WAV 与未压缩 AVI。无 PNG 截图/PNG 状态、Lua 图像接口或 `.mvl` 视频日志捕获/回放。 |
| 压缩包 / 自动加载 | 仅普通文件路径；不支持 zip/7z/rar ROM，也不自动加载同目录的补丁/存档/作弊码/符号/状态。 |
| 联机 / 传输 | 本地 2 机 GB/GBC 与 2–4 机 GBA、UART/JoyBus 钩子、Battle Chip Gate 与 Game Boy Player。无 Dolphin TCP 传输；GB 联机为指令粒度；端口固定；无 e-Reader 照片扫描。 |
| 集成接口 | 只有 Zig 模块与 CLI：无 C ABI/libmgba/libretro/Python，无事件回调/AV stream，无公开内存块/寄存器元数据/图层/音频通道枚举。 |

### 格式与互操作边界

| 数据 | 与 mGBA 的兼容性 |
| --- | --- |
| 即时存档 | Miyu **v20** 是私有 `MIYU` 格式：无法载入 mGBA `.ss*`/PNG 状态，mGBA 不能载入 Miyu 快照，v20 拒绝更早的 Miyu 快照。 |
| 电池存档 | 普通原始 SRAM/Flash/EEPROM 存档字节兼容。**RTC 存档现已互操作：** 默认写出 mGBA 尾数据（GBA SIIRTC 16 B；GB MBC3 48 B）；旧版 Miyu 24 B `RTC1` / 20 B `MB1` 存档仍可载入，并可用 `--save-format miyu` 写出。HuC3/TAMA5 的 136/40 字节布局不变（时间戳语义未验证）。 |
| 存档交换 | 仅 SPS 与 GSV（GBA 电池字节，不含 RTC/CPU 状态）。**不支持 XPS**；`.xps` 导出名按 SPS 写出。 |
| 作弊码文件 | 经 `--cheats`/`CheatFiles` 导入 GBA 的 mGBA `.cheats`、libretro `.cht` 与 EZ Flash CHT。无 GB 作弊码文件、执行钩子或 GBK 名称转换。 |
| ROM 补丁 | IPS、UPS（可逆）与 BPS，仅显式 `--patch`；无同目录自动加载。 |
| 压缩包 | 不支持 zip/7z/rar ROM。 |
| 截图 / 状态 / 视频 | 无 PNG 截图或 PNG 状态，也无 `.mvl` 视频日志；CLI 只输出 PPM、WAV、AVI。 |
| e-Reader | 仅原始预解码卡数据（8 种大小，`--card`）；不支持 PNG/照片扫描。 |
| GBX | 不读取 GBX 容器元数据；只按 GB/GBC 卡带头和内建表判断。 |

**不属于差距的项：** 无线/RFU 在 mGBA HEAD 中同样没有，行中光栅双方都在 HBlank 合成。S-APU PCM、Game Pak DRQ、PARv3 slowdown/disable 与输入影片在 mGBA 中同样缺失或不算差距；BPS 补丁、WAV/AVI、HuC1 红外、SWI 0x19 `SoundBias`、GB 逐点 FIFO 与更广 SGB 覆盖是 Miyu 额外能力。

[架构与代码约定](docs/architecture.md) · [验证与格式说明](docs/verification.zh-CN.md) · [与 mGBA 的一致性](docs/parity.zh-CN.md) · [性能锚点](docs/performance.md) · [更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md)

不分发 ROM 或固件。[MPL-2.0](LICENSE) · [第三方声明](THIRD_PARTY_NOTICES.md)
