"""镜桥 KVM 多端版。启动时仅枚举设备，由用户选择角色并明确连接。"""
import sys
from PySide6.QtWidgets import QApplication
from jingqiao.ui import Window, STYLE


def main():
    app = QApplication(sys.argv)
    app.setOrganizationName('JingQiao')
    app.setApplicationName('JingQiao Multi')
    app.setApplicationVersion('0.1.0')
    app.setStyle('Fusion')
    app.setStyleSheet(STYLE)
    window = Window()
    if '--check' in sys.argv:
        # Read-only smoke test for the packaged app. No device is opened.
        from jingqiao import target, displays
        from jingqiao.controller import ports
        print('JingQiao', app.applicationVersion(), 'video', len(window.host.devices),
              'WCH', len(ports()), 'HID', len(target.list_devices()))
        try:
            print('screens', len(displays.list_displays()))
        except displays.DisplayError as error:
            print('screen assistant unavailable', error)
        window.close()
        return 0
    if '--assistant' in sys.argv:
        window.group.button(1).click()
    window.show()
    return app.exec()


if __name__ == '__main__':
    sys.exit(main())
