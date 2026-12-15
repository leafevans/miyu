# 验证与格式说明

[Miyu](../README.zh-CN.md) · [English](verification.md) · [与 mGBA 的一致性](parity.zh-CN.md)

## 测试

在仓库根目录运行。外部套件需要本地 ROM，图像对比另需 Pillow。工具、依赖与示例命令见 [tools/README.md](../tools/README.md)。

```sh
zig build test-core
zig build test -Doptimize=ReleaseFast
zig build bench -Doptimize=ReleaseFast
python tools/test_save.py && python tools/test_battery.py && python tools/test_exchange.py
python tools/suite.py .zig-cache/mgba/cinema/gb/blargg/cpu_instrs --output report.json
python tools/stability.py
python tools/compatibility.py --frames 3600 game.gba
zig build regress -Doptimize=ReleaseFast -- .zig-cache/mgba/cinema/gb/acid
python tools/cinema.py .zig-cache/mgba/cinema/gba --bgr555
python tools/mgba_compare.py --core /path/to/mgba_libretro.dll
```

最新结果（2026-12-15，由最新直接测试二进制实测）：`test-core` **263/263**；汇总 **434/434** = 424 主测试 + 2 suite + 8 CLI 选项测试，Debug 与 ReleaseFast 均通过。电池协议脚本通过。Mooneye 99/14；acceptance 66/9；Blargg 40 通过、1 失败（`dmg_sound/10`）、0 超时；SameSuite 12 通过、62 失败、5 不支持；GBA Suite r94 **6,990/6,998**，排除视频项（NanoBoyAdvance 6,915/7,002；Misc 5/12）。[performance.md](performance.md) 的性能锚点属于历史数据，未重新测量。

## 快照（v20）

`Core.saveState` 返回调用者拥有的缓冲；`Core.loadState` 在临时机器中校验后再替换当前机器。**版本 20** 增加 GBA `Save.Kind.auto` 挂起标记与 `vbaBugCompat` 标志。它按小端保存字段、排队音频以及 VFame、64 MiB 合卡、SGB/SGB2、Battle Chip Gate、Game Boy Player 与 GBA 总线（DMA3 捕获锁存、DMA 接管 open-bus 值、EEPROM 地址宽度、存档识别状态、GPIO 传感器/RTC、Direct Sound FIFO 环）的可选状态。机型标签区分 DMG、CGB 模式、CGB DMG 兼容、SGB（4）、SGB2（5）与 GBA。

快照是私有的 `MIYU` 格式：无法载入 mGBA `.ss*`/PNG 状态，mGBA 也不能载入 Miyu 快照，v20 拒绝更早的 Miyu 快照。需匹配机型、ROM、固件与版本。仅加载可信文件：BLAKE3 只校验完整性，不认证来源。没有 extdata、内嵌截图或旁路 savedata；Lua 状态缓冲的 SAVEDATA/RTC 标志只控制载入时是否保留，不能剥离 extdata。`--state-in` 不能和 `--save` 或 `--import-save` 同用。

## 电池存档、RTC 与存档识别

`--save FILE` 在运行前读入，正常退出时原子替换文件；不传则禁用存档文件访问。`--save-format mgba|miyu` 只选择**写出的尾数据布局**（默认 `mgba`）；`Core` 对应 `RtcSaveFormat`、`saveSizeFor(format)`、`writeSaveFormat(out, now, format)` 与 `writeSave`/`loadSave`（默认 mGBA）。`loadSave` 按长度自动识别两种布局，与所选写出格式无关。

| 卡带 | mGBA 兼容默认布局 | 旧版 Miyu（`--save-format miyu`） | 载入 |
| --- | --- | --- | --- |
| GBA SIIRTC | 16 B：BCD `time[7]`、control、`u64` lastLatch | 24 B：`RTC1`、status、二进制日期字段、`u32` 小数、`i64` Unix 时间 | 按长度接受两者；其余为原始 RAM |
| GB MBC3 RTC | 48 B：五个实时 `u32`、五个锁存 `u32`、`u64` Unix 时间 | 20 B：`MB1`、五个寄存器、`u32` cycles、`i64` now | 按长度接受两者 |
| GB HuC3 / TAMA5 | 136 B / 40 B 打包时钟字节 | 同样 136/40 B | 两种格式布局相同（时间戳语义未验证） |
| 普通 SRAM/Flash/EEPROM | 原始 RAM，标准芯片大小 | 原始 RAM | 标准大小下与 mGBA 字节兼容 |

