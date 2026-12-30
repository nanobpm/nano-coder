#!/usr/bin/env python3
"""Output styles (issue #90) through the real binary: usage: test-output-style.py BIN

Runs nano-coder with the offline mock model, in a scratch HOME and repository,
and reads the system prompt and settings from the session logs it writes.
"""
import fcntl, json, os, pty, select, shutil, struct, subprocess, sys, tempfile, termios, time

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


def interactive(args, steps):
    """Type each line of `steps` once the text before it shows; the screen's text."""
    pid, fd = pty.fork()
    if pid == 0:
        fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 200, 0, 0))
        os.chdir(repo)
        os.execve(binary, [binary, "--yolo", "--sandbox", "off", *args], env)
    out, mark = "", 0

    def wait(text):
        nonlocal out, mark
        end = time.monotonic() + 30
        while text not in out[mark:]:
            assert time.monotonic() < end, "no %r in %r" % (text, out[mark:])
            if select.select([fd], [], [], 0.2)[0]:
                try:
                    out += os.read(fd, 65536).decode("utf-8", "replace")
                except OSError:
                    break
        assert text in out[mark:], (text, out[mark:])
        mark = len(out)
    try:
        for line, expect in steps:
            if line is not None:
                os.write(fd, line.encode())
                time.sleep(0.2)
                os.write(fd, b"\r")
            wait(expect)
        os.write(fd, b"/exit")
        time.sleep(0.2)
        os.write(fd, b"\r")
        end = time.monotonic() + 30
        while os.waitpid(pid, os.WNOHANG)[0] == 0:
            assert time.monotonic() < end, "did not exit"
            if select.select([fd], [], [], 0.1)[0]:
                try:
                    os.read(fd, 65536)
                except OSError:
                    pass
        pid = 0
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

    # The repository's style, and the switch that turns its instructions off.
    write(os.path.join(styles, "pirate.md"), "---\nname: Pirate\ndescription: Arr\n---\nTalk like a pirate.\n")
    run("--output-style", "pirate")
    system, names = recorded(newest())
    assert "Talk like a pirate." in system and names == ["Pirate"], names
    set_config("project_instructions = false\n")
    run("--output-style", "pirate", ok=False)

    set_config()
    # ACP: from the flag or config, recorded in the session's log.
    acp = subprocess.run([binary, "--acp", "--sandbox", "off", "--output-style", "concise"], cwd=repo, env=env, text=True,
                         capture_output=True, timeout=60, input="".join(json.dumps(m) + "\n" for m in (
                             {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1}},
                             {"jsonrpc": "2.0", "id": 2, "method": "session/new",
                              "params": {"cwd": repo, "mcpServers": []}})))
    assert '"outputStyle":"concise"' in acp.stdout.replace("\\/", "/"), (acp.stdout, acp.stderr)
    system, names = recorded(newest())
    assert "# Output style: concise" in system and names == ["concise"], names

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
    print("ok")
finally:
    shutil.rmtree(root)
