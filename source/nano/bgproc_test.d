/// Real-process tests of the `process` tool (nano.bgproc, issue #490):
/// start/list/tail/stop, the session's end, kept processes and the keep
/// switch of headless sessions. Listed in scripts/slow-tests.
module nano.bgproc_test;

@safe:

import core.time : msecs, seconds;
import std.algorithm : canFind;
import std.conv : to;
import std.format : format;
import std.json : parseJSON, JSONValue;

import nano.bgproc;
import nano.clock : monoNow, sleepFor;

private ProcessTable table(string dir)
{
    ProcessTable t;
    t.logDir = dir;
    t.grace = 300.msecs;
    t.peek = 60.msecs;
    return t;
}

private string tmpDir(string tag)
{
    import std.file : tempDir, mkdirRecurse;
    import std.path : buildPath;
    import std.process : thisProcessID;
    auto d = buildPath(tempDir, format("nano-bgproc-%s-%s", tag, thisProcessID));
    mkdirRecurse(d);
    return d;
}

private void rmDir(string d)
{
    import std.file : rmdirRecurse, exists;
    if (exists(d)) rmdirRecurse(d);
}

unittest // start, list, tail and stop an echo loop
{
    auto dir = tmpDir("life");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    auto out_ = t.execute(parseJSON(`{"action":"start","command":"echo hello; while :; do echo tick; sleep 0.05; done","name":"ticker"}`), dir);
    assert(out_.canFind("Started process 1 (ticker)") && out_.canFind("hello"), out_);
    assert(t.lastFields["action"].str == "start" && t.lastFields["id"].integer == 1);
    auto pid = t.items[0].pid;
    assert(ProcessTable.sameProcess(t.items[0]));
    auto l = t.execute(parseJSON(`{"action":"list"}`), dir);
    assert(l.canFind("1 ticker") && l.canFind("running") && l.canFind(pid.to!string), l);
    sleepFor(120.msecs);
    auto tl = t.execute(parseJSON(`{"action":"tail","id":1,"bytes":30}`), dir);
    assert(tl.canFind("tick") && tl.canFind("last "), tl);
    auto s = t.execute(parseJSON(`{"action":"stop","id":1}`), dir);
    assert(s.canFind("Stopped process 1") && s.canFind("signal 15"), s);
    assert(t.items[0].state == ProcState.stopped && t.items[0].stoppedBy == "agent");
    assert(!ProcessTable.sameProcess(t.items[0]));
    assert(t.execute(parseJSON(`{"action":"stop","id":1}`), dir).canFind("already stopped"));
}

unittest // a process does not inherit an ignored SIGPIPE (issue #690)
{
    import nano.safeio : withSigpipeIgnored;
    auto dir = tmpDir("sigpipe");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    withSigpipeIgnored(() => t.execute(parseJSON(
        `{"action":"start","command":"sh -c 'kill -PIPE $$'; echo status $?; sleep 30"}`), dir));
    scope (exit) t.execute(parseJSON(`{"action":"stop","id":1,"signal":"KILL"}`), dir);
    string log;
    foreach (_; 0 .. 200)
    {
        log = t.execute(parseJSON(`{"action":"tail","id":1}`), dir);
        if (log.canFind("status ")) break;
        sleepFor(10.msecs);
    }
    assert(log.canFind("status 141"), log);
}

unittest // a process that ignores SIGTERM is killed after the grace period
{
    auto dir = tmpDir("kill");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    t.execute(parseJSON(`{"action":"start","command":"trap '' TERM; echo up; while :; do sleep 0.05; done"}`), dir);
    // As below: SIGTERM only once the trap is set, or it ends the shell itself.
    foreach (_; 0 .. 400)
    {
        if (t.execute(parseJSON(`{"action":"tail","id":1}`), dir).canFind("up")) break;
        sleepFor(5.msecs);
    }
    auto s = t.stop(1, "TERM", "agent");
    assert(s.canFind("SIGKILL") && s.canFind("signal 9"), s);
}

