#!/usr/bin/env python3
"""Smoke the installed rootless CLI on the iPhone. --live uses its signed-in account."""
import argparse
import json
import os
from pathlib import Path
import re
import secrets
import select
import struct
import subprocess
import sys
import tempfile


def check_app_server(cli, workspace, env):
    with subprocess.Popen([cli, "app-server", "--listen", "stdio://"], cwd=workspace, env=env,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as child:
        try:
            request = {"id": 1, "method": "initialize", "params": {
                "clientInfo": {"name": "ios_smoke", "version": "1"},
            }}
            child.stdin.write((json.dumps(request) + "\n").encode())
            child.stdin.flush()
            assert select.select([child.stdout], [], [], 20)[0], "app-server initialization timeout"
            response = json.loads(child.stdout.readline())
            assert response.get("id") == 1 and "result" in response, "app-server initialization failed"
        finally:
            child.terminate()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()


def voice_exchange(command, requests, timeout):
    data = bytearray()
    for request in requests:
        payload = json.dumps(request).encode()
        data.extend(struct.pack("!I", len(payload)) + payload)
    result = subprocess.run(command, input=data, capture_output=True, timeout=timeout, check=True)
    output = result.stdout
    replies = []
    while output:
        size, = struct.unpack("!I", output[:4])
        assert 0 < size <= 128 * 1024 and len(output) >= 4 + size
        replies.append(json.loads(output[4:4 + size]))
        output = output[4 + size:]
    return replies


def check_voice_proxy():
    root = Path("/var/jb/usr/libexec/codex-ios")
    provenance = Path("/var/jb/usr/share/doc/com.openai.codex-ios/UPSTREAM.txt").read_text()
    commit = re.search(r"^Upstream commit: ([0-9a-f]{40})$", provenance, re.MULTILINE)[1]
    hello = {"type": "hello", "protocol": 1, "buildCommit": commit}
    replies = voice_exchange([root / "codex-voice-host"], [hello,
        {"type": "listDevices", "kind": "input"}, {"type": "listDevices", "kind": "output"},
        {"type": "close"}], timeout=8)
    assert [r["type"] for r in replies] == ["ready", "deviceList", "deviceList", "closed"]
    assert replies[1]["devices"][0]["name"] == "iPhone microphone"
    assert replies[2]["devices"][0]["name"] == "iPhone speaker"

    # The real CLI polls the audio meters while it waits for the server's SDP
    # answer. Exercise that order without opening a microphone or speaker.
    runner = "import ctypes, sys; sys.exit(ctypes.CDLL(sys.argv[1]).CodexVoiceRun(0, 1))"
    library = root / "voice/libCodexVoice.dylib"
    replies = voice_exchange([sys.executable, "-c", runner, library], [hello,
        {"type": "initializeRuntime"}, {"type": "startTransport"}, {"type": "inspectAudio"},
        {"type": "inspectAudio"}, {"type": "close"}], timeout=35)
    assert [r["type"] for r in replies] == ["ready", "runtimeReady", "offer", "audioState", "audioState", "closed"]
    assert "m=audio" in replies[2]["sdp"]
    assert all(r["state"] == {"microphonePeak": 0, "speakerPeak": 0} for r in replies[3:5])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", help="Run one ephemeral model turn with a local shell tool.")
    args = parser.parse_args()
    if not Path("/var/jb/usr/libexec/codex-ios/codex").is_file():
        parser.error("Run this on the rootless iOS device.")
    cli = "/var/jb/usr/bin/codex"
    env = os.environ.copy()
    env["PATH"] = "/var/jb/usr/bin:/var/jb/bin:" + env.get("PATH", "")

    with tempfile.TemporaryDirectory(prefix="codex-cli-smoke-") as workspace:
        def run(*argv, timeout=30, environment=env):
            result = subprocess.run(argv, input="", capture_output=True, text=True,
                                    cwd=workspace, env=environment, timeout=timeout)
            if result.returncode:
                raise RuntimeError(f"{Path(argv[0]).name} {argv[1]} exited {result.returncode}")
            return result.stdout

        print(run(cli, "--version").strip(), flush=True)
        help_text = run(cli, "--help").split("Commands:", 1)[1].split("Arguments:", 1)[0]
        commands = re.findall(r"^  ([a-z][-a-z0-9]*) +", help_text, re.MULTILINE)
        assert {"exec", "app-server", "features", "login", "doctor"} <= set(commands)
        for command in commands:
            assert "Usage:" in run(cli, "help", command), command
        print(f"PASS {len(commands)} top-level command help pages", flush=True)
        assert "in_app_voice" in run(cli, "features", "list")
        for shell in ("zsh", "bash", "fish"):
            assert "codex" in run(cli, "completion", shell)
        scratch_home = Path(workspace, "codex-home")
        scratch_home.mkdir(mode=0o700)
        scratch_env = {**env, "CODEX_HOME": str(scratch_home)}
        run(cli, "mcp", "add", "ios-smoke", "--", "/var/jb/bin/sh", "-c", "exit 0", environment=scratch_env)
        server = json.loads(run(cli, "mcp", "get", "ios-smoke", "--json", environment=scratch_env))
        assert server["name"] == "ios-smoke"
        run(cli, "mcp", "remove", "ios-smoke", environment=scratch_env)
        assert json.loads(run(cli, "mcp", "list", "--json", environment=scratch_env)) == []
        json.loads(run(cli, "plugin", "marketplace", "list", "--json"))
        config = json.loads(run(cli, "app-server", "--print-startup-config"))
        assert isinstance(config, dict)
        check_app_server(cli, workspace, env)
        check_voice_proxy()
        print("PASS Voice protocol, iPhone audio routes and meter polling before a remote answer", flush=True)
        print("PASS feature flags, shell completions, MCP, plugin marketplaces, app-server config", flush=True)
        report = run(cli, "doctor", "--summary", "--ascii", "--no-color", timeout=90)
        counts = next((line for line in report.splitlines() if " fail" in line and " ok" in line), "")
        assert counts and re.search(r"\b0 fail\b", counts), "codex doctor reported a failure"
        print("PASS doctor:", counts.strip(), flush=True)
        if args.live:
            run(cli, "login", "status")
            marker = secrets.token_hex(6)
            Path(workspace, "fixture.txt").write_text(marker + "\n")
            prompt = ("Run a shell command to read fixture.txt in the current directory. "
                      "Reply only with the value from the file.")
            output = run(cli, "exec", "--ephemeral", "--skip-git-repo-check", "--json", "-s",
                         "read-only", prompt, timeout=180)
            events = [json.loads(line) for line in output.splitlines() if line]
            messages = [e["item"] for e in events if e.get("type") == "item.completed"]
            assert any(marker == item.get("text", "").strip() for item in messages)
            assert any(e.get("type") == "turn.completed" for e in events)
            print("PASS authenticated model turn read an unpredictable local fixture", flush=True)
            catalog = json.loads(run(cli, "plugin", "list", "--json", timeout=180))
            assert isinstance(catalog["installed"], list)
            print("PASS authenticated plugin catalog", flush=True)


if __name__ == "__main__":
    main()
