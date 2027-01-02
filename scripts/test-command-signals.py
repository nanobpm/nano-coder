#!/usr/bin/env python3
"""Commands get default signals whatever nano-coder's parent ignored (issue #690).

Starts the real nano-coder with SIGPIPE, SIGXFSZ and SIGHUP ignored and SIGUSR1
blocked, as a parent such as node leaves them (an ignored signal and the signal
mask survive exec), and has a fake model run one bash command that reports what
it inherited. SIGHUP must stay ignored: that is how `nohup nano-coder` works.

Usage: scripts/test-command-signals.py [path/to/nano-coder]
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler

from fakeserver import FakeServer

# A shell that sends itself a signal dies of it (128 + n) unless it is ignored or blocked.
# (A script file, since the bash tool's guard rejects an inline loop.)
PROBE = """set -o pipefail
{ yes | head -1; echo "pipe ${PIPESTATUS[*]}"; } > out 2> err
for s in PIPE XFSZ USR1 HUP; do sh -c "kill -$s \\$\\$"; echo "$s $?"; done >> out 2> /dev/null
if [ -r /proc/self/status ]; then grep SigIgn /proc/self/status > sigign; fi
"""


class Handler(BaseHTTPRequestHandler):
    """Fake chat completions: a user message gets the bash call, its result gets "done"."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        if body["messages"][-1]["role"] == "tool":
            message, finish = {"role": "assistant", "content": "done"}, "stop"
        else:
            message, finish = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "call_1", "type": "function",
                "function": {"name": "bash", "arguments": json.dumps({"command": "bash probe.sh"})}}]}, "tool_calls"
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


def like_node():
    for s in (signal.SIGPIPE, signal.SIGXFSZ, signal.SIGHUP):
        signal.signal(s, signal.SIG_IGN)
    signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGUSR1})


def main():
    binary = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "./nano-coder")
    server = FakeServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    work = tempfile.mkdtemp(prefix="nano-command-signals.")
    try:
        with open(os.path.join(work, "probe.sh"), "w") as f:
            f.write(PROBE)
        config = os.path.join(work, "config.toml")
        with open(config, "w") as f:
            f.write('default_provider = "fake"\npersist_sessions = false\nproject_instructions = false\n'
                    'memory = "off"\ndisable_hooks = true\nuser_instruction_files = []\n'
                    f'[providers.fake]\nkind = "openai"\nbase_url = "http://127.0.0.1:{server.server_address[1]}/v1"\n'
                    'api_key = "x"\nstream = false\ncontext_window = 128000\n')
        p = subprocess.run([binary, "-p", "go", "--config", config, "--model", "fake/fake", "--sandbox", "off",
                            "--yolo", "--no-hooks"], cwd=work, env={**os.environ, "NANO_CODER_NO_SKILLS": "1"},
                           stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60,
                           restore_signals=False, preexec_fn=like_node)
        assert p.returncode == 0, (p.returncode, p.stdout, p.stderr)

        def read(name):
            with open(os.path.join(work, name)) as f:
                return f.read()
        want = ["y", f"pipe {128 + signal.SIGPIPE} 0", f"PIPE {128 + signal.SIGPIPE}",
                f"XFSZ {128 + signal.SIGXFSZ}", f"USR1 {128 + signal.SIGUSR1}", "HUP 0"]
        assert read("out").splitlines() == want, (read("out"), want, p.stdout, p.stderr)
        assert read("err") == "", read("err")
        if os.path.exists(os.path.join(work, "sigign")):
            ignored = int(read("sigign").split()[1], 16)
            for s in (signal.SIGPIPE, signal.SIGXFSZ):
                assert not ignored >> (s - 1) & 1, (s, hex(ignored))
        print("ok")
    finally:
        server.shutdown()
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
