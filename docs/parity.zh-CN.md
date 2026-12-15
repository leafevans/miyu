# Miyu 与 mGBA 的一致性

[Miyu](../README.zh-CN.md) · [English](parity.md) · [验证与格式](verification.zh-CN.md)

2026-12-15。Miyu：`1f57def` 之上的工作树（P0 配置/Lua/state 工作）；mGBA 基线 HEAD `bd00240`（2026-12-13）。仅非前端范围：核心、宿主功能、格式、CLI、API。问题：除了前端，Miyu 相对 mGBA 还缺什么？

## 结论

Miyu 的模拟核心已接近 mGBA：CPU、总线、DMA、定时器、PPU 功能集、音频稳态、GB mapper 家族与 SGB 覆盖同一范围。最大的互操作障碍已关闭——mGBA 兼容的 RTC 存档及旧版读写、GBA 惰性存档识别与 `vbaBugCompat`、mGBA/libretro/EZ Flash 作弊码文件与命名集合、真正的 GDB 服务器，以及对应的 CLI 参数。剩余问题主要在**宿主平台与生态**：执行钩子与 GB 作弊码文件、GDB 读/写 watchpoint 与交互式 CLI 调试器、Lua 强类型对象模型与文件/槽对象、日志、运行时 GB 覆盖、C ABI/libretro/Python、压缩包/PNG/`.mvl`，以及少量硬件边缘情况。

## 本轮关闭

- **RTC 存档双向互操作。** 默认写出 mGBA 布局：GBA SIIRTC 16 B（BCD 字段、control、`u64` lastLatch），GB MBC3 48 B（实时/锁存寄存器 + `u64` 时间）。旧版 Miyu 24 B `RTC1` / 20 B `MB1` 尾数据仍可自动载入，并可用 `--save-format miyu` / `Core.RtcSaveFormat` 写出。HuC3/TAMA5 保持 136/40 B。
- **GBA 存档自动识别与 `vbaBugCompat`。** 未标记卡带从挂起 `.auto` 状态开始，按总线行为提升（SRAM 访问、`0x0E005555` Flash 解锁、EEPROM 窗口写/DMA）；8 KiB EEPROM override 与 Classic NES `F***` / Gen III 宝可梦改版回退保留。改版标题应用 `vbaBugCompat`；快照 **v20** 保存挂起标记与标志。CLI 还会从已有存档镜像的长度推断芯片。
- **作弊码文件生态（GBA）。** `CheatFiles` 将 mGBA `.cheats`、libretro `.cht` 与 EZ Flash CHT 解析为命名、可切换的 `Library`；支持 GBA VBA 代码；`--cheats FILE` 把所有启用集合合并进一次 CLI 运行使用的 `Cheats`。
- **GDB 服务器 / RSP。** `Gdb.Server` 监听回环 TCP（`--gdb PORT`），单客户端；支持带确认/no-ack 帧、target XML、`g/G/p/P`、`m/M`、二进制 `X` 写入、`Z0/Z1` 断点、`vCont`（`c/s/t`）、`qXfer:memory-map`、Ctrl-C 中断与轮询式继续。
- **CLI：** `--save-format mgba|miyu`、`--cheats FILE`、`--gdb PORT`、`--config FILE`；后三者仅 GBA。此前的 Lua shim、SoftReset、EEPROM override、宿主时钟 RTC 初始化与 `Core.reset` 外设保留仍然有效。
- **运行时 GBA 配置。** `miyu.Config` / `--config FILE` 解析 mGBA 风格 `[override.XXXX]` INI（`savetype`、`hardware`、`idleLoop`），在读档与 RTC 初始化之前应用；`--save-kind` 优先。`hardware` 支持 RTC/RUMBLE/LIGHT_SENSOR/GYRO/TILT/EREADER，拒绝 GB_PLAYER/DETECTION/未定义位；`idleLoop` 会校验并报告但不应用。
- **Lua P0。** `emu:saveStateBuffer([flags])`（默认 ALL）与 `loadStateBuffer(buffer[, flags[, timestamp]])`（默认 29 = 除 SAVEDATA 外全部）：清除 SAVEDATA/RTC 时保留当前电池字节+存档类型 / RTC 状态；`ALL` 恢复全部；`timestamp` 接受但忽略。`Core.batterySize`/`readBattery`/`writeBattery` 不含 RTC 尾数据。回调可接收参数；`frame()` 依次派发 `start`（一次）、`keysRead`、`rumble`（0/1，仅变化时）、`savedataUpdated`（原始电池变化时）、`frame`；`reset` 在复位时派发。`storage` bucket 在 `<script dir>/miyu-storage/` 下持久化 JSON；`Script.initWithScriptPath`/`scriptDir` 使兄弟模块 `require` 可用。

