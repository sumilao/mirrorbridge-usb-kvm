"""Deterministic, hardware-free tests of the serial engine and the JQ peer."""

import itertools
import struct
import unittest
from unittest.mock import patch

from jingqiao.controller import ABSOLUTE, ASSIST, RELATIVE, Decoder, Engine
from jingqiao.target import Session, _decode, _encode


INFO = bytes.fromhex("57 ab 00 01 00 03")
ONLINE = bytes.fromhex("57 ab 00 81 08 38 01 00 00 00 00 00 00 c4")
OFFLINE = bytes.fromhex("57 ab 00 81 08 38 00 00 00 00 00 00 00 c3")
ACK = bytes.fromhex("57 ab 00 86 01 00 89")
KEY = bytes.fromhex("02 00 04 00 00 00 00 00")
DOWN = bytes.fromhex("57 ab 00 02 08 02 00 04 00 00 00 00 00 12")
UP = bytes.fromhex("57 ab 00 02 08 00 00 00 00 00 00 00 00 0c")


def packet(cmd, data):
    # Independent from controller.frame, including the unsigned checksum.
    raw = b"\x57\xab\0" + bytes([cmd, len(data)]) + data
    return raw + bytes([sum(raw) % 256])


class Screen:
    def __init__(self):
        self.events = []
        self.buttons = 0
        self.failure = None

    def refresh(self):
        return 1920, 1080

    def apply(self, x, y, buttons, wheel):
        if self.failure:
            raise self.failure
        self.events.append((x, y, buttons, wheel))
        self.buttons = buttons

    def release(self):
        self.buttons = 0


class Cable:
    """A fake CH9329 between the production Engine and Session.

    One step advances simulated time, services at most one UART write, and
    delivers split responses. HID replies can be held back independently of
    the chip ACK. No thread, sleep, serial port or actual hid module is used.
    """

    def __init__(self, mode=ASSIST):
        self.ms = 0
        self.screen = Screen()
        self.peer = Session(self.screen)
        self.engine = Engine(mode, 57600, clock=self.clock)
        self.writes = []
        self.rx = bytearray()
        self.hold = False
        self.late = []

    def clock(self):
        return self.ms / 1000

    def write(self, raw):
        cmd, data = raw[3], raw[5:-1]
        if raw != packet(cmd, data):
            raise AssertionError(f"Invalid UART write {raw!r}")
        self.writes.append(raw)
        if cmd == 1:
            self.rx.extend(ONLINE)
        elif cmd in (2, 4, 5):
            self.rx.extend(packet(cmd | 128, b"\0"))
        elif cmd == 6:
            self.rx.extend(ACK)
            report = bytes([len(data)]) + data.ljust(63, b"\0")
            response = self.peer.receive(_decode(report), self.clock())
            if response is not None:
                reply = packet(0x87, _decode(_encode(response)))
                if self.hold:
                    self.late.append(reply)
                else:
                    self.rx.extend(reply)
        else:
            raise AssertionError(f"Unexpected serial command {cmd}")
        return len(raw)

    def step(self, ms=8, closing=False):
        self.ms += ms
        self.peer.tick(self.clock())
        self.engine.step(self.write, closing=closing)
        if self.rx:
            for part in (self.rx[:1], self.rx[1:5], self.rx[5:]):
                self.engine.receive(part)
            self.rx.clear()

    def connect(self):
        self.step()
        if self.engine.mode == ASSIST:
            self.step()
        return self.engine

    def jq_ops(self):
        return [raw[8] for raw in self.writes if raw[3] == 6]


