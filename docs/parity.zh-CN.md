# Miyu 与 mGBA 的一致性审计

[Miyu](../README.zh-CN.md) · [English](parity.md) · [验证与格式说明](verification.zh-CN.md)

审计日期：2026-12-15。Miyu：`abfbd50` 之后的工作树，加上“[最近修正](#最近修正)”列出的改动。mGBA 基线：HEAD `bd00240`（2026-12-13），位于 `.zig-cache/reference/mgba-src`。

本页回答一个问题：**除了前端之外，Miyu 相对 mGBA 还缺什么？** 范围包括模拟核心、宿主功能模块、文件格式、CLI 与嵌入 API。仅前端的界面与工具（窗口、菜单、着色器、FFmpeg 编码、Qt 工具等）不在范围内，见[仅前端范围](#仅前端范围)。

## 简要回答

对这样一个规模的项目来说，Miyu 的模拟核心与 mGBA 相当接近。ARM7TDMI/Thumb 与 SM83 核心、GBA 总线/DMA/定时器/IRQ/HLE BIOS、GBA PPU 功能集、GB/GBC/SGB 的 mapper 家族与大部分 PPU/APU/定时器/DMA 行为、以及音频模型都经过核对，整体对齐。缺口集中在**宿主平台**：脚本对象模型、调试器与 GDB 服务器、作弊码文件生态、日志/配置/覆盖、状态与截图工具、压缩包，以及让现有 mGBA 宿主能够采用的 C ABI/libretro/Python 集成。第二组较小的是**格式互操作**（即时存档、带 RTC 的电池尾数据、PNG、`.mvl`、作弊码文件）。其余是一系列具体的 GBA/GB 精度与外设访问差异，多数属于边缘情况。

| # | 领域 | 仍然缺少 | 严重度 | 实际影响 |
| ---: | --- | --- | --- | --- |
| 1 | 集成 / API | C ABI/libmgba、libretro core、Python 绑定；事件回调与 AV stream；公开的内存块、寄存器元数据、图层与音频通道 API；游戏信息与动态 ROM/存档生命周期 API | **高**（对采用而言） | 现有 mGBA、libretro、Python 宿主需要新绑定或移植；通用调试/监视工具无法枚举机器状态。不是硬件模拟缺口。 |
| 2 | Lua 脚本 | mGBA 的强类型对象模型与 LuaJIT 兼容；`storage`、`socket`、`image`、`input`、`canvas`；状态标志、文件/槽状态接口、`loadFile`/`autoloadSave`；大多数回调事件及其参数；`require` 限制在脚本目录 | **高** | 只有使用基本内存/按键/帧操作的脚本能小幅修改后移植；大多数非平凡 mGBA Lua 工具会失败或悄然产生不同行为。 |
| 3 | 调试器 / GDB | 没有 CLI 调试器、栈回溯、条件/读/写 watchpoint、完整的 ARM/Thumb/SM83 反汇编或 `.sym` 符号；GDB stub 没有 listener、watchpoint、memory-map XML、二进制写入或运行中中断 | **高** | 开箱即用没有交互式调试；宿主可以围绕编解码器搭一个玩具桥，但无法匹敌 mGBA 的 GDB/调试器体验。 |
| 4 | 作弊码 | 没有 `.cheats`/libretro `.cht`/EZ Flash CHT 解析、自动加载、命名的启停集合、自动识别、执行钩子，也没有 CLI/Lua 接入；只有单一扁平内存集合 | **高** | 无法导入或管理 mGBA 作弊码库；依赖钩子的代码静默无效；发布版 CLI 完全没有作弊码功能。 |
| 5 | 配置、日志、覆盖、CLI | 没有日志器、配置/覆盖文件、运行时按标题覆盖；固定的 19 参数 CLI，没有 `--cheats`、`--debug`、`--gdb`、`--log-level`、`--frameskip`、`--config` 或 `--version` | **高** | 失败不透明（没有核心警告）；存档类型/硬件/idle-loop 行为在编译期固定；无法复现 mGBA 风格的无头自动化。 |
| 6 | 格式 / 互操作 | 即时存档仅 Miyu v19；带 RTC 的电池存档使用 Miyu 尾数据；没有 zip/7z 压缩包、PNG 截图/状态、mGBA `.mvl` 或 mGBA 作弊码文件 | **中高** | 状态、RTC 存档、压缩 ROM、PNG 状态检查与作弊码文件无法与 mGBA 工具交换。普通原始电池存档与 IPS/UPS/BPS 补丁没有问题。 |
| 7 | 状态、槽、截图、视频日志 | 10 个内存槽与自定义 `MSL1`；没有状态标志/extdata/截图/文件；没有 PNG 图像 API；没有视频日志（CLI 只写 PPM、WAV、AVI） | **中高** | 没有持久化缩略图、PNG 状态检查或确定性视频日志捕获/回放。 |
| 8 | GBA 硬件边缘情况 | 按总线访问的惰性存档自动识别、`vbaBugCompat`、按标题配置覆盖、Matrix Memory mapper、AGB Print/调试寄存器/SWI 0x2A/0xD4、GBP 按键回调、PPU map/tile 回绕、GPIO 回读/方向语义、Flash/EEPROM 忙时序 | **中** | 未标记的存档卡带与部分改版会得到错误的存档类型/RTC；特定标题/自制程序与边缘渲染不同。 |
| 9 | GB/GBC/SGB 硬件边缘情况 | GB 相机/MBC7/打印机只能通过内部字段；没有自动 SGB 与 MGB/AGB 机型；卡带总线 open bus 缺失；PSG noise/high-pass 混音；DMG STAT 写入特性与 M-cycle 总线批处理；SGB 传输捕获粒度；设备/mapper 细节 | **中** | 相机/倾斜/打印机通过公开 API 无法使用，除非宿主直接访问 `core.gb.bus`；带 SGB 标记的游戏未指定 `--model sgb` 时会按 DMG 运行；时序敏感软件可能不同。 |
| 10 | 联机 / 传输 | 没有 Dolphin JoyBus 传输；GB 联机为指令粒度；端口成员固定；UART/JoyBus/打印机钩子不在 `Core` 门面上 | **中** | 无法进行 GBA↔GameCube/Dolphin 连接；逐位时序的 GB 联机软件有风险；桥接真实串口对端需要自行编写宿主代码。 |

以下各项**不在**缺口列表中，因为它们不是 Miyu 与 mGBA 的差距：无线/RFU 适配器模拟（mGBA HEAD 同样没有）、行中光栅效果（mGBA 也在 HBlank 合成整行）、SNES S-APU PCM 输出（mGBA 同样没有）、Game Pak DRQ（两者都未实现）、PARv3 slowdown/disable 指令（两者都未实现）、输入影片录制（mGBA HEAD 没有输入影片功能；Miyu 的是额外能力）。详见[不属于差距的项](#5-不属于差距的项已对齐双方都未实现或-miyu-领先)。

## 审计方法

证据来自只读的静态源码对比，记录在 `.zig-cache/parity-audit/` 下的四份工作产物中（不在版本控制内）：

| 产物 | 覆盖范围 |
| --- | --- |
| `.zig-cache/parity-audit/gba.md` | GBA 硬件/核心：存档类型、RTC、SoftReset、PPU、GPIO、CPU/总线/DMA/定时器/IRQ/BIOS、音频、SIO/外设 |
| `.zig-cache/parity-audit/gb.md` | GB/GBC/SGB：外设、机型/SGB 检测、open bus、覆盖表、APU、PPU/时序、mapper/存档/RTC、串口/联机、SGB |
| `.zig-cache/parity-audit/host.md` | 宿主功能：脚本、调试器/GDB、作弊码/搜索、日志/配置、状态/槽/截图、联机、压缩包、CLI、API 表面 |
| `.zig-cache/parity-audit/format.md` | 即时存档、电池存档尾数据、SPS/GSV 交换、作弊码、影片、补丁、压缩包、e-Reader、PNG、覆盖表 |

每份产物都引用了双方的源码文件。标为“源码已核对”的条目是直接的代码对代码比较；除非明确提到差分探针（主要是 45 例 GBA 音频探针与套件成绩），运行时影响是推断的。本次审计本身没有运行 ROM 探针。行号可能变动，请以文件名作为持久指向。mGBA 参考位于 `.zig-cache/reference/mgba-src` 的 `bd00240`。

## 最近修正

这些是审计中发现的开放问题，在当前树中已经是**当前行为**（发布本页前已在源码中核对），因此不再列为缺口；仍然存在的相邻限制会另行说明。

- **GBA HLE `SoftReset`（SWI 0x00）** 现在除 IRQ/Supervisor 栈外，还安装 System 栈 `SP=0x03007F00` 与 `LR=target`，清除 r0–r12/标志并在 System 模式继续执行；封装层会应用这一状态。证据：`src/cpu/arm.zig`（`softReset`）与 `src/gba.zig`。mGBA 参考：`src/gba/hle-bios.s`、`src/gba/bios.c`。
- **GBA EEPROM override 现在强制 8 KiB 器件。** 104 项 override 表直接产生 `eeprom8k`（而非临时的 512 字节类型），因此 mGBA 标为 `GBA_SAVEDATA_EEPROM` 的标题即使从未访问高 block，也会得到 8 KiB 电池。还增加了回退规则：以 `F` 开头的 Classic NES Series 游戏代码（8 KiB EEPROM），以及未知的 Gen III 宝可梦改版标题 / `AXVE`（128 KiB Flash + RTC）。证据：`src/gba/overrides.zig`、`src/gba.zig` 初始化。仍缺少：按总线访问的惰性自动识别、`vbaBugCompat`、idle-loop 与按标题配置覆盖（见 [GBA 缺口](#1-模拟核心--gba-硬件)）。
- **CLI 会用宿主墙钟初始化新的 GBA RTC**，除非给出 `--rtc-time`，或载入的电池存档 / `--state-in` 提供了持久化日历。证据：`src/cli/main.zig`（`host_now`、RTC 初始化）。仍然成立：单独调用 `Core.init` 时日历仍为 2000-01-01，也没有宿主 RTC 回调；嵌入者需自行调用 `Core.setRtcTime`。RTC 电池尾数据仍是 Miyu 特有的（见[格式](#4-文件格式与互操作性)）。
- **GDB stub 不再声明 `QStartNoAckMode+`**；`QStartNoAckMode` 以空回复应答，帧仍带校验。证据：`src/debugger/gdb.zig`。其余 GDB 限制见下文。
- **`Core.reset` 保留宿主提供的 GB 卡带外设**：相机图像、打印机连接与 MBC7 倾斜读数在复位后仍然保留。证据：`src/core.zig` 复位路径。它们仍只能通过内部 `core.gb.bus.*` 字段访问（没有 `Core` API）。
- **Lua 增补**列在 [Lua 脚本](#lua-脚本) 中；更大的对象模型缺口仍然存在。

## 1. 模拟核心 —— GBA 硬件

基线：`.zig-cache/parity-audit/gba.md`。CPU 指令集、总线时序（WAITCNT、预取、open bus）、DMA、定时器、IRQ/HALT/STOP、HLE BIOS 调用集、PPU 功能集与 PSG/Direct Sound 模型经过核对，等价或接近；剩余差异如下。

| 缺口 | 严重度 | 影响 | 证据（Miyu / mGBA） |
| --- | --- | --- | --- |
| **按总线访问的惰性存档类型自动识别。** Miyu 在初始化时对整份 ROM 扫描一次 `FLASH1M_V`/`FLASH512_V`/`FLASH_V`/`EEPROM_V` 标记，默认为 32 KiB SRAM；不会在首次 SRAM、EEPROM 窗口或 Flash 解锁访问时提升临时类型。静态 104 项表与新增的 `F***` / 宝可梦改版回退覆盖已知标题。 | **中高** | 未标记的 Flash/EEPROM 卡带（自制程序、部分商业或改版标题）会被当作 SRAM，存档静默失败。唯一变通是 `--save-kind`。 | `src/gba/save.zig`（`detect`）、`src/gba.zig` 初始化；mGBA `src/gba/memory.c`（SRAM/EEPROM/Flash 提升）、`dma.c`、`overrides.c`；format 审计 A4 |
| **没有按标题的运行时覆盖或 `vbaBugCompat`。** mGBA 读取 `[override.XXXX]` 配置（`savetype`、`hardware`、`idleLoop`），对 Ruby/Emerald 改版应用 `vbaBugCompat`（LZ77 越界容忍、GPIO 锁存），并可写回 override。Miyu 只有静态表、`--save-kind`，没有 `idleLoop` 或 `vbaBugCompat`。 | 中低 | 无法在不重新编译的情况下覆盖误判标题的存档类型/RTC/传感器；依赖 VBA bug 兼容的宝可梦改版可能不同；不跳过 idle loop。 | `src/gba/overrides.zig`、`src/gba.zig`；mGBA `src/gba/overrides.c`、`bios.c`、`gpio.c`；GBA 审计 §2.1 |
| **Matrix Memory 64 MiB mapper 缺失。** mGBA 复位并服务 `0x00800100..0x0080013C` 的 64 MiB Matrix 烧录卡映射寄存器并快照映射表；Miyu 的 ROM 视图只认识普通 ROM、合卡与 VFame。 | 中 | 使用 Matrix 映射的 64 MiB 标题/自制程序能加载但重映射命令被忽略。 | `src/gba.zig` ROM 视图；mGBA `src/gba/cart/matrix.c`、`memory.c`、`serialize.c`；GBA 审计 §2.4 |
| **AGB Print、mGBA 调试寄存器、SWI 0x2A 跳转表与 SWI 0xD4 变通缺失。** AGB Print（SWI 0xFA + ROM 尾部协议）、`0x04FFF780/0x04FFF7xx` 调试控制台寄存器、64 字节 SoundDriver 跳转表与 SWI 0xD4 bug 跳转均未实现。 | 低中 | 使用 AGB Print 或 mGBA 调试控制台的自制/测试 ROM 没有输出；使用 SWI 0x2A 或 0xD4 约定的标题会失败。 | `src/gba/bios.zig`、`src/gba.zig`；mGBA `src/gba/memory.c`、`io.c`、`hle-bios.s`、`bios.c`；GBA 审计 §2.7 |
| **Game Boy Player 按键回调 / `inputsPosted` 缺失。** 显式 GBP 连接、normal-32 回复、震动与屏幕 Logo 自动检测都有，但按键读取从不被替换，也不跟踪逐帧 `inputsPosted`。 | 低 | 通过 GBP 键盘轮询 GameCube 按键的游戏，以及与之相关的 Logo 帧时序不同。 | `src/gba/gameboyplayer.zig`、`src/gba.zig`；mGBA `src/gba/sio/gbp.c`；GBA 审计 §2.9 |
| **相反方向同时按下的过滤缺失。** `L+R` 与 `U+D` 会到达游戏；mGBA 默认屏蔽。 | 低 | 同时按相反方向对游戏可见。 | `src/gba/keypad`/核心按键处理；mGBA `src/gba/io.c`；GBA 审计 §2.9 |
| **e-Reader 相机图像扫描器缺失。** 8 种预解码原始卡带大小、寄存器协议、队列、Flash 存档、校准与 LED IRQ 都有；mGBA 的 anchors → blocks → dot-code 图像扫描没有。 | 低（宿主功能） | 用户必须获得已解码的卡带数据；不支持 PNG/照片扫描。 | `src/gba/dotcode.zig`、`src/gba/ereader.zig`；mGBA `src/gba/cart/ereader.c`；GBA 审计 §2.9、format 审计 A4 |
| **idle-loop 检测/跳过缺失。** 有 HALT 等待；没有循环检测或 `idleOptimization` 设置。 | 低（仅性能） | CPU 在轮询循环中自旋消耗宿主时间；预期没有状态差异。 | `src/gba*`；mGBA `src/gba/memory.c`、`core.c`、`overrides.c`；GBA 审计 §2.10 |
| **PPU map/tile 地址回绕不同。** 文本/仿射 BG map 与 tile 数据在 64 KiB / 32 个 screen block 处回绕；mGBA 与 NanoBoyAdvance 按线性寻址，并把位于/超过 `0x10000` 的 tile 数据视为透明。 | 低 | 放在 VRAM 末尾的 64×32/64×64 文本或 1024×1024 仿射 BG，以及 char-base+index 超过 64 KiB 的情况渲染不同。 | `src/gba/video/background.zig`；mGBA `src/gba/renderers/software-mode0.c`、`software-bg.c`；GBA 审计 §2.5 |
| **GPIO 回读/方向写语义不同。** 关闭回读时读取落到卡带 ROM 字节而非 0；方向写入不会重算 pin 状态或运行传感器边沿逻辑，直到 DATA 写入；RTC+solar 组合逻辑可能漏掉 pin 1 上的 RTC SIO。 | 低 | 直接操作 GPIO 的软件以及 RTC+solar 组合卡带（如 Boktai）可能观察到不同值。 | `src/gba.zig`、`src/cartridge/devices.zig`、`src/gba/rtc.zig`；mGBA `src/gba/cart/gpio.c`；GBA 审计 §2.6 |
| **Flash/EEPROM 忙时序与状态轮询缺失。** 写入立即生效；EEPROM 写入后立刻读取可能返回旧的 1；不建模 Q7/Q6 轮询。 | 中（已记录近似） | 依赖轮询 Flash DQ7/Q6 或 EEPROM busy 而非固定延迟的游戏可能过早保存或误判完成。 | `src/gba/save.zig`；mGBA `src/gba/savedata.c`；GBA 审计 §2.13 |
| **e-Reader Flash 寄存器细节简化；倾斜默认值与宿主缩放不同。** e-Reader 忽略 `reg.unknown` 高位；第一次锁存前倾斜读数为 0x3A0（mGBA 为 0xFFF），`setTilt` 接受原始 12 位值而 mGBA 会归一化宿主来源。 | 低 | 直接操作未记录 e-Reader 位、或移植 mGBA lux/tilt 缩放的宿主会看到小差异。 | `src/gba/ereader.zig`、`src/cartridge/devices.zig`；mGBA `src/gba/cart/ereader.c`、`gpio.c`；GBA 审计 §2.14–2.15 |
| **RTC 时钟来源与嵌入者默认值。** CLI 现在用宿主墙钟初始化新 RTC，但单独 `Core.init` 仍从 2000-01-01 开始，也没有宿主 RTC provider：Miyu 按模拟周期推进日历并只在存/读档时快进，而 mGBA 每次 RTC 读取都取 `mRTCSource`/宿主 `time(0)`。 | 低中 | 不调用 `Core.setRtcTime` 的嵌入者会看到 2000 年 1 月；时间随模拟推进而非墙钟；对 DATETIME/TIME 的客端写入会被接受（更接近硬件，但不同于 mGBA）。 | `src/gba/rtc.zig`、`src/core.zig`（`setRtcTime`）、`src/cli/main.zig`；mGBA `src/gba/cart/gpio.c`；GBA 审计 §2.2 |

**已对齐 / 已确认等价（不是缺口）：** ARM7TDMI 与 Thumb 指令类、异常/bank/PC 特性；WAITCNT、预取、open bus 与 DMA 接管总线值；全部 4 个 DMA 通道与触发模式（Game Pak DRQ 两者都未实现）；定时器含级联；IRQ/HALT/STOP；HLE SWI（其中 `SoundBias` **领先**于 mGBA，后者将其 stub）；PPU 模式 0–5、精灵、窗口、马赛克、混色/亮度、GREENSWAP、强制空白与逐行使能管线；PSG/Direct Sound FIFO 环、DMA 请求阈值、SOUNDBIAS 钳位与稳态值（45 例差分探针）；SRAM 32/64 KiB、Flash 64/128 KiB、EEPROM 512 B/8 KiB 的命令/ID/bank/擦除协议与 EEPROM DMA 宽度寻址；e-Reader 已解码卡带路径；104 项游戏代码 override 行；VFame 与 64 MiB 盗版合卡。

## 2. 模拟核心 —— GB / GBC / SGB 硬件

基线：`.zig-cache/parity-audit/gb.md`。所有 mGBA GB mapper 家族、26 项卡带头 CRC mapper 覆盖与 144/46 配色表、SGB ICD2 命令状态机（比 mGBA 核心自身实现更多命令）、APU 的 DMG/CGB 特性、OAM/HDMA 状态机与 DIV/TIMA 边沿处理都已具备。剩余差异：

| 缺口 | 严重度 | 影响 | 证据（Miyu / mGBA） |
| --- | --- | --- | --- |
| **GB 相机帧、MBC7 倾斜与 GB Printer 无法通过 `Core` API 访问。** 实现存在并在总线层有测试，但唯一接入点是内部字段（`core.gb.bus.camera.image`、`bus.printer.enabled`、`bus.mbc7.tilt_x/y`）；`Core.setTilt`/`setGyro`/`setSolar` 在 `.gb` 上为空操作；没有相机/打印机连接函数。`Core.reset` 现在会保留这些宿主提供的值。 | **高**（对这些设备而言） | 从公开 API 看相机不捕获、MBC7 是冻结的中位传感器、打印机保持断开。嵌入者必须接触内部字段；CLI 没有 GB 相机/倾斜/打印机选项。 | `src/core.zig`、`src/cartridge/camera.zig`、`src/cartridge/devices.zig`、`src/gb/serial.zig`；mGBA `src/gb/core.c`（`_GBCoreSetPeripheral`）、`src/gb/mbc/pocket-cam.c`、`src/gb/mbc/mbc.c`、`src/gb/sio/printer.c`；GB 审计 §1 |
| **没有自动 SGB 机型选择；缺少 MGB/AGB/SCGB/DMG0/CGB0/CGBE 机型。** `gbc_auto` 硬编码 `.sgb = false`，`.gb` 始终是 DMG；SGB 需要显式 `--model sgb`/`sgb2`。mGBA 的 `GBDetectModel` 会按卡带头选择 SGB，并提供额外硬件机型；运行 GB 卡的 AGB（GBA 上的 GB Player 硬件）不可用。 | **中高** | 通过正常 `gbc_auto` 路径启动的 SGB 增强 DMG 标题会悄然失去 SGB 边框/调色板/MLT_REQ，除非用户选择 `sgb`。Pocket/GB Player 机型变体及其音频/总线差异不可用。 | `src/core.zig`（`Model`、`gbc_auto`）、`src/cli/options.zig`；mGBA `src/gb/gb.c`（`GBDetectModel`、`GBValidModels`）、`include/mgba/gb/interface.h`；GB 审计 §2 |
| **未建模卡带总线 open bus/衰减；越界读取不同。** 关闭的卡带 RAM 返回 `0xFF`；超过 `rom.len` 的读取对所有 mapper 都按 ROM 大小取模（有意的盗版板惯例），而 mGBA 会锁存最后一个卡带总线值并带衰减计数，ROM 之外返回 `0xFF`。 | 中 | 探测 open bus 或读取超大/镜像 dump 的软件/测试 ROM 会看到不同值。 | `src/gb.zig`；mGBA `src/gb/memory.c`、`mbc.c`；GB 审计 §3 |
| **GB 没有运行时配置/覆盖层；缺少 44 个命名配色预设、SGB 边框开关与相反方向过滤。** 覆盖只在编译期（26 个 mapper CRC、144/46 配色 CRC）；只有 4 个 DMG 预设；SGB 画面始终 256×224；`L+R`/`U+D` 不过滤。`--mapper` 只能强制非官方板类型，`Core.setDmgColors` 提供自定义 12 色控制。 | 中 | 用户无法像 mGBA 配置那样按标题修正误判/坏头卡带或选择 model/MBC/调色板；缺少 12 个 GBC 与 32 个 SGB 命名预设；无法隐藏 SGB 边框。 | `src/gb/overrides.zig`、`src/gb/color_overrides.zig`、`src/gb/video.zig`、`src/core.zig`；mGBA `src/gb/overrides.c`、`core.c`、`io.c`；GB 审计 §4 |
| **GB PSG 的 noise 通道与 high-pass 不等价于 mGBA。** Miyu 在宿主采样率边界按瞬时通道状态混音；noise 只使用最后一个稳定 LFSR 状态；high-pass 在输出采样率运行。mGBA 以 32 样本批次渲染，在窗口内平均 noise 步进，并在内部流上应用固定滤波器。 | 中（音频细节） | 高频率 noise（小 NR43 divisor / 窄 LFSR）相对 mGBA 会产生混叠并改变音色/电平；滤波器瞬态/DC 行为不同。 | `src/audio.zig`；mGBA `src/gb/audio.c`；GB 审计 §5 |
| **DMG STAT 写入 IRQ 特性缺失；CPU 总线时序仍按 M-cycle 批处理。** DMG 上写 STAT 不会在一个周期内选中全部 STAT IRQ 源；CPU 内存访问在 M-cycle 边界计费，因此定时器/PPU/DMA 事件不能落在 M-cycle 中间。 | 中 | 使用 STAT 写入技巧的部分 DMG 软件行为不同；STAT/LYC/TIMA 边沿等亚 M-cycle 寄存器写入时序可能与 mGBA 相差几个 T-cycle。 | `src/gb/video.zig`、`src/gb.zig`；mGBA `src/gb/video.c`、`src/sm83/*`；GB 审计 §6 |
| **SGB VRAM 传输捕获只在帧末进行。** 整个 160×144 screen-index 缓冲在帧末一次性打包为 4 KiB；mGBA 在传输帧渲染时逐 scanline 捕获 CHR/PCT/ATTR/PAL。 | 低中 | 在 `CHR_TRN`/`PCT_TRN`/`ATTR_TRN`/`PAL_TRN`/`SOU_TRN` 捕获帧中修改 VRAM/SCX/SCY/调色板不会被正确反映。 | `src/gb/sgb.zig`；mGBA `src/gb/renderers/software.c`；GB 审计 §7 |
| **Mapper/设备模型差异。** MBC1M 检测只检查 4 字节前缀（mGBA 校验完整头部）；MBC2 存档为 512 B、每字节一个 nibble（mGBA 为 256 B 打包），`headerRamSize(1)` 也不同；MBC7 锁存要求精确 `0x55`/`0xAA`（mGBA 做掩码），倾斜为锁存值（mGBA 实时）；Camera 强制 128 KiB RAM 并在保存寄存器写入之后再捕获（mGBA 先捕获）；MBC3 RTC 按模拟周期计时（mGBA 宿主时间），用 0→1 锁存边沿和 20 字节尾数据（mGBA 48 字节）；TAMA5 页区分较粗；HuC3 蜂鸣器/闹钟回调被忽略；不读取 GBX 元数据。 | 低中 | 主要是存档互操作与边缘板卡行为：MBC2 存档文件大小/布局不同，损坏 dump 上可能误判 MBC1M，RTC 卡带保持不同的时间语义。没有 mapper 家族缺失。 | `src/cartridge/mappers.zig`、`src/cartridge/devices.zig`、`src/cartridge/camera.zig`、`src/cartridge/clock_mapper.zig`、`src/gb/rtc.zig`、`src/gb.zig`；mGBA `src/gb/mbc/*.c`、`src/gb/mbc.c`；GB 审计 §7 |
| **串口/联机时序与接线。** GB 联机交换在指令粒度完成，并要求对端已武装外部时钟；mGBA 的 lockstep 以 512 周期递增推进，处理逐位串口状态与同时主控。端口在初始化时固定（无热插拔）；Printer 缓冲整个数据包（mGBA 边到边处理）；UART/JoyBus/打印机钩子只在结构体层，不在 `Core` 方法上。 | 中 | 时序敏感的 GB 联机软件可能不同；桥接真实 UART/TCP 对端或连接打印机需要自定义宿主代码。本地 2 机 GB 联机与 2–4 机 GBA 可玩。 | `src/features/link.zig`、`src/gb/serial.zig`、`src/gba/sio.zig`、`src/cartridge/devices.zig`；mGBA `src/gb/sio/lockstep.c`、`printer.c`、`src/gba/sio/*`；GB 审计 §8、host 审计 Gap 6 |

**已对齐 / 已确认等价（不是缺口）：** mGBA `GBMemoryBankControllerType` 的全部 mapper 家族（none、MBC1/1M/2/3/5/6/7、MMM01、HuC1、HuC3、Pocket Camera、TAMA5、M161、MBC3 RTC、MBC5 rumble 与 10 种非官方板）；26/144/46 覆盖表 CRC 完全一致；SGB ICD2 接收器与已解码命令集；PSG sweep、envelope zombie/dead 状态、wave-RAM 窗口、DMG 触发腐蚀、帧序列器、DIV 边沿时钟与 PCM12/PCM34 读回；定时器/DIV/TIMA/TAC 边沿；OAM DMA 与 HDMA 状态；RTC 锁存/跨日；boot-ROM 映射与启动后 I/O/DIV/HRAM；HuC1 IR 寄存器（领先 mGBA）；逐点像素 FIFO 与 CGB 提前 OAM-STAT 边沿（都比 mGBA 更细）。

## 3. 宿主功能

基线：`.zig-cache/parity-audit/host.md`。Miyu 是一个有能力的无头模拟器，带有作弊码、内存搜索、回退、槽、输入影片、联机/多人、e-Reader、GDB 编解码、Lua 子集与 WAV/AVI 录制的独立 Zig 模块。它作为宿主平台还远未接近 mGBA：其中许多模块仅库内可用、发布版 CLI 无法触达，而宿主生态（脚本对象模型、调试器、作弊码文件、日志/配置、集成 API）基本缺失。

### Lua 脚本

当前状态：`miyu.Script` 内置 PUC Lua 5.4.8（不是 LuaJIT）。`emu` 表提供内存/总线读写、范围读取、`pc`、`cycles`/`currentCycle`、`frameCounter`/`currentFrame`、`frameCycles`、`frequency`、`romSize`、`platform`、标题/代码、按键状态操作、`runFrame`/`step`、`checksum`、缓冲式状态读写、原始电池读写、具名寄存器访问与 `reset([timestamp])`；`emu.memory` 暴露原始内存域（`sram` 是 mGBA 对 SRAM 与 Flash 的命名；`flash` 是 Miyu 别名）。预置增加 `C` 常量（`PLATFORM`、`CHECKSUM`、`SAVESTATE`、`GBA_KEY`、`GB_KEY`）、`system`、`util`（`makeBitmask`、`expandBitmask`、`newRectangle`、`newSize`）和一个小型 `console` shim（`log`/`warn`/`error`/`createBuffer`）。`callbacks` 支持 add/oneshot/remove/dispatch；`frame` 由 `Script.frame` 派发，`reset` 由 `emu:reset`/`Script.reset` 派发。这缩小了但并未消除脚本差距：

| 缺口 | mGBA | Miyu | 严重度 |
| --- | --- | --- | --- |
| 对象模型 / 引擎 | 强类型 `mScriptContext`/`mScriptEngine`、核心+适配器方法、LuaJIT 或系统 Lua；反射式对象 | 基于 PUC Lua 5.4.8 的普通全局 `emu` 表。使用 LuaJIT/Lua 5.1 习惯（`unpack`、`bit`、`loadstring`）的脚本会失败，整数/位运算语义也不同。 | 高 |
| 模块 | 无头宿主挂载 `image`（PNG）、`console`（日志器）、`socket`（TCP）与 `storage`（JSON buckets）；Qt 另加 `canvas`/`input` | `console` 只有上述 stdout/stderr/TextBuffer shim；**没有 `storage`、`socket`、`image`、`input` 或 `canvas`** | 高 |
| 状态 / 文件 / 槽 API | `loadFile`、`autoloadSave`、`loadSaveFile`；带标志（`SAVESTATE_*`）与截图的 `saveStateSlot`/`saveStateFile`/`loadStateSlot`/`loadStateFile`；旋转/光传感器回调 | 只有缓冲式状态与存档 API。**没有标志**（载入状态总是连同电池数据一起恢复），没有文件/槽状态方法，没有截图，没有 `loadFile`/自动加载。 | 高 |
| 回调 | 事件 `alarm`、`crashed`、`frame`、`keysRead`、`reset`、`rumble`、`savedataUpdated`、`sleep`、`shutdown`、`start`、`stop`、`memoryBlocksChanged` 由真实核心回调接线并带参数 | 有 `callbacks` 管理器，但只有 `frame`（由 `Script.frame`）与 `reset`（由 `emu:reset`/`Script.reset`）自动派发；其它事件需要宿主 `Script.dispatch`；**回调参数被丢弃**，因此 `rumble` 布尔值/alarm 负载无法投递。 | 高 |
| 调试器脚本 | `setBreakpoint`、`setWatchpoint`、`setRangeWatchpoint`、`clearBreakpoint` | 无 | 中 |
| 标准库元数据 | `C.WATCHPOINT_TYPE`、真实的 `system.*` 元数据、`script.dir`/`script.path`、`require` 限制在脚本目录 | `C` 缺少 `WATCHPOINT_TYPE`；`system.version` 是占位值 `0.0.0`；没有 `script.dir`/`script.path`；`require` 使用进程 `package.path`/CWD；`load(source, name)` 忽略 `name`。 | 中 |
| 内存元数据 | 内存块按实际 ROM/SRAM 大小；读写遵循块规则 | 手写域：GB `cart0` 总是报告 `0x800000`（8 MiB）、`sram` 总是 `0x8000`，与实际大小无关；GBA `cart0` 报告已加载 ROM 长度而非 mGBA 的 32 MiB 窗口；回绕由 Miyu 定义。 | 中 |
| 状态标志 | `loadStateBuffer` 默认除 savedata 外的全部；标志选择 screenshot/savedata/cheats/RTC/metadata | 没有标志；总是恢复完整快照。 | 中 |
| API 拼写 | `emu:currentFrame()`/`emu:currentCycle()`；没有全局 `on_frame` | 两种拼写现在都别名 `frameCounter`/`cycles`；全局 `on_frame` 仍是 Miyu 特有的便利钩子。 | 低 / 不是缺口 |

审计后已关闭：`callbacks` 的 add/oneshot/remove 签名、`C.PLATFORM`/`CHECKSUM`/`SAVESTATE`/`GBA_KEY`/`GB_KEY`、四个 `util` 辅助函数、`console` shim、`currentFrame`/`currentCycle`、`emu:reset` 成功后派发 `reset`、以 `sram` 命名 Flash 与 `flash` 别名。上表中更大的对象模型、模块、文件/槽与回调事件缺口仍然存在。

### 调试器与 GDB

| 领域 | mGBA | Miyu / 剩余缺口 | 严重度 |
| --- | --- | --- | --- |
| 交互式调试器 | 带表达式、断点/读/写/范围 watchpoint、栈帧、`finish`/`next`、访问日志、事件日志、源码列表的 CLI REPL | **完全没有 CLI 调试器**；`src/debugger/debug.zig` 只是进程内辅助。 | 高 |
| 断点 / watchpoint | 地址 + 条件 + ID + 启用/禁用/临时；READ/WRITE/RW/CHANGE 与范围形式 | 32 个纯地址断点；16 个 1–32 字节的仅变化 watchpoint，在指令边界采样（不支持读/写，无条件，无瞬时变化）。 | 高 |
| 栈回溯 / 单步 | `stack-trace.c`、`finish`、`next`、continue-until-return、栈帧检查 | 没有栈跟踪、回溯、finish 或 next。 | 高 |
| 反汇编 | 完整 ARM、Thumb 与 SM83 解码器，符号解析分支标签 | 部分手写解码器：常见 SM83 载入/ALU/CB 与部分 Thumb/ARM；其余输出 `.db`/`.hword`/`.word`。 | 中 |
| 符号 | ELF 与 ARM IPS `.sym`、GB `.sym`；加载/添加/删除/反向查找；用于断点名、反汇编与栈 | 仅 ELF32 小端 `SHT_SYMTAB`；名字只用于标注 trace 的下一个 PC。 | 中 |
| GDB 服务器 | socket listener/accept 循环、更新循环、Z0–Z4 断点/watchpoint、`qXfer:memory-map`、二进制 `X` 写入、vCont、运行中中断/Ctrl-C、带 watchpoint 地址的 `T` 停止包 | `Gdb.GdbStub` 是与传输无关的编解码器：处理 `?`、`g/G`、`p/P`、`m/M`、仅 `Z0/Z1`、`c`、`s`、`qSupported`、target XML、`qAttached`、`qC`；没有 listener 或 `--gdb` 开关；没有 watchpoint、memory map、二进制写入或运行中中断；停止回复固定 `S05`。未实现 no-ack 模式（且不再声明）。 | 高 |

### 作弊码与内存搜索

| 领域 | mGBA | Miyu / 剩余缺口 | 严重度 |
| --- | --- | --- | --- |
| 作弊码文件格式 | `.cheats` 集合/指令、libretro `.cht`、EZ Flash CHT；自动识别、自动加载、自动保存 | 只有内存中的 `Cheats.load(Format, text)`；没有文件解析/写入、自动加载；CLI 没有 `--cheats` 且从不导入 `Cheats`；Lua 没有作弊码 API。 | 高 |
| 集合 / 开关 | 命名集合，可按集合/按代码启用/禁用 | 单一扁平集合；所有载入代码都生效；`load` 整体替换。 | 高 |
| 引擎覆盖 | GameShark、PARv3、CodeBreaker、Game Genie、VBA（GBA）、GB 对应格式；条件/指针/填充/滑动；经断点的执行钩子；ROM 补丁列表；自动识别 | 9 种格式加密钥处理、GSA/CB/PARv3 TEA/密码、条件、指针、填充、递增/滑动/按键操作、静态 ROM 补丁、PARv3 静态 IO 写入（`0xC6`/`0xC7`）。缺少：执行钩子（`GSA_HOOK`/PARv3 hooks）、自动识别、GBA VBA `addr:value` 代码、条件 ROM 补丁、集合/禁用状态。 | 中 |
| 作弊搜索 / 内存搜索 | 核心 `mCoreMemorySearch`：INT/STRING/GUESS、相等/排序/any/delta、对齐、内存块标志 | `Search` 在硬编码范围内扫描字节/半字/字小端整数，支持条件与二次筛选；没有字符串、guess、对齐、块选择、有符号/无符号或 `any`；没有 CLI/Lua 接口。GBA 扫描是原始数组并排除 MMIO/存档窗口；GB 扫描包含卡带 RAM 窗口并经过总线读取，因此不保证无副作用。 | 中 |

### 配置、日志、覆盖与 CLI

| 领域 | mGBA | Miyu / 剩余缺口 | 严重度 |
| --- | --- | --- | --- |
| 日志 | `mLog`/`mLogger`/`mLogFilter`、分类、级别、每线程日志器、标准日志器、Lua `print`/`warn` 经其路由 | 没有日志器、分类、级别过滤或消息回调；核心代码无法报告 `GAME_ERROR`/`STUB`/`DEBUG`；只有 CLI/测试辅助中的 `std.debug.print`。 | 高 |
| 配置 | `mCoreConfig`/`mCoreOptions`、INI 默认/自定义/覆盖、便携模式、存档/状态/截图/作弊目录、frameskip、idle 优化、日志级别 | 无；只有少量编程 setter 与显式 CLI 参数。没有 `-C key=value`、配置文件或输出目录。 | 高 |
| 覆盖 | 运行时 `override.XXXX`（`savetype`、`hardware`、`idleLoop`）与 `gb.override.<CRC>`（`model`、`mbc`、`pal[]`）；支持写回 | 只有编译期表（现已修正 EEPROM 与 `F***`/宝可梦改版回退）；`--save-kind`/`--mapper` 部分补偿。 | 中 |
| CLI | 共享 `mArguments`：BIOS、作弊码、配置、frameskip、调试 CLI、GDB、日志级别、即时存档、补丁、帮助/版本；无头模式增加可重复 `--script`、`-S SWI`、`-R REGISTER` | 固定循环处理 19 个参数加位置参数 `model ROM [frames] [output.ppm]`；没有 `--cheats`、`--debug`、`--gdb`、`--log-level`、`--frameskip`、`--config` 或 `--version`；只接受一个 `--script`；不自动加载补丁/存档/符号/槽/联机。Miyu 特有参数（传感器、录制、`--card`、`--mapper`、存档交换、`--input`）是有用补充。 | 中高 |
| 叠加层 / OSD | Qt/SDL 叠加层属于前端；mGBA 核心暴露图层、通道与回调供其使用 | Miyu 没有宿主可见的叠加层/OSD、图层或通道控制；渲染器始终绘制所有已启用的硬件图层。（前端 UI 本身不在范围。） | 中 |

### 即时存档、槽、截图、录制、压缩包

| 领域 | mGBA | Miyu / 剩余缺口 | 严重度 |
| --- | --- | --- | --- |
| 即时存档 | 固定结构 + extdata 尾数据（`SAVESTATE_SCREENSHOT`、`SAVEDATA`、`CHEATS`、`RTC`、`METADATA`）；可选 PNG 状态；通过命名状态容忍旧版本 | `MIYU` v19 私有布局，总是保存全部字段，要求机型/ROM/固件/版本精确匹配；没有标志、extdata、截图、作弊码或 RTC 旁路；无法载入 mGBA 状态或更早的 Miyu 状态。 | 中高 |
| 存档槽 | 核心槽读写 `base.ssN` 文件，支持标志/截图，前端显示预览 | 10 个内存槽（槽 0 自动保存）与四分之一尺寸缩略图、自定义 `MSL1` 导出/导入；缩略图从不持久化；CLI 只暴露 `--state-in`/`--state-out`。 | 中 |
| 截图 | `mCoreTakeScreenshot`/`mCoreTakeScreenshotVF`（经 libpng 的 PNG）、自动命名、状态 extdata 内截图、Lua 图像 API | 完全没有 PNG/BMP/图像编码器；仅在给出位置参数 `output.ppm` 时写 P6 PPM；Lua 没有截图/图像 API。 | 中高 |
| 视频日志 / 录制 | 核心视频日志捕获/回放（`.mvl`，压缩渲染事件 + 初始状态）；Qt FFmpeg A/V 编码属于前端 | 没有视频日志，不支持 `.mvl`。Miyu 提供 WAV（16-bit 双声道）与未压缩 24-bit BGR 60 fps AVI 录制器，没有对应的核心级 mGBA 功能。 | 中（视频日志）；录制器是 Miyu 额外能力 |
| 压缩包 / 自动加载 | `VDirOpenArchive` zip/7z/LZMA、压缩包内 ROM 发现、补丁/存档/作弊码/符号/状态的同目录自动加载 | 只读取单个普通文件（64 MiB + 1 限制）；不支持 zip/7z/rar，不自动加载，不按内容自动判断平台（model 是必需位置参数），不支持压缩包内打补丁。 | 中 |

### 联机、多人游戏与外设

| 领域 | mGBA | Miyu / 剩余缺口 | 严重度 |
| --- | --- | --- | --- |
| GBA 联机 / 传输 | 本地 2–4 机 lockstep，可热插拔；Dolphin JoyBus TCP 传输；GBP、Battle Chip 与 GB Printer SIO 驱动 | 有本地 2–4 机 GBA、GBP 与 Battle Chip Gate 设备、UART/JoyBus 解码与双核心 GB/GBC 联机；**没有 Dolphin 传输**（没有 socket/封包/调度；只有 `joyCommand` 数据包钩子），端口成员固定，钩子不在 `Core` 上。 | 中 |
| GB 联机 | 逐位时序的 512 周期 lockstep、同时主控 | 指令粒度交换；时序/边沿情况可能不同。 | 中 |
| e-Reader | 寄存器/设备/Flash/卡片 + 图像扫描流水线 | 只有已解码卡带队列（8 种原始大小、16 张卡、`--card`）；没有照片/PNG 扫描。 | 低中 |

### 集成与 API 接口

| 领域 | mGBA | Miyu / 剩余缺口 | 严重度 |
| --- | --- | --- | --- |
| 语言 / ABI | C 库（`include/mgba`）、libretro core、Python 绑定、C 示例 | Zig 0.17.1 包模块 `miyu-core`/`miyu` + 一个已安装 CLI；没有静态/动态库目标、C 头文件、导出的 C ABI、绑定或 libretro core。现有宿主需要新绑定或移植。 | **高**（对采用而言） |
| 事件回调 / AV stream | `mCoreCallbacks`（`videoFrameStarted/Ended`、`crashed`、`sleep`、`shutdown`、`keysRead`、`savedataUpdated`、`alarm`、`memoryBlocksChanged`）与 `mAVStream`（`videoDimensionsChanged`、`audioRateChanged`、`postVideoFrame`、`postAudioFrame`、`postAudioBuffer`） | 无；宿主轮询 `runFrame`/`drainAudio`/`rumble`。这也是大多数 Lua 回调事件无法投递的原因。 | 高 |
| 机器自省 | `listMemoryBlocks`/`rawRead`/`rawWrite`、寄存器元数据列表、`listVideoLayers`/`enableVideoLayer`/`adjustVideoLayer`、`listAudioChannels`/`enableAudioChannel`、`mCoreGetGameInfo` | `Core` 上无对应接口：内存域是 Lua 私有，寄存器名硬编码在调试器与 Lua 中，图层/通道无法枚举或开关，游戏信息不原生暴露。 | 高 |
| ROM / 存档生命周期 | `loadFile`/`unloadROM`、自动加载存档、临时存档、`mCoreFind`/`mCoreIsCompatibleVF`、状态槽、线程/同步 | `Core` 在生命周期内借用一份 ROM；存档交换只有 `writeSave`/`loadSave`；同步、单线程设计（属于宿主架构差异而非缺少模拟功能）。 | 高（对采用而言） |
| 外部 provider | `mCoreSetRTC` + `mRTCSource`；经 `_setPeripheral` 的旋转/图像/震动外设 | `setRtcTime` 是一次性种子；GB 相机/MBC7/打印机没有 `Core` provider API；没有帧率比工具。 | 中 |

## 4. 文件格式与互操作性

基线：`.zig-cache/parity-audit/format.md`。这实际回答“能否在 Miyu 与 mGBA 之间迁移数据？”：

| 格式 | mGBA | Miyu | 可互操作？ |
| --- | --- | --- | --- |
| 即时存档 | 原生固定结构 + extdata 尾数据；可选 PNG 状态；GBA `0x61000` 字节，GB `0x11800` 字节 | 自定义 `MIYU` v19（对 ROM/固件做 BLAKE3，机型/版本精确匹配） | **双向不可。** Miyu v19 也拒绝更早的 Miyu 快照。 |
| 普通电池存档（无 RTC） | 文件开头为原始 RAM；标准大小 32/64 KiB SRAM、64/128 KiB Flash、512 B/8 KiB EEPROM、GB 8/32 KiB | 原始 RAM，相同标准大小 | **是，标准大小下。** |
| GBA RTC 电池尾数据 | 16 字节：BCD `time[7]`、control、`u64 lastLatch`，位于 `size & ~0xFF` | 追加 24 字节：`RTC1` magic、status、二进制日期字段、`u32` 小数、`i64` Unix 时间 | **双向不可。** mGBA RTC 存档会因精确长度校验失败；Miyu RTC 存档会把错误的尾数据交给 mGBA。 |
| GB MBC3 RTC 电池尾数据 | 48 字节：5 个实时 `u32`、5 个锁存 `u32`、`u64` Unix 时间 | 20 字节：`MB1`、5 个寄存器、`u32` cycles、`i64` now | **双向不可。** |
| GB HuC3 / TAMA5 时钟后缀 | 136 B / 40 B 打包 nibble + 时间戳 | 136 B / 40 B，相同打包与长度 | 大小与打包相同；**可能**可互操作。时间戳语义不同（HuC3 存 `now - accumulated`；TAMA5 存 `now`），视为未验证。 |
| 存档交换容器 | SharkPort（`.sps`）与 GSV（`.gsv`）；**mGBA 核心没有 XPS 代码** | 仅 `.sps` 与 `.gsv`；SPS 身份/校验和验证、GSV 标题/哨兵与零校验和、EEPROM 字节交换；`--export-save` 也接受 `.xps` 扩展名但按 SPS 编码（没有 XPS 编解码） | **支持 SPS/GSV；XPS 双方都不支持。** 不是一致性缺口；旧文档过度声明了 XPS。 |
| ROM 补丁 | 核心 IPS 与 UPS（自动加载探测 `.bps` 但核心加载器只有 IPS/UPS）；自动加载 `.bps/.ups/.ips` | IPS、UPS（可逆）与 BPS；校验补丁与源/目标 CRC；仅显式 `--patch`；32 MiB 补丁上限 | **格式兼容；Miyu 在 BPS 上领先。** 没有同目录自动加载。 |
| e-Reader 卡片 | mGBA 接受的 8 种大小相同：1308/1344/1872/2076/2112/2912/3520/5456 B，另有 PNG/照片图像扫描；16 张卡 | 完全相同的 8 种原始大小；16 张卡队列；CLI `--card` 上限 5457 B；没有图像扫描 | 原始 dump 兼容；**没有照片/PNG 扫描**。 |
| 作弊码文件 | `.cheats` 集合/指令、libretro `.cht`、EZ Flash CHT；自动保存；状态 extdata | 没有文件解析器；只有内存格式；没有 CLI 参数 | **否。** |
| 输入影片 | mGBA HEAD **没有**输入影片功能；`.mvl` 是视频日志，不是输入 | 内存中的纯按键 `Input.Movie`；CLI `--input FRAME:KEYS,...` 文本按键计划；没有文件格式 | 没有共享格式；**不是缺口**（Miyu 额外能力）。不支持 `.mvl`。 |
| 视频日志 | `.mvl`（`mVL\0`，压缩脏矩形视频 + 初始状态） | 无 | **否。** |
| 截图 / 状态图像 | PNG 截图与 PNG 包装状态（启用 PNG 支持时） | 仅 PPM 帧导出（CLI 位置参数）；没有 PNG/BMP | **否。** |
| 压缩包 | zip/7z/LZMA ROM 打开 | 仅普通文件 | **否。** |
| Miyu 槽 | mGBA 有带状态标志的 `base.ssN` 命名文件 | 自定义 `MSL1` 内存导出/导入；与 mGBA 不兼容 | **否。** |

## 5. 不属于差距的项：已对齐、双方都未实现或 Miyu 领先

**已核对对齐（不要当作缺失）：**

- **Mapper：** mGBA 枚举中的每个 GB/GBC mapper 家族都存在（none、MBC1、MBC1M、MBC2、MBC3、MBC3 RTC、MBC5、MBC5 rumble、MBC6、MBC7、MMM01、HuC1、HuC3、TAMA5、M161、Pocket Camera 与 10 种非官方板），另有 GBA SRAM/Flash/EEPROM、VFame 与 64 MiB 盗版合卡。mGBA 唯一的另一个非官方 GBA mapper 是 Matrix Memory（缺失，列于上文）。
- **覆盖表：** 104 项 GBA 游戏代码行、26 项唯一 GB 卡带头 CRC mapper 覆盖、144 条 GBC 兼容与 46 条 SGB 偏好配色条目与 mGBA 表完全一致（GB CRC 集合差为空）。
- **e-Reader：** 接受的 8 种原始卡片大小与 mGBA 完全相同；已解码卡带队列、寄存器窗口、串口、LED IRQ 与校准行为一致。只缺图像扫描器。
- **补丁：** IPS 与 UPS 双方都支持；Miyu 另加 BPS 与逆向 UPS。这不是短板。
- **原始存档：** 普通 SRAM/Flash/EEPROM 存档在标准大小下字节兼容。
- **CPU 核心：** 没有发现缺失的 ARM/Thumb 指令类或 SM83 行为；异常/bank/PC 与 BCD/标志特性有测试覆盖。
- **总线/DMA/定时器/IRQ：** GBA WAITCNT/预取/open bus/DMA 重叠/定时器/IRQ 与 GB 定时器/DIV/TIMA/OAM DMA/HDMA 功能集一致；只有已记录的时序边沿仍为近似。
- **PPU 功能集：** GBA 模式 0–5、窗口、马赛克、混色、亮度、GREENSWAP 与 GB 像素 FIFO/OAM/HDMA/STAT 边沿都已实现；差异只在上述 GBA 地址回绕与 GB DMG-STAT/粒度条目。
- **音频稳态：** 45 例 GBA 差分探针与 mGBA libretro 的稳态值全部一致；GB PSG sweep/envelope/wave/帧序列器行为镜像 mGBA 并有测试。差异只在 GBA SOUNDBIAS/sweep 残留近似与 GB noise/high-pass 混音。
- **SGB：** Miyu 的 ICD2 实现比 mGBA 核心更多命令（mGBA 覆盖 PAL/ATTR、CHR/PCT/ATTR/PAL 传输、MASK_EN、MLT_REQ）。SGB2 启动寄存器已建模。
- **回退：** 双方都是基于差异的内存回退并包含 savedata/RTC，处于同一水平（Miyu 为同步实现，CLI 未接入）。
- **存档交换：** SPS/GSV 持平；Miyu 另加 GSV 导出与额外的身份/校验和检查。双方都不支持 XPS。
- **Miyu 领先项：** HuC1 IR 寄存器、GBA SWI 0x19 `SoundBias`（mGBA 将其 stub）、GB 逐点像素 FIFO、CGB 提前 OAM-STAT 边沿与更广的 SGB 命令覆盖领先于 mGBA。（命名预设数量较少是缺口，已列于上文。）

**双方都没有 —— 不是 Miyu 与 mGBA 的差距：**

| 主题 | 状态 |
| --- | --- |
| 无线 / RFU 适配器模拟 | mGBA HEAD `bd00240` 同样没有（其 `src/` 与 `include/` 中没有 wireless/RFU 代码；GBA 的 SIO 驱动是 lockstep、Dolphin、GBP、Battle Chip，GB 是 lockstep/printer）。真正的传输缺口是 Dolphin。 |
| 行中光栅效果 | mGBA 的视频渲染器也在 HBlank 合成每条 scanline（`drawScanline`），行中写寄存器同样不会切分当前行。Miyu 的 HBlank 合成是自身已记录的硬件近似，不是一致性短板。 |
| SNES S-APU PCM 输出 | mGBA 同样没有实现 SGB 音频（SOUND/SOU_TRN 作为未实现命令落空）；Miyu 跟踪包络/程序状态但不混音。这是绝对硬件缺口，不是一致性差距。 |
| Game Pak DRQ | mGBA 同样未实现（`dma.c` 记录 STUB）。 |
| PARv3 slowdown/disable 指令 | mGBA 自身记录为未实现；Miyu 的不支持列表在此与 mGBA 一致。（Miyu 实现 GameShark 按键门控，而 mGBA 标记未实现——这是 Miyu 的加分项。） |
| 多卡带启动 / 超频 | mGBA 只有 MultiBoot HLE stub，也没有超频代码；相对此 mGBA 版本都不是缺口。 |
| GDB 反向执行 | mGBA 同样没有；回退是最接近的功能。 |
| HuC3 红外 | mGBA 也没有建模（它会为蜂鸣器触发 alarm 回调，而 Miyu 缺少该回调）。 |
| MBC6 Flash 编程 | 双方都只建模只读 MBC6 Flash。 |
| 输入影片录制 | mGBA HEAD 没有输入影片录制器。Miyu 的纯按键内存影片与 `--input` 是额外能力。（mGBA 的 `.mvl` 是视频日志，不是影片格式。） |
| 压缩包格式、BPS 补丁、WAV/AVI 录制 | 不是 mGBA 对等项：mGBA 的 FFmpeg A/V 编码由前端负责；Miyu 的 BPS 支持与 WAV/AVI 是额外能力。 |

## 6. 仅前端范围

本次审计与问题本身一样，排除表现/UI 代码：Qt/SDL 窗口、菜单、对话框、着色器/滤镜选择、视频后端、缩放/全屏、按键绑定配置界面、Qt 作弊码/存档槽/搜索/调试器视图、屏幕叠加层、Qt 脚本 `canvas`/`input` 与控制台 REPL、基于 FFmpeg 的 A/V 编码（MP4/WebM/GIF/APNG/WebP）、Qt 存档转换 GUI 与相机捕获对话框、Discord RPC、更新器与 OpenGL 渲染器/着色器缓存。核心级 PNG 截图与视频日志计为上述缺口；FFmpeg 编码器不计。mGBA 的无头宿主会挂载 Lua 的 `image`、`console`、`socket` 与 `storage` 模块，因此这些计为脚本缺口。

## 7. 剩余工作优先级

如果目标是按用户可见程度缩小差距：

1. **宿主平台：** 带分类/级别的小型日志器、加载在静态表之上的配置/覆盖文件、`--cheats`/`--debug`/`--gdb`/`--log-level`/`--version`，以及同目录补丁/存档/符号/状态的自动加载。这一步同时解锁多个缺口。
2. **作弊码：** 支持 `.cheats`/libretro/EZ Flash 文件加载，带命名的启停集合、自动识别、自动加载与 CLI/Lua 接入；执行钩子是更大的引擎改动。
3. **调试器：** 读/写 watchpoint 与栈回溯，然后才是带 watchpoint、memory map、二进制写入与中断的真正 GDB listener；否则应明确说明这是“GDB 数据包辅助模块，不是服务器”（本页与 README 已如此说明）。
4. **脚本：** 为 mGBA 名称/语义加兼容层（`currentFrame`/`currentCycle`、状态标志、`reset`/`rumble`/`savedata` 回调、`storage`、`console`、`image`、`socket`、脚本目录 `require`），或者明确声明这是 Miyu Lua API，而非与 mGBA 兼容的脚本环境。
5. **GBA/GB 硬件：** 按总线访问的惰性存档自动识别 + `vbaBugCompat` + 按标题配置；GB 外设 `Core` API（相机/倾斜/打印机）与自动 SGB 检测；然后是 PPU/音频/时序边缘项。
6. **格式/互操作：** 为 mGBA RTC 存档做转换或检测/警告、PNG 截图/状态、压缩包打开、mGBA `.cheats` 导入；仅当生态复用是目标时再加 C ABI/libretro（较大的架构步骤）。

## 8. 证据来源与未确定项

- **仅静态证据：** 四份审计产物是源码对比，除引用 45 例 GBA 音频探针或套件成绩外，不是运行时差分。PPU/GB 时序/混音/联机条目的运行时影响是推断的，不是实测。严重度应视为对用户影响的估计。
- **mGBA 基线：** HEAD `bd00240`（2026-12-13）。此版本的 mGBA HEAD 没有输入影片或无线功能；基线变化后需复查。
- **Miyu 基线：** `abfbd50` 加[最近修正](#最近修正)描述的并发修复。审计产物中的源码行号是在修复前记录的；文件名仍然有效。
- **测试数量**记录在 [verification.zh-CN.md](verification.zh-CN.md)：`test-core` 243/243，ReleaseFast 汇总 367/367（361 个主测试 + 2 个 suite 测试 + 4 个 CLI 选项测试）。GBA Suite r94 成绩为 6,990/6,998（Misc 5/12）；较早的 6,985/6,986 是历史成绩。
- [performance.md](performance.md) 中的**性能锚点**是历史数据、未重新测量；不要把它们当作当前快照大小。
- **未验证：** SPS/GSV 与 HuC3/TAMA5 时钟后缀的硬件互操作、GB 联机与 mGBA 的逐位时序、精确混音输出、MBC2/MBC7 存档文件互换，以及照片 e-Reader 扫描（缺失）。

*审计产物位于 `.zig-cache/parity-audit/`；本页与验证/README 的更新只涉及文档，不改变行为。*