## 仍然缺失

| 领域 | 真实缺口 | 影响 |
| --- | --- | --- |
| **GBA 核心** | idle-loop 跳过（`idleLoop` 解析但从不应用）；Matrix Memory mapper；AGB Print、调试寄存器、SWI 0x2A/0xD4；GBP 按键输入/`inputsPosted`；相反方向过滤；e-Reader 照片扫描；Flash/EEPROM 忙时序/状态轮询；PPU map/tile 地址回绕；GPIO 回读/方向语义；倾斜/e-Reader 寄存器细节 | 边缘标题、自制/测试 ROM、存档轮询与传感器/图形角落表现不同；未标记存档推断仍是启发式（64 KiB 镜像默认 Flash64，用 `--save-kind sram64`；后续 DMA 探测仍可能与推断矛盾；RTC 启用仍由标记/override 决定） |
| **GB / GBC / SGB 核心** | Camera、MBC7 倾斜与 Printer 只能经 `core.gb.bus.*` 字段访问（无 `Core` API；`setTilt` 在 GB 上为空操作）；无自动 SGB 与 MGB/AGB/SCGB/DMG0/CGB0/CGBE 机型；卡带总线 open-bus 衰减；无 GB 作弊码文件；无运行时按标题 model/MBC/调色板覆盖、44 个非 DMG 预设、SGB 边框开关或相反方向过滤；PSG noise/high-pass 混音；DMG STAT 写入 IRQ 特性与亚 M-cycle 总线时序；SGB 帧末传输捕获；MBC1M/MBC2/MBC7/RTC 型号细节；GBX 元数据 | 外设通过公开 API 无作用；SGB 游戏需显式 `--model sgb`；时序敏感、噪声音频与存档布局角落存在差异 |
| **调试器 / GDB** | 无交互式 CLI 调试器、栈回溯、`finish`/`next`、条件或读/写/访问 watchpoint、访问日志、完整 ARM/Thumb/SM83 反汇编、`.sym` 符号或 ELF64；GDB `Z2`–`Z4` watchpoint 仍不支持且不声明（Debugger 只有变化 watchpoint）；部分反汇编；仅 ELF32 符号；无反向执行（mGBA 也没有） | 基本断点/单步/内存调试可经 TCP 使用；崩溃分析、watchpoint 与源码级工作流仍不行 |
| **Lua 脚本** | 强类型 `mScriptContext`/LuaJIT；`socket`、`image`、`input`、`canvas`、调试器对象；`loadFile`/`autoloadSave`、文件/槽状态与截图；`C.WATCHPOINT_TYPE`、`script.dir`/`script.path`；`load` 忽略 `name`；手写内存域元数据；storage 是 Lua 元表/类 JSON 层（JSON null → 键缺失，空表 → `{}`，稀疏数字键变字符串键，不能删除 bucket）；`saveStateBuffer` 不能剥离 extdata/截图 | 使用强类型对象模型或文件/槽/截图的脚本仍失败；基本 mGBA 自动化只需小改即可移植 |
| **作弊码与搜索** | 无执行钩子（GSA/PARv3 断点钩子）或条件 ROM 补丁；无 GB 作弊码文件与 EZ Flash GBK→UTF-8 名称转换；无同目录自动加载；CLI 合并启用集合，运行中不能按集合切换；搜索无字符串/guess/对齐/块选择，也无 CLI/Lua 接口 | 依赖钩子的代码无效；无 GB 作弊码库；自动化无法选择集合 |
| **配置、日志、覆盖** | 无日志器/分类/级别或回调；无 `--log-level`、`--debug`、`--frameskip`、`--version`、便携目录或自动加载；GBA override 配置仅覆盖 `savetype`/`hardware`（`idleLoop` 解析但忽略）；无运行时 GB model/MBC/调色板覆盖 | 失败不透明；idle loop 与 GB 覆盖仍需改源码；mGBA 无头自动化参数不存在 |
| **格式与工具** | 快照仅为私有 `MIYU` v20（无 mGBA `.ss*`/PNG 状态、无 extdata/截图；拒绝旧 Miyu 快照）；无 PNG 截图/状态与 Lua 图像 API；无 `.mvl` 视频日志捕获/回放；无 zip/7z/rar 压缩包；无 GBX；无 e-Reader PNG/照片扫描；仅 SPS/GSV（mGBA 核心也没有 XPS）；无同目录自动加载；输入影片仅为内存按键 | 状态/截图/视频/压缩包工作流无法跨工具迁移；普通原始存档、mGBA RTC 存档、IPS/UPS/BPS 补丁与作弊码文件可以迁移 |
| **联机与集成 API** | 无 Dolphin JoyBus TCP 传输；GB 联机为指令粒度；端口成员固定；UART/JoyBus/打印机钩子不在 `Core`；仅 Zig（无 C ABI/libmgba、libretro core 或 Python 绑定）；无事件回调/AV stream；无公开内存块、寄存器元数据、图层或音频通道枚举；同步单线程设计 | 无法连接 GameCube，时序敏感的 GB 联机不同；现有 mGBA/libretro 宿主需要新绑定，通用工具无法枚举机器状态 |

