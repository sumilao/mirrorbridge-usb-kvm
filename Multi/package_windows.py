"""Build the x64 portable ZIP on any host with Python 3.9+ and pefile.

Place CPython 3.13.13 embed-amd64 (runtime.zip) and the wheels below in
.build/win-multi. The first build also caches the missing license texts.
No Windows executable, extension, setup script or application code is run.
"""
import ast
import hashlib
from pathlib import Path
import shutil
import urllib.request
from zipfile import ZIP_DEFLATED, ZipFile

import pefile


SOURCE = Path(__file__).resolve().parent
ROOT = SOURCE.parent
INPUT = ROOT / ".build/win-multi"
STAGE = ROOT / ".build/portable-win"
APP = STAGE / "JingQiao-Windows-x64"
RUNTIME = APP / "runtime"
PACKAGES = RUNTIME / "packages"
ZIP = ROOT / "Releases" / (APP.name + ".zip")

ARCHIVES = {
    "runtime.zip": "8766a8775746235e23cf5aee5027ab1060bb981d93110577adcf3508aa0cbd55",
    "PySide6-6.8.3-cp39-abi3-win_amd64.whl": "722dc0061d8ef6dbb8c0b99864f21e83a5b49ece1ecb2d0b890840d969e1e461",
    "PySide6_Essentials-6.8.3-cp39-abi3-win_amd64.whl": "3c0fae5550aff69f2166f46476c36e0ef56ce73d84829eac4559770b0c034b07",
    "PySide6_Addons-6.8.3-cp39-abi3-win_amd64.whl": "67548f6db11f4e1b7e4b6efd9c3fc2e8d275188a7b2feac388961128572a6955",
    "shiboken6-6.8.3-cp39-abi3-win_amd64.whl": "bca3a94513ce9242f7d4bbdca902072a1631888e0aa3a8711a52cc5dbe93588f",
    "pyserial-3.5-py2.py3-none-any.whl": "c4451db6ba391ca6ca299fb3ec7bae67a5c55dde170964c7a14ceefec02f2cf0",
    "hidapi-0.15.0-cp313-cp313-win_amd64.whl": "04e0c1ed6d742bc6e1d00599394bec6b2afb8ee2fc5a0a183d3c4c2d4e315c34",
}

QT = "Core Gui Widgets Network Multimedia MultimediaWidgets OpenGL OpenGLWidgets Svg".split()
PLUGINS = {
    "platforms/qwindows.dll", "styles/qmodernwindowsstyle.dll",
    "multimedia/ffmpegmediaplugin.dll", "multimedia/windowsmediaplugin.dll",
    "imageformats/qjpeg.dll", "imageformats/qico.dll", "imageformats/qgif.dll",
    "imageformats/qsvg.dll", "iconengines/qsvgicon.dll",
}
QT_FILES = {"Qt" + name + ".pyd" for name in QT} | {"Qt6" + name + ".dll" for name in QT}
QT_FILES.update("avcodec-61.dll avformat-61.dll avutil-59.dll swresample-5.dll swscale-8.dll "
                "pyside6.abi3.dll opengl32sw.dll".split())
QT_FILES.update("plugins/" + name for name in PLUGINS)

# Leave full Python modules, DLLs and license metadata replaceable. Exclude
# unrelated Qt developer tools, QML trees and the Chromium runtime.
def wanted(name):
    top, _, path = name.partition("/")
    if ".dist-info" in top:
        return path in ("METADATA", "WHEEL") or "licens" in path.lower()
    if top == "PySide6":
        return (path in QT_FILES or (path.endswith(".py") and ("/" not in path or path.startswith("support/")))
                or path.startswith(("msvcp140", "vcruntime140", "concrt140"))
                or path in ("translations/qtbase_zh_CN.qm", "translations/qtmultimedia_zh_CN.qm"))
    if top == "shiboken6":
        return (path.endswith((".py", ".pyd")) or path == "shiboken6.abi3.dll"
                or path.startswith(("msvcp140", "vcruntime140", "concrt140")))
    return top == "serial" or top == "hid.cp313-win_amd64.pyd"


def install_runtime():
    for filename, expected in ARCHIVES.items():
        archive = INPUT / filename
        if hashlib.sha256(archive.read_bytes()).hexdigest() != expected:
            raise ValueError(f"Unexpected archive digest: {archive}")
        with ZipFile(archive) as z:
            if filename == "runtime.zip":
                z.extractall(RUNTIME)
            else:
                for name in z.namelist():
                    if wanted(name):
                        z.extract(name, PACKAGES)
    # Embedded Python resolves these relative to python313.dll, independent
    # of the current directory. Keep site and the user's PYTHONPATH disabled.
    (RUNTIME / "python313._pth").write_bytes(b"python313.zip\r\n.\r\npackages\r\n..\r\n")
    (RUNTIME / "qt.conf").write_bytes(b"[Paths]\r\nPrefix=packages/PySide6\r\nPlugins=plugins\r\n")


