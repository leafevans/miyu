# 验证与格式说明

[Miyu](../README.zh-CN.md)

## 回归测试

在仓库根目录运行。外部回归需要本地 ROM，图像对比另需 Pillow。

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

`stability.py` 对比连续 3600 帧与第 1800 帧重启恢复的音视频摘要及最终状态。`test_battery.py` 检查原档保护。`mgba_compare.py` 需要 Pillow 和外部 libretro mGBA 核心，对照指定帧每通道 5 位颜色，不代表完整兼容率。

本地 Mooneye acceptance：66 通过、9 不支持。独立 mGBA Suite r94：6,660/6,998，排除手动视频项。即时存档 v7 与旧版不兼容，电池存档不变。

`bench` 预热 10 帧，取 5 组各 60 帧的单帧耗时中位数；GB HALT 对比只预热 1 帧。合成负载不代表游戏性能。`regress` 需要外部 dmg-acid2 和 cgb-acid2 ROM，核对 ROM 的 SHA-256，并用 mGBA Cinema 参考图校验第 30 帧 RGB24 摘要。

仿射参考点逐行更新，精灵按扫描线预算绘制，不模拟行内变化。`2d-wrap` 和 `keyirq` 严格匹配；混色用例在 5 位精度下通过，RGB24 有 1 级色差。

## 卡带与状态格式

`Core.initWithBios(model, rom, firmware)` 借用两份镜像，从复位状态返回。GB/GBC 经 FF50 退出启动映射，GBA 使用固件的 SWI 和 IRQ 向量。`Core.init` 仍跳过启动。

固件大小：GB 256 B、GBC 2304 B、GBA 16 KiB。大对象建议在堆上分配，调用 `initInto` 或 `bootInto`。

`--save` 在运行前读入存档，正常结束时原子替换。每个游戏使用独立路径，导入旧档前请备份。不传该选项不访问存档文件。GBA 自动检测 Flash 和 EEPROM，未知卡带默认 SRAM；可用 `--save-kind` 覆盖为 `none`、`sram`、`flash64`、`flash128`、`eeprom512` 或 `eeprom8k`。

普通存档为原始 RAM。MBC3 时钟和带 SIIRTC 标记的卡带分别追加 20 和 24 字节的 Miyu 时钟数据，不是即时存档。`saveSize`、`loadSave` 和 `writeSave` 由调用方提供缓冲与 Unix 秒数。Flash 和 EEPROM 暂不模拟写入忙周期。

`Core.saveState` 返回调用者拥有的缓冲，`Core.loadState` 在临时机器中校验后恢复。版本 7 按小端逐字段保存，包含有效音频队列，不嵌入 ROM 或固件。恢复需匹配机型、ROM、固件及格式版本。仅加载可信文件；BLAKE3 校验不等于来源认证。`--state-in` 不能和 `--save` 同用。

## 会话与外设

`Session.init(allocator, core, budget)` 借用核心，回退预算以字节计，0 表示关闭。`tick(keys)` 按 0.25、0.5、1、2 或 4 倍速推进；`paused` 暂停，`step(keys)` 单帧，`back()` 回退。

- `Session` 需调用 `deinit()`。`mode` 可选 `live`、`record`、`playback`。`Input.Movie` 只记录输入，请从相同初始状态回放。`input.combos` 和 `turbo_mask` 配置组合键与连发。
- `save(1..9)` 和 `restore(slot)` 管理手动槽。`autosave_interval` 按帧写入槽 0。`Slots` 提供缩略图与导入导出；持久化由宿主负责。回退预算不含序列化临时缓冲。
- `Cheats` 支持部分 GameShark、Game Genie、CodeBreaker 和 Action Replay 指令。Game Genie 需在初始化前对可写 ROM 副本调用 `patchRom`。
- `Debugger` 提供寄存器、查看内存、单步、断点、追踪与部分反汇编。`Link` 用于本地双机，`Multiplayer` 支持 2 至 4 台 GBA。
- `bus.mbc7` 支持倾斜和 EEPROM，`bus.printer.enabled` 启用打印机。GBA 可设置 `bus.gpio.solar` 或 `gyro`。Pocket Camera 通过 `bus.camera.image` 接受 128×112 灰度帧，即时转换，不访问系统摄像头。尚不支持无线适配器。

## 兼容性与限制

| 模块 | 已验证范围 | 限制 |
| --- | --- | --- |
| GB 卡带 | 合成测试覆盖 MBC1M、MMM01、MBC6、M161、HuC3、TAMA5 和部分非官方映射。可用 `--mapper` 覆盖。 | MBC6 Flash 只读，HuC3 红外和蜂鸣器未实现。 |
| e-Reader | `--card FILE` 用于 PEAJ、PSAJ、PSAE。已测试寄存器、点阵和卡片队列。 | 未用真实卡片或固件验证，不识别照片。 |
| 通信 | 本地 2–4 机、UART 字节和 JoyBus 命令。恢复时按原端口顺序恢复核心及调度状态。 | 无 Dolphin TCP、无线或逐位时序。 |
| 存档 | `--import-save FILE`、`--export-save FILE.sps` 交换 SPS/XPS/GSV 电池数据，不含 RTC 和 CPU 状态。 | GSV 校验和未知，未验证真机互操作。 |
| 作弊码 | 条件块、指针、填充、换钥和静态 ROM 补丁。 | 不支持执行钩子、所有主码或任意 I/O 写入。 |

MBC6 宿主需在 `bus.flash` 挂载 1 MiB 缓冲，CLI 自动分配。即时存档不包含外部 Flash。HuC3 和 TAMA5 分别追加 136 和 40 字节时钟数据。

## 硬件说明

GBA 支持 `Halt`、`IntrWait` 和 `VBlankIntrWait` 三个 BIOS 调用。后两者需要游戏的 IRQ 处理程序把确认标志写入 `0x03007FF8`，仅清除 IF 不会结束等待。

`Div`、`DivArm` 和 `Sqrt` 提供整数运算。`CpuSet` 按半字或字复制和填充，`CpuFastSet` 将长度向上取整到 8 个字的整数倍。传输期间每次 `step()` 推进一个批次，周期数为近似值。

HLE 包括仿射、BitUnPack、LZ77、Huffman、RLE、差分解码、RegisterRamReset、SoundBias 和 MidiKey2Freq。同步解压上限为 256 KiB，耗时为近似值。

CPU 和 DMA 共享 WAITCNT。HALT 推进到定时器或 LCD 事件，DMA 启动按 3 周期、IRQ 延迟按 7 周期建模。流水线和总线仲裁仍有近似。
