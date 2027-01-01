#!/usr/bin/env python3
"""Integration test: session messages between two machines (issues #663, #664).

Two "machines" are two homes, each with its own config, session logs and peer
registry. A stand-in `ssh` on PATH runs the remote command in the other home,
so the real `nano-coder --acp` sessions, their diallers and the real
`nano-coder peers bridge` do everything else. A fake OpenAI-compatible
endpoint turns prompts into tool calls and records what the tools answered.

Usage: scripts/test-peer-bridge.py [path/to/nano-coder]
"""
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import uuid
from http.server import BaseHTTPRequestHandler

from fakeserver import FakeServer

TIMEOUT = 40
RESULTS = {}  # prompt token -> what its tool answered
SEEN = []  # every peer message a model was given: its text
RAW = []  # the same, with their labels
LOST = []  # every report of undelivered messages a model was given
REFUSED = []  # answers to PINGPONG replies that were not delivered

# The stand-in: `ssh <options> -- <destination> <command>`.
SSH = """#!/bin/sh
root=$(dirname "$(dirname "$0")")
while [ "$1" != "--" ]; do shift; done
dest=$2
echo "$$ $dest" >> "$root/dials"
[ ! -e "$root/hang-$dest" ] || exec sleep 60
if [ -e "$root/offline-$dest" ]; then
    echo "ssh: connect to host $dest: No route to host" >&2
    exit 255
fi
. "$root/$dest/env"
echo "Welcome to $dest"
cd "$HOME"
# The link breaks right before the answer to a message comes back.
if [ -e "$root/drop-$dest" ]; then
    sh -c "exec $3" | awk '/"results":|"status":"(delivered|queued)"/ { system("kill -9 '$$'"); exit } { print; fflush() }'
    exit 255
fi
exec sh -c "exec $3"
"""