CLI `--rtc-time UNIX` 以确定性方式初始化全新 GBA RTC，并作为存档读写的时钟；未指定时新 RTC 使用宿主墙钟，而载入存档或 `--state-in` 保留其持久化日历。**mGBA 的现有 RTC 存档现在可以直接载入**，Miyu 的 mGBA 布局存档也可在 mGBA 中载入；旧版 Miyu RTC 存档仍可读。载入 RTC 存档用 `now` 快进时钟；长度或 RTC 校验错误发生在修改 RAM 之前。HuC3/TAMA5 时间戳仍未验证。

**GBA 存档类型。** 已知标记字符串直接选择 Flash/EEPROM/SRAM（`FLASH1M_V` → 128 KiB Flash，`FLASH512_V`/`FLASH_V` → 64 KiB Flash，`EEPROM_V` → 临时 512 B EEPROM，`SRAM_V`/`SRAM_F_V` → SRAM）。随后应用 104 行游戏代码表：8 KiB EEPROM 行直接给出 `eeprom8k`，并有 Classic NES `F***` 代码（8 KiB EEPROM）与未知 Gen III 宝可梦改版 / `AXVE`（128 KiB Flash + RTC，`vbaBugCompat`）回退。**未标记卡带保持 `.auto`，由总线行为惰性提升**：SRAM 窗口读/写选 32 KiB SRAM，对 `0x0E005555` 的写入启动 Flash64（选中 bank 1 时升级为 128 KiB），EEPROM 窗口写或 DMA 选 EEPROM。高 block/14 位 EEPROM 访问把临时 512 B 器件升级为 8 KiB。`--save-kind none|sram|sram64|flash64|flash128|eeprom512|eeprom8k` 强制类型（仅 GBA，首步之前）。CLI 按已有镜像长度为挂起卡带推断类型（64 KiB 有歧义时选 Flash64；64 KiB SRAM 用 `--save-kind sram64`）；后续 DMA 探测矛盾会使退出写盘报 `InvalidSaveSize`。Flash/EEPROM 忙延迟与 DQ7/Q6 轮询未建模。

**交换：** `--import-save FILE` 与 `--export-save FILE` 仅通过 SPS 或 GSV 交换 GBA 电池字节（不含 RTC/CPU 状态）。**不支持 XPS**（mGBA 核心同样没有 XPS 编解码）；`.xps` 导出名按 SPS 写出。`--import-save` 与 `--save`、`--state-in` 冲突。

## 作弊码

`--cheats FILE`（仅 GBA）自动识别并载入 mGBA `.cheats`、libretro `.cht` 与 EZ Flash CHT 文件。`CheatFiles` 模块暴露解析后的 `Library`（命名集合；`load`、`info`、`find`、`setEnabled`、`setEnabledByName`、`enableAll`、`apply`、`patchRom`、`toCheats`）；CLI 在启动时把所有启用集合合并进一个 `Cheats`，因此 CLI 的集合切换是文件级（`!disabled`）。支持的代码格式：GameShark、GameShark raw、Action Replay、AR raw、CodeBreaker、GBA VBA（`addr:value`）；GB 的 GameShark、Game Genie、CodeBreaker、GB VBA。已实现 GSA/CB/PARv3 TEA/密码、条件、指针、填充、递增/滑动/按键操作、静态 ROM 补丁与 PARv3 静态 GBA IO 写入（`0xC6`/`0xC7`）；Game Genie 需在初始化前对可写副本调用 `patchRom`。未实现：执行钩子、条件 ROM 补丁、GB 作弊码文件、EZ Flash GBK→UTF-8 名称转换、自动加载；3 字节 VBA 值同 mGBA 一样被拒绝。`Cheats` 本身只接受内存文本；`Search` 没有 CLI/Lua 接口。

## GDB 与调试器

`--gdb PORT`（仅 GBA）启动 `Gdb.Server`，监听 **127.0.0.1** 并接受一个客户端，在第一条指令前阻塞等待；`initOn` 可换绑定地址（端口 0 选择临时端口），断开后 listener 保持打开（CLI 恢复正常运行）。`Gdb.GdbStub` 处理 `$...#xx` 帧、`?`、`g/G`、`p/P`、`m/M`、二进制 `X` 写入（转义）、`Z0/Z1` 断点、`s`、`c`/`vCont`（`c/s/t`）、`qSupported`、target XML、`qAttached`/`qC`、`qXfer:memory-map`、传输支持时的 `QStartNoAckMode`（TCP 服务器支持；裸 stub 不声明）以及 Ctrl-C 中断。停止回复为 `S05`。**不支持：** `Z2`–`Z4` 读/写/访问 watchpoint（不声明）、条件断点、栈回溯、`finish`/`next`、完整 ARM/Thumb/SM83 反汇编、`.sym` 或 ELF64 符号。`Debugger` 是进程内辅助：32 个地址断点、16 个仅变化 watchpoint（1–32 字节，指令边界采样）、追踪、用于 trace PC 标注的 ELF32 符号、部分反汇编。没有交互式 CLI 调试器。

