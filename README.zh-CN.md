# Miyu

[English](README.md) · 简体中文

用 Zig 0.17.1 编写的 GB、GBC 和 GBA 模拟器，可嵌入应用或从命令行运行。

## 快速开始

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

测试无需外部 ROM。第二条命令导出第 30 帧。默认运行一帧，跳过 BIOS 启动。

`miyu [options] gb|gbc|gbc_auto|sgb|gba ROM [frames] [output.ppm]`

`gb` 使用 DMG 硬件；`gbc` 即使卡带头为 DMG-only 也强制 CGB 模式；`gbc_auto` 按卡带头在 CGB 与 DMG 兼容模式间选择；`sgb` 为带 Super Game Boy ICD2 的 DMG 硬件（SGB 调色板/属性/边框与 256×224 画面）；`sgb2` 为 Super Game Boy 2 变体（含其启动寄存器）；`gba` 使用 Game Boy Advance。

| 参数 | 用途 |
| --- | --- |
| `--bios FILE` | 从固件启动，进入卡带后开始计帧。 |
| `--patch FILE` | 在内存中应用 IPS、UPS 或 BPS 补丁。 |
| `--save FILE` | 加载游戏内存档，正常退出时原子替换。 |
| `--state-out FILE` / `--state-in FILE` | 保存或恢复可信的 v19 整机快照。 |
| `--rtc-time UNIX` | 设置宿主墙钟，用于 GBA RTC 初始化与存档快进。 |
| `--tilt X,Y` | 注入 GBA 倾斜传感器原始读数（12 位，中心约 `0x3a0`）。 |
| `--gyro RATE` | 注入 GBA 陀螺仪角速度计数。 |
| `--solar LEVEL` | 注入 GBA 光传感器等级：`0` 最亮，`255` 最暗。 |
| `--palette NAME` | 给 DMG 画面着色：`Grayscale`、`DMG Green`、`GB Pocket` 或 `GB Light`。 |
| `--wav FILE` | 将模拟出的 48 kHz 双声道 PCM 录成 16-bit WAV 文件。 |
| `--avi FILE` | 将完成的帧录成 60 fps 的未压缩 24-bit BGR AVI。 |
| `--script FILE` | 运行 Lua 5.4 脚本；每个完成帧后调用全局 `on_frame`。 |

每份卡带使用独立存档。恢复快照需要相同的 ROM、固件和机型。`--state-in` 与 `--save` 不能同时使用。

## 嵌入应用

选择一个模块：`miyu-core` 提供硬件模拟与快照；`miyu` 保留相同接口，另含会话、回退、调试和联机。