def install_app():
    shutil.copyfile(SOURCE / "main.py", APP / "main.py")
    for source in (SOURCE / "jingqiao").rglob("*.py"):
        destination = APP / source.relative_to(SOURCE)
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, destination)
    if (SOURCE / "README.md").exists():
        shutil.copyfile(SOURCE / "README.md", APP / "README.md")
    # ASCII batch files use cmd's Unicode expansion of %~dp0, including spaces
    # and non-ASCII path components. No global environment or registry edits.
    setup = [
        "@echo off", "setlocal DisableDelayedExpansion",
        r'set "QT_PLUGIN_PATH=%~dp0runtime\packages\PySide6\plugins"',
        r'set "QT_QPA_PLATFORM_PLUGIN_PATH=%QT_PLUGIN_PATH%\platforms"',
        'set "QT_QPA_PLATFORM=windows"',
    ]
    gui = r'start "" "%~dp0runtime\pythonw.exe" -B -X utf8 "%~dp0main.py"'
    for name, lines in {
        "Start.cmd": [gui],
        "Assistant.cmd": [gui + " --assistant"],
        "Diagnostics.cmd": [r'"%~dp0runtime\python.exe" -B -X utf8 "%~dp0main.py" --check', "pause"],
    }.items():
        (APP / name).write_bytes(("\r\n".join(setup + lines) + "\r\n").encode("ascii"))


LICENSES = {
    "Qt-LGPL-3.0.txt": ("qt/qtbase/v6.8.3/LICENSES/LGPL-3.0-only.txt",
                        "da7eabb7bafdf7d3ae5e9f223aa5bdc1eece45ac569dc21b3b037520b4464768"),
    "Qt-GPL-3.0.txt": ("qt/qtbase/v6.8.3/LICENSES/GPL-3.0-only.txt",
                       "8ceb4b9ee5adedde47b31e975c1d90c73ad27b6b165a1dcd80c7c545eb65b903"),
    "Apache-2.0.txt": ("qt/qtbase/v6.8.3/LICENSES/Apache-2.0.txt",
                       "e3ba223bb1423f0aad8c3dfce0fe3148db48926d41e6fbc3afbbf5ff9e1c89cb"),
    "FFmpeg-LGPL-2.1.txt": ("FFmpeg/FFmpeg/n7.1/COPYING.LGPLv2.1",
                            "b634ab5640e258563c536e658cad87080553df6f34f62269a21d554844e58bfe"),
    "pyserial-BSD.txt": ("pyserial/pyserial/v3.5/LICENSE.txt",
                         "f91cb9813de6a5b142b8f7f2dede630b5134160aedaeaf55f4d6a7e2593ca3f3"),
}


def install_notices():
    directory = APP / "Licenses"
    cache = STAGE / "license-cache"
    directory.mkdir()
    cache.mkdir(exist_ok=True)
    for name, (path, expected) in LICENSES.items():
        local = cache / name
        if local.is_file():
            data = local.read_bytes()
        else:
            with urllib.request.urlopen("https://raw.githubusercontent.com/" + path, timeout=20) as response:
                data = response.read()
        if hashlib.sha256(data).hexdigest() != expected:
            raise ValueError(f"Unexpected license digest: {name}")
        if not local.exists():
            local.write_bytes(data)
        (directory / name).write_bytes(data)
    (directory / "NOTICE.txt").write_text("""JingQiao Windows x64 | Third-party components

CPython 3.13.13 and its bundled libraries
See runtime/LICENSE.txt and https://www.python.org/downloads/release/python-31313/

Qt, PySide6 and Shiboken6 6.8.3
Copyright The Qt Company Ltd. and other contributors.
The application uses the dynamically linked libraries under LGPL v3.
The libraries can be replaced with compatible builds in runtime/packages.
https://download.qt.io/archive/qt/6.8/6.8.3/submodules/
https://code.qt.io/cgit/pyside/pyside-setup.git/tree/?h=v6.8.3
https://doc.qt.io/qtforpython-6.8/licenses.html
https://doc.qt.io/qt-6.8/licensing.html

FFmpeg shared libraries from the Qt Multimedia distribution, LGPL v2.1 or later
https://ffmpeg.org/releases/ and https://doc.qt.io/qt-6.8/qtmultimedia-index.html

pySerial 3.5, BSD-3-Clause
https://github.com/pyserial/pyserial/tree/v3.5

hidapi 0.15.0
See runtime/packages/hidapi-0.15.0.dist-info/licenses/ for license options.
https://pypi.org/project/hidapi/0.15.0/

Microsoft Visual C++ runtime files are supplied with CPython and Qt for Python.
""", encoding="utf-8")


