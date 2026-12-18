#!/usr/bin/env python3
"""Measure a real nano-coder process's physical footprint over a session (issue #438).

    scripts/measure-footprint.py BINARY [--turns N] [--gap S] [--files N] [--resume-messages N]

Drives `BINARY --acp --model mock/demo` (offline, no model endpoint) through
three phases and prints the resident footprint after each step:

1. `--turns` plain turns, `--gap` seconds apart;
2. one turn with a large tool output (the mock runs `ls -la` in a directory
   of `--files` files), then more plain turns;
3. a fresh process that loads a long session log written by
   scripts/gen-long-session.py (`--resume-messages` messages), then plain turns.

Footprint is RssAnon from /proc/PID/status on Linux (anonymous resident
memory: the GC heap and malloc, not the mapped binary) and `ps -o rss` on
macOS (compare with `footprint PID` / `vmmap --summary PID` there). The GC
heap (`used`/`free`) comes from the `gc` field of the session log's last
`turn_end`. Run it once on a normal build and once on a build whose
`HeapReclaim.atQuietPoint` returns early to compare. Everything lives in a
temporary HOME, so your config and sessions are not touched.
"""
import argparse, json, os, platform, shutil, subprocess, sys, tempfile, time

ap = argparse.ArgumentParser()
ap.add_argument("binary")
ap.add_argument("--turns", type=int, default=40)
ap.add_argument("--gap", type=float, default=1.0)
ap.add_argument("--files", type=int, default=60000)
ap.add_argument("--resume-messages", type=int, default=10000)
ap.add_argument("--dir", default=".", help="where to put the scratch HOME (not /tmp if your sandbox treats it specially)")
args = ap.parse_args()
binary = os.path.abspath(args.binary)
here = os.path.dirname(os.path.abspath(__file__))


def footprint_kb(pid):
    if platform.system() == "Linux":
        with open("/proc/%d/status" % pid) as f:
            for line in f:
                if line.startswith("RssAnon:"):
                    return int(line.split()[1])
    return int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)]).strip())


class Acp:
    def __init__(self, env, cwd):
        self.p = subprocess.Popen([binary, "--acp", "--model", "mock/demo", "--no-hooks", "--sandbox", "off"], cwd=cwd, env=env,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.next = 0
        self.call("initialize", {"protocolVersion": 1})

    def call(self, method, params):
        self.next += 1
        rid = self.next
        self.p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": rid, "method": method, "params": params}) + "\n").encode())
        self.p.stdin.flush()
        while True:
            line = self.p.stdout.readline()
            if not line:
                sys.exit("nano-coder exited during %s" % method)
            msg = json.loads(line)
            if msg.get("id") == rid and "method" not in msg:
                if "error" in msg:
                    sys.exit("%s failed: %s" % (method, msg["error"]))
                return msg.get("result")
            if "method" in msg and "id" in msg:  # a request to the client (e.g. permission): allow it
                opts = (msg.get("params") or {}).get("options") or [{}]
                reply = {"outcome": {"outcome": "selected", "optionId": opts[0].get("optionId", "allow")}}
                self.p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": reply}) + "\n").encode())
                self.p.stdin.flush()

    def prompt(self, sid, text):
        return self.call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": text}]})

    def close(self):
        self.p.stdin.close()
        self.p.wait(timeout=30)


def last_gc(sessions, sid):
    path = os.path.join(sessions, sid + ".jsonl")
    gc = None
    if os.path.exists(path):
        with open(path) as f:
            for line in f:
                if '"turn_end"' in line:
                    gc = json.loads(line).get("data", {}).get("gc", gc)
    return gc


def report(label, acp, sessions, sid):
    gc = last_gc(sessions, sid) or {}
    mb = lambda b: "%.1f" % (b / 1048576.0) if isinstance(b, (int, float)) else "-"
    print("%-28s footprint %7.1f MB   gc used %6s MB free %6s MB" % (
        label, footprint_kb(acp.p.pid) / 1024.0, mb(gc.get("used")), mb(gc.get("free"))), flush=True)


root = tempfile.mkdtemp(prefix="nano-footprint-", dir=args.dir)
try:
    home, sessions, work, big = (os.path.join(root, d) for d in ("home", "sessions", "work", "big"))
    for d in (home, sessions, work, big):
        os.makedirs(d)
    for i in range(args.files):
        open(os.path.join(big, "file-with-a-reasonably-long-name-%07d.txt" % i), "w").close()
    env = dict(os.environ, HOME=home, NANO_CODER_SESSIONS=sessions, XDG_CONFIG_HOME=os.path.join(home, ".config"))

    def turns(acp, sid, n, label):
        for i in range(n):
            acp.prompt(sid, "hello, turn %d" % i)
            time.sleep(args.gap)
            if (i + 1) % 10 == 0 or i + 1 == n:
                report("%s turn %d" % (label, i + 1), acp, sessions, sid)

    print("binary:", binary)
    acp = Acp(env, work)
    report("start", acp, sessions, "-")
    sid = acp.call("session/new", {"cwd": work, "mcpServers": []})["sessionId"]
    turns(acp, sid, args.turns, "plain")
    # The mock answers "list the files" with `ls -la` in the session's cwd.
    sid = acp.call("session/new", {"cwd": big, "mcpServers": []})["sessionId"]
    acp.prompt(sid, "list the files")
    report("after large tool output", acp, sessions, sid)
    turns(acp, sid, args.turns, "after large output,")
    acp.close()

    subprocess.check_call([sys.executable, os.path.join(here, "gen-long-session.py"), sessions, "sess-long",
                           str(args.resume_messages)], stdout=subprocess.DEVNULL)
    acp = Acp(env, work)
    acp.call("session/load", {"sessionId": "sess-long", "cwd": work, "mcpServers": []})
    report("after resume", acp, sessions, "sess-long")
    turns(acp, "sess-long", args.turns, "resumed,")
    acp.close()
finally:
    shutil.rmtree(root, ignore_errors=True)
