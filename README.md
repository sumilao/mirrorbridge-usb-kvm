# MirrorBridge · 镜桥 KVM

**跨平台 USB KVM 控制台 · HDMI 画面采集与 USB 键鼠控制**

一套键鼠，两台电脑，无需联网。

Cross-platform USB KVM console for macOS, Windows and Linux. Control another computer through HDMI capture and USB HID.

镜桥通过 **HDMI 采集卡** 显示另一台电脑的桌面，通过 **CH9329 键鼠线** 发送操作。鼠标移入画面就能接管，移出或按 **Esc** 回到本机。

[English](README.en.md) · [多端版指南](Multi/README.md) · [Mac 原生版手册](Docs/macOS.md) · [采集卡实测](Docs/采集卡实测.md)

[![镜桥 KVM 操作演示。鼠标移入预览窗口，在模拟桌面的便笺中输入文字，再返回本机。](Docs/assets/demo-zh.gif)](https://www.bilibili.com/video/BV1Hw2VzGEqt/)

**模拟桌面演示** · 点「允许控制」后，移入画面接管，移出或按 **Esc** 释放。

[在 B 站观看 26 秒完整演示](https://www.bilibili.com/video/BV1Hw2VzGEqt/) · [查看高清封面（1920 × 1080）](Docs/assets/cover-zh.png)

## 需要准备什么

两台电脑之间**无需联网**。基础控制也无需在被控电脑安装软件。每套硬件一次连接一对电脑。

| 硬件 | 接法 | 用途 |
| --- | --- | --- |
| HDMI 转 USB 采集卡，支持 UVC | 被控电脑 HDMI 输出 → 采集卡 → 主控电脑 USB | 把画面送回主控窗口 |
| CH343 + CH9329F 双 USB 键鼠线 | CH343 串口端接主控电脑，CH9329F 键鼠端接被控电脑 | 让被控电脑把操作识别为 USB 键盘和鼠标输入 |

普通 USB 数据线没有键鼠转换功能。测试线的波特率是 **57600**，其他线材请按实际配置选择。

![接线示意图。被控电脑的画面经 HDMI 采集卡传回主控电脑，键鼠输入经 CH343 和 CH9329 键鼠线送到被控电脑。](Docs/assets/connection.png)

## 选哪个版本

| 版本 | 适用场景 | 如何开始 |
| --- | --- | --- |
| **多端预览版 0.1.0** | macOS、Windows、Linux 可选主控或被控助手，支持跨系统配对 | [启动与源码运行](Multi/README.md) |
| **Mac 原生版 1.8.1** | macOS 14 及以上主控，支持采集格式切换、画面文字识别、特殊按键和副屏边缘保护 | [构建与操作](Docs/macOS.md) |
| **Windows 助手 1.0.4** | 搭配 HJW2131 采集屏，解决扩展桌面下鼠标落在另一块屏幕的问题 | 在 Windows 运行 [build.cmd](Windows/build.cmd) 编译 |

多端版已在 Apple 芯片 Mac 上完成启动和设备枚举。Windows 与 Linux 包已通过静态检查，尚待实机联调。Linux 被控机使用 Wayland 时可用硬件键鼠，指定屏幕定位需要 X11。

## 第一次连接

如果仓库的 **Releases** 中有适合你系统的多端版安装包，解压后按[平台说明](Multi/README.md)启动。也可以按下文从源码运行。

1. 按图接好两条线。打开多端版，选择 **主控端**。同一个串口一次只让一个程序使用。
2. 选择采集卡、WCH 串口和波特率。单屏或镜像桌面先选 **硬件 · 绝对定位**，再点 **连接设备**。
3. 确认预览是你要操作的电脑，点 **允许控制**。把鼠标移入画面开始操作，按 **Esc** 释放。

**画面在副屏，鼠标却在主屏？** 在被控电脑打开 **被控助手**，选中输出到采集卡的屏幕并启动。主控端断开后改选 **助手 · 指定屏幕**，重新连接。助手通过原来的 USB 线确认鼠标落点，键盘仍走硬件通道。

## 从源码运行多端版

建议使用 Python 3.11 至 3.13。在仓库根目录选择对应系统的命令。

**macOS / Linux**

```sh
cd Multi
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
.venv/bin/python main.py
```

**Windows PowerShell**

```powershell
Set-Location Multi
py -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
.\.venv\Scripts\python.exe main.py
```

## 进一步了解

- [多端版的权限、平台差异和测试说明](Multi/README.md)
- [USB3 Video 采集卡的实收帧率与推荐设置](Docs/采集卡实测.md)
- [副屏定位的实现与实测](Docs/副屏鼠标交接设计.md)
- [与 Openterface、PiKVM、JetKVM 等方案的比较](Docs/KVM方案对照与改进.md)
