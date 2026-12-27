"""The two roles share one local window. Only the selected role owns devices."""
import sys
import time
from PySide6.QtCore import Qt, QTimer, Signal, QCameraPermission, QSettings
from PySide6.QtGui import QColor, QPainter, QPen, QPixmap, QIcon
from PySide6.QtWidgets import (QApplication, QButtonGroup, QCheckBox, QComboBox, QFrame,
    QHBoxLayout, QLabel, QMainWindow, QPushButton, QSizePolicy, QStackedWidget,
    QVBoxLayout, QWidget)
from PySide6.QtMultimedia import QCamera, QMediaDevices, QMediaCaptureSession

from .canvas import Canvas
from .controller import Link, ports, ASSIST, ABSOLUTE, RELATIVE, Status
from . import displays, target

STYLE = """
QWidget {background:#121519;color:#ebeff4;font-size:13px;}
QWidget#header,QWidget#panel,QWidget#bar,QWidget#card {background:#1b1f25;}
QWidget#panel {border-right:1px solid #30363e;}
QWidget#header {border-bottom:1px solid #30363e;}
QWidget#card {border-radius:14px; border:1px solid #333a42;}
QLabel,QCheckBox {background:transparent;border:none;}
QLabel#brand {font-size:17px;font-weight:700;}
QLabel#title {font-size:21px;font-weight:600;}
QLabel#hint {color:#a1adb9;font-size:12px;}
QLabel#kind {color:#70dec7;font-weight:600;}
QLabel#notice {color:#efc080;}
QLabel#online {color:#67e4bd;}
QFrame#line {background:#343940;max-height:1px;}
QPushButton,QComboBox {border:1px solid #414953;border-radius:7px;
 background:#262c33;padding:7px 10px;min-height:18px;}
QComboBox {padding-right:8px;}
QComboBox::drop-down {border:0px;width:20px;}
QComboBox::down-arrow {image:none;width:0px;height:0px;}
QComboBox QAbstractItemView {background:#272d33;selection-background-color:#365c57;
 color:#edf2f4;selection-color:white;outline:none;}
QComboBox:hover,QPushButton:hover {background:#323942;border-color:#5b6671;}
QPushButton:checked {background:#223e3c;color:#95f0d7;border-color:#367764;}
QPushButton#action {font-weight:600;background:#6ce2c4;color:#0d2925;border-color:#6ce2c4;}
QPushButton#action:hover {background:#92edd7;}
QPushButton#stop {background:#412c2c;border-color:#704543;color:#ffb8aa;}
QPushButton#action:disabled,QPushButton:disabled,QComboBox:disabled,QCheckBox:disabled {
 color:#808c99;background:#23282e;border-color:#30363e;}
QCheckBox {spacing:8px;min-height:23px;}
QCheckBox::indicator {background:#161a1e;border:1px solid #54606a;border-radius:4px;width:14px;height:14px;}
QCheckBox::indicator:checked {background:#66e0c1;border:3px solid #316057;width:10px;height:10px;}
"""


def label(text, name='', wrap=False):
    obj = QLabel(text)
    obj.setTextFormat(Qt.TextFormat.PlainText)
    obj.setObjectName(name)
    obj.setWordWrap(wrap)
    return obj


def button(text, slot, name=''):
    obj = QPushButton(text)
    obj.setObjectName(name)
    obj.clicked.connect(slot)
    return obj


class Picker(QComboBox):
    def paintEvent(self, event):
        super().paintEvent(event)
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        p.setPen(QPen(QColor('#a0aebc'), 1.5))
        x, y = self.width()-16, self.height()//2
        p.drawLine(x-4, y-2, x, y+2)
        p.drawLine(x, y+2, x+4, y-2)
        p.end()


def combo():
    obj = Picker()
    obj.setSizePolicy(QSizePolicy.Policy.Ignored, QSizePolicy.Policy.Fixed)
    obj.setMaxVisibleItems(14)
    return obj


def layout(parent, horizontal=False, margin=0, gap=10):
    box = QHBoxLayout(parent) if horizontal else QVBoxLayout(parent)
    box.setContentsMargins(margin, margin, margin, margin)
    box.setSpacing(gap)
    return box


def recolor(obj, name):
    if obj.objectName() == name:
        return
    obj.setObjectName(name)
    obj.style().unpolish(obj)
    obj.style().polish(obj)


