/// Tracks the sessions of running bash tool commands so they never outlive
/// nano-coder (issue #436). Each command runs in a session of its own
/// (`setsid`), so a signal to nano-coder's process group can't reach it:
/// `reapOnSignals` kills the live command groups on SIGTERM/SIGHUP/SIGINT/SIGPIPE,
/// `killLive` does the same at ACP stdin EOF, and `sweepSession` kills every
/// process left in a command's session, including descendants that moved to
/// another process group (`timeout`, job control).
module nano.procreap;

@safe:

import core.atomic : atomicLoad, atomicOp, cas;

/// Most commands tracked at once (parallel tool calls); beyond that a
/// command still runs, it just isn't reaped on a signal.
enum maxLive = 64;

private shared int[maxLive] gLive;

/// `killLive` calls in flight. `untrack` waits for it to reach 0 after
/// clearing its slot, so a killer that loaded a session id has signalled it
/// before the caller may reap the leader and free that id for reuse.
private shared int gReaders;

/// Compare-and-swap slot `i` of the table.
private bool casSlot(size_t i, int from, int to) nothrow @nogc @trusted
{
    // @trusted: `i` is bounds-checked below, and the slot is a static
    // element that lives for the whole process; only atomics touch it.
    assert(i < maxLive);
    return cas(gLive.ptr + i, from, to);
}

/// Record a running command's session id (its leader's pid). Returns false
/// when the table is full.
bool track(int sid) nothrow @nogc
{
    foreach (i; 0 .. maxLive)
        if (casSlot(i, 0, sid)) return true;
    return false;
}

/// Forget `sid` (the command finished and its session was swept). Returns
/// only once no `killLive` that may have loaded `sid` is still running, so
/// the caller can then reap the leader without its id being signalled after
/// reuse.
void untrack(int sid) nothrow @nogc
{
    foreach (i; 0 .. maxLive)
        if (casSlot(i, sid, 0)) break;
    // A killer runs only atomics and kill(2), so this spin is short. A
    // handler interrupting this very thread finishes before we resume.
    while (atomicLoad(gReaders) != 0) {}
}

/// The session ids being tracked now.
int[] live() nothrow
{
    int[] r;
    foreach (i; 0 .. maxLive)
        if (auto s = atomicLoad(gLive[i])) r ~= s;
    return r;
}

/// SIGKILL the process group of every tracked command. Async-signal-safe
/// (atomics and kill(2) only), so a signal handler may call it.
void killLive() nothrow @nogc
{
    import core.sys.posix.signal : SIGKILL;
    import nano.safeio : killPid;
    atomicOp!"+="(gReaders, 1);
    foreach (i; 0 .. maxLive)
        if (auto s = atomicLoad(gLive[i])) killPid(-s, SIGKILL);
    atomicOp!"-="(gReaders, 1);
}

/// SIGKILL every process in session `sid` (the group first, then any member
/// in another group), repeating while a sweep still finds one, since a
/// member may fork as it dies. Returns how many processes were signalled.
size_t sweepSession(int sid)
{
    import core.sys.posix.signal : SIGKILL;
    import nano.safeio : allPids, killPid, sessionOf;
    if (sid <= 1) return 0;
    killPid(-sid, SIGKILL);
    size_t n;
    foreach (round; 0 .. 5)
    {
        size_t found;
        foreach (p; allPids())
            // Skip the leader: its group is already killed, and its
            // unreaped zombie (pid kept reserved until wait) would
            // otherwise count as found and force all five scans.
            if (p > 1 && p != sid && sessionOf(p) == sid && killPid(p, SIGKILL) == 0) found++;
        n += found;
        if (!found) break;
    }
    return n;
}

/// Kill the tracked command groups, then die of `sig` as if unhandled.
private extern (C) void onFatalSignal(int sig) nothrow @nogc @system
{
    import core.sys.posix.signal : raise, signal, SIG_DFL;
    killLive();
    signal(sig, SIG_DFL);
    raise(sig);
}

/// Kill running bash commands when nano-coder gets SIGTERM, SIGHUP, SIGINT
/// or SIGPIPE (a supervisor's stop, a closed terminal, an ACP client that
/// closed our stdout). A signal that is ignored
/// (e.g. under `nohup`) stays ignored. A later handler (the interactive
/// SIGINT one) replaces this one and calls `killLive` itself.
void reapOnSignals() nothrow @nogc
{
    import core.sys.posix.signal : SIGTERM, SIGHUP, SIGINT, SIGPIPE;
    import nano.safeio : onSignal, signalIgnored;
    static immutable int[4] sigs = [SIGTERM, SIGHUP, SIGINT, SIGPIPE];
    foreach (sig; sigs)
        if (!signalIgnored(sig)) onSignal(sig, &onFatalSignal);
}

unittest
{
    import std.algorithm : canFind;
    assert(track(424242));
    assert(live().canFind(424242));
    untrack(424242);
    assert(!live().canFind(424242));
    assert(sweepSession(0) == 0 && sweepSession(1) == 0);

}

// `killLive` (what the signal handlers and ACP stdin EOF run) kills a
// tracked command's group.
unittest
{
    import std.process : spawnProcess, Config, wait;
    import nano.safeio : killPid;
    Config cfg;
    cfg.preExecFunction = () nothrow @nogc { setsid(); return true; };
    auto pid = spawnProcess(["sleep", "30"], null, cfg);
    track(pid.processID);
    killLive();
    untrack(pid.processID);
    assert(wait(pid) != 0);
}

extern (C) private int setsid() nothrow @nogc;
