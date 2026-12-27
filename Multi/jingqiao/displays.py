"""Local, explicitly selected display. No global keyboard hooks or key events.

Only list_displays() uses the caller's desktop connection. Backend construction
does not import a platform binding or touch the desktop until worker refresh().
"""

import ctypes as c
import os
import re
import sys
import time
from contextlib import contextmanager
from dataclasses import dataclass


class DisplayError(Exception):
    def __init__(self, code: int, message: str):
        self.code = code
        super().__init__(message)


@contextmanager
def _errors(code, message):
    try:
        yield
    except DisplayError:
        raise
    except Exception as exc:
        raise DisplayError(code, f"{message} · {exc}") from exc


@dataclass(frozen=True)
class _Screen:
    ident: str
    name: str
    left: int
    top: int
    width: int
    height: int
    # Includes orientation, scale and physical identity where available.
    signature: tuple = ()
    mirrored: bool = False

    def label(self):
        text = f"{self.name} · {self.width} × {self.height} · ({self.left}, {self.top})"
        return text + (" · 镜像" if self.mirrored else "")

    def point(self, x, y):
        if not (0 <= x <= 4095 and 0 <= y <= 4095):
            raise DisplayError(9, "指针坐标超出范围")
        return (self.left + (x * (self.width - 1) + 2047) // 4095,
                self.top + (y * (self.height - 1) + 2047) // 4095)

    def overlaps(self, other):
        return (self.left < other.left + other.width and other.left < self.left + self.width
                and self.top < other.top + other.height and other.top < self.top + self.height)


def _driver():
    with _errors(6, "无法连接本机桌面，请检查依赖和桌面会话"):
        if sys.platform == "darwin":
            return _Quartz()
        if sys.platform == "win32":
            return _Windows()
        if sys.platform.startswith("linux"):
            return _X11()
        raise DisplayError(6, "此平台不支持助手定位，请使用硬件模式")


def list_displays() -> list[tuple[str, str]]:
    driver = _driver()
    with _errors(9, "无法枚举屏幕"):
        try:
            return [(screen.label(), screen.ident) for screen in driver.screens()]
        finally:
            driver.close()


def make_backend(display_id: str):
    return _Backend(display_id)


_BUTTONS = (1, 2, 4)  # protocol order: left, right, middle


class _Backend:
    def __init__(self, display_id):
        self._id = display_id
        self._driver = None
        self._layout = None
        self._held = 0
        self._pending_release = False
        self._closed = False

    def _desktop(self):
        if self._closed:
            raise DisplayError(6, "指针助手已关闭")
        if self._driver is None:
            self._driver = _driver()
        with _errors(6, "无法确认本机桌面已解锁"):
            self._driver.check_desktop()

    def _screen(self):
        self._desktop()
        if self._pending_release:
            self.release()
        with _errors(9, "无法确认屏幕布局"):
            layout = tuple(sorted(self._driver.screens(), key=lambda s: s.ident))
            matches = [s for s in layout if s.ident == self._id]
            if not self._id or len(matches) != 1:
                raise DisplayError(9, "所选屏幕已断开或无法唯一识别，请重新选择")
            screen = matches[0]
            if not (0 < screen.width <= 65535 and 0 < screen.height <= 65535):
                raise DisplayError(9, "屏幕尺寸超出助手支持的范围")
            if screen.mirrored or any(s is not screen and s.overlaps(screen) for s in layout):
                raise DisplayError(9, "所选屏幕与其他屏幕重叠或镜像，请使用独立的扩展屏幕")
            if self._layout is not None and self._layout != layout:
                raise DisplayError(9, "屏幕布局已更改，请重新接管")
            self._layout = layout
            return screen

    def _stop_on_error(self):
        self._layout = None
        try:
            self.release()
        except DisplayError:
            # Never send a button-up into another user's desktop. A failed
            # release blocks further control until it can safely be retried.
            pass

    def refresh(self) -> tuple[int, int]:
        try:
            screen = self._screen()
            return screen.width, screen.height
        except DisplayError:
            self._stop_on_error()
            raise

    def _verify(self, target):
        with _errors(11, "无法读取指针位置"):
            if self._driver.position() == target:
                return
            # Window servers can publish a move asynchronously. Never replay
            # an input or accept a neighbouring pixel after a delayed read.
            time.sleep(0.002)
            if self._driver.position() != target:
                raise DisplayError(8, "指针受限或被本机程序移动")

    def _buttons(self, buttons, point):
        with _errors(10, "系统未接受鼠标按键"):
            for bit in _BUTTONS:
                if (self._held ^ buttons) & bit:
                    self._driver.button(bit, bool(buttons & bit), point)
                    self._held ^= bit

    def _check_buttons(self):
        with _errors(10, "无法确认本机鼠标状态"):
            if self._driver.buttons() & ~self._held:
                raise DisplayError(10, "本机鼠标按键已按下，请先松开")

    def apply(self, x: int, y: int, buttons: int, wheel: int) -> None:
        try:
            if (not all(type(v) is int for v in (x, y, buttons, wheel))
                    or not 0 <= buttons <= 7 or not -12 <= wheel <= 12):
                raise DisplayError(10, "鼠标数据无效")
            screen = self._screen()
            target = screen.point(x, y)
            self._check_buttons()
            with _errors(7, "无法定位指针"):
                self._driver.move(target, self._held)
            self._verify(target)
            if self._held != buttons or wheel:
                self._screen()
                self._check_buttons()
                self._verify(target)
                self._buttons(buttons, target)
                if wheel:
                    with _errors(10, "系统未接受滚轮操作"):
                        self._driver.scroll(wheel, target)
        except DisplayError:
            self._stop_on_error()
            raise

    def release(self) -> None:
        if self._held:
            self._pending_release = True
            self._desktop()
            # No warp during release, even when the selected screen vanished.
            self._buttons(0, None)
        self._pending_release = False

    def close(self) -> None:
        if not self._closed:
            try:
                self.release()
            finally:
                self._closed = True
                if self._driver is not None:
                    with _errors(6, "无法关闭桌面连接"):
                        self._driver.close()


class _Quartz:
    def __init__(self):
        import Quartz as q
        self.q = q
        self._events = {
            1: (q.kCGMouseButtonLeft, q.kCGEventLeftMouseDown, q.kCGEventLeftMouseUp,
                q.kCGEventLeftMouseDragged),
            2: (q.kCGMouseButtonRight, q.kCGEventRightMouseDown, q.kCGEventRightMouseUp,
                q.kCGEventRightMouseDragged),
            4: (q.kCGMouseButtonCenter, q.kCGEventOtherMouseDown, q.kCGEventOtherMouseUp,
                q.kCGEventOtherMouseDragged),
        }

    def screens(self):
        q = self.q
        error, ids, count = q.CGGetActiveDisplayList(128, None, None)
        if error or count >= 128:
            raise DisplayError(9, "无法获取 Mac 显示器列表")
        for display in ids[:count]:
            # Both CGEventGetLocation and CGDisplayBounds use global Quartz
            # points. Retina backing pixel dimensions only identify scale changes.
            bounds = q.CGDisplayBounds(display)
            mode = q.CGDisplayCopyDisplayMode(display)
            if mode is None:
                raise DisplayError(9, "无法获取显示器模式")
            signature = (q.CGDisplayModeGetPixelWidth(mode), q.CGDisplayModeGetPixelHeight(mode),
                         q.CGDisplayRotation(display), q.CGDisplayIsMain(display))
            name = "内建屏幕" if q.CGDisplayIsBuiltin(display) else "外接屏幕"
            ident = (f"mac:{display}:{q.CGDisplayVendorNumber(display)}:"
                     f"{q.CGDisplayModelNumber(display)}:{q.CGDisplaySerialNumber(display)}")
            yield _Screen(ident, f"{name} {display}", int(bounds.origin.x), int(bounds.origin.y),
                          int(bounds.size.width), int(bounds.size.height), signature,
                          bool(q.CGDisplayIsInMirrorSet(display)))

    def check_desktop(self):
        q = self.q
        session = q.CGSessionCopyCurrentDictionary()
        if (not session or not session.get(q.kCGSessionOnConsoleKey)
                or not session.get(q.kCGSessionLoginDoneKey)
                or session.get("CGSSessionScreenIsLocked", False)):
            raise DisplayError(6, "请在本机登录并解锁 Mac")
        if not q.CGPreflightPostEventAccess():
            raise DisplayError(6, "请在“系统设置 → 隐私与安全性 → 辅助功能”中允许本助手")

    def buttons(self):
        q = self.q
        return sum(bit for bit, event in self._events.items()
                   if q.CGEventSourceButtonState(q.kCGEventSourceStateCombinedSessionState, event[0]))

    def position(self):
        event = self.q.CGEventCreate(None)
        if event is None:
            raise DisplayError(11, "无法读取 Mac 指针位置")
        point = self.q.CGEventGetLocation(event)
        return point.x, point.y

    def _post(self, event):
        if event is None:
            raise RuntimeError("无法创建 Quartz 事件")
        self.q.CGEventPost(self.q.kCGHIDEventTap, event)

    def move(self, point, held):
        # A stationary mouse-up must not turn a click into an AppKit drag.
        if held and self.position() == point:
            return
        button, _, _, drag = self._events[held & -held if held else 1]
        kind = drag if held else self.q.kCGEventMouseMoved
        self._post(self.q.CGEventCreateMouseEvent(None, kind, point, button))

    def button(self, bit, down, point):
        button, press, release, _ = self._events[bit]
        if point is None:
            point = self.position()
        self._post(self.q.CGEventCreateMouseEvent(None, press if down else release, point, button))

    def scroll(self, wheel, point):
        q = self.q
        event = q.CGEventCreateScrollWheelEvent2(None, q.kCGScrollEventUnitLine, 1, wheel, 0, 0)
        if event is not None:
            q.CGEventSetLocation(event, point)
        self._post(event)

    def close(self):
        pass


def _x_display(env):
    if env.get("XDG_SESSION_TYPE", "").lower() == "wayland" or env.get("WAYLAND_DISPLAY"):
        raise DisplayError(6, "Wayland 不支持助手全局定位，请使用硬件模式或登录 X11 会话")
    name = env.get("DISPLAY", "")
    if (env.get("SSH_CONNECTION") or not re.fullmatch(r":\d+(?:\.\d+)?", name)):
        raise DisplayError(6, "请登录本机 X11 桌面，或使用硬件模式")
    return name


class _X11:
    _numbers = {1: 1, 2: 3, 4: 2}  # X11 puts the middle button second.

    def __init__(self):
        self._name = _x_display(os.environ)
        from Xlib import X, display
        from Xlib.ext import xtest
        self.X, self._fake = X, xtest.fake_input
        self._bus = self._session = None
        self._display = display.Display(self._name)
        self._root = self._display.screen().root
        if (not self._display.has_extension("XTEST")
                or not hasattr(self._root, "xrandr_get_monitors")):
            self.close()
            raise DisplayError(6, "X11 需要 XTest 和 RandR 1.5，请使用硬件模式")
        self._error = None
        self._display.set_error_handler(self._remember_error)
        self._names = {}

    def _remember_error(self, error, request):
        self._error = error

    def _sync(self):
        self._display.sync()
        if self._error is not None:
            error, self._error = self._error, None
            raise RuntimeError(str(error))

    def screens(self):
        result = self._root.xrandr_get_monitors(True)
        for monitor in result.monitors:
            if monitor.name not in self._names:
                self._names[monitor.name] = self._display.get_atom_name(monitor.name)
            name = self._names[monitor.name]
            outputs = tuple(monitor.crtcs)  # python-xlib's field for the output IDs.
            ident = f"x11:{self._name}:{name}:{outputs}"
            yield _Screen(ident, name, monitor.x, monitor.y,
                          monitor.width_in_pixels, monitor.height_in_pixels,
                          (monitor.primary, result.timestamp), len(outputs) != 1)

    def _session_state(self):
        from jeepney import DBusAddress, Properties
        from jeepney.io.blocking import open_dbus_connection, Proxy
        if self._bus is None:
            addr = DBusAddress("/org/freedesktop/login1/session/auto",
                               bus_name="org.freedesktop.login1",
                               interface="org.freedesktop.login1.Session")
            self._bus = open_dbus_connection("SYSTEM", auth_timeout=0.15)
            self._session = Proxy(Properties(addr), self._bus, timeout=0.15)
        props, = self._session.get_all()
        return {key: item[1] for key, item in props.items()}

    def check_desktop(self):
        with _errors(6, "无法确认本机 X11 会话已解锁，请检查 logind 或使用硬件模式"):
            state = self._session_state()
            if (state["Type"] != "x11" or state["Remote"] or not state["Active"]
                    or state["User"][0] != os.getuid() or state["LockedHint"]
                    or state["Display"].split(".")[0] != self._name.split(".")[0]):
                raise DisplayError(6, "请在本机登录并解锁 X11 桌面，或使用硬件模式")
            if (hasattr(self._root, "screensaver_query_info")
                    and self._root.screensaver_query_info().state in (1, 2)):
                raise DisplayError(6, "请先退出 X11 屏幕保护并解锁")

    def _pointer(self):
        info = self._root.query_pointer()
        if not info.same_screen:
            raise DisplayError(8, "指针位于其他 X11 桌面")
        return info

    def buttons(self):
        mask = self._pointer().mask
        return sum(bit for bit, number in self._numbers.items() if mask & (1 << (number + 7)))

    def position(self):
        info = self._pointer()
        return info.root_x, info.root_y

    def move(self, point, held):
        self._fake(self._display, self.X.MotionNotify, root=self._root,
                   x=point[0], y=point[1])
        self._sync()

    def button(self, bit, down, point):
        kind = self.X.ButtonPress if down else self.X.ButtonRelease
        self._fake(self._display, kind, self._numbers[bit])
        self._sync()

    def scroll(self, wheel, point):
        number = 4 if wheel > 0 else 5
        for _ in range(abs(wheel)):
            self._fake(self._display, self.X.ButtonPress, number)
            self._fake(self._display, self.X.ButtonRelease, number)
        self._sync()

    def close(self):
        try:
            if self._bus is not None:
                self._bus.close()
        finally:
            self._display.close()


# QueryDisplayConfig returns physical coordinates, including negative origins.
# Keep LUID aligned as a pair of DWORDs inside DISPLAYCONFIG_PATH_INFO.
_U32, _I32 = c.c_uint32, c.c_int32


class _Point(c.Structure):
    _fields_ = [("x", _I32), ("y", _I32)]


class _Source(c.Structure):
    _fields_ = [("adapter", _U32 * 2), ("id", _U32), ("mode", _U32), ("flags", _U32)]


class _Target(c.Structure):
    _fields_ = [("adapter", _U32 * 2), ("id", _U32), ("mode", _U32), ("output", _U32),
                ("rotation", _U32), ("scaling", _U32), ("rate", _U32 * 2),
                ("scan", _U32), ("available", _I32), ("flags", _U32)]


class _Path(c.Structure):
    _fields_ = [("source", _Source), ("target", _Target), ("flags", _U32)]


class _Mode(c.Structure):
    # Only read the source-mode branch of the 48-byte union.
    _fields_ = [("kind", _U32), ("id", _U32), ("adapter", _U32 * 2),
                ("width", _U32), ("height", _U32), ("pixels", _U32),
                ("x", _I32), ("y", _I32), ("unused", c.c_byte * 28)]


class _Name(c.Structure):
    _fields_ = [("kind", _U32), ("size", _U32), ("adapter", _U32 * 2), ("id", _U32),
                ("flags", _U32), ("output", _U32), ("edid", _U32), ("connector", _U32),
                ("friendly", c.c_wchar * 64), ("path", c.c_wchar * 128)]


class _Mouse(c.Structure):
    _fields_ = [("x", _I32), ("y", _I32), ("data", _U32), ("flags", _U32),
                ("time", _U32), ("extra", c.c_size_t)]


class _Input(c.Structure):
    _fields_ = [("kind", _U32), ("mouse", _Mouse)]


def _bind(library, name, result, *argtypes):
    func = getattr(library, name)
    func.argtypes = argtypes
    func.restype = result
    return func


class _Windows:
    def __init__(self):
        user = c.WinDLL("user32", use_last_error=True)
        kernel = c.WinDLL("kernel32", use_last_error=True)
        wts = c.WinDLL("wtsapi32", use_last_error=True)
        shcore = c.WinDLL("shcore", use_last_error=True)
        ptr, byuint = c.c_void_p, c.POINTER(_U32)
        self._sizes = _bind(user, "GetDisplayConfigBufferSizes", _I32, _U32, byuint, byuint)
        self._config = _bind(user, "QueryDisplayConfig", _I32, _U32, byuint, c.POINTER(_Path),
                             byuint, c.POINTER(_Mode), ptr)
        self._name = _bind(user, "DisplayConfigGetDeviceInfo", _I32, c.POINTER(_Name))
        self._monitor = _bind(user, "MonitorFromPoint", ptr, _Point, _U32)
        self._scale = _bind(shcore, "GetScaleFactorForMonitor", _I32, ptr, byuint)
        self._set_dpi = _bind(user, "SetThreadDpiAwarenessContext", ptr, ptr)
        self._metric = _bind(user, "GetSystemMetrics", _I32, _I32)
        self._open = _bind(user, "OpenInputDesktop", ptr, _U32, _I32, _U32)
        self._desktop = _bind(user, "GetUserObjectInformationW", _I32, ptr, _I32, ptr, _U32, byuint)
        self._close = _bind(user, "CloseDesktop", _I32, ptr)
        self._console = _bind(kernel, "WTSGetActiveConsoleSessionId", _U32)
        self._query = _bind(wts, "WTSQuerySessionInformationW", _I32, ptr, _U32, _I32,
                            c.POINTER(ptr), byuint)
        self._free = _bind(wts, "WTSFreeMemory", None, ptr)
        self._clip = _bind(user, "GetClipCursor", _I32, ptr)
        self._set = _bind(user, "SetPhysicalCursorPos", _I32, _I32, _I32)
        self._get = _bind(user, "GetPhysicalCursorPos", _I32, ptr)
        self._state = _bind(user, "GetAsyncKeyState", c.c_short, _I32)
        self._send = _bind(user, "SendInput", _U32, _U32, c.POINTER(_Input), _I32)
        self._sid = _U32()
        session = _bind(kernel, "ProcessIdToSessionId", _I32, _U32, byuint)
        if not session(os.getpid(), c.byref(self._sid)):
            raise c.WinError(c.get_last_error())
        # Never change process DPI awareness, which belongs to the GUI toolkit.
        self._dpi = self._set_dpi(-4)  # DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2
        if not self._dpi:
            raise DisplayError(9, "无法获取 Windows 的实际像素坐标")

    def screens(self):
        count, size = _U32(), _U32()
        if self._sizes(2, c.byref(count), c.byref(size)):  # QDC_ONLY_ACTIVE_PATHS
            raise DisplayError(9, "无法读取 Windows 屏幕配置")
        paths, modes = (_Path * count.value)(), (_Mode * size.value)()
        if self._config(2, c.byref(count), paths, c.byref(size), modes, None):
            raise DisplayError(9, "Windows 显示器布局正在更改")
        for path in paths[:count.value]:
            source, target = path.source, path.target
            if source.mode >= size.value or not target.available:
                raise DisplayError(9, "Windows 显示器已断开")
            mode = modes[source.mode]
            if (mode.kind != 1 or mode.id != source.id
                    or tuple(mode.adapter) != tuple(source.adapter)):
                raise DisplayError(9, "Windows 显示器来源已变化")
            name = _Name(kind=2, size=c.sizeof(_Name), adapter=target.adapter, id=target.id)
            if self._name(c.byref(name)):
                raise DisplayError(9, "无法确认 Windows 显示器标识")
            monitor = self._monitor(_Point(mode.x, mode.y), 0)
            scale = _U32()
            if not monitor or self._scale(monitor, c.byref(scale)):
                raise DisplayError(9, "无法确认 Windows 屏幕缩放")
            signature = (tuple(source.adapter), source.id, tuple(target.adapter), target.id,
                         target.rotation, target.scaling, name.edid, scale.value)
            ident = name.path.casefold() or f"{tuple(target.adapter)}:{target.id}"
            yield _Screen("win:" + ident, name.friendly or f"显示器 {target.id}",
                          mode.x, mode.y, mode.width, mode.height, signature)

    def _unlocked(self):
        data, size = c.c_void_p(), _U32()
        if not self._query(None, self._sid, 25, c.byref(data), c.byref(size)):
            return False
        try:
            # WTSINFOEXW.Data is an eight-byte-aligned union.
            if not data or size.value < 20:
                return False
            info = (_U32 * 5).from_address(data.value)
            return info[0] == 1 and info[2:] == [self._sid.value, 0, 1]
        finally:
            self._free(data)

    def check_desktop(self):
        reason = "请在 Windows 本机登录并解锁，退出远程或安全桌面"
        if self._metric(0x1000) or self._console() != self._sid.value or not self._unlocked():
            raise DisplayError(6, reason)
        desktop = self._open(0, 0, 1)  # DESKTOP_READOBJECTS
        if not desktop:
            raise DisplayError(6, reason)
        try:
            name, size = c.create_unicode_buffer(64), _U32()
            if (not self._desktop(desktop, 2, name, c.sizeof(name), c.byref(size))
                    or name.value.casefold() != "default"):
                raise DisplayError(6, reason)
        finally:
            self._close(desktop)

    def buttons(self):
        # These three protocol bits coincide with the Win32 mouse VK values.
        return sum(bit for bit in _BUTTONS if self._state(bit) < 0)

    def position(self):
        point = (_I32 * 2)()
        if not self._get(point):
            raise DisplayError(11, "无法读取 Windows 指针位置")
        return tuple(point)

    def move(self, point, held):
        clip = (_I32 * 4)()
        x, y = point
        if not self._clip(clip) or not (clip[0] <= x < clip[2] and clip[1] <= y < clip[3]):
            raise DisplayError(8, "Windows 正在限制指针活动区域")
        if not self._set(x, y):
            raise DisplayError(7, "Windows 拒绝定位指针")

    def _input(self, flags, data=0):
        event = _Input(mouse=_Mouse(data=data, flags=flags))
        if self._send(1, c.byref(event), c.sizeof(_Input)) != 1:
            raise DisplayError(10, "Windows 未接受鼠标操作")

    def button(self, bit, down, point):
        self._input((2 if down else 4) << (2 * _BUTTONS.index(bit)))

    def scroll(self, wheel, point):
        self._input(0x0800, wheel * 120)

    def close(self):
        self._set_dpi(self._dpi)
