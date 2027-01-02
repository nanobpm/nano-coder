#!/usr/bin/env python3
"""Ctrl-Enter queues, Enter steers, on a terminal that must be asked to tell them apart.

Usage: test-key-reports.py BIN

Terminals send Ctrl-Enter as a plain Enter until the program turns modified-key
reports on. This test plays such a terminal: it encodes each key by the modes
nano-coder has set, so it fails if nano-coder never asks, and checks that the
reports are off whenever something else (a pager, the shell) reads the keys.
"""
import fcntl, json, os, pty, re, select, shutil, struct, sys, tempfile, termios, threading, time
from http.server import BaseHTTPRequestHandler

from fakeserver import FakeServer

TIMEOUT = 30
reply = threading.Event()  # the model answers once this is set
asked = threading.Event()  # the model has been asked


class Handler(BaseHTTPRequestHandler):
    """Fake chat completions that hold each answer until `reply`."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        asked.set()
        reply.wait(TIMEOUT)
        payload = json.dumps({
            "id": "fake", "object": "chat.completion", "model": "fake",
            "choices": [{"index": 0, "message": {"role": "assistant", "content": "done"}, "finish_reason": "stop"}],
            "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15},
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


class Terminal:
    """A pty running nano-coder, with the kitty keyboard stack of a real terminal."""

    def __init__(self, argv, cwd, env):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 160, 0, 0))
            os.chdir(cwd)
            os.execve(argv[0], argv, env)
        self.out, self.status = "", None

    def read(self, wait=0.1):
        if select.select([self.fd], [], [], wait)[0]:
            try:
                self.out += os.read(self.fd, 65536).decode("utf-8", "replace")
            except OSError:
                pass

    def until(self, done, what):
        end = time.monotonic() + TIMEOUT
        while not done():
            assert time.monotonic() < end, "no %s in %r" % (what, self.out[-3000:])
            self.read()

    def depth(self, text=None):
        """How many kitty modes are pushed after `text` (default: all output)."""
        text = self.out if text is None else text
        depth = 0
        for push in re.findall(r"\x1b\[([>])\d+u|\x1b\[<\d*u", text):
            depth += 1 if push else -1
            assert depth >= 0, "popped a mode it did not push"
        return depth

    def type(self, text):
        os.write(self.fd, text.encode())
        time.sleep(0.2)

    def enter(self):
        os.write(self.fd, b"\r")

    def ctrl_enter(self):
        os.write(self.fd, b"\x1b[13;5u" if self.depth() else b"\r")

    def wait_exit(self):
        def gone():
            done, status = os.waitpid(self.pid, os.WNOHANG)
            if done:
                self.pid, self.status = 0, os.waitstatus_to_exitcode(status)
            return bool(done)
        self.until(gone, "exit")
        self.read(0)

    def close(self):
        if self.pid:
            os.kill(self.pid, 9)
            os.waitpid(self.pid, 0)
        os.close(self.fd)


def messages(sessions):
    """(text, steered) of each user message in the one session log."""
    logs = [os.path.join(b, f) for b, _, fs in os.walk(sessions) for f in fs
            if f.endswith(".jsonl") and not f.startswith(".")]
    found = []
    for path in logs:
        with open(path) as f:
            for line in f:
                r = json.loads(line) if line.endswith("\n") else {}
                if r.get("type") == "message" and r["data"].get("role") == "user":
                    found.append((r["data"]["content"], bool(r["data"].get("steered"))))
    return found


def main():
    binary = os.path.abspath(sys.argv[1])
    root = os.path.realpath(tempfile.mkdtemp(prefix="nano-keys-"))
    server = FakeServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    config, sessions = os.path.join(root, "config.toml"), os.path.join(root, "sessions")
    with open(config, "w") as f:
        f.write('session_dir = "%s"\n[providers.fake]\nkind = "openai"\nstream = false\n'
                'base_url = "http://127.0.0.1:%d/v1"\napi_key = "x"\n' % (sessions, server.server_port))
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("NANO_", "AGENTIC_", "XDG_", "HERDR", "TMUX"))}
    env.update(HOME=root, TERM="xterm-256color", NANO_CODER_NO_SKILLS="1",
               PAGER="cat >/dev/null; echo PAGER-UP")
    argv = [binary, "--config", config, "--model", "fake/fake", "--sandbox", "off", "--yolo", "--no-hooks"]
    term = Terminal(argv, root, env)
    try:
        term.until(lambda: term.depth() == 1, "request for key reports")
        term.type("first")
        term.enter()
        term.until(asked.is_set, "model call")
        term.until(lambda: "Ctrl-Enter queues" in term.out, "hint")
        term.type("a steer")
        term.enter()
        term.until(lambda: "steer #1:" in term.out, "steer note")
        term.type("for later")
        term.ctrl_enter()
        term.until(lambda: "queued #2 (1 waiting)" in term.out, "queued note")
        reply.set()
        term.until(lambda: any(t == "for later" for t, _ in messages(sessions)), "the queued message")
        got = messages(sessions)
        assert ("a steer", True) in got and ("for later", False) in got, got

        term.until(lambda: term.out.rfind("ready") > term.out.rfind("working"), "idle prompt")

        # Nothing is waiting any more, so the next queued message is #1 again.
        asked.clear()
        reply.clear()
        term.type("second")
        term.enter()
        term.until(asked.is_set, "second model call")
        term.type("once more")
        term.ctrl_enter()
        term.until(lambda: "queued #1 (1 waiting)" in term.out, "queued note that starts again at 1")
        reply.set()
        term.until(lambda: any(t == "once more" for t, _ in messages(sessions)), "the second queued message")
        term.until(lambda: term.out.rfind("ready") > term.out.rfind("working"), "idle prompt")

        term.type("/trajectory")
        term.enter()
        term.until(lambda: "PAGER-UP" in term.out, "pager")
        assert term.depth(term.out[:term.out.index("PAGER-UP")]) == 0, "key reports on while the pager reads keys"
        term.until(lambda: term.depth() == 1, "key reports after the pager")

        term.type("/exit")
        term.enter()
        term.wait_exit()
        assert term.status == 0, term.status
        assert term.depth() == 0 and term.out.rfind("\x1b[>4;0m") > term.out.rfind("\x1b[>4;1m"), "key reports left on"
    finally:
        reply.set()
        term.close()
        server.shutdown()
        shutil.rmtree(root, ignore_errors=True)
    print("key reports: ok")


if __name__ == "__main__":
    main()