## 运行时配置

`--config FILE`（仅 GBA）通过 `miyu.Config`（`parse`、`deinit`、`applyGba(core)` → `ApplyResult {matched, save_kind, hardware_override, idle_loop_ignored}`）加载 mGBA 风格 INI。仅 `[override.XXXX]` 段（ROM 0xAC 的精确 4 字符游戏码）生效；名称大小写不敏感，接受 UTF-8/BOM、CRLF，跳过整行 `#`/`;` 注释（不剥离行内注释），后值覆盖，未知段/键容忍。`savetype` 名称映射：SRAM→sram、SRAM512→sram64、EEPROM→eeprom8k、EEPROM512→eeprom512、FLASH512→flash64、FLASH1M→flash128、NONE→none、AUTODETECT→auto。`hardware`（十进制/`0x` 十六进制）出现时替换全部 GBA 卡带硬件标志：RTC=1、RUMBLE=2、LIGHT_SENSOR=4、GYRO=8、TILT=16、EREADER=128；`0` 清空全部；`0x8000` 抑制替换；GB_PLAYER(32)、DETECTION(64) 与未定义位报 `UnsupportedHardware`。EREADER 连接并校准读卡器；缺省 `savetype` 时 eReader 默认 flash128，显式 savetype 优先；缺省键保持核心原值。`idleLoop` 校验但不应用，通过 `idle_loop_ignored` 报告。`--save-kind` 优先于配置 savetype；配置在读档与 RTC 初始化前应用。

## 宿主 API 与外设

`Core.init(model, rom)` 借用 ROM；`Core.initWithBios(model, rom, firmware)` 从固件启动（GB 256 B、GBC 2304 B、GBA 16 KiB）；`Core` 建议堆分配，或用 `initInto`/`bootInto`。`step()`/`runFrame()` 推进；`Frame.pixels` 是借用的 BGR555（`rgb24(out)` 展开）。`setKeys(mask)` 为高有效位：A、B、Select、Start、右、左、上、下、R、L。`drainAudio(out)` 按 `audioSampleRate()` 输出双声道 `i16`（8,000–192,000 Hz，默认 48 kHz；`setAudioSampleRate` 丢弃已排队帧）。`setTilt(x, y)`、`setGyro(rate)`、`setSolar(level)` 仅 GBA（GB 上为空操作）；`rumble()` 返回 GBA GPIO/GBP 或 GB 电机状态。`setRtcTime(unix)` 载入 GBA RTC（2000–2099）；单独 `Core.init` 仍为 2000-01-01。`Core.reset(allocator, now)` 重置 CPU/外设、重启固件并保留 ROM、电池/SRAM/RTC、串行附件与宿主提供的 GB 相机图像、打印机连接和 MBC7 倾斜；它不触发回调（`Script.reset(now)` 派发 `reset`）。

`setDmgPalette([4]u16)` / `setDmgColors([12]u16)` 选择 DMG 色调；已移植 mGBA 的 144 条 GBC 兼容与 46 条 SGB 配色表，SGB 动态调色板优先；只有 4 个命名 DMG 预设，色调不写入快照。`attachBattleChipGate(flavor)`/`detachBattleChipGate()`、`attachGameBoyPlayer()`/`detachGameBoyPlayer()` 覆盖 GBA 串行附件（GBP 回复/震动/屏幕 Logo 自动检测；Gate 状态入快照）。GB 相机/MBC7 倾斜/Printer 只能经 `core.gb.bus.camera.image`（128×112 灰度）、`bus.printer.enabled` 与 `bus.mbc7.tilt_x/y` 访问——没有 `Core` API；CLI 没有 GB 相机/打印机/倾斜选项。`bus.mbc7` 也持有 EEPROM，`bus.gpio.solar`/`gyro` 持有 GBA 传感器。

