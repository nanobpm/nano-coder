/// Secrets by name, never by value (issue #491).
///
/// The user declares a secret in the config (`[secrets.<name>]`, with a
/// `command`, `file` or `env` source and optional `allow` command globs);
/// the agent asks for it by name with the `bash` tool's `secrets` argument.
/// nano-coder resolves it when the command runs, exports it to that one
/// command as `SECRET_<NAME>`, and adds its value to the masker, so the value
/// never enters the agent's context, the session log or the frame.
///
/// The parsing and checks are pure; `resolve` is the I/O edge: it runs a
/// `command` source itself (outside the agent's sandbox), reads a `file`
/// source or looks up an `env` one. Its errors name the secret and the step
/// that failed, never the value or the source's output.
module nano.named_secrets;

@safe:

import std.algorithm : all, canFind, map;
import std.array : array, join, replicate;
import std.format : format;
import std.json : JSONType, JSONValue;
import nano.result : Result, orElse, unwrap, unwrapErr;

/// Where a declared secret's value comes from.
enum SourceKind
{
    command, /// the standard output of a shell command nano-coder runs
    file, /// a file's contents (`~/` allowed)
    env, /// a variable of nano-coder's own environment
}

/// A declared secret's source: its kind and the command, path or variable
/// name (a plain struct, so a `Config` holding it deep-copies to a thread).
struct SecretSource
{
    SourceKind kind; /// which key gave it
    string spec; /// the key's value
}

/// One `[secrets.<name>]` table: what the agent may ask for by name.
struct SecretSpec
{
    string name; /// the table's name, what the agent passes in `secrets`
    SecretSource source; /// exactly one of `command`, `file`, `env`
    /// `allow`: command globs that may receive it (`*` matches anything);
    /// empty means any command.
    string[] allow;
    string purpose; /// `purpose`: one line shown to the agent
}

/// The `[secrets]` keys that are masking settings, not secret tables.
private immutable maskingKeys = ["mask", "mask_keys", "allow", "files", "fragments"];

/// The secrets declared in a parsed `[secrets]` table: every sub-table is
/// one. An error names the table and what is wrong with it.
Result!(SecretSpec[], string) parseSecretSpecs(JSONValue table) pure
{
    alias R = Result!(SecretSpec[], string);
    SecretSpec[] specs;
    if (table.type != JSONType.object) return R.ok(specs);
    foreach (name, v; table.objectNoRef)
    {
        if (maskingKeys.canFind(name) || v.type != JSONType.object) continue;
        if (!validName(name))
            return R.err(format("[secrets.%s]: a secret name has only letters, digits and _", name));
        SecretSpec s;
        s.name = name;
        int sources;
        foreach (k, x; v.objectNoRef)
        {
            if (k == "allow")
            {
                if (x.type != JSONType.array || !x.arrayNoRef.all!(e => e.type == JSONType.string))
                    return R.err(format("[secrets.%s] allow must be an array of strings", name));
                s.allow = x.arrayNoRef.map!(e => e.str).array;
                continue;
            }
            if (x.type != JSONType.string)
                return R.err(format("[secrets.%s] %s must be a string", name, k));
            switch (k)
            {
                case "command": s.source = SecretSource(SourceKind.command, x.str); ++sources; break;
                case "file": s.source = SecretSource(SourceKind.file, x.str); ++sources; break;
                case "env": s.source = SecretSource(SourceKind.env, x.str); ++sources; break;
                case "purpose": s.purpose = x.str; break;
                default: return R.err(format("[secrets.%s]: unknown key %s", name, k));
            }
        }
        if (sources != 1)
            return R.err(format("[secrets.%s] needs exactly one of command, file or env", name));
        // A relative path would be denied against the startup directory but
        // read against the directory at use time (ACP sessions change it).
        if (s.source.kind == SourceKind.file && !isAbsoluteOrHome(s.source.spec))
            return R.err(format("[secrets.%s] file must be an absolute path or start with ~/", name));
        foreach (ref o; specs)
            if (envName(o.name) == envName(name))
                return R.err(format("[secrets.%s] and [secrets.%s] both map to %s", o.name, name, envName(name)));
        specs ~= s;
    }
    import std.algorithm : sort;
    specs.sort!((a, b) => a.name < b.name);
    return R.ok(specs);
}

private bool isAbsoluteOrHome(string p) pure nothrow
{
    import std.algorithm : startsWith;
    return p.startsWith("/") || p.startsWith("~/");
}

