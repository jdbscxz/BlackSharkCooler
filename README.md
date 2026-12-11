# BlackSharkCooler for macOS

A lightweight, native macOS SwiftUI + CoreBluetooth menu bar & desktop app for controlling the **Black Shark MagCooler 6 Pro（黑鲨冰封制冷背夹 6 Pro）** over Bluetooth Low Energy (BLE).

一款轻量的 macOS 原生控制工具，通过低功耗蓝牙（BLE）直接连接并控制 **黑鲨冰封 6 Pro** 散热器，无需官方 App。

## Features / 功能特性

- **Dual UI Mode / 独立窗口 + 菜单栏双模式**：启动即显示精致的原生 SwiftUI 仪表窗口；关闭窗口后常驻顶部菜单栏（❄️），随时点击弹出控制面板。
- **Live Telemetry / 实时状态监控**：每 2 秒自动读取冷面温度（°C）、热端温度（°C）、风扇转速（RPM）与实时功率（W）。
- **Live Charts / 实时可视化曲线**：基于原生 Swift Charts，支持 **冷面 / 热端 / 功率 / 转速** 四视图独立曲线、自适应 Y 轴缩放、近 4 分钟走势与区间极值显示。
- **Hardware Start / Pause / 一键启动与暂停制冷**：通过 BLE 硬件指令（`0x06` / `0x07`）一键暂停或恢复半导体制冷（暂停时关闭制冷片、风扇维持余热散出，蓝牙保持在线），并自动同步当前运行/暂停状态。
- **Cooling Modes / 三档散热模式**：一键切换 **超频（Overclock）** / **智享（Smart）** / **静音（Silent）**，连接后自动同步当前模式与灯效状态。
- **RGB LED Control / 灯光控制**：一键开启或关闭 RGB 灯效。
- **Auto Reconnect / 自动重连**：记住上次连接的设备，断电重插后自动回连。
- **Zero Dependencies / 零第三方依赖**：纯 Swift（SwiftUI + AppKit + CoreBluetooth），无需 Xcode 工程或额外依赖，一条命令即可编译打包。

## Requirements / 运行环境

- macOS 13.0+
- Xcode Command Line Tools (`swiftc`)
- Black Shark MagCooler 6 Pro（黑鲨冰封 6 Pro，确保已通电且未连接手机 App）

## Build & Run / 编译与运行

```bash
git clone https://github.com/jdbscxz/BlackSharkCooler.git
cd BlackSharkCooler
./build.sh
open BlackSharkCooler.app
```

首次启动时，请在系统弹窗中授予「蓝牙」权限。你可以将编译好的 `BlackSharkCooler.app` 拖入 `/Applications`（应用程序）文件夹长期使用。

## Protocol & Acknowledgments / 协议与致谢

The `F530 / F531 / F532` GATT service and `A5`-framed BLE protocol for the display-equipped Black Shark MagCooler 6 Pro were documented by:

- [romestylez/BlackSharkLib.swift](https://github.com/romestylez/BlackSharkLib.swift)
- [Spillmaker/BlackSharkLib.swift](https://github.com/Spillmaker/BlackSharkLib.swift)

## License

MIT License. See [LICENSE](LICENSE) for details.