class ControllerTests(unittest.TestCase):
    def setUp(self):
        ids = patch("jingqiao.controller.secrets.randbelow", side_effect=itertools.count(0xfc0000c1))
        ids.start()
        self.addCleanup(ids.stop)

    def test_no_keyboard_or_pointer_before_matching_placement(self):
        c = Cable()
        e = c.engine
        c.step()
        self.assertEqual(c.writes, [INFO])
        self.assertFalse(e.ready)
        self.assertFalse(e.begin(1, 0, 0, (10, 10)))
        c.hold = True
        c.step()
        self.assertFalse(e.ready)  # 0x86 alone does not confirm the helper.
        e.receive(c.late.pop())
        self.assertTrue(e.ready)
        self.assertTrue(e.begin(1, 123, 456, (1920, 1080)))
        c.step()
        good = c.late.pop()
        for offset in (0, 2, 4, 8, 10, 12, 15):
            wrong = bytearray(good[5:-1])
            wrong[offset] ^= 1
            e.receive(packet(0x87, wrong))
            self.assertFalse(e.confirmed)
        e.keyboard(KEY)
        e.pointer(300, 300, 1, 0)
        c.step()
        self.assertEqual(c.jq_ops(), [1, 2])
        self.assertEqual(c.screen.events, [(123, 456, 0, 0)])
        self.assertNotIn(DOWN, c.writes)
        e.receive(good)
        self.assertTrue(e.confirmed)
        e.keyboard(KEY)
        c.step()
        e.release()
        e.release()
        c.step(closing=True)
        c.step(closing=True)
        self.assertEqual(c.writes[-3:-1], [DOWN, UP])
        self.assertEqual(c.jq_ops(), [1, 2, 6])
        self.assertFalse(c.peer.active)
        self.assertTrue(all(p[3] in (1, 2, 6) for p in c.writes))

    def test_keyboard_only_release_does_not_add_a_mouse_report(self):
        for mode in (ASSIST, RELATIVE, ABSOLUTE):
            with self.subTest(mode=mode):
                c = Cable(mode)
                e = c.connect()
                e.begin(7, 512, 896, (1920, 1080))
                c.step()
                start = len(c.writes)
                e.keyboard(KEY)
                c.step()
                e.keyboard(bytes(8))
                e.keyboard(KEY)  # Cancel the entire unsent repeat on focus loss.
                e.release()
                for _ in range(3):
                    c.step(closing=True)
                self.assertEqual(c.writes[start:start + 2], [DOWN, UP])
                rest = c.writes[start + 2:]
                if mode == ASSIST:
                    self.assertEqual([(p[3], p[8]) for p in rest], [(6, 6)])
                else:
                    self.assertEqual(rest, [])

    def test_drag_through_real_session_and_watchdogs(self):
        c = Cable()
        e = c.connect()
        e.begin(3, 310, 500, (1920, 1080))
        c.step()
        e.pointer(100, 100, 1, 0)
        c.step()
        for i in range(1200):
            e.pointer(i, i, 1, 0)
            c.step()
        c.step()
        self.assertTrue(c.peer.active and e.confirmed)
        self.assertGreater(len(c.screen.events), 1000)
        self.assertEqual(c.screen.events[-1], (1199, 1199, 1, 0))
        self.assertIn(5, c.jq_ops())  # Heartbeats survive continuous mouse input.
        self.assertGreater(c.writes.count(INFO), 3)
        e.pointer(1200, 1100, 6, -3)
        for _ in range(6):
            c.step()
        self.assertEqual([event[2:] for event in c.screen.events[-4:]],
                         [(0, 0), (2, 0), (6, 0), (6, -3)])
        e.release()
        c.step()
        self.assertEqual(c.screen.buttons, 0)
        self.assertFalse(c.peer.active)
        self.assertFalse(e.failure)

    def test_timeout_releases_and_rejects_stale_replies(self):
        c = Cable()
        e = c.connect()
        e.begin(1, 1, 2, (800, 600))
        c.step()
        c.hold = True
        e.pointer(3, 4, 1, 0)
        c.step()
        e.keyboard(KEY)
        c.step()
        self.assertEqual(c.screen.buttons, 1)
        e.pointer(100, 110, 1, 0)  # Must never leave the queue after timeout.
        c.step(490)
        self.assertEqual(c.writes[-1], UP)
        self.assertFalse(e.ready or e.epoch or e.confirmed)
        self.assertIn("超时", e.failure)
        c.step()
        self.assertEqual(c.jq_ops()[-1], 6)
        self.assertEqual(c.screen.buttons, 0)
        self.assertEqual(len(c.screen.events), 2)
        e.receive(c.late[0])
        self.assertFalse(e.ready)
        c.hold = False
        c.step(1010)
        c.step()
        self.assertTrue(e.ready)
        self.assertTrue(e.failure)
        e.begin(2, 5, 6, (800, 600))
        e.receive(c.late[0])
        self.assertFalse(e.confirmed)
        c.step()
        self.assertTrue(e.confirmed)
        self.assertFalse(e.failure)
        self.assertFalse(any(raw[3] in (4, 5) for raw in c.writes))

    def test_rapid_reentry_does_not_queue_unsent_sessions(self):
        c = Cable()
        e = c.connect()
        e.begin(1, 1, 2, (800, 600))
        c.step()
        first_id = e.session
        e.release()
        for epoch in range(2, 120):
            self.assertTrue(e.begin(epoch, epoch, 0, (800, 600)))
            e.release()
        self.assertTrue(e.begin(120, 800, 500, (800, 600)))
        c.step()
        self.assertEqual(c.writes[-1][8], 6)
        self.assertEqual(int.from_bytes(c.writes[-1][9:13], "little"), first_id)
        c.step()
        self.assertEqual(c.jq_ops(), [1, 2, 6, 2])
        self.assertTrue(c.peer.active and e.confirmed)
        self.assertEqual(c.screen.events, [(1, 2, 0, 0), (800, 500, 0, 0)])

    def test_disconnect_invalidates_even_an_unanswered_first_probe(self):
        c = Cable()
        c.hold = True
        e = c.connect()
        old = c.late.pop()
        e.receive(OFFLINE + ONLINE + old)
        self.assertFalse(e.ready)
        c.hold = False
        c.step(1010)
        self.assertTrue(e.ready)
        self.assertEqual(c.jq_ops(), [1, 1])

    def test_backend_rejection_does_not_fall_back_to_hardware_mouse(self):
        c = Cable()
        e = c.connect()
        c.screen.failure = RuntimeError("cursor clipped")
        c.screen.failure.code = 8
        e.begin(1, 0, 4095, (800, 600))
        c.step()
        self.assertFalse(e.confirmed or e.epoch or e.ready)
        self.assertIn("8", e.failure)
        e.keyboard(KEY)
        e.pointer(400, 501, 1, 0)
        c.step()
        self.assertFalse(any(raw[3] in (2, 4, 5) for raw in c.writes))

    def test_absolute_drag_release_uses_final_position_not_scroll(self):
        c = Cable(ABSOLUTE)
        e = c.connect()
        e.begin(1, 0, 0, (1920, 1080))
        c.step()
        e.pointer(0x234, 0xaef, 2, 1)
        c.step()
        e.pointer(99, 99, 2, 0)
        e.release()
        c.step()
        self.assertEqual(c.writes[1:], [
            bytes.fromhex("57 ab 00 04 07 02 00 00 00 00 00 00 0f"),
            bytes.fromhex("57 ab 00 04 07 02 02 34 02 ef 0a 01 41"),
            bytes.fromhex("57 ab 00 04 07 02 00 34 02 ef 0a 00 3e")])

    def test_relative_split_and_neutral_release(self):
        c = Cable(RELATIVE)
        e = c.connect()
        e.begin(2, 400, 500, (4095, 4095))
        c.step()
        self.assertEqual(c.writes, [INFO])
        e.pointer(396, 505, 1, -1)
        c.step()
        self.assertEqual(c.writes[-1], bytes.fromhex("57 ab 00 05 05 01 01 fc 05 ff 0e"))
        e.pointer(904, 124, 1, 0)
        for _ in range(4):
            c.step()
        moves = [struct.unpack("<BBbbb", p[5:-1]) for p in c.writes[2:]]
        self.assertEqual(sum(move[2] for move in moves), 508)
        self.assertEqual(sum(move[3] for move in moves), -381)
        self.assertTrue(all((m[0], m[1], m[4]) == (1, 1, 0) for m in moves))
        e.receive(OFFLINE)
        c.step()
        self.assertFalse(e.ready or e.epoch)
        self.assertEqual(c.writes[-1], bytes.fromhex("57 ab 00 05 05 01 00 00 00 00 0d"))

    def test_receive_noise_split_bad_checksum_and_errors(self):
        decoder = Decoder()
        noise = b"garbage" + INFO + b"\x57\xab\0\x87\x41" + ONLINE[:-1] + b"\x00"
        self.assertEqual(list(decoder.feed(noise + ONLINE[:4])), [])
        self.assertEqual(list(decoder.feed(ONLINE[4:] + ACK)),
                         [(0x81, ONLINE[5:-1]), (0x86, b"\0")])
        c = Cable()
        for cmd in [0x82, 0x84, 0x85, 0xc1, 0xc2, 0xc4, 0xc5, 0xc6]:
            with self.subTest(cmd=cmd), self.assertRaises(OSError):
                c.engine.receive(packet(cmd, b"\x01"))
        with self.assertRaises(OSError):
            c.engine.step(lambda data: len(data) - 1)

    def test_poll_retry_budget_and_pacing(self):
        c = Cable()
        e = c.engine
        for _ in range(3):
            e.step(lambda raw: c.writes.append(raw) or len(raw))
            c.ms += 1501
        self.assertEqual(c.writes, [INFO] * 3)
        with self.assertRaises(OSError):
            e.step(c.write)
        c = Cable()
        c.step(0)
        c.step(4)
        self.assertEqual(c.writes, [INFO])
        c.step(2)
        self.assertEqual(c.jq_ops(), [1])


if __name__ == "__main__":
    unittest.main()