def mark(width=172):
    # Vector monitor pair, scaled for high-density screens.
    pix = QPixmap(width*2, width)
    pix.fill(Qt.GlobalColor.transparent)
    p = QPainter(pix)
    p.setRenderHint(QPainter.RenderHint.Antialiasing)
    p.scale(width/90, width/90)
    p.setPen(QPen(QColor('#5cd7bb'), 3, Qt.PenStyle.SolidLine, Qt.PenCapStyle.RoundCap))
    for x in (4, 108):
        p.setBrush(QColor('#1e3033'))
        p.drawRoundedRect(x, 12, 68, 48, 6, 6)
        p.drawLine(x+34, 61, x+34, 72)
        p.drawLine(x+20, 73, x+48, 73)
        p.setOpacity(.4)
        p.drawLine(x+10, 22, x+26, 22)
        p.setOpacity(1)
    p.drawLine(80, 36, 100, 36)
    p.drawLine(94, 30, 100, 36)
    p.drawLine(94, 42, 100, 36)
    p.end()
    pix.setDevicePixelRatio(2)
    return pix


def select_data(box, value):
    index = box.findData(value)
    if index >= 0:
        box.setCurrentIndex(index)


def camera_formats(device):
    seen = set()
    result = []
    for fmt in device.videoFormats():
        res = fmt.resolution()
        pixel = fmt.pixelFormat().name.replace('Format_', '')
        fps = fmt.maxFrameRate()
        key = (res.width(), res.height(), round(fps, 2), pixel)
        if key in seen or not res.isValid():
            continue
        seen.add(key)
        low = fmt.minFrameRate()
        rate = f'{fps:.2f}'.rstrip('0').rstrip('.')
        if 0 < low < fps - .1:
            rate = f'{low:.2f}'.rstrip('0').rstrip('.') + '–' + rate
        name = f'{res.width()}×{res.height()}  ·  {rate} fps  {pixel}'
        result.append((key, name, fmt))
    return sorted(result, reverse=True, key=lambda item: item[0])