unittest // a wrapper that exits on SIGTERM leaves its child the grace period to shut down
{
    import std.file : exists;
    import std.path : buildPath;
    auto dir = tmpDir("graceful");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    t.grace = 2.seconds;
    auto marker = buildPath(dir, "done");
    t.execute(JSONValue(["action": "start", "command": format(
        `bash -c 'trap "sleep 0.15; touch %s; exit 0" TERM; echo up; while :; do sleep 0.02; done' & wait`, marker)]), dir);
    // Stop only once the child's trap is set ("up" follows it): on a slow
    // host (macos-15-intel) a SIGTERM sent sooner kills it before the trap.
    foreach (_; 0 .. 400)
    {
        if (t.execute(parseJSON(`{"action":"tail","id":1}`), dir).canFind("up")) break;
        sleepFor(5.msecs);
    }
    auto s = t.stop(1, "TERM", "agent");
    assert(!s.canFind("SIGKILL"), s);
    // The child's trap may still be finishing when the stop returns (on a
    // slow host the session scan can miss it as it exits): what matters is
    // that it was not killed, so give it the rest of its grace to finish.
    foreach (_; 0 .. 200)
    {
        if (exists(marker)) break;
        sleepFor(10.msecs);
    }
    assert(exists(marker), "the child was killed before its shutdown finished: " ~ s);
}

unittest // the session's end stops everything; keep is ignored when not allowed
{
    auto dir = tmpDir("end");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    auto o = t.start("sleep 30", "a", dir, true);
    assert(o.canFind("keep is ignored"), o);
    t.start("sleep 30", "b", dir, false);
    auto c = t.endSession();
    assert(c.stopped == 2 && c.kept == 0);
    foreach (ref p; t.items) assert(p.state == ProcState.stopped && p.stoppedBy == "session_end");
}

unittest // processes the ACP shutdown reaper killed count as stopped at the session's end (issue #535)
{
    import core.sys.posix.signal : SIGKILL;
    import nano.procreap : noteShutdownReaped;
    import nano.safeio : killPid;
    auto dir = tmpDir("reaped");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    t.allowKeep = true;
    t.start("sleep 30", "a", dir, false);
    t.start("sleep 30", "k", dir, true);
    immutable pid = t.items[0].pid;
    noteShutdownReaped(pid, true); // what killLiveAtShutdown records ...
    scope (exit) noteShutdownReaped(pid, false);
    killPid(-pid, SIGKILL); // ... and does
    sleepFor(100.msecs);
    auto c = t.endSession();
    assert(c.stopped == 1 && c.kept == 1, c.to!string);
    assert(t.items[0].state == ProcState.stopped && t.items[0].stoppedBy == "session_end");
    t.stop(2, "KILL", "user");
}

unittest // a reaped process a refresh noticed first still counts at the session's end (issue #535)
{
    import core.sys.posix.signal : SIGKILL;
    import nano.procreap : noteShutdownReaped;
    import nano.safeio : killPid;
    auto dir = tmpDir("reapedrefresh");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    t.start("sleep 30", "a", dir, false);
    immutable pid = t.items[0].pid;
    noteShutdownReaped(pid, true);
    scope (exit) noteShutdownReaped(pid, false);
    killPid(-pid, SIGKILL);
    sleepFor(100.msecs);
    t.refresh(); // e.g. a later start()'s peek loop
    assert(t.items[0].state == ProcState.stopped);
    auto c = t.endSession();
    assert(c.stopped == 1, c.to!string);
    assert(t.endSession().stopped == 0, "counted once");
}

unittest // an adopted process the shutdown reaper killed counts at the session's end (issue #535)
{
    import std.process : spawnProcess, wait;
    import nano.procreap : noteShutdownReapedAdopted;
    import nano.safeio : processStartTime;
    auto dir = tmpDir("reapedadopted");
    scope (exit) rmDir(dir);
    auto pid = spawnProcess(["sleep", "30"]);
    immutable p = pid.processID;
    immutable st = processStartTime(p);
    auto t = table(dir);
    BgProcess b;
    b.id = 1;
    b.pid = p;
    b.startTime = st;
    b.adopted = true;
    b.state = ProcState.running;
    t.items ~= b;
    noteShutdownReapedAdopted(p, st, true);
    scope (exit) noteShutdownReapedAdopted(p, st, false);
    import core.sys.posix.signal : SIGKILL;
    import nano.safeio : killPid;
    killPid(p, SIGKILL);
    wait(pid);
    t.refresh();
    assert(t.items[0].state == ProcState.stopped && t.items[0].stoppedBy == "session_end");
    assert(t.endSession().stopped == 1);
}

