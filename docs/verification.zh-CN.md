# 验证与格式说明

[Miyu](../README.zh-CN.md) · [English](verification.md) · [与 mGBA 的一致性审计](parity.zh-CN.md)

## 回归测试

在仓库根目录运行。外部回归需要本地 ROM，图像对比另需 Pillow。工具说明、依赖与可选参考对照命令见 [tools/README.md](../tools/README.md)。

```sh
zig build test-core
zig build -Doptimize=ReleaseFast
zig build test -Doptimize=ReleaseFast
zig build bench -Doptimize=ReleaseFast
python tools/test_save.py
python tools/suite.py .zig-cache/mgba/cinema/gb/blargg/cpu_instrs --output report.json
python tools/stability.py
python tools/compatibility.py --frames 3600 game.gba
python tools/test_battery.py
python tools/test_exchange.py
python tools/mgba_compare.py --core /path/to/mgba_libretro.dll
zig build regress -Doptimize=ReleaseFast -- .zig-cache/mgba/cinema/gb/acid
python tools/cinema.py .zig-cache/mgba/cinema/gba --bgr555
```

本地最新结果（2026-12-15）：`test-core` 243/243，ReleaseFast `test` 367/367（361 个主测试 + 2 个 suite 测试 + 4 个 CLI 选项测试）；GBA BGR555 cinema 3/3；电池协议脚本（Flash/EEPROM/MBC3）通过。Mooneye 99 通过、14 不支持（SGB/MGB/AGB/DMG0/CGB0 机型变体与视觉测试）；SGB 启动 ROM `boot_regs-sgb`、`boot_hwio-S` 与 `boot_div-S` 在 `--model sgb` 下通过（SGB2 启动状态由 `--model sgb2` 建模；硬件专属音频/联机差异未单独验证）。acceptance 66 通过、9 不支持。Blargg 40 通过、1 失败（`dmg_sound/10`，mGBA 也 xfail）、0 超时。SameSuite 12 通过、62 失败、5 不支持。GBA Suite r94 6,990/6,998，排除视频项（NanoBoyAdvance 6,915/7,002；Timer count-up 935/936；SIO timing 4/4；Misc 5/12）。即时存档 v19 与旧版不兼容；v19 的版本提升不改变电池存档文件格式（普通原始存档与 Miyu RTC 尾数据不变）。性能锚点、音频快速路径 A/B 与 VRAM halfword A/B 结果见 [performance.md](performance.md)，其锚点表是历史数据，未在本树重新测量。与 mGBA 的完整对比、格式边界和各核心仍存在的差距见 [parity.zh-CN.md](parity.zh-CN.md)。

## 卡带与状态格式

`Core.initWithBios(model, rom, firmware)` 借用两份镜像，从复位状态返回。GB/GBC 经 FF50 退出启动映射，GBA 使用固件的 SWI 和 IRQ 向量。`Core.init` 仍跳过启动。

固件大小：GB 256 B、GBC 2304 B、GBA 16 KiB。大对象建议在堆上分配，调用 `initInto` 或 `bootInto`。

### 电池存档

`--save` 在运行前读入存档，正常结束时原子替换。每个游戏使用独立路径，导入旧档前请备份。不传该选项不访问存档文件。GBA 先按 ROM 中的库标记字符串选择存档器件（`FLASH1M_V` → 128 KiB Flash，`FLASH512_V`/`FLASH_V` → 64 KiB Flash，`EEPROM_V` → 临时 512 B EEPROM，其余 → 32 KiB SRAM），再应用 104 项游戏代码 override 表。mGBA 标为 8 KiB EEPROM 的 override 项现在直接强制 `eeprom8k`；另有回退规则：以 `F` 开头的 Classic NES Series 游戏代码使用 8 KiB EEPROM，未知的 Gen III 宝可梦改版标题 / `AXVE` 使用 128 KiB Flash + RTC。没有按总线访问惰性检测：未标记卡带会保持 SRAM，除非用 `--save-kind` 覆盖。`--save-kind` 可取 `none`、`sram`、`sram64`、`flash64`、`flash128`、`eeprom512`、`eeprom8k`；`sram64` 对应 mGBA `SRAM512` 的 64 KiB 存档芯片；对临时 512 B EEPROM 的高 block 访问仍会升级为 8 KiB 并保留低 512 字节。按标题的配置覆盖和 `vbaBugCompat` 尚未实现；CLI 的 `--save-kind` 是全局设置。

