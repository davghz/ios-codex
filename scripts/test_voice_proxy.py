"""Exercise the native proxy on macOS with two socket pairs and no audio devices."""

import fcntl
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import unittest


COMMIT = "a" * 40
HELLO = {"type": "hello", "protocol": 1, "buildCommit": COMMIT}
PROXY = Path(__file__).resolve().parents[1] / "packaging/rootless/voice"
HARNESS = """
#define main production_main
#include "VoiceProxy.m"
#undef main
static int terminal(void) { return atoi(getenv("TEST_TERMINAL_FD")); }
int main(void) {
    signal(SIGPIPE, SIG_IGN);
    @autoreleasepool { return run(terminal); }
}
"""


def send(sock, message):
    data = json.dumps(message).encode()
    sock.sendall(struct.pack(">I", len(data)) + data)


def receive(sock):
    def read_exact(size):
        data = bytearray()
        while len(data) < size:
            block = sock.recv(size - len(data))
            if not block:
                raise EOFError("proxy closed the socket")
            data.extend(block)
        return data

    size, = struct.unpack(">I", read_exact(4))
    return json.loads(read_exact(size))


@unittest.skipUnless(sys.platform == "darwin", "requires macOS Foundation")
class VoiceProxyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.directory = Path(tmp.name)
        for mode in (0, 1):
            subprocess.run([
                "xcrun", "--sdk", "macosx", "clang", "-x", "objective-c", "-fobjc-arc",
                "-framework", "Foundation", "-I", str(PROXY), f'-DSTABLE_GIT_COMMIT="{COMMIT}"',
                f"-DREQUIRE_VOICE_CLAIM={mode}", "-", "-o", cls.directory / f"proxy-{mode}",
            ], input=HARNESS, text=True, check=True,
                env={k: v for k, v in os.environ.items() if k != "SDKROOT"})

    def start(self, mode):
        cli, child = socket.socketpair()
        terminal, peer = socket.socketpair()
        self.addCleanup(cli.close)
        self.addCleanup(terminal.close)
        cli.settimeout(5)
        terminal.settimeout(5)
        with child, peer:
            proc = subprocess.Popen(
                [self.directory / f"proxy-{mode}"], stdin=child, stdout=child,
                pass_fds=(peer.fileno(),), env={"TEST_TERMINAL_FD": str(peer.fileno())},
            )
        self.addCleanup(proc.wait, timeout=5)
        self.addCleanup(proc.kill)
        send(cli, HELLO)
        self.assertEqual(receive(cli), {"type": "ready"})
        send(cli, {"type": "initializeRuntime"})
        self.assertEqual(receive(terminal), HELLO)
        send(terminal, {"type": "ready"})
        self.assertEqual(receive(terminal), {"type": "initializeRuntime"})
        send(terminal, {"type": "runtimeReady"})
        self.assertEqual(receive(cli), {"type": "runtimeReady"})
        return cli, terminal, proc

    def finish(self, cli, terminal, proc):
        for request, response in [("startTransport", "offer"), ("close", "closed")]:
            send(cli, {"type": request})
            self.assertEqual(receive(terminal), {"type": request})
            send(terminal, {"type": response})
            self.assertEqual(receive(cli), {"type": response})
        self.assertEqual(proc.wait(timeout=5), 0)

    def test_legacy_transport(self):
        self.finish(*self.start(0))

    def test_modern_transport_requires_a_claim(self):
        cli, _, proc = self.start(1)
        send(cli, {"type": "startTransport"})
        self.assertEqual(proc.wait(timeout=5), 1)

    def test_voice_claim_is_exclusive_and_released_on_exit(self):
        cli, terminal, proc = self.start(1)
        lock = self.directory / "com.openai.codex/voice.lock"
        lock.parent.mkdir(exist_ok=True)
        send(cli, {"type": "claimVoice", "lockPath": {"Unix": list(os.fsencode(lock))}})
        self.assertEqual(receive(cli), {"type": "voiceClaimed"})
        with lock.open("r+b") as contender:
            with self.assertRaises(BlockingIOError):
                fcntl.flock(contender, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.finish(cli, terminal, proc)
            fcntl.flock(contender, fcntl.LOCK_EX | fcntl.LOCK_NB)


if __name__ == "__main__":
    unittest.main()
