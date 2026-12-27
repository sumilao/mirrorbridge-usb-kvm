# 镜桥 KVM 多端版 0.1.0

在接采集卡的电脑选 **主控端**，在另一台电脑按需启动 **被控助手**。两端可以使用不同的操作系统。每套采集卡和键鼠线一次连接一对电脑。软件不依赖网络，也不提供局域网发现或广播控制。

## 系统和入口

| 系统 | 启动方式 | 主控 | 可选被控助手 |
| --- | --- | --- | --- |
| macOS 13 及以上，Apple 芯片 | 打开「镜桥 KVM 多端版.app」 | Qt 视频采集与 WCH 串口 | Quartz，需用户授权辅助功能 |
| Windows 10 / 11 x64 | 解压后双击 Start.cmd 或 Assistant.cmd | Qt 视频采集与 COM 口 | Win32 本机已解锁的交互桌面 |
| Linux x86_64 桌面，glibc 2.28 或更新 | 解压后在目录内执行 `./start.sh` 或 `./assistant.sh` | X11 或 Wayland 窗口内转发 | 本机 X11、XTest、RandR 1.5 和 systemd-logind |

三个包都包含 Python 和 Qt，无需预装 Python。Linux 还需发行版提供正常的桌面运行库和设备访问权限。Wayland 被控机可直接使用硬件鼠标和键盘，本版的指定屏幕助手仅适配 X11。镜桥不会切换桌面会话、安装驱动、修改系统权限或写入芯片。

## 第一次连接

1. 将被控机的视频输出接到采集卡 HDMI 输入。把采集卡 USB 端和 CH343 小头接到主控机。把标有键盘鼠标的 CH9329F 大头接到被控机。
2. 先退出占用同一串口的旧主控。只用硬件模式时被控机无需打开任何程序。需要指定扩展屏时，在被控机打开“被控助手”，选择输出到 HDMI 的屏幕和 CH9329 设备，点“启动助手”。可最小化，关闭会停止助手。一个设备同时只运行一份助手。
3. 在主控端选 **USB3 Video**、需要的采集格式、WCH 串口及波特率。本项目测试线缆使用 **57600 bps**，其他线缆以实际配置为准。选择“仅预览”不占串口。点“连接设备”，确认预览来自目标电脑。
4. 单屏或镜像可用“硬件 · 绝对定位”。扩展屏建议选“助手 · 指定屏幕”。不使用助手时也可选“硬件 · 相对移动”并调速度，目标系统的鼠标加速会影响位置。更换模式、视频源或格式前先断开。
5. 点 **允许控制**，把鼠标移入有效画面即可接管。关闭自动接管时，第一次单击只接管。助手模式会先确认落点，在此之前忽略点击和键盘。控制时隐藏主控光标，按 **Esc** 或移出画面即可释放。按 Esc 后须移出再移入，或重新单击画面。点“暂停控制”可保持预览。
6. 切换主控与被控助手会停止原角色。视频停流、指针被限制、助手失去应答时停止转发。排除原因后再允许控制。助手不会自动切回硬件模式。停止助手只停止软件定位，硬件键盘与鼠标接口仍属于被控机。

## 平台差异