/// The masker name prefix of a declared secret's value (`declared:<name>`).
enum declaredPrefix = "declared:";

/// The environment variables of `env` sources: removed from every bash
/// command's inherited environment, so a command reaches such a value only
/// as `SECRET_<NAME>`, through its `allow` check.
string[] envSourceVars(const SecretSpec[] specs) pure
{
    string[] r;
    foreach (ref s; specs)
        if (s.source.kind == SourceKind.env) r ~= s.source.spec;
    return r;
}

/// The `env` secrets whose variable is set in `env` (name and value), so
/// the session masks them from the start: the variable stays readable in
/// nano-coder's own `/proc/<pid>/environ`, so a command could print it
/// before it was ever resolved.
string[2][] presentEnvSecrets(const SecretSpec[] specs, const string[string] env) pure
{
    string[2][] r;
    foreach (ref s; specs)
        if (s.source.kind == SourceKind.env)
            if (auto v = s.source.spec in env)
                if ((*v).length) r ~= [s.name, *v];
    return r;
}

unittest // env secrets present at startup are listed for seeding; others are not
{
    auto s = parsed("[secrets.w]\nenv = \"WORKER_VALUE\"\n[secrets.gone]\nenv = \"UNSET_X\"\n[secrets.c]\ncommand = \"echo hi\"\n");
    auto r = presentEnvSecrets(s, ["WORKER_VALUE": "wv-123456789", "OTHER": "x"]);
    assert(r == [["w", "wv-123456789"]]);
}