SYSTEM = {name + ".dll" for name in """
advapi32 authz bcrypt comdlg32 crypt32 d3d11 d3d12 d3d9 dnsapi dwmapi dwrite dxgi
dxva2 evr gdi32 imagehlp imm32 iphlpapi kernel32 mf mfplat mfreadwrite mpr netapi32
ole32 oleaut32 opengl32 propsys rpcrt4 secur32 setupapi shell32 shlwapi uiautomationcore
user32 userenv uxtheme version winhttp winmm ws2_32 wtsapi32
""".split()}


def verify():
    required = [
        "main.py", "jingqiao/__init__.py", "jingqiao/ui.py", "jingqiao/canvas.py",
        "jingqiao/target.py", "jingqiao/displays.py", "jingqiao/controller.py",
        "runtime/python.exe", "runtime/pythonw.exe", "runtime/python313.dll", "runtime/python3.dll",
        "runtime/_ctypes.pyd", "runtime/LICENSE.txt", "runtime/packages/serial/serialwin32.py",
        "runtime/packages/serial/tools/list_ports_windows.py", "runtime/packages/hid.cp313-win_amd64.pyd",
        "runtime/packages/shiboken6/Shiboken.pyd", "runtime/packages/PySide6/__init__.py",
        "runtime/packages/hidapi-0.15.0.dist-info/licenses/LICENSE.txt",
    ]
    required.extend("runtime/packages/PySide6/" + f for f in QT_FILES)
    for name in required:
        if not (APP / name).is_file():
            raise FileNotFoundError(name)
    for path in [APP / "main.py", *(APP / "jingqiao").rglob("*.py")]:
        tree = ast.parse(path.read_bytes(), filename=str(path))
        if path == APP / "main.py":
            literals = {n.value for n in ast.walk(tree) if isinstance(n, ast.Constant)}
            if not {"__main__", "--assistant", "--check"} <= literals:
                raise ValueError("Entry point does not support the packaged launchers")
        for node in ast.walk(tree):
            if isinstance(node, ast.ImportFrom) and (node.module or "").startswith("PySide6."):
                if node.module.split(".")[1] + ".pyd" not in QT_FILES:
                    raise ValueError(f"Missing Qt binding for {node.module}")
    with ZipFile(RUNTIME / "python313.zip") as stdlib:
        for name in ("encodings/__init__", "ctypes/__init__", "ctypes/wintypes", "dataclasses", "threading"):
            stdlib.getinfo(name + ".pyc")
        if stdlib.testzip():
            raise ValueError("Corrupt Python standard library")

    binaries = [p for p in RUNTIME.rglob("*") if p.suffix.lower() in (".dll", ".exe", ".pyd")]
    libraries = {p.name.lower() for p in binaries} | SYSTEM
    for path in binaries:
        with pefile.PE(str(path), fast_load=True) as pe:
            if pe.FILE_HEADER.Machine != 0x8664 or pe.OPTIONAL_HEADER.Magic != 0x20B:
                raise ValueError(f"Expected x64 PE32+: {path}")
            pe.parse_data_directories(directories=[1, 13], import_dllnames_only=True)
            for table in ("DIRECTORY_ENTRY_IMPORT", "DIRECTORY_ENTRY_DELAY_IMPORT"):
                for entry in getattr(pe, table, []):
                    dll = entry.dll.decode("ascii").lower()
                    if dll not in libraries and not dll.startswith(("api-ms-win-", "ext-ms-win-")):
                        raise ValueError(f"Missing dependency of {path.name}: {dll}")
            if path.suffix == ".pyd":
                pe.parse_data_directories(directories=[0])
                symbol = ("PyInit_" + path.name.split(".")[0]).encode("ascii")
                if not any(item.name == symbol for item in pe.DIRECTORY_ENTRY_EXPORT.symbols):
                    raise ValueError(f"Missing Python extension entry point in {path}")
    print(f"Verified {len(binaries)} x64 binaries, PE imports, Python extension exports and application sources")


def main():
    if APP.exists():
        shutil.rmtree(APP)
    APP.mkdir(parents=True)
    install_runtime()
    install_app()
    install_notices()
    verify()
    ZIP.parent.mkdir(exist_ok=True)
    temporary = STAGE / ZIP.name
    with ZipFile(temporary, "w", ZIP_DEFLATED, compresslevel=6) as z:
        for path in sorted(APP.rglob("*")):
            if path.is_file():
                z.write(path, path.relative_to(STAGE))
    with ZipFile(temporary) as z:
        if len(z.namelist()) != len({name.casefold() for name in z.namelist()}):
            raise ValueError("Duplicate Windows archive paths")
        if z.testzip():
            raise ValueError("Corrupt portable archive")
    temporary.replace(ZIP)
    print(f"{ZIP}  ({ZIP.stat().st_size / 2**20:.1f} MiB)")


if __name__ == "__main__":
    main()
