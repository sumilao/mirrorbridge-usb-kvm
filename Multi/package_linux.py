"""Linux x86_64 portable build from an install-only CPython and official PyPI wheels.
Build dependency: pyelftools. No Linux binary runs on the build host.
"""
from io import BytesIO
from pathlib import Path
from zipfile import ZipFile
from elftools.elf.elffile import ELFFile
import hashlib
import subprocess
import sys
import tarfile

SRC = Path(__file__).resolve().parent
ROOT = SRC.parent
CACHE = ROOT/'.build/linux-multi'
PREFIX = 'JingQiao-Linux-x64/'
SITE = 'python/lib/python3.12/site-packages/'
DEST = ROOT/'Releases'/f'{PREFIX[:-1]}.tar.gz'
RUNTIME = 'https://github.com/astral-sh/python-build-standalone/releases/download/20261021/cpython-3.12.15%2B20261021-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz'
SHA = '6d7521138fd33afddc1ccd08abb007d9a2829e38117c2576f9efdc0ec73ce772'
LAUNCH = """#!/bin/sh
set -eu
cd "$(dirname "$0")"
export QT_PLUGIN_PATH="$PWD/python/lib/python3.12/site-packages/PySide6/Qt/plugins"
export LD_LIBRARY_PATH="$PWD/python/lib:$PWD/python/lib/python3.12/site-packages/PySide6/Qt/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec ./python/bin/python3.12 -B -E -s -X utf8 ./main.py "$@"
"""
MODULES = {'Core','Gui','Widgets','Multimedia','MultimediaWidgets','OpenGL','OpenGLWidgets','Svg',
           'Qml','QmlMeta','QmlModels','QmlWorkerScript','Quick','WlShellIntegration',
           'DBus','Network','WaylandClient','XcbQpa','WaylandEglClientHwIntegration','WaylandGlobalPrivate'}
def wanted(name):
    if not name.startswith('PySide6/'):
        return True
    path = name[8:]
    if path.startswith('Qt/lib/libQt6FFmpegStub-'):
        return True
    if path.startswith('Qt/lib/libQt6'):
        return path.split('/libQt6', 1)[1].split('.')[0] in MODULES
    if path.startswith('Qt/lib/'):
        return True
    if path.startswith('Qt/plugins/'):
        folder = path.split('/')[2]
        if 'compositor' in path or 'virtualkeyboard' in path or 'libqpdf' in path:
            return False
        if folder == 'platforms':
            return any(i in path for i in ('xcb','wayland','offscreen'))
        return folder.startswith('wayland') or folder in ('multimedia', 'xcbglintegrations',
            'imageformats', 'platforminputcontexts', 'iconengines', 'platformthemes')
    if path.startswith('Qt') and path.endswith('.so'):
        return path[2:].split('.')[0] in MODULES
    return path.startswith('libpyside6') or (path.endswith('.py') and
        ('/' not in path or path.startswith('support/')))

def wheel_files():
    seen = {}
    for whl in sorted(CACHE.glob('*.whl')):
        with ZipFile(whl) as z:
            for info in z.infolist():
                if info.is_dir() or not wanted(info.filename):
                    continue
                if '..' in Path(info.filename).parts or Path(info.filename).is_absolute():
                    raise ValueError('unsafe wheel path')
                data = z.read(info)
                digest = hashlib.sha256(data).digest()
                if info.filename in seen:
                    if seen[info.filename] != digest:
                        raise ValueError('inconsistent wheel contents: ' + info.filename)
                    continue
                seen[info.filename] = digest
                yield SITE + info.filename, data, 0o755 if data.startswith(b'\x7fELF') else 0o644

def build():
    CACHE.mkdir(exist_ok=True,parents=True)
    runtime = CACHE/'python.tar.gz'
    if not runtime.exists():
        subprocess.run(['curl','-fLsS','--retry','2',RUNTIME,'-o',str(runtime)],check=True)
    if hashlib.sha256(runtime.read_bytes()).hexdigest() != SHA:
        raise RuntimeError('unexpected CPython archive')
    if not list(CACHE.glob('*.whl')):
        subprocess.run([sys.executable, '-m', 'pip', 'download', '--only-binary=:all:',
            '--platform','manylinux_2_28_x86_64','--platform','manylinux2014_x86_64',
            '--python-version','3.12','--dest',str(CACHE),'PySide6==6.8.3','pyserial==3.5',
            'hidapi==0.15.0','python-xlib==0.33','jeepney==0.9.0'], check=True)

    files = set()
    elf, deps = set(), set()
    DEST.parent.mkdir(exist_ok=True)
    with tarfile.open(DEST, 'w:gz', compresslevel=5) as out:
        def add(name, data, mode=0o644):
            if name in files:
                raise ValueError('duplicate '+name)
            files.add(name)
            if data.startswith(b'\x7fELF'):
                obj = ELFFile(BytesIO(data))
                if obj['e_machine'] != 'EM_X86_64':
                    raise ValueError('incorrect CPU '+name)
                elf.add(Path(name).name)
                dyn = obj.get_section_by_name('.dynamic')
                if dyn:
                    deps.update(tag.needed for tag in dyn.iter_tags('DT_NEEDED'))
            info = tarfile.TarInfo(PREFIX+name)
            info.mode, info.size = mode, len(data)
            out.addfile(info, BytesIO(data))
        for src in [SRC/'main.py', SRC/'README.md', SRC/'requirements.txt', *sorted((SRC/'jingqiao').glob('*.py'))]:
            if src.is_file():
                add(src.relative_to(SRC).as_posix(), src.read_bytes())
        add('start.sh', LAUNCH.encode(), 0o755)
        add('assistant.sh', b'#!/bin/sh\nexec "$(dirname "$0")/start.sh" --assistant "$@"\n', 0o755)
        for item in (ROOT/'.build/portable-win/license-cache').glob('*.txt'):
            add('licenses/'+item.name, item.read_bytes())
        with tarfile.open(runtime, 'r:gz') as lib:
            for member in lib:
                if member.islnk():
                    member.linkname = PREFIX+member.linkname
                member.name = PREFIX+member.name
                out.addfile(member, lib.extractfile(member) if member.isfile() else None)
        for item in wheel_files():
            add(*item)
    missing = sorted(deps-elf)
    print('Bundled ELF files',len(elf),'OS libraries',missing)
    required = [SITE+'PySide6/Qt/plugins/platforms/libqxcb.so', SITE+'PySide6/Qt/plugins/multimedia/libffmpegmediaplugin.so',
                SITE+'PySide6/QtMultimediaWidgets.abi3.so',SITE+'hidraw.cpython-312-x86_64-linux-gnu.so',
                SITE+'serial/__init__.py', SITE+'Xlib/ext/xtest.py',SITE+'jeepney/__init__.py']
    if not set(required) <= files or any(n.startswith(('libQt6','libicu','libpyside','libshiboken','libavcodec')) for n in missing):
        raise RuntimeError(f'Missing package dependency {set(required)-files}')
    print(DEST, DEST.stat().st_size)

if __name__ == '__main__':
    build()