unittest // a process that exited on its own is not counted, even after the shutdown reaper ran
{
    import nano.procreap : noteShutdownReaped;
    auto dir = tmpDir("selfexit");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    t.start("exit 0", "a", dir, false);
    immutable pid = t.items[0].pid;
    noteShutdownReaped(pid, true); // still tracked when the reaper ran
    scope (exit) noteShutdownReaped(pid, false);
    sleepFor(100.msecs);
    auto c = t.endSession();
    assert(c.stopped == 0 && t.items[0].state == ProcState.exited, c.to!string);
}

unittest // a SIGKILL the shutdown reaper didn't send is an exit, not a session_end stop
{
    import core.sys.posix.signal : SIGKILL;
    import nano.safeio : killPid;
    auto dir = tmpDir("otherkill");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    t.start("sleep 30", "a", dir, false);
    killPid(-t.items[0].pid, SIGKILL);
    sleepFor(100.msecs);
    auto c = t.endSession();
    assert(c.stopped == 0 && t.items[0].state == ProcState.exited);
}

unittest // a kept process survives the session's end, is reported, and a resume adopts it
{
    auto dir = tmpDir("keep");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    t.allowKeep = true;
    t.start("sleep 30", "server", dir, true);
    auto c = t.endSession();
    assert(c.stopped == 0 && c.kept == 1 && c.keptNotes[0].canFind("server"), c.keptNotes.to!string);
    assert(ProcessTable.sameProcess(t.items[0]));
    // Still this nano-coder's child: the agent or user can stop it later.
    assert(t.stop(1, "KILL", "user").canFind("Stopped process 1"));
}

unittest // a resume adopts a live process that is no longer its child and can stop it
{
    import std.process : execute;
    import std.string : strip;
    import nano.safeio : processStartTime;
    // A session leader whose parent exited: reparented, as a kept process is
    // once its nano-coder has gone.
    auto r = execute(["perl", "-e", `use POSIX; if (fork) { exit 0 } POSIX::setsid(); $| = 1; print "$$\n"; `
        ~ `close STDOUT; close STDERR; exec "sleep", "30"`]);
    assert(r.status == 0, r.output);
    auto pid = r.output.strip.to!int;
    long st;
    foreach (_; 0 .. 50)
    {
        st = processStartTime(pid);
        if (st) break;
        sleepFor(5.msecs);
    }
    auto saved = parseJSON(format(`{"last_id":1,"items":[{"id":1,"pid":%s,"start_time":%s,"state":"running",`
        ~ `"name":"server","command":"sleep 30","keep":true}]}`, pid, st));
    auto dir = tmpDir("adopt");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    auto alive = t.adopt(saved);
    assert(alive.length == 1 && t.items[0].adopted && alive[0].canFind("server"), alive.to!string);
    auto s = t.stop(1, "TERM", "user");
    assert(s.canFind("Stopped process 1"), s);
    assert(t.items[0].state == ProcState.stopped);
}

unittest // an exit is noticed and reported with its code
{
    auto dir = tmpDir("exit");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    auto o = t.start("echo bye; exit 3", null, dir, false);
    foreach (_; 0 .. 50)
    {
        t.refresh();
        if (t.items[0].state != ProcState.running) break;
        sleepFor(10.msecs);
    }
    assert(t.items[0].state == ProcState.exited && t.items[0].exitCode == 3, o);
    assert(t.list().canFind("exit code 3"));
}

unittest // a chatty process's log stays under its cap
{
    import std.file : getSize;
    auto dir = tmpDir("cap");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    t.logCap = 4096;
    t.start("head -c 20000 /dev/zero | tr '\\0' x; sleep 30", null, dir, false);
    sleepFor(100.msecs);
    t.refresh();
    auto p = t.items[0].logPath;
    assert(getSize(p) <= 4096 && getSize(p ~ ".1") == 2048);
    assert(readTail(p, 100).length == 100);
    t.endSession();
}