- `Core.init(model, rom)` 借用 ROM，使用期间必须保持其有效。建议在堆上分配 `Core`。
- `step()` 执行一条指令或一个等待步。`runFrame()` 推进至下一个标称帧边界。
- `Frame.pixels` 借用 BGR555 画面（红色在低 5 位），下一步可能改写。`rgb24(out)` 每像素输出 3 字节。GB/GBC 为 160×144，GBA 为 240×160；`.sgb` 为 256×224，160×144 的 Game Boy 窗口居中于 (48, 40) 的边框中。
- `setKeys(mask)` 置 1 表示按下，从低位起为 A、B、Select、Start、右、左、上、下、R、L。
- `drainAudio(out)` 按当前采样率（默认 48 kHz）输出双声道 `i16` 样本，建议每帧读取。命令行不播放声音，但 `--wav FILE` 会通过 `WavRecorder` 录音。`setAudioSampleRate(hz)` 支持 8,000–192,000 Hz，`audioSampleRate()` 返回当前值；修改采样率会丢弃旧采样率下已排队的帧。`WavRecorder.initWithSampleRate(allocator, hz)` 可写出匹配的 WAV 头。
- `WavRecorder.init(allocator)`、`append(frames)`、`encode(allocator)` 生成标准的 16-bit 双声道 48 kHz WAV；录音器拥有样本缓冲，编码结果由调用者释放。
- `AviRecorder.init(allocator)`、`append(frame)`、`encode(allocator)` 生成 60 fps 的纯视频未压缩 24-bit BGR AVI；所有帧必须保持相同尺寸。
- `setTilt(x, y)`、`setGyro(rate)`、`setSolar(level)` 注入 GBA 卡带传感器实时读数；`rumble()` 返回 GBA 或 GB 当前震动电机状态。`setRtcTime(unix)` 设置 GBA RTC；`writeSave(out, now)` 与 `loadSave(data, now)` 接收宿主时钟，用于存档持久化和离线快进。
- `attachBattleChipGate(flavor)` / `detachBattleChipGate()` 连接 GBA 多人模式 Battle Chip Gate 变体；`BattleChip.Flavor` 可选 battlechip、progress、beast_link 或 beast_link_us。`attachGameBoyPlayer()` / `detachGameBoyPlayer()` 连接 normal-32 Game Boy Player 设备，震动状态可用 `Core.rumble()` 读取。
- `setDmgPalette([4]u16)` 选择四种 BGR555 DMG 色调；`dmgPaletteByName` 解析上面的命名预设。色调属于宿主显示选项，不写入快照。
- `miyu` 模块的 `Search` 可在原始主机 RAM 中搜索字节、半字或字，不触碰 MMIO 或存档设备，并可按候选值的变化、增大或减小进行二次筛选。
- `Symbols.load(allocator, elf)` 读取 ELF32 符号名，配合 `Debugger.setSymbols` 后，trace 快照会附带覆盖下一个 PC 的符号名。
- `Gdb.GdbStub` 处理 GBA ARM 的 GDB RSP payload（`qSupported`、target XML、寄存器、内存、断点、单步与轮询式继续）；`Gdb.decodeFrame`/`encodeFrame` 负责 `$...#xx` 帧格式。
- 用 `-Dlua=false` 构建可以完全省略内置 Lua 运行时；此时 `Script.init` 返回 `error.ScriptingDisabled`。
- `Script.init(core)` 打开内置 Lua 5.4.8 运行时；`load(source, name)` 执行代码块，`frame()` 调用全局 `on_frame`，`lastError()` 返回 Lua 错误，`deinit()` 关闭状态。Lua `callbacks` 管理器支持 mGBA 风格的 `callbacks:add("frame", fn)`、`oneshot` 与 `remove`；`frame()` 先派发 `frame` 事件，再调用全局 `on_frame`。`emu` 表提供 `read8/read16/read32`、`readRange`、`write8/write16/write32`、`pc`、`cycles`、`setKeys`、`addKeys`、`clearKeys`、`addKey`、`clearKey`、`getKey`、`getKeys`、`runFrame` 与 `step`；`busRead8/16/32` 和 `busWrite8/16/32` 是内存调用的别名。元数据接口有 `platform`、`frameCounter`、`frameCycles`、`frequency`、`romSize`、`getGameTitle`、`getGameCode` 和 `checksum(type)`（0 返回大端 CRC32 字节，1 返回 MD5，2 返回 SHA1）。`emu:saveStateBuffer()` / `emu:loadStateBuffer(data)` 往返快照；`emu:getSaveData([timestamp])` / `emu:setSaveData(data[, timestamp])` 读写原始电池数据；`emu:readRegister(name)` / `emu:writeRegister(name, value)` 按名字读写 CPU 寄存器。`emu:reset([timestamp])` 会复位 CPU/外设状态并保留电池数据与附件；`Script.reset(now)` 还会派发 `reset` 回调事件，`Script.dispatch(event)` 可让宿主派发其它回调事件。`emu.read8(addr)` 和 `emu:read8(addr)` 两种调用都支持。`emu.memory` 提供原始内存域，支持 `read8/16/32`、`readRange`、`write8/16/32`、`base`、`bound`、`size` 与 `name`：GBA 有 `mem`、`bios`、`wram`、`iwram`、`io`、`palette`、`vram`、`oam`、`cart0/1/2` 以及按存档类型出现的 `sram`/`flash`/`eeprom`；GB 有 `mem`、`cart0`、`vram`、`sram`、`wram`、`oam`、`io` 与 `hram`。目前并非 mGBA 的 LuaJIT 引擎或完整对象模型：GUI/canvas、socket 与调试器脚本对象尚未实现。

## 兼容性

| 机型 | 已实现 | 尚未实现 |
| --- | --- | --- |
| GB / GBC / SGB | SM83、MBC1/2/3/5/30、MBC1M、MMM01、MBC6、M161、HuC1、HuC3、TAMA5、MBC7、Game Boy Camera、部分非官方映射、与 mGBA 对齐的卡带头 CRC 映射覆盖（强制 MBC3 RTC、M161、PKJD、NT 板、Li Cheng）、VFame 盗版卡的 SRAM 重排与越界 ROM 模式读、64 MiB 盗版合卡切 bank、CGB 倍速、CGB 硬件运行 DMG 兼容模式、像素 FIFO、OAM/HDMA、VBlank STAT 边界、MBC3 RTC、可选 DMG 色调与 mGBA 的按标题 GB 配色表；Super Game Boy ICD2（JOYP 包协议、MLT_REQ、PAL/ATTR/MASK、CHR/PCT/ATTR 传输、256×224 默认边框、SOUND/SOU_TRN 命令状态） | SNES S-APU 实际发声（已记录 SOUND/SOU_TRN 状态与包络，但未混入 PCM）；少量总线争用和 LCD/APU 时序边界 |
| GBA | ARM7TDMI/Thumb、WAITCNT 时序、DMA（含 DMA3 视频捕获与接管后的 open-bus 读回）、定时器、IRQ、HLE BIOS（含 SoftReset）与真实 BIOS 启动、与 mGBA 对齐的 PSG/Direct Sound 音频（单极混音、FIFO 环形缓冲、SOUNDBIAS）、32/64 KiB SRAM 与 EEPROM 512 B/8 KiB 自动识别、模式 0–5、普通与仿射精灵、窗口、马赛克、混色、亮度、GREENSWAP、标题 override、带宿主接口的倾斜/震动/光/陀螺仪设备，通过 `Core.attachBattleChipGate` 模拟 Battle Chip Gate / Progress / Beast Link，以及带震动和 mGBA 屏幕 Logo 自动检测的 Game Boy Player normal-32 串行设备 | 行中光栅效果、部分 HBlank 标志/SIO/Misc 时序边界、固定 48 kHz / SOUNDBIAS 过渡近似、无线与 Dolphin 传输 |

[架构与代码约定](docs/architecture.md) · [验证与格式说明](docs/verification.zh-CN.md) · [性能锚点](docs/performance.md) · [更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md)

不分发 ROM 或固件。[MPL-2.0](LICENSE) · [第三方声明](THIRD_PARTY_NOTICES.md)