def text_of(message):
    text = message.get("content") or ""
    if isinstance(text, list):
        text = "".join(p.get("text", "") for p in text if isinstance(p, dict))
    return text


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        messages = body.get("messages", [])
        last = messages[-1]
        call = None
        if last.get("role") == "tool":
            asked = next(text_of(m) for m in reversed(messages) if m["role"] == "user"
                         and not text_of(m).startswith("[undelivered]"))
            if not asked.startswith("[from "):
                RESULTS[re.search(r"TOKEN=(\w+)", asked).group(1)] = text_of(last)
            elif not text_of(last).startswith(("delivered", "queued")):
                REFUSED.append(text_of(last))
        else:
            text = text_of(last)
            m = re.search(r"CALL (\w+) (\{.*\}) TOKEN=", text, re.S)
            # First: its label holds the sender's title, which is a CALL here.
            peer = re.match(r"\[from ([^\] ]+)[^\]]*\] (.*)", text, re.S)
            if text.startswith("[undelivered]"):
                LOST.append(text)
            elif peer:
                RAW.append(text)
                SEEN.append(f"[from {peer.group(1)}] {peer.group(2)}")
                if "PINGPONG" in peer.group(2):
                    call = ("session_send", json.dumps({"to": peer.group(1), "text": "PINGPONG"}))
            elif m:
                call = (m.group(1), m.group(2))
        if call:
            message = {"role": "assistant", "content": None, "tool_calls": [{
                "id": "c" + uuid.uuid4().hex[:8], "type": "function",
                "function": {"name": call[0], "arguments": call[1]}}]}
        else:
            message = {"role": "assistant", "content": "done"}
        payload = json.dumps({
            "id": "fake", "object": "chat.completion", "model": "fake",
            "choices": [{"index": 0, "message": message, "finish_reason": "tool_calls" if call else "stop"}],
            "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15}}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


def until(what, check, timeout=TIMEOUT):
    deadline = time.monotonic() + timeout
    while True:
        got = check()
        if got:
            return got
        if time.monotonic() > deadline:
            raise AssertionError(f"timed out: {what}")
        time.sleep(0.05)


class World:
    """One test's two machines."""

    def __init__(self, binary, url, root):
        self.root, self.binary, self.url, self.sessions = root, binary, url, []
        os.makedirs(f"{root}/bin")
        with open(f"{root}/bin/ssh", "w") as f:
            f.write(SSH)
        os.chmod(f"{root}/bin/ssh", 0o755)
        os.symlink(binary, f"{root}/bin/nano-coder")

    def machine(self, name, remotes, extra=""):
        home = f"{self.root}/{name}"
        os.makedirs(f"{home}/config/nano-coder")
        env = {"HOME": home, "XDG_CONFIG_HOME": f"{home}/config", "XDG_DATA_HOME": f"{home}/data",
               "NANO_CODER_PEERS": f"{home}/peers", "NANO_CODER_SESSIONS": f"{home}/sessions",
               "PATH": f"{self.root}/bin:{os.environ['PATH']}",
               "NANO_CODER_NO_SKILLS": "1"}
        with open(f"{home}/env", "w") as f:
            f.writelines(f"export {k}='{v}'\n" for k, v in env.items())
        with open(f"{home}/config/nano-coder/config.toml", "w") as f:
            f.write(f'default_provider = "fake"\nproject_instructions = false\nmemory = "off"\ndisable_hooks = true\n'
                    f'user_instruction_files = []\nsession_messages_confirm = false\nsession_titles = false\n'
                    f'session_machine_name = "{name}"\n{extra}\n'
                    f'[providers.fake]\nkind = "openai"\nbase_url = "{self.url}"\napi_key = "x"\nstream = false\n'
                    f'context_window = 128000\n')
            for r, trust in remotes.items():
                f.write(f'[[session_remotes]]\nname = "{r}"\nssh = "{r}"\ntrust = {str(trust).lower()}\n')

    def session(self, machine, name, **env):
        s = Session(self, machine, name, env)
        self.sessions.append(s)
        return s

    def dials(self, dest=None):
        try:
            with open(f"{self.root}/dials") as f:
                rows = [l.split() for l in f]
        except FileNotFoundError:
            return []
        return [int(p) for p, d in rows if dest in (None, d)]

    def running(self):
        """The pids of this world's links that are alive.

        The stand-in execs the bridge, so a link is one pid from `dials`.
        Asked with signal 0, not `ps`: a macOS sandbox can't run that.
        """
        def alive(pid):
            try:
                os.kill(pid, 0)
                return True
            except OSError:
                return False
        return [p for p in self.dials() if alive(p)]

    def state(self, machine, remote):
        try:
            with open(f"{self.root}/{machine}/peers/remotes/{remote}.state") as f:
                return json.load(f)
        except (FileNotFoundError, ValueError):
            return {}

    def linked(self, a, b, known_as=None):
        """`a` and `b` have a link, on which `b` calls `a` `known_as`."""
        until(f"{a} and {b} link", lambda: self.state(a, b).get("phase") == "live"
              and self.state(b, known_as or a).get("phase") == "live")

    def close(self):
        for s in self.sessions:
            if s.proc.poll() is None:
                s.proc.stdin.close()
        for s in self.sessions:
            s.kill()


class Session:
    def __init__(self, world, machine, name, more):
        self.lines, self.next, self.world, self.machine = [], 1, world, machine
        home = f"{world.root}/{machine}"
        env = {**os.environ}
        with open(f"{home}/env") as f:
            env.update(re.findall(r"export (\w+)='(.*)'", f.read()))
        env.update(more)
        self.err = open(f"{home}/{name}.stderr", "w+")
        self.proc = subprocess.Popen(
            [world.binary, "--acp", "--session-messages", "--name", name, "--model", "fake/fake", "--sandbox", "off",
             "--yolo", "--no-hooks"], cwd=home, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=self.err, start_new_session=True)
        threading.Thread(target=lambda: [self.lines.append(json.loads(l)) for l in self.proc.stdout if l.startswith(b"{")],
                         daemon=True).start()
        self.ask("initialize", {"protocolVersion": 1, "clientCapabilities": {}})
        self.id = self.ask("session/new", {"cwd": home, "mcpServers": []})["sessionId"]

    def ask(self, method, params):
        i, self.next = self.next, self.next + 1
        self.proc.stdin.write((json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}) + "\n").encode())
        self.proc.stdin.flush()

        def reply():
            assert self.proc.poll() is None, f"nano-coder exited early: {self.stderr()}"
            return next((m for m in list(self.lines) if m.get("id") == i and "method" not in m), None)
        got = until(f"{method} answered", reply)
        assert "error" not in got, got
        return got["result"]

    def call(self, tool, **args):
        """Have the session's model call `tool`; what the tool answered."""
        token = uuid.uuid4().hex
        self.ask("session/prompt", {"sessionId": self.id, "prompt": [
            {"type": "text", "text": f"CALL {tool} {json.dumps(args)} TOKEN={token}"}]})
        return RESULTS[token]

    def send(self, to, text, **more):
        return self.call("session_send", to=to, text=text, **more)

    def reach(self, to, text):
        """Send `text` to `to` on another machine until its session takes it at once.

        A try made while the link is changing is kept on disk instead. It is
        settled before the next one, which would only line up behind it (and
        use up the hourly cap); nothing of ours waits when this returns.
        """
        def sent():
            said = self.send(to, text)
            if KEPT in said:
                until("the kept message is settled", lambda: queue_of(self.world, self.machine, to.split("@")[1]) is None, 90)
            return taken(said)
        until(f"{to} takes {text!r}", sent)

    def stderr(self):
        with open(self.err.name) as f:
            return f.read()

    def quit(self):
        self.proc.stdin.close()
        self.proc.wait(TIMEOUT)

    def kill(self):
        try:
            self.proc.wait(10)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
        self.err.close()