unittest // with a collector, the log stays under its cap with no refresh, and after the session ends (issue #533)
{
    import std.file : getSize, exists, thisExePath;
    import std.string : representation;
    auto dir = tmpDir("collect");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    t.logCap = 64 * 1024;
    t.collectorExe = thisExePath;
    t.allowKeep = true;
    // Output only after `start` has returned, and nothing refreshes the table.
    t.start("sleep 0.1; head -c 300000 /dev/zero | tr '\\0' x; echo; echo done; sleep 30", null, dir, true);
    auto p = t.items[0].logPath;
    auto pid = t.items[0].pid;
    t.endSession(); // the kept process runs on, with no one refreshing
    scope (exit) imported!"nano.safeio".killPid(-pid, 9);
    // One look decides: the collector writes "done" and only then rotates,
    // which unlinks and remakes `.1`, so a second look may find it missing.
    bool copied, rotated;
    foreach (_; 0 .. 300)
    {
        copied = exists(p) && readTail(p, 64).canFind("done".representation);
        rotated = exists(p ~ ".1");
        if (copied && rotated) break;
        sleepFor(10.msecs);
    }
    assert(copied, "the collector copied the output");
    assert(rotated, "the collector rotated the log itself");
    assert(getSize(p) <= t.logCap + collectChunk, "the log stays within its cap");
}

/// Write an executable `/bin/sh` script at `path`.
private void writeScript(string path, string body_)
{
    import std.file : write, setAttributes;
    import std.conv : octal;
    write(path, "#!/bin/sh\n" ~ body_ ~ "\n");
    setAttributes(path, octal!700);
}

unittest // a collector binary an upgrade deleted is replaced by a compatible one, or the error says so (issue #694)
{
    import std.exception : collectExceptionMsg;
    import std.file : exists, thisExePath;
    import std.path : buildPath;
    import std.process : escapeShellFileName;
    import std.string : representation;
    import nano.tools : ToolError;
    auto dir = tmpDir("upgraded");
    scope (exit) rmDir(dir);
    auto gone = buildPath(dir, "Cellar/nano-coder/1.0.0/bin/nano-coder");
    auto old = buildPath(dir, "old"), hung = buildPath(dir, "hung"), good = buildPath(dir, "good");
    writeScript(old, "echo 'unknown argument' >&2; exit 2");
    writeScript(hung, "trap '' TERM; exec sleep 30");
    writeScript(good, format(`[ "$2" = %s ] && { echo '%s'; exit; }; : > "$0.ran"; exec %s "$@"`,
        collectProtocolArg, collectProtocol, escapeShellFileName(thisExePath)));
    assert(!speaksCollector(gone) && !speaksCollector(old) && speaksCollector(good));
    immutable t0 = monoNow;
    assert(!speaksCollector(hung, 100.msecs), "a hung binary is given up on");
    assert(monoNow - t0 < 20.seconds, "though it ignores SIGTERM");

    auto t = table(dir);
    t.collectorExe = gone;
    t.collectorFallbacks = [buildPath(dir, "missing"), old];
    auto why = collectExceptionMsg!ToolError(t.start("echo hi", null, dir, false));
    assert(why.canFind("nano-coder was upgraded under this session") && why.canFind(gone)
        && why.canFind("/relaunch to continue"), why);

    t.collectorFallbacks ~= good;
    auto next = t.freshSession(); // the settings survive a session transition
    next.logDir = dir;
    next.start("echo hi", null, dir, false);
    scope (exit) next.endSession();
    bool copied;
    foreach (_; 0 .. 200)
    {
        copied = readTail(next.items[0].logPath, 64).canFind("hi".representation);
        if (copied) break;
        sleepFor(10.msecs);
    }
    assert(copied && exists(good ~ ".ran"), "the fallback collected the output");
}

