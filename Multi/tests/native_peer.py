"""Check JQ v1 in both directions using the existing Swift and C# test peers.
Run ./test-helper.sh before this script. No serial, HID, window system or desktop input.
"""
from base64 import b64decode
from pathlib import Path
import shutil
import subprocess
import sys

root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / 'Multi'))
from jingqiao.controller import JQ, jq
from jingqiao.target import Session


class Sink:
    def __init__(self):
        self.actions = []

    def refresh(self):
        return 1920, 1080

    def apply(self, *action):
        self.actions.append(action)

    def release(self):
        pass


def check():
    build = root/'.build'
    swift = build/'protocol-peer'
    runtime = build/'dev/rt/dotnet'
    raw = subprocess.check_output([swift])
    peer = Sink()
    session = Session(peer)
    packets = []
    # The existing Windows test peer validates every position and button.
    for n, line in enumerate(raw.splitlines()):
        payload = b64decode(line)
        _, _, op, sid, seq, x, y, buttons, wheel = JQ.unpack(payload)
        assert payload == jq(op, sid, seq, x, y, buttons, wheel)
        reply = session.receive(payload, n/1000)
        if reply:
            packets.append(reply)
    assert not session.active and len(peer.actions) == 8196
    assert peer.actions[-1] == (0, 0, 0, -3)
    cs = subprocess.check_output([runtime if runtime.exists() else shutil.which('dotnet'), 'exec',
        '--runtimeconfig', build/'helper-tests.runtimeconfig.json', build/'ProtocolPeer.dll'], input=raw)
    assert packets == [b64decode(row) for row in cs.splitlines()]
    subprocess.run([swift, 'verify'], input=cs, check=True)
    print('Python JQ v1 matches Swift and C# for all requests and replies')


if __name__ == '__main__':
    check()
