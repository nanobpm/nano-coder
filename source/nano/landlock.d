/// Landlock backend of the OS sandbox on Linux (port of the Linux half of
/// `sandbox.rs`).
///
/// Rust builds the ruleset in the parent and applies it in a `pre_exec` hook.
/// D's `std.process` has no such hook, so the sandboxed argv re-executes this
/// binary with `--landlock-exec`. That fresh process is single-threaded, so it
/// can safely build the ruleset, set `no_new_privs`, restrict itself and
/// `execv` the shell. The parent checks the ABI first, so an unsupported
/// kernel fails closed with Rust's message before anything runs.
module nano.landlock;

version (linux):

import std.format : format;
import std.algorithm.searching : startsWith;

@safe:

import std.conv : to;

/// The internal flag that marks a helper invocation.
enum execFlag = "--landlock-exec";

/// The internal flag that probes whether a private `/dev/shm` can be set up
/// (prints the reason it can't, exits 0 either way; issue #437).
enum shmProbeFlag = "--landlock-shm-probe";

private:

extern (C) long syscall(long number, ...) nothrow @nogc @system;
extern (C) int prctl(int option, ulong a2, ulong a3, ulong a4, ulong a5) nothrow @nogc @system;

// The generic syscall numbers (the same on x86_64 and aarch64).
enum long sysCreateRuleset = 444, sysAddRule = 445, sysRestrictSelf = 446, sysOpenat2 = 437;
enum int atFdcwd = -100;
enum ulong resolveNoSymlinks = 0x04;

/// `struct open_how` for openat2(2) (Linux 5.6+, below Landlock ABI 3's 6.2).
struct OpenHow
{
    ulong flags, mode, resolve;
}
enum uint createRulesetVersion = 1, rulePathBeneath = 1, ruleNetPort = 2;
enum int prSetNoNewPrivs = 38;
enum int oPath = 0x200000, oCloexec = 0x80000;

enum ulong readFile = 1UL << 2, readDir = 1UL << 3;
enum ulong writeFile = 1UL << 1, removeDir = 1UL << 4, removeFile = 1UL << 5, makeChar = 1UL << 6,
    makeDir = 1UL << 7, makeReg = 1UL << 8, makeSock = 1UL << 9, makeFifo = 1UL << 10, makeBlock = 1UL << 11,
    makeSym = 1UL << 12, refer = 1UL << 13, truncate = 1UL << 14, ioctlDev = 1UL << 15;
enum ulong bindTcp = 1UL << 0, connectTcp = 1UL << 1;
// Landlock ABI 6 (Linux 6.12) scopes (issue #446).
enum ulong scopeAbstractUnixSocket = 1UL << 0, scopeSignal = 1UL << 1;

struct RulesetAttr
{
    ulong handledAccessFs, handledAccessNet, scoped;
}

/// The ruleset attribute size the kernel at `abiVersion` understands.
size_t attrSize(long abiVersion) pure nothrow @nogc
{
    return abiVersion >= 6 ? RulesetAttr.sizeof : abiVersion >= 4 ? 2 * ulong.sizeof : ulong.sizeof;
}

/// The IPC scopes to restrict at `abiVersion`: signals and abstract Unix
/// sockets stay inside the sandbox's own domain (issue #446).
ulong scopes(long abiVersion) pure nothrow @nogc
{
    return abiVersion >= 6 ? scopeSignal | scopeAbstractUnixSocket : 0;
}

align(1) struct PathBeneathAttr
{
align(1):
    ulong allowedAccess;
    int parentFd;
}

static assert(PathBeneathAttr.sizeof == 12);

/// `struct landlock_net_port_attr` (Landlock ABI 4).
struct NetPortAttr
{
    ulong allowedAccess;
    ulong port;
}

static assert(NetPortAttr.sizeof == 16);

/// The kernel's Landlock ABI version (negative when unsupported).
/// `@trusted`: a raw syscall whose only pointer argument is null.
long abi() @trusted nothrow @nogc
{
    return syscall(sysCreateRuleset, null, size_t(0), createRulesetVersion);
}

/// `strerror(errno)` copied into a D string.
/// `@trusted`: reads the C string before anything else can overwrite it.
string lastError() @trusted
{
    import core.stdc.errno : errno;
    import core.stdc.string : strerror;
    import std.string : fromStringz;
    return strerror(errno).fromStringz.idup;
}

