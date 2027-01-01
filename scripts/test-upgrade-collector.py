#!/usr/bin/env python3
"""A session still starts background processes after an upgrade deleted its binary (issue #694).

Lays the real nano-coder out as Homebrew does (`Cellar/nano-coder/<version>/bin`,
linked from `bin`), starts a session through the link, and "upgrades" while the
session's first model request is in flight: the versioned folder is deleted.
The fake model then starts a background process, and its tool result is checked:

- upgraded: the link names a new version. It works on every platform.
- removed: nothing replaces it. It works on Linux; elsewhere the message is clear.
- incompatible: the link names one without this collector. As for removed.

Usage: scripts/test-upgrade-collector.py [path/to/nano-coder]
"""
import json
import os
import re
import shutil
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def collected(result, wait=20):
    """What the collector wrote to the started process's log, once it has a full line.

    `start` itself waits only 300 ms for output, which a loaded machine can exceed.
    The session stays open meanwhile: it is waiting for this model reply.
    """
    log = re.search(r"^Log: (.+)$", result, re.MULTILINE)
    text = ""
    deadline = time.monotonic() + wait
    while log and "\n" not in text and time.monotonic() < deadline:
        try:
            with open(log.group(1)) as f:
                text = f.read()
        except FileNotFoundError:
            pass
        time.sleep(0.02)
    return text


class Handler(BaseHTTPRequestHandler):
    """Fake chat completions: the first request upgrades and starts a process; its result is kept."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        last = body["messages"][-1]
        if last["role"] == "tool":
            content = last["content"]
            self.server.result = content if isinstance(content, str) else "\n".join(c["text"] for c in content)
            self.server.output = collected(self.server.result)
            message, finish = {"role": "assistant", "content": "done"}, "stop"
        else:
            self.server.upgrade()
            arguments = json.dumps({"action": "start", "command": "echo collected-output; sleep 30"})
            message, finish = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "call_1", "type": "function",
                "function": {"name": "process", "arguments": arguments}}]}, "tool_calls"
        payload = json.dumps({
            "id": "fake", "object": "chat.completion", "model": "fake",
            "choices": [{"index": 0, "message": message, "finish_reason": finish}],
            "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15},
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


class Server(ThreadingHTTPServer):
    """The fake model's server, bound without a reverse DNS lookup."""

    def server_bind(self):
        # HTTPServer.server_bind calls socket.getfqdn, which can take over 30 s
        # on the macOS Intel CI runner.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


def install(root, version, binary):
    """Put `binary` in the Cellar as `version` and point the `bin` link at it."""
    keg = os.path.join(root, "Cellar", "nano-coder", version, "bin")
    os.makedirs(keg)
    shutil.copy2(binary, os.path.join(keg, "nano-coder"))
    link = os.path.join(root, "bin", "nano-coder")
    os.makedirs(os.path.dirname(link), exist_ok=True)
    if os.path.lexists(link):
        os.remove(link)
    os.symlink(os.path.join(keg, "nano-coder"), link)
    return link


def run(binary, case):
    """One session, upgraded as `case` says; the `process` tool's result and the collected output."""
    work = os.path.realpath(tempfile.mkdtemp(prefix="nano-upgrade."))
    server = Server(("127.0.0.1", 0), Handler)
    server.result, server.output = None, ""
    started = False
    try:
        link = install(work, "1.0.0", binary)

        def upgrade():
            shutil.rmtree(os.path.join(work, "Cellar", "nano-coder", "1.0.0"))
            if case == "upgraded":
                install(work, "2.0.0", binary)
            elif case == "incompatible":
                other = os.path.join(work, "other")
                with open(other, "w") as f:
                    f.write("#!/bin/sh\necho 'unknown argument' >&2\nexit 2\n")
                os.chmod(other, 0o755)
                install(work, "2.0.0", other)
        server.upgrade = upgrade
        threading.Thread(target=server.serve_forever, daemon=True).start()
        started = True
        config = os.path.join(work, "config.toml")
        with open(config, "w") as f:
            f.write('default_provider = "fake"\npersist_sessions = false\nproject_instructions = false\n'
                    'memory = "off"\ndisable_hooks = true\nuser_instruction_files = []\n'
                    f'[providers.fake]\nkind = "openai"\nbase_url = "http://127.0.0.1:{server.server_address[1]}/v1"\n'
                    'api_key = "test"\n')
        # Found on PATH, as a shell starts it; no other nano-coder is on it.
        env = {**os.environ, "NANO_CODER_NO_SKILLS": "1", "TMPDIR": work,
               "PATH": os.pathsep.join([os.path.dirname(link), "/usr/bin", "/bin"])}
        p = subprocess.run(["nano-coder", "-p", "go", "--config", config, "--model", "fake/fake", "--sandbox", "off",
                            "--yolo", "--no-hooks"], executable=link, cwd=work, env=env,
                           stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
        assert p.returncode == 0 and server.result, (case, p.returncode, p.stdout, p.stderr)
        return server.result, server.output
    finally:
        if started:  # shutdown() blocks forever on a server that never served
            server.shutdown()
        server.server_close()
        shutil.rmtree(work, ignore_errors=True)


def check_setup_failure():
    """A failed install is reported; cleanup must not wait for a server that never served.

    Nor may run() look up the host's name: that can take longer than the limit here.
    """
    errors, lookups = [], []
    getfqdn = socket.getfqdn

    def record(name=""):
        lookups.append(name)
        return name

    def attempt():
        try:
            run(os.path.join(os.path.dirname(os.path.abspath(__file__)), "no-such-binary"), "removed")
        except FileNotFoundError as e:
            errors.append(e)
    # A daemon thread, so that a hang fails here instead of blocking the exit.
    t = threading.Thread(target=attempt, daemon=True)
    socket.getfqdn = record
    try:
        t.start()
        t.join(30)
    finally:
        socket.getfqdn = getfqdn
    assert not t.is_alive(), "run() hung after a setup failure"
    assert errors, "run() did not report the setup failure"
    assert not lookups, f"the fake model server did a reverse DNS lookup: {lookups}"


def main():
    check_setup_failure()
    binary = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "./nano-coder")
    for case in ("upgraded", "removed", "incompatible"):
        result, output = run(binary, case)
        if case == "upgraded" or sys.platform == "linux":
            assert "Started process 1" in result and output == "collected-output\n", (case, result, output)
        else:
            assert "nano-coder was upgraded under this session" in result and "/relaunch" in result, (case, result)
    print("ok")


if __name__ == "__main__":
    main()