private bool validName(string n) pure nothrow
{
    import std.string : representation;
    return n.length && n.representation.all!(c => (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_');
}

/// The environment variable a secret is exported as: `SECRET_` and its
/// name in upper case (`nwf_gateway` → `SECRET_NWF_GATEWAY`).
string envName(string name) pure
{
    import std.uni : toUpper;
    return "SECRET_" ~ name.toUpper;
}

/// Whether `command` may receive `s`: it matches one of the `allow` globs,
/// or there are none. The glob matches the whole command line.
bool allows(const ref SecretSpec s, string command)
{
    import std.regex : matchFirst, regex;
    import nano.permissions : commandGlob;
    if (!s.allow.length) return true;
    foreach (g; s.allow)
        if (!matchFirst(command, regex(commandGlob(g), "s")).empty) return true;
    return false;
}

/// The absolute paths of the `file` sources, which the agent must not read
/// directly: added to `[sandbox] deny_read`, so `read_confine` refuses them
/// to `read_file`, the search tools and sandboxed commands alike.
string[] deniedPaths(const SecretSpec[] specs)
{
    import std.path : absolutePath;
    import nano.paths : expandTilde;
    string[] r;
    foreach (ref s; specs)
        if (s.source.kind == SourceKind.file) r ~= absolutePath(expandTilde(s.source.spec));
    return r;
}

/// The line added to the `bash` tool's description when secrets are
/// declared: their names and purposes, never their values.
string discoveryNote(const SecretSpec[] specs) pure
{
    if (!specs.length) return null;
    string[] items;
    foreach (ref s; specs)
        items ~= s.purpose.length ? format("%s (%s)", s.name, s.purpose) : s.name;
    return " Declared secrets, usable by name with `secrets` (each is exported to that command only as "
        ~ "SECRET_<NAME>; its value is never shown): " ~ items.join(", ") ~ ".";
}

/// The secrets named by a `bash` call's `secrets` argument, checked against
/// the declared ones and their `allow` globs. An error is the message the
/// agent sees.
Result!(const(SecretSpec)[], string) select(const SecretSpec[] specs, const string[] names, string command)
{
    alias R = Result!(const(SecretSpec)[], string);
    const(SecretSpec)[] picked;
    foreach (n; names)
    {
        import std.algorithm : countUntil;
        auto i = specs.countUntil!(s => s.name == n);
        if (i < 0)
            return R.err(specs.length
                ? format("unknown secret %s; declared: %s", n, specs.map!(s => s.name).join(", "))
                : format("unknown secret %s; no secrets are declared (the user adds them as [secrets.<name>] in the config)", n));
        if (!allows(specs[i], command))
            return R.err(format("secret %s may not be passed to this command: it matches none of its allow globs (%s)",
                n, specs[i].allow.join(", ")));
        if (!picked.canFind!(p => p.name == n)) picked ~= specs[i];
    }
    return R.ok(picked);
}

/// The longest value `resolve` accepts from a source.
enum size_t maxSecretBytes = 64 * 1024;

/// How long a `command` source may run.
enum long resolveTimeoutSecs = 30;

/// Resolve `s` to its value. A `command` runs with `bash -c` outside the
/// sandbox, its stderr discarded; one trailing newline is dropped from any
/// source. An error names the secret and the failing step only.
Result!(string, string) resolve(const ref SecretSpec s)
{
    alias R = Result!(string, string);
    string name = s.name;
    Result!(string, string) r;
    final switch (s.source.kind)
    {
        case SourceKind.command: r = runSource(name, s.source.spec); break;
        case SourceKind.file: r = readSource(name, s.source.spec); break;
        case SourceKind.env: r = envSource(name, s.source.spec); break;
    }
    if (r.isErr) return r;
    auto v = r.unwrap("isOk");
    if (v.length && v[$ - 1] == '\n') v = v[0 .. $ - 1];
    if (v.length && v[$ - 1] == '\r') v = v[0 .. $ - 1];
    if (!v.length) return R.err(format("secret %s: its source gave an empty value", name));
    // An exported environment value ends at its first NUL, so the command
    // would see a prefix the full-value masker can't recognise.
    import std.string : indexOf;
    if (v.indexOf('\0') >= 0) return R.err(format("secret %s: its source gave a value containing a NUL byte", name));
    return R.ok(v);
}

private Result!(string, string) envSource(string name, string var)
{
    import std.process : environment;
    alias R = Result!(string, string);
    auto v = environment.get(var);
    if (v is null) return R.err(format("secret %s: environment variable %s is not set", name, var));
    if (v.length > maxSecretBytes)
        return R.err(format("secret %s: environment variable %s is longer than %s bytes", name, var, maxSecretBytes));
    return R.ok(v);
}

/// At most `n` bytes from the start of the file at `path`.
private ubyte[] readAtMost(string path, size_t n)
{
    import std.stdio : File;
    auto f = File(path, "rb");
    auto buf = new ubyte[n];
    size_t got;
    while (got < n)
    {
        auto r = f.rawRead(buf[got .. $]);
        if (!r.length) break;
        got += r.length;
    }
    return buf[0 .. got];
}

private Result!(string, string) readSource(string name, string path)
{
    import std.encoding : isValid;
    import std.file : exists, getSize;
    import std.string : assumeUTF;
    import nano.paths : expandTilde;
    alias R = Result!(string, string);
    auto p = expandTilde(path);
    if (!p.exists) return R.err(format("secret %s: file %s does not exist", name, path));
    // getSize and File throw a FileException naming the path and the
    // errno only, never the content.
    if (p.getSize > maxSecretBytes) return R.err(format("secret %s: file %s is larger than %s bytes", name, path, maxSecretBytes));
    // The file can grow between the size check and the read: read at most
    // one byte past the limit and judge by what was actually read.
    auto v = readAtMost(p, maxSecretBytes + 1).assumeUTF.idup;
    if (v.length > maxSecretBytes) return R.err(format("secret %s: file %s is larger than %s bytes", name, path, maxSecretBytes));
    if (!isValid(v)) return R.err(format("secret %s: file %s is not UTF-8 text", name, path));
    return R.ok(v);
}

private Result!(string, string) runSource(string name, string command)
{
    import core.time : seconds, msecs;
    import std.process : Pid, pipe, spawnProcess, wait, Config;
    import std.stdio : File;
    import nano.clock : monoNow, sleepFor;
    import nano.control : cancelRequested;
    import nano.procreap : track, untrack, sweepSession;
    import nano.safeio : commandChildSetup, exitedUnreaped, killPid, readFd, setNonBlocking;
    alias R = Result!(string, string);
    auto p = pipe();
    // The source leads a session of its own, tracked at once, so a signal to
    // nano-coder kills it too and every descendant (`sleep 300 & wait`) is
    // swept when it ends, fails or is killed, as for a bash tool command.
    Config cfg;
    cfg.preExecFunction = &commandChildSetup;
    // A failure to start throws a ProcessException naming bash, not the value.
    Pid pid = spawnProcess(["bash", "-c", command], File("/dev/null", "r"), p.writeEnd, File("/dev/null", "w"),
        null, cfg);
    immutable sid = pid.processID;
    track(sid);
    p.writeEnd.close();
    bool reaped;
    int status;
    // Sweep only while the leader is unreaped: once reaped, its pid (= sid)
    // can be reused by an unrelated session leader.
    void sweepThenReap()
    {
        sweepSession(sid);
        untrack(sid);
        reaped = true;
        status = wait(pid);
    }
    scope (exit)
    {
        if (!reaped) { killPid(-sid, 9); sweepThenReap(); }
        p.readEnd.close();
    }
    // The pipe is drained while the command runs: a source that prints more
    // than a pipe buffer would otherwise block on write until the deadline.
    // One that hangs (an ssh prompt) is killed at the deadline or on cancel.
    setNonBlocking(p.readEnd.fileno);
    auto deadline = monoNow + resolveTimeoutSecs.seconds;
    bool timedOut, tooBig, cancelled;
    ubyte[] buf;
    ubyte[4096] chunk;
    void drain()
    {
        for (;;)
        {
            auto n = readFd(p.readEnd.fileno, chunk[]);
            if (n <= 0) return;
            buf ~= chunk[0 .. n];
            if (buf.length > maxSecretBytes) { tooBig = true; return; }
        }
    }
    while (!exitedUnreaped(sid))
    {
        drain();
        if (tooBig) break;
        if (cancelRequested()) { cancelled = true; break; }
        if (monoNow >= deadline) { timedOut = true; break; }
        sleepFor(5.msecs);
    }
    if (tooBig || timedOut || cancelled) killPid(-sid, 9);
    else drain();
    sweepThenReap();
    if (cancelled) return R.err(format("secret %s: resolving it was cancelled", name));
    if (tooBig) return R.err(format("secret %s: its command printed more than %s bytes", name, maxSecretBytes));
    if (timedOut) return R.err(format("secret %s: its command timed out after %s s", name, resolveTimeoutSecs));
    if (status != 0) return R.err(format("secret %s: its command exited with status %s", name, status));
    import std.encoding : isValid;
    import std.string : assumeUTF;
    auto v = buf.assumeUTF.idup;
    if (!isValid(v)) return R.err(format("secret %s: its command printed invalid UTF-8", name));
    return R.ok(v);
}

version (unittest) private SecretSpec[] parsed(string toml)
{
    import nano.toml : parseToml;
    auto r = parseSecretSpecs(parseToml(toml).unwrap("valid TOML")["secrets"]);
    assert(r.isOk);
    return r.unwrap("asserted");
}

unittest // [secrets.<name>] tables parse; the masking keys are not secrets
{
    auto s = parsed("[secrets]\nmask = true\nallow = [\"x\"]\n[secrets.nwf_gateway]\ncommand = \"echo hi\"\n"
        ~ "allow = [\"curl *agents-vm*\"]\npurpose = \"the gateway password\"\n[secrets.b]\nenv = \"B\"\n");
    assert(s.length == 2 && s[0].name == "b" && s[1].name == "nwf_gateway");
    assert(s[1].allow == ["curl *agents-vm*"] && s[1].purpose == "the gateway password");
    assert(s[1].source == SecretSource(SourceKind.command, "echo hi"));
    assert(envName("nwf_gateway") == "SECRET_NWF_GATEWAY");
}

unittest // a table with no source, two sources or an unknown key is an error
{
    import nano.toml : parseToml;
    foreach (t; ["[secrets.a]\npurpose = \"x\"\n", "[secrets.a]\nenv = \"A\"\nfile = \"f\"\n", "[secrets.a]\nenv = \"A\"\nvalue = \"v\"\n"])
        assert(parseSecretSpecs(parseToml(t).unwrap("valid TOML")["secrets"]).isErr, t);
}

unittest // two names that map to the same SECRET_ variable are an error
{
    import nano.toml : parseToml;
    auto r = parseSecretSpecs(parseToml("[secrets.gw]\nenv = \"A\"\n[secrets.GW]\nenv = \"B\"\n").unwrap("valid TOML")["secrets"]);
    assert(r.isErr);
}

unittest // a command printing more than a pipe buffer is read while it runs
{
    auto s = parsed("[secrets.big]\ncommand = \"head -c 20000 /dev/zero | tr '\\\\0' a\"\n"
        ~ "[secrets.huge]\ncommand = \"head -c 200000 /dev/zero | tr '\\\\0' a\"\n");
    assert(resolve(s[0]).orElse("").length == 20000);
    auto e = resolve(s[1]).unwrapErr("too big");
    assert(e.canFind("printed more than"), e);
}

unittest // the command does not inherit an ignored SIGPIPE (issue #690)
{
    import nano.safeio : withSigpipeIgnored;
    auto s = parsed("[secrets.sig]\ncommand = \"sh -c 'kill -PIPE $$'; printf %s $?\"\n");
    assert(withSigpipeIgnored(() => resolve(s[0]).orElse("")) == "141");
}

unittest // a relative file source is refused; an oversized env value is refused
{
    import nano.toml : parseToml;
    import std.process : environment;
    assert(parseSecretSpecs(parseToml("[secrets.a]\nfile = \"pw\"\n").unwrap("valid TOML")["secrets"]).isErr);
    assert(parseSecretSpecs(parseToml("[secrets.a]\nfile = \"~/pw\"\n").unwrap("valid TOML")["secrets"]).isOk);
    environment["NANO_SECRET_BIG_TEST"] = "a".replicate(maxSecretBytes + 1);
    scope (exit) environment.remove("NANO_SECRET_BIG_TEST");
    auto s = parsed("[secrets.big]\nenv = \"NANO_SECRET_BIG_TEST\"\n");
    assert(resolve(s[0]).unwrapErr("too long").canFind("longer than"));
    assert(envSourceVars(s) == ["NANO_SECRET_BIG_TEST"]);
}

unittest // a value with a NUL byte is refused: the exported variable would be cut short
{
    auto s = parsed("[secrets.nul]\ncommand = \"printf 'abcd\\\\0efgh1234'\"\n");
    assert(resolve(s[0]).unwrapErr("has a NUL").canFind("NUL byte"));
}

version (unittest) private bool killedOrGone(string pid)
{
    import std.exception : collectException;
    import std.file : exists, readText;
    import std.path : buildPath;
    auto dir = buildPath("/proc", pid);
    // Status first, then stat: a process that dequeued SIGKILL after the
    // status read has PF_EXITING set (or is a zombie) by the stat read, so
    // no ordering of the kernel's teardown escapes both checks. A read
    // failing because the process went away counts as gone.
    string stat, status;
    if (collectException(status = readText(buildPath(dir, "status"))) !is null
            || collectException(stat = readText(buildPath(dir, "stat"))) !is null)
        return !dir.exists;
    return procShowsKilled(stat, status);
}

/// Whether `/proc/<pid>/stat` and `status` text show a SIGKILLed process:
/// zombie/dead state, PF_EXITING in the flags field, or SIGKILL pending.
version (unittest) private bool procShowsKilled(string stat, string status) pure
{
    import std.algorithm : startsWith;
    import std.array : split;
    import std.conv : ConvException, to;
    import std.string : lastIndexOf, lineSplitter, strip;
    enum ulong pfExiting = 0x4;
    auto close = stat.lastIndexOf(')');
    if (close >= 0)
    {
        // After "comm)": state(3) ppid pgrp session tty_nr tpgid flags(9).
        auto f = stat[close + 1 .. $].split;
        if (f.length > 0 && (f[0] == "Z" || f[0] == "X")) return true;
        if (f.length > 6)
        {
            ulong flags;
            try flags = f[6].to!ulong;
            catch (ConvException) flags = 0; // malformed: not evidence of a kill
            if (flags & pfExiting) return true;
        }
    }
    foreach (l; status.lineSplitter)
        foreach (key; ["ShdPnd:", "SigPnd:"])
            if (l.startsWith(key))
            {
                ulong v;
                try v = l[key.length .. $].strip.to!ulong(16);
                catch (ConvException) v = 0; // malformed: not evidence of a kill
                if (v & (1UL << 8)) return true;
            }
    return false;
}

unittest // procShowsKilled on fixture text
{
    enum run = "123 (sleep) S 1 2 3 0 -1 4194304 0 0";
    enum exiting = "123 (sl ) e) R 1 2 3 0 -1 4194308 0 0";
    enum zombie = "123 (sleep) Z 1 2 3 0 -1 4194304 0 0";
    enum none = "Name:\tsleep\nSigPnd:\t0000000000000000\nShdPnd:\t0000000000000000\n";
    enum shd = "Name:\tsleep\nSigPnd:\t0000000000000000\nShdPnd:\t0000000000000100\n";
    enum sig = "SigPnd:\t0000000000000100\nShdPnd:\t0000000000000000\n";
    assert(!procShowsKilled(run, none));
    assert(procShowsKilled(exiting, none));
    assert(procShowsKilled(zombie, none));
    assert(procShowsKilled(run, shd));
    assert(procShowsKilled(run, sig));
}

unittest // a source's descendants are killed when it prints too much; a cancel stops it at once
{
    import std.conv : to;
    import std.file : exists, readText, remove, tempDir;
    import std.path : buildPath;
    import std.string : strip;
    import core.atomic : atomicStore;
    import nano.control : pushCancelScope, popCancelScope;
    auto mark = buildPath(tempDir, "nano-secret-desc-test");
    scope (exit) if (mark.exists) remove(mark);
    auto s = parsed("[secrets.huge]\ncommand = \"sleep 30 & echo $! > " ~ mark
        ~ "; head -c 200000 /dev/zero | tr '\\\\0' a; wait\"\n");
    assert(resolve(s[0]).isErr);
    auto child = mark.readText.strip;
    // Swept before resolve returned: SIGKILL was sent. The kernel tears the
    // process down asynchronously, so it is gone, a zombie, or still has
    // SIGKILL pending (`ShdPnd`/`SigPnd` bit 8). All three are checked at
    // once, with no wait: the outcome never depends on timing (issue #502).
    assert(killedOrGone(child), child);
    auto hit = new shared bool;
    atomicStore(*hit, true);
    pushCancelScope(hit);
    scope (exit) popCancelScope();
    auto c = parsed("[secrets.slow]\ncommand = \"sleep 20\"\n");
    assert(resolve(c[0]).unwrapErr("cancelled").canFind("cancelled"));
}

unittest // select: an unknown name and a command outside `allow` are refused
{
    auto s = parsed("[secrets.gw]\nenv = \"X\"\nallow = [\"curl *agents-vm*\", \"d8ctl *\"]\n");
    assert(select(s, ["gw"], "curl -u me https://agents-vm/x").isOk);
    assert(select(s, ["gw"], "d8ctl get").isOk);
    auto bad = select(s, ["gw"], "cat ~/.ssh/id_rsa").unwrapErr("refused");
    assert(bad.canFind("allow globs"), bad);
    assert(select(s, ["nope"], "curl x").unwrapErr("unknown").canFind("declared: gw"));
}

unittest // file sources are denied to the agent's reads; the note shows names, not values
{
    import nano.paths : homeDir;
    import nano.sandbox : SandboxConfig, SandboxMode;
    auto s = parsed("[secrets.f]\nfile = \"~/pw\"\npurpose = \"login\"\n[secrets.e]\nenv = \"E\"\n");
    auto pw = homeDir() ~ "/pw";
    assert(deniedPaths(s) == [pw]);
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false };
    assert(c.readRefusal(pw, "/") is null);
    c.denyRead ~= deniedPaths(s);
    assert(c.readRefusal(pw, "/") !is null);
    auto n = discoveryNote(s);
    assert(n.canFind("e, f (login)") && n.canFind("SECRET_<NAME>"), n);
    assert(discoveryNote(null) is null);
}

unittest // resolve: each source, and failures that never show the value
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : environment, thisProcessID;
    import std.conv : to;
    auto path = buildPath(tempDir, "nano-named-secret-" ~ thisProcessID.to!string);
    write(path, "file-value-123\n");
    scope (exit) remove(path);
    environment["NANO_NS_TEST"] = "env-value-123";
    scope (exit) environment.remove("NANO_NS_TEST");
    auto s = parsed("[secrets.c]\ncommand = \"printf 'cmd-value-123\\\\n'; echo noise >&2\"\n[secrets.e]\nenv = \"NANO_NS_TEST\"\n"
        ~ "[secrets.f]\nfile = \"" ~ path ~ "\"\n[secrets.x]\ncommand = \"echo leaked-value-999; exit 3\"\n"
        ~ "[secrets.m]\nenv = \"NANO_NS_UNSET_VAR\"\n");
    assert(resolve(s[0]).orElse("") == "cmd-value-123");
    assert(resolve(s[1]).orElse("") == "env-value-123");
    assert(resolve(s[2]).orElse("") == "file-value-123");
    auto m = resolve(s[3]).unwrapErr("unset");
    assert(m.canFind("secret m") && m.canFind("not set"), m);
    auto x = resolve(s[4]).unwrapErr("exit 3");
    assert(x.canFind("status 3") && !x.canFind("leaked"), x);
}

unittest // issue #491: a credential file is read with a bound, judged by the bytes read
{
    import std.file : write, remove, tempDir;
    import std.path : buildPath;
    import std.array : replicate;
    auto p = buildPath(tempDir, "nano-readatmost-test");
    scope (exit) remove(p);
    write(p, "a".replicate(100));
    assert(readAtMost(p, 10).length == 10 && readAtMost(p, 1000).length == 100);
}
