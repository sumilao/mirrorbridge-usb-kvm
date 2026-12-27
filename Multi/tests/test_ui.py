"""No video/serial/HID devices opened. Simulated video and Qt channel state."""
import os
os.environ['QT_QPA_PLATFORM'] = 'offscreen'
import unittest
from unittest.mock import patch, MagicMock
from PySide6.QtWidgets import QApplication
from PySide6.QtMultimedia import QVideoFrame
from PySide6.QtGui import QImage
from PySide6.QtCore import QSize
from jingqiao import ui
from jingqiao.controller import Status


def camera(key):
    device = MagicMock()
    device.id.return_value = key
    device.description.return_value = 'USB3 Video'
    spec = MagicMock()
    spec.resolution.return_value = QSize(1920, 1080)
    spec.pixelFormat.return_value.name = 'Format_NV12'
    spec.minFrameRate.return_value = 10.0
    spec.maxFrameRate.return_value = 60.0
    device.videoFormats.return_value = [spec, spec]
    return device


class UiTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])
        cls.app.setApplicationName('JQOffline')
        cls.app.setOrganizationName('JQOffline')

    def setUp(self):
        self.device = camera(b'usb-a')
        self.mock = MagicMock()
        self.mock.videoInputs.return_value = [self.device]
        for mock in (patch.object(ui, 'QMediaDevices', return_value=self.mock),
                     patch.object(ui, 'ports', return_value=[('port', 'WCH')]),
                     patch.object(ui.target, 'list_devices', return_value=[('HID', b'test')]),
                     patch.object(ui.displays, 'list_displays', return_value=[('Capture', 'd1')])):
            mock.start()
            self.addCleanup(mock.stop)
        self.window = ui.Window()
        self.addCleanup(self.window.close)
        self.host = self.window.host
        self.window.show()
        self.app.processEvents()

    def simulate(self):
        camera = self.host.camera = MagicMock()
        self.host.bound_id = self.device.id()
        camera.cameraDevice.return_value = self.device
        self.host.session = MagicMock()
        self.host.link = MagicMock()
        self.host.update_link(0, Status(True, 0, False, '在线', ''))
        self.assertFalse(self.host.arm.isEnabled())
        self.host.on_frame(QVideoFrame(QImage(320, 180, QImage.Format.Format_RGBA8888)))
        self.assertTrue(self.host.live and self.host.arm.isEnabled())
        self.assertFalse(self.host.arm.isChecked())
        self.host.arm.click()
        self.assertTrue(self.host.arm.isChecked())
        return camera, self.host.link

    def test_preview_and_watchdog(self):
        self.assertEqual(self.host.format_pick.count(), 2)
        self.assertIn('10–60', self.host.format_pick.itemText(1))
        cam, link = self.simulate()
        self.host.last_frame -= 2
        self.host.watchdog()
        self.assertFalse(self.host.live or self.host.arm.isEnabled() or self.host.arm.isChecked())
        cam.stop.assert_called_once()
        link.stop.assert_called_once()
        self.assertIn('释放', self.host.help.text())
        self.host.update_link(0, Status(True, 1, True, '旧状态', ''))
        self.assertFalse(self.host.status.ready)

    def test_replaced_source(self):
        cam, link = self.simulate()
        cam.cameraDevice.return_value = camera(b'usb-b')
        self.host.devices_changed()
        self.assertFalse(self.host.live or self.host.arm.isChecked())
        link.stop.assert_called_once()

    def test_role_change(self):
        cam, link = self.simulate()
        self.window.group.button(1).click()
        cam.stop.assert_called_once()
        link.stop.assert_called_once()
        assistant = self.window.assistant
        self.assertTrue(assistant.start_btn.isEnabled())
        with patch.object(ui.target, 'TargetWorker') as worker:
            assistant.start_btn.click()
            self.assertEqual(worker.call_args.args[0], b'test')
            worker.return_value.start.assert_called_once()
            self.window.group.button(0).click()
            worker.return_value.stop.assert_called_once()
            self.assertFalse(self.host.arm.isEnabled())

    def test_failure_never_arms_on_probe(self):
        self.simulate()
        self.host.update_link(0, Status(False, 0, False, '等待', '助手应答超时'))
        self.host.update_link(0, Status(True, 0, False, '在线', '助手应答超时'))
        self.assertFalse(self.host.arm.isChecked())
        self.assertIn('超时', self.host.detail.text())

    def test_multiple_displays_require_selection(self):
        with patch.object(ui.displays, 'list_displays', return_value=[('One','1'),('Two','2')]):
            self.window.group.button(1).click()
            helper = self.window.assistant
            self.assertFalse(helper.start_btn.isEnabled())
            helper.screen_pick.setCurrentIndex(2)
            self.assertTrue(helper.start_btn.isEnabled())
