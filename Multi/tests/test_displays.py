"""Offline pointer tests. No real desktop driver is constructed here."""

import ctypes
from dataclasses import replace
from types import SimpleNamespace
import sys
import unittest
from unittest.mock import Mock, call, patch

from jingqiao import displays as d


PRIMARY = d._Screen("a", "Primary", 0, 0, 2560, 1440)
EXTERNAL = d._Screen("b", "Capture", -1920, 350, 1920, 1080)


class DisplayTests(unittest.TestCase):
    def setUp(self):
        self.driver = Mock()
        self.driver.screens.return_value = [PRIMARY, EXTERNAL]
        self.driver.buttons.return_value = 0
        self.driver.move.side_effect = self.move
        factory = patch.object(d, "_driver", return_value=self.driver)
        self.factory = factory.start()
        self.addCleanup(factory.stop)
        self.backend = d.make_backend("b")

    def move(self, point, held):
        self.driver.position.return_value = point

    def assert_error(self, code, func, *args):
        with self.assertRaises(d.DisplayError) as result:
            func(*args)
        self.assertEqual(result.exception.code, code)

    def test_list_and_late_initialization(self):
        self.factory.assert_not_called()
        self.assertEqual([key for _, key in d.list_displays()], ["a", "b"])
        self.driver.close.assert_called_once()
        self.driver.check_desktop.assert_not_called()
        self.assertEqual(self.backend.refresh(), (1920, 1080))
        self.assertEqual(self.factory.call_count, 2)
        self.backend.close()
        self.backend.close()
        self.assertEqual(self.driver.close.call_count, 2)
        self.assert_error(6, self.backend.refresh)
        self.driver.move.assert_not_called()

    def test_mapping_including_primary_negative_portrait_and_scaled(self):
        for screen in (PRIMARY, EXTERNAL, d._Screen("c", "", 0, -2160, 3840, 2160),
                       d._Screen("d", "", 2560, -50, 1080, 1920),
                       d._Screen("e", "", -1, -1, 1, 1)):
            self.assertEqual(screen.point(0, 0), (screen.left, screen.top))
            self.assertEqual(screen.point(4095, 4095),
                             (screen.left + screen.width - 1, screen.top + screen.height - 1))
            previous = screen.point(0, 0)
            for i in range(4096):
                current = screen.point(i, i)
                for actual, last in zip(current, previous):
                    self.assertIn(actual - last, (0, 1))
                previous = current
        self.assertEqual(EXTERNAL.point(2048, 2048), (-960, 890))
        d.make_backend("a").apply(0, 0, 0, 0)
        self.driver.move.assert_called_once_with((0, 0), 0)

    def test_drag_scroll_and_release_do_not_warp_on_release(self):
        self.backend.apply(0, 0, 1, 0)
        self.backend.apply(4095, 4095, 1, 0)
        self.backend.apply(4095, 4095, 1, -2)
        self.backend.release()
        self.backend.release()
        self.assertEqual(self.driver.move.call_args_list,
                         [call((-1920, 350), 0), call((-1, 1429), 1), call((-1, 1429), 1)])
        self.assertEqual(self.driver.button.call_args_list,
                         [call(1, True, (-1920, 350)), call(1, False, None)])
        self.driver.scroll.assert_called_once_with(-2, (-1, 1429))

    def test_invalid_or_ambiguous_target(self):
        for layout in ([PRIMARY], [EXTERNAL, EXTERNAL], [replace(EXTERNAL, mirrored=True)],
                       [replace(EXTERNAL, width=0)], [PRIMARY, replace(EXTERNAL, left=-1919)]):
            self.driver.screens.return_value = layout
            self.assert_error(9, self.backend.refresh)
        self.driver.screens.return_value = [PRIMARY, EXTERNAL]
        self.assert_error(9, self.backend.apply, 4096, 0, 0, 0)
        self.assert_error(9, self.backend.apply, 0, -1, 0, 0)
        self.assert_error(10, self.backend.apply, 0, 0, 8, 0)
        self.assert_error(10, self.backend.apply, 0, 0, 0, -13)
        self.driver.move.assert_not_called()

    def test_reject_changed_layout_and_release_drag(self):
        self.backend.apply(1, 2, 4, 0)
        self.driver.screens.return_value = [PRIMARY, replace(EXTERNAL, top=351)]
        self.assert_error(9, self.backend.apply, 3, 4, 4, 0)
        self.driver.button.assert_called_with(4, False, None)
        self.driver.move.assert_called_once()
        self.assertEqual(self.backend.refresh(), (1920, 1080))

    def test_change_after_move_prevents_click(self):
        self.driver.screens.side_effect = [[PRIMARY, EXTERNAL],
                                           [PRIMARY, replace(EXTERNAL, signature=("2x",))]]
        self.assert_error(9, self.backend.apply, 2, 3, 2, 0)
        self.driver.button.assert_not_called()

    def test_position_readback_without_replaying_moves(self):
        self.driver.position.side_effect = [(0, 0), (-1920, 350)]
        self.backend.apply(0, 0, 0, 0)
        self.driver.move.assert_called_once()
        self.driver.position.side_effect = [(-1920, 351), (-1920, 351)]
        self.assert_error(8, self.backend.apply, 0, 0, 2, 0)
        self.driver.button.assert_not_called()
        self.driver.position.side_effect = OSError("read")
        self.assert_error(11, self.backend.apply, 0, 0, 0, 0)
        self.driver.move.side_effect = OSError("move")
        self.assert_error(7, self.backend.apply, 0, 0, 0, 0)

    def test_desktop_lock_during_drag_defers_release(self):
        self.backend.apply(0, 0, 1, 0)
        self.driver.check_desktop.side_effect = PermissionError("locked")
        self.assert_error(6, self.backend.apply, 1, 2, 1, 0)
        self.assert_error(6, self.backend.release)
        self.driver.button.assert_called_once()
        self.driver.move.assert_called_once()
        self.driver.check_desktop.side_effect = None
        self.backend.refresh()
        self.driver.button.assert_called_with(1, False, None)
        self.assertEqual(self.driver.button.call_count, 2)

    def test_local_hold_and_failed_release_block_input(self):
        self.driver.buttons.return_value = 2
        self.assert_error(10, self.backend.apply, 0, 0, 2, 0)
        self.driver.move.assert_not_called()
        self.driver.button.assert_not_called()
        self.driver.buttons.return_value = 0
        self.backend.apply(0, 0, 2, 0)
        self.driver.button.side_effect = OSError("refused")
        self.assert_error(10, self.backend.release)
        self.assert_error(10, self.backend.apply, 1, 2, 0, 0)
        self.driver.move.assert_called_once()
        self.driver.button.side_effect = None
        self.backend.refresh()
        self.driver.button.assert_called_with(2, False, None)


