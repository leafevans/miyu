# Miyu

[English](README.md) · 简体中文

用 Zig 0.17.1 编写的 GB、GBC、GBA 模拟器核心。可从命令行运行，也可将 `miyu` 嵌入 Zig 应用。

## 快速开始

测试无需 ROM。第二条命令将你的卡带运行到第 30 帧并导出截图。

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

`miyu [options] gb|gbc|gba ROM [frames] [output.ppm]`

默认跳过启动，运行一帧。用 `--bios FILE` 加载原生固件（GB 256 B、GBC 2304 B、GBA 16 KiB），从进入卡带后开始计帧。

## 存档

用 `--save` 保留游戏内进度。启动时读档，正常退出时原子替换。每个游戏使用独立路径，导入前先备份。

```sh
zig build run -Doptimize=ReleaseFast -- --save game.sav gba game.gba 600
```

用 `--state-out` 和 `--state-in` 保存或恢复整机状态。仅加载可信的 v5 即时存档，机型、ROM 和固件必须一致。`--state-in` 不能与 `--save` 同用。

```sh
zig build run -Doptimize=ReleaseFast -- --state-out demo.state gba game.gba 10
zig build run -Doptimize=ReleaseFast -- --state-in demo.state gba game.gba 20 replay.ppm
```

## 核心接口

- `Core.init(model, rom)` 借用 ROM，使用期间必须保持其有效。建议在堆上分配 `Core`。
- `step()` 执行一条指令或一个等待步。`runFrame()` 推进至下一个标称帧边界。
- `Frame.pixels` 借用 BGR555 画面（红色在低 5 位），下一步可能改写。`rgb24(out)` 每像素输出 3 字节。
- `setKeys(mask)` 置 1 表示按下，从低位起为 A、B、Select、Start、右、左、上、下、R、L。
- `drainAudio(out)` 输出 48 kHz 双声道 `i16` 样本，建议每帧读取。命令行不播放声音。

## 运行控制

`Session.init(allocator, core, budget)` 借用核心。回退预算以字节计，0 表示关闭。用 `tick(keys)` 驱动，`paused` 暂停，`step(keys)` 单帧，`back()` 回退。`speed` 支持 0.25、0.5、1、2 和 4 倍。

`--patch FILE` 在内存中应用 IPS、UPS 或 BPS。原始卡带不变。详见[功能说明](docs/verification.zh-CN.md)。

## 兼容性

| 机型 | 已实现 | 尚未实现 |
| --- | --- | --- |
| GB / GBC | SM83、MBC1/2/3/5/30, HuC1、CGB 倍速、像素 FIFO、OAM DMA 和 HDMA | 部分总线争用和 LCD 时序边界 |
| GBA | ARM/Thumb 子集、DMA、定时器、IRQ、模式 0–5、普通和仿射精灵、窗口、马赛克、混色与亮度 | 逐点时序、精确 IRQ 时序和多数 BIOS 调用 |

[验证与格式说明](docs/verification.zh-CN.md) · [更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md)

Miyu 参考 [mGBA](https://github.com/mgba-emu/mgba)，不链接其代码，不分发 ROM 或固件。[MPL-2.0](LICENSE) · [第三方声明](THIRD_PARTY_NOTICES.md)
