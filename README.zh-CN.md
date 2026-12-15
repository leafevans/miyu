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
| `--save-kind TYPE` | 覆盖 GBA 存档类型：`none`、`sram`、`sram64`、`flash64`、`flash128`、`eeprom512` 或 `eeprom8k`。 |
| `--state-out FILE` / `--state-in FILE` | 保存或恢复可信的 v19 整机快照。 |
| `--rtc-time UNIX` | 用 Unix 秒初始化全新 GBA RTC，并作为存档读写的宿主时钟；未指定时新 RTC 使用宿主墙钟。 |
| `--tilt X,Y` | 注入 GBA 倾斜传感器原始读数（12 位，中心约 `0x3a0`）。 |
| `--gyro RATE` | 注入 GBA 陀螺仪角速度计数。 |
| `--solar LEVEL` | 注入 GBA 光传感器等级：`0` 最亮，`255` 最暗。 |
| `--palette NAME` | 给 DMG 画面着色：`Grayscale`、`DMG Green`、`GB Pocket` 或 `GB Light`（仅 GB/GBC/SGB）。 |
| `--wav FILE` | 将模拟出的 48 kHz 双声道 PCM 录成 16-bit WAV 文件。 |
| `--avi FILE` | 将完成的帧录成 60 fps 的未压缩 24-bit BGR AVI。 |
| `--script FILE` | 运行 Lua 5.4 脚本；每个完成帧后调用全局 `on_frame`。 |

每份卡带使用独立存档。恢复快照需要相同的 ROM、固件和机型。`--state-in`、`--save` 与 `--import-save` 是互斥的存档来源，任何输出路径不得复用输入路径或其它输出路径。`--tilt`、`--gyro`、`--solar`、`--rtc-time`、`--card`、`--import-save`、`--export-save` 与 `--save-kind` 仅用于 GBA；`--palette` 在 GBA 上会被拒绝。

## 嵌入应用

选择一个模块：`miyu-core` 提供硬件模拟与快照；`miyu` 保留相同接口，另含会话、回退、调试和联机。

