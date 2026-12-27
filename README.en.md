# MirrorBridge · USB KVM for macOS, Windows and Linux

**View and control another computer in a window with an HDMI capture card and a CH9329 USB HID cable.**

Move the pointer into the preview to control the other computer. Move it out or press **Esc** to return to your own desktop. Video and input travel over local cables, so the two machines do not need a network connection.

[简体中文](README.md) · [Cross-platform guide in Chinese](Multi/README.md) · [Native Mac guide in Chinese](Docs/macOS.md)

[![MirrorBridge demo showing the pointer entering the preview, text appearing in a note on the simulated desktop and control returning to the local computer.](Docs/assets/demo-zh.gif)](https://www.bilibili.com/video/BV1Hw2VzGEqt/)

**Simulated desktop** · Click **允许控制** (Enable control), then move into the preview. Move out or press **Esc** to release.

[Watch the 26-second demo on Bilibili (Chinese)](https://www.bilibili.com/video/BV1Hw2VzGEqt/) · [Full HD cover](Docs/assets/cover-zh.png)

## Hardware

Each setup connects one controller to one target. Basic hardware control works without installing software on the target.

| Device | Connection |
| --- | --- |
| UVC HDMI capture card | Target HDMI output → capture card → controller USB port |
| CH343 + CH9329F USB keyboard and mouse cable | CH343 serial end → controller, CH9329F HID end → target |

A standard USB data cable cannot emulate a keyboard and mouse. Set the serial speed to match your cable. The test unit uses **57600 bps**.

![Video travels from the target computer through an HDMI capture card to the controller. Keyboard and mouse input travels in the opposite direction over a CH343 and CH9329 USB HID cable.](Docs/assets/connection-en.png)

## Choose a build

| Version | Use it for | Status |
| --- | --- | --- |
| Cross-platform preview 0.1.0 | Run either role on macOS, Windows or Linux | Startup and device enumeration tested on Apple silicon. Windows and Linux packages have passed static checks only. |
| Native Mac controller 1.8.1 | macOS 14 or later, with OCR, capture format controls and keyboard shortcuts | Tested with a Windows target. Build from the repository root with `./build.sh`. |
| Optional Windows helper 1.0.4 | Position the pointer on the HJW2131 capture display | Build with [Windows/build.cmd](Windows/build.cmd). The cross-platform helper also supports manual display selection. |

The interface is currently in Chinese. On a Linux target, hardware keyboard and mouse control works independently of the helper. The optional display-specific pointer helper requires X11, XTest, RandR 1.5 and systemd-logind. It is unavailable on Wayland.

## Run the cross-platform preview

If a prebuilt archive for your platform is available under **Releases**, extract it and launch the Mac app, `Start.cmd` on Windows or `./start.sh` on Linux. To run from source, use Python 3.11–3.13 and start in the repository root.

**macOS and Linux**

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

## Connect

1. Connect both cables and select **主控端** (Controller). Close any other program using the serial port.
2. Select the capture card, WCH serial port and baud rate. For a single or mirrored display, choose **硬件 · 绝对定位** (Hardware absolute mode). Click **连接设备** (Connect).
3. Check the target in the preview, then click **允许控制** (Enable control). Move into the video to take control. Press **Esc** to release.

**Seeing the second display while the pointer moves on the first?** On the target, choose **被控助手** (Target helper), select the display connected to the capture card and click **启动助手** (Start helper). Disconnect the controller, choose **助手 · 指定屏幕** (Helper with selected display), then reconnect. The helper checks pointer placement over the cable's custom USB HID interface. Keyboard input still goes through the hardware.

macOS requires camera permission on the controller and Accessibility permission for the optional pointer helper. On Linux, the current desktop user needs access to the relevant video, serial or hidraw device. A sleeping computer or a disabled HDMI output cannot provide a live preview.