def got(text):
    return [s for s in list(SEEN) if text in s]


def has(answer, *parts):
    for p in parts:
        assert p in answer, f"{p!r} not in {answer!r}"


# In the answer for a message that waits on the sender's disk. That answer also
# says "delivered once when", so looking for "delivered" can't tell them apart.
KEPT = "kept on this machine until"


def taken(answer):
    """Whether the target session has the message now: idle, or mid-turn in its queue."""
    return answer.startswith(("delivered: ", "queued: ")) and KEPT not in answer


def has_taken(answer):
    assert taken(answer), f"not taken by the target: {answer!r}"


def both_ways(w):
    """One side dials; both send, reply and list over the one link."""
    w.machine("laptop", {"server": True})
    # The server knows the laptop but can't dial it, so it goes by its claim.
    w.machine("server", {})
    a, a2, b = w.session("laptop", "perf"), w.session("laptop", "docs"), w.session("server", "engine")
    w.linked("laptop", "server")
    # The server doesn't trust it: refused by a session that can't ask, though confirm is off.
    has(a.send("engine@server", "hello-untrusted"), "refused", "confirm")
    assert not got("hello-untrusted")
    has_taken(b.send("perf@laptop", "hello-back"))
    until("arrives", lambda: got("hello-back"))
    has(got("hello-back")[0], "[from engine@server")
    listing = a2.call("sessions_list")
    has(listing, f"{b.id}@server", "[machine: server]", "[name: engine]", a.id)
    only = a.call("sessions_list", machine="server")
    assert a.id not in only and b.id in only, only
    assert b.id not in a.call("sessions_list", machine="laptop")
    has(b.call("sessions_list"), f"{a.id}@laptop", f"{a2.id}@laptop")
    # One limit over all machines, this one first.
    has(a.call("sessions_list", limit=2), a.id, a2.id, "(1 more on other machines")
    assert b.id not in a.call("sessions_list", limit=2)
    # A session that keeps its log elsewhere is found through the registry.
    c = w.session("server", "elsewhere", NANO_CODER_SESSIONS=f"{w.root}/server/other-logs")
    has(a.call("sessions_list", machine="server"), b.id, f"{c.id}@server")
    has(a.send(f"{c.id}@server", "x"), "refused", "confirm")
    has(a.send("elsewhere@server", "y"), "refused", "confirm")
    # No fall-through, and the local rules on the other side.
    assert "server" not in a.send("engine", "x").split("sessions")[0], "a bare name never leaves the machine"
    has(a.send("nobody@server", "x"), "not running")
    has(a.send("perf@nowhere", "x"), "unreachable")
    has_taken(b.send(a.id[:-2] + "@laptop", "by-prefix"))
    assert len(w.dials()) == 1, "one link for both sessions"
    # The origin is in the receiving session's log.
    logs = subprocess.run(["grep", "-rl", f"{b.id}@server", f"{w.root}/laptop/sessions"], capture_output=True, text=True).stdout
    assert a.id in logs, logs