class Host(QWidget):
    state_event = Signal(int, object)

    def __init__(self):
        super().__init__()
        self.settings = QSettings()
        self.generation = self.epoch = 0
        self.link = self.camera = None
        self.bound_id = None
        self.status = Status(False, 0, False, '未连接串口', '')
        self.live = False
        self.last_frame = self.first_frame = self.started = 0.
        self.frames = 0
        self.size = (0, 0)
        self.devices = []
        self.formats = []
        self.media = QMediaDevices(self)
        self.session = QMediaCaptureSession(self)
        self.media.videoInputsChanged.connect(self.devices_changed)
        self.state_event.connect(self.update_link)
        outer = layout(self, True, gap=0)
        self.panel = QWidget(objectName='panel')
        self.panel.setFixedWidth(274)
        outer.addWidget(self.panel)
        left = layout(self.panel, margin=18, gap=9)
        left.addWidget(label('01    视频输入', 'kind'))
        self.video_pick, self.format_pick, self.serial_pick = combo(), combo(), combo()
        self.video_pick.currentIndexChanged.connect(self.show_formats)
        left.addWidget(self.video_pick)
        left.addWidget(self.format_pick)
        self.reload = button('刷新设备', self.scan)
        left.addWidget(self.reload)
        left.addSpacing(5)
        left.addWidget(QFrame(objectName='line'))
        left.addSpacing(5)
        left.addWidget(label('02    键鼠连接', 'kind'))
        left.addWidget(self.serial_pick)
        self.baud = combo()
        for rate in (57600, 9600, 115200, 38400, 19200, 230400):
            self.baud.addItem(f'{rate} bps', rate)
        select_data(self.baud, self.settings.value('baud', 57600, type=int))
        left.addWidget(self.baud)
        self.mode = combo()
        for title, value in (('硬件 · 绝对定位', ABSOLUTE), ('硬件 · 相对移动', RELATIVE),
                             ('助手 · 指定屏幕', ASSIST)):
            self.mode.addItem(title, value)
        select_data(self.mode, self.settings.value('mode', ABSOLUTE))
        left.addWidget(self.mode)
        self.speed = combo()
        for speed in (.5, .8, 1., 1.3, 1.6, 2., 2.5, 3., 4.):
            self.speed.addItem(f'移动速度    {speed:g} ×', speed)
        select_data(self.speed, self.settings.value('speed', 1., type=float))
        left.addWidget(self.speed)
        self.mode_hint = label('', 'hint', True)
        left.addWidget(self.mode_hint)
        self.mode.currentIndexChanged.connect(self.mode_changed)
        self.mode_changed()
        self.auto = QCheckBox('移入画面自动接管')
        self.swap = QCheckBox('互换 Ctrl 与 Command / Win')
        self.auto.setChecked(self.settings.value('auto', True, type=bool))
        self.swap.setChecked(self.settings.value('swap', False, type=bool))
        left.addSpacing(3)
        left.addWidget(self.auto)
        left.addWidget(self.swap)
        left.addStretch()
        self.connect_btn = button('连接设备', self.toggle, 'action')
        left.addWidget(self.connect_btn)
        main = QWidget()
        outer.addWidget(main, 1)
        right = layout(main, gap=0)
        self.stage = QStackedWidget()
        idle = QWidget()
        center = layout(idle, margin=36, gap=15)
        center.addStretch()
        logo = label('')
        logo.setPixmap(mark(168))
        center.addWidget(logo, 0, Qt.AlignmentFlag.AlignCenter)
        self.headline = label('连接采集画面', 'title')
        self.help = label('选择 HDMI 采集卡和 CH343 串口，连接后先预览画面。', 'hint', True)
        for line in (self.headline, self.help):
            line.setAlignment(Qt.AlignmentFlag.AlignCenter)
            center.addWidget(line)
        center.addStretch()
        self.stage.addWidget(idle)
        self.canvas = Canvas()
        self.stage.addWidget(self.canvas)
        self.session.setVideoOutput(self.canvas.video)
        self.canvas.video.videoSink().videoFrameChanged.connect(self.on_frame)
        self.canvas.begin.connect(self.begin)
        self.canvas.pointer.connect(lambda *a: self.submit('pointer', *a))
        self.canvas.keyboard.connect(lambda data: self.submit('keyboard', data))
        self.canvas.released.connect(self.release)
        self.auto.toggled.connect(self.options)
        self.swap.toggled.connect(self.options)
        self.options()
        right.addWidget(self.stage, 1)
        bar = QWidget(objectName='bar')
        footer = layout(bar, True, 12, 12)
        self.detail = label('未连接', 'hint', True)
        self.detail.setSizePolicy(QSizePolicy.Policy.Ignored, QSizePolicy.Policy.Preferred)
        self.rate = label('','hint')
        self.arm = button('允许控制', self.arm_changed)
        self.arm.setCheckable(True)
        self.arm.setEnabled(False)
        footer.addWidget(self.detail, 1)
        footer.addWidget(self.rate)
        footer.addWidget(self.arm)
        right.addWidget(bar)
        self.timer = QTimer(self)
        self.timer.timeout.connect(self.watchdog)
        self.timer.start(200)
        self.scan()

    def options(self):
        self.canvas.release()
        self.canvas.auto_enter = self.auto.isChecked()
        self.canvas.swap_ctrl_meta = self.swap.isChecked()
        self.settings.setValue('auto', self.canvas.auto_enter)
        self.settings.setValue('swap', self.canvas.swap_ctrl_meta)

    def mode_changed(self):
        mode = self.mode.currentData()
        self.speed.setVisible(mode == RELATIVE)
        self.mode_hint.setText({ASSIST: '在被控电脑启动助手并选择采集屏。连接中断时自动释放。',
            ABSOLUTE: '适合单屏或镜像桌面。扩展桌面可选“助手 · 指定屏幕”。',
            RELATIVE: '按位移控制被控光标，速度受被控系统的鼠标加速影响。'}[mode])

    def devices_changed(self):
        if self.camera:
            if (self.camera.cameraDevice().id() != self.bound_id or
                    not any(d.id() == self.bound_id for d in self.media.videoInputs())):
                self.stop('采集卡已断开，请重新选择设备')
        if not self.camera:
            self.scan()

    def scan(self):
        if self.camera:
            return
        self.video_pick.clear()
        self.serial_pick.clear()
        self.video_pick.addItem('选择采集卡')
        self.serial_pick.addItem('仅预览 · 不连接串口', '')
        self.devices = self.media.videoInputs()
        matches = []
        for i, dev in enumerate(self.devices, 1):
            self.video_pick.addItem(dev.description())
            if 'usb3 video' in dev.description().lower():
                matches.append(i)
        if len(matches) == 1:
            self.video_pick.setCurrentIndex(matches[0])
        try:
            for path, name in ports():
                self.serial_pick.addItem(path.replace('/dev/', '') + ' · ' + name, path)
            if self.serial_pick.count() == 2:
                self.serial_pick.setCurrentIndex(1)
        except Exception as exc:
            self.detail.setText('无法枚举串口 · ' + str(exc))
        self.show_formats()

    def show_formats(self):
        self.format_pick.clear()
        self.format_pick.addItem('自动格式')
        i = self.video_pick.currentIndex()-1
        self.formats = []
        if 0 <= i < len(self.devices):
            self.formats = camera_formats(self.devices[i])
            for _, name, _ in self.formats:
                self.format_pick.addItem(name)
            saved = self.settings.value('format/' + bytes(self.devices[i].id()).hex())
            if saved:
                self.format_pick.setCurrentText(saved)
            else:
                for n, (key, _, _) in enumerate(self.formats, 1):
                    if key[:2] == (1920, 1080) and abs(key[2]-30) < .15:
                        self.format_pick.setCurrentIndex(n)
                        break

    def toggle(self):
        if self.camera:
            self.stop()
            return
        if sys.platform == 'darwin':
            app = QApplication.instance()
            status = app.checkPermission(QCameraPermission())
            if status == Qt.PermissionStatus.Undetermined:
                app.requestPermission(QCameraPermission(), self, self.permission_result)
                return
            if status != Qt.PermissionStatus.Granted:
                self.help.setText('请在系统设置的“隐私与安全性 → 相机”中允许镜桥访问采集卡。')
                return
        i = self.video_pick.currentIndex()-1
        if not 0 <= i < len(self.devices):
            self.help.setText('请先选择采集卡。没有找到设备时请检查 USB 连接和相机权限，再刷新。')
            self.scan()
            return
        dev = self.devices[i]
        if not any(d.id() == dev.id() for d in self.media.videoInputs()):
            self.scan()
            self.help.setText('原设备已断开，请重新选择视频源。')
            return
        self.generation += 1
        token = self.generation
        self.started = time.monotonic()
        self.headline.setText('正在连接采集卡')
        self.help.setText(dev.description())
        for widget in (self.video_pick, self.format_pick, self.serial_pick, self.baud, self.mode, self.reload):
            widget.setEnabled(False)
        self.connect_btn.setText('断开设备')
        recolor(self.connect_btn, 'stop')
        self.settings.setValue('mode', self.mode.currentData())
        self.settings.setValue('baud', self.baud.currentData())
        self.settings.setValue('format/' + bytes(dev.id()).hex(), self.format_pick.currentText())
        self.bound_id = dev.id()
        self.camera = QCamera(dev, self)
        if self.camera.cameraDevice().id() != self.bound_id:
            self.stop('视频输入已改变，请核对设备后重连')
            return
        self.camera.cameraDeviceChanged.connect(self.devices_changed)
        fmt_index = self.format_pick.currentIndex()-1
        if fmt_index >= 0:
            self.camera.setCameraFormat(self.formats[fmt_index][2])
        self.camera.errorOccurred.connect(lambda error, msg: self.camera_error(token, msg))
        self.session.setCamera(self.camera)
        self.camera.start()
        if token != self.generation:
            return
        path = self.serial_pick.currentData()
        if path:
            self.link = Link(path, self.baud.currentData(), self.mode.currentData(),
                             lambda state: self.state_event.emit(token, state))
            self.link.start()
        else:
            self.detail.setText('仅预览 · 未启用键鼠')

    def permission_result(self, *args):
        if not self.isVisible() or self.camera:
            return
        if QApplication.instance().checkPermission(QCameraPermission()) == Qt.PermissionStatus.Granted:
            self.scan()
            self.help.setText('相机权限已就绪，请核对视频源并连接。')
        else:
            self.help.setText('相机权限未开启，请在系统设置中允许访问采集卡。')

    def camera_error(self, token, msg):
        if token == self.generation:
            self.stop('采集失败 · ' + (msg or '请检查相机权限或设备是否占用'))

    def on_frame(self, frame):
        if not self.camera or not frame.isValid():
            return
        now = time.monotonic()
        self.last_frame = now
        size = frame.width(), frame.height()
        if min(size) <= 0:
            return
        if not self.live or size != self.size:
            self.disarm()
            self.size = size
            self.canvas.set_size(*size)
            self.live = True
            self.stage.setCurrentIndex(1)
            self.first_frame, self.frames = now, 0
            self.rate.setText(f'{size[0]} × {size[1]}')
            self.sync()
        self.frames += 1
        if now - self.first_frame >= 1.0:
            self.rate.setText(f'{size[0]} × {size[1]}  ·  {self.frames/(now-self.first_frame):.1f} fps')
            self.first_frame, self.frames = now, 0

    def watchdog(self):
        if not self.camera:
            return
        now = time.monotonic()
        if (self.live and now-self.last_frame > 1.5) or (not self.live and now-self.started > 9):
            self.stop('未收到视频帧，已释放键鼠。请检查视频源或更换采集格式。')

    def submit(self, action, *args):
        return self.link and self.link.submit(action, *args)

    def begin(self, x, y):
        self.epoch += 1
        self.settings.setValue('speed', self.speed.currentData())
        if not self.live or not self.arm.isChecked() or not self.submit(
                'begin', self.epoch, x, y, self.size, self.speed.currentData()):
            self.canvas.release()
        else:
            if self.mode.currentData() != ASSIST:
                self.canvas.set_confirmed(True)
            self.sync()

    def release(self):
        self.submit('release')
        self.sync()

    def update_link(self, token, status):
        if token != self.generation:
            return
        self.status = status
        if not status.ready:
            self.disarm()
        elif status.active == self.epoch and status.confirmed and self.canvas.active:
            self.canvas.set_confirmed(True)
        self.sync()

    def disarm(self):
        self.arm.setChecked(False)
        self.canvas.set_armed(False)

    def arm_changed(self):
        enabled = self.arm.isChecked() and self.live and self.status.ready
        self.arm.setChecked(enabled)
        self.canvas.set_armed(enabled)
        self.sync()

    def sync(self):
        self.arm.setEnabled(self.live and self.status.ready)
        self.arm.setText('暂停控制' if self.arm.isChecked() else '允许控制')
        text, style = self.status.text, 'hint'
        if self.canvas.active:
            text = '控制中  ·  Esc 释放' if self.canvas.confirmed else '正在确认落点…'
            style = 'online'
        elif self.status.failure:
            text, style = self.status.failure + '  ·  ' + self.status.text, 'notice'
        elif self.arm.isChecked():
            text = '移入画面接管，移出释放' if self.canvas.auto_enter else '单击画面接管，移出释放'
            style = 'online'
        elif self.live and not self.link:
            text = '仅预览 · 未启用键鼠'
        self.detail.setText(text)
        recolor(self.detail, style)

    def stop(self, reason=''):
        self.generation += 1
        self.live = False
        self.disarm()
        if self.link:
            self.link.stop()
            self.link = None
        camera, self.camera = self.camera, None
        self.bound_id = None
        if camera is not None:
            camera.stop()
            self.session.setCamera(None)
            camera.deleteLater()
        self.status = Status(False, 0, False, '未连接串口', '')
        self.stage.setCurrentIndex(0)
        self.rate.clear()
        self.headline.setText('连接采集画面')
        self.help.setText(reason or '选择 HDMI 采集卡和 CH343 串口，连接后先预览画面。')
        for widget in (self.video_pick, self.format_pick, self.serial_pick, self.baud, self.mode, self.reload):
            widget.setEnabled(True)
        self.connect_btn.setText('连接设备')
        recolor(self.connect_btn, 'action')
        self.sync()


