# Miyu

[English](README.md) · 简体中文

用 Zig 编写的 Game Boy、Game Boy Color 和 Game Boy Advance 模拟器核心。你可以从命令行运行指定帧数，也可以把核心嵌入自己的应用。

## 快速开始

使用 **Zig 0.17.1**。测试无需外部 ROM。将 `game.gbc` 换成自己的 ROM，即可导出第 30 帧。

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

`miyu [--bios FILE] [--state-in FILE] [--state-out FILE] [--save FILE] [--save-kind TYPE] gb|gbc|gba ROM [frames] [output.ppm]` · 默认运行一帧，跳过 BIOS 启动。

## 原生启动

```sh
zig build run -Doptimize=ReleaseFast -- --bios .zig-cache/bios/gba_bios.bin gba game.gba 30 frame.ppm
```

可选的 `--bios` 载入本地固件：GB 256 字节、GBC 2304 字节、GBA 16384 字节。MD5 只用于识别已知版本，同尺寸的其他镜像标为 `custom`。CLI 从复位开始，等待卡带入口后才推进指定帧数。启动上限为约 10 秒模拟时间，失败报告 PC 和周期，不回退到 HLE。

`Core.initWithBios(model, rom, firmware)` 借用两份镜像，从复位状态返回。GB/GBC 经 FF50 退出启动映射，GBA 使用固件的 SWI 和 IRQ 向量。`Core.init` 仍跳过启动。

## 兼容性

项目处于早期开发阶段。命令行可读写电池存档，音频通过核心 API 输出，不直接驱动音频设备。

### 存档与音频

```sh
zig build run -Doptimize=ReleaseFast -- --save game.sav gba game.gba 600
python tools/test_save.py
```

`--save` 在运行前读入存档，正常结束时原子替换。每个游戏使用独立路径，导入旧档前请备份。不传该选项不访问存档文件。GBA 自动检测 Flash 和 EEPROM，未知卡带默认 SRAM；可用 `--save-kind` 覆盖为 `none`、`sram`、`flash64`、`flash128`、`eeprom512` 或 `eeprom8k`。

普通存档为原始 RAM。MBC3 时钟和带 SIIRTC 标记的卡带分别追加 20 和 24 字节的 Miyu 时钟数据，不是即时存档。`saveSize`、`loadSave` 和 `writeSave` 由调用方提供缓冲与 Unix 秒数。Flash 和 EEPROM 暂不模拟写入忙周期。

`Core.drainAudio` 输出 48 kHz 双声道 i16，缓冲最多 4096 帧。支持高通滤波、GBA 波形双银行和 PWM 幅度量化，未模拟独立 PWM 采样时钟。

| 机型 | 已实现 | 尚未实现 |
| --- | --- | --- |
| GB / GBC | SM83、MBC1/2/3/5/30, HuC1、CGB 倍速、像素 FIFO、OAM DMA 和 HDMA | 部分总线争用和 LCD 时序边界 |
| GBA | ARM/Thumb 子集、DMA、定时器、IRQ、模式 0–5、普通和仿射精灵、窗口、马赛克、混色与亮度 | 逐点时序、精确 IRQ 时序和多数 BIOS 调用 |

GBA 支持 `Halt`、`IntrWait` 和 `VBlankIntrWait` 三个 BIOS 调用。后两者需要游戏的 IRQ 处理程序把确认标志写入 `0x03007FF8`，仅清除 IF 不会结束等待。

`Div`、`DivArm` 和 `Sqrt` 提供整数运算。`CpuSet` 按半字或字复制和填充，`CpuFastSet` 将长度向上取整到 8 个字的整数倍。传输期间每次 `step()` 推进一个批次，周期数为近似值。

HLE 包括仿射、BitUnPack、LZ77、Huffman、RLE、差分解码、RegisterRamReset、SoundBias 和 MidiKey2Freq。同步解压上限为 256 KiB，耗时为近似值。