普通存档是原始 RAM：标准 SRAM/Flash/EEPROM 大小与 mGBA 字节兼容。MBC3 时钟和带 SIIRTC 标记的卡带分别追加 Miyu 特有的 20 / 24 字节时钟数据；mGBA 使用 48 / 16 字节，因此带 RTC 的存档**不可互换**（把 mGBA RTC 存档载入 Miyu 会在精确长度校验处失败，反之亦然）。HuC3 和 TAMA5 追加 136 / 40 字节时钟数据，长度与打包方式同 mGBA；时间戳语义未经真机验证。这些尾数据不是即时存档。`saveSize`、`loadSave`、`writeSave` 由调用方提供缓冲与 Unix 秒数。Flash 和 EEPROM 写入不模拟忙周期，因此不建模 DQ7/Q6 或 busy 状态轮询。

`--import-save FILE` 与 `--export-save FILE` 仅通过 SPS（SharkPort）或 GSV 容器交换 GBA 电池字节，不含 RTC 和 CPU 状态。没有 XPS 编解码：`.xps` 输出文件名会按 SPS 编码，真正的 XPS 文件不会被识别。`--import-save` 不能与 `--save` 或 `--state-in` 同时使用。GSV 校验和留 0，未做真机互操作验证。

### 即时存档

`Core.saveState` 返回调用者拥有的缓冲，`Core.loadState` 在临时机器中校验后恢复。版本 19 按小端逐字段保存，包含有效音频队列及宿主选择的采样率与派生 DMG 高通系数，不嵌入 ROM 或固件；GB 外设状态嵌套在 `timer`、`serial`、`dma`、`rtc` 下，GBA Direct Sound FIFO 是带内部预取样本状态的 8×32 位字环，DMA3 视频捕获锁存、DMA 接管 open-bus 状态与 EEPROM 命令地址宽度、可选的 VFame SRAM 模式/序列状态以及可选盗版合卡的 bank/settle 状态随 GBA 总线保存，机型标签区分 DMG 硬件、CGB 模式、CGB 硬件运行 DMG 兼容模式、SGB（tag 4）、SGB2（tag 5）与 GBA。SGB/SGB2 快照还包含 ICD2 接收器、调色板/属性文件、CHR/map/system palette RAM、256×224 画面、screen indices 与 SOUND/SOU_TRN 包络状态。恢复需匹配机型、ROM、固件及格式版本。仅加载可信文件；BLAKE3 校验不等于来源认证。`--state-in` 不能和 `--save` 或 `--import-save` 同用。

Miyu 快照是私有的 `MIYU` v19 格式，不是 mGBA 状态：无法载入 mGBA 的 `.ss*`/PNG 状态，mGBA 也不能载入 Miyu 快照，v19 不能载入更早的 Miyu 快照。没有状态标志/extdata、内嵌截图或旁路 savedata；载入状态会连同快照中的电池字节一起恢复。

### 与 mGBA 的互操作一览

| 数据 | 状态 |
| --- | --- |
| 普通电池存档（无 RTC） | 标准芯片大小下字节兼容。 |
| GBA SIIRTC / GB MBC3 RTC 存档 | **不兼容**（Miyu 24/20 字节尾数据；mGBA 16/48 字节尾数据）。 |
| HuC3 / TAMA5 时钟尾数据 | 136/40 字节大小与打包相同；时间戳语义未验证。 |
| 即时存档 | **双向不兼容**（Miyu v19 私有格式）。 |
| SPS / GSV 存档交换 | 支持 GBA 电池字节；**不支持 XPS**（两者核心都没有 XPS 编解码）。 |
| ROM 补丁 | IPS/UPS 通用；Miyu 另支持 BPS。仅显式 `--patch`，无同目录自动加载。 |
| 作弊码文件 | 不支持 `.cheats`、libretro `.cht` 或 EZ Flash CHT 导入。 |
| 压缩包 | 不支持 zip/7z/rar ROM。 |
| PNG 截图/状态、`.mvl` 视频日志 | 不支持；CLI 输出 PPM、WAV、AVI。 |
| e-Reader 原始卡数据 | 支持相同的 8 种原始大小；不支持 PNG/照片扫描。 |

## 会话与外设

`Session.init(allocator, core, budget)` 借用核心，回退预算以字节计，0 表示关闭。`refresh(keys)` 推进一次宿主刷新（0.25、0.5、1、2 或 4 倍速）；`paused` 暂停，`step(keys)` 单帧，`back()` 回退。

### 宿主接口与外设

