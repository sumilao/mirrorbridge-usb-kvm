"""Offline protocol and HID tests. Always install a fake hid module before I/O."""

from queue import Empty, Queue
import struct
import sys
import threading
import unittest
from unittest.mock import Mock, patch

from jingqiao.target import Session, TargetWorker, list_devices


def frame(op, seq=0, x=2048, y=0, buttons=0, wheel=0, sid=0xFC0000C2):
    return struct.pack("<4sIHHHBb", b"JQ\x01" + bytes([op]), sid, seq, x, y, buttons, wheel)


class Backend:
    def __init__(self):
        self.size = (1920, 1080)
        self.calls = []
        self.threads = set()
        self.released = threading.Event()
        self.closed = threading.Event()
        self.failure = None

    def refresh(self):
        self.threads.add(threading.get_ident())
        return self.size

    def apply(self, x, y, buttons, wheel):
        self.threads.add(threading.get_ident())
        if self.failure:
            raise self.failure
        self.calls.append((x, y, buttons, wheel))

    def release(self):
        self.threads.add(threading.get_ident())
        self.released.set()

    def close(self):
        self.threads.add(threading.get_ident())
        self.closed.set()


class SessionTests(unittest.TestCase):
    def setUp(self):
        self.backend = Backend()
        self.session = Session(self.backend)

    def test_wire_vectors_and_drag(self):
        receive = self.session.receive
        self.assertEqual(receive(frame(1), 0), bytes.fromhex(
            "4a 51 01 81 c2 00 00 fc 00 00 80 07 38 04 00 00"))
        self.assertFalse(self.backend.calls)
        self.assertEqual(receive(frame(2), 0), frame(0x82))
        self.assertEqual(receive(frame(4, 1, buttons=1), .01), frame(0x84, 1))
        self.assertIsNone(receive(frame(3, 8, 4095, 321, 1), .02))
        self.assertEqual(receive(frame(4, 9, buttons=1, wheel=-12), .03), frame(0x84, 9))
        self.assertEqual(receive(frame(5, 10, buttons=1), .04), frame(0x85, 10))
        self.assertEqual(self.backend.calls, [
            (2048, 0, 0, 0), (2048, 0, 1, 0), (4095, 321, 1, 0), (2048, 0, 1, -12)])
        self.assertIsNone(receive(frame(6, 11), .05))
        self.assertTrue(self.backend.released.is_set())
        self.assertFalse(self.session.active)
        self.assertEqual(receive(frame(2), .1)[14], 4)

    def test_ordering_busy_and_timeout(self):
        receive = self.session.receive
        receive(frame(2), 0)
        self.assertEqual(receive(frame(2, sid=8), .1)[14], 5)
        self.assertEqual(receive(frame(4, 1, sid=8), .1)[14], 3)
        self.assertIsNone(receive(frame(6, sid=8), .1))
        for seq in (32767, 65534, 65535, 0):
            self.assertEqual(receive(frame(5, seq), .25)[14], 0)
        for seq in (0, 32768, 65535):
            self.assertIsNone(receive(frame(4, seq, buttons=1), .65))
        self.assertEqual(len(self.backend.calls), 1)
        self.session.tick(.749)
        self.assertTrue(self.session.active)
        self.session.tick(.75)
        self.assertFalse(self.session.active)
        self.assertTrue(self.backend.released.is_set())
        self.assertEqual(receive(frame(2, sid=8), .8)[14], 0)
        self.session.enabled = False
        self.assertEqual(receive(frame(1), .9)[14], 2)
        self.assertFalse(self.session.active)

    def test_invalid_and_unsupported_requests(self):
        for data in (b"", frame(2)[:15], frame(0), frame(0x82), frame(2, sid=0),
                     b"KQ" + frame(2)[2:], b"JQ\x02" + frame(2)[3:]):
            self.assertIsNone(self.session.receive(data))
        self.assertFalse(self.backend.calls)
        for bad in (frame(4, 1, buttons=3), frame(4, 1, buttons=8), frame(3, 1, buttons=1),
                    frame(3, 1, x=4096), frame(3, 1, y=4096), frame(4, 1, wheel=-13),
                    frame(4, 1, buttons=1, wheel=1), frame(5, 1, buttons=1)):
            with self.subTest(bad=bad):
                backend = Backend()
                session = Session(backend)
                session.receive(frame(2), 0)
                self.assertEqual(session.receive(bad, .1)[14], 4)
                self.assertTrue(backend.released.is_set())
                self.assertEqual(len(backend.calls), 1)

    def test_backend_errors_and_screen_changes(self):
        for code in range(5, 13):
            backend = Backend()
            backend.failure = RuntimeError("pointer")
            backend.failure.code = code
            session = Session(backend)
            self.assertEqual(session.receive(frame(2))[14], code if 6 <= code <= 11 else 9)
            self.assertFalse(session.active)
            self.assertTrue(backend.released.is_set())
        self.session.receive(frame(2), 0)
        self.session.receive(frame(5, 1), .4)
        self.session.receive(frame(5, 2), .8)
        self.backend.size = (1280, 720)
        self.session.tick(1.0)
        self.assertTrue(self.backend.released.is_set())
        self.assertFalse(self.session.active)

    def test_refuse_reentry_until_release_is_safe(self):
        self.session.receive(frame(2), 0)
        self.session.receive(frame(4, 1, buttons=1), .1)
        locked = RuntimeError("locked")
        locked.code = 6
        with patch.object(self.backend, "release", side_effect=locked):
            self.session.receive(frame(6, 2), .2)
            self.assertEqual(self.session.receive(frame(2, sid=7), .3)[14], 6)
            self.assertFalse(self.session.active)
            self.assertEqual(len(self.backend.calls), 2)
        self.assertEqual(self.session.receive(frame(2, sid=8), .4)[14], 0)
        self.assertTrue(self.backend.released.is_set())

    def test_display_error_during_active_session(self):
        self.session.receive(frame(2), 0)
        self.session.receive(frame(5, 1), .4)
        self.session.receive(frame(5, 2), .8)
        self.backend.size = (1366, 768)
        self.assertEqual(self.session.receive(frame(5, 3), 1.05)[14], 9)
        self.assertFalse(self.session.active)
        self.assertTrue(self.backend.released.is_set())