unittest // a fallback binary that floods its answer is stopped at the cap, with all it started (issue #694)
{
    import std.conv : to;
    import std.file : readText;
    import std.path : buildPath;
    import std.string : strip;
    import nano.safeio : processExists, processIsZombie;
    auto dir = tmpDir("flood");
    scope (exit) rmDir(dir);
    auto flood = buildPath(dir, "flood"), chatty = buildPath(dir, "chatty");
    writeScript(flood, `sleep 30 & echo $! > "$0.pid"; exec yes`);
    immutable t0 = monoNow;
    assert(!speaksCollector(flood, 60.seconds));
    assert(monoNow - t0 < 20.seconds, "stopped by its output, not by the deadline");
    immutable child = readText(flood ~ ".pid").strip.to!int;
    bool alive = true;
    foreach (_; 0 .. 200)
    {
        alive = processExists(child) && !processIsZombie(child);
        if (!alive) break;
        sleepFor(10.msecs);
    }
    assert(!alive, "what it started is killed too");
    // The right answer followed by too much output is refused, even from one that exits.
    writeScript(chatty, format("echo '%s'; printf '%%0300d' 0", collectProtocol));
    assert(!speaksCollector(chatty));
}

unittest // the start result masks the label too
{
    import std.array : replace;
    import nano.option : some;
    auto dir = tmpDir("startmask");
    scope (exit) rmDir(dir);
    auto t = table(dir);
    t.maskCommand = some!(string delegate(string) @safe)((string c) => c.replace("LBLSECRET", "[masked]"));
    auto out_ = t.execute(parseJSON(`{"action":"start","command":"true","name":"api LBLSECRET"}`), dir);
    assert(out_.canFind("Started process 1 (api [masked])") && !out_.canFind("LBLSECRET"), out_);
}

unittest // an `env` secret source variable is not inherited by a started command
{
    import std.process : environment;
    auto dir = tmpDir("strip");
    scope (exit) rmDir(dir);
    environment["NANO_BGPROC_STRIP_TEST"] = "inherited-value-490";
    scope (exit) environment.remove("NANO_BGPROC_STRIP_TEST");
    auto t = table(dir);
    t.stripEnv = ["NANO_BGPROC_STRIP_TEST"];
    t.execute(parseJSON(`{"action":"start","command":"echo \"v=${NANO_BGPROC_STRIP_TEST:-unset}\" ; echo PATH=${PATH:+set}"}`), dir);
    sleepFor(150.msecs);
    auto tl = t.execute(parseJSON(`{"action":"tail","id":1}`), dir);
    assert(tl.canFind("v=unset") && tl.canFind("PATH=set") && !tl.canFind("inherited-value-490"), tl);
    t.endSession();
}

unittest // a stalled port probe times out to "unknown"; a large answer is read in full
{
    import nano.bgproc : probePorts;
    assert(probePorts(["sleep", "30"], 50.msecs) is null);
    assert(probePorts(["sh", "-c", "echo n127.0.0.1:8080; echo n*:8080; echo n*:9"], 5.seconds) == "8080, 9");
    // ~200 KiB of output: more than a pipe buffer, which once stalled the probe
    assert(probePorts(["sh", "-c", "i=0; while [ $i -lt 4000 ]; do echo fxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx; i=$((i+1)); done; echo n*:7"],
        5.seconds) == "7");
    assert(probePorts(["false"], 5.seconds) is null);
    assert(probePorts(["/nonexistent-probe"], 5.seconds) is null);
}

/// Whether process group `pgid` has a member that is not a zombie.
private bool groupHasLive(int pgid)
{
    import std.process : execute;
    import std.array : split;
    import std.string : splitLines, strip;
    auto r = execute(["ps", "-A", "-o", "pgid=,stat="]);
    assert(r.status == 0, r.output);
    foreach (l; r.output.splitLines)
    {
        auto f = l.strip.split;
        if (f.length >= 2 && f[0] == pgid.to!string && !f[1].canFind('Z')) return true;
    }
    return false;
}