def handover(w):
    """The owner dies: another session takes the link over; the last exit leaves nothing."""
    w.machine("laptop", {"server": True})
    w.machine("server", {"laptop": True})
    open(f"{w.root}/offline-laptop", "w").close()
    a = w.session("laptop", "perf")
    w.linked("laptop", "server", "laptop-unverified")
    a2, b = w.session("laptop", "docs"), w.session("server", "engine")
    assert len(w.dials("server")) == 1
    a.proc.kill()
    until("a second dial", lambda: len(w.dials("server")) == 2)
    until("one link", lambda: len(w.running()) == 1)
    b.reach("docs@laptop-unverified", "after-handover")
    until("arrives", lambda: got("after-handover"))
    a2.quit()
    until("nothing left", lambda: not w.running(), 10)
    has(b.send("docs@laptop-unverified", "x"), "queued: machine offline")


def reconnect(w):
    """A killed link comes back; nothing is delivered twice; local use never waits."""
    w.machine("laptop", {"server": True, "gone": False, "slow": False})
    w.machine("server", {"laptop": True})
    for f in ("offline-gone", "hang-slow", "offline-laptop"):
        open(f"{w.root}/{f}", "w").close()
    a, a2, b = w.session("laptop", "perf"), w.session("laptop", "docs"), w.session("server", "engine")
    w.linked("laptop", "server", "laptop-unverified")
    for i in range(3):
        has_taken(b.send("perf@laptop-unverified", f"round-{i}."))
        until("arrives", lambda: got(f"round-{i}."))
        os.kill(w.dials("server")[-1], signal.SIGKILL)
        until("redial", lambda: len(w.dials("server")) == i + 2)
        w.linked("laptop", "server", "laptop-unverified")
    time.sleep(1)
    assert [len(got(f"round-{i}.")) for i in range(3)] == [1, 1, 1]
    start = time.monotonic()
    has_taken(a.send("docs", "local"))
    has(a.send("x@gone", "x"), "queued: machine offline", "No route to host")
    listing = a.call("sessions_list")
    took = time.monotonic() - start
    has(listing, a2.id, b.id, "gone: unreachable", "slow: unreachable")
    assert took < 4, f"unreachable machines held things up for {took:.1f} s"
    until("the user is told why", lambda: "gone is unreachable: ssh: connect" in a.stderr() + a2.stderr())
    for s in (a, a2, b):
        s.quit()
    until("nothing left", lambda: not w.running(), 10)


def both_dial(w):
    """Both sides configured: one link stays, each message arrives once."""
    w.machine("laptop", {"server": True})
    w.machine("server", {"laptop": True})
    a, b = w.session("laptop", "perf"), w.session("server", "engine")
    w.linked("laptop", "server")
    until("one link", lambda: len(w.running()) == 1)
    # Each knows the other by its key now, so both directions are trusted.
    a.reach("engine@server", "warm-up")
    b.reach("perf@laptop", "warm-up")
    a.send("engine@server", "from-a")
    b.send("perf@laptop", "from-b")
    until("both arrive", lambda: got("from-a") and got("from-b"))
    time.sleep(3)
    assert len(w.running()) == 1, w.running()
    assert len(got("from-a")) == 1 and len(got("from-b")) == 1, SEEN
    assert "unverified" not in got("from-a")[0]
    a.quit()
    b.quit()
    until("nothing left", lambda: not w.running(), 10)


def trusting(w):
    """Two machines that know each other by their keys; from now on only the laptop dials."""
    w.machine("laptop", {"server": True})
    w.machine("server", {"laptop": True})
    a, b = w.session("laptop", "perf"), w.session("server", "engine")
    w.linked("laptop", "server")
    a.reach("engine@server", "warm-up")
    b.reach("perf@laptop", "warm-up")
    del LOST[:]  # a warm-up kept, then refused before the machines knew each other
    open(f"{w.root}/offline-laptop", "w").close()
    return a, b