`Core` 的宿主外设接口：`setTilt(x, y)` 更新 GBA 倾斜读数（由卡带寄存器窗口锁存），`setGyro(rate)` 更新原始陀螺计数，`setSolar(level)` 设置 0..255 光阈值，`rumble()` 轮询 GBA GPIO 或 GB MBC5/非官方板的当前震动电机状态。`setRtcTime(unix_seconds)` 从 Unix 秒载入 GBA SIIRTC 日历（2000–2099）；`writeSave(out, now)` / `loadSave(data, now)` 用宿主时钟保存电池 trailer 并在关机期间快进 RTC。快照 v19 已包含 GPIO 传感器状态与 RTC 日历。`setTilt`、`setGyro`、`setSolar` 仅适用于 GBA，在 GB 核心上为空操作；卡带没有 RTC 时 `Core.setRtcTime` 返回 `error.RtcUnavailable`。

CLI 提供 `--rtc-time`、`--tilt`、`--gyro`、`--solar`。未给 `--rtc-time` 时，新的 GBA RTC 会用宿主墙钟初始化；显式 `--rtc-time` 以确定性方式初始化全新 RTC，并作为存档读写的 `now`。载入电池存档或 `--state-in` 时保留其持久化的日历。同一次运行中，宿主传感器值会覆盖快照恢复的值。直接调用 `Core.init`/`boot` 的嵌入者必须自行用 `Core.setRtcTime` 初始化 RTC：库默认仍为 2000-01-01，且没有宿主 RTC 回调。

`Core.reset(allocator, now)` 重置 CPU/外设状态，从已加载固件重新启动，保留 ROM、电池/SRAM、RTC 状态和串行附件，并保留宿主提供的 GB 相机图像、打印机连接和 MBC7 倾斜读数。与 mGBA 的 `emu:reset` 不同，它本身不触发回调；`Script.reset(now)` 是同时派发 Lua `reset` 事件的宿主辅助。

GB 卡带外设已实现，但不在公开的 `Core` 接口上：Game Boy Camera 通过 `core.gb.bus.camera.image` 接受 128×112 灰度帧（立即捕获，不访问系统摄像头）；打印机通过 `core.gb.bus.printer.enabled` 启用；MBC7 倾斜读数是 `core.gb.bus.mbc7.tilt_x` / `tilt_y`。没有相机/打印机连接函数，也没有 GB 倾斜方法；`Core.reset` 会保留这些值，但嵌入者必须直接访问 `core.gb.bus` 才能设置。CLI 没有 GB 相机、打印机或倾斜选项。mGBA 如何以宿主外设方式暴露这些设备见 [parity.zh-CN.md](parity.zh-CN.md)。

### 调色板与串行附件

`Core.setDmgPalette(colors)` 选择 DMG 渲染使用的四种 BGR555 色调并展开到 BG、OBJ0、OBJ1；`Core.setDmgColors(colors)` 接受完整 12 色。mGBA 的按标题配色表已移植（144 条 GBC 兼容配色、46 条 SGB 偏好配色，以 0x100 起 80 字节卡带头 CRC32 为键）；DMG/CGB 兼容模式初始化应用 GBC 表，SGB 模式应用 SGB 偏好表。SGB 运行时调色板数据包仍然优先。`miyu.dmgPaletteByName` 接受 `Grayscale`、`DMG Green`、`GB Pocket`、`GB Light`，CLI 对应 `--palette`。色调是宿主显示选项，按设计不写入快照。只有这四个命名预设（mGBA 提供 48 个）；按标题覆盖 model/MBC/调色板的运行时机制以及隐藏边框的开关尚未实现。

GBA Battle Chip Gate 系列通过 `Core.attachBattleChipGate(.battlechip | .progress | .beast_link | .beast_link_us)` 连接。外设按 mGBA 的 sync/resync、unknown、data、ID、end 状态机回复 SIOMLT_SEND 多人模式传输，并使用按波特率索引的单设备传输周期。Gate 状态位于 SIO 状态中并随 v19 快照往返保存。本地多人联机与 gate 互斥；当 `sio.linked` 置位时 gate 被忽略。

Game Boy Player 通过 `Core.attachGameBoyPlayer()` 显式连接、`detachGameBoyPlayer()` 移除。它在 normal-32 模式使用 mGBA 的 13 项回复表，每帧开始重置回复游标，按 mGBA 的 `writeSIOCNT` 掩码处理 SIOCNT，并把较晚的 `0x22` 启动命令解释为震动状态，`Core.rumble()` 会与卡带震动做或运算。每帧开始时 Miyu 也执行 mGBA 的屏幕 Logo 检测：128 字节调色板必须等于 GBP Logo 调色板，且 VRAM[0x4000..0x8000] 的 MurmurHash3-32 必须等于 0xEEDA6963；匹配时若本地联机、gate 或显式 GBP 均不存在则自动连接 GBP。GameCube 按键输入和 `inputsPosted` 时序尚未建模。

