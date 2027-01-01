#!/usr/bin/env python3
"""Output styles (issue #90) through the real binary: usage: test-output-style.py BIN

Runs nano-coder with the offline mock model, in a scratch HOME and repository,
and reads the system prompt and settings from the session logs it writes.
"""
import fcntl, json, os, pty, select, shutil, struct, subprocess, sys, tempfile, termios, threading, time

binary = os.path.abspath(sys.argv[1])
root = os.path.realpath(tempfile.mkdtemp(prefix="nano-style-"))
repo, home = os.path.join(root, "repo"), os.path.join(root, "home")
config = os.path.join(home, ".config", "nano-coder")
styles = os.path.join(repo, ".nano-coder", "output-styles")
for d in (styles, config, os.path.join(repo, ".git")):
    os.makedirs(d)
env = {k: v for k, v in os.environ.items()
       if not k.startswith(("NANO_", "AGENTIC_", "XDG_", "HERDR"))}
env.update(HOME=home, TERM="xterm-256color", NANO_CODER_CONFIG=os.path.join(config, "config.toml"))


def write(path, text):
    with open(path, "w") as f:
        f.write(text)


def set_config(extra=""):
    write(env["NANO_CODER_CONFIG"], 'default_provider = "mock"\nmodel = "mock/m"\n'
          'session_dir = "%s/sessions"\n%s' % (root, extra))


def newest():
    d = os.path.join(root, "sessions")
    logs = [os.path.join(b, f) for b, _, fs in os.walk(d) for f in fs if f.endswith(".jsonl") and f != ".index.jsonl"]
    return max(logs, key=os.path.getmtime)


def recorded(path):
    """The first system prompt and the output styles the log recorded."""
    with open(path) as f:
        records = [json.loads(line) for line in f]
    system = next(r["data"]["content"] for r in records
                  if r["type"] == "message" and r["data"]["role"] == "system")
    return system, [r["data"]["output_style"] for r in records
                    if r["type"] == "settings" and "output_style" in r["data"]]


def run(*args, ok=True):
    p = subprocess.run([binary, "-p", "hello", "--sandbox", "off", *args], cwd=repo, env=env, stdin=subprocess.DEVNULL,
                       capture_output=True, text=True, timeout=60)
    assert (p.returncode == 0) == ok, (args, p.returncode, p.stdout, p.stderr)
    return p


def piped(args, before, marker, after):
    """The output of a session fed the lines `before`, then, once `marker` shows, the lines `after`."""
    p = subprocess.Popen([binary, "--sandbox", "off", *args], cwd=repo, env=env, stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        out = b""
        p.stdin.write("".join(line + "\n" for line in before).encode())
        p.stdin.flush()
        end = time.monotonic() + 30
        while marker.encode() not in out:
            assert time.monotonic() < end, "no %r in %r" % (marker, out)
            if select.select([p.stdout], [], [], 0.2)[0]:
                data = os.read(p.stdout.fileno(), 65536)
                assert data, "ended without %r: %r" % (marker, out)
                out += data
        rest = p.communicate("".join(line + "\n" for line in after).encode(), timeout=30)[0]
        assert p.returncode == 0, out + rest
        return (out + rest).decode()
    finally:
        p.kill()
        p.wait()


def interactive(args, steps):
    """Type each line of `steps` (or call it) once the text before it shows; the screen's text."""
    pid, fd = pty.fork()
    if pid == 0:
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 200, 0, 0))
        os.chdir(repo)
        os.execve(binary, [binary, "--yolo", "--sandbox", "off", *args], env)
    out, mark = "", 0

    def read_until(done, what):
        nonlocal out
        end = time.monotonic() + 30
        while not done():
            assert time.monotonic() < end, "no %s in %r" % (what, out[mark:])
            if select.select([fd], [], [], 0.2)[0]:
                try:
                    out += os.read(fd, 65536).decode("utf-8", "replace")
                except OSError:
                    break
        assert done(), (what, out[mark:])

    def wait(text):
        nonlocal mark
        read_until(lambda: text in out[mark:], repr(text))
        mark = len(out)

    def enter(line):
        # Only once the editor reads keys, which it says by turning bracketed paste on. Until then
        # (starting up, or relaunching) the terminal turns Enter into a newline, which submits nothing.
        read_until(lambda: out.rfind("\x1b[?2004h") > out.rfind("\x1b[?2004l"), "key mode")
        os.write(fd, line.encode())
        time.sleep(0.2)
        os.write(fd, b"\r")
    try:
        for line, expect in steps:
            if callable(line):
                # False: not yet. The terminal is read meanwhile, or nano-coder blocks once its buffer is full.
                ran = []  # it must not run again once it has succeeded, and read_until asks twice
                read_until(lambda: ran or line() is not False and not ran.append(True), "end of the turn")
            elif line is not None:
                enter(line)
            if expect is not None:
                wait(expect)
        enter("/exit")
        end = time.monotonic() + 30
        while True:
            done, status = os.waitpid(pid, os.WNOHANG)
            if done:
                break
            assert time.monotonic() < end, "did not exit"
            if select.select([fd], [], [], 0.1)[0]:
                try:
                    os.read(fd, 65536)
                except OSError:
                    pass
        pid = 0
        assert os.waitstatus_to_exitcode(status) == 0, ("exit status", os.waitstatus_to_exitcode(status), out[mark:])
    finally:
        if pid:
            os.kill(pid, 9)
            os.waitpid(pid, 0)
        os.close(fd)
    return out


