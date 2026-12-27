"""CH9329 target-side JQ protocol and vendor HID transport (no keyboard access)."""

from collections import deque
from queue import Empty, Queue
import re
import struct
import sys
import threading
import time
from typing import Callable, Optional


VID, PID = 0x1A86, 0xE129
PROBE, BEGIN, MOTION, ACTION, PULSE, END = range(1, 7)
FRAME = struct.Struct("<2sBBIHHHBb")
TIMEOUT = 0.5


def _vendor_collection(info, path):
    """Accept MI_03 or the vendor collection, never conflicting identifiers."""
    if (info.get("vendor_id"), info.get("product_id")) != (VID, PID):
        return False
    interface = info.get("interface_number")
    match = re.search(rb"&mi_([0-9a-f]{2})(?:[&#]|$)", path, re.I)
    if match and int(match[1], 16) != 3:
        return False
    if interface not in (None, -1, 3):
        return False
    page, usage = info.get("usage_page"), info.get("usage")
    # Some hidapi backends expose the interface but omit both usage fields.
    if not page and not usage:
        return interface == 3 or match is not None
    return (page, usage) == (0xFFA0, 1)


def _hid():
    if sys.platform.startswith("linux"):
        # Use the kernel's per-interface hidraw device, not libusb claiming
        # or detaching the composite keyboard/mouse driver.
        import hidraw as hid
    else:
        import hid
    return hid


def list_devices() -> list[tuple[str, bytes]]:
    hid = _hid()

    # hidraw can return several collections under one path. Exclude a shared
    # path if even one entry disagrees, before attempting open_path().
    devices = {}
    for info in hid.enumerate(VID, PID):
        path = info.get("path")
        if not isinstance(path, bytes) or not path or b"\0" in path:
            continue
        if not _vendor_collection(info, path):
            devices[path] = None
        else:
            serial = info.get("serial_number") or ""
            devices.setdefault(path, ("CH9329 · 1A86:E129 " + serial).rstrip())
    matches = [(label, path) for path, label in devices.items() if label]
    if len(matches) > 1:
        return [(f"{label} · {index}", path) for index, (label, path) in enumerate(matches, 1)]
    return matches


def _error_code(exc):
    code = getattr(exc, "code", 9)
    return code if isinstance(code, int) and 6 <= code <= 11 else 9


class Session:
    """One pointer session. Times are monotonic seconds; HID framing is external."""

    def __init__(self, backend):
        self.backend = backend
        self.enabled = True
        self._id = self._seq = self._held = 0
        self._closed = deque(maxlen=32)
        self._last = self._checked = 0.0
        self._release_pending = False
        self.size = (0, 0)
        self.error = ""

    @property
    def active(self) -> bool:
        return self._id != 0

    def stop(self):
        if self.active:
            self._closed.append(self._id)
        self._id = self._seq = self._held = 0
        try:
            self.backend.release()
            self._release_pending = False
        except Exception as exc:
            # Do not start another session if the desktop was locked mid-drag.
            self._release_pending = True
            self.error = f"无法释放鼠标按键 · {exc}"

    def _refresh(self, now):
        self._checked = now
        try:
            if self._release_pending:
                self.backend.release()
                self._release_pending = False
            width, height = self.backend.refresh()
            if not all(isinstance(n, int) and 1 <= n <= 65535 for n in (width, height)):
                raise ValueError("采集屏尺寸无效")
            if self.active and self.size != (width, height):
                raise ValueError("采集屏布局已变化")
            self.size = width, height
            self.error = ""
            return 0
        except Exception as exc:
            self.error = str(exc)
            self.size = (0, 0)
            self.stop()
            return _error_code(exc)

    def tick(self, now: Optional[float] = None):
        now = time.monotonic() if now is None else now
        if not self.active:
            return
        if not self.enabled or now - self._last >= TIMEOUT:
            self.error = "已暂停" if not self.enabled else "会话超时"
            self.stop()
        elif now - self._checked >= 1:
            return self._refresh(now)

    def receive(self, payload: bytes, now: Optional[float] = None) -> Optional[bytes]:
        now = time.monotonic() if now is None else now
        prior_id = self._id
        failure = self.tick(now)
        if not payload or len(payload) < FRAME.size:
            return None
        magic, version, op, sid, seq, x, y, buttons, wheel = FRAME.unpack_from(payload)
        if magic != b"JQ" or version != 1 or not PROBE <= op <= END or not sid:
            return None

        def reply(code):
            return FRAME.pack(b"JQ", 1, op | 0x80, sid, seq, x, y, code, 0)

        if op == END:
            if self._id == sid:
                self.stop()
            return None
        if not self.enabled:
            return reply(2)
        if failure and sid == prior_id:
            return reply(failure)
        if op == PROBE:
            code = 0 if self.active else self._refresh(now)
            x, y = self.size
            return reply(code)
        if op == BEGIN:
            if seq or buttons or wheel or sid in self._closed:
                return reply(4)
            if self.active:
                return reply(5)
            code = self._refresh(now)
            if code:
                return reply(code)
            self._id = sid
        else:
            if self._id != sid:
                return reply(3)
            # Allow dropped/coalesced moves and wrapping, never replay an action.
            if not 0 < ((seq - self._seq) & 0xFFFF) < 0x8000:
                return None
        self._seq, self._last = seq, now
        if op == PULSE and buttons == self._held and not wheel:
            return reply(0)
        changed = buttons ^ self._held
        valid_action = changed == 0 if wheel else changed in (1, 2, 4)
        if (op == PULSE or x > 4095 or y > 4095 or buttons > 7 or abs(wheel) > 12
                or (op == MOTION and (changed or wheel))
                or (op == ACTION and not valid_action)):
            self.stop()
            return reply(4)
        try:
            self.backend.apply(x, y, buttons, wheel)
        except Exception as exc:
            self.error = str(exc)
            self.stop()
            return reply(_error_code(exc))
        self._held = buttons
        return None if op == MOTION else reply(0)