- **macOS** 首次连接视频源需要相机权限。作为被控助手时，需在“系统设置 → 隐私与安全性 → 辅助功能”中允许本程序控制指针。见 [Apple 的无障碍应用权限说明](https://support.apple.com/zh-cn/guide/mac-help/mh43185/mac)。每个应用分别授权。安装包使用本地签名，未做 Apple 公证。
- **Windows** 主控需要系统识别 WCH 串口，设备管理器中应出现 COM 设备。原 Windows 助手 1.0.4 仍可搭配新版主控使用，原助手限定 HJW2131 采集屏。多端版可手动选屏。锁屏、安全桌面、远程桌面会话及部分提权窗口不可用。
- **Linux** 主控需要可访问 V4L2 视频设备和 CH343 串口。助手使用 CH9329 的自定义 hidraw 接口，要求当前用户有相应读写权限。不要用 root 身份启动桌面程序。若提示无法载入 xcb，请参阅 [Qt 的 Linux 桌面依赖](https://doc.qt.io/qt-6/linux-requirements.html)，核对 libxcb-cursor0、libxkbcommon-x11、OpenGL 等组件。X11 锁屏检测依赖 [logind 的会话状态](https://www.freedesktop.org/software/systemd/man/latest/org.freedesktop.login1.html) 和屏保状态，非标准锁屏程序可能不报告。离开电脑前请主动停止助手。
- **所有系统** 键盘使用 USB HID 物理键位，输入法和字体由被控机处理。系统保留的快捷键可能由主控系统捕获。勾选互换 Ctrl 与 Command / Win 可以调整常用组合键。助手只处理指针，切换目标窗口仍取决于被控机的实际焦点。镜像、重叠或布局变化可能导致助手拒绝定位。被控电脑休眠、停供 USB 或关闭 HDMI 输出时，软件无法维持连接。
- **视频格式** 使用 [Qt Camera](https://doc.qt.io/qtforpython-6/PySide6/QtMultimedia/QCamera.html) 报告的格式，帧率范围代表设备声明的区间。底栏为实收帧率。多端预览版暂未移植原 Mac 版的 OCR、边缘视觉校准、独立指定区间内的某一帧率和特殊按键菜单。
- **协议** 主控识别 WCH VID 1A86，PID 7523、55D3、55D4 或 5523。助手仅识别 CH9329 的 1A86:E129 自定义接口 03 或相应厂商用途页。JQ v1 帧兼容原 Mac 主控的“使用 Windows 助手”选项，该旧选项也可以连接多端助手。

## 验证范围

此版本已在 Apple 芯片 Mac 上完成打包启动自检、只读枚举采集卡、串口和显示器。离线测试覆盖三端键位、拖动、滚轮、坐标换算、按键后继续移动、超时、切换角色、视频停流以及设备变更。另用原 Swift 和 C# 代码验证了 8,192 条移动报文。Windows 与 Linux 包只完成静态检查，尚未在对应桌面实机启动。未验证所有系统配对或真实视频和键鼠全链路。

Windows 可用 Diagnostics.cmd，Linux 可用 `./start.sh --check`，macOS 可在程序目录执行 `"./镜桥 KVM 多端版.app/Contents/MacOS/JingQiaoMulti" --check`。诊断只枚举设备，不打开视频流、不发送键鼠。

## 开发和测试

源码运行建议使用 Python 3.11 至 3.13，独立虚拟环境。进入 Multi 目录后执行以下命令。Windows 使用虚拟环境的 Scripts 目录激活。

```sh
python3 -m venv .venv
. .venv/bin/activate
python -m pip install -r requirements.txt
python main.py
python -B -m unittest discover -s tests
```

在 Mac 项目根目录运行 `./test-helper.sh` 后，执行 `python3 Multi/tests/native_peer.py` 可重做原生协议对照。

打包前请从仓库根目录运行脚本，使用与目标平台匹配的架构。源码开发不需要打包。

- Windows x64 打包使用 `Multi/package_windows.py` 和 `pefile`。脚本中的 `ARCHIVES` 列出了要预先放到 `.build/win-multi/` 的官方嵌入式运行包与 PyPI wheel 文件及校验值。
- macOS 打包使用 `Multi/package_mac.sh` 和 `PyInstaller`，构建配置见 `Multi/JingQiao.spec`。
- Linux x64 打包使用 `Multi/package_linux.py` 和 `pyelftools`。

分发前请核对许可文件。Mac 与 Linux 脚本会读取 Windows 打包时生成的 `.build/portable-win/license-cache/`，首次独立打包需另行备齐该目录下的许可文本。发布包保留动态库及原组件许可，Qt for Python 6.8.3 源码见 [Qt 源码归档](https://download.qt.io/archive/qt/6.8/6.8.3/submodules/) 和 [PySide 源码](https://code.qt.io/cgit/pyside/pyside-setup.git/tree/?h=v6.8.3)。Linux 运行环境来自 [python-build-standalone](https://github.com/astral-sh/python-build-standalone)，多媒体后端使用 Qt 随附的 [FFmpeg](https://ffmpeg.org/releases/) 动态库。