def device(path=b"custom", **fields):
    return dict({"vendor_id": 0x1A86, "product_id": 0xE129, "path": path,
                 "interface_number": 3, "usage_page": 0xFFA0, "usage": 1}, **fields)


class HidTests(unittest.TestCase):
    def setUp(self):
        self.backend = Backend()
        self.hid = Mock()
        self.hid.enumerate.return_value = [device()]
        mock_hid = patch.dict(sys.modules, {"hid": self.hid, "hidraw": self.hid})
        mock_hid.start()
        self.addCleanup(mock_hid.stop)
        self.usb = self.hid.device.return_value
        self.reads, self.writes = Queue(), Queue()
        self.usb.read.side_effect = self._read
        self.usb.write.side_effect = self._write
        self.worker = TargetWorker(b"custom", self.backend, Mock())
        self.addCleanup(self.worker.stop)

    def _read(self, size, timeout_ms):
        try:
            data = self.reads.get(timeout=timeout_ms / 1000)
        except Empty:
            return []
        if isinstance(data, Exception):
            raise data
        return list(data[:size])

    def _write(self, data):
        self.writes.put(data)
        return len(data)

    def test_only_custom_collection(self):
        self.hid.enumerate.return_value = [
            device(), device(), device(b"mac", interface_number=-1),
            device(b"linux", usage_page=0, usage=0), device(b"hid&mi_03#1", interface_number=-1),
            device(b"hid&mi_02#1", interface_number=-1), device(b"mouse", interface_number=2),
            device(b"keyboard", usage_page=1, usage=6), device(b"shared"),
            device(b"shared", usage_page=1, usage=2), device(b"foreign", vendor_id=4),
            device(b"mode3", product_id=0xE429), device(b"other", usage=2),
            device(b"unknown", interface_number=-1, usage_page=0, usage=0)]
        self.assertEqual([path for _, path in list_devices()],
                         [b"custom", b"mac", b"linux", b"hid&mi_03#1"])
        self.hid.enumerate.assert_called_once_with(0x1A86, 0xE129)
        self.hid.device.assert_not_called()
        # Reused path after the UI populated its list.
        self.hid.enumerate.return_value = [device(interface_number=0, usage_page=1, usage=6)]
        self.worker.start()
        self.assertTrue(self.backend.closed.wait(1))
        self.hid.device.assert_not_called()

    def test_both_input_shapes_and_unplug(self):
        self.worker.start()
        for malformed in (b"\x10" + frame(2)[:5], b"\x40" + frame(2), b"\x01\x10" + frame(2)):
            self.reads.put(malformed)
        for prefix in (b"", b"\0"):
            self.reads.put(prefix + b"\x10" + frame(1) + bytes(47))
            self.assertEqual(self.writes.get(timeout=1),
                             b"\0\x10" + frame(0x81, x=1920, y=1080) + bytes(47))
        self.reads.put(b"\x10" + frame(2))
        self.reads.put(b"\x10" + frame(4, 1, buttons=1))
        self.reads.put(OSError("unplugged"))
        self.assertTrue(self.backend.closed.wait(1))
        self.worker.stop()
        self.usb.open_path.assert_called_once_with(b"custom")
        self.usb.close.assert_called_once()
        self.assertEqual(self.backend.calls, [(2048, 0, 0, 0), (2048, 0, 1, 0)])
        self.assertTrue(self.backend.released.is_set())
        self.assertEqual(len(self.backend.threads), 1)
        self.assertNotIn(threading.get_ident(), self.backend.threads)

    def test_write_error(self):
        self.usb.write.side_effect = lambda data: 4
        self.reads.put(b"\x10" + frame(2))
        self.worker.start()
        self.assertTrue(self.backend.closed.wait(1))
        self.assertTrue(self.backend.released.is_set())

    def test_stop_during_drag_and_close_error(self):
        notifications = []
        self.worker = TargetWorker(b"custom", self.backend, notifications.append)
        self.addCleanup(self.worker.stop)
        self.reads.put(b"\x00\x10" + frame(2))
        self.reads.put(b"\x00\x10" + frame(4, 1, buttons=1))
        with patch.object(self.backend, "close", side_effect=OSError("closed")):
            self.worker.start()
            self.writes.get(timeout=1)
            self.writes.get(timeout=1)
            self.worker.stop()
        self.assertTrue(self.backend.released.is_set())
        self.assertIn("closed", notifications[-1])
        self.usb.close.assert_called_once()

    def test_blocking_write_does_not_block_release(self):
        unblock = threading.Event()
        self.addCleanup(unblock.set)
        self.usb.write.side_effect = lambda data: 65 if unblock.wait(2) else -1
        self.reads.put(b"\x10" + frame(2))
        self.worker.start()
        self.assertTrue(self.backend.released.wait(1))
        unblock.set()
        self.worker.stop()
        self.assertTrue(self.backend.closed.is_set())
        self.usb.close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
