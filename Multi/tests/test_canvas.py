"""In-process Qt events only. No video source, serial device or native input."""
import os
import unittest

os.environ["QT_QPA_PLATFORM"] = "offscreen"

from PySide6.QtCore import QEvent, QPoint, QPointF, Qt
from PySide6.QtGui import QKeyEvent, QMouseEvent, QWheelEvent
from PySide6.QtWidgets import QApplication, QWidget

from jingqiao.canvas import Canvas, _Keyboard


K = Qt.Key
M = Qt.KeyboardModifier
B = Qt.MouseButton
T = QEvent.Type
NONE = M.NoModifier
UP = bytes(8)


def key(code, mods=NONE, press=True, scan=0, vk=0, repeat=False):
    return QKeyEvent(T.KeyPress if press else T.KeyRelease, code, mods, scan, vk, 0, "", repeat)


class MappingTests(unittest.TestCase):
    def test_physical_positions(self):
        # Logical labels may differ from the physical key when layouts differ.
        for platform, scan, vk, code, expected in [
            ("darwin", 0, 0, K.Key_A, 4), ("darwin", 0, 12, K.Key_A, 20),
            ("darwin", 0, 54, K.Key_Control, 231), ("darwin", 0, 62, K.Key_Meta, 228),
            ("win32", 0x10, 0x41, K.Key_A, 20), ("win32", 0xE01D, 0, K.Key_Control, 228),
            ("win32", 0xE04B, 0, K.Key_Left, 80), ("linux", 24, 0, K.Key_A, 20),
            ("linux", 105, 0, K.Key_Control, 228), ("linux", 104, 0, K.Key_Enter, 88),
        ]:
            with self.subTest(platform=platform, scan=scan, vk=vk):
                self.assertEqual(_Keyboard(platform).usage(key(code, scan=scan, vk=vk)), expected)

    def test_qt_fallback(self):
        keyboard = _Keyboard("linux")
        for code, usage in [(K.Key_A, 4), (K.Key_0, 39), (K.Key_Exclam, 30), (K.Key_Delete, 76),
                            (K.Key_Backspace, 42), (K.Key_Backtab, 43), (K.Key_F12, 69),
                            (K.Key_F24, 115), (K.Key_Question, 56), (K.Key_unknown, None)]:
            self.assertEqual(keyboard.usage(key(code)), usage)
        self.assertEqual(keyboard.usage(key(K.Key_0, M.KeypadModifier)), 98)

    def test_sides_swap_and_rollover(self):
        keyboard = _Keyboard("win32")
        self.assertEqual(keyboard.update(NONE, True, 228, True), b"\x80" + bytes(7))
        self.assertEqual(keyboard.update(M.ControlModifier, True, 224, True), b"\x88" + bytes(7))
        self.assertEqual(keyboard.update(M.ControlModifier, True, 224, False), b"\x80" + bytes(7))
        self.assertEqual(keyboard.update(NONE, True, 228, False), UP)
        for usage in range(4, 11):
            report = keyboard.update(NONE, False, usage, True)
        self.assertEqual(report, b"\0\0" + b"\1" * 6)
        self.assertEqual(keyboard.update(NONE, False, 5, False), bytes([0, 0, 4, 6, 7, 8, 9, 10]))
        self.assertEqual(_Keyboard("darwin").update(M.ControlModifier, False), b"\x08" + bytes(7))
        mac = _Keyboard("darwin")
        self.assertEqual(mac.update(NONE, False, 225, True), b"\x02" + bytes(7))
        self.assertEqual(mac.update(NONE, False, 229, False), UP)


class CanvasTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])
        assert cls.app.platformName() == "offscreen"

    def setUp(self):
        self.host = QWidget()
        self.host.resize(1000, 760)
        self.canvas = c = Canvas(self.host)
        c.setGeometry(20, 30, 800, 600)
        c.set_size(1920, 1080)
        self.events = []
        c.begin.connect(lambda *args: self.events.append(("begin", *args)))
        c.pointer.connect(lambda *args: self.events.append(("pointer", *args)))
        c.keyboard.connect(lambda report: self.events.append(("key", report)))
        c.released.connect(lambda: self.events.append(("release",)))
        self.host.show()
        self.app.processEvents()
        c.set_armed(True)

    def tearDown(self):
        self.app.processEvents()
        self.host.close()
        self.host.deleteLater()
        self.app.processEvents()

    def send(self, event):
        QApplication.sendEvent(self.canvas, event)

    def mouse(self, x=400, y=300, kind=T.MouseMove, button=B.NoButton, held=B.NoButton, mods=NONE):
        p = QPointF(x, y)
        self.send(QMouseEvent(kind, p, p, button, held, mods))

    def click(self, down, mods=NONE):
        self.mouse(kind=T.MouseButtonPress if down else T.MouseButtonRelease, button=B.LeftButton,
                   held=B.LeftButton if down else B.NoButton, mods=mods)

    def wheel(self, amount):
        p = QPointF(400, 300)
        self.send(QWheelEvent(p, p, QPoint(), QPoint(0, amount), B.NoButton, NONE,
                              Qt.ScrollPhase.NoScrollPhase, False))

    def test_bars_endpoints_and_resize(self):
        c = self.canvas
        self.mouse(400, 74.9)
        self.mouse(400, 525)
        self.mouse(400, 300, held=B.LeftButton)
        self.assertEqual(self.events, [])
        self.mouse(0, 75)
        self.assertEqual(self.events, [("begin", 0, 0)])
        c.confirmed = True
        self.mouse(799, 524)
        self.assertEqual(self.events[-1], ("pointer", 4095, 4095, 0, 0))
        self.mouse(799, 525)
        self.assertFalse(c.active)
        c.resize(800, 450)
        c.set_size(800, 900)
        self.assertEqual(c.video.geometry(), c.rect())
        self.mouse(199.9, 100)
        self.assertFalse(c.active)
        self.mouse(200, 0)
        self.assertEqual(self.events[-1], ("begin", 0, 0))
        c.set_size(0, 0)
        self.mouse()
        self.assertFalse(c.active)

    def test_first_click_and_pending_confirmation(self):
        c = self.canvas
        c.auto_enter = False
        self.mouse()
        self.assertFalse(c.active)
        self.click(True)
        self.assertTrue(c.hasFocus())
        self.assertEqual(c.cursor().shape(), Qt.CursorShape.BlankCursor)
        self.click(False)
        self.assertEqual(self.events, [("begin", 2048, 2048)])
        self.send(key(K.Key_X))
        self.wheel(120)
        self.click(True)
        self.mouse(120, 300)
        self.mouse(0, 75)
        self.assertEqual(len(self.events), 1)
        c.set_confirmed(True)
        self.assertEqual(self.events[1:], [("pointer", 0, 0, 0, 0)])
        self.click(False)
        self.send(key(K.Key_X, press=False))
        self.assertEqual(len(self.events), 2)
        c.set_armed(False)
        c.set_confirmed(True)
        self.click(True)
        self.assertEqual(self.events[2:], [("release",)])
        self.assertFalse(c.confirmed)
        self.assertNotEqual(c.cursor().shape(), Qt.CursorShape.BlankCursor)

    def test_synchronous_confirmation_drag_and_scroll(self):
        c = self.canvas
        c.auto_enter = False
        c.begin.connect(lambda *_: c.set_confirmed(True))
        self.click(True)
        self.click(False)
        self.assertEqual(len(self.events), 1)
        self.wheel(60)
        self.assertEqual(len(self.events), 1)
        self.wheel(60)
        self.wheel(-2400)
        self.assertEqual([e[-1] for e in self.events[1:]], [1, -12])
        self.click(True, M.ShiftModifier)
        self.assertEqual(self.events[-2], ("key", bytes([2]) + bytes(7)))
        self.assertEqual(self.events[-1][-2:], (1, 0))
        self.mouse(0, 75, held=B.LeftButton, mods=M.ShiftModifier)
        self.assertEqual(self.events[-1], ("pointer", 0, 0, 1, 0))
        self.mouse(-1, 75, held=B.LeftButton)
        self.click(False)
        self.assertEqual(self.events[-1], ("release",))
        self.assertFalse(c.active)

    def test_shortcuts_repeat_and_esc(self):
        c = self.canvas
        self.mouse()
        c.confirmed = True
        override = QKeyEvent(T.ShortcutOverride, K.Key_Tab, NONE)
        self.send(override)
        self.assertTrue(override.isAccepted())
        self.send(key(K.Key_Tab))
        self.send(key(K.Key_Tab, repeat=True))
        self.send(key(K.Key_Tab, press=False, repeat=True))
        self.send(key(K.Key_Tab, press=False))
        self.send(key(K.Key_Escape, M.ShiftModifier))
        self.send(key(K.Key_Escape, press=False))
        self.assertEqual(self.events[1:], [
            ("key", bytes([0, 0, 43]) + bytes(5)), ("key", UP),
            ("key", bytes([2, 0, 41]) + bytes(5)), ("key", UP)])
        self.send(key(K.Key_Escape))
        self.mouse()
        self.assertFalse(c.active)
        self.mouse(0, 10)
        self.mouse()
        self.assertTrue(c.active)
        self.send(key(K.Key_Escape))
        self.assertFalse(c.active)

    def test_cocoa_caps_lock_and_swapped_command(self):
        self.mouse()
        c = self.canvas
        c.confirmed = True
        c._keys = _Keyboard("darwin")
        c.swap_ctrl_meta = True
        self.send(key(K.Key_Control, vk=55))
        self.send(key(K.Key_C, M.ControlModifier, vk=8))
        self.send(key(K.Key_C, M.ControlModifier, press=False, vk=8))
        self.send(key(K.Key_Control, press=False, vk=55))
        for pressed in (True, False):
            self.send(key(K.Key_CapsLock, press=pressed, vk=57))
        ctrl = b"\1" + bytes(7)
        caps = bytes([0, 0, 57]) + bytes(5)
        self.assertEqual([report for _, report in self.events[1:]],
                         [ctrl, bytes([1, 0, 6]) + bytes(5), ctrl, UP, caps, UP, caps, UP])

    def test_button_chord_and_disarm(self):
        self.mouse()
        c = self.canvas
        c.set_confirmed(True)
        self.mouse(kind=T.MouseButtonPress, button=B.RightButton, held=B.RightButton)
        self.mouse(kind=T.MouseButtonPress, button=B.MiddleButton, held=B.RightButton | B.MiddleButton)
        self.mouse(kind=T.MouseButtonRelease, button=B.RightButton, held=B.MiddleButton)
        self.assertEqual([report[-2] for report in self.events[1:]], [2, 6, 4])
        c.setEnabled(False)
        self.assertFalse(c.active)
        self.assertEqual(self.events[-1], ("release",))

    def test_focus_popup_hide_and_late_confirm(self):
        c = self.canvas
        for kind in (T.FocusOut, T.WindowDeactivate, T.Leave):
            self.mouse(0, 10)
            self.mouse()
            self.assertTrue(c.active)
            self.send(QEvent(kind))
            c.confirmed = True
            c.release()
            self.assertFalse(c.active)
            self.assertEqual(self.events[-1], ("release",))
        self.mouse()
        popup = QWidget(self.host, Qt.WindowType.Popup)
        QApplication.sendEvent(popup, QEvent(T.Show))
        self.assertFalse(c.active)
        self.mouse(0, 10)
        self.mouse()
        c.hide()
        self.assertEqual([e[0] for e in self.events], ["begin", "release"] * 5)


if __name__ == "__main__":
    unittest.main()