def cut(w, flag):
    """End the link; dials to the server meet `flag` until it is removed."""
    open(f"{w.root}/{flag}-server", "w").close()
    for pid in w.running():
        os.kill(pid, signal.SIGKILL)


def queue_of(w, machine="laptop", remote="server"):
    try:
        with open(f"{w.root}/{machine}/peers/remotes/{remote}.queue") as f:
            return json.load(f)
    except FileNotFoundError:
        return None


def offline(w):
    """Messages sent while the link is down wait on disk, and arrive once, together, after a restart."""
    a, b = trusting(w)
    a2 = w.session("laptop", "docs")
    cut(w, "offline")
    until("down", lambda: w.state("laptop", "server").get("phase") == "down")
    has(a.send("engine@server", "late-1"), "queued: machine offline", "kept on this machine until", "couldn't be checked")
    has(a.send("engine@server", "late-2"), "queued")
    has(a.send(f"{b.id}@server", "late-3"), "queued")
    has(a2.send("nobody@server", "lost-1"), "queued")
    path = f"{w.root}/laptop/peers/remotes/server.queue"
    assert os.stat(path).st_mode & 0o777 == 0o600
    a.quit()
    # As if they had been sent two hours ago.
    q = queue_of(w)
    assert len(q["waiting"]) == 4, q
    for m in q["waiting"]:
        m["sent"] -= 7200
    with open(path, "w") as f:
        json.dump(q, f)
    a = w.session("laptop", "perf")
    turns = len(RAW)
    os.unlink(f"{w.root}/offline-server")
    until("arrives", lambda: got("late-1"), 90)
    until("settled", lambda: queue_of(w) is None)
    until("the sender is told", lambda: LOST)
    time.sleep(3)
    assert len(RAW) == turns + 1, RAW[turns:]
    text = RAW[-1]
    has(text, "[from perf@laptop", "2 hours ago]")
    assert text.index("late-1") < text.index("late-2") < text.index("late-3"), text
    assert len(LOST) == 1, LOST
    has(LOST[0], "nobody@server", "not running", "lost-1")
    has_taken(a.send("engine@server", "live-again"))


def lost_answer(w):
    """The link breaks between delivery and its answer: exactly one delivery, also after the receiver restarts."""
    a, b = trusting(w)
    cut(w, "offline")
    until("down", lambda: w.state("laptop", "server").get("phase") == "down")
    open(f"{w.root}/drop-server", "w").close()
    os.unlink(f"{w.root}/offline-server")
    until("up", lambda: w.state("laptop", "server").get("phase") == "live")
    has(a.send("engine@server", "once-live"), "queued", "may or may not have arrived")
    until("arrives", lambda: got("once-live"))
    assert queue_of(w)["waiting"][0]["maybe"] > time.time(), "it may still arrive, so it can't be discarded"
    has(a.send("engine@server", "once-queued"), "queued")
    until("arrives", lambda: got("once-queued"), 90)
    assert len(queue_of(w)["waiting"]) >= 2, "their answers were lost"
    b.quit()
    w.session("server", "engine")
    os.unlink(f"{w.root}/drop-server")
    until("settled", lambda: queue_of(w) is None, 90)
    time.sleep(1)
    assert [len(got("once-live")), len(got("once-queued"))] == [1, 1], SEEN
    assert not LOST, LOST


def limits(w):
    """The hop limit and the hourly cap hold across the link."""
    w.machine("laptop", {"server": True}, "session_messages_max_hops = 4")
    w.machine("server", {"laptop": True}, "session_messages_max_hops = 4\nsession_messages_max_per_hour = 3")
    open(f"{w.root}/offline-laptop", "w").close()
    a, b = w.session("laptop", "perf"), w.session("server", "engine")
    w.linked("laptop", "server", "laptop-unverified")
    # The server knows the laptop only by its claim until it could dial it,
    # so its trust doesn't apply and it goes by a name that says so.
    has(a.send("engine@server", "claimed"), "refused")
    has_taken(b.send("perf@laptop-unverified", "PINGPONG"))
    until("a refused reply", lambda: REFUSED)
    has(REFUSED[-1], "refused")
    for i in range(2):
        has_taken(b.send("perf@laptop-unverified", f"cap-{i}"))
    has(b.send(a.id + "@laptop-unverified", "cap-3"), "rate limit")


