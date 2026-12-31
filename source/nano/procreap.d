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
private bool casSlot(ref shared int[maxLive] table, size_t i, int from, int to) nothrow @nogc @trusted
{
    // @trusted: `i` is bounds-checked below, and the slot is a static
    // element that lives for the whole process; only atomics touch it.
    assert(i < maxLive);
    return cas(table.ptr + i, from, to);
}

/// Record a running command's session id (its leader's pid). Returns false
/// when the table is full.
bool track(int sid) nothrow @nogc
{
    foreach (i; 0 .. maxLive)
        if (casSlot(gLive, i, 0, sid)) return true;
    return false;
}

/// Forget `sid` (the command finished and its session was swept). Returns
/// only once no `killLive` that may have loaded `sid` is still running, so
/// the caller can then reap the leader without its id being signalled after
/// reuse.
void untrack(int sid) nothrow @nogc
{
    foreach (i; 0 .. maxLive)
        if (casSlot(gLive, i, sid, 0)) break;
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

/// Session ids the ACP shutdown reaper (`killLiveAtShutdown`) signalled,
/// so the session's later cleanup can attribute exactly those deaths to
/// `session_end` (issue #535), and not a command that exited on its own.
private shared int[maxLive] gShutdownReaped;

/// Adopted sessions the shutdown reaper signalled, with the start time
/// that matched when it did, so a resumed session's cleanup attributes
/// exactly those deaths to `session_end` (issue #535).
private shared int[maxLive] gShutdownAdoptedPid;
/// ditto
private shared long[maxLive] gShutdownAdoptedStart;

/// The ACP stdin-EOF reaper: `killLive`, noting each session it signals in
/// the same traversal that signals it, so a command registered meanwhile is
/// either both noted and killed or neither. `ProcessTable` counts a
/// background process recorded here and killed as stopped by `session_end`.
void killLiveAtShutdown() nothrow @nogc
{
    killLiveImpl(true);
}

/// Record (`on`) or forget session `sid` as signalled by the shutdown
/// reaper without signalling anything: a test seam for `ProcessTable`'s
/// attribution, which can't run the process-wide `killLiveAtShutdown`.
void noteShutdownReaped(int sid, bool on) nothrow @nogc
{
    foreach (i; 0 .. maxLive)
        if (on ? casSlot(gShutdownReaped, i, 0, sid) : casSlot(gShutdownReaped, i, sid, 0)) return;
}

/// Whether `killLiveAtShutdown` signalled session `sid`.
bool shutdownReaped(int sid) nothrow @nogc
{
    if (sid <= 1) return false;
    foreach (i; 0 .. maxLive)
        if (atomicLoad(gShutdownReaped[i]) == sid) return true;
    return false;
}

/// Whether the shutdown reaper signalled adopted session `sid` while its
/// leader had start time `startTime` (never a reused pid).
bool shutdownReapedAdopted(int sid, long startTime) nothrow @nogc
{
    if (sid <= 1 || startTime == 0) return false;
    foreach (i; 0 .. maxLive)
        if (atomicLoad(gShutdownAdoptedPid[i]) == sid && atomicLoad(gShutdownAdoptedStart[i]) == startTime)
            return true;
    return false;
}

/// Record (`on`) or forget adopted session `sid` started at `startTime` as
/// signalled by the shutdown reaper: a test seam, like `noteShutdownReaped`.
void noteShutdownReapedAdopted(int sid, long startTime, bool on) nothrow @nogc
{
    import core.atomic : atomicStore;
    foreach (i; 0 .. maxLive)
        if (on ? casSlot(gShutdownAdoptedPid, i, 0, sid) : casSlot(gShutdownAdoptedPid, i, sid, 0))
        {
            atomicStore(gShutdownAdoptedStart[i], on ? startTime : 0L);
            return;
        }
}

/// SIGKILL the process group of every tracked command. Async-signal-safe
/// (atomics and kill(2) only), so a signal handler may call it.
void killLive() nothrow @nogc
{
    killLiveImpl(false);
}

/// `killLive`, also noting each signalled session for shutdown
/// attribution when `note`.
private void killLiveImpl(bool note) nothrow @nogc
{
    import core.atomic : atomicStore;
    import core.sys.posix.signal : SIGKILL;
    import nano.safeio : killPid, processExitedRaw;
    atomicOp!"+="(gReaders, 1);
    foreach (i; 0 .. maxLive)
        if (auto s = atomicLoad(gLive[i]))
        {
            if (note && !processExitedRaw(s)) atomicStore(gShutdownReaped[i], s);
            killPid(-s, SIGKILL);
        }
    // Adopted sessions are no children of ours, so their ids stay ours only
    // while their verified leader lives (a live leader keeps the id from
    // being reused). Sweep their members first, re-verifying the leader
    // before every round, then kill the leader's group last: once it is
    // gone the id may name an unrelated session, so nothing is carried
    // past that point.
    int[maxLive] owned;
    sweepLiveMembers(owned);
    reverifyAdopted(owned);
    killAdopted(owned, note);
    atomicOp!"-="(gReaders, 1);
}

/// SIGKILL every process left in a tracked command's session outside its
/// group (a `set -m` job, `timeout`'s child): killing the group alone leaves
/// them running once nano-coder is gone (issue #442). A few rounds, since a
/// member may fork as it dies. Fills `owned` with the adopted sessions whose
/// leader is still verified, re-checked before each round. Async-signal-safe.
private void sweepLiveMembers(ref int[maxLive] owned) nothrow @nogc
{
    import nano.safeio : forEachPidRaw, killIfInSession, sessionOf;
    foreach (i; 0 .. maxLive) owned[i] = atomicLoad(gAdoptedPid[i]);
    foreach (round; 0 .. 3)
    {
        reverifyAdopted(owned);
        bool found;
        forEachPidRaw((int p) {
            if (p <= 1) return;
            immutable sid = sessionOf(p);
            if (sid <= 1 || sid == p) return;
            foreach (i; 0 .. maxLive)
                if (atomicLoad(gLive[i]) == sid || (owned[i] > 1 && owned[i] == sid))
                {
                    // Re-checks the session on a pinned pid: `p` may
                    // have exited and been reused since sessionOf.
                    if (killIfInSession(p, sid)) found = true;
                    return;
                }
        });
        if (!found) break;
    }
}

/// Adopted background processes (issue #490): sessions a resumed session
/// took over from an earlier run. They are no children of ours, so their
/// pid isn't reserved; each is kept with its start time and signalled at a
/// fatal exit only while that start time still matches, never a reused pid.
private shared int[maxLive] gAdoptedPid;
/// ditto
private shared long[maxLive] gAdoptedStart;

/// Record adopted session `sid` started at `startTime` for fatal-exit
/// cleanup. False when the table is full or `startTime` is unknown.
bool trackAdopted(int sid, long startTime) nothrow @nogc
{
    import core.atomic : atomicStore;
    if (sid <= 1 || startTime == 0) return false;
    foreach (i; 0 .. maxLive)
        if (casSlot(gAdoptedPid, i, 0, sid))
        {
            atomicStore(gAdoptedStart[i], startTime);
            return true;
        }
    return false;
}

/// Forget adopted session `sid` (it was stopped or exited).
void untrackAdopted(int sid) nothrow @nogc
{
    import core.atomic : atomicStore;
    foreach (i; 0 .. maxLive)
        if (atomicLoad(gAdoptedPid[i]) == sid)
        {
            atomicStore(gAdoptedStart[i], 0L);
            if (casSlot(gAdoptedPid, i, sid, 0)) break;
        }
    while (atomicLoad(gReaders) != 0) {}
}

/// The adopted session ids being tracked now.
int[] liveAdopted() nothrow
{
    int[] r;
    foreach (i; 0 .. maxLive)
        if (auto s = atomicLoad(gAdoptedPid[i])) r ~= s;
    return r;
}

/// Whether adopted slot `i` holds session `sid` and it is still the one
/// adopted (issue #531): its leader is alive with the recorded start time.
/// A gone leader proves nothing (the id may since name an unrelated session
/// whose own leader exited), so such a session is never swept: fail closed.
/// Async-signal-safe.
private bool adoptedSessionOwned(size_t i, int sid) nothrow @nogc
{
    import nano.safeio : processStartTimeRaw;
    if (atomicLoad(gAdoptedPid[i]) != sid) return false;
    immutable t = atomicLoad(gAdoptedStart[i]);
    return t != 0 && processStartTimeRaw(sid) == t;
}

/// Drop from `owned` every adopted session whose leader no longer has its
/// recorded start time (issue #531): its id may since name another session.
/// Async-signal-safe.
private void reverifyAdopted(ref int[maxLive] owned) nothrow @nogc
{
    foreach (i; 0 .. maxLive)
        if (owned[i] > 1 && !adoptedSessionOwned(i, owned[i])) owned[i] = 0;
}

/// SIGKILL the group of every adopted session in `owned` (those whose
/// leader had its recorded start time when checked), noting each for
/// shutdown attribution when `note`. Async-signal-safe.
private void killAdopted(ref const int[maxLive] owned, bool note) nothrow @nogc
{
    import core.atomic : atomicStore;
    import core.sys.posix.signal : SIGKILL;
    import nano.safeio : killPid, processExitedRaw;
    foreach (i, s; owned)
    {
        if (s <= 1) continue;
        // A leader that already exited (an unreaped zombie keeps its
        // start time) ended on its own: never attribute it to shutdown.
        if (note && !processExitedRaw(s))
        {
            atomicStore(gShutdownAdoptedStart[i], atomicLoad(gAdoptedStart[i]));
            atomicStore(gShutdownAdoptedPid[i], s);
        }
        killPid(-s, SIGKILL);
    }
}

unittest // an adopted session is killed by killLive only while its start time matches
{
    import std.process : spawnProcess, wait, Config;
    import std.algorithm : canFind;
    import nano.safeio : processStartTime;
    Config cfg;
    cfg.preExecFunction = () nothrow @nogc { setsidC(); return true; };
    auto pid = spawnProcess(["sleep", "30"], null, cfg);
    immutable p = pid.processID;
    immutable t = processStartTime(p);
    assert(t != 0);
    // A stale start time (a reused pid) is never signalled.
    assert(trackAdopted(p, t + 1));
    killLive();
    import core.sys.posix.signal : SIGKILL;
    import nano.safeio : killPid;
    assert(killPid(p, 0) == 0, "a reused pid must not be killed");
    untrackAdopted(p);
    assert(!liveAdopted().canFind(p));
    assert(trackAdopted(p, t));
    scope (exit) untrackAdopted(p);
    killLive();
    assert(wait(pid) == -SIGKILL, "an adopted session must die at a fatal exit");
}

unittest // the shutdown reaper notes exactly the sessions it signals, in the same traversal (issue #535)
{
    import std.process : spawnProcess, wait, Config;
    import core.sys.posix.signal : SIGKILL;
    import nano.safeio : processStartTime;
    Config cfg;
    cfg.preExecFunction = () nothrow @nogc { setsidC(); return true; };
    auto c = spawnProcess(["sleep", "30"], null, cfg);
    auto a = spawnProcess(["sleep", "30"], null, cfg);
    immutable cp = c.processID, ap = a.processID;
    immutable at = processStartTime(ap);
    assert(track(cp) && trackAdopted(ap, at));
    scope (exit) { noteShutdownReaped(cp, false); noteShutdownReapedAdopted(ap, at, false); }
    // Registered after any earlier snapshot: a plain killLive notes nothing.
    assert(!shutdownReaped(cp) && !shutdownReapedAdopted(ap, at));
    killLiveAtShutdown();
    untrack(cp);
    untrackAdopted(ap);
    assert(wait(c) == -SIGKILL && wait(a) == -SIGKILL);
    assert(shutdownReaped(cp), "a signalled child must be noted");
    assert(shutdownReapedAdopted(ap, at), "a signalled adopted session must be noted");
    assert(!shutdownReapedAdopted(ap, at + 1), "a reused pid is never attributed");
}

unittest // an adopted leader that exited on its own is never noted as a shutdown stop (issue #535)
{
    import std.process : spawnProcess, wait, Config, pipe;
    import nano.safeio : exitedUnreaped, processStartTime;
    Config cfg;
    cfg.preExecFunction = () nothrow @nogc { setsidC(); return true; };
    // Block the child on a pipe until its start time is captured: macOS
    // can't read a zombie's start time, so it must still be running here.
    auto gate = pipe(), sink = pipe();
    auto a = spawnProcess(["sh", "-c", "read x"], gate.readEnd, sink.writeEnd, sink.writeEnd, null, cfg);
    gate.readEnd.close();
    sink.writeEnd.close();
    immutable ap = a.processID;
    immutable at = processStartTime(ap);
    assert(at != 0);
    gate.writeEnd.close(); // EOF: the child now exits on its own.
    // Let it exit, but keep the zombie (and its start time) unreaped.
    while (!exitedUnreaped(ap)) {}
    assert(trackAdopted(ap, at));
    scope (exit) noteShutdownReapedAdopted(ap, at, false);
    killLiveAtShutdown();
    untrackAdopted(ap);
    wait(a);
    assert(!shutdownReapedAdopted(ap, at), "a natural exit must not count as session_end");
}

unittest // a tracked child killed externally before EOF is never noted as a shutdown stop (issue #535)
{
    import std.process : spawnProcess, wait, Config;
    import core.sys.posix.signal : SIGKILL;
    import nano.safeio : exitedUnreaped, killPid;
    Config cfg;
    cfg.preExecFunction = () nothrow @nogc { setsidC(); return true; };
    auto c = spawnProcess(["sleep", "30"], null, cfg);
    immutable cp = c.processID;
    assert(track(cp));
    scope (exit) noteShutdownReaped(cp, false);
    killPid(cp, SIGKILL); // someone else's SIGKILL; the zombie stays unreaped
    while (!exitedUnreaped(cp)) {}
    killLiveAtShutdown();
    untrack(cp);
    assert(wait(c) == -SIGKILL);
    assert(!shutdownReaped(cp), "an external SIGKILL must not count as session_end");
}

extern (C) private int setsid() nothrow @nogc;
private alias setsidC = setsid;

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

/// Whether any process other than its leader is still in session `sid`:
/// a stop waits for them (up to its grace period) after the leader exits,
/// so a wrapper's server child can finish shutting down (issue #490).
bool sessionHasMembers(int sid)
{
    import nano.safeio : allPids, sessionOf;
    if (sid <= 1) return false;
    foreach (p; allPids()) if (p > 1 && p != sid && sessionOf(p) == sid) return true;
    return false;
}

/// Orderly shutdown (issue #531). While the main loop waits idle at its
/// prompt it arms this; a SIGTERM, SIGHUP or (idle) SIGINT then only records
/// the signal, and the loop ends the session the normal way: background
/// processes are stopped through the session's cleanup, which logs
/// `process_cleanup` and prints the kept-process notice. Unarmed (a turn is
/// running, or no prompt can be woken) the signal kills at once, as before.
///
/// One atomic state, so arming, disarming and accepting a request can't
/// interleave: `orderlyUnarmed`, `orderlyArmed`, or the (positive) signal
/// that asked for an orderly shutdown. A request is accepted only by the
/// armed -> signal transition, so once disarmed no handler can still
/// suppress a fatal signal after the prompt's last shutdown check.
private shared int gOrderly;
private enum int orderlyUnarmed = 0, orderlyArmed = -1;

/// Arm (true) or disarm orderly shutdown around an idle wait that polls
/// `shutdownRequested`. Never clears an accepted request.
void armOrderlyShutdown(bool on) nothrow @nogc
{
    if (on) cas(&gOrderly, orderlyUnarmed, orderlyArmed);
    else cas(&gOrderly, orderlyArmed, orderlyUnarmed);
}

/// The signal that asked for an orderly shutdown, or 0.
int shutdownRequested() nothrow @nogc
{
    immutable v = atomicLoad(gOrderly);
    return v > 0 ? v : 0;
}

/// Ask for an orderly shutdown by `sig` if one is armed and none is pending.
/// False means the caller should take the immediate path: unarmed, or a
/// second signal after the first (the user insists). Async-signal-safe.
bool requestOrderlyShutdown(int sig) nothrow @nogc
{
    return sig > 0 && cas(&gOrderly, orderlyArmed, sig);
}

/// Die of `sig` as if unhandled, after killing the tracked processes:
/// the immediate path, and the end of an orderly shutdown (so the exit
/// status still says which signal ended nano-coder).
void dieOfSignal(int sig) nothrow @nogc
{
    import nano.safeio : raiseDefault;
    killLive();
    raiseDefault(sig);
}

/// Kill the tracked command groups, then die of `sig` as if unhandled,
/// unless an armed idle prompt takes it as an orderly shutdown.
private extern (C) void onFatalSignal(int sig) nothrow @nogc @system
{
    import core.sys.posix.signal : SIGPIPE;
    // SIGPIPE means our output is gone: nothing orderly can reach it.
    if (sig != SIGPIPE && requestOrderlyShutdown(sig)) return;
    dieOfSignal(sig);
}

unittest // an orderly shutdown is taken only while armed, and only once
{
    import core.atomic : atomicStore;
    import core.sys.posix.signal : SIGTERM, SIGHUP;
    scope (exit) atomicStore(gOrderly, orderlyUnarmed);
    assert(!requestOrderlyShutdown(SIGTERM) && shutdownRequested() == 0);
    armOrderlyShutdown(true);
    assert(requestOrderlyShutdown(SIGTERM) && shutdownRequested() == SIGTERM);
    assert(!requestOrderlyShutdown(SIGHUP), "a second signal takes the immediate path");
    assert(shutdownRequested() == SIGTERM);
    armOrderlyShutdown(false);
    assert(shutdownRequested() == SIGTERM, "disarming keeps an accepted request");
    atomicStore(gOrderly, orderlyUnarmed);
    armOrderlyShutdown(true);
    armOrderlyShutdown(false);
    assert(!requestOrderlyShutdown(SIGTERM), "a request after disarming takes the immediate path");
}

unittest // killLive sweeps an adopted session's members outside its group (issue #531)
{
    import std.process : pipeProcess, Config, wait, Redirect;
    import std.string : strip;
    import std.conv : to;
    import nano.safeio : killPid, processStartTime;
    import nano.clock : sleepFor;
    import core.time : msecs;
    Config cfg;
    cfg.preExecFunction = () nothrow @nogc { setsidC(); return true; };
    auto p = pipeProcess(["bash", "-c", "set -m; sleep 30 & echo $!; wait"], Redirect.stdout, null, cfg);
    immutable job = p.stdout.readln.strip.to!int;
    immutable leader = p.pid.processID;
    assert(trackAdopted(leader, processStartTime(leader)));
    killLive();
    untrackAdopted(leader);
    wait(p.pid);
    bool gone;
    // The orphaned job is reaped by its new parent once dead; a PID 1 that
    // never reaps leaves a zombie, which still has its session: state Z is dead.
    static bool dead(int p)
    {
        import std.process : execute;
        if (killPid(p, 0) != 0) return true;
        auto ps = execute(["ps", "-o", "stat=", "-p", p.to!string]);
        auto st = ps.output.strip;
        return ps.status != 0 || (st.length && st[0] == 'Z');
    }
    foreach (_; 0 .. 100)
    {
        if (dead(job)) { gone = true; break; }
        sleepFor(10.msecs);
    }
    if (!gone) killPid(job, 9);
    assert(gone, "an adopted session's member in another group must die too");
}

unittest // an adopted session whose leader can't be verified keeps its members (issue #531)
{
    import std.process : pipeProcess, Config, wait, Redirect;
    import std.string : strip;
    import std.conv : to;
    import core.sys.posix.signal : SIGKILL;
    import nano.safeio : killPid, processStartTime;
    Config cfg;
    cfg.preExecFunction = () nothrow @nogc { setsidC(); return true; };
    auto p = pipeProcess(["bash", "-c", "set -m; sleep 30 & echo $!; wait"], Redirect.stdout, null, cfg);
    immutable job = p.stdout.readln.strip.to!int;
    immutable leader = p.pid.processID;
    scope (exit) { killPid(job, SIGKILL); killPid(-leader, SIGKILL); wait(p.pid); }
    // A mismatched start time stands for a session id reused by an
    // unrelated session: neither its members nor its group are signalled.
    assert(trackAdopted(leader, processStartTime(leader) + 1));
    killLive();
    untrackAdopted(leader);
    assert(killPid(job, 0) == 0, "an unverified session's member must not be killed");
    assert(killPid(leader, 0) == 0, "an unverified session's leader must not be killed");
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

// `killLive` also kills a tracked session's members that left its process
// group (a `set -m` job), as the signal handlers need (issue #442).
unittest
{
    import std.process : pipeProcess, Config, wait, Redirect;
    import std.string : strip;
    import std.conv : to;
    import nano.safeio : killPid;
    import nano.clock : sleepFor;
    import core.time : msecs;
    Config cfg;
    cfg.preExecFunction = () nothrow @nogc { setsid(); return true; };
    auto p = pipeProcess(["bash", "-c", "set -m; sleep 30 & echo $!; wait"], Redirect.stdout, null, cfg);
    immutable job = p.stdout.readln.strip.to!int;
    {
        import std.process : execute;
        auto pg = execute(["ps", "-o", "pgid=", "-p", job.to!string]);
        assert(pg.output.strip != p.pid.processID.to!string, "the job must have a group of its own");
    }
    track(p.pid.processID);
    killLive();
    untrack(p.pid.processID);
    wait(p.pid);
    // Dash's `set -m` is a no-op without a terminal, so bash it is: check
    // the job really got a group of its own, or this tests nothing new.
    // The orphan is reparented; a PID 1 that never reaps leaves a zombie,
    // which kill(p, 0) still finds, so count state Z as dead.
    static bool gone(int p)
    {
        import std.process : execute;
        if (killPid(p, 0) != 0) return true;
        auto ps = execute(["ps", "-o", "stat=", "-p", p.to!string]);
        auto st = ps.output.strip;
        return ps.status != 0 || (st.length && st[0] == 'Z');
    }
    foreach (_; 0 .. 50)
    {
        if (gone(job)) break;
        sleepFor(10.msecs);
    }
    assert(gone(job), "a member in another group must die too");
}

unittest // an ssh link's command does not inherit an ignored SIGPIPE (issue #690)
{
    import core.time : msecs, seconds;
    import nano.clock : monoNow, since, sleepFor;
    import nano.remote_proto : Remote;
    import nano.remotes : Remotes, Site;
    import nano.safeio : withSigpipeIgnored;
    import std.conv : to;
    import std.file : exists, mkdirRecurse, readText, rmdirRecurse;
    import std.path : buildPath;
    import std.process : thisProcessID;
    auto root = buildPath("/tmp", "nr-sigdfl-" ~ thisProcessID.to!string);
    mkdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    auto seen = buildPath(root, "seen");
    withSigpipeIgnored(() {
        auto links = Remotes.start(Site(buildPath(root, "p"), root, "here", "test", [Remote("there", "there")]),
            ["sh", "-c", "sh -c 'kill -PIPE $$'; echo $? > " ~ seen ~ ".new; mv " ~ seen ~ ".new " ~ seen].idup);
        scope (exit) links.close();
        for (auto start = monoNow; !seen.exists; sleepFor(5.msecs)) assert(since(start) < 10.seconds);
        return 0;
    });
    assert(readText(seen) == "141\n", readText(seen)); // 128 + SIGPIPE: it died of it
}

version (unittest) private shared int sigpipes;
version (unittest) extern (C) private void countSigpipe(int) nothrow @nogc @system
{
    import core.atomic : atomicOp;
    atomicOp!"+="(sigpipes, 1);
}

unittest // a link or hook whose reader is gone raises no SIGPIPE, and a real one is still handled
{
    import core.atomic : atomicLoad;
    import core.stdc.errno : EPIPE, errno;
    import core.sys.posix.signal : SIGPIPE;
    import core.time : msecs, seconds;
    import nano.clock : monoNow, since, sleepFor;
    import nano.remotes : Remotes, Site;
    import nano.remote_proto : Remote;
    import nano.safeio : closeFd, killPid, onSignal, pipeFds, withSigpipeIgnored, writeNoSigpipe;
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse;
    import std.path : buildPath;
    import std.process : thisProcessID;
    // Only for its restoring the handler after.
    withSigpipeIgnored(() {
        onSignal(SIGPIPE, &countSigpipe);
        int[2] p;
        assert(pipeFds(p) == 0);
        closeFd(p[0]);
        static immutable ubyte[1] x = [1];
        assert(writeNoSigpipe(p[1], x[]) == -1 && errno == EPIPE);
        closeFd(p[1]);
        assert(atomicLoad(sigpipes) == 0);

        auto root = buildPath("/tmp", "nr-sigpipe-" ~ thisProcessID.to!string);
        mkdirRecurse(root);
        scope (exit) rmdirRecurse(root);
        auto links = Remotes.start(Site(buildPath(root, "p"), root, "here", "test", [Remote("there", "there")]),
            ["sh", "-c", "exec <&-; sleep 0.1; exit 7"].idup);
        string told;
        for (auto start = monoNow; !links.notices.tryTake(told); sleepFor(5.msecs)) assert(since(start) < 10.seconds);
        links.close();
        assert(atomicLoad(sigpipes) == 0);
        killPid(thisProcessID, SIGPIPE);
        for (auto start = monoNow; atomicLoad(sigpipes) == 0; sleepFor(1.msecs))
            assert(since(start) < 5.seconds, "dialling changed how the process takes SIGPIPE");
        return 0;
    });
}