class Assistant(QWidget):
    message = Signal(int, str)

    def __init__(self):
        super().__init__()
        self.worker = None
        self.generation = 0
        outer = layout(self, margin=18)
        outer.addStretch()
        card = QWidget(objectName='card')
        card.setFixedWidth(580)
        box = layout(card, margin=28, gap=13)
        box.addWidget(label('被控助手', 'title'))
        box.addWidget(label('将标有键盘鼠标的 USB 大头接到这台电脑。选择输出给采集卡的屏幕，再启动助手。', 'hint', True))
        box.addSpacing(3)
        box.addWidget(label('采集屏幕', 'kind'))
        self.screen_pick = combo()
        box.addWidget(self.screen_pick)
        box.addWidget(label('键鼠线 · 自定义 HID', 'kind'))
        self.hid_pick = combo()
        box.addWidget(self.hid_pick)
        self.status = label('等待选择设备', 'notice', True)
        self.status.setMinimumHeight(40)
        box.addWidget(self.status)
        row = QHBoxLayout()
        self.reload = button('刷新设备', self.scan)
        self.start_btn = button('启动助手', self.toggle, 'action')
        row.addWidget(self.reload)
        row.addWidget(self.start_btn, 1)
        box.addLayout(row)
        box.addWidget(label('助手只负责鼠标定位。键盘始终通过 USB 硬件连接，停止助手不会禁用硬件键鼠。可最小化窗口，关闭窗口会退出。', 'hint', True))
        outer.addWidget(card, 0, Qt.AlignmentFlag.AlignCenter)
        outer.addStretch()
        self.message.connect(self.receive)
        self.screen_pick.currentIndexChanged.connect(self.validate)
        self.hid_pick.currentIndexChanged.connect(self.validate)

    def validate(self):
        self.start_btn.setEnabled(bool(self.worker or
            (self.screen_pick.currentData() and self.hid_pick.currentData())))

    def scan(self):
        if self.worker:
            return
        self.screen_pick.clear()
        self.hid_pick.clear()
        self.screen_pick.addItem('选择要控制的屏幕')
        self.hid_pick.addItem('选择 CH9329 设备')
        try:
            for item in displays.list_displays():
                self.screen_pick.addItem(*item)
            if self.screen_pick.count() == 2:
                self.screen_pick.setCurrentIndex(1)
            for title, path in target.list_devices():
                self.hid_pick.addItem(f'{self.hid_pick.count()}  ·  {title}', path)
            if self.hid_pick.count() == 2:
                self.hid_pick.setCurrentIndex(1)
            self.status.setText('核对屏幕后启动，主控端请选择“助手 · 指定屏幕”。'
                                if self.hid_pick.count() > 1 else '未检测到 CH9329 大头，请检查连接和 HID 权限后刷新。')
        except Exception as exc:
            self.status.setText(str(exc))
        self.validate()

    def toggle(self):
        if self.worker:
            self.stop()
            return
        self.generation += 1
        token = self.generation
        try:
            backend = displays.make_backend(self.screen_pick.currentData())
            self.worker = target.TargetWorker(self.hid_pick.currentData(), backend,
                                              lambda msg: self.message.emit(token, msg))
            self.worker.start()
        except Exception as exc:
            self.worker = None
            self.status.setText(str(exc))
            return
        self.status.setText('正在打开自定义 HID 接口…')
        self.running(True)

    def running(self, active):
        self.screen_pick.setEnabled(not active)
        self.hid_pick.setEnabled(not active)
        self.reload.setEnabled(not active)
        self.start_btn.setText('停止助手' if active else '启动助手')
        recolor(self.start_btn, 'stop' if active else 'action')
        recolor(self.status, 'online' if active else 'notice')
        self.validate()

    def receive(self, token, msg):
        if token != self.generation:
            return
        if msg.startswith(('助手连接已断开', '助手已停止')):
            self.worker = None
            self.running(False)
        self.status.setText(msg)
        recolor(self.status, 'online' if msg.startswith(('已连接', '正在控制', 'CH9329', '控制已释放')) else 'notice')

    def stop(self):
        self.generation += 1
        if self.worker:
            self.worker.stop()
            self.worker = None
        self.running(False)
        self.status.setText('助手已停止')