/// The handled access rights for this kernel, or an error (fail closed).
string rights(bool network, out long abiVersion, out ulong fs, out ulong net)
{
    abiVersion = abi();
    return rightsAt(abiVersion, network, fs, net);
}

/// `rights` for a given ABI version (pure, so tests can fake the kernel).
string rightsAt(long abiVersion, bool network, out ulong fs, out ulong net) pure
{
    if (abiVersion < 1)
        return "sandbox unavailable: this kernel does not support Landlock (Linux 5.13+ with Landlock enabled)";
    // Without REFER (ABI 2) cross-directory renames, and without TRUNCATE
    // (ABI 3) truncation, escape the write boundary: require ABI 3.
    if (abiVersion < 3)
        return "sandbox unavailable: enforcing the write boundary needs Landlock ABI 3 (Linux 6.2+); "
            ~ "on older kernels cross-directory renames and file truncation cannot be confined";
    fs = writeFile | removeDir | removeFile | makeChar | makeDir | makeReg | makeSock | makeFifo | makeBlock
        | makeSym | refer | truncate;
    // IOCTL_DEV (ABI 5) is the only right that confines device ioctls; below
    // it the lexical device guards in permissions are the compensating control.
    if (abiVersion >= 5) fs |= ioctlDev;
    if (!network)
    {
        if (abiVersion < 4)
            return "sandbox unavailable: blocking the network needs Landlock ABI 4 (Linux 6.7+); set network = true and leave allow_hosts unset";
        net = bindTcp | connectTcp;
    }
    return null;
}

public:

/// The reason prefix when a private `/dev/shm` can't be set up.
enum shmUnavailable = "private /dev/shm unavailable";

/// Give this process a private, writable `/dev/shm` of at most `bytes`
/// (`nano.safeio.enterPrivateShm`): it is private to this command and its
/// descendants and vanishes with them, so leaked POSIX semaphores are cleaned
/// up too (issue #437). Returns why it failed, or null. Call it
/// single-threaded, before `restrict`.
string privateShm(ulong bytes)
{
    import nano.safeio : enterPrivateShm;
    auto e = enterPrivateShm(bytes);
    if (e is null) return null;
    // The namespace steps fail when user namespaces are restricted.
    return e.startsWith("mount") ? shmUnavailable ~ ": " ~ e : userns(e);
}

/// The failure note for a user-namespace step, naming the usual cause.
string userns(string e) pure
{
    return format("%s: user namespaces restricted (e.g. by AppArmor, "
        ~ "kernel.apparmor_restrict_unprivileged_userns): %s", shmUnavailable, e);
}

/// Set up this command's private `/dev/shm` with `setup`
/// (`nano.safeio.enterPrivateShm`, whose raw error is unwrapped; tests pass a
/// fake) after the session's startup probe passed. Returns null, or
/// the actionable refusal the agent sees with exit status 126: the command is
/// not run rather than run in a half-set-up namespace (issue #443).
string commandShm(ulong bytes, string function(ulong) @safe setup)
{
    auto e = setup(bytes);
    return e is null ? null : shmRefusal(e);
}

/// The refusal note for one command whose private `/dev/shm` setup failed
/// after a passing startup probe: names the likely cause and the
/// `shm_size = 0` opt-out, so the agent (or user) can act on it.
string shmRefusal(string e) pure
{
    import std.algorithm.searching : canFind;
    string cause;
    if (e.canFind("unshare") && (e.canFind("No space left") || e.canFind("ENOSPC")))
        cause = "a namespace limit is reached (sysctl user.max_user_namespaces or "
            ~ "user.max_mnt_namespaces), e.g. by many parallel commands; retry when fewer commands "
            ~ "run, or raise the limit";
    else if (e.canFind("uid_map") || e.canFind("gid_map") || e.canFind("setgroups"))
        cause = "mapping the user namespace IDs failed";
    else if (e.canFind("unshare"))
        cause = "creating the user and mount namespaces failed";
    else if (e.canFind("make / private"))
        cause = "making the mount namespace private failed (before the tmpfs mount)";
    else
        cause = "mounting the private tmpfs failed";
    return format("sandbox: command not run (exit 126): %s for this command although the "
        ~ "startup check passed: %s. Cause: %s. To run commands without a private /dev/shm "
        ~ "(the usual sandbox rules still apply to it), set `shm_size = 0` under [sandbox] in the config.",
        shmUnavailable, e, cause);
}

