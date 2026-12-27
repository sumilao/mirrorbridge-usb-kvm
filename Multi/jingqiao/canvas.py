"""Local preview input. No global keyboard hook, pointer grab or cursor warp."""

import sys

from PySide6.QtCore import QEvent, QRect, QSize, Qt, Signal
from PySide6.QtGui import QPalette
from PySide6.QtMultimediaWidgets import QVideoWidget
from PySide6.QtWidgets import QApplication, QWidget


def _row(first, codes):
    return {code: first + i for i, code in enumerate(codes) if code is not None}


# Physical positions, in USB keyboard usage order. Linux XKB codes are
# evdev + 8. The first PC scan codes are shared by evdev and Windows set 1.
_PC = {
    **_row(4, (30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50,
               49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44)),
    **_row(30, range(2, 12)),
    **_row(40, (28, 1, 14, 15, 57, 12, 13, 26, 27, 43, None, 39, 40, 41, 51, 52, 53, 58)),
    **_row(58, range(59, 69)), 87: 68, 88: 69, 70: 71, 86: 100,
    **_row(83, (69, None, 55, 74, 78, None, 79, 80, 81, 75, 76, 77, 71, 72, 73, 82, 83)),
    29: 224, 42: 225, 56: 226, 54: 229,
}
_WIN = {
    **_PC, 0xE01C: 88, 0xE01D: 228, 0xE035: 84, 0xE037: 70, 0xE038: 230,
    **_row(73, (0xE052, 0xE047, 0xE049, 0xE053, 0xE04F, 0xE051, 0xE04D, 0xE04B, 0xE050, 0xE048)),
    0xE05B: 227, 0xE05C: 231, 0xE05D: 101,
}
_LINUX = {
    **_PC, 96: 88, 97: 228, 98: 84, 99: 70, 100: 230, 119: 72,
    **_row(73, (110, 102, 104, 111, 107, 109, 106, 105, 108, 103)),
    125: 227, 126: 231, 127: 101, **_row(104, range(183, 195)),
}
_MAC = {
    **_row(4, (0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46,
               45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6)),
    **_row(30, (18, 19, 20, 21, 23, 22, 26, 28, 25, 29)),
    **_row(40, (36, 53, 51, 48, 49, 27, 24, 33, 30, 42, None, 41, 39, 50, 43, 47, 44, 57)),
    **_row(58, (122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111)),
    **_row(73, (114, 115, 116, 117, 119, 121, 124, 123, 125, 126)),
    **_row(83, (71, 75, 67, 78, 69, 76, 83, 84, 85, 86, 87, 88, 89, 91, 92, 82, 65)),
    10: 100, 110: 101, **_row(103, (81, 105, 107, 113, 106, 64, 79, 80, 90)),
    **_row(224, (59, 56, 58, 55, 62, 60, 61, 54)),
}

# Native fields can be absent (virtual keyboards, synthetic events).
_K = Qt.Key
_M = Qt.KeyboardModifier
_QT = {
    **_row(4, range(ord("A"), ord("Z") + 1)),
    **_row(30, map(ord, "1234567890")), **_row(30, map(ord, "!@#$%^&*()")),
    **_row(40, (_K.Key_Return, _K.Key_Escape, _K.Key_Backspace, _K.Key_Tab, _K.Key_Space)),
    **_row(45, map(ord, "-=[]\\")), **_row(45, map(ord, "_+{}|")),
    **_row(51, map(ord, ";'`,./")), **_row(51, map(ord, ':"~<>?')),
    _K.Key_CapsLock: 57, _K.Key_Backtab: 43, _K.Key_Enter: 88,
    **_row(58, range(_K.Key_F1, _K.Key_F12 + 1)), **_row(104, range(_K.Key_F13, _K.Key_F24 + 1)),
    **_row(70, (_K.Key_Print, _K.Key_ScrollLock, _K.Key_Pause, _K.Key_Insert,
                _K.Key_Home, _K.Key_PageUp, _K.Key_Delete, _K.Key_End, _K.Key_PageDown,
                _K.Key_Right, _K.Key_Left, _K.Key_Down, _K.Key_Up, _K.Key_NumLock)),
    _K.Key_Menu: 101, _K.Key_Shift: 225, _K.Key_Alt: 226, _K.Key_AltGr: 230,
    _K.Key_Super_L: 227, _K.Key_Super_R: 231,
}
_PAD = {**_row(84, map(ord, "/*-+")), **_row(89, map(ord, "1234567890.")),
        _K.Key_Return: 88, _K.Key_Equal: 103, _K.Key_Comma: 133}