`Script` 托管内置 PUC Lua 5.4.8（`-Dlua=false` stub 镜像相同 API）。`emu` 其余 API 见 [README](../README.zh-CN.md#嵌入应用)；状态标志为 `saveStateBuffer([flags])`（默认 `ALL`）与 `loadStateBuffer(buffer[, flags[, timestamp]])`（默认 `29` = `ALL & ~SAVEDATA`）。清除 `SAVEDATA` 保留当前原始电池字节与 GBA 存档类型；清除 `RTC` 保留当前 GBA RTC / GB MBC3 RTC+时钟 mapper 状态；两者都清除则都保留；两者都设置则全部恢复；`timestamp` 接受但忽略。`Core.batterySize()`/`readBattery()`/`writeBattery()` 处理不含 RTC 尾数据的原始电池字节。预置 `C`、`system`、`util`、`console`；`Script.dispatchArgs(event, args)` 转发 boolean/integer/text 参数（`dispatch` 不带参数）。`Script.frame()` 顺序：首帧 `start` 一次 → 每帧 `keysRead` → `rumble` 仅变化时（整数 0/1）→ `savedataUpdated` 仅在原始电池字节变化时 → `frame` + 全局 `on_frame`。震动/电池在初始化时锁存；复位派发 `reset` 而不重发 `start`；`stop`/`shutdown`/`sleep`/`alarm`/`crashed`/`memoryBlocksChanged` 不自动派发。`storage:getBucket(name)`（名字 `[A-Za-z0-9_-]{1,64}`）支持属性/get/set、类型化 setter、`flush`/`reload`/`enableAutoFlush`；值以类 JSON 文件持久化到 `<script dir>/miyu-storage/<bucket>.json`；自动 flush 默认开启。`Script.initWithScriptPath(core, path)`/`setScriptPath`/`scriptDir()` 把 `<dir>/?.lua` 与 `<dir>/?/init.lua` 前插到 `package.path`，使兄弟 `require` 可用；CLI `--script` 使用它。

其他模块：`WavRecorder`（16-bit 双声道；CLI `--wav` 48 kHz）、`AviRecorder`（未压缩 24-bit BGR 60 fps；CLI `--avi`）、`Patch`（IPS/UPS 可逆/BPS；CLI `--patch`）、`Symbols`（ELF32）、`Search`、`Session`、`Slots`（10 个内存槽、自定义 `MSL1`）、`Input.Movie`（内存中；CLI `--input FRAME:HEX,...`）、`Link`（本地 2 机）、`Multiplayer`（2–4 台 GBA）、`EReader`（`--card` 原始 dump，最大 5457 B）；`Input`/回退/槽仅库内可用。`--card`、`--import-save`、`--export-save`、`--save-kind`、`--rtc-time`、`--tilt`、`--gyro`、`--solar`、`--gdb`、`--cheats`、`--config` 仅 GBA；`--mapper` 是 GB 非官方板 mapper 覆盖；`--palette` 在 GBA 上被拒绝；任何输出路径不得重复输入或其它输出。

## 已知限制

- **GB/GBC/SGB：** 无自动 SGB 与 MGB/AGB/SCGB/DMG0/CGB0/CGBE 机型；卡带总线 open-bus 衰减缺失；相机/MBC7/打印机没有公开 API；PSG noise/high-pass 混音、DMG STAT 写入特性、亚 M-cycle 总线时序与 SGB 逐行捕获存在差异；无 HuC3 红外/蜂鸣器；MBC6 Flash 只读；无运行时 GB 覆盖、44 个非 DMG 预设、SGB 边框开关或 GBX 元数据；无 GB 作弊码文件。
- **GBA：** 无 idle-loop 跳过、Matrix Memory、AGB Print/调试寄存器/SWI 0x2A/0xD4、GBP 按键输入、相反方向过滤或 e-Reader 图像扫描；PPU map/tile 回绕、GPIO 回读/方向、Flash/EEPROM 忙时序与 SOUNDBIAS resolution/sweep 残留仍为近似；无 Dolphin TCP 传输（无线在 mGBA 中同样没有）。
- **宿主/工具：** 无日志器、运行时 GB 覆盖（GBA INI 仅 `savetype`/`hardware`）、C ABI/libmgba/libretro/Python、回调/AV stream、内存块/寄存器/图层/通道 API、PNG 截图/状态、`.mvl`、压缩包、自动加载或 mGBA 状态；无 CLI 调试器、栈回溯、读/写 watchpoint 或 GDB `Z2`–`Z4`。Lua 缺强类型模型/LuaJIT、`socket`/`image`/`input`/`canvas`、文件/槽状态、截图与 `C.WATCHPOINT_TYPE`/`script.dir`；storage 类 JSON 且不能删 bucket，`saveStateBuffer` 不能剥离 extdata。
