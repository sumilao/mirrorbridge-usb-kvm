# Build on macOS with pyinstaller --noconfirm --distpath Releases Multi/JingQiao.spec
from pathlib import Path
src = Path(SPECPATH)
a = Analysis([str(src/'main.py')], pathex=[str(src)],
             hiddenimports=['Quartz','Quartz.CoreGraphics','hid','serial.tools.list_ports_osx'],
             excludes=['tkinter','unittest','pydoc','PySide6.QtWebEngineCore','PySide6.QtWebEngineWidgets'])
pyz = PYZ(a.pure)
exe = EXE(pyz, a.scripts, [], exclude_binaries=True, name='JingQiaoMulti',
          debug=False, strip=False, upx=False, console=False, argv_emulation=False,
          target_arch=None, codesign_identity=None)
coll = COLLECT(exe, a.binaries, a.datas, strip=False, upx=False, name='JingQiaoMulti')
app = BUNDLE(coll, name='镜桥 KVM 多端版.app', icon=str(src.parent/'Resources'/'AppIcon.icns'),
             bundle_identifier='local.jingqiao.multi',
             info_plist={'NSCameraUsageDescription':'镜桥仅在你连接视频源后读取采集卡画面。',
                         'NSHighResolutionCapable':True, 'CFBundleShortVersionString':'0.1.0',
                         'CFBundleVersion':'1', 'LSMinimumSystemVersion':'13.0'})