/// Why each sandboxed command can't get a private `/dev/shm` here, or null.
/// Runs the probe helper in a fresh single-threaded process (a threaded one
/// can't enter a user namespace).
string shmProbe()
{
    import std.process : execute;
    import std.string : strip;
    // /proc/self/exe always exists, so execute only throws when the system
    // can't fork at all, which every command would hit anyway.
    auto r = execute([helperExe, shmProbeFlag]);
    if (r.status != 0) return format("%s: probe exited %s", shmUnavailable, r.status);
    auto why = r.output.strip;
    return why.length ? why : null;
}

/// Why the sandbox can't apply on this kernel, or null.
string check(bool network)
{
    long v;
    ulong fs, net;
    return rights(network, v, fs, net);
}

/// The prefix of the note shown when signals can't be scoped (issue #446).
enum signalUnavailable = "signal isolation unavailable";

/// Why sandboxed commands can still signal processes outside the sandbox at
/// Landlock `abiVersion` (scoping needs ABI 6, Linux 6.12+), or null. The
/// sandbox still runs on older kernels: this is only reported.
string signalNote(long abiVersion) pure
{
    if (abiVersion < 1 || scopes(abiVersion) & scopeSignal) return null;
    return format("%s: Landlock ABI %s < 6 (needs Linux 6.12+), so sandboxed commands can signal "
        ~ "(e.g. kill) other processes of this user", signalUnavailable, abiVersion);
}

/// `signalNote` for this kernel.
string signalNote()
{
    return signalNote(abi());
}

/// The executable that re-runs this binary as the sandbox helper. The
/// `/proc/self/exe` magic link, not its resolved path: an upgrade that
/// replaces the installed file leaves the resolved path ending in
/// " (deleted)", but exec through the link still reaches the running image,
/// so the bash tool keeps working under a long-lived session (issue 390).
enum helperExe = "/proc/self/exe";

/// The helper executable as seen from another process that `pid` (this
/// nano-coder) spawns and that later execs the helper itself, such as the
/// owner watch's `bash` (issue #634): there `/proc/self/exe` would be that
/// process's own image. `/proc/<pid>/exe` is the same magic link for the
/// running nano-coder, so it still reaches the running image after an
/// upgrade replaced the installed file (issue 390).
string helperExeOf(int pid) pure
{
    import std.conv : to;
    return "/proc/" ~ pid.to!string ~ "/exe";
}

/// `argv` with a leading `helperExe` replaced by `helperExeOf(pid)`, for
/// running it through a wrapper process that execs it; any other argv is
/// returned unchanged.
string[] viaWrapper(string[] argv, int pid) pure
{
    if (argv.length && argv[0] == helperExe) return [helperExeOf(pid)] ~ argv[1 .. $];
    return argv;
}

unittest
{
    assert(helperExeOf(42) == "/proc/42/exe");
    assert(viaWrapper([helperExe, execFlag, "x"], 7) == ["/proc/7/exe", execFlag, "x"]);
    assert(viaWrapper(["bash", "-c", "x"], 7) == ["bash", "-c", "x"]);
}

/// The argv that runs `shell -c script` writing only to `roots` and, when
/// `confineReads`, reading only `reads` (issue #333).
/// Each command gets a private `/dev/shm` of at most `shmBytes` when the
/// kernel allows it (issue #437).
/// With `network` false and a `proxyPort`, the command may connect only to
/// that TCP port (the egress proxy, issue #334).
string[] argv(bool network, ulong shmBytes, const string[] roots, bool confineReads, const string[] reads,
    string shell, string script, ushort proxyPort = 0)
{
    return helperArgs(helperExe, network, shmBytes, roots, confineReads, reads, proxyPort) ~ [shell, "-c", script];
}

/// The TCP ports a command may connect to when the network is blocked: the
/// egress proxy's, or none. Landlock rules are port-scoped, not
/// address-scoped: any host on that port is reachable (issue #334).
ushort[] connectPorts(bool network, ushort proxyPort) pure nothrow
{
    return network || !proxyPort ? null : [proxyPort];
}