def _decode(report: bytes) -> Optional[bytes]:
    # hidapi normally strips the unnumbered report's ID on read. Accept a
    # Windows-style leading zero too. The following byte is WCH's data length.
    if len(report) in (FRAME.size + 2, 65) and report[0] == 0:
        report = report[1:]
    if not 1 + FRAME.size <= len(report) <= 64 or report[0] != FRAME.size:
        return None
    return report[1:1 + FRAME.size]


def _encode(payload: bytes) -> bytes:
    return (bytes((0, len(payload))) + payload).ljust(65, b"\0")


class TargetWorker:
    """Backend calls stay on one thread, independent of blocking HID writes."""

    def __init__(self, devpath: bytes, backend, notify: Callable[[str], None]):
        self._path = devpath
        self._backend = backend
        self._notify = notify
        self._status = ""
        self._stop = threading.Event()
        self._incoming = Queue()
        self._responses = Queue()
        self._thread = threading.Thread(target=self._run, name="JQ-target", daemon=True)

    def start(self):
        self._thread.start()

    def stop(self):
        self._stop.set()
        if self._thread.ident is not None and threading.current_thread() is not self._thread:
            self._thread.join(timeout=1.5)

    def _show(self, status):
        if status != self._status:
            self._status = status
            self._notify(status)

    def _transport(self):
        device = None
        try:
            hid = _hid()

            if self._path not in {path for _, path in list_devices()}:
                raise OSError("未找到所选的 CH9329 自定义 HID 接口")
            if self._stop.is_set():
                return
            device = hid.device()
            device.open_path(self._path)
            self._incoming.put(None)  # Opened, no input yet.
            while not self._stop.is_set():
                data = device.read(65, 25)
                if not data:
                    continue
                payload = _decode(bytes(data))
                if payload is None:
                    continue
                # At most one report in flight. No input queues survive a disconnect.
                self._incoming.put(payload)
                try:
                    response = self._responses.get(timeout=TIMEOUT)
                except Empty:
                    raise TimeoutError("处理 HID 报告超时") from None
                if response is not None and not self._stop.is_set():
                    if device.write(_encode(response)) != 65:
                        raise OSError("CH9329 应答写入不完整")
        except Exception as exc:
            self._incoming.put(exc)
        finally:
            if device is not None:
                try:
                    device.close()
                except Exception as exc:
                    self._incoming.put(exc)

    def _run(self):
        session = Session(self._backend)
        io = threading.Thread(target=self._transport, name="JQ-HID", daemon=True)
        message = "助手已停止"
        io.start()
        try:
            while not self._stop.is_set():
                active = session.active
                try:
                    item = self._incoming.get(timeout=0.025)
                except Empty:
                    session.tick()
                else:
                    if self._stop.is_set():
                        break
                    if isinstance(item, Exception):
                        raise item
                    if item is None:
                        self._show("CH9329 自定义 HID 已连接")
                        continue
                    response = session.receive(item)
                    self._responses.put(response)
                    if response and response[14]:
                        self._show(session.error or f"操作未完成（返回码 {response[14]}）")
                        continue
                    if item[3] == PROBE and response and not session.active:
                        self._show(f"已连接控制端 · 采集屏 {session.size[0]} × {session.size[1]}")
                if session.active != active:
                    self._show("正在控制采集屏" if session.active else session.error or "控制已释放")
        except Exception as exc:
            message = f"助手连接已断开 · {exc}"
        finally:
            self._stop.set()
            self._responses.put(None)
            session.stop()
            try:
                self._backend.close()
            except Exception as exc:
                message += f" · 关闭指针助手失败 · {exc}"
            io.join(timeout=0.25)
            self._show(message)