try:
    set_config()
    run()
    plain, names = recorded(newest())
    assert "# Output style" not in plain and names == ["default"], names

    set_config('output_style = "explanatory"\n')
    run()
    system, names = recorded(newest())
    assert "**Insight:**" in system and names == ["explanatory"], names
    run("--output-style", "concise")  # the flag wins
    system, names = recorded(newest())
    assert system.startswith(plain) and "exactly as thoroughly" in system and names == ["concise"], names
    assert "available: default, concise, explanatory" in run("--output-style", "nope", ok=False).stderr

    # A mistyped name leaves no fork behind; a good one is used by it.
    source = newest()
    sid = json.loads(open(source).readline())["data"]["id"]
    def logs():
        return sorted(f for _, _, fs in os.walk(os.path.join(root, "sessions")) for f in fs if not f.startswith("."))
    before = logs()
    assert "nope" in run("--fork", sid, "--output-style", "nope", ok=False).stderr and logs() == before, logs()
    run("--fork", sid, "--output-style", "explanatory")
    assert newest() != source and recorded(newest())[1][-1] == "explanatory", recorded(newest())[1]

    # An empty name is an error, not "no flag".
    for bad in (["--output-style="], ["--output-style", ""]):
        assert "needs a style name" in run(*bad, ok=False).stderr

    # Your styles sit next to the config in use, relative or not.
    profile = os.path.join(root, "profile")
    os.makedirs(os.path.join(profile, "output-styles"))
    shutil.copy(env["NANO_CODER_CONFIG"], os.path.join(profile, "config.toml"))
    write(os.path.join(profile, "output-styles", "mine.md"), "Profile text.\n")
    os.makedirs(os.path.join(config, "output-styles"))
    write(os.path.join(config, "output-styles", "mine.md"), "Default text.\n")
    for path in (os.path.join(profile, "config.toml"), "../profile/config.toml"):
        run("--config", path, "--output-style", "mine")
        assert "Profile text." in recorded(newest())[0], path

    # The repository's style, and the switch that turns its instructions off.
    write(os.path.join(styles, "pirate.md"), "---\nname: Pirate\ndescription: Arr\n---\nTalk like a pirate.\n")
    run("--output-style", "pirate")
    system, names = recorded(newest())
    assert "Talk like a pirate." in system and names == ["Pirate"], names
    set_config("project_instructions = false\n")
    run("--output-style", "pirate", ok=False)
    # Nor does a config kept in the repository bring them back as your own files.
    inside = os.path.join(repo, ".nano-coder", "config.toml")
    shutil.copy(env["NANO_CODER_CONFIG"], inside)
    for path in (inside, ".nano-coder/config.toml"):
        assert "project_instructions" in run("--config", path, "--output-style", "pirate", ok=False).stderr, path
    os.remove(inside)

    set_config()
    # ACP: from the flag or config, recorded in the session's log.
    acp = subprocess.run([binary, "--acp", "--sandbox", "off", "--output-style", "concise"], cwd=repo, env=env, text=True,
                         capture_output=True, timeout=60, input="".join(json.dumps(m) + "\n" for m in (
                             {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1}},
                             {"jsonrpc": "2.0", "id": 2, "method": "session/new",
                              "params": {"cwd": repo, "mcpServers": []}},
                             {"jsonrpc": "2.0", "id": 3, "method": "session/prompt",
                              "params": {"prompt": [{"type": "text", "text": "hello"}]}})))
    assert '"outputStyle":"concise"' in acp.stdout.replace("\\/", "/"), (acp.stdout, acp.stderr)
    system, names = recorded(newest())
    assert "# Output style: concise" in system and names == ["concise"], names

    # An unknown flag value is refused; an unknown config value is a warning.
    def new_session(*args):
        p = subprocess.run([binary, "--acp", "--sandbox", "off", *args], cwd=root, env=env, text=True, capture_output=True,
                           timeout=60, input=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "session/new",
                                                         "params": {"cwd": repo, "mcpServers": []}}) + "\n")
        return next(r for r in map(json.loads, p.stdout.splitlines()) if r.get("id") == 1)
    assert "nope" in new_session("--output-style", "nope")["error"]["message"]
    assert new_session("--output-style", "pirate")["result"]["_meta"]["outputStyle"] == "Pirate"
    set_config('output_style = "nope"\n')
    assert "nope" in new_session()["result"]["_meta"]["outputStyleWarning"]

    # A deleted working directory fails the request, not the server.
    set_config()
    gone = os.path.join(root, "gone")
    os.makedirs(gone)
    p = subprocess.Popen([binary, "--acp", "--sandbox", "off"], cwd=gone, env=env, text=True, stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    deadline = threading.Timer(60, p.kill)
    deadline.start()
    try:
        def ask(method, params):
            p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": method, "method": method, "params": params}) + "\n")
            p.stdin.flush()
            for line in p.stdout:
                reply = json.loads(line)
                if reply.get("id") == method:
                    return reply
            raise AssertionError("the server ended on %s: %s" % (method, p.stderr.read()))
        ask("initialize", {"protocolVersion": 1})
        os.rmdir(gone)
        hello = {"prompt": [{"type": "text", "text": "hello"}]}
        for method, params in (("session/new", {}), ("session/load", {"sessionId": "x"}), ("session/prompt", hello)):
            assert "working directory" in ask(method, params)["error"]["message"], method
        assert "result" in ask("session/new", {"cwd": repo, "mcpServers": []})
        assert "result" in ask("session/prompt", hello)
        p.communicate(timeout=30)
    finally:
        deadline.cancel()
        p.kill()
        p.wait()

    # Piped commands: only the flag or config sets the style, and /resume and /relaunch keep it.
    set_config()
    run()
    other = newest()
    other_id = json.loads(open(other).readline())["data"]["id"]
    out = piped(["--output-style", "concise"],
                ["/output-style explanatory", "/output-style", "/resume " + other_id, "/output-style", "/relaunch"],
                # The relaunched process's first line: the one before it may still read input until then.
                "--resume %s)\nresumed " % other_id, ["/output-style"])
    assert "needs an interactive terminal" in out and "Resumed session" in out, out
    assert out.count("* concise") == 3, out
    assert recorded(other)[1] == ["default", "concise"], recorded(other)[1]

    # A --output-style whose file is gone: /relaunch says so and the session goes on.
    lost = os.path.join(styles, "lost.md")
    write(lost, "Be lost.\n")
    p = subprocess.Popen([binary, "--sandbox", "off", "--output-style", "lost"], cwd=repo, env=env, text=True,
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        p.stdin.write("hello\n")
        p.stdin.flush()
        end = time.monotonic() + 30
        while True:
            with open(newest()) as f:
                text = f.read()
            if '"output_style":"lost"' in text and '"turn_end"' in text:
                break
            assert time.monotonic() < end and p.poll() is None, "no turn with the style"
            time.sleep(0.05)
        os.remove(lost)
        out = p.communicate("/relaunch\n/output-style\n", timeout=30)[0]
        assert p.returncode == 0 and "Not relaunched: --output-style: no output style named lost" in out, out
        assert "Relaunching" not in out and "Output styles (" in out.split("Not relaunched")[1], out
    finally:
        p.kill()
        p.wait()

    # A config style whose file is gone stays a warning over a piped /relaunch.
    brief = os.path.join(styles, "brief.md")
    write(brief, "Be brief.\n")
    set_config('output_style = "brief"\n')
    p = subprocess.Popen([binary, "--sandbox", "off"], cwd=repo, env=env, text=True, stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        p.stdin.write("hello\n")
        p.stdin.flush()
        # Its output is buffered while it runs; its log shows that it started with the style and answered.
        end = time.monotonic() + 30
        while True:
            with open(newest()) as f:
                text = f.read()
            if '"output_style":"brief"' in text and '"turn_end"' in text:
                break
            assert time.monotonic() < end and p.poll() is None, "no turn with the style"
            time.sleep(0.05)
        os.remove(brief)
        out = p.communicate("/relaunch\n", timeout=30)[0]
        assert p.returncode == 0 and "no output style named brief" in out and "Relaunch" in out, (p.returncode, out)
    finally:
        p.kill()
        p.wait()

    # Interactive: list, switch, use, then resume with the style restored.
    set_config()
    interactive([], [(None, "mock"), ("/output-style", "* default"),
                     ("/output-style concise", "Output style set to concise"),
                     ("/context", "Output style: concise (built-in)"), ("hello", "hello")])
    log = newest()
    assert recorded(log)[1] == ["default", "concise"], recorded(log)[1]
    sid = json.loads(open(log).readline())["data"]["id"]
    interactive(["--resume", sid], [("/context", "Output style: concise (built-in)")])
    interactive(["--resume", sid, "--output-style", "explanatory"],
                [("/context", "Output style: explanatory (built-in)")])
    # A headless run takes the config's, never the log's.
    run("--resume", sid)
    assert recorded(log)[1] == ["default", "concise", "explanatory", "default"], recorded(log)[1]

    # The session's style and the config's are the same missing file: the notice names the style in use.
    write(brief, "Be brief.\n")
    set_config('output_style = "brief"\n')
    sids = []  # one session for each resume: a resume records the style it fell back to
    for _ in range(2):
        run()
        assert recorded(newest())[1] == ["brief"], recorded(newest())[1]
        sids.append(json.loads(open(newest()).readline())["data"]["id"])
    assert sids[0] != sids[1], sids
    gone_note = "output style brief is not available; using default"
    interactive([], [(None, "mock"), ("/context", "Output style: brief"), (lambda: os.remove(brief), None),
                     ("/resume " + sids[0], gone_note), ("/context", "Output style: default")])
    interactive(["--resume", sids[1]], [(None, gone_note), ("/context", "Output style: default")])
    set_config()

    # A log that can't be written: the switch says so, the next turn doesn't start, and the session goes on.
    sessions = os.path.join(root, "sessions")

    def break_log():
        with open(newest()) as f:
            if '"turn_end"' not in f.read():
                return False  # not under the running turn's own records
        os.rename(sessions, sessions + ".away")
        write(sessions, "not a directory")

    def mend_log():
        os.remove(sessions)
        os.rename(sessions + ".away", sessions)
    interactive([], [(None, "mock"), ("hello", "hello"), (break_log, None),
                     ("/output-style concise", "could not record the output style"),
                     ("lost message", "could not start the turn"), (mend_log, None),
                     ("/output-style", "* concise"), ("kept message", "kept message"), ("/context", "Output style: concise")])
    log = newest()
    assert recorded(log)[1] == ["default", "concise"], recorded(log)[1]
    with open(log) as f:
        text = f.read()
    assert "kept message" in text and "lost message" not in text, text
    # Nor does /relaunch or /fork drop the switch: refused until it is recorded, then it carries over.
    interactive([], [(None, "mock"), ("hello", "hello"), (break_log, None),
                     ("/output-style concise", "could not record the output style"),
                     ("/relaunch", "Not relaunched: could not record"), ("/fork", "Can't fork"), (mend_log, None),
                     ("/relaunch", "resumed sess-"),
                     ("/context", "Output style: concise")])
    assert recorded(newest())[1] == ["default", "concise"], recorded(newest())[1]
    print("ok")
finally:
    shutil.rmtree(root)