/// The helper's network argument: "1" open, "0" blocked, "p<port>" blocked
/// except connecting to the egress proxy's port.
string networkArg(bool network, ushort proxyPort) pure
{
    import std.conv : to;
    return network ? "1" : proxyPort ? "p" ~ proxyPort.to!string : "0";
}

/// The helper's argv prefix: [exe, execFlag, network, shmBytes, n, roots..., m|"-", reads...].
string[] helperArgs(string exe, bool network, ulong shmBytes, const string[] roots, bool confineReads,
    const string[] reads, ushort proxyPort = 0) pure
{
    import std.conv : to;
    return [exe, execFlag, networkArg(network, proxyPort), shmBytes.to!string, roots.length.to!string] ~ roots.dup
        ~ [confineReads ? reads.length.to!string : "-"] ~ reads.dup;
}

/// A rule the helper adds: a path and the rights granted beneath it.
struct Rule
{
    /// The path (directory or file).
    string path;
    /// Granted access rights.
    ulong access;
    /// Open the path refusing every symlink (read rules: their paths were
    /// resolved when planned, so a link now means it was swapped since).
    bool noFollow;
}

/// The Landlock rules for `roots` (writable) and `reads` (readable), given
/// the handled `fs` rights; files get only file rights. The directory test is
/// injected so the rule set is unit-tested without a Landlock kernel.
Rule[] ruleSet(ulong fs, const string[] roots, bool confineReads, const string[] reads,
    scope bool delegate(string) @safe isDirectory)
{
    // Device-node creation is handled but granted nowhere, so mknod fails
    // closed everywhere (a node in the workspace could reach a raw device).
    auto granted = fs & ~(makeChar | makeBlock | readFile | readDir);
    Rule[] rules;
    foreach (root; roots)
    {
        // A "!"-prefixed root holds a denied path (`landlockWriteRoots`): no
        // REMOVE_*/REFER, so the denied path can't be renamed or linked out.
        auto guarded = root.length > 1 && root[0] == '!';
        auto path = guarded ? root[1 .. $] : root;
        auto rights = guarded ? granted & ~(removeDir | removeFile | refer) : granted;
        // No read rights here: a writable root may contain a denied path
        // (e.g. cwd = $HOME), so the caller passes write roots through the
        // read splitting (`landlockReadRoots`) and they arrive in `reads`.
        rules ~= Rule(path, isDirectory(path) ? rights : rights & (writeFile | truncate | ioctlDev));
    }
    if (confineReads)
        foreach (r; reads) rules ~= Rule(r, isDirectory(r) ? readFile | readDir : readFile, true);
    return rules;
}

/// Restrict this process to writing `roots` and, when `confineReads`,
/// reading `reads` (call it single-threaded, before exec).
string restrict(bool network, const string[] roots, bool confineReads, const string[] reads,
    ushort proxyPort = 0) @trusted
{
    import core.sys.posix.fcntl : open;
    import core.sys.posix.unistd : close;
    import core.stdc.errno : errno, ELOOP, ENOSYS;
    import std.string : toStringz;
    import nano.paths : isDir;
    long v;
    ulong fs, net;
    if (auto e = rights(network, v, fs, net)) return e;
    if (confineReads) fs |= readFile | readDir;
    auto attr = RulesetAttr(fs, net, scopes(v));
    auto fd = syscall(sysCreateRuleset, &attr, attrSize(v), 0u).to!int;
    if (fd < 0) return "sandbox unavailable: landlock_create_ruleset: " ~ lastError();
    scope (exit) close(fd);
    foreach (r; ruleSet(fs, roots, confineReads, reads, (string p) => isDir(p)))
    {
        int parent;
        if (r.noFollow)
        {
            // A read path was canonical when planned; if any component is a
            // symlink now (swapped since, e.g. into a denied directory), the
            // rule would cover something else: fail closed.
            auto how = OpenHow(oPath | oCloexec, 0, resolveNoSymlinks);
            parent = syscall(sysOpenat2, atFdcwd, r.path.toStringz, &how, OpenHow.sizeof).to!int;
            if (parent < 0 && errno == ELOOP)
                return format("sandbox: %s changed into a symlink after the read rules were planned", r.path);
            if (parent < 0 && errno == ENOSYS) // e.g. a seccomp filter: refuse rather than skip every read rule
                return "sandbox unavailable: openat2 is blocked here, so read rules can't be opened safely";
        }
        else
            parent = open(r.path.toStringz, oPath | oCloexec);
        if (parent < 0) continue;
        scope (exit) close(parent);
        auto rule = PathBeneathAttr(r.access, parent);
        if (syscall(sysAddRule, fd, rulePathBeneath, &rule, 0u) < 0)
            return format("sandbox: landlock_add_rule %s: %s", r.path, lastError());
    }
    foreach (port; connectPorts(network, proxyPort))
    {
        auto rule = NetPortAttr(connectTcp, port);
        if (syscall(sysAddRule, fd, ruleNetPort, &rule, 0u) < 0)
            return format("sandbox: landlock_add_rule port %s: %s", port, lastError());
    }
    if (prctl(prSetNoNewPrivs, 1, 0, 0, 0) != 0) return "sandbox: prctl(PR_SET_NO_NEW_PRIVS): " ~ lastError();
    if (syscall(sysRestrictSelf, fd, 0u) != 0) return "sandbox: landlock_restrict_self: " ~ lastError();
    return null;
}