unittest // a non-kept process's group is stopped when its owner is SIGKILLed (issue #500)
{
    import std.process : spawnProcess, wait;
    import nano.safeio : killPid, processStartTime;
    auto dir = tmpDir("owner");
    scope (exit) rmDir(dir);
    // A stand-in owner: SIGKILLing the test runner itself isn't possible.
    // It stays unreaped (a zombie) until the group is gone: `kill -0` would
    // still count it alive.
    auto ownerPid = spawnProcess(["sleep", "30"]);
    auto t = table(dir);
    t.owner = ownerPid.processID;
    t.ownerPoll = 50.msecs;
    t.ownerKillGrace = 200.msecs;
    // A descendant that ignores SIGTERM: only the watchdog's SIGKILL stops it.
    t.execute(parseJSON(`{"action":"start","command":"bash -c 'trap \"\" TERM; sleep 30' & sleep 30","name":"svc"}`), dir);
    immutable pid = t.items[0].pid;
    assert(processStartTime(pid) != 0, "it runs");
    killPid(ownerPid.processID, 9);
    bool gone;
    // No t.refresh() here: its own sweep would stop survivors and hide a
    // watchdog failure. Poll the group alone, past poll + grace.
    foreach (_; 0 .. 150)
    {
        // The leader stays an unreaped zombie until endSession, so
        // `kill -0` on the group can't tell; count live members instead.
        if (!groupHasLive(pid)) { gone = true; break; }
        sleepFor(10.msecs);
    }
    wait(ownerPid);
    if (!gone) killPid(-pid, 9);
    t.endSession();
    assert(gone, "the group outlived its owner");
}

unittest // a kept child is reaped after a session transition (issue #534)
{
    import nano.safeio : killPid, processExists;
    auto dir = tmpDir("orphan");
    scope (exit) rmDir(dir);
    ProcessTable t;
    t.allowKeep = true;
    t.peek = 10.msecs;
    t.logDir = dir;
    t.start("sleep 30", "kept", dir, true);
    auto pid = t.items[0].pid;
    // `endSession` leaves a kept child running (and scans its ports, which
    // is slow); the transition itself is `freshSession`.
    auto next = t.freshSession();
    assert(next.items.length == 0 && next.orphanPids == [pid], "the kept child is still tracked for reaping");
    killPid(-pid, 9);
    foreach (_; 0 .. 200)
    {
        next.refresh();
        if (!next.orphanPids.length) break;
        sleepFor(5.msecs);
    }
    assert(!next.orphanPids.length && !processExists(pid), "the exited kept child was reaped, not left a zombie");
}

unittest // an adopted kept child is handed back for reaping at the next transition (issue #534)
{
    import nano.safeio : killPid, processExists;
    auto dir = tmpDir("orphan-adopt");
    scope (exit) rmDir(dir);
    ProcessTable a;
    a.allowKeep = true;
    a.peek = 10.msecs;
    a.logDir = dir;
    a.start("sleep 30", "kept", dir, true);
    auto pid = a.items[0].pid;
    auto saved = a.toJSON();
    auto b = a.freshSession();
    b.adopt(saved);
    assert(b.items.length == 1 && b.orphanPids.length == 0, "the adopted entry owns the handle");
    auto c = b.freshSession();
    assert(c.orphanPids == [pid], "the next transition keeps reaping it");
    auto d = c.freshSession();
    assert(d.orphanPids == [pid], "an orphan-only transition keeps it too");
    killPid(-pid, 9);
    foreach (_; 0 .. 200)
    {
        d.reapKept();
        if (!d.orphanPids.length) break;
        sleepFor(5.msecs);
    }
    assert(!d.orphanPids.length && !processExists(pid), "the exited adopted child was reaped");
}

unittest // a kept child that exits before adoption has its handle retired (issue #534)
{
    import nano.safeio : killPid, exitedUnreaped, processExists;
    auto dir = tmpDir("orphan-exit-adopt");
    scope (exit) rmDir(dir);
    ProcessTable a;
    a.allowKeep = true;
    a.peek = 10.msecs;
    a.logDir = dir;
    a.start("sleep 30", "kept", dir, true);
    auto pid = a.items[0].pid;
    auto saved = a.toJSON();
    auto b = a.freshSession();
    assert(b.orphanPids == [pid]);
    killPid(-pid, 9);
    foreach (_; 0 .. 200)
    {
        if (exitedUnreaped(pid)) break;
        sleepFor(5.msecs);
    }
    b.adopt(saved);
    assert(b.items.length == 1 && b.items[0].state == ProcState.exited, "the exited leader is not reported running");
    assert(!processExists(pid), "adoption reaped it");
    assert(b.orphanPids.length == 0, "the reaped child's stale handle is retired, so a reused pid's status is never consumed");
    assert(b.freshSession().orphanPids.length == 0, "and never handed on");
}

