# Miyu

[English](README.md) · 简体中文

用 Zig 0.17.1 编写的无界面 GB、GBC 与 GBA 模拟器。

## 快速开始

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

测试无需外部 ROM。第二条命令导出第 30 帧；默认运行一帧并跳过 BIOS。

`miyu [options] auto|gb|gbc|gbc_auto|sgb|sgb2|gba ROM [frames] [output.ppm]`

`auto` 选择 Game Boy 家族：卡带头 CGB 标志置位时用 CGB 硬件，SGB 标志与旧 licensee 标记同时存在时用 SGB，否则 DMG；提供已知启动 BIOS 时也可由 BIOS 选择型号（GBC/SGB/SGB2/GBA）。`gb` 使用 DMG 硬件，`gbc` 即使卡带头为 DMG-only 也强制 CGB 模式，`gbc_auto` 按卡带头在 CGB 与 DMG 兼容模式间选择，`sgb` 增加 Super Game Boy ICD2（调色板/属性/边框与 256×224 画面），`sgb2` 为其启动寄存器变体，`gba` 使用 Game Boy Advance。`auto` 是 Game Boy 家族选择（没有 GBA BIOS 时请显式使用 `gba`）；`gbc_auto` 不会选择 SGB；请显式传入 `sgb`/`sgb2` 或使用 `auto`。

| 参数 | 用途 |
| --- | --- |
| `--bios FILE` | 从本地固件启动后再开始计帧。 |
| `--patch FILE` | 在内存中应用 IPS、UPS 或 BPS。 |
| `--card FILE` | 排入原始预解码 e-Reader 卡片数据（仅 GBA，最多 5457 字节）。 |
| `--mapper TYPE` | 强制 GB 非官方板 mapper 类型（`src/cartridge/unlicensed.zig` 中的 `MapperKind`）。 |
| `--import-save FILE` | 从 SPS/GSV 导入 GBA 电池字节（不含 RTC/CPU 状态）。 |
| `--export-save FILE` | 将 GBA 电池字节导出为 SPS/GSV；`.xps` 名称按 SPS 写出（无 XPS 编解码）。 |
| `--input FRAME:KEYS,...` | 脚本化按键：逗号分隔的 `frame:hexmask`，位序同 `setKeys`；按键保持到下一事件。 |
| `--save FILE` | 载入电池数据，正常退出时原子替换；RTC 存档使用唯一的 Miyu 布局。 |
| `--save-kind TYPE` | 覆盖 GBA 存档类型：`none`、`sram`、`sram64`、`flash64`、`flash128`、`eeprom512`、`eeprom8k`，或 `auto` 惰性识别。 |
| `--state-out FILE` / `--state-in FILE` | 保存或恢复可信的 v33 整机快照。 |
| `--rtc-time UNIX` | 用 Unix 秒初始化全新 GBA RTC，并作为存档读写宿主时钟；未指定时用宿主墙钟。 |
| `--tilt X,Y` | 注入 GBA 倾斜原始读数（12 位，中心约 `0x3a0`）。 |
| `--gyro RATE` | 注入 GBA 陀螺仪角速度计数。 |
| `--solar LEVEL` | 注入 GBA 光传感器等级：`0` 最亮，`255` 最暗。 |
| `--palette NAME` | 给 DMG 画面着色：`Grayscale`、`DMG Green`、`GB Pocket` 或 `GB Light`（仅 GB/GBC/SGB）。 |
| `--wav FILE` | 将 48 kHz 双声道 PCM 录成 16-bit WAV。 |
| `--avi FILE` | 将完成的帧录成 60 fps 未压缩 24-bit BGR AVI。 |
| `--script FILE` | 运行 Lua 5.4 脚本；每完成一帧调用全局 `on_frame`。 |
| `--cheats FILE` | 载入 `.cheats` 文本、libretro `.cht` 或 EZ Flash CHT；合并启用集合（仅 GBA）。 |
| `--gdb PORT` | 在 `127.0.0.1:PORT` 提供 GDB RSP，等待一个客户端后再运行（仅 GBA）。 |
| `--config FILE` | 应用 override INI：GBA `[override.XXXX]`（`savetype`、`hardware`、`idleLoop`）与 GB `[gb.override.CRC32]`（`model`、`pal[0..11]`、`mbc` 由 `gbMbcFromValue` 映射并在构造前应用；未知数值报错）。在构造前解析；显式 `--mapper` 优先于 `mbc`，显式 `--model` 优先于 GB model，`--save-kind` 优先于 savetype，`--palette` 优先于配置调色板。 |

