# Miyu

[English](README.md) · 简体中文

用 Zig 0.17.1 编写的 GB、GBC 和 GBA 模拟器，可嵌入应用或从命令行运行。

## 快速开始

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

测试无需外部 ROM。第二条命令导出第 30 帧。默认运行一帧，跳过 BIOS 启动。

`miyu [options] gb|gbc|gba ROM [frames] [output.ppm]`

| 参数 | 用途 |
| --- | --- |
| `--bios FILE` | 从固件启动，进入卡带后开始计帧。 |
| `--patch FILE` | 在内存中应用 IPS、UPS 或 BPS 补丁。 |
| `--save FILE` | 加载游戏内存档，正常退出时原子替换。 |
| `--state-out FILE` / `--state-in FILE` | 保存或恢复可信的 v7 整机快照。 |

每份卡带使用独立存档。恢复快照需要相同的 ROM、固件和机型。`--state-in` 与 `--save` 不能同时使用。

## 嵌入应用

选择一个模块：`miyu-core` 提供硬件模拟与快照；`miyu` 保留相同接口，另含会话、回退、调试和联机。

- `Core.init(model, rom)` 借用 ROM，使用期间必须保持其有效。建议在堆上分配 `Core`。
- `step()` 执行一条指令或一个等待步。`runFrame()` 推进至下一个标称帧边界。
- `Frame.pixels` 借用 BGR555 画面（红色在低 5 位），下一步可能改写。`rgb24(out)` 每像素输出 3 字节。
- `setKeys(mask)` 置 1 表示按下，从低位起为 A、B、Select、Start、右、左、上、下、R、L。
- `drainAudio(out)` 输出 48 kHz 双声道 `i16` 样本，建议每帧读取。命令行不播放声音。

## 兼容性

| 机型 | 已实现 | 尚未实现 |
| --- | --- | --- |
| GB / GBC | SM83、MBC1/2/3/5/30、MBC1M、MMM01、MBC6、M161、HuC1、HuC3、TAMA5、MBC7、Game Boy Camera、部分非官方映射、CGB 倍速、像素 FIFO、OAM DMA 和 HDMA | 部分总线争用和 LCD 时序边界 |
| GBA | ARM/Thumb 子集、DMA、定时器、IRQ、模式 0–5、普通和仿射精灵、窗口、马赛克、混色与亮度 | 逐点时序、精确 IRQ 时序和多数 BIOS 调用 |

[验证与格式说明](docs/verification.zh-CN.md) · [更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md)

不分发 ROM 或固件。[MPL-2.0](LICENSE) · [第三方声明](THIRD_PARTY_NOTICES.md)