- `Core.init(model, rom)` 借用 ROM，使用期间必须保持其有效。建议在堆上分配 `Core`。
- `step()` 执行一条指令或一个等待步。`runFrame()` 推进至下一个标称帧边界。
- `Frame.pixels` 借用 BGR555 画面（红色在低 5 位），下一步可能改写。`rgb24(out)` 每像素输出 3 字节。GB/GBC 为 160×144，GBA 为 240×160；`.sgb` 为 256×224，160×144 的 Game Boy 窗口居中于 (48, 40) 的边框中。
- `setKeys(mask)` 置 1 表示按下，从低位起为 A、B、Select、Start、右、左、上、下、R、L。
- `drainAudio(out)` 按当前采样率（默认 48 kHz）输出双声道 `i16` 样本，建议每帧读取。命令行不播放声音，但 `--wav FILE` 会通过 `WavRecorder` 录音。`setAudioSampleRate(hz)` 支持 8,000–192,000 Hz，`audioSampleRate()` 返回当前值；修改采样率会丢弃旧采样率下已排队的帧。`WavRecorder.initWithSampleRate(allocator, hz)` 可写出匹配的 WAV 头。
- `WavRecorder.init(allocator)`、`append(frames)`、`encode(allocator)` 生成标准的 16-bit 双声道 48 kHz WAV；录音器拥有样本缓冲，编码结果由调用者释放。
- `AviRecorder.init(allocator)`、`append(frame)`、`encode(allocator)` 生成 60 fps 的纯视频未压缩 24-bit BGR AVI；所有帧必须保持相同尺寸。
- `setTilt(x, y)`、`setGyro(rate)`、`setSolar(level)` 注入 GBA 卡带传感器实时读数，在 GB 上为空操作；`rumble()` 返回 GBA 或 GB 当前震动电机状态。`setRtcTime(unix)` 设置 GBA RTC；CLI 未指定 `--rtc-time` 时会用宿主墙钟初始化新 RTC，而仅调用 `Core.init` 时仍为 2000-01-01。`writeSave(out, now)` 与 `loadSave(data, now)` 接收宿主时钟，用于存档持久化和离线快进。
- `attachBattleChipGate(flavor)` / `detachBattleChipGate()` 连接 GBA 多人模式 Battle Chip Gate 变体；`BattleChip.Flavor` 可选 battlechip、progress、beast_link 或 beast_link_us。`attachGameBoyPlayer()` / `detachGameBoyPlayer()` 连接 normal-32 Game Boy Player 设备，震动状态可用 `Core.rumble()` 读取。
- `setDmgPalette([4]u16)` 选择四种 BGR555 DMG 色调；`dmgPaletteByName` 解析上面的命名预设。色调属于宿主显示选项，不写入快照。
- `miyu` 模块的 `Search` 可搜索字节、半字或字，并按候选值的变化、增大或减小进行二次筛选。GBA 扫描读取原始 RAM/palette/VRAM/OAM/ROM 数组，避开 MMIO 与存档窗口；GB 扫描覆盖 CPU 地址空间（含卡带 RAM）并经过总线读取，可能触发 mapper/RTC 副作用。搜索仅库内可用。
- `Symbols.load(allocator, elf)` 读取 ELF32 符号名，配合 `Debugger.setSymbols` 后，trace 快照会附带覆盖下一个 PC 的符号名。
- `Gdb.GdbStub` 是 GBA ARM 的 GDB RSP 数据包编解码器（`qSupported`、target XML、寄存器、内存、`Z0`/`Z1` 断点、单步与轮询式继续）；`Gdb.decodeFrame`/`encodeFrame` 负责 `$...#xx` 帧格式。它没有 TCP listener、watchpoint、memory-map XML、二进制写入、no-ack 模式或运行中中断，不是完整的 GDB 服务器。
- 用 `-Dlua=false` 构建可以完全省略内置 Lua 运行时；此时 `Script.init` 返回 `error.ScriptingDisabled`。
- `Script.init(core)` 打开内置 Lua 5.4.8 运行时；`load(source, name)` 执行代码块，`frame()` 先派发 `frame` 回调事件再调用全局 `on_frame`，`lastError()` 返回 Lua 错误，`deinit()` 关闭状态。`emu` 提供内存读写（含 `busRead*`/`busWrite*` 别名）、`readRange`、`pc`、`cycles`/`currentCycle`、`frameCounter`/`currentFrame`、按键读写/增删、`runFrame`、`step`、元数据（`platform`、`frameCycles`、`frequency`、`romSize`、`getGameTitle`、`getGameCode`）、`checksum(type)`（0 大端 CRC32 字节、1 MD5、2 SHA1）、`saveStateBuffer`/`loadStateBuffer`、`getSaveData`/`setSaveData`、`readRegister`/`writeRegister` 与 `reset([timestamp])`。`emu.memory` 提供原始内存域，支持 `read8/16/32`、`readRange`、`write8/16/32`、`base`、`bound`、`size` 与 `name`：GBA 有 `mem`、`bios`、`wram`、`iwram`、`io`、`palette`、`vram`、`oam`、`cart0/1/2`、`sram`（mGBA 对 SRAM 与 Flash 存档的命名；`flash` 是 Miyu 的 Flash 卡别名）与 `eeprom`；GB 有 `mem`、`cart0`、`vram`、`sram`、`wram`、`oam`、`io` 与 `hram`。Lua 预置提供 `C` 常量、`system` 元数据、`util` 位掩码/矩形辅助函数和一个小型 `console` shim（`log`、`warn`、`error`、`createBuffer`）；`callbacks` 管理器支持 `add`、`oneshot`、`remove` 与 `dispatch`，`frame` 由 `frame()` 派发，`reset` 由 `emu:reset()`/`Script.reset()` 派发。这是 Miyu 的 Lua 子集，不是 mGBA 的强类型对象模型或 LuaJIT：`storage`、`socket`、`image`、`input`、`canvas` 与调试器脚本对象、状态标志、文件/槽状态接口、`loadFile`/`autoloadSave`、回调参数和大多数回调事件均未实现。详见 [验证与格式说明](docs/verification.zh-CN.md#lua-脚本) 与 [一致性审计](docs/parity.zh-CN.md#lua-脚本)。

## 兼容性

Miyu 是带 Zig API 与 CLI 的模拟器，不是可直接替换 mGBA 的宿主平台。下表概述覆盖范围和主要缺口；带证据的分域细节（严重度、影响与源码指向）见 [docs/parity.zh-CN.md](docs/parity.zh-CN.md)。

| 机型 | 已实现 | 尚未实现 |
| --- | --- | --- |
| GB / GBC / SGB | SM83、MBC1/2/3/5/30、MBC1M、MMM01、MBC6、M161、HuC1、HuC3、TAMA5、MBC7、Game Boy Camera、GB Printer、部分非官方映射、与 mGBA 对齐的卡带头 CRC 映射覆盖（强制 MBC3 RTC、M161、PKJD、NT 板、Li Cheng）、CGB 倍速、CGB 硬件运行 DMG 兼容模式、逐点像素 FIFO、OAM/HDMA、VBlank STAT 边界、MBC3 RTC、可选 DMG 色调与 mGBA 的按标题 GB 配色表；Super Game Boy ICD2（JOYP 包协议、MLT_REQ、PAL/ATTR/MASK、CHR/PCT/ATTR 传输、256×224 默认边框、SOUND/SOU_TRN 命令状态）；相机/MBC7/打印机设备模型 | SNES S-APU 实际发声（已记录 SOUND/SOU_TRN 状态与包络，但未混入 PCM；mGBA 同样没有）；自动 SGB 机型选择以及 MGB/AGB/SCGB/DMG0/CGB0/CGBE 机型；Camera/MBC7 倾斜/Printer 的公开 `Core` 接口（目前只有 `core.gb.bus.*` 字段；`setTilt` 在 GB 上为空操作）；卡带总线 open-bus 衰减；按标题的运行时 model/MBC/调色板覆盖、44 个非 DMG 命名预设与 SGB 边框开关；PSG noise/high-pass 混音；DMG STAT 写入 IRQ 特性与 M-cycle 粒度总线时序；SGB 逐行传输捕获；MBC1M/MBC2/MBC7/RTC 等型号细节 |
| GBA | ARM7TDMI/Thumb、WAITCNT 时序、DMA（含 DMA3 视频捕获与接管后的 open-bus 读回）、定时器、IRQ、HLE BIOS（含 SoftReset）与真实 BIOS 启动、与 mGBA 对齐的 PSG/Direct Sound 音频（单极混音、FIFO 环形缓冲、SOUNDBIAS；输出采样率可运行时配置为 8,000–192,000 Hz，默认 48 kHz）、32/64 KiB SRAM 与 EEPROM 512 B/8 KiB 大小识别（含 8 KiB EEPROM override 与 Classic NES/宝可梦改版回退）、模式 0–5、普通与仿射精灵、窗口、马赛克、混色、亮度、GREENSWAP、标题 override、带宿主接口的倾斜/震动/光/陀螺仪设备、通过 `Core.attachBattleChipGate` 模拟 Battle Chip Gate / Progress / Beast Link、带震动和 mGBA 屏幕 Logo 自动检测的 Game Boy Player normal-32 串行设备、VFame 盗版卡、64 MiB 盗版合卡、e-Reader 预解码卡 | 按总线访问的惰性存档自动识别、`vbaBugCompat`、按标题的运行时 override 与 idle-loop 跳过；Matrix Memory mapper；AGB Print、mGBA 调试寄存器、SWI 0x2A/0xD4；GBP 手柄按键输入；相反方向同时按下的过滤；e-Reader 照片扫描；HBlank 标志/SIO/Misc 时序边界；BG map/tile 地址回绕；GPIO 回读/方向写语义；Flash/EEPROM 忙时序；SOUNDBIAS resolution/过渡近似与 sweep 残留；无 Dolphin 传输（无线在 mGBA 中同样没有） |

| 宿主功能 / 格式 | 状态与限制 |
| --- | --- |
| Lua 脚本 | 带 `emu` 表、内存域和 `callbacks` shim 的 Lua 5.4.8 子集。不是 mGBA 的强类型对象模型或 LuaJIT；`storage`、`socket`、`image`、`input`、`canvas` 与调试器脚本对象、状态标志、文件/槽状态接口和大多数回调事件均未实现。详见 [docs/parity.zh-CN.md](docs/parity.zh-CN.md) 与下方嵌入说明。 |
| 调试器 / GDB | 进程内断点、变化 watchpoint、追踪、部分反汇编和 ELF32 符号；GDB 是与传输无关的 RSP 编解码器，没有 listener、watchpoint、memory map、二进制写入或运行中中断。没有 CLI 调试器或栈回溯。 |
| 作弊码 | 内存中的 GameShark/Game Genie/CodeBreaker/Action Replay 引擎，支持条件、指针、填充和 PARv3 静态 IO 写入；没有 mGBA `.cheats`/libretro `.cht`/EZ Flash CHT 文件、自动加载、命名启停集合、自动识别、执行钩子或 CLI/Lua 接口。 |
| 内存搜索、回退、槽、输入影片 | 仅库内模块（CLI 未接入）。搜索缺少字符串/guess/对齐/块选择；回退与 mGBA 持平；槽是 10 个内存条目与自定义 `MSL1`；输入影片保存在内存中，另有 CLI `--input` 按键计划。 |
| 日志 / 配置 / 覆盖 | 没有日志器、配置文件或 override 文件；override 表只在编译期生效；没有按标题的运行时 model/MBC/存档类型/调色板选择。CLI 是 19 个固定参数，没有 `--cheats`、`--debug`、`--gdb`、`--log-level`、`--frameskip`、`--config` 或 `--version`。 |
| 截图 / 录制 | CLI 输出 P6 PPM 帧、16-bit WAV 与未压缩 AVI。没有 PNG 截图或 PNG 状态、没有 Lua 图像接口、没有 `.mvl` 视频日志的捕获/回放。 |
| 压缩包 / 自动加载 | 只支持普通文件路径；不支持 zip/7z/rar ROM，也不会自动加载同目录的补丁/存档/作弊码/符号/状态。 |
| 联机 / 传输 | 本地 2 机 GB/GBC 与 2–4 机 GBA、UART/JoyBus 钩子、Battle Chip Gate 与 Game Boy Player。没有 Dolphin TCP 传输；GB 联机为指令粒度；端口固定；e-Reader 没有照片扫描。 |
| 集成接口 | 只有 Zig 模块与 CLI：没有 C ABI/libmgba、libretro core 或 Python 绑定，没有事件回调/AV stream，也没有公开的内存块、寄存器元数据、图层或音频通道枚举。 |

### 格式与互操作边界

| 数据 | 与 mGBA 的兼容性 |
| --- | --- |
| 即时存档 | Miyu v19 是私有的 `MIYU` 格式：无法载入 mGBA 的 `.ss*` 或 PNG 状态，mGBA 不能载入 Miyu 快照，v19 也不能载入更早的 Miyu 快照。 |
| 电池存档 | 普通原始 SRAM/Flash/EEPROM 存档在标准大小下字节兼容。**带 RTC 的存档不兼容：** GBA SIIRTC 存档追加 24 字节 Miyu `RTC1` 尾数据（mGBA：16 字节），GB MBC3 RTC 存档追加 20 字节 `MB1` 尾数据（mGBA：48 字节）。HuC3/TAMA5 尾数据在大小和打包上相同，但未验证。 |
| 存档交换 | 仅 SPS 与 GSV（GBA 电池字节，不含 RTC/CPU 状态）。**不支持 XPS**；`.xps` 导出名会写成 SPS。 |
| ROM 补丁 | IPS、UPS（可逆）与 BPS，需显式 `--patch`；没有同目录自动加载。 |
| 压缩包 | 不支持 zip/7z/rar ROM。 |
| 作弊码文件 | 不支持 mGBA `.cheats`、libretro `.cht` 或 EZ Flash CHT 导入。 |
| 截图 / 状态 / 视频 | 没有 PNG 截图或 PNG 状态，也没有 mGBA `.mvl` 视频日志；CLI 只输出 PPM、WAV、AVI。 |
| e-Reader | 仅原始预解码卡数据（8 种大小，`--card`）；不支持 PNG/照片扫描。 |
| GBX | 不读取 GBX 容器元数据；只按 GB/GBC 卡带头和内建表判断。 |

**不属于差距的项：** 无线/RFU 适配器在 mGBA HEAD 中同样没有（真正的传输缺口是 Dolphin）。行中光栅效果在 mGBA 中同样未实现：两者都在 HBlank 合成整行，因此这是共同的硬件近似，不是 Miyu 的短板。SNES S-APU PCM 输出、Game Pak DRQ、PARv3 slowdown/disable 指令与输入影片录制同样不是 mGBA 的现有功能或不属于一致性差距；输入影片、BPS 补丁、WAV/AVI 录制、HuC1 红外、SWI 0x19 `SoundBias` 与更广的 SGB 命令覆盖是 Miyu 的额外能力。详见 [docs/parity.zh-CN.md](docs/parity.zh-CN.md)。

[架构与代码约定](docs/architecture.md) · [验证与格式说明](docs/verification.zh-CN.md) · [与 mGBA 的一致性审计](docs/parity.zh-CN.md) · [性能锚点](docs/performance.md) · [更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md)

不分发 ROM 或固件。[MPL-2.0](LICENSE) · [第三方声明](THIRD_PARTY_NOTICES.md)
