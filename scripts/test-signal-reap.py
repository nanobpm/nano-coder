#!/usr/bin/env python3
"""Integration test: bash commands die with nano-coder (issue #442).

The unit tests in source/nano/procreap.d call `killLive` directly. This one
delivers real signals: it starts `nano-coder --acp` against a fake
OpenAI-compatible endpoint that asks for one bash tool call, waits until the
command's processes are running, then ends nano-coder with SIGTERM, SIGHUP,
SIGPIPE or a closed stdin (ACP EOF) and checks that every process the command
started is gone.

Each command records the pids it starts in a file, since they are orphaned
(and so leave nano-coder's process tree) once nano-coder is dead. One command
moves a child to a process group of its own (`set -m`), and, where `timeout`
exists, one runs under it (it puts itself in a new group), so the reaping
must go beyond the command's own group.

A negative control (issue #542) then ends nano-coder with SIGKILL, which no
cleanup can run on, and requires the check to report the survivors: this
shows the test fails, rather than passing vacuously, when jobs outlive
nano-coder on the OS at hand (macOS reaches the `set -m` group only through
the process list, so a broken listing would show up there).

Usage: scripts/test-signal-reap.py [path/to/nano-coder]
"""
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler

from fakeserver import FakeServer

STARTUP_TIMEOUT = 30  # seconds for nano-coder to start the command
REAP_TIMEOUT = 10  # seconds for the processes to be gone after the stop
# Seconds a fixture job lives at most without a stop file: above the longest
# a case needs its jobs alive (STARTUP_TIMEOUT twice plus REAP_TIMEOUT twice),
# so a job the teardown could not stop still ends soon after the run.
JOB_MAX_LIFE = 2 * (STARTUP_TIMEOUT + REAP_TIMEOUT) + 20
# Recorded pids still running after a case's teardown wait, as (case, pids).
TEARDOWN_SURVIVORS = []
JOB_PY = ("import os, sys, time\n"
          "end = time.monotonic() + float(sys.argv[1])\n"
          "while not os.path.exists('stop') and time.monotonic() < end:\n"
          "    time.sleep(0.1)\n")


