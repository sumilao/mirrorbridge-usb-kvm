"""Local serial controller. The wire format matches Sources/Wire.swift and Helper.swift."""
from collections import deque
from dataclasses import dataclass
import os
import secrets
import struct
import threading
import time

HEADER = b'\x57\xab\x00'
JQ = struct.Struct('<2sBBIHHHBb')
PROBE, BEGIN, MOTION, ACTION, PULSE, END = range(1, 7)
ABSOLUTE, RELATIVE, ASSIST = 'absolute', 'relative', 'assistant'
ERRORS = ('', '采集屏不可用', '助手已暂停', '会话过期', '助手拒绝操作', '会话忙',
          '本机桌面未解锁或已切换', '系统拒绝定位', '指针活动范围受限或已被移动',
          '屏幕布局变化或不可用', '系统拒绝点击', '无法复核指针位置')
KEYS_UP = bytes(8)


def frame(cmd, payload=b''):
    if len(payload) > 64:
        raise ValueError('载荷过长')
    body = HEADER + bytes([cmd, len(payload)]) + payload
    return body + bytes([sum(body) & 255])


class Decoder:
    def __init__(self):
        self.buffer = bytearray()

    def feed(self, data):
        buf = self.buffer
        buf.extend(data)
        while len(buf) >= 5:
            if not buf.startswith(HEADER) or buf[3] < 128 or buf[4] > 64:
                del buf[0]
                continue
            size = buf[4] + 6
            if len(buf) < size:
                return
            if (sum(buf[:size-1]) & 255) != buf[size-1]:
                del buf[0]
                continue
            reply = buf[3], bytes(buf[5:size-1])
            del buf[:size]
            yield reply


def jq(op, sid, sequence=0, x=0, y=0, buttons=0, wheel=0):
    return JQ.pack(b'JQ', 1, op, sid, sequence, x, y, buttons, wheel)


def absolute(x, y, buttons, wheel=0):
    return struct.pack('<BBHHb', 2, buttons, x, y, wheel)


def relative(dx, dy, buttons, wheel=0):
    return struct.pack('<BBbbb', 1, buttons, dx, dy, wheel)


@dataclass(frozen=True)
class Status:
    ready: bool
    active: int
    confirmed: bool
    text: str
    failure: str