ARM 核心支持 ARM7TDMI 七种模式的寄存器分组、访问用户寄存器的 `LDM`/`STM`，以及通过包含 PC 的 `LDM` 从异常返回。部分异常的触发机制尚未实现。

CPU 和 DMA 共享 WAITCNT。HALT 推进到定时器或 LCD 事件，DMA 启动按 3 周期、IRQ 延迟按 7 周期建模。流水线和总线仲裁仍有近似。

## 核心接口

- `Core.init(model, rom)` 借用 ROM，使用期间必须保持其有效。建议在堆上分配 `Core`。
- `step()` 执行一条指令或一个等待步。`runFrame()` 推进至下一个标称帧边界。
- `Frame.pixels` 借用 BGR555 画面（红色在低 5 位），下一步可能改写。`rgb24(out)` 每像素输出 3 字节。
- `setKeys(mask)` 置 1 表示按下，从低位起为 A、B、Select、Start、右、左、上、下、R、L。

## 即时存档与重放

```sh
zig build run -Doptimize=ReleaseFast -- --state-out demo.state gba game.gba 10
zig build run -Doptimize=ReleaseFast -- --state-in demo.state gba game.gba 20 replay.ppm
```

`Core.saveState` 返回调用者拥有的缓冲，`Core.loadState` 在临时机器中校验后恢复。版本 3 按小端逐字段保存，包含有效音频队列，不嵌入 ROM 或固件。恢复需匹配机型、ROM、固件及格式版本。仅加载可信文件；BLAKE3 校验不等于来源认证。`--state-in` 不能和 `--save` 同用。

## 验证

```sh
python tools/suite.py .zig-cache/mgba/cinema/gb/blargg/cpu_instrs --output report.json
python tools/stability.py
python tools/compatibility.py --frames 3600 game.gba
python tools/test_battery.py
python tools/mgba_compare.py --core /path/to/mgba_libretro.dll
```

`stability.py` 对比连续 3600 帧与第 1800 帧重启恢复的音视频摘要及最终状态。`test_battery.py` 检查原档保护。`mgba_compare.py` 需要 Pillow 和外部 libretro mGBA 核心，对照指定帧每通道 5 位颜色，不代表完整兼容率。

本地 Mooneye acceptance：66 通过、9 不支持。独立 mGBA Suite r94：6,318/6,998，排除手动视频项。即时存档 v3 与旧版不兼容，电池存档不变。

```sh
zig build bench -Doptimize=ReleaseFast
zig build regress -Doptimize=ReleaseFast -- .zig-cache/mgba/cinema/gb/acid
```

`bench` 预热 10 帧，取 5 组各 60 帧的单帧耗时中位数。合成负载不代表游戏性能。`regress` 需要外部 dmg-acid2 和 cgb-acid2 ROM，核对 ROM 的 SHA-256，并用 mGBA Cinema 参考图校验第 30 帧 RGB24 摘要。

### GBA 逐帧对比

可选工具需要 Python 和 Pillow。它读取外部 Cinema 的 `.gba`、按键序列和 PNG 基准，报告每个用例首次出现差异的帧、坐标、颜色和像素数。默认严格比较 RGB24；`--bgr555` 只比较每通道高 5 位。

```sh
zig build -Doptimize=ReleaseFast
python tools/cinema.py .zig-cache/mgba/cinema/gba --bgr555
```

仿射参考点逐行更新，精灵按扫描线预算绘制，不模拟行内变化。`2d-wrap` 和 `keyirq` 严格匹配；混色用例在 5 位精度下通过，RGB24 有 1 级色差。

Miyu 参考 [mGBA](https://github.com/mgba-emu/mgba)，构建不依赖它，也不分发 BIOS 或 ROM。

[更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md) · [第三方声明](THIRD_PARTY_NOTICES.md) · [MPL-2.0](LICENSE)