class _Keyboard:
    def __init__(self, platform):
        self.platform = platform
        # Qt normally labels Command as Control and Control as Meta on macOS.
        self.mac_swap = platform == "darwin" and not QApplication.testAttribute(
            Qt.ApplicationAttribute.AA_MacDontSwapCtrlAndMeta)
        self.modifiers = ((_M.ControlModifier, 8 if self.mac_swap else 1),
                          (_M.ShiftModifier, 2), (_M.AltModifier, 4),
                          (_M.MetaModifier, 1 if self.mac_swap else 8))
        self.down = []
        self.last = bytes(8)

    def usage(self, event):
        key, scan, vk = event.key(), event.nativeScanCode(), event.nativeVirtualKey()
        if key in (_K.Key_Pause, _K.Key_Print, _K.Key_CapsLock):
            return _QT[key]
        if self.platform == "darwin":
            # Zero is both the physical A key and Qt's missing-code sentinel.
            native = _MAC.get(vk) if vk or key == _K.Key_A else None
        elif self.platform == "win32":
            native = _WIN.get(scan)
        else:
            native = _LINUX.get(scan - 8)
        if native is not None:
            return native
        if key == _K.Key_Control:
            return 227 if self.mac_swap else 224
        if key == _K.Key_Meta:
            return 224 if self.mac_swap else 227
        if event.modifiers() & _M.KeypadModifier and key in _PAD:
            return _PAD[key]
        return _QT.get(key)

    def update(self, flags, swap, usage=None, pressed=False):
        if usage is not None:
            if self.platform == "darwin" and usage >= 224 and not pressed:
                # Cocoa reports only aggregate modifier changes. Pressing both
                # sides can deliver a left press followed by a right release.
                self.down = [u for u in self.down if u < 224 or u % 4 != usage % 4]
            elif pressed and usage not in self.down:
                self.down.append(usage)
            elif not pressed and usage in self.down:
                self.down.remove(usage)
        mods = sum(1 << (u - 224) for u in self.down if u >= 224)
        # A modifier held before entering may have no key-down here. Respect
        # the known side and ignore Qt's aggregate flag for the changing key.
        changed = 1 << (usage % 4) if usage is not None and usage >= 224 else 0
        for flag, bit in self.modifiers:
            if flags & flag and bit != changed and not mods & (bit | (bit << 4)):
                mods |= bit
        if swap:
            mods = (mods & 0x66) | ((mods & 0x11) << 3) | ((mods & 0x88) >> 3)
        keys = [u for u in self.down if u < 224]
        slots = bytes(keys).ljust(6, b"\0") if len(keys) <= 6 else b"\1" * 6
        report = bytes((mods, 0)) + slots
        if report != self.last:
            self.last = report
            return report
        return None


