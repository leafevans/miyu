# Miyu

[English](README.md) · 简体中文

用 Zig 0.17.1 编写的 GB、GBC 和 GBA 模拟器，可嵌入应用或从命令行运行。

## 快速开始

```sh
zig build test
zig build run -Doptimize=ReleaseFast -- gbc game.gbc 30 frame.ppm
```

测试无需外部 ROM。第二条命令导出第 30 帧。默认运行一帧，跳过 BIOS 启动。

`miyu [options] gb|gbc|gbc_auto|sgb|gba ROM [frames] [output.ppm]`

`gb` 使用 DMG 硬件；`gbc` 即使卡带头为 DMG-only 也强制 CGB 模式；`gbc_auto` 按卡带头在 CGB 与 DMG 兼容模式间选择；`sgb` 为带 Super Game Boy ICD2 的 DMG 硬件（SGB 调色板/属性/边框与 256×224 画面）；`gba` 使用 Game Boy Advance。

| 参数 | 用途 |
| --- | --- |
| `--bios FILE` | 从固件启动，进入卡带后开始计帧。 |
| `--patch FILE` | 在内存中应用 IPS、UPS 或 BPS 补丁。 |
| `--save FILE` | 加载游戏内存档，正常退出时原子替换。 |
| `--state-out FILE` / `--state-in FILE` | 保存或恢复可信的 v13 整机快照。 |
| `--rtc-time UNIX` | 设置宿主墙钟，用于 GBA RTC 初始化与存档快进。 |
| `--tilt X,Y` | 注入 GBA 倾斜传感器原始读数（12 位，中心约 `0x3a0`）。 |
| `--gyro RATE` | 注入 GBA 陀螺仪角速度计数。 |
| `--solar LEVEL` | 注入 GBA 光传感器等级：`0` 最亮，`255` 最暗。 |

每份卡带使用独立存档。恢复快照需要相同的 ROM、固件和机型。`--state-in` 与 `--save` 不能同时使用。

## 嵌入应用

选择一个模块：`miyu-core` 提供硬件模拟与快照；`miyu` 保留相同接口，另含会话、回退、调试和联机。

- `Core.init(model, rom)` 借用 ROM，使用期间必须保持其有效。建议在堆上分配 `Core`。
- `step()` 执行一条指令或一个等待步。`runFrame()` 推进至下一个标称帧边界。
- `Frame.pixels` 借用 BGR555 画面（红色在低 5 位），下一步可能改写。`rgb24(out)` 每像素输出 3 字节。GB/GBC 为 160×144，GBA 为 240×160；`.sgb` 为 256×224，160×144 的 Game Boy 窗口居中于 (48, 40) 的边框中。
- `setKeys(mask)` 置 1 表示按下，从低位起为 A、B、Select、Start、右、左、上、下、R、L。
- `drainAudio(out)` 输出 48 kHz 双声道 `i16` 样本，建议每帧读取。命令行不播放声音。
- `setTilt(x, y)`、`setGyro(rate)`、`setSolar(level)` 注入 GBA 卡带传感器实时读数；`rumble()` 返回 GBA 或 GB 当前震动电机状态。`setRtcTime(unix)` 设置 GBA RTC；`writeSave(out, now)` 与 `loadSave(data, now)` 接收宿主时钟，用于存档持久化和离线快进。

## 兼容性

| 机型 | 已实现 | 尚未实现 |
| --- | --- | --- |
| GB / GBC / SGB | SM83、MBC1/2/3/5/30、MBC1M、MMM01、MBC6、M161、HuC1、HuC3、TAMA5、MBC7、Game Boy Camera、部分非官方映射、CGB 倍速、CGB 硬件运行 DMG 兼容模式、像素 FIFO、OAM/HDMA、VBlank STAT 边界、MBC3 RTC；Super Game Boy ICD2（JOYP 包协议、MLT_REQ、PAL/ATTR/MASK、CHR/PCT/ATTR 传输、256×224 默认边框、SOUND/SOU_TRN 命令状态） | SGB2；SNES S-APU 实际发声（已记录 SOUND/SOU_TRN 状态与包络，但未混入 PCM）；少量总线争用和 LCD/APU 时序边界 |
| GBA | ARM7TDMI/Thumb、WAITCNT 时序、DMA（含 DMA3 视频捕获与接管后的 open-bus 读回）、定时器、IRQ、HLE BIOS 与真实 BIOS 启动、与 mGBA 对齐的 PSG/Direct Sound 音频（单极混音、FIFO 环形缓冲、SOUNDBIAS）、EEPROM 512 B/8 KiB 自动识别、模式 0–5、普通与仿射精灵、窗口、马赛克、混色、亮度、GREENSWAP、标题 override 及带宿主接口的倾斜/震动/光/陀螺仪设备 | 行中光栅效果、部分 HBlank 标志/SIO/Misc 时序边界、固定 48 kHz / SOUNDBIAS 过渡近似、无线与 Battle Chip Gate |

[验证与格式说明](docs/verification.zh-CN.md) · [性能锚点](docs/performance.md) · [更新日志](CHANGELOG.md) · [贡献指南](CONTRIBUTING.md)

不分发 ROM 或固件。[MPL-2.0](LICENSE) · [第三方声明](THIRD_PARTY_NOTICES.md)