## 不属于差距

- **无线/RFU** 在 mGBA HEAD 中同样没有；真正的传输缺口是 Dolphin。**行中光栅效果** mGBA 同样未实现——两者都在 HBlank 合成整行。**SNES S-APU PCM**、**Game Pak DRQ**、**PARv3 slowdown/disable**、**多卡带启动/超频** 在 mGBA 中同样缺失或未实现；GDB 反向执行双方都没有。
- **输入影片**是 Miyu 的额外能力（mGBA HEAD 没有）；`.mvl` 是视频日志，不是输入格式。**BPS 补丁**、**WAV/AVI 录制**、**HuC1 IR**、**GBA SWI 0x19 `SoundBias`**、GB 逐点像素 FIFO、CGB 提前 OAM-STAT 边沿与更广的 SGB 命令覆盖领先于 mGBA。回退与 mGBA 持平。
- 已核对对齐：全部 GB mapper 家族与 26/144/46 卡带头 CRC/配色表；GBA 104 行 override 表；e-Reader 的 8 种原始大小；IPS/UPS（另加 BPS）补丁；原始存档；CPU/总线/DMA/定时器/IRQ/PPU 功能集与音频稳态（45 例 GBA 探针）；SPS/GSV 交换。双方都不支持 XPS。

## 验证与证据

- 测试：`test-core` **263/263**；汇总 **434/434** = 424 主测试 + 2 suite + 8 CLI 选项（Debug 与 ReleaseFast 均通过；由最新直接二进制实测）。GBA Suite r94 **6,990/6,998**（Misc 5/12）；快照 **v20**。命令与格式细节见 [verification.zh-CN.md](verification.zh-CN.md)。
- 证据：对照 mGBA `bd00240` 的源码比较，见 `.zig-cache/parity-audit/{gba,gb,host,format}.md`；当前行为核对自 `src/gba/{save,rtc}.zig`、`src/core.zig`、`src/features/{config,cheat_files}.zig`、`src/debugger/{gdb,gdb_server}.zig`、`src/script/{host.zig,storage.lua}`。硬件影响由源码推断；SPS/GSV 与 HuC3/TAMA5 的硬件互操作未验证。