/// The helper: `args` = [exe, execFlag, network, shmBytes, n, roots..., m|"-", reads..., shell, "-c", script].
/// Only returns on failure (exit status 126, like a shell's "cannot execute").
int helperMain(string[] args) @trusted
{
    import std.conv : to;
    import std.stdio : stderr;
    import std.string : toStringz;
    import core.sys.posix.unistd : execvp;
    string fail(string e) { stderr.writeln(e); return e; }
    try
    {
        auto network = args[2] == "1";
        ushort proxyPort;
        if (args[2].startsWith("p")) proxyPort = args[2][1 .. $].to!ushort;
        auto shmBytes = args[3].to!ulong;
        auto n = args[4].to!size_t;
        auto roots = args[5 .. 5 + n].dup;
        auto confineReads = args[5 + n] != "-";
        auto m = confineReads ? args[5 + n].to!size_t : 0;
        auto reads = args[6 + n .. 6 + n + m];
        auto rest = args[6 + n + m .. $];
        if (rest.length < 1) { fail("sandbox: no command"); return 126; }
        // A private /dev/shm is writable. shmBytes is 0 when the session's
        // startup probe (shmProbe) found user namespaces restricted: the
        // command then keeps today's sandbox, /dev/shm denied, and the
        // session reported that once. The probe passed, so a failure here
        // (e.g. writing uid_map) would leave a half-set-up user namespace
        // where IDs show as the overflow ID: refuse to run the command.
        if (shmBytes > 0)
        {
            import nano.safeio : enterPrivateShm;
            // The raw error: privateShm's wording (prefix, AppArmor hint) is
            // for the startup probe and would contradict the refusal's cause.
            if (auto e = commandShm(shmBytes, &enterPrivateShm)) { fail(e); return 126; }
            roots ~= "/dev/shm";
        }
        if (auto e = restrict(network, roots, confineReads, reads, proxyPort)) { fail(e); return 126; }
        const(char)*[] cargs;
        foreach (a; rest) cargs ~= a.toStringz;
        cargs ~= null;
        execvp(cargs[0], cargs.ptr);
        fail(format("sandbox: exec %s: %s", rest[0], lastError()));
    }
    catch (Exception e) fail("sandbox: bad helper arguments: " ~ e.msg);
    return 126;
}

import core.attribute : standalone;

// Run the helper before `main` (or the unittest runner) does anything else.
// @standalone: it needs no other module's constructor, so it is ordered
// first and stays out of cycles (sandbox, which imports this, has one too).
@standalone shared static this() @trusted
{
    import core.runtime : Runtime;
    import core.stdc.stdlib : exit;
    import std.stdio : stdout, stderr;
    auto a = Runtime.args;
    if (a.length > 1 && a[1] == shmProbeFlag)
    {
        // Set up a private /dev/shm in this throwaway process and report why
        // not, if it fails; the namespace dies with the process.
        if (auto why = privateShm(1UL << 20)) stdout.writeln(why);
        stdout.flush();
        exit(0);
    }
    if (a.length > 1 && a[1] == execFlag)
    {
        auto rc = helperMain(a);
        stderr.flush();
        exit(rc);
    }
}