class Engine:
    """Single-owner state machine, stepped by the I/O thread or an offline fake."""
    def __init__(self, mode, baud, clock=time.monotonic):
        if mode not in (ASSIST, ABSOLUTE, RELATIVE):
            raise ValueError('未知鼠标模式')
        self.mode, self.baud, self.clock = mode, baud, clock
        self.decoder = Decoder()
        self.pending = deque()
        self.cleanup = deque()
        self.next_write = 0
        self.last_info = self.last_probe = -1e9
        self.last_reply = self.last_pulse = -1e9
        self.probe_id = self.session = self.sequence = 0
        self.sent_begin = False
        self.epoch = 0
        self.usb = self.ready = self.confirmed = False
        self.keys = KEYS_UP
        self.held_mouse = None
        self.buttons = 0
        self.position = (0, 0)
        self.scale = (1920, 1080)
        self.speed = 1.
        self.carry = (0., 0.)
        self.info_count = 0
        self.text = '正在查询 CH9329'
        self.failure = ''

    def status(self):
        return Status(self.ready, self.epoch, self.confirmed, self.text, self.failure)

    def _queue(self, cmd, data=b'', move=False):
        # Adjacent absolute positions can collapse. Never cross a button, key,
        # scroll or session barrier, or drop a relative delta as if absolute.
        if move and self.pending and self.pending[-1][2] and cmd in (4, 6):
            self.pending.pop()
        if len(self.pending) >= 48:
            self._fail('输入队列积压，已释放')
            return False
        self.pending.append((cmd, data, move))
        return True

    def _helper(self, op, x=0, y=0, wheel=0):
        self.sequence = (self.sequence + 1) & 65535
        self._queue(6, jq(op, self.session, self.sequence, x, y, self.buttons, wheel), op == MOTION)

    def begin(self, epoch, x, y, scale, speed=1.0):
        if not self.ready or self.epoch or not epoch:
            return False
        self.epoch, self.position, self.scale, self.speed = epoch, (x, y), scale, speed
        self.carry = (0., 0.)
        self.buttons = self.sequence = self.probe_id = 0
        if self.mode == ASSIST:
            self.session = secrets.randbelow(0xffffffff) + 1
            self.last_reply = self.last_pulse = self.clock()
            self._queue(6, jq(BEGIN, self.session, 0, x, y))
        else:
            self.confirmed = True
            self.failure = ''
            if self.mode == ABSOLUTE:
                self._queue(4, absolute(x, y, 0), True)
        return True

    def pointer(self, x, y, buttons, wheel):
        if not self.confirmed or not self.epoch:
            return
        if not (0 <= x <= 4095 and 0 <= y <= 4095 and 0 <= buttons <= 7):
            return
        wheel = max(-12, min(12, wheel))
        change = self.buttons ^ buttons
        if not change and not wheel and (x, y) == self.position:
            return
        if self.mode == ASSIST:
            # JQ permits one button transition OR one wheel step per action.
            for bit in (1, 2, 4):
                if change & bit:
                    self.buttons ^= bit
                    self._helper(ACTION, x, y)
                    if not self.epoch:
                        return
            if wheel or not change:
                self._helper(ACTION if wheel else MOTION, x, y, wheel)
        elif self.mode == ABSOLUTE:
            self._queue(4, absolute(x, y, buttons, wheel), not (change or wheel))
        else:
            delta = [(p - q) * k * self.speed / 4095 + r for p, q, k, r in
                     zip((x, y), self.position, self.scale, self.carry)]
            dx, dy = map(round, delta)
            self.carry = (delta[0] - dx, delta[1] - dy)
            # Bound latency on a fast swipe. Split long moves, preserve direction.
            steps = min(8, max(1, (max(abs(dx), abs(dy)) + 126) // 127))
            for n in range(steps, 0, -1):
                a, b = [max(-127, min(127, round(v / n))) for v in (dx, dy)]
                if a or b or (n == 1 and (change or wheel)):
                    if not self._queue(5, relative(a, b, buttons if n == 1 else self.buttons,
                                                   wheel if n == 1 else 0), n > 1 or not (change or wheel)):
                        return
                dx, dy = dx-a, dy-b
        if self.epoch:
            self.buttons, self.position = buttons, (x, y)

    def keyboard(self, report):
        if self.epoch and self.confirmed and len(report) == 8:
            self._queue(2, bytes(report))

    def release(self):
        # Cancel all unsent user input, never a release from an earlier epoch.
        self.pending.clear()
        if self.keys != KEYS_UP:
            self.cleanup.append((2, KEYS_UP))
            self.keys = KEYS_UP
        if self.held_mouse is not None:
            self.cleanup.append(self.held_mouse)
            self.held_mouse = None
        if self.session and self.sent_begin:
            self.cleanup.append((6, jq(END, self.session, (self.sequence+1) & 65535)))
        self.sent_begin = False
        self.epoch = self.session = self.buttons = 0
        self.confirmed = False

    def _fail(self, reason):
        self.failure = reason
        self.release()
        self.ready = False
        self.probe_id = 0
        self.last_probe = self.clock()

    def receive(self, data):
        now = self.clock()
        for cmd, payload in self.decoder.feed(data):
            if cmd == 0x81 and len(payload) == 8 and payload[1] in (0, 1):
                self.info_count = 0
                if not self.usb and payload[1]:
                    self.last_probe = -1e9
                self.usb = bool(payload[1])
                if not self.usb:
                    self.probe_id = 0
                    if self.ready or self.epoch:
                        self._fail('目标端 USB 已断开')
                    self.text = '请连接被控电脑的 USB 端'
                elif self.mode != ASSIST:
                    self.ready = True
                    self.text = 'USB 键鼠已就绪'
                elif not self.ready:
                    self.text = '等待被控助手'
                continue
            if cmd == 0x87 and self.mode == ASSIST and self.usb and len(payload) >= 16:
                magic, version, op, sid, seq, x, y, code, last = JQ.unpack_from(payload)
                if magic != b'JQ' or version != 1 or op not in range(129, 135) or not sid or last or code >= len(ERRORS):
                    continue
                op &= 127
                if op == PROBE:
                    if self.epoch or sid != self.probe_id or seq or now - self.last_probe >= .75:
                        continue
                    self.probe_id = 0
                    self.ready = not code and x > 0 and y > 0
                    self.last_reply = now
                    self.text = (f'助手在线  ·  {x} × {y}  ·  {round((now-self.last_probe)*1000)} ms'
                                 if self.ready else ERRORS[code] or '屏幕尺寸无效')
                elif sid == self.session:
                    if code:
                        self._fail(f'{ERRORS[code]}（{code}）')
                    elif op == BEGIN and not self.confirmed and seq == 0 and self.position == (x, y):
                        self.confirmed, self.failure = True, ''
                        self.last_reply = now
                    elif op in (PULSE, ACTION) and self.confirmed and (self.sequence-seq) & 65535 < 128:
                        self.last_reply = now
            elif cmd in (0x82, 0x84, 0x85) and payload == b'\x00':
                continue
            elif cmd in (0x82, 0x84, 0x85, 0xc1, 0xc2, 0xc4, 0xc5) or (cmd == 0xc6 and self.mode == ASSIST):
                raise OSError(f'CH9329 拒绝指令 {cmd:02X}，请检查设备模式和波特率')

    def step(self, write, closing=False):
        now = self.clock()
        if not closing and self.mode == ASSIST and self.usb:
            if self.epoch and now - self.last_reply >= .48:
                self._fail('助手应答超时，已释放')
            elif self.confirmed and now - self.last_pulse >= .1:
                self.last_pulse = now
                self._helper(PULSE)
            elif not self.epoch and self.ready and now - self.last_reply >= 2.4:
                self.ready, self.text = False, '等待被控助手'
        if now < self.next_write:
            return
        if self.cleanup:
            cmd, data = self.cleanup.popleft()
        elif closing:
            return
        elif now - self.last_info >= 1.5:
            if self.info_count >= 3:
                raise OSError('CH9329 未应答，请检查波特率和接线')
            cmd, data = 1, b''
            self.info_count += 1
            self.last_info = now
        elif self.pending:
            cmd, data, _ = self.pending.popleft()
        elif self.mode == ASSIST and self.usb and not self.epoch and now - self.last_probe >= 1:
            self.probe_id = secrets.randbelow(0xffffffff) + 1
            cmd, data = 6, jq(PROBE, self.probe_id)
            self.last_probe = now
        else:
            return
        packet = frame(cmd, data)
        if cmd == 2:
            self.keys = data
        elif cmd == 6 and data[3] == BEGIN:
            self.sent_begin = True
        elif cmd in (4, 5):
            neutral = data[:1] + b'\0' + data[2:6] + b'\0' if cmd == 4 else relative(0, 0, 0)
            self.held_mouse = (cmd, neutral) if data[1] else None
        if write(packet) != len(packet):
            raise OSError('串口写入不完整')
        self.next_write = now + max(.005, max(16, len(packet)+2)*10/self.baud)


def ports():
    from serial.tools import list_ports
    return [(p.device, p.description or 'WCH') for p in list_ports.comports()
            if p.vid == 0x1a86 and p.pid in (0x7523, 0x55d3, 0x55d4, 0x5523)]


class Link:
    """One serial owner. GUI calls submit under a lock, replies carry the capture epoch."""
    def __init__(self, path, baud, mode, notify):
        self.engine = Engine(mode, baud)
        self.path, self.notify = path, notify
        self.lock = threading.Lock()
        self.done = threading.Event()
        self.thread = threading.Thread(target=self._run, daemon=True, name='JingQiao UART')

    def start(self):
        self.thread.start()

    def submit(self, action, *args):
        with self.lock:
            if not self.done.is_set():
                return getattr(self.engine, action)(*args)
        return False

    def stop(self):
        self.done.set()
        self.thread.join(timeout=1)

    def _run(self):
        import serial
        eng, last = self.engine, None
        error = '已断开串口'
        try:
            if self.path not in dict(ports()):
                raise OSError('未找到选定的 WCH 串口')
            opts = {} if os.name == 'nt' else {'exclusive': True}
            with serial.Serial(self.path, eng.baud, timeout=0, write_timeout=0.06, **opts) as port:
                try:
                    self.done.wait(.12)
                    while not self.done.is_set():
                        incoming = port.read(min(4096, port.in_waiting)) if port.in_waiting else b''
                        with self.lock:
                            if incoming:
                                eng.receive(incoming)
                            eng.step(port.write)
                            state = eng.status()
                        if last != state:
                            self.notify(state)
                            last = state
                        self.done.wait(.002)
                finally:
                    self.done.set()
                    with self.lock:
                        eng.release()
                        until = time.monotonic() + .32
                        while eng.cleanup and time.monotonic() < until:
                            eng.step(port.write, closing=True)
                            time.sleep(.002)
        except Exception as exc:
            error = '串口已停止 · ' + str(exc)
        finally:
            self.done.set()
            self.notify(Status(False, 0, False, error, ''))