### Lua 脚本

`Script.init(core)` 打开内置 PUC Lua 5.4.8 运行时（`-Dlua=false` 构建禁用 stub，`Script.init` 返回 `error.ScriptingDisabled`）。`load(source, name)` 执行受保护代码块（`name` 目前不用于代码块诊断），`frame()` 先派发 `frame` callbacks 事件再调用全局 `on_frame`，`lastError()` 返回 Lua 错误，`deinit()` 关闭状态。`Script.dispatch(event)` 可派发其它 callbacks 事件；`Script.reset(now)` 重置核心并派发 `reset`；`emu:reset([timestamp])` 重置机器，并在成功后派发 `reset`（`Core.reset` 本身仍不触发回调）。

`emu` 表支持点号与冒号调用：`read8/16/32`、`write8/16/32`、`busRead8/16/32`/`busWrite8/16/32` 别名、`readRange`、`pc`、`cycles`/`currentCycle`、`frameCounter`/`currentFrame`、`frameCycles`、`frequency`、`romSize`、`platform`、`getGameTitle`、`getGameCode`、`setKeys`、`addKeys`、`clearKeys`、`addKey`、`clearKey`、`getKey`、`getKeys`、`runFrame`、`step`、`checksum(type)`、`saveStateBuffer`/`loadStateBuffer`、`getSaveData`/`setSaveData`、`readRegister`/`writeRegister` 与 `reset([timestamp])`。`emu.memory` 提供与 mGBA 形状一致的原始域，支持 `read8/16/32`、`readRange`、`write8/16/32`、`base`、`bound`、`size` 与 `name`。GBA 域为 `mem`、`bios`、`wram`、`iwram`、`io`、`palette`、`vram`、`oam`、`cart0/1/2`、`sram`（mGBA 对 SRAM 与 Flash 存档的命名；64K/128K Flash 的名称为 `Flash`，128K 器件暴露当前分 bank 的 64 KiB 窗口）与 `eeprom`；`flash` 仍是 Miyu 的 Flash 卡别名。GB 域为 `mem`、`cart0`、`vram`、`sram`、`wram`、`oam`、`io`、`hram`。偏移按映射窗口回绕；GBA EWRAM/IWRAM 与存档字节直接访问，palette/VRAM/OAM/IO 走总线以保持渲染缓存一致。元数据大小由 Miyu 定义而非 mGBA 内存块：例如 GB `cart0` 总是报告 `0x800000`（8 MiB）、`sram` 总是 `0x8000`，与实际 ROM/RAM 大小无关；GBA `cart0` 报告已加载 ROM 的长度。

`Script.init` 安装的预置增加 mGBA 风格辅助：`C`（`PLATFORM`、`CHECKSUM`、`SAVESTATE`、`GBA_KEY`、`GB_KEY`）、`system`（`version` 为 `"0.0.0"`、`program`、`branch`、`commit`、`revision`）、`util.makeBitmask`/`util.expandBitmask`/`util.newRectangle`/`util.newSize`，以及带 `log`/`warn`/`error`（stdout/stderr）与内存内 `createBuffer` 文本缓冲（默认 80×24）的 `console` shim。Lua `callbacks` 管理器支持 `callbacks:add`、`oneshot`、`remove` 与 `dispatch`，回调错误会被隔离。`frame` 由 `Script.frame()` 自动派发，`reset` 由 `emu:reset()`/`Script.reset()` 派发；其它事件只在宿主调用 `Script.dispatch(event)` 时投递，且不传递回调参数。