unittest
{
    // The helper runs through the magic link, never a resolved path that an
    // upgrade can turn into "… (deleted)".
    assert(argv(false, 1, ["/w"], false, null, "bash", "true")[0] == "/proc/self/exe");
}

// An executable deleted while running can still exec itself through
// /proc/self/exe (the property the helper relies on after an upgrade).
unittest
{
    import std.file : copy, remove, setAttributes, tempDir, mkdirRecurse, rmdirRecurse;
    import std.path : buildPath;
    import std.process : execute, thisProcessID;
    import std.conv : octal, to;
    auto dir = buildPath(tempDir, "nano-landlock-" ~ thisProcessID.to!string);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    auto sh = buildPath(dir, "sh");
    copy("/bin/sh", sh);
    setAttributes(sh, octal!755);
    auto r = execute([sh, "-c", "rm \"$0\"; exec /proc/self/exe -c 'echo ok'", sh]);
    assert(r.status == 0 && r.output == "ok\n", r.output);
}

unittest // issue #333: the helper argv carries the read set, or "-" when reads aren't confined
{
    assert(helperArgs("/x", true, 4096, ["/w"], false, null) == ["/x", execFlag, "1", "4096", "1", "/w", "-"]);
    assert(helperArgs("/x", false, 1, ["/w"], true, ["/usr", "/home/u/a"])
        == ["/x", execFlag, "0", "1", "1", "/w", "2", "/usr", "/home/u/a"]);
}

unittest // issue #333: the Landlock rule set grants reads only on the read roots, never on write roots
{
    auto fs = writeFile | truncate | makeDir | makeChar;
    bool dir(string p) { return p != "/w/file" && p != "/r/file"; }
    auto off = ruleSet(fs, ["/w"], false, null, &dir);
    assert(off.length == 1 && off[0].access == (writeFile | truncate | makeDir));
    auto on = ruleSet(fs | readFile | readDir, ["/w", "/w/file"], true, ["/usr", "/r/file"], &dir);
    assert(on.length == 4);
    assert(on[0] == Rule("/w", writeFile | truncate | makeDir));
    assert(on[1] == Rule("/w/file", writeFile | truncate));
    assert(on[2] == Rule("/usr", readFile | readDir, true));
    assert(on[3] == Rule("/r/file", readFile, true));
    assert(!on[0].noFollow, "read rules refuse symlinks; write roots keep following them");
    foreach (r; on) assert(!(r.access & makeChar), r.path);
    // A guarded root (it holds a denied path) can't remove, rename or link.
    auto g = ruleSet(fs | removeDir | removeFile | refer, ["!/w", "/w/sub"], false, null, &dir);
    assert(g[0] == Rule("/w", writeFile | truncate | makeDir), "guarded root lost REMOVE_*/REFER");
    assert(g[1] == Rule("/w/sub", writeFile | truncate | makeDir | removeDir | removeFile | refer));
}

unittest // issue #334: the egress proxy's port is the only one a blocked network may connect to
{
    assert(helperArgs("/x", false, 1, ["/w"], false, null, 4242)[2] == "p4242");
    assert(helperArgs("/x", true, 1, ["/w"], false, null, 4242)[2] == "1", "an open network needs no proxy rule");
    assert(helperArgs("/x", false, 1, ["/w"], false, null)[2] == "0");
    assert(connectPorts(false, 4242) == [4242] && connectPorts(true, 4242) is null && connectPorts(false, 0) is null);
    // The proxy needs ABI 4 like a blocked network does.
    ulong fs, net;
    assert(rightsAt(3, false, fs, net) !is null);
    assert(rightsAt(4, false, fs, net) is null && net == (bindTcp | connectTcp));
}

unittest // issue #443: shm_size = 0 tells the helper to skip the private /dev/shm
{
    assert(helperArgs("/x", false, 0, ["/w"], false, null)[3] == "0");
}

