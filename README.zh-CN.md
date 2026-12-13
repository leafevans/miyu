# Miyu

[English](README.md) · 简体中文

用 Zig 编写的 Game Boy、Game Boy Color 和 Game Boy Advance 模拟器核心。你可以从命令行运行指定帧数，也可以把核心嵌入自己的应用。

## 快速开始

使用 **Zig 0.17.1**。测试无需外部 ROM。将 `game.gbc` 换成自己的 ROM，即可导出第 30 帧。

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

`miyu [--bios FILE] gb|gbc|gba ROM [frames] [output.ppm]` · 默认运行一帧，跳过 BIOS 启动。

## 原生启动

```sh
zig build run -Doptimize=ReleaseFast -- --bios .zig-cache/bios/gba_bios.bin gba game.gba 30 frame.ppm
```

可选的 `--bios` 载入本地固件：GB 256 字节、GBC 2304 字节、GBA 16384 字节。MD5 只用于识别已知版本，同尺寸的其他镜像标为 `custom`。CLI 从复位开始，等待卡带入口后才推进指定帧数。启动上限为约 10 秒模拟时间，失败报告 PC 和周期，不回退到 HLE。

`Core.initWithBios(model, rom, firmware)` 借用两份镜像，从复位状态返回。GB/GBC 经 FF50 退出启动映射，GBA 使用固件的 SWI 和 IRQ 向量。`Core.init` 仍跳过启动。

## 兼容性

项目处于早期开发阶段，暂不支持音频和存档持久化。

| 机型 | 已实现 | 尚未实现 |
| --- | --- | --- |
| GB / GBC | SM83、MBC1/2/3/5、定时器、DMA、背景、窗口和精灵 | 倍速、逐像素 FIFO、DMA 总线争用 |
| GBA | ARM/Thumb 子集、DMA、定时器、IRQ、模式 0–5、普通和仿射精灵、窗口、马赛克、混色与亮度 | 逐点时序、精确 IRQ 时序和多数 BIOS 调用 |

GBA 支持 `Halt`、`IntrWait` 和 `VBlankIntrWait` 三个 BIOS 调用。后两者需要游戏的 IRQ 处理程序把确认标志写入 `0x03007FF8`，仅清除 IF 不会结束等待。

`Div`、`DivArm` 和 `Sqrt` 提供整数运算。`CpuSet` 按半字或字复制和填充，`CpuFastSet` 将长度向上取整到 8 个字的整数倍。传输期间每次 `step()` 推进一个批次，周期数为近似值。

ARM 核心支持 ARM7TDMI 七种模式的寄存器分组、访问用户寄存器的 `LDM`/`STM`，以及通过包含 PC 的 `LDM` 从异常返回。部分异常的触发机制尚未实现。

CPU 与 DMA 访存共用 WAITCNT。DMA 暂停 CPU 并清空 ROM 预取，每传输一个半字或字就重新仲裁优先级。定时器和视频继续运行。启动延迟固定为两个周期，总线争用和流水线重填仍为近似模拟。已预留 FIFO 请求接口，暂不输出音频。

## 核心接口

- `Core.init(model, rom)` 借用 ROM，使用期间必须保持其有效。建议在堆上分配 `Core`。
- `step()` 执行一条指令或一个等待步。`runFrame()` 推进至下一个标称帧边界。
- `Frame.pixels` 借用 BGR555 画面（红色在低 5 位），下一步可能改写。`rgb24(out)` 每像素输出 3 字节。
- `setKeys(mask)` 置 1 表示按下，从低位起为 A、B、Select、Start、右、左、上、下、R、L。

## 验证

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

扫描线渲染不模拟行内寄存器变化。当前 `2d-wrap` 通过，`disabled-bg-semitrans-blend` 在 5 位精度下通过，严格 RGB24 有 1 级色差。`keyirq` 的组合键检测仍有差异。

Miyu 参考 [mGBA](https://github.com/mgba-emu/mgba)，构建不依赖它，也不分发 BIOS 或 ROM。

[更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md) · [第三方声明](THIRD_PARTY_NOTICES.md) · [MPL-2.0](LICENSE)