已知限制：这是 Miyu 的 Lua 子集，不是 mGBA 的强类型对象模型（`mScriptContext`）或 LuaJIT。`storage`（JSON buckets）、`socket`、`image`（PNG/canvas）、`input` 与调试器脚本对象未实现；`console` 只是上述 shim，不是日志器；缺少 `C.WATCHPOINT_TYPE`、`script.dir`/`script.path` 元数据、断点/watchpoint API、`loadFile`/`autoloadSave`/`loadSaveFile`、文件/槽状态方法与截图。存档缓冲标志被忽略：`loadStateBuffer` 总是恢复包含电池数据的完整快照。`require` 搜索进程的 `package.path`/CWD 而非脚本目录。`load` 的 `name` 参数被忽略。`emu.memory` 的元数据/回绕由 Miyu 定义，不能假设与 mGBA 内存块一致。CLI `--script FILE` 在运行前加载一个脚本，并在每个完成帧后调用 `on_frame`。完整对比见 [parity.zh-CN.md](parity.zh-CN.md#lua-脚本)。

### GDB、录制与搜索

`miyu.Gdb` 为 GBA ARM 目标提供与传输无关的 GDB RSP 编解码：`Gdb.decodeFrame`/`encodeFrame` 处理带校验的 `$payload#xx` 帧；`Gdb.GdbStub.handle` 接收不含 `#` 的 payload 并追加带框回复。它处理 `?`、`g/G`、`p/P` 寄存器、经 `Debugger.peek`/`poke` 的 `m/M` 内存访问、`Z0`/`Z1` 断点、`s` 单步、`qSupported`、单个 `target.xml`、`qAttached`/`qC`，以及经 `poll` 轮询的 `c` 继续（推进到 debugger 断点/watchpoint 或步数预算）。不包含 TCP listener、GDB 串口传输、CLI `--gdb` 开关、watchpoint 包（`Z2`–`Z4`）、memory-map XML、二进制 `X` 写入、no-ack 模式或运行中中断；停止回复固定为 `S05`。不再声明 `QStartNoAckMode+`。应把它视为数据包辅助模块，而不是完整的 GDB 服务器。

`miyu` 包导出 `WavRecorder`，用于双声道 `i16` PCM：`append` 接收 `Core.drainAudio` 的帧，`encode` 返回标准 RIFF/WAVE 字节缓冲。`WavRecorder.init` 写出 48 kHz 头；`WavRecorder.initWithSampleRate(allocator, hz)` 匹配其它采样率。CLI 的 `--wav FILE` 会在每个模拟帧后抽取音频，并按 48 kHz 默认值写出（CLI 没有采样率选项）。`AviRecorder` 生成 60 fps 的纯视频未压缩 24-bit BGR RIFF/AVI：自底向上行、4 字节 stride 对齐、`00db` 数据块与 `idx1` 关键帧索引；CLI 的 `--avi FILE` 在每个完成帧后追加帧（按步对齐输入的路径仍只录音频），两个录制参数可同时使用。不支持视频日志（`.mvl`）。

`Search`：`find`/`findInRam` 搜索字节、半字或字，`refine` 按候选值的变化、不变、增大或减小（或相等）二次筛选。GBA 扫描直接读取 EWRAM/IWRAM/palette/VRAM/OAM 与 cart ROM 数组，不触碰 MMIO 和存档窗口；GB 扫描覆盖 16 位 CPU 地址空间（含卡带 RAM 窗口）并经过总线读取，因此不保证没有 mapper 或 RTC 副作用。搜索没有 CLI 或 Lua 接口。

### 其它 `miyu` 模块

- `Session` 需调用 `deinit()`。`mode` 可选 `live`、`record`、`playback`。`Input.Movie` 只记录输入，请从相同初始状态回放。`input.combos` 和 `turbo_mask` 配置组合键与连发。CLI `--input FRAME:KEYS,...` 应用以逗号分隔的按键变化（`frame:hexmask`，位序同 `setKeys`）；按键保持到下一个事件。
- 槽 1–9 用于手动存档。`autosave_interval` 按帧写入内存中的槽 0。`Slots` 提供缩略图与导入导出；持久化由宿主负责。回退预算不含序列化临时缓冲。槽与回退仅库内可用（CLI 只有 `--state-in`/`--state-out`）。
- `Cheats` 支持部分 GameShark、Game Genie、CodeBreaker 和 Action Replay 指令。Action Replay/PAR v3 的静态 GBA IO 写入操作码（`0xC6`/`0xC7`）通过正常总线写入 0x04000000-0x040003FF IO 页，并遵守寄存器读回掩码与副作用。Game Genie 需在初始化前对可写 ROM 副本调用 `patchRom`。作弊码只从内存文本载入；没有作弊文件解析、自动加载、执行钩子、启用/禁用集合或 CLI/Lua 接口。
- `Debugger` 提供寄存器、查看内存、单步、断点、追踪、部分反汇编、可选 ELF32 符号名（`Symbols.load` + `Debugger.setSymbols`，`trace().symbol` 返回覆盖下一个 PC 的符号）以及最多 16 个变化 watchpoint（`addWatchpoint(address, length)`，每个 1–32 字节）。watchpoint 在指令边界采样，通过 `Stop.watch` 返回首个被修改地址并把 `reason` 设为 `.watchpoint`；只读访问和单步内恢复原值的瞬时访问无法用这种方式捕获。没有栈回溯、CLI 调试器或读/写 watchpoint。`Link` 用于本地双机，`Multiplayer` 支持 2 至 4 台 GBA。
- `bus.mbc7` 支持倾斜和 EEPROM，`bus.printer.enabled` 启用打印机。GBA 可设置 `bus.gpio.solar` 或 `gyro`。Pocket Camera 通过 `bus.camera.image` 接受 128×112 灰度帧，即时转换，不访问系统摄像头。尚不支持无线适配器或 Dolphin 传输。

## Super Game Boy

`Model.sgb`（CLI：`sgb`）在 DMG 硬件上启用 Super Game Boy ICD2。JOYP P14/P15 跳变拼装 128-bit 数据包；`MLT_REQ` 选择 1/2/4 人控制器，双线拉高读取 JOYP 返回控制器 ID（$xF..$xC）。已实现命令：PAL01/PAL23/PAL03/PAL12/PAL_SET、ATTR_TRN/ATTR_SET/ATTR_BLK/ATTR_LIN/ATTR_DIV/ATTR_CHR、CHR_TRN、PCT_TRN、MASK_EN、DATA_SND、DATA_TRN、SOUND、SOU_TRN、MLT_REQ、JUMP，以及 ATRC_EN/TEST_EN/ICON_EN/PAL_PRI/OBJ_TRN 控制状态。SGB 画面为 256×224 BGR555：160×144 GB 窗口居中于 (48, 40)，由 SGB 调色板/属性着色；默认边框由 CHR/map RAM 渲染。CHR/PCT/ATTR/DATA/PAL/SOU 传输按文档延迟两帧捕获当前 2-bit 屏幕。`tools/suite.py --model sgb` 可运行 SGB-only ROM。

`Model.sgb2`（CLI：`sgb2`）启用同一 ICD2，并采用 SGB2 启动后寄存器（A=FF、F=00、BC=0014、DE=0000、HL=C060）与其 DIV 相位；同时识别其 BIOS MD5 `e0430bca9925fb9882148fd2dc2418c1`。

已知限制：SGB2 硬件专属时钟/音频/联机差异未单独建模；`SOUND`/`SOU_TRN` 更新包络与 S-APU 程序状态但不混入 PCM（mGBA 同样没有 S-APU 输出）；DATA_SND/DATA_TRN/JUMP 与 SNES 控制标志仅为可观察状态；VRAM 传输捕获在帧末而非逐行进行；边框无法隐藏。SGB 需显式选择：`gbc_auto` 与 `.gb` 不会按卡带头自动选择 SGB（mGBA 的 `GBDetectModel` 会）；请显式传入 `--model sgb` 或 `--model sgb2`。

## 兼容性与限制

| 模块 | 已验证范围 | 限制 |
| --- | --- | --- |
| GB 卡带 | 合成测试覆盖 MBC1M、MMM01、MBC6、M161、HuC3、TAMA5 和部分非官方映射。可用 `--mapper` 覆盖（仅非官方 `MapperKind`）。 | MBC6 Flash 只读；HuC3 红外和蜂鸣器未实现；没有按标题的运行时 model/MBC/调色板覆盖；MBC2 存档布局与 MBC1M 检测和 mGBA 不同（见一致性审计）。 |
| e-Reader | `--card FILE` 用于 PEAJ、PSAJ、PSAE（原始预解码卡带数据，最大 5457 字节）。已测试寄存器、点阵和卡片队列。 | 未用真实卡片或固件验证；不支持 PNG/照片扫描。 |
| 通信 | 本地 2–4 机、UART 字节和 JoyBus 命令。恢复时按原端口顺序恢复核心及调度状态。 | 无 Dolphin TCP 传输；无无线（mGBA HEAD 也没有）；GB 联机为指令粒度而非逐位；端口固定。 |
| 存档 | `--import-save FILE`、`--export-save FILE` 支持 SPS 与 GSV 电池字节（GBA），不含 RTC 和 CPU 状态。`.xps` 结果按 SPS 容器写出。 | **不支持 XPS**；GSV 校验和未知；未验证真机互操作；带 RTC 的存档与 mGBA 不兼容。 |
| 作弊码 | 条件块、指针、填充、换钥、静态 ROM 补丁和 PAR v3 静态 GBA IO 写入。 | 不支持执行钩子、PAR slowdown/disable 指令、所有主码、IO 页之外的任意 I/O 写入、作弊文件格式、自动加载、命名/启停集合、自动识别，以及 CLI/Lua 接入。 |
| 格式 | 原始存档、SPS/GSV 交换、IPS/UPS/BPS 补丁、PPM/WAV/AVI 输出。 | 不支持 mGBA 即时存档、PNG 截图或 PNG 状态、`.mvl` 视频日志、zip/7z 压缩包、mGBA `.cheats`/libretro `.cht`/EZ Flash CHT 文件，或与 mGBA 兼容的 RTC 存档尾数据。 |

MBC6 宿主需在 `bus.flash` 挂载 1 MiB 缓冲，CLI 自动分配。即时存档不包含外部 Flash。HuC3 和 TAMA5 分别追加 136 和 40 字节时钟数据。完整细节与证据见 [parity.zh-CN.md](parity.zh-CN.md)。

## 硬件说明

GBA 支持 `Halt`、`IntrWait` 和 `VBlankIntrWait` 三个 BIOS 调用。后两者需要游戏的 IRQ 处理程序把确认标志写入 `0x03007FF8`，仅清除 IF 不会结束等待。

`Div`、`DivArm` 和 `Sqrt` 提供整数运算。`CpuSet` 按半字或字复制和填充，`CpuFastSet` 将长度向上取整到 8 个字的整数倍。传输期间每次 `step()` 推进一个批次，周期数为近似值。

HLE 包括仿射、BitUnPack、LZ77、Huffman、RLE、差分解码、RegisterRamReset、SoundBias 和 MidiKey2Freq。同步解压上限为 256 KiB，耗时为近似值。`SoftReset`（SWI 0x00）清除 r0–r12 与标志，安装 System 栈 `SP=0x03007F00`、`LR=target`、IRQ/Supervisor 栈，并回到 ROM/EWRAM 入口以 System 模式继续执行，行为对齐 mGBA 的 HLE BIOS。

CPU 和 DMA 共享 WAITCNT。HALT 推进到定时器或 LCD 事件，DMA 启动按 3 周期、IRQ 延迟按 7 周期建模。流水线和总线仲裁仍有近似。

GB/GBC APU 使用 half-dot 时间戳和懒结算的通道相位；帧序列器跟随 DIV 下降沿（含 DIV 重置与 CGB 倍速切换），并建模 NRx2 zombie 写入、sweep 重启、wave RAM 访问窗口、DMG 触发腐蚀与首采样延迟。GBA 定时器从停止使能时加一个启动时钟偏移；DMA 与 IWRAM 执行并行推进；清除 IRQ 屏蔽的 MSR 等待 7 周期传播延迟。当前 GBA Suite r94 结果为 6,990/6,998：Timing 2,020/2,020、Timer count-up 935/936、Multiply long 72/72、DMA 1,244/1,244、Misc 5/12、SIO R/W 90/90。较早步骤得到的 6,985/6,998 与 6,986/6,998 是历史成绩；同机 NanoBoyAdvance 参考为 6,915/7,002（Timer 936/936、Multiply long 72/72、Timing 2,020/2,020、Misc 5/12）。

GBA HLE BIOS 对齐 mGBA 的 stub 表：未知、SoundDriver 与 MusicPlayer 调用安全返回；RegisterRamReset 清两个 wave bank；CpuSet/FastSet 破坏 r3；BitUnPack/Huffman 接受 mGBA 的范围；SOUNDCNT_X 关闭时 SOUND1-4 读回 0。按标题的卡带 override 取自 mGBA，自动选择存档类型及 RTC、太阳能、陀螺仪、倾斜、震动或 e-Reader 硬件；倾斜用 SRAM 窗口寄存器协议，震动驱动 GPIO bit 3。PPU 建模 STEREOCNT 绿色交换、滚动/BLDY/窗口回读掩码与逐行 BG 使能管线；整行仍在 HBlank 合成，因此行中写寄存器不会从写入点起改变当前行剩余像素。mGBA 同样在每个 HBlank 合成整行，所以这是共同的硬件近似，不是与 mGBA 的差距。CGB 侧 HDMA 在 HDMA5 中反映块/运行状态，并处理源/目标对齐、VRAM 源拒绝、mode 0 立即块与 LCD 关闭时只传一块；进入 VBlank 时 OAM STAT 触发一次；启动后 I/O、DIV 与 HRAM 跟随 CGB boot ROM；向 MBC3 RTC latch 写 0 会释放锁存。

`Model.gbc_auto` 选择 CGB 硬件，并按卡带头 CGB flag 决定 CGB 或 DMG 兼容模式；`.gbc` 仍强制 CGB 模式，`.gb` 仍保持 DMG 硬件。它不会按卡带头自动选择 SGB：请使用 `--model sgb` 或 `--model sgb2`。CGB 硬件运行 DMG-only 卡时采用 CGB boot ROM 的兼容态（DIV=0x2674、AF=0x1180、BC=0、DE=8、HL=0x7C、调色板索引 0x88/0x90、CGB I/O 可读），并保留 VBlank OAM STAT 提前触发等 CGB 硬件特性。带 RAM 的卡带类型若 RAM 大小字节为 0，则分配最小 8 KiB bank，避免测试/自制程序的报告被丢弃。

GBA 音频对齐 mGBA 参考模型：PSG 通道输出单极性 0..15 样本，混音应用 NR50 增益与 SOUNDCNT_H 音量移位，SOUNDBIAS 加上并钳位 10 位偏置后按 48 缩放输出。Direct Sound FIFO 是 8×32 位字环，带预取的 internal sample 与剩余字节计数；空 FIFO 输出静音，满环回绕覆盖，剩余少于 4 个 word 时触发 DMA 请求，byte/halfword 写经 IO latch 组合为 32 位 word。45 个差分探针对照 mGBA libretro，覆盖 square、wave、noise、envelope、sweep、gain、pan、FIFO 满/空/DMA/字节写与 SOUNDBIAS，稳态值全部一致。已知近似：输出采样率可通过 `Core.setAudioSampleRate` 在 8,000–192,000 Hz 之间运行时配置（默认 48 kHz）；宿主选择的采样率与派生 DMG 高通系数存入 v19 快照。SOUNDBIAS resolution 仍不改变采样时序或过渡精度，且不复刻 mGBA 在 sweep overflow 后残留样本的疑似 bug（Miyu 将 inactive 通道静音）。GB PSG 的 noise/high-pass 混音也不同于 mGBA 的 32 样本批量模型（见一致性审计）。

DMA3 视频捕获（timing 3）在 VCOUNT 162 锁存，在下一帧 VCOUNT 2..161 的每个 scanline 开始后触发，并在 VCOUNT 到 162 时自动清除，只捕获一帧；每行沿用通道正常的源、目标、计数与宽度模式。EEPROM 命令根据 DMA 传输长度决定 6 位或 14 位地址宽度；读写超过临时 512 字节范围的 block 会把器件升级为 8 KiB，同时保留低 512 字节。两项行为分别遵循 NanoBoyAdvance 的时序模型与 mGBA 的存档语义。

DMA 在一条指令执行期间接管总线后，会把最后一个数据总线值留在 open bus 上，供紧随其后的那条指令的未映射/无驱动读取取回；这遵循 mGBA 的 `dmaPC`/`gba->bus` 规则与 NanoBoyAdvance 的 memory latch。Misc 的 DMA prefetch 读取项已通过（GBA Suite 6,990/6,998；Misc 5/12）。HBlank 标志翻转时序与 SIO 时序边界仍为近似。

VFame 盗版 GBA 卡带按 mGBA 的公共初始化代码签名、Moon/LOTR 标题字节、George Sango 标题或中文《数码宝贝蓝宝石》CRC32 识别。SRAM 偏移 0xFFF8-0xFFFE 的模式切换握手更新 SRAM/ROM 模式字节；之后 SRAM 写入按板型应用 16 位地址与 8 位值重排表、可选 XOR 0xAA 以及 0x7FFF 镜像。ROM 越界读取返回按地址计算的 8/16/32 位模式值。可选的协议状态由 v19 快照恢复。

64 MiB 盗版 GBA 合卡通过游戏码 AXVJ01 或 BI3P52 识别。完整 64 MiB 镜像按 32 MiB bank 与 512 KiB block 开窗；SRAM 偏移 2–6 分别选择 bank、offset、size、SRAM 激活状态和未知字节。bank/offset/size 写入会启动 300 周期稳定计时器，offset 的 bit 7 锁定 bank/offset 变更，生效窗口同时反映到字节读、线性快速路径和指令批处理缓存。合卡强制 SRAM、关闭 GPIO 设备，其状态由 v19 快照保存。GBA 镜像允许 4 字节至 64 MiB。