class Handler(BaseHTTPRequestHandler):
    """Fake chat completions: the first turn runs the prompt as a bash command."""

    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        messages = body.get("messages", [])
        last = messages[-1] if messages else {}
        if last.get("role") == "user":
            text = last.get("content")
            if isinstance(text, list):
                text = "".join(p.get("text", "") for p in text if isinstance(p, dict))
            command = text.split("RUN:", 1)[1].strip() if "RUN:" in (text or "") else "true"
            message = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "call_1", "type": "function",
                "function": {"name": "bash", "arguments": json.dumps({"command": command, "timeout": 600})}}]}
            finish = "tool_calls"
        else:
            message = {"role": "assistant", "content": "done"}
            finish = "stop"
        payload = json.dumps({
            "id": "fake", "object": "chat.completion", "model": body.get("model", "fake"),
            "choices": [{"index": 0, "message": message, "finish_reason": finish}],
            "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15},
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


def alive(pid):
    """Whether `pid` exists and is not a zombie."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    try:
        out = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    except OSError:
        return True
    if out:
        return not out.startswith("Z")
    # ps printed nothing: gone only if kill now confirms it, not if ps failed.
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def read_pids(path):
    try:
        with open(path) as f:
            return [int(x) for x in f.read().split()]
    except FileNotFoundError:
        return []


def commands(pidfile):
    """(name, bash command, how many pids it records) for each scenario."""
    rec = f"echo $$ >> {pidfile}"
    # A fixture job polls for the stop file rather than sleeping: teardown
    # ends it by creating that file, so the test never signals a recorded
    # pid (which may have been recycled by an unrelated process).
    # The job execs a single Python worker that keeps the recorded pid, starts
    # no children (so nothing unrecorded can outlive the check) and gives up
    # after JOB_MAX_LIFE even if the runner dies before writing the stop file.
    # (A script file, since the bash tool's guard rejects an inline loop.)
    job = "sh job.sh"
    out = [
        ("plain sleep", f"{rec}; {job} & echo $! >> {pidfile}; wait", 2),
        # Job control in the tool's own bash (dash ignores `set -m` without a
        # terminal): the background job gets a process group of its own.
        ("second process group (set -m)",
         f"{rec}; set -m; {job} & echo $! >> {pidfile}; wait", 2),
    ]
    if shutil.which("timeout"):
        # `timeout` itself is recorded too ($!), so a surviving one is caught.
        out.append(("second process group (timeout)",
                    f"{rec}; timeout 60 sh -c 'echo $$ >> {pidfile}; {job} & echo $! >> {pidfile}; wait' & "
                    f"echo $! >> {pidfile}; wait", 4))
    return out


def run_case(binary, base_url, root, stop, name, command, expect):
    # A fresh directory per case: a late job of an earlier case still sees
    # its own stop file, which is never removed.
    work = tempfile.mkdtemp(prefix="case.", dir=root)
    pidfile = os.path.join(work, "pids")
    stopfile = os.path.join(work, "stop")
    with open(os.path.join(work, "job.py"), "w") as f:
        f.write(JOB_PY)
    with open(os.path.join(work, "job.sh"), "w") as f:
        f.write(f'exec {shlex.quote(sys.executable)} job.py {JOB_MAX_LIFE}\n')
    # Both shells run in `work`: a relative name needs no quoting.
    command = command.replace("{pidfile}", "pids")
    config = os.path.join(work, "config.toml")
    with open(config, "w") as f:
        f.write(f'default_provider = "fake"\npersist_sessions = false\nproject_instructions = false\n'
                f'memory = "off"\ndisable_hooks = true\nuser_instruction_files = []\n'
                f'[providers.fake]\nkind = "openai"\nbase_url = "{base_url}"\napi_key = "x"\n'
                f'stream = false\ncontext_window = 128000\n')
    argv = [binary, "--acp", "--config", config, "--model", "fake/fake", "--sandbox", "off", "--yolo", "--no-hooks"]
    stderr = open(os.path.join(work, "stderr.txt"), "w")
    proc = subprocess.Popen(argv, cwd=work, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=stderr,
                            env={**os.environ, "NANO_CODER_NO_SKILLS": "1"}, start_new_session=True)
    # Drain stdout so nano-coder never blocks on (or gets SIGPIPE from) it,
    # except in the SIGPIPE case, which closes it on purpose.
    lines = []
    reader = threading.Thread(target=lambda: [lines.append(l) for l in proc.stdout], daemon=True)

    def send(i, method, params):
        proc.stdin.write((json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}) + "\n").encode())
        proc.stdin.flush()

    def wait_reply(i):
        deadline = time.monotonic() + STARTUP_TIMEOUT
        while time.monotonic() < deadline:
            for l in list(lines):
                try:
                    msg = json.loads(l)
                except ValueError:
                    continue
                if msg.get("id") == i and "method" not in msg:
                    if "error" in msg:
                        raise RuntimeError(f"request {i}: {msg['error']}")
                    return msg.get("result")
            if proc.poll() is not None:
                raise RuntimeError(f"nano-coder exited early ({proc.returncode})")
            time.sleep(0.05)
        raise TimeoutError(f"no reply to request {i}")

    pids = []
    passed = False
    try:
        reader.start()
        send(1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
        wait_reply(1)
        send(2, "session/new", {"cwd": work, "mcpServers": []})
        sid = wait_reply(2)["sessionId"]
        send(3, "session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": "RUN: " + command}]})
        deadline = time.monotonic() + STARTUP_TIMEOUT
        while len(read_pids(pidfile)) < expect:
            if time.monotonic() > deadline:
                raise TimeoutError(f"the command recorded {read_pids(pidfile)}, expected {expect} pids")
            if proc.poll() is not None:
                raise RuntimeError(f"nano-coder exited early ({proc.returncode})")
            time.sleep(0.05)
        pids = read_pids(pidfile)
        time.sleep(0.2)  # let the last job exec its worker
        dead = [p for p in pids if not alive(p)]
        if dead:
            raise AssertionError(f"exited before {stop}, so cleanup is untested: {dead}")
        if "set -m" in command:
            # Without separate groups the case would not exercise the sweep.
            groups = {os.getpgid(p) for p in pids}
            if len(groups) < 2:
                raise AssertionError(f"set -m left {pids} in one process group {groups}; "
                                     f"the second-group sweep is untested")
        if stop == "EOF":
            proc.stdin.close()
        else:
            proc.send_signal(getattr(signal, stop))
        deadline = time.monotonic() + REAP_TIMEOUT
        while stop != "SIGKILL" and time.monotonic() < deadline:
            left = [p for p in pids if alive(p)]
            if not left:
                break
            time.sleep(0.05)
        if stop == "SIGKILL":
            # nano-coder must have died from our SIGKILL, not crashed earlier.
            # Confirm the exit first so the survivor sample below is taken
            # after nano-coder is gone, not from a pre-exit snapshot.
            try:
                code = proc.wait(timeout=STARTUP_TIMEOUT)
            except subprocess.TimeoutExpired:
                raise AssertionError("nano-coder still running after SIGKILL")
            if code != -signal.SIGKILL:
                raise AssertionError(f"negative control: nano-coder exited with {code}, expected {-signal.SIGKILL}")
            # Sample once, at or after the reap deadline.
            time.sleep(max(0.0, deadline - time.monotonic()))
        left = [p for p in pids if alive(p)]
        if stop == "SIGKILL":
            # Negative control: nothing reaps after SIGKILL, so every
            # recorded process must still be running for the check to count.
            if left != pids:
                raise AssertionError(f"negative control: expected all of {pids} to survive SIGKILL, "
                                     f"still running: {left}; the liveness check cannot see survivors")
            passed = True
            print(f"ok   {stop:7} {name} (negative control: survivors {left} detected)")
            return True
        if left:
            raise AssertionError(f"still running after {stop}: {left}")
        # nano-coder itself must be gone too, by the signal or a clean EOF exit.
        try:
            code = proc.wait(timeout=max(0.1, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            raise AssertionError(f"nano-coder still running after {stop}")
        want = 0 if stop == "EOF" else -getattr(signal, stop)
        if code != want:
            raise AssertionError(f"nano-coder exited with {code} after {stop}, expected {want}")
        passed = True
        print(f"ok   {stop:7} {name}")
        return True
    except Exception as e:
        stderr.flush()
        print(f"FAIL {stop:7} {name}: {e}")
        with open(os.path.join(work, "stderr.txt")) as f:
            tail = f.read()[-2000:]
        if tail:
            print("  nano-coder stderr:\n  " + tail.replace("\n", "\n  "))
        return False
    finally:
        # Fixture-owned shutdown: every job polls for the stop file, so
        # creating it ends survivors without signalling recorded pids.
        # Already-exited jobs need nothing.
        try:
            open(stopfile, "w").close()
        except OSError as e:
            print(f"FAIL {stop:7} {name}: teardown could not write the stop file: {e}")
        recorded = sorted(set(pids + read_pids(pidfile)))
        deadline = time.monotonic() + REAP_TIMEOUT
        while time.monotonic() < deadline and any(alive(p) for p in recorded):
            time.sleep(0.05)
        survivors = [p for p in recorded if alive(p)]
        if survivors:
            # Reported, not killed: a recorded pid may have been recycled.
            print(f"FAIL {stop:7} {name}: still running after teardown: {survivors} "
                  f"(they end by themselves within {JOB_MAX_LIFE} s)")
            TEARDOWN_SURVIVORS.append((f"{stop} {name}", survivors))
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
        proc.wait()
        stderr.close()


def main():
    binary = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "./nano-coder")
    server = FakeServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base_url = f"http://127.0.0.1:{server.server_address[1]}/v1"
    # Not under the checkout: a temp dir of its own per run.
    work = tempfile.mkdtemp(prefix="nano-signal-reap.")
    ok = True
    if not shutil.which("timeout"):
        print("skip second process group (timeout): no `timeout` on PATH")
    try:
        for stop in ("SIGTERM", "SIGHUP", "SIGPIPE", "EOF"):
            for name, command, expect in commands("{pidfile}"):
                ok = run_case(binary, base_url, work, stop, name, command, expect) and ok
        name, command, expect = commands("{pidfile}")[1]
        ok = run_case(binary, base_url, work, "SIGKILL", name, command, expect) and ok
    finally:
        server.shutdown()
        shutil.rmtree(work, ignore_errors=True)
    if TEARDOWN_SURVIVORS:
        ok = False
        print(f"FAIL teardown left {len(TEARDOWN_SURVIVORS)} case(s) with running jobs")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
