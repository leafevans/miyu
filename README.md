# Miyu

Zig 0.17.1 · GB / GBC / GBA · MPL-2.0

[更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md) · [第三方声明](THIRD_PARTY_NOTICES.md)

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

用法：`miyu gb|gbc|gba ROM [帧数] [输出.ppm]`。默认运行一帧，跳过 BIOS。

## 核心

`Core.init(model, rom)` 借用 ROM。建议在堆上分配 Core。`setKeys` 按位置 1 表示按下，从低位起为 A、B、Select、Start、右、左、上、下、R、L。

`step` 执行一条指令或一个等待步。`runFrame` 推进至下一标称帧边界，返回借用的 BGR555 像素（红色在低 5 位）。下一步可能修改画面。

- GB/GBC：SM83、MBC1/2/3/5、定时器、DMA、背景、窗口和精灵。未实现倍速时钟、逐像素 FIFO 和 DMA 总线争用。
- GBA：ARM/Thumb 子集、DMA、四路级联定时器、HALT、IRQ 分发和位图模式 3/4/5。按指令边界响应中断，未精确模拟延迟；缺 BIOS 系统调用、模式 0/1/2 和精灵。
- 两者均缺音频和存档持久化。

## 验证

```sh
zig build regress -Doptimize=ReleaseFast -- .zig-cache/mgba/cinema/gb/acid
zig build bench -Doptimize=ReleaseFast
```

`regress` 接受外部 Acid2 目录，先核对 ROM，再核对第 30 帧 RGB24 的 SHA-256。`bench` 使用内置程序循环写 SCX 或模式 3 显存，预热 10 帧，取 5 组各 60 帧的中位耗时。输出结构体大小，不含 ROM 或进程开销。

单元测试和整机测试不依赖外部 ROM。另用 mGBA Cinema 的 `dmg-acid2`（gb）和 `cgb-acid2`（gbc）运行 30 帧，对比各自的 `baseline_0000.png`，两张 RGB 图均无差异。

实现参考 [mGBA](https://github.com/mgba-emu/mgba)（MPL-2.0）的 CPU、内存映射、视频和调度逻辑。构建不依赖 mGBA，不分发 BIOS 或测试 ROM。许可证见 [LICENSE](LICENSE)。