class NativeAdapterTests(unittest.TestCase):
    def test_mac_scaled_bounds_drag_and_lock(self):
        q = Mock(kCGMouseButtonLeft=0, kCGMouseButtonRight=1, kCGMouseButtonCenter=2,
                 kCGSessionOnConsoleKey="console", kCGSessionLoginDoneKey="logged")
        q.CGGetActiveDisplayList.return_value = (0, (99,), 1)
        q.CGDisplayBounds.return_value = SimpleNamespace(
            origin=SimpleNamespace(x=-1440, y=-900), size=SimpleNamespace(width=1440, height=900))
        q.CGDisplayModeGetPixelWidth.return_value = 2880
        q.CGDisplayModeGetPixelHeight.return_value = 1800
        q.CGDisplayIsInMirrorSet.return_value = False
        with patch.dict(sys.modules, {"Quartz": q}):
            mac = d._Quartz()
        screen, = mac.screens()
        self.assertEqual(screen.point(4095, 4095), (-1, -1))
        self.assertEqual(screen.signature[:2], (2880, 1800))
        q.CGSessionCopyCurrentDictionary.return_value = {"console": True, "logged": True,
                                                         "CGSSessionScreenIsLocked": True}
        with self.assertRaises(d.DisplayError):
            mac.check_desktop()
        q.CGSessionCopyCurrentDictionary.return_value["CGSSessionScreenIsLocked"] = False
        q.CGPreflightPostEventAccess.return_value = False
        with self.assertRaises(d.DisplayError):
            mac.check_desktop()
        q.CGEventPost.assert_not_called()
        q.CGPreflightPostEventAccess.return_value = True
        mac.check_desktop()
        mac.move((-1, -1), 2)
        q.CGEventCreateMouseEvent.assert_called_with(None, q.kCGEventRightMouseDragged, (-1, -1), 1)
        q.CGEventGetLocation.return_value = SimpleNamespace(x=-1, y=-1)
        mac.move((-1, -1), 2)
        q.CGEventCreateMouseEvent.assert_called_once()
        mac.button(4, True, (-1, -1))
        q.CGEventCreateMouseEvent.assert_called_with(None, q.kCGEventOtherMouseDown, (-1, -1), 2)
        mac.scroll(-3, (-1, -1))
        q.CGEventCreateScrollWheelEvent2.assert_called_once_with(None, q.kCGScrollEventUnitLine,
                                                               1, -3, 0, 0)

    def test_x11_only_on_local_unlocked_session(self):
        for env in ({"XDG_SESSION_TYPE": "wayland", "DISPLAY": ":0"},
                    {"WAYLAND_DISPLAY": "wayland-0", "DISPLAY": ":1"},
                    {"DISPLAY": "localhost:10.0"}, {}):
            with self.assertRaisesRegex(d.DisplayError, "硬件模式"):
                d._x_display(env)
        x = d._X11.__new__(d._X11)
        x._name = d._x_display({"DISPLAY": ":0.0"})
        x._root = SimpleNamespace()
        state = dict(Type="x11", Remote=False, Active=True, User=(1000, "/user"),
                     LockedHint=False, Display=":0")
        x._session_state = Mock(return_value=state)
        with patch.object(d.os, "getuid", return_value=1000, create=True):
            x.check_desktop()
            for change in (dict(Remote=True), dict(Active=False), dict(LockedHint=True),
                           dict(Display=":1"), dict(Type="wayland")):
                x._session_state.return_value = dict(state, **change)
                with self.assertRaises(d.DisplayError):
                    x.check_desktop()

    def test_x11_absolute_motion_buttons_and_wheel(self):
        x = d._X11.__new__(d._X11)
        x.X = SimpleNamespace(MotionNotify=6, ButtonPress=4, ButtonRelease=5)
        x._fake, x._display, x._root, x._error = Mock(), Mock(), Mock(), None
        x.move((100, 42), 1)
        x._fake.assert_called_once_with(x._display, 6, root=x._root, x=100, y=42)
        x._fake.reset_mock()
        x.button(2, True, None)
        x.button(4, False, None)
        x.scroll(-1, None)
        self.assertEqual(x._fake.call_args_list, [call(x._display, 4, 3), call(x._display, 5, 2),
                                                 call(x._display, 4, 5), call(x._display, 5, 5)])

    def test_win32_layout_and_mouse_input_abi(self):
        self.assertEqual(ctypes.sizeof(d._Path), 72)
        self.assertEqual(ctypes.sizeof(d._Mode), 64)
        self.assertEqual(ctypes.sizeof(d._Input), 40 if ctypes.sizeof(ctypes.c_void_p) == 8 else 28)
        if sys.platform == "win32":
            self.assertEqual(ctypes.sizeof(d._Name), 420)

        def sizes(flags, count, size):
            count._obj.value = size._obj.value = 1
            return 0

        def config(flags, count, paths, size, modes, unused):
            paths[0].target.available = 1
            modes[0].kind, modes[0].x, modes[0].y = 1, -2560, 100
            modes[0].width, modes[0].height = 2560, 1440
            return 0

        win = d._Windows.__new__(d._Windows)
        win._sizes, win._config, win._name = sizes, config, Mock(return_value=0)
        win._monitor = Mock(return_value=4)

        def scale(monitor, value):
            value._obj.value = 150
            return 0

        win._scale = scale
        screen, = win.screens()
        self.assertEqual(screen.point(4095, 0), (-1, 100))
        self.assertEqual(screen.signature[-1], 150)
        results = []

        def send(count, event, size):
            mouse = event._obj.mouse
            results.append((mouse.flags, ctypes.c_int32(mouse.data).value))
            return 1

        win._send = send
        for bit in (1, 2, 4):
            win.button(bit, True, None)
            win.button(bit, False, None)
        win.scroll(-2, None)
        self.assertEqual(results, [(2, 0), (4, 0), (8, 0), (16, 0), (32, 0), (64, 0),
                                   (0x0800, -240)])


if __name__ == "__main__":
    unittest.main()