每份卡带单独存档；快照需要相同 ROM、固件和机型。`--state-in`、`--save`、`--import-save` 是互斥的存档来源；任何输出路径不得复用输入或其它输出。仅 GBA：`--card`、`--import-save`、`--export-save`、`--save-kind`、`--rtc-time`、`--tilt`、`--gyro`、`--solar`、`--gdb`、`--cheats`。`--config` 同时适用于 GBA 与 GB 段；`--mapper` 覆盖 GB 板型；`--palette` 在 GBA 上会被拒绝。共 **22 个选项**；Phase 1 移除了旧版 RTC 尾数据切换。

## 嵌入应用

选择 `miyu-core` 进行模拟与快照，或 `miyu` 获得相同接口、会话、作弊码、调试和联机。

- `Core.init(model, rom)` 借用 ROM 至核心销毁。`step()` 执行一条指令/等待步，`runFrame()` 推进至下一个标称帧边界。`Frame.pixels` 借用 BGR555 至下一步；`rgb24(out)` 展开为 RGB24。GB/GBC 为 160×144，GBA 为 240×160，`.sgb` 为 256×224（Game Boy 窗口位于 (48, 40)）。`setKeys(mask)` 为高有效位：A、B、Select、Start、右、左、上、下、R、L。
- `drainAudio(out)` 按当前采样率输出双声道 `i16`（默认 48 kHz；`setAudioSampleRate` 支持 8,000–192,000 Hz，并丢弃已排队帧）。GBA 音频按 SOUNDBIAS 分辨率在 32.768–262.144 kHz 内部 DAC 网格上混合 PSG 与 FIFO，再用事件驱动的采样保持路径重采样到宿主采样率（偏置/钳位与 PSG 增益不变）。`WavRecorder`/`AviRecorder` 写出 16-bit 双声道 WAV 与 60 fps 未压缩 24-bit BGR AVI；CLI `--wav`/`--avi` 驱动它们。
- `setTilt(x, y)` 注入 GBA 倾斜寄存器（12 位，中心 0x3a0）或 GB/MBC7 原始加速度计计数（16 位，0x8000 为中值；由游戏的 0x55/0xaa 序列锁存）；`setTiltNormalized(x, y)` 接受钳制到 −1..+1 的归一化轴并映射到同一原始范围；`setGyro(rate)`/`setSolar(level)` 仍为 GBA 传感器（GB 上为空操作）；`rumble()` 返回电机状态。`setRtcTime(unix)` 载入 GBA RTC（在宿主时钟模式下也会钉住时间）；CLI 在未指定 `--rtc-time` 时用宿主墙钟初始化新 RTC，而 `Core.init` 仍为 2000-01-01。`setRtcHostClock(?RtcHostClock)` 挂接返回 UTC Unix 秒的宿主回调，使锁存按墙钟采样而不受模拟速度影响；`setRtcUtcOffsetMinutes(minutes)` 设置本地偏移（−720..+840）。两者均为宿主本地配置，不改变快照/尾数据布局；传 `null` 恢复确定性的模拟时钟递增。`Core.saveSize()`/`writeSave(out, now)`/`loadSave(data, now)` 使用唯一的 Miyu RTC 布局：原始电池字节加标准 16 字节 GBA 或 48 字节 GB MBC3 尾数据。`Core.batterySize()`/`readBattery()`/`writeBattery()` 处理不含尾数据的原始电池字节。`setSaveKind` 与 `Core.reset(allocator, now)`（保留 ROM、电池/RTC、附件与宿主提供的 GB 设备状态）补全接口。
- `attachBattleChipGate(flavor)`/`detachBattleChipGate()` 与 `attachGameBoyPlayer()`/`detachGameBoyPlayer()` 连接 GBA 串行设备（Gate 状态入快照；GBP 提供震动与屏幕 Logo 自动检测）。e-Reader 卡带经 `Core.queueEreaderCard(data)`（原始预解码大小）或 `Core.queueEreaderScan(image, options)`（矫正亮度图像 → 点阵）入队；`EReaderScan`/`EReaderImage`/`EReaderScanOptions` 由根包导出。GB 相机、MBC7 倾斜与打印机已有公开 `Core` API：`setCameraImage(?CameraImage)`（112×128 灰度 0–255；`CameraImage` 由根包导出）、`setTilt(x, y)` 驱动 MBC7，以及 `setPrinterEnabled(bool)`/`printerEnabled()`/`printerPages()`/`printerPixel(x, y)`（GBA 上返回 null，越界读 0）；CLI 没有 GB 相机/倾斜/打印机选项。
- `setDmgPalette([4]u16)`/`setDmgColors([12]u16)` 选择 DMG 色调；`dmgPaletteByName` 解析 `Grayscale`、`DMG Green`、`GB Pocket`、`GB Light`；`GbColorPresets`/`gbColorPresetByName` 与 `Core.setDmgColorsByName` 提供全部 48 个预设（44 个非 DMG 的 GBC/SGB 12 色组）。`Core.setSgbBorder(bool)` 切换 SGB 256×224 边框/160×144 窗口输出（宿主本地，不入快照）。内建 144 条 GBC 兼容与 46 条 SGB 偏好配色表。
- `Cheats` 是内存中的代码引擎；`CheatFiles` 将 `.cheats` 文本、libretro `.cht` 与 EZ Flash CHT 解析为命名 `Library`（`CheatFiles.Kind` 为 `.text`/`.libretro`/`.ezflash`；用 `setEnabled`/`setEnabledByName`/`enableAll` 切换，用 `apply`/`patchRom`/`toCheats` 应用）。CLI `--cheats FILE` 合并启用集合。执行钩子、GB 作弊码文件与 EZ Flash GBK 名称转换未实现。
- `Config.parse(allocator, text)` / `applyGba(core)` / `applyGb(core)`（CLI `--config FILE`）读取 GBA `[override.XXXX]`（`savetype`、`hardware`、`idleLoop`）与 GB `[gb.override.CRC32]` 段：`model` 由 `gbModelOverride(rom)` 解析，`pal[0..11]` 为 DMG 调色板，`mbc` 由 `gbMbcFromValue` 映射并通过 `Core.initWithMbc`/`initIntoWithMbc`/`bootIntoWithMbc` 在构造前应用。优先级：显式 `--mapper` > `mbc` > 卡带头/板型检测；显式 `--model` > 配置 model；`--palette` > 配置调色板。强制覆盖在 `Core.reset` 后保留；未知 `mbc` 数值报 `UnsupportedMbc`；`MBC1M` 仅自动检测。`autoModelForRom`/`firmwareModel`/`Core.bootInto(.auto)` 处理自动型号；`GbApplyResult` 为 `{matched, model, palette_applied, mbc}`；`Config.gbMbcOverride(rom)` 返回映射后的覆盖。详见[验证文档](docs/verification.md)。
- `Debugger` 提供 32 个断点与 16 个写/读/访问 watchpoint（1–32 字节）、可选寄存器/`value`/`address` 条件、256 条访问日志、`next`/`finish`、启发式栈回溯、ARM/Thumb/SM83 反汇编，以及 ELF32/ELF64 + `.sym` 符号读取（`Symbols.load`、`loadSym`、`loadAny`）。`Gdb.GdbStub` 是 RSP 编解码器；`Gdb.Server` 增加回环 TCP（`--gdb PORT`），含 target XML、内存、二进制 `X` 写入、`Z0`–`Z4`、`watch`/`rwatch`/`awatch` 停止回复、`vCont`、memory map、no-ack 与 Ctrl-C。watchpoint 仅观察 CPU 数据访问（不含 DMA/PPU 读取）；栈回溯为启发式（无 DWARF/CFI）；GDB 条件仍由客户端处理；交互式 CLI 调试器尚未实现（见 [verification](docs/verification.md#gdb-and-debugger)）。
- `Search` 搜索字节/半字/字并按变化/增大/减小筛选（仅库内；GBA 扫描原始内存，GB 扫描经总线，可能触发 mapper/RTC 副作用）。
- `Script.init(core)` / `initWithScriptPath(core, path)` 托管内置 PUC Lua 5.4.8（`-Dlua=false` stub 镜像 API）。`frame()` 依次派发 `start` → `keysRead` → `rumble`（仅变化时 0/1）→ `savedataUpdated`（原始电池变化时）→ `frame` + `on_frame`。`emu` 覆盖内存/总线、按键、时序、寄存器、`checksum`、存档、`reset` 与缓冲式状态：`saveStateBuffer([flags])` 默认 `ALL`；`loadStateBuffer(buffer[, flags[, timestamp]])` 默认 `29`（`ALL & ~SAVEDATA`），清除相应标志时保留当前电池字节/存档类型与/或 RTC，`ALL` 全部恢复。`storage` 在 `<script dir>/miyu-storage/` 持久化类 JSON bucket；脚本目录 `require` 可用。不是完整强类型对象模型/LuaJIT 环境：缺 `socket`、`image`、`input`、`canvas`、调试器对象、文件/槽接口与截图；storage 为类 JSON（不能删 bucket），`saveStateBuffer` 不能剥离 extdata。完整 API：[verification](docs/verification.md#host-apis-and-peripherals)。

## 兼容性

Miyu 是带 Zig API 与 CLI 的模拟器；各表概述覆盖范围，按优先级的差距报告见 [docs/roadmap.md](docs/roadmap.md)。

| 机型 | 已实现 | 尚未实现 |
| --- | --- | --- |
| GB / GBC / SGB | SM83、MBC1/2/3/5/30、MBC1M（完整头检测）、MMM01、MBC6、M161、HuC1、HuC3、TAMA5、MBC7（掩码式倾角锁存、实时倾角读取、精确 access 锁存、256 字节 EEPROM）、Game Boy Camera（按头部 RAM 大小，最低 8 KiB）、MBC2 256 字节打包存档、GB Printer、部分非官方板、卡带头 CRC 映射覆盖（强制 MBC3 RTC、M161、PKJD、NT 板、Li Cheng）、CGB 倍速、CGB 上 DMG 兼容模式（BIOS KEY0/FF50 切换与调色板转换；KEY0 只写）、逐点像素 FIFO、卡带总线 open-bus 锁存与 PC 距离衰减、PSG noise 子采样平均与按采样率等效的高通（DAC 关闭时仍持续滤波）、OAM/HDMA（OAM-DMA 按总线类别阻塞）、VBlank STAT 边界、DMG STAT 写入 LCDSTAT 脉冲、MBC3 RTC（标准 48 字节尾数据）、DMG 色调与按标题配色表；Super Game Boy ICD2（JOYP 包、MLT_REQ、PAL/ATTR/MASK、CHR/PCT/ATTR 传输、256×224 边框（宿主可关闭）、SOUND/SOU_TRN）；48 个内建 GB 调色板预设（4 个统一 DMG + 44 个 GBC/SGB 12 色组）；GBX v1.0 尾数据（mapper、电池/震动/计时标志、RAM 大小）；硬件修订型号选择（`mgb`、`agb`、`scgb`、`dmg0`、`cgb0`、`cgbe` 及 DMG/SGB/SGB2/CGB 变体，修订 CPU/启动后状态进入快照）；自动型号选择（`auto`）与按标题 model/调色板/MBC 覆盖（强制覆盖在 reset 后保留；MBC1M 的配置覆盖仍仅检测；显式 GBX MB1M mapper 可强制） | S-APU 实际发声（已跟踪状态/包络但未混音）；MBC1M 的配置覆盖仅自动检测；PSG 混音幅度的 bit-exact 对齐（保留归一化双极性音量）；亚 M-cycle 时序；SGB 逐行捕获；RTC 细节；GB 作弊码文件 |
| GBA | ARM7TDMI/Thumb、WAITCNT 时序、DMA（含 DMA3 捕获/接管 open-bus）、定时器、IRQ、HLE BIOS（含 SoftReset 与可调用的 SWI 0x2A 跳转表）与真实 BIOS 启动、PSG/Direct Sound（输出 8,000–192,000 Hz，默认 48 kHz；按 SOUNDBIAS 分辨率运行内部 DAC 网格）、SRAM 32/64 KiB、EEPROM 512 B/8 KiB 及 override 与 Classic NES/宝可梦改版回退、未标记卡带惰性存档识别（有歧义的 64 KiB 镜像在首次非 Flash 写入时切换为 SRAM64；由镜像推断的存档宽度会跟随后续探测）、`vbaBugCompat`、GPIO 方向/锁存与共享引脚状态（RTC SIO 与 solar/gyro/rumble 共用同一组引脚）、Flash/EEPROM busy 时序（650/30,000/115,000 周期窗口）与 DQ7 数据轮询、DQ6 翻转位及 EEPROM 忙读、模式 0–5、精灵/窗口/马赛克/混色/亮度/GREENSWAP、标题 override、倾斜/震动/光/陀螺仪、Battle Chip Gate 各变体、Game Boy Player（震动、硬件 0x40 可选开启 Logo 自动检测、0x20 强制挂载）、VFame、64 MiB 合卡、Matrix Memory 重映射（64 MiB 'M' 卡带）、e-Reader 预解码卡与矫正亮度图像照片扫描、AGB Print ROM 尾部缓冲/context（SWI 0xFA 经调试 sink 输出）；标准 16 字节 RTC 尾数据、宿主墙钟 RTC 来源与本地 UTC 偏移；感知轮询的自动检测与配置 idle-loop 跳过；调试控制台寄存器（0x04FFF600/700/780 与宿主 sink）；未连接 normal/multi 串行传输的虚拟伙伴完成；Game Boy Player 三帧按键模式（每三个匹配帧输出 0xF0，失配帧恢复宿主按键） | HBlank/Misc 与 SIO 时序边角；SOUNDBIAS sweep 与过渡调制边角；无 Dolphin 传输；无无线 |

| 宿主功能 / 格式 | 状态与限制 |
| --- | --- |
| Lua 脚本 | Lua P0 已完成：5.4.8 子集：`emu` 内存/状态/存档 API、状态标志、带参数回调、`storage` JSON bucket、兄弟 `require`、`C`/`system`/`util`/`console`。不是完整强类型对象模型/LuaJIT；缺 `socket`、`image`、`input`、`canvas`、调试器对象、文件/槽接口与截图。 |
| 调试器 / GDB | TCP GDB 服务器（`--gdb PORT`）：no-ack、`vCont`、memory map、二进制 `X` 写入、`Z0`–`Z4`、`watch`/`rwatch`/`awatch`、Ctrl-C；进程内条件断点、带条件的写/读/访问 watchpoint、访问日志、`next`/`finish`、启发式栈回溯、ARM/Thumb/SM83 反汇编、ELF32/ELF64/.sym 符号。watchpoint 仅覆盖 CPU 数据访问；无交互式 CLI 调试器或反向执行。 |
| 作弊码 | 导入 `.cheats` 文本、libretro `.cht`、EZ Flash CHT 与命名集合（`Kind` 为 `.text`/`.libretro`/`.ezflash`）；`--cheats`；GBA VBA；GameShark/CodeBreaker/Action Replay/PARv3/Game Genie，含条件、指针、填充与 PARv3 静态 IO 写入。无执行钩子、条件 ROM 补丁、GB 作弊码文件或自动加载。 |
| 内存搜索、回退、槽、输入影片 | 仅库内（CLI 未接入）。搜索缺字符串/guess/对齐/块选择；已含回退；10 个内存 `MSL1` 槽；内存输入影片与 CLI `--input`。 |
| 日志 / 配置 / 覆盖 | 无日志器；override INI 覆盖 GBA `savetype`/`hardware`/`idleLoop` 与 GB `model`/`pal[0..11]`/`mbc`（构造前应用；`MBC1M` 仅检测）；无额外主机型号。CLI 缺 `--debug`、`--log-level`、`--frameskip`、`--version`。 |
| 截图 / 录制 | CLI 输出 P6 PPM、16-bit WAV 与未压缩 AVI。无 PNG 截图/状态、Lua 图像接口或 `.mvl` 视频日志。 |
| 压缩包 / 自动加载 | 仅普通文件路径；无 zip/7z/rar ROM，也不自动加载同目录的补丁/存档/作弊码/符号/状态。 |
| 联机 / 传输 | 本地 2 机 GB/GBC 与 2–4 机 GBA、UART/JoyBus 钩子、Battle Chip Gate 与 Game Boy Player。无 Dolphin TCP 传输；GB 联机为指令粒度；端口固定；e-Reader 照片扫描通过库 API 提供（不做 PNG 解码）。 |
| 集成接口 | 仅 Zig 模块与 CLI：无 C ABI/libretro/Python 绑定，无事件回调/AV stream，无公开内存块/寄存器/图层/音频通道枚举。 |

### 格式与互操作边界

| 数据 | 互操作性 |
| --- | --- |
| 即时存档 | Miyu **v33** 是私有 `MIYU` 格式：无法载入外部 `.ss*`/PNG 状态，其它工具无法载入 Miyu 快照，v33 拒绝更早的 Miyu 快照。 |
| 电池存档 | 原始 SRAM/Flash/EEPROM 存档在标准大小下字节兼容。**RTC 存档使用唯一 Miyu 布局：** 原始电池字节加标准尾数据（GBA 16 B；GB MBC3 48 B）。使用该尾数据的存档可互操作；旧版 Miyu 24 B `RTC1` / 20 B `MB1` 尾数据不再读写。HuC3/TAMA5 的 136/40 B 布局不变（时间戳语义未验证）。 |
| 存档交换 | 仅 SPS 与 GSV（GBA 电池字节，不含 RTC/CPU 状态）。**不支持 XPS**；`.xps` 导出名按 SPS 写出。 |
| 作弊码文件 | 经 `--cheats`/`CheatFiles` 导入 `.cheats` 文本、libretro `.cht`、EZ Flash CHT。无 GB 作弊码文件、执行钩子或 GBK 名称转换。 |
| ROM 补丁 | IPS、UPS（可逆）与 BPS，仅显式 `--patch`；无同目录自动加载。 |
| 压缩包 | 不支持 zip/7z/rar ROM。 |
| 截图 / 状态 / 视频 | 无 PNG 截图/状态与 `.mvl` 视频日志；CLI 输出 PPM、WAV、AVI。 |
| e-Reader | 原始预解码卡数据（8 种大小，`--card`）、`Core.queueEreaderCard` 与矫正亮度图像照片扫描（`Core.queueEreaderScan`/`EReaderScan`）；不包含 PNG 解码器。 |
| GBX | 读取 GBX v1.0 尾数据：四字节 mapper id（ROM/MBC1/2/3/5/7、MB1M、MMM1、CAMR、HUC1/3、TAM5）、电池/震动/计时标志、大端 ROM/RAM 大小与 mapper 变量；CLI 去掉尾数据并在无显式 `--mapper`/配置覆盖时应用 mapper 与 RAM 宽度。无 GBX 写入器；未知 mapper 回退卡带头检测。 |

**兼容策略：** Miyu 原生格式：`MIYU` v33 快照、`MSL1` 存档槽、`MYM1` 输入影片。共享/标准格式：原始电池存档、标准 16/48 字节 RTC 尾数据、`.cheats` 文本/`.cht`/EZ Flash CHT、override INI、Lua 子集。不支持：外部即时存档/PNG 状态/extdata、`.mvl` 视频日志、其它前端/Qt 配置、完整强类型对象模型。行中光栅未建模（HBlank 合成）；无线/RFU 无传输实现。

[架构与代码约定](docs/architecture.md) · [验证与格式说明](docs/verification.md) · [路线图](docs/roadmap.md) · [性能锚点](docs/performance.md) · [更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md)

不分发 ROM 或固件。[MPL-2.0](LICENSE) · [第三方声明](THIRD_PARTY_NOTICES.md)