unittest // issue #443: a setup failure after a passing probe is refused, actionably
{
    import std.algorithm.searching : canFind;
    static string ok(ulong) @safe { return null; }
    static string full(ulong) @safe { return "unshare: No space left on device"; }
    static string uidMap(ulong) @safe { return "write /proc/self/uid_map: Operation not permitted"; }
    assert(commandShm(1 << 20, &ok) is null);
    auto e = commandShm(1 << 20, &full);
    assert(e.canFind("not run") && e.canFind("user.max_user_namespaces") && e.canFind("shm_size = 0"), e);
    assert(e.canFind("user.max_mnt_namespaces"), e);
    e = commandShm(1 << 20, &uidMap);
    assert(e.canFind("uid_map") && e.canFind("mapping") && e.canFind("shm_size = 0"), e);
    assert(shmRefusal("mount: tmpfs on /dev/shm: x").canFind("mounting"));
    assert(shmRefusal("unshare: Operation not permitted").canFind("user and mount namespaces"));
    auto p = shmRefusal("mount: make / private: Invalid argument");
    assert(p.canFind("making the mount namespace private") && !p.canFind("mounting the private tmpfs"), p);
    // The prefix appears once and an ENOSPC cause never blames AppArmor.
    import std.algorithm.searching : count;
    e = commandShm(1 << 20, &full);
    assert(e.count(shmUnavailable) == 1 && !e.canFind("AppArmor"), e);
}

unittest // issue #437: the fallback note names the user-namespace restriction
{
    import std.algorithm.searching : canFind, startsWith;
    auto n = userns("write /proc/self/uid_map: Operation not permitted");
    assert(n.startsWith(shmUnavailable) && n.canFind("user namespaces restricted") && n.canFind("AppArmor"), n);
    // The probe either succeeds or explains itself with the same prefix.
    auto why = shmProbe();
    assert(why is null || why.startsWith(shmUnavailable), why);
}

unittest // issue #446: ABI 6 scopes signals and abstract sockets; older ABIs keep working and are reported
{
    import std.algorithm.searching : canFind, startsWith;
    assert(scopes(6) == (scopeSignal | scopeAbstractUnixSocket) && scopes(7) == scopes(6));
    assert(scopes(5) == 0 && scopes(3) == 0);
    assert(attrSize(6) == 24 && attrSize(5) == 16 && attrSize(4) == 16 && attrSize(3) == 8);
    assert(signalNote(6) is null && signalNote(8) is null);
    assert(signalNote(-1) is null, "no Landlock at all is reported by check(), not here");
    auto n = signalNote(5);
    assert(n.startsWith(signalUnavailable) && n.canFind("6.12"), n);
    // A faked ABI 5 kernel still gets a sandbox (never fail closed on scopes).
    ulong fs, net;
    assert(rightsAt(5, false, fs, net) is null && fs != 0 && net != 0);
    assert(rightsAt(3, true, fs, net) is null);
}

// Issue #523: the refusal path end to end. The real helper binary runs inside
// a user namespace whose uid is unmapped (`unshare -U`, no map), where the
// kernel refuses a nested user namespace, so the helper's real
// enterPrivateShm fails after the arguments said the startup probe passed.
// The command must not run, the helper exits 126, and the message names the
// cause and the `shm_size = 0` opt-out. Skipped only where `unshare -U`
// itself can't run (no util-linux, or user namespaces disabled outright).
version (linux) unittest
{
    import std.algorithm.searching : canFind;
    import std.file : thisExePath;
    import std.process : execute;
    // execute would throw on a missing `unshare`: probe through the shell.
    auto canUnshare = execute(["/bin/sh", "-c", "unshare -U true"]).status == 0;
    if (!canUnshare) return;
    // Not /proc/self/exe: unshare would resolve that to itself.
    auto r = execute(["unshare", "-U"] ~ helperArgs(thisExePath, false, 1 << 20, ["/nonexistent"], false, null)
        ~ ["/bin/sh", "-c", "echo command-ran"]);
    assert(r.status == 126, r.output);
    assert(!r.output.canFind("command-ran"), r.output);
    assert(r.output.canFind("sandbox: command not run (exit 126)"), r.output);
    assert(r.output.canFind("unshare: "), r.output);
    assert(r.output.canFind("Cause: creating the user and mount namespaces failed"), r.output);
    assert(r.output.canFind("`shm_size = 0` under [sandbox]"), r.output);
}
