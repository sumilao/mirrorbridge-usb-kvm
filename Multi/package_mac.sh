#!/bin/bash
# Run from a Python environment with requirements.txt and PyInstaller installed.
set -euo pipefail
cd "$(dirname "$0")/.."
python -m PyInstaller --noconfirm --distpath .build/multi-dist --workpath .build/multi-work Multi/JingQiao.spec
app='镜桥 KVM 多端版.app'
dest="Releases/JingQiao-macOS-arm64"
mkdir -p "$dest/Licenses"
ditto ".build/multi-dist/$app" "$dest/$app"
codesign --verify --deep --strict "$dest/$app"
QT_QPA_PLATFORM=offscreen "$dest/$app/Contents/MacOS/JingQiaoMulti" --check
cp Multi/README.md "$dest/"
python - <<'PY'
import shutil, sysconfig
from pathlib import Path
from importlib.metadata import distribution
out = Path('Releases/JingQiao-macOS-arm64/Licenses')
for name in ('pyobjc-framework-Cocoa','pyobjc-framework-Quartz','hidapi','pyinstaller'):
    dist = distribution(name)
    for entry in dist.files or []:
        if '/licenses/' in str(entry):
            shutil.copyfile(dist.locate_file(entry),out/(name+'-'+entry.name))
stdlib = Path(sysconfig.get_path('stdlib')) / 'LICENSE.txt'
if stdlib.exists():
    shutil.copyfile(stdlib,out/'Python.txt')
for f in Path('.build/portable-win/license-cache').glob('*.txt'):
    shutil.copyfile(f,out/f.name)
PY
ditto -c -k --keepParent "$dest" "$dest.zip"
unzip -tq "$dest.zip"