unittest // the owner watchdog also stops descendants that left the group (issue #531)
{
    import std.process : spawnProcess, wait;
    import std.file : exists, readText;
    import std.path : buildPath;
    import std.string : strip;
    import std.conv : to;
    import nano.safeio : killPid;
    auto dir = tmpDir("owner-desc");
    scope (exit) rmDir(dir);
    auto ownerPid = spawnProcess(["sleep", "30"]);
    auto t = table(dir);
    t.owner = ownerPid.processID;
    t.ownerPoll = 50.msecs;
    t.ownerKillGrace = 200.msecs;
    auto f = buildPath(dir, "job.pid");
    // `set -m` gives the job a process group of its own: signalling the
    // command's group alone would miss it.
    t.execute(parseJSON(`{"action":"start","command":"bash -c 'set -m; sleep 30 & echo $! > ` ~ f ~ `; wait'","name":"svc"}`), dir);
    foreach (_; 0 .. 200)
    {
        if (exists(f) && readText(f).strip.length) break;
        sleepFor(10.msecs);
    }
    immutable job = readText(f).strip.to!int;
    killPid(ownerPid.processID, 9);
    bool gone;
    foreach (_; 0 .. 150)
    {
        if (!groupHasLive(job)) { gone = true; break; }
        sleepFor(10.msecs);
    }
    wait(ownerPid);
    if (!gone) killPid(-job, 9);
    t.endSession();
    assert(gone, "a descendant in another group outlived the owner");
}

unittest // a kept wrapper's surviving grandchild stays listed and stoppable after /restart and /resume (issue #574)
{
    import std.file : exists, readText, write;
    import std.path : buildPath;
    import std.string : strip;
    import nano.safeio : exitedUnreaped, killPid, processExists;
    auto dir = tmpDir("wrapper-grandchild");
    scope (exit) rmDir(dir);
    auto pidFile = buildPath(dir, "grandchild.pid"), go = buildPath(dir, "go");
    ProcessTable a;
    a.allowKeep = true;
    a.peek = 10.msecs;
    a.grace = 300.msecs;
    a.logDir = dir;
    // A kept wrapper starts a long-lived grandchild in its session, then
    // exits once told to (after the /restart, as a `bash -c` would).
    a.start(format(`sleep 30 & echo $! > '%s'; while [ ! -e '%s' ]; do sleep 0.01; done`, pidFile, go),
        "wrapper", dir, true);
    // Release the wrapper on every path, so a failed setup check never
    // leaves its polling loop running: it then exits by itself, and no pid
    // (maybe already reaped and reused) is signalled. Runs before rmDir.
    scope (exit) if (!exists(go)) write(go, "");
    auto leader = a.items[0].pid;
    int grandchild;
    foreach (_; 0 .. 400)
    {
        if (exists(pidFile))
        {
            auto t = readText(pidFile).strip;
            if (t.length) { grandchild = t.to!int; break; }
        }
        sleepFor(5.msecs);
    }
    assert(grandchild > 1 && processExists(grandchild), "the grandchild runs");
    scope (exit) if (processExists(grandchild)) killPid(grandchild, 9);
    // /restart: the session ends with the entry kept; the wrapper exits
    // before the next session adopts it.
    auto saved = a.toJSON();
    auto b = a.freshSession();
    b.peek = 10.msecs;
    b.grace = 300.msecs;
    write(go, "");
    foreach (_; 0 .. 400)
    {
        if (exitedUnreaped(leader)) break;
        sleepFor(5.msecs);
    }
    assert(exitedUnreaped(leader), "the wrapper exited");
    auto alive = b.adopt(saved);
    assert(alive.length == 1 && alive[0].canFind("wrapper"), alive.to!string);
    assert(b.items[0].state == ProcState.running, "listed while its grandchild runs");
    bool noted;
    foreach (m; b.items[0].members) noted |= m.pid == grandchild;
    assert(noted, "the grandchild is a noted member");
    assert(!processExists(leader), "the wrapper's zombie was reaped");
    // /resume: the saved members keep it listed once its leader is gone.
    auto c = b.freshSession();
    c.peek = 10.msecs;
    c.grace = 300.msecs;
    alive = c.adopt(b.toJSON());
    assert(alive.length == 1 && c.items[0].state == ProcState.running, alive.to!string);
    assert(processExists(grandchild));
    auto s = c.stop(1, "TERM", "user");
    assert(s.canFind("Stopped process 1"), s);
    // The reparented grandchild is reaped by init or a subreaper, not by us:
    // on a host that reaps orphans slowly a dead one lingers as a zombie.
    static bool gone(int pid)
    {
        import nano.safeio : processIsZombie;
        return !processExists(pid) || processIsZombie(pid);
    }
    foreach (_; 0 .. 200)
    {
        if (gone(grandchild)) break;
        sleepFor(5.msecs);
    }
    assert(gone(grandchild), "stop signalled the surviving grandchild");
}