class Canvas(QWidget):
    begin = Signal(int, int)
    pointer = Signal(int, int, int, int)
    keyboard = Signal(bytes)
    released = Signal()

    _buttons = {Qt.MouseButton.LeftButton: 1, Qt.MouseButton.RightButton: 2,
                Qt.MouseButton.MiddleButton: 4}

    def __init__(self, parent=None):
        super().__init__(parent)
        self.active = False
        self.auto_enter = True
        self.swap_ctrl_meta = False
        self._armed = self._confirmed = self._wait_exit = False
        self._buttons_down = 0
        self._scroll = 0.0
        self._size = QSize()
        self._keys = _Keyboard(sys.platform)
        self._latest = self._sent = None
        self.setMouseTracking(True)
        self.setFocusPolicy(Qt.FocusPolicy.StrongFocus)
        palette = self.palette()
        palette.setColor(QPalette.ColorRole.Window, Qt.GlobalColor.black)
        self.setPalette(palette)
        self.setAutoFillBackground(True)
        self.video = QVideoWidget(self)
        self.video.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        self.video.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents)
        self.video.setAspectRatioMode(Qt.AspectRatioMode.KeepAspectRatio)
        self.video.setGeometry(self.rect())

    def set_size(self, w, h):
        size = QSize(w, h)
        if size != self._size:
            self.release()
            self._size = size

    def set_armed(self, enabled):
        self._armed = bool(enabled)
        if not self._armed:
            self.release()

    def set_confirmed(self, confirmed):
        if not self.active or self._confirmed == confirmed:
            return
        if not confirmed:
            self.release()
            return
        self._confirmed = True
        self._move()

    confirmed = property(lambda self: self._confirmed, set_confirmed)

    def _point(self, position):
        # Both the event and the widget use device-independent pixels.
        if self._size.isEmpty() or self.size().isEmpty():
            return None
        size = self._size.scaled(self.size(), Qt.AspectRatioMode.KeepAspectRatio)
        frame = QRect((self.width() - size.width()) // 2, (self.height() - size.height()) // 2,
                      size.width(), size.height())
        x, y = position.x() - frame.x(), position.y() - frame.y()
        if not (0 <= x < frame.width() and 0 <= y < frame.height()):
            return None

        def axis(value, extent):
            # Keep the video center at 2048 and expose both physical edges.
            if extent > 1 and value >= extent - 1:
                return 4095
            return int(value * 4095 / extent + 0.5)

        return axis(x, frame.width()), axis(y, frame.height())

    def resizeEvent(self, event):
        self.video.setGeometry(self.rect())
        if self.active and self._point(self._position) is None:
            self.release()
        super().resizeEvent(event)

    def _start(self, point):
        if (not self._armed or not self.isEnabled() or not self.isVisible()
                or not self.isActiveWindow() or QApplication.activePopupWidget()
                or QApplication.activeModalWidget()):
            return
        self.setFocus(Qt.FocusReason.MouseFocusReason)
        if not self.hasFocus():
            return
        self._wait_exit = False
        self.active = True
        self._latest = self._sent = point
        self.setCursor(Qt.CursorShape.BlankCursor)
        QApplication.instance().installEventFilter(self)
        self.begin.emit(*point)

    def release(self):
        if not self.active:
            return
        QApplication.instance().removeEventFilter(self)
        self.active = self._confirmed = False
        self._wait_exit = True
        self._keys = _Keyboard(sys.platform)
        self._buttons_down = 0
        self._scroll = 0.0
        self._latest = self._sent = None
        self.unsetCursor()
        # The receiver sends the transport's neutral reports and session END.
        self.released.emit()

    def _outside(self):
        self.release()
        self._wait_exit = False

    def _move(self, wheel=0, force=False):
        if self.confirmed and (force or wheel or self._latest != self._sent):
            self._sent = self._latest
            self.pointer.emit(*self._latest, self._buttons_down, wheel)

    def _sync(self, flags, usage=None, pressed=False):
        report = self._keys.update(flags, self.swap_ctrl_meta, usage, pressed)
        if report is not None:
            self.keyboard.emit(report)

    def mouseMoveEvent(self, event):
        self._position = event.position()
        point = self._point(self._position)
        if point is None:
            self._outside()
        elif self.active:
            self._latest = point
            self._move()
        elif self.auto_enter and not self._wait_exit and not event.buttons():
            self._start(point)

    def _button(self, event, pressed):
        self._position = event.position()
        point = self._point(self._position)
        bit = self._buttons.get(event.button())
        if point is None:
            self._outside()
        elif not self.active:
            if pressed and bit == 1:
                self._start(point)
        elif bit:
            self._latest = point
            if not self.confirmed or bool(self._buttons_down & bit) == pressed:
                return
            self._sync(event.modifiers())
            if self.confirmed:
                self._buttons_down ^= bit
                self._move(force=True)

    def mousePressEvent(self, event):
        self._button(event, True)

    def mouseDoubleClickEvent(self, event):
        self._button(event, True)

    def mouseReleaseEvent(self, event):
        self._button(event, False)

    def wheelEvent(self, event):
        self._position = event.position()
        point = self._point(self._position)
        if point is None:
            self._outside()
        elif self.confirmed:
            self._latest = point
            angle = event.angleDelta().y()
            self._scroll += angle / 120 if angle else event.pixelDelta().y() / 32
            steps = int(self._scroll)
            self._scroll -= steps
            if steps:
                self._sync(event.modifiers())
                self._move(max(-12, min(12, steps)))
        event.accept()

    def _key(self, event):
        if event.isAutoRepeat():
            return
        pressed = event.type() == QEvent.Type.KeyPress
        flags = event.modifiers()
        if (pressed and event.key() == _K.Key_Escape and
                not any(flags & flag for flag, _ in self._keys.modifiers)):
            self.release()
        elif self.confirmed:
            usage = self._keys.usage(event)
            if self._keys.platform == "darwin" and usage == 57:
                # Qt's Cocoa backend emits one edge per Caps Lock toggle.
                self._sync(flags, usage, True)
                if self.confirmed:
                    self._sync(flags, usage, False)
            else:
                self._sync(flags, usage, pressed)

    def eventFilter(self, obj, event):
        # Menus with no focus policy need not send a FocusOut to the canvas.
        if (event.type() == QEvent.Type.Show and isinstance(obj, QWidget)
                and obj.isWindow() and obj.windowType() in
                (Qt.WindowType.Popup, Qt.WindowType.Dialog, Qt.WindowType.Sheet)):
            self.release()
        return False

    def event(self, event):
        kind = event.type()
        if kind == QEvent.Type.Leave:
            self._outside()
        elif kind in (QEvent.Type.Hide, QEvent.Type.FocusOut, QEvent.Type.WindowDeactivate,
                      QEvent.Type.WindowBlocked, QEvent.Type.Close):
            self.release()
        elif self.active:
            if kind == QEvent.Type.EnabledChange and not self.isEnabled():
                self.release()
            # Intercept Tab before QWidget's focus traversal and tell Qt that
            # application shortcuts belong to the remote while control is held.
            if kind == QEvent.Type.ShortcutOverride:
                event.accept()
                return True
            if kind in (QEvent.Type.KeyPress, QEvent.Type.KeyRelease):
                self._key(event)
                event.accept()
                return True
        return super().event(event)