def hops(w):
    """Two trusting sessions answering each other stop at the hop limit."""
    w.machine("laptop", {"server": True}, "session_messages_max_hops = 4")
    w.machine("server", {"laptop": True}, "session_messages_max_hops = 4")
    a = w.session("laptop", "perf")
    w.session("server", "engine")
    w.linked("laptop", "server")
    a.reach("engine@server", "hi")
    del SEEN[:], REFUSED[:]
    has_taken(a.send("engine@server", "PINGPONG"))
    until("the limit", lambda: REFUSED)
    has(REFUSED[-1], "session_messages_max_hops")
    time.sleep(0.5)
    assert len(got("PINGPONG")) == 4, SEEN


def asks(w):
    """An interactive session puts an untrusted machine's message to its user, though confirm is off."""
    w.machine("laptop", {"server": True})
    w.machine("server", {"gone": False}, "session_messages = true")
    open(f"{w.root}/offline-gone", "w").close()
    p = subprocess.Popen(["sh", "-c", f'. "{w.root}/server/env"; cd "$HOME"; exec "{w.binary}" --name engine '
                          "--model fake/fake --sandbox off --no-hooks"], stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    try:
        a = w.session("laptop", "perf")
        w.linked("laptop", "server")
        until("listening", lambda: "[name: engine]" in a.call("sessions_list", machine="server"))
        # Without a terminal the prompt may or may not wake by itself, so the
        # answer (no) can come before the sender is told to wait for it.
        said = a.send("engine@server", "please-run")
        assert said.startswith(("awaiting confirmation", "refused: declined by the target session's user")), said
        until("gone's failure", lambda: w.state("server", "gone").get("phase") == "down")
        time.sleep(1)
    finally:
        try:
            out = p.communicate(b"/messages\n", timeout=15)[0].decode()
        except subprocess.TimeoutExpired:
            p.kill()
            raise
    # The picker needs a terminal; without one the answer is no.
    has(out, "Message [from perf@laptop", "please-run", "declined]")
    has(out, "laptop: linked, 1 session listening", "gone: unreachable (ssh: connect")
    has(out, "[messages: gone is unreachable: ssh: connect")
    assert not got("please-run")


def main():
    binary = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "./nano-coder")
    server = FakeServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    ok = True
    names = sys.argv[2:]
    for case in (both_ways, handover, reconnect, both_dial, limits, hops, offline, lost_answer, asks):
        if names and case.__name__ not in names:
            continue
        del SEEN[:], RAW[:], LOST[:], REFUSED[:]
        # Not in TMPDIR: a macOS one leaves no room for a socket path (at most 104 bytes).
        root = tempfile.mkdtemp(prefix="npb.", dir="/tmp")
        w = World(binary, f"http://127.0.0.1:{server.server_address[1]}/v1", root)
        start = time.monotonic()
        try:
            case(w)
            print(f"ok   {case.__name__} ({time.monotonic() - start:.1f} s)", flush=True)
        except Exception as e:
            ok = False
            line = traceback.extract_tb(e.__traceback__)[1].lineno
            print(f"FAIL {case.__name__} (line {line}): {type(e).__name__}: {e}", flush=True)
            for s in w.sessions:
                print(f"  {s.err.name}:\n    " + s.stderr()[-1500:].replace("\n", "\n    "))
            for m in ("laptop", "server"):
                for r in ("laptop", "server", "laptop-unverified"):
                    print(f"  {m} -> {r}: {w.state(m, r)}")
        finally:
            w.close()
            until("teardown", lambda: not w.running())
            shutil.rmtree(root, ignore_errors=True)
    server.shutdown()
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