// Issue #634: a sandboxed, owner-watched process runs the sandbox helper
// through the watchdog's bash, where /proc/self/exe is bash. The command must
// run confined, the group must stop when the owner dies, and both must still
// hold after the binary on disk has been replaced (an upgrade, issue 390).
version (linux) unittest
{
    import std.file : copy, rename, exists, getAttributes, setAttributes, thisExePath;
    import std.process : spawnProcess, wait, escapeShellFileName;
    import nano.safeio : killPid;
    import nano.sandbox : SandboxMode, skipUnderTempRoot, skipInsideOsSandbox, outsideDir;
    import nano.landlock : check;
    if (skipUnderTempRoot("sandboxed process test") || skipInsideOsSandbox("sandboxed process test")) return;
    // Probe with the same network setting the test runs with (network allowed
    // needs only Landlock ABI 3; denying it needs ABI 4).
    if (check(true) !is null) return; // no usable Landlock: start() fails closed anyway

    void runOnce(string tag)
    {
        auto dir = tmpDir("sbx-" ~ tag);
        scope (exit) rmDir(dir);
        auto ws = outsideDir(), other = outsideDir();
        scope (exit) { rmDir(ws); rmDir(other); }
        auto ownerPid = spawnProcess(["sleep", "30"]);
        auto t = table(dir);
        t.sandbox.mode = SandboxMode.workspace;
        t.sandbox.toolCaches = false;
        t.sandbox.network = true;
        t.owner = ownerPid.processID;
        t.ownerPoll = 50.msecs;
        t.ownerKillGrace = 200.msecs;
        auto cmd = format(`echo ran; echo x > %s; echo rc=$?; sleep 30`, escapeShellFileName(other ~ "/f"));
        JSONValue req = ["action": "start", "command": cmd, "name": "sbx"];
        auto out_ = t.execute(req, ws);
        assert(!out_.canFind("invalid option"), out_);
        immutable pid = t.items[0].pid;
        string tl;
        foreach (_; 0 .. 200)
        {
            tl = t.execute(parseJSON(`{"action":"tail","id":1}`), ws);
            if (tl.canFind("rc=")) break;
            sleepFor(10.msecs);
        }
        assert(tl.canFind("ran") && tl.canFind("rc=") && !tl.canFind("rc=0"), tag ~ ": " ~ tl);
        assert(!exists(other ~ "/f"), tag ~ ": a write outside the roots went through");
        killPid(ownerPid.processID, 9);
        bool gone;
        foreach (_; 0 .. 150)
        {
            if (!groupHasLive(pid)) { gone = true; break; }
            sleepFor(10.msecs);
        }
        wait(ownerPid);
        if (!gone) killPid(-pid, 9);
        t.endSession();
        assert(gone, tag ~ ": the group outlived its owner");
    }

    runOnce("before");
    // Replace the binary on disk like an upgrade: a new file at the path and
    // the running image moved away. The image is not unlinked, and is moved
    // back afterwards: the test runner is shared, and other modules' tests
    // resolve thisExePath, which a deleted image would break.
    auto exe = thisExePath;
    copy(exe, exe ~ ".new");
    setAttributes(exe ~ ".new", getAttributes(exe));
    rename(exe, exe ~ ".old");
    rename(exe ~ ".new", exe);
    scope (exit) rename(exe ~ ".old", exe);
    runOnce("after");
}