class Window(QMainWindow):
    def __init__(self):
        super().__init__()
        self.setWindowTitle('镜桥 KVM · 多端版')
        self.resize(1180, 746)
        self.setMinimumSize(880, 636)
        self.setWindowIcon(QIcon(mark()))
        base = QWidget()
        self.setCentralWidget(base)
        root = layout(base, gap=0)
        header = QWidget(objectName='header')
        row = layout(header, True, 12, 10)
        logo = label('')
        logo.setPixmap(mark(50))
        row.addWidget(logo)
        row.addWidget(label('镜桥 KVM', 'brand'))
        row.addStretch()
        self.group = QButtonGroup(self)
        for i, title in enumerate(('主控端', '被控助手')):
            switch = QPushButton(title)
            switch.setCheckable(True)
            switch.setMinimumWidth(104)
            self.group.addButton(switch, i)
            row.addWidget(switch)
        self.group.button(0).setChecked(True)
        self.group.idClicked.connect(self.choose)
        row.addStretch()
        row.addWidget(label('USB 本地连接    ·    预览版', 'hint'))
        root.addWidget(header)
        self.host, self.assistant = Host(), Assistant()
        self.stack = QStackedWidget()
        self.stack.addWidget(self.host)
        self.stack.addWidget(self.assistant)
        root.addWidget(self.stack, 1)
        QApplication.instance().applicationStateChanged.connect(self.state_changed)

    def choose(self, index):
        if index == self.stack.currentIndex():
            return
        self.stack.currentWidget().stop()
        self.stack.setCurrentIndex(index)
        self.stack.currentWidget().scan()

    def state_changed(self, state):
        if state != Qt.ApplicationState.ApplicationActive:
            self.host.canvas.release()

    def closeEvent(self, event):
        self.host.stop()
        self.assistant.stop()
        event.accept()
