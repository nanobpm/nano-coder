/// The `bash` tool: run a command with `bash -c` in its own process group,
/// with a timeout and head/tail output truncation.
module nano.tools.bash;

@safe:

import nano.arith : saturatingSub, toSize;
import std.algorithm : map;
import std.array : array;
import nano.clock : monoNow, sleepFor, stdTimeNow;

import nano.safeio : commandChildSetup, killPid, readBytes;

import std.json;
import std.format : format;
import std.process;
import std.file : readText, remove, exists, tempDir;
import std.path : buildPath;
import std.stdio : File;
import core.time : seconds, msecs, Duration;
import nano.tools;
import nano.control : cancelRequested;
import nano.llm : ToolDefinition;
import nano.sandbox : SandboxConfig, looksDenied, nugetConfigSetup, sandboxCacheEnv;
import nano.config : defaultBashHeartbeatSecsValue;

enum long defaultTimeoutSecs = 600;

/// The default heartbeat interval: a "still running" note goes to the
/// supervisor-visible stream this often while a command runs. It must stay
/// below common idle-kill windows (the c8ctl-nano worker kills a run after
/// 300 s of silence), so a healthy long command never looks dead. The value
/// lives in `nano.config` (`defaultBashHeartbeatSecsValue`), beside the
/// idle-kill budget it is checked against.
enum long defaultHeartbeatSecs = defaultBashHeartbeatSecsValue;

/// Where a heartbeat line goes: the supervising process's output stream, set
/// by the front-end (the CLI's console, the ACP server's `session/update`).
/// It is NEVER the tool result or the model's context — a heartbeat costs no
/// tokens. Null (the default) means no heartbeat, so embedded uses and unit
/// tests are silent unless they wire a sink.
void delegate(string) @safe heartbeatSink;

/// How often `run` emits a heartbeat. Configurable (`bash_heartbeat_secs` /
/// `NANO_CODER_BASH_HEARTBEAT_SECS`, resolved by
/// `nano.config.bashHeartbeatIntervalSecs`); must stay below the idle-kill
/// window.
Duration heartbeatInterval = defaultHeartbeatSecs.seconds;

/// How often a foreground command's tree RSS is sampled for
/// `memorySample` (issue #601); none disables sampling. Set from
/// `bash_memory_sample_ms` (`nano.memsample.memorySampleIntervalMs`).
imported!"nano.option".Option!long memorySampleMs = imported!"nano.option".some(500L);

/// The heartbeat line for `elapsed` running `command`: a head of the command
/// so the supervisor can tell which call is alive.
string heartbeatText(string command, Duration elapsed)
{
    import std.array : array;
    import std.conv : to;
    import std.regex : regex, replaceAll;
    import std.string : strip;
    import std.utf : byDchar;
    auto total = elapsed.total!"seconds";
    // Decode (invalid bytes become U+FFFD) and cut by code points, never by
    // bytes, so the line stays valid UTF-8; collapse whitespace so a
    // multi-line command stays on one heartbeat line.
    auto chars = command.byDchar.array.to!string
        .replaceAll(regex(`\s+`), " ").strip.to!dstring;
    auto head = chars.length > 60 ? (chars[0 .. 60] ~ "…"d).to!string : chars.to!string;
    return format("… still running (%sm%02ss, %s)", total / 60, total % 60, head);
}

/// What the permission guard (`permissions.builtin_rules`) refuses on every
/// call because it can't be inspected, said up front so a session doesn't
/// spend a turn learning each rule from its block message (issue #670). Sent
/// on every request: keep it short.
enum string inspectableNote = " Every command must be inspectable before it runs: write program paths literally "
    ~ "(not `$VAR args`), and don't pipe or redirect a script into bash/sh; use `bash -c '…'` or run a script file "
    ~ "in the workspace.";

/// The bash tool's definition. `guarded` (the permission guard is on) adds
/// `inspectableNote`. `secretsNote` (from
/// `nano.named_secrets.discoveryNote`) lists the declared secrets' names, so
/// the agent knows what it may ask for; the `secrets` argument is offered
/// only when there are some (issue #491).
ToolDefinition definition(long defaultTimeout = defaultTimeoutSecs, string secretsNote = null,
    bool guarded = true) pure
{
    auto secretsArg = secretsNote.length
        ? `,
                "secrets": { "type": "array", "items": { "type": "string" }, "description": "Names of declared secrets to export to this command only, as SECRET_<NAME> environment variables (use \"$SECRET_<NAME>\"; never print it)" }`
        : "";
    return ToolDefinition("bash",
        "Run a shell command with `bash -c` and return its stdout, stderr and exit code. "
        ~ "Long output is truncated to its head and tail; the complete output is saved to a file whose path is included."
        ~ (guarded ? inspectableNote : "")
        ~ secretsNote,
        parseJSON(format(`{
            "type": "object",
            "properties": {
                "command": { "type": "string", "description": "Command to run" },
                "timeout_seconds": { "type": "integer", "description": "Kill the command after this many seconds (default %s)" },
                "max_output_length": { "type": "integer", "description": "Maximum characters of stdout and of stderr to return (default %s, max %s)" }%s
            },
            "required": ["command"]
        }`, defaultTimeout, defaultMaxOutput, maxOutputLimit, secretsArg)));
}

struct BashResult
{
    string stdout_;
    string stderr_;
    int exitCode;
    bool timedOut;
    bool cancelled;
}

// A bash tool is a serial barrier. Only its handler publishes to this thread's
// slot, never a hook, background process or parallel read.
struct BashUsage
{
    imported!"nano.safeio".ChildUsage child;
    long wallUs;
    /// Time-integrated tree RSS; absent when sampling is off, unsupported
    /// or the command ended before a usable interval.
    imported!"nano.option".Option!(imported!"nano.memsample".MemorySample) memory;
}
private BashUsage lastUsage;
BashUsage takeBashUsage()
{
    auto result = lastUsage;
    lastUsage = BashUsage.init;
    return result;
}

private struct RunStatus
{
    BashUsage usage;
    int exitCode;
    bool timedOut;
    bool cancelled;
}

/// Whether a spawn error means our executable was replaced (an upgrade): the
/// only failure that is permanent for this session.
bool isUpgradeFailure(string msg) pure nothrow
{
    import std.algorithm : canFind;
    return msg.canFind(" (deleted)");
}

/// The Linux sandbox helper's path (mirrors `nano.landlock.helperExe`, which
/// only exists on Linux).
private enum helperExe = "/proc/self/exe";

/// Whether a spawn error is a failed launch of the Linux sandbox helper
/// (`/proc/self/exe`): every sandboxed command would fail the same way, so it
/// is permanent for this session. A bad working directory is not: it depends
/// on the call, so it stays recoverable.
bool isHelperFailure(string msg) pure nothrow
{
    import std.algorithm : canFind;
    import std.uni : toLower;
    import std.exception : assumeWontThrow;
    auto lower = assumeWontThrow(msg.toLower);
    // Call-specific failures (bad cwd, oversized argv/env) are recoverable:
    // a different call can still start the helper.
    if (lower.canFind("working directory") || lower.canFind("argument list too long")) return false;
    return msg.canFind(helperExe);
}

/// The message for a command that could not be started: an executable whose
/// path ends in " (deleted)" was replaced under this session (an upgrade), so
/// say to restart instead of surfacing the raw exec error.
string spawnFailure(string msg) pure
{
    if (isHelperFailure(msg) && !isUpgradeFailure(msg))
        return "the bash tool's sandbox helper (" ~ helperExe ~ ") could not start; "
            ~ "restart nano-coder (" ~ msg ~ ")";
    if (isUpgradeFailure(msg))
        return "nano-coder was upgraded under this session, so the bash tool can't start its helper; "
            ~ "restart nano-coder (" ~ msg ~ ")";
    return "could not start the command: " ~ msg;
}

unittest
{
    import std.algorithm : canFind, startsWith;
    assert(spawnFailure("Failed to execute '/usr/bin/nano-coder (deleted)'").startsWith("nano-coder was upgraded"));
    assert(spawnFailure("Failed to execute 'bash'").startsWith("could not start the command"));
    assert(spawnFailure("Failed to execute '/proc/self/exe' (Permission denied)").canFind("sandbox helper"));
    assert(isHelperFailure("Failed to execute '/proc/self/exe' (Permission denied)"));
    assert(!isHelperFailure("Failed to set working directory '/nope' for '/proc/self/exe'"));
    assert(!isHelperFailure("Failed to execute 'bash'"));
    assert(!isHelperFailure("Failed to execute '/proc/self/exe' (Argument list too long)"));
}

/// The failure result a headless run records when its shell is gone: the
/// agent can't write AGENT_RESULT_FILE itself without one, so its work would
/// otherwise be reported as nothing at all.
string fatalResultJson(string msg)
{
    import std.json : JSONValue;
    return JSONValue(["status": "blocked", "summary": "bash tool unavailable: " ~ msg]).toString;
}

/// Write `fatalResultJson` to `$AGENT_RESULT_FILE` when it is set and the
/// agent hasn't written a result yet (never overwrite a real one).
void recordFatalResult(string msg)
{
    import std.stdio : File;
    auto path = environment.get("AGENT_RESULT_FILE");
    if (!path.length) return;
    import std.exception : collectException;
    // "wx" opens with O_CREAT | O_EXCL: creation fails if a result already
    // exists, so a result written concurrently is never overwritten. Best
    // effort: the ToolError still reports the failure if this can't write
    // (including the exists case, which is the intended skip).
    collectException({ auto f = File(path, "wx"); f.write(fatalResultJson(msg)); }());
}

/// The ToolError message for a failed spawn. Only the permanent upgrade case
/// records a fatal result; an ordinary failure (bad cwd, missing bash) is
/// recoverable, so AGENT_RESULT_FILE is left for the agent.
string handleSpawnFailure(string raw)
{
    auto msg = spawnFailure(raw);
    if (isUpgradeFailure(raw) || isHelperFailure(raw)) recordFatalResult(msg);
    return msg;
}

unittest
{
    import std.file : exists, remove, tempDir;
    import std.path : buildPath;
    import std.conv : to;
    import std.process : thisProcessID;
    auto path = buildPath(tempDir, "nano-spawnfail-" ~ thisProcessID.to!string ~ ".json");
    auto old = environment.get("AGENT_RESULT_FILE");
    environment["AGENT_RESULT_FILE"] = path;
    scope (exit)
    {
        if (old is null) environment.remove("AGENT_RESULT_FILE");
        else environment["AGENT_RESULT_FILE"] = old;
        if (path.exists) remove(path);
    }
    handleSpawnFailure("Failed to execute 'bash'");
    assert(!path.exists);
    handleSpawnFailure("Failed to set working directory '/nope' for '/proc/self/exe'");
    assert(!path.exists);
    handleSpawnFailure("Failed to execute '/usr/bin/nano-coder (deleted)'");
    assert(path.exists);
    remove(path);
    handleSpawnFailure("Failed to execute '/proc/self/exe' (Argument list too long)");
    assert(!path.exists);
    handleSpawnFailure("Failed to execute '/proc/self/exe' (Permission denied)");
    assert(path.exists);
    // An existing (real) result is never overwritten.
    import std.file : readText, fwrite = write;
    fwrite(path, "real");
    handleSpawnFailure("Failed to execute '/proc/self/exe' (Permission denied)");
    assert(readText(path) == "real");
}

unittest
{
    import std.json : parseJSON;
    auto j = parseJSON(fatalResultJson("restart nano-coder"));
    assert(j["status"].str == "blocked");
    assert(j["summary"].str == "bash tool unavailable: restart nano-coder");
}

/// Create `path` empty and owner-only (0600), exclusively and without
/// following a symlink, so the raw (unmasked) output written to it is never
/// readable by another local user, even under a 022 umask in a shared /tmp.
private void createPrivate(string path)
{
    import core.sys.posix.fcntl : O_WRONLY, O_CREAT, O_EXCL, O_NOFOLLOW;
    import core.sys.posix.unistd : close;
    import std.conv : octal;
    import nano.safeio : openPath;
    immutable fd = openPath(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, octal!600);
    if (fd < 0) throw new ToolError("cannot create output file " ~ path);
    close(fd);
}

unittest
{
    import std.file : getAttributes, exists, remove, tempDir;
    import std.path : buildPath;
    import std.conv : octal;
    auto p = buildPath(tempDir, "nano-coder-createprivate-test");
    if (p.exists) remove(p);
    scope (exit) if (p.exists) remove(p);
    createPrivate(p);
    assert((getAttributes(p) & octal!777) == octal!600);
    bool threw;
    try createPrivate(p); catch (ToolError) threw = true;
    assert(threw, "an existing path is refused");
}

private RunStatus runToFiles(string command, Duration timeout, string outPath, string errPath,
    string cwd = null, const SandboxConfig sandbox = SandboxConfig.init, const string[string] extraEnv = null,
    const string[] stripEnv = null, string agentId = null)
{
    createPrivate(outPath);
    createPrivate(errPath);
    auto outF = File(outPath, "w"), errF = File(errPath, "w"), inF = File("/dev/null", "r");
    Config cfg;
    cfg.preExecFunction = &commandChildSetup;
    // The sandbox fails closed: ToolError when it can't be applied.
    string[] argv = ["bash", "-c", command];
    string[string] env;
    if (sandbox.active)
    {
        // Toolchain caches go to a writable per-run dir, not `$HOME` (#434).
        env = sandboxCacheEnv();
        auto setup = nugetConfigSetup(env, imported!"nano.paths".homeDir(), stripEnv);
        // Through the egress proxy when `allow_hosts` is set (issue #334).
        foreach (k, v; sandbox.egressEnv()) env[k] = v;
        import std.file : getcwd;
        try argv = sandbox.command("bash", command, cwd.length ? cwd : getcwd(), null, setup);
        catch (Exception e) throw new ToolError(e.msg);
    }
    // Which session is calling (issue #660); a label, never a credential.
    imported!"nano.agentid".addAgentIdEnv(env, agentId);
    // Declared secrets go to this command's environment only (issue #491).
    foreach (k, v; extraEnv) env[k] = v;
    // The variables of `env` sources are not inherited: a command sees such
    // a value only as SECRET_<NAME>, after its `allow` check.
    if (stripEnv.length)
    {
        import std.process : environment;
        auto full = environment.toAA;
        foreach (string k; stripEnv) full.remove(k);
        foreach (k, v; env) full[k] = v;
        env = full;
        cfg.flags |= Config.Flags.newEnv;
    }
    Pid pid;
    try pid = spawnProcess(argv, inF, outF, errF, env, cfg, cwd);
    catch (ProcessException e)
    {
        throw new ToolError(handleSpawnFailure(e.msg));
    }
    // The command leads a session of its own: track it at once (before
    // anything else can run) so a signal to nano-coder kills it too, and
    // sweep the session when it ends so no descendant (even one in another
    // process group) outlives the call.
    import nano.procreap : track, untrack, sweepSession;
    immutable sid = pid.processID;
    track(sid);
    outF.close();
    errF.close();
    // Sweep only while the leader is still unreaped: once `wait` reaps it,
    // its pid (= sid) can be reused by an unrelated session leader.
    import nano.safeio : exitedUnreaped;
    bool reaped;
    void sweepThenReap(bool alreadySwept = false)
    {
        if (!alreadySwept) sweepSession(sid);
        untrack(sid);
        reaped = true;
    }
    scope (exit)
    {
        if (!reaped)
        {
            killPid(-sid, 9);
            sweepThenReap();
            wait(pid);
        }
    }
    RunStatus r;
    auto started = monoNow;
    import nano.memsample : MemoryIntegrator, RssSample;
    // Sampling reads only the session's members' resident sizes; the
    // integrator keeps a few numbers, never the samples.
    import nano.option : orElse;
    immutable sampleMs = memorySampleMs.orElse(0L);
    auto memory = MemoryIntegrator(sampleMs);
    // The host scan runs on its own thread, so a slow one never blocks the
    // exit, deadline and cancel checks below: those keep their outcomes,
    // and a sample still in flight when the command ends is dropped.
    import nano.safeio : spawn, Chan, Join;
    import core.atomic : atomicStore;
    auto samples = Chan!RssSample.make;
    auto stopSampler = new shared(bool);
    auto droppedSamples = new shared(long);
    Join!void sampler;
    immutable sampling = sampleMs > 0;
    int sidArg = sid;
    long msArg = sampleMs;
    // The sampler's first scan is due `firstSampleAfter` in, so it starts
    // only then: a command that ends sooner (most do) pays no thread spawn
    // and join, which cost a few ms per command (issue #604).
    immutable firstSampleAfter = (sampleMs < 50 ? sampleMs : 50).msecs;
    bool samplerStarted;
    void startSampler()
    {
        if (!sampling || samplerStarted || monoNow - started < firstSampleAfter) return;
        // Flag it only once spawn returns: if spawn throws, the exit guard
        // must not touch the default (thread-less) handle.
        sampler = spawn(&sampleTree, sidArg, msArg, started, rssScanner, samples, stopSampler, droppedSamples);
        samplerStarted = true;
    }
    void drain()
    {
        RssSample s;
        while (samples.tryTake(s)) memory.add(s);
    }
    // Stop the sampler before the reap (its pid is then free for reuse);
    // only samples it delivered before the stop are integrated. The stop
    // flag is raised and the session swept first, so an in-flight scan
    // never delays killing descendants; the leader stays unreaped (its
    // sid can't be reused) until the join returns.
    void stopSampling()
    {
        if (!samplerStarted) return;
        atomicStore(*stopSampler, true);
        sweepSession(sid);
        sampler.join();
        drain();
    }
    scope (exit) if (samplerStarted && sampler.running) { atomicStore(*stopSampler, true); sampler.join(); }
    // This owns the only reap. Never wait on the Phobos Pid again after a
    // successful wait4. On failure leave ordinary wait/error handling intact.
    void finish(long endUs)
    {
        import nano.safeio : reapWithUsage;
        stopSampling();
        // The stop already swept the session (a sampling run): one host
        // enumeration per command, not two.
        sweepThenReap(samplerStarted);
        auto child = reapWithUsage(sid, true);
        r.exitCode = child.measured ? child.exitCode : wait(pid);
        r.usage = BashUsage(child, (monoNow - started).total!"usecs");
        if (samplerStarted) r.usage.memory = memory.finish(endUs);
    }
    auto deadline = started + timeout;
    // The next heartbeat is due one interval in; it stops the moment the loop
    // below breaks (the command finished, timed out or was cancelled).
    auto nextBeat = started + heartbeatInterval;
    // Poll fast at first (most commands finish in milliseconds), backing off
    // to 20 ms for long ones.
    auto poll = 1.msecs;
    // The outcome is decided here, never delayed by sampling: an exit seen
    // first wins, otherwise a cancel or the deadline kills the command.
    for (;;)
    {
        if (exitedUnreaped(sid))
        {
            finish((monoNow - started).total!"usecs");
            break;
        }
        bool cancelled = cancelRequested();
        if (cancelled || monoNow >= deadline)
        {
            import core.sys.posix.signal : SIGKILL;
            killPid(-sid, SIGKILL);
            finish((monoNow - started).total!"usecs");
            r.cancelled = cancelled;
            r.timedOut = !cancelled;
            break;
        }
        startSampler();
        drain();
        auto now = monoNow;
        if (heartbeatSink !is null && now >= nextBeat)
        {
            heartbeatSink(heartbeatText(command, now - started));
            nextBeat = now + heartbeatInterval;
        }
        sleepFor(poll);
        if (poll < 20.msecs) poll = poll * 2 > 20.msecs ? 20.msecs : poll * 2;
    }
    return r;
}

/// Reads a command tree's resident bytes (see `nano.safeio.sessionResidentBytes`);
/// a parameter so tests can stand in a slow scan.
alias RssScanner = long function(int sid, ref bool[int] seen, out bool complete) @safe;

/// The scanner the bash tool's sampler uses (tests replace it).
RssScanner rssScanner = &imported!"nano.safeio".sessionResidentBytes;

/// The memory sampler thread of one command (issue #601): scans the tree of
/// session `sid` every `sampleMs` and sends each reading to `outCh` until
/// `stop` is set (dropping the oldest unconsumed ones past a byte cap and
/// counting them in `droppedSamples`), timestamping samples from the command's start `started`. Off the lifecycle loop, so a slow scan can't delay the
/// command's exit, timeout or cancel; a reading finished after `stop` is
/// discarded.
void sampleTree(int sid, long sampleMs, imported!"core.time".MonoTime started, RssScanner scan,
    imported!"nano.safeio".Chan!(imported!"nano.memsample".RssSample) outCh, shared(bool)* stop,
    shared(long)* droppedSamples)
{
    import core.atomic : atomicLoad, atomicOp;
    import nano.memsample : RssSample, pushBounded;
    // `started` is the command's start, the origin `finish` also uses, so
    // a late-starting thread can't shift head or tail coverage.
    // The first sample waits a little: most commands finish in a few ms,
    // and one sample alone yields nothing, so they pay no enumeration.
    auto next = started + (sampleMs < 50 ? sampleMs : 50).msecs;
    // Members seen by earlier samples, so a reparented one isn't lost.
    bool[int] seen;
    immutable step = (sampleMs < 5 ? sampleMs : 5).msecs;
    while (!atomicLoad(*stop))
    {
        auto now = monoNow;
        if (now < next) { sleepFor(step); continue; }
        bool complete;
        immutable rss = scan(sid, seen, complete);
        immutable done = monoNow;
        if (atomicLoad(*stop)) break;
        // Bounded by bytes: a stalled consumer drops the oldest samples
        // (counted; the result turns partial) instead of growing the queue.
        immutable sample = stampSample((now - started).total!"usecs",
            (done - started).total!"usecs", sampleMs, rss, complete);
        size_t dropped;
        outCh.edit((ref RssSample[] q) {
            auto p = pushBounded(q, sample);
            q = p.queue;
            dropped = p.dropped;
        });
        if (dropped) atomicOp!"+="(*droppedSamples, dropped);
        // Schedule from after the read, so a slow enumeration widens the
        // cadence instead of sampling back to back.
        next = done + sampleMs.msecs;
    }
}

/// The sample for a scan that ran from `beforeUs` to `afterUs` (µs since the
/// command started), issue #603. A reading is credited to the scan's midpoint,
/// not to when it began, so a slow scan doesn't place it up to a scan's
/// length too early; and a scan longer than the sample interval `sampleMs`
/// marks the sample partial, since the tree changed while it was read.
imported!"nano.memsample".RssSample stampSample(long beforeUs, long afterUs, long sampleMs, long rss,
    bool complete) pure nothrow @nogc
{
    import nano.memsample : RssSample;
    immutable took = saturatingSub(afterUs, beforeUs);
    immutable slow = took > (sampleMs > 0 ? sampleMs : 0) * 1000;
    return RssSample(beforeUs + took / 2, rss, complete && !slow);
}

// Issue #603: samples are stamped at the scan's midpoint and a scan longer
// than the interval makes the integrated result partial.
unittest
{
    import nano.memsample : MemoryIntegrator;
    import nano.option : unwrap;
    auto fast = stampSample(10_000, 12_000, 10, 4096, true);
    assert(fast.atUs == 11_000 && fast.complete);
    assert(!stampSample(10_000, 12_000, 10, 4096, false).complete);
    assert(stampSample(5, 3, 10, 1, true).atUs == 5);
    // A slow scanner: each scan takes 15 ms against a 10 ms interval.
    auto slowM = MemoryIntegrator(10);
    long t = 10_000;
    foreach (i; 0 .. 4)
    {
        slowM.add(stampSample(t, t + 15_000, 10, 1 << 20, true));
        t += 15_000 + 5_000;
    }
    auto sm = slowM.finish(t).unwrap("four samples cover three intervals");
    assert(sm.partial && sm.sampleCount == 4);
    // The same cadence with quick scans stays complete.
    auto quick = MemoryIntegrator(10);
    t = 10_000;
    foreach (i; 0 .. 4)
    {
        quick.add(stampSample(t, t + 1_000, 10, 1 << 20, true));
        t += 1_000 + 10_000;
    }
    assert(!quick.finish(t).unwrap("four samples cover three intervals").partial);
}

private string tempStem()
{
    import std.process : thisProcessID;
    static size_t n;
    return buildPath(tempDir, format("nano-coder-bash-%s-%s-%s", thisProcessID, stdTimeNow, ++n));
}

BashResult run(string command, Duration timeout, string cwd = null, const SandboxConfig sandbox = SandboxConfig.init)
{
    auto stem = tempStem();
    auto outPath = stem ~ ".out", errPath = stem ~ ".err";
    scope (exit)
    {
        if (outPath.exists) remove(outPath);
        if (errPath.exists) remove(errPath);
    }
    auto st = runToFiles(command, timeout, outPath, errPath, cwd, sandbox);
    BashResult r;
    r.exitCode = st.exitCode;
    r.timedOut = st.timedOut;
    r.cancelled = st.cancelled;
    r.stdout_ = lossyUtf8(readBytes(outPath));
    r.stderr_ = lossyUtf8(readBytes(errPath));
    return r;
}

/// What the bash tool needs to pass declared secrets to a command (issue #491).
struct SecretUse
{
    /// The `[secrets.<name>]` tables of the config.
    const(imported!"nano.named_secrets".SecretSpec)[] specs;
    /// Told each resolved secret before the command runs, so the masker
    /// knows its value. Returns an error message (the secret is then not
    /// exported) or null. It must never log or show the value.
    string delegate(string name, string value) @safe onResolved;
    /// Told, once the command has started, which secrets it received and
    /// what the tool masked in its output itself (before cutting it).
    void delegate(const string[] names, const imported!"nano.secretmask".Redaction[] masked) @safe onUsed;
    /// The values the masker already holds (named with their masker
    /// prefix); the declared ones are masked in the output before it is cut
    /// too, so a later call that prints an earlier secret without asking
    /// for it can't have a cut leave a fragment the session masker misses.
    const(imported!"nano.secretmask".KnownSecret)[] delegate() @safe retained;
    /// `[secrets] fragments`: the merged pass also masks each half of a
    /// long value, as the session masker would, so a shorter overlapping
    /// value can't mask part of a half first and leave the rest exposed.
    bool fragments;
    /// Told the unmodified output before the tool rewrites known values in
    /// it, in bounded chunks, so the masker learns the full credentials it
    /// shows; the rewrite would leave only markers to learn from. Returns
    /// the credentials it detected, which this call masks whether or not
    /// the session had room to keep them.
    string[] delegate(string text) @safe learnFrom;
    /// `[secrets] allow`: values never masked. The per-line forms of a
    /// multiline value skip an allowed line, as the session masker does.
    const(string)[] allow;
}

/// The names in a call's `secrets` argument.
private string[] secretNames(JSONValue args)
{
    auto v = "secrets" in args;
    if (v is null || v.type == JSONType.null_) return null;
    if (v.type != JSONType.array) throw new ToolError(`bash argument "secrets" must be an array of secret names`);
    string[] r;
    foreach (e; v.arrayNoRef)
    {
        if (e.type != JSONType.string) throw new ToolError(`bash argument "secrets" must be an array of secret names`);
        r ~= e.str;
    }
    return r;
}

/// A secret resolved for one command: its name and value.
private struct Resolved
{
    string name;
    string value;
}

/// Resolve the secrets a call names. Each is registered with the masker
/// as soon as it resolves; a cancel stops before the next one.
private Resolved[] resolveSecrets(JSONValue args, string command, const ref SecretUse secrets)
{
    import nano.named_secrets : resolve, select;
    import nano.control : cancelRequested;
    Resolved[] r;
    auto names = secretNames(args);
    if (!names.length) return r;
    import nano.result : orThrow;
    auto picked = select(secrets.specs, names, command).orThrow!(e => new ToolError(e));
    foreach (ref s; picked)
    {
        if (cancelRequested()) throw new ToolError("the turn was cancelled while resolving secrets");
        auto value = resolve(s).orThrow!(e => new ToolError(e));
        if (secrets.onResolved !is null)
            if (auto why = secrets.onResolved(s.name, value)) throw new ToolError(why);
        r ~= Resolved(s.name, value);
    }
    return r;
}

/// Replace every copy of a resolved value in the file at `path` by a
/// marker, streaming with an overlap of the longest value so a copy that
/// spans two chunks is caught and memory stays bounded. Overlapping copies
/// (one value a prefix of, or overlapping, another) are merged into one
/// marker, whatever order the values were requested in, so no fragment of
/// either is left. Run before the output is cut, so a cut can't leave part
/// of a value unmasked. Returns one record per secret, with its count.
private imported!"nano.secretmask".Redaction[] maskFile(string path, const Resolved[] resolved)
{
    import nano.named_secrets : declaredPrefix;
    import nano.secretmask : KnownSecret;
    return maskFile(path, resolved.map!(x => KnownSecret(declaredPrefix ~ x.name, x.value)).array);
}

/// Most bytes of detected credentials one call masks itself: past this the
/// output is withheld rather than shown partly protected (issue #491).
enum size_t maxCallDetectedBytes = 1024 * 1024;

/// Pass `path` to `learn` in chunks of at most `chunkBytes`, each
/// overlapping the previous by `overlapBytes` so a value split by a chunk
/// edge is still seen whole: memory stays bounded however long the output.
/// A detected value that reaches into the overlap may be cut by the edge,
/// so the next window starts `keyContext` bytes before it instead, so its
/// key and whole value are seen again (fail closed: a value longer than a
/// chunk can't be seen whole, and the output is withheld). Returns the
/// distinct values detected, at most `maxCallDetectedBytes` of them.
private string[] learnFromFile(string path, scope string[] delegate(string) @safe learn,
    size_t chunkBytes = 1024 * 1024, size_t overlapBytes = 8 * 1024, size_t keyContext = 256)
{
    import std.algorithm : canFind, min;
    import std.file : exists;
    import std.stdio : File;
    import std.string : lastIndexOf, representation;
    string[] found;
    size_t foundBytes;
    if (!path.exists) return found;
    auto f = File(path, "rb");
    auto buf = new char[chunkBytes];
    char[] carry;
    for (;;)
    {
        if (cancelRequested()) throw new ToolError("the turn was cancelled while scanning the output for secrets");
        auto got = f.rawRead(buf);
        if (!got.length) break;
        auto window = carry ~ got;
        // Raw bytes may be binary or end mid code point: decode lossily so
        // the masker never sees invalid UTF-8. A code point cut at the edge
        // is seen whole in the next window, which overlaps this one.
        auto text = imported!"nano.tools".lossyUtf8(window.representation);
        auto start = saturatingSub(window.length, overlapBytes);
        foreach (v; learn(text))
        {
            if (!found.canFind(v))
            {
                foundBytes += v.length;
                if (foundBytes > maxCallDetectedBytes)
                    throw new ToolError("the output shows more credentials than can be masked; it was withheld");
                found ~= v;
            }
            // Where the value sits in the raw window (the lossy text can
            // differ in length); a value not found raw is left to the overlap.
            auto at = window.lastIndexOf(v);
            if (at >= 0 && at + v.length > start)
                start = min(start, saturatingSub(at, keyContext));
        }
        if (got.length < buf.length) break;
        if (window.length - start > chunkBytes)
            throw new ToolError("the output has a credential too long to scan whole; it was withheld");
        carry = window[start .. $].dup;
    }
    return found;
}

/// The setuid hint (#492) for a refused program named near the start or end
/// of the raw stdout or stderr file, or "" if none. Reads at most
/// `setuidScanBytes` from each end of each file, so a huge output stays bounded.
private string setuidNoteFor(string outPath, string errPath)
{
    import nano.sandbox : setuidBlockedPath, setuidHint, isSetuidProgram, setuidScanBytes;
    foreach (path; [errPath, outPath])
    {
        auto chunk = headTail(path, setuidScanBytes);
        if (auto p = setuidBlockedPath(chunk, (string q) => isSetuidProgram(q)))
            return setuidHint(p);
    }
    return "";
}

/// Up to `n` bytes from the start of `path` and up to `n` from its end
/// (joined by a newline when the file is longer than `2 * n`), or "".
private string headTail(string path, size_t n)
{
    import std.file : exists, getSize;
    import std.stdio : File;
    if (!path.exists) return "";
    auto size = getSize(path);
    auto f = File(path, "rb");
    auto readAt(ulong off, size_t len)
    {
        auto buf = new char[len];
        f.seek(off);
        return f.rawRead(buf).idup;
    }
    import std.conv : to;
    if (size <= 2 * n) return readAt(0, size.to!size_t);
    return readAt(0, n) ~ "\n" ~ readAt(size - n, n);
}

/// `text` masked exactly as `maskFile` masks a file, using a temporary file
/// next to `stem` that it removes again. The file is created exclusively
/// under an unpredictable name: its directory is writable by the sandboxed
/// command, so a planted symlink must not redirect this unsandboxed write.
private string maskText(string stem, string text,
    const(imported!"nano.secretmask".KnownSecret)[] values)
{
    import std.file : exists, readText, remove;
    import std.path : baseName, dirName;
    string scratch;
    {
        auto f = imported!"nano.safeio".createScratch(stem.dirName, stem.baseName ~ ".hint", scratch);
        scope (exit) f.close();
        f.rawWrite(text);
    }
    scope (exit) if (scratch.exists) remove(scratch);
    maskFile(scratch, values);
    return readText(scratch);
}

unittest // #492: the setuid scan reads both ends of a raw file; its hint is masked like the output
{
    import std.file : remove, write;
    import std.string : indexOf;
    import nano.secretmask : KnownSecret;
    auto stem = tempStem();
    auto p = stem ~ ".ht";
    scope (exit) remove(p);
    write(p, "abc");
    assert(headTail(p, 4) == "abc");
    write(p, "0123456789");
    assert(headTail(p, 2) == "01\n89");
    assert(headTail(stem ~ ".missing", 4) == "");
    auto m = maskText(stem, "see /opt/sekritvalue1/ps", [KnownSecret("declared:k", "sekritvalue1")]);
    assert(m == "see /opt/[redacted:declared:k]/ps", m);
}

version (OSX) unittest // #532: end to end on a real Mac, a sandboxed `ps` gets the setuid hint, `id` doesn't
{
    import std.string : indexOf;
    import nano.sandbox : SandboxMode, setuidHint;
    import nano.safeio : processIsSandboxed, stdErr;
    // A nested sandbox-exec can't apply; CI's macOS runners run this unsandboxed.
    if (processIsSandboxed())
    {
        stdErr.writeln("note: skipped the setuid hint test: this process already runs inside an OS sandbox, which can't nest");
        return;
    }
    SandboxConfig c = { mode: SandboxMode.workspace, toolCaches: false };
    // If /bin/ps starts running here, macOS lifted the limit: update
    // docs/permissions-sandbox.md#macos-limits and drop the hint.
    auto text = execute(parseJSON(`{"command":"/bin/ps -o comm= -p $$"}`), defaultTimeoutSecs, c);
    assert(text.indexOf("Exit code: ") > 0, text);
    assert(text.indexOf("\n\n" ~ setuidHint("/bin/ps")) > 0, text);
    auto ok = execute(parseJSON(`{"command":"/usr/bin/id -u"}`), defaultTimeoutSecs, c);
    assert(ok.indexOf("Exit code") < 0 && ok.indexOf("setuid") < 0, ok);
    // A non-setuid failure gets no hint.
    auto plain = execute(parseJSON(`{"command":"/bin/ls /nonexistent-532"}`), defaultTimeoutSecs, c);
    assert(plain.indexOf("Exit code: ") > 0 && plain.indexOf("setuid") < 0, plain);
}

/// The same, for values already labelled with their masker name (e.g.
/// `declared:gw`, `env:TOKEN`, `provider:openai`): every value the masker
/// knows is merged in one pass, so a declared value that is a prefix of a
/// provider or env credential can't leave that credential's suffix behind.
private imported!"nano.secretmask".Redaction[] maskFile(string path,
    const(imported!"nano.secretmask".KnownSecret)[] values)
{
    import std.algorithm : maxElement;
    import std.array : Appender;
    import std.file : exists, rename;
    import std.stdio : File;
    import std.string : representation;
    import nano.secretmask : Redaction;
    Redaction[] rs;
    if (!values.length || !path.exists) return rs;
    auto counts = new size_t[values.length];
    // A boundary prefix (below) is only known once the bytes after it, up
    // to a whole truncation marker, are read: keep that many as well.
    enum truncMarker = " [line truncated]";
    immutable keep = values.map!(v => v.value.length).maxElement - 1 + truncMarker.length;
    enum chunkBytes = 64 * 1024;
    // The scratch file sits in a directory the sandboxed command can write
    // to, so it is made exclusively under an unpredictable name: a planted
    // symlink can't redirect this unsandboxed write.
    import std.path : baseName, dirName;
    string tmp;
    auto inF = File(path, "rb");
    auto outF = imported!"nano.safeio".createScratch(path.dirName, path.baseName ~ ".masked", tmp);
    ubyte[] pending;
    auto chunk = new ubyte[chunkBytes];
    // Index the values by first byte, longest first, so a byte no value
    // starts with costs one lookup however many values there are, and the
    // first match found is the longest.
    size_t[][256] byFirst;
    foreach (i, ref v; values)
        if (v.value.length) byFirst[v.value.representation[0]] ~= i;
    foreach (ref bucket; byFirst)
    {
        import std.algorithm : sort;
        bucket.sort!((a, b) => values[a].value.length > values[b].value.length);
    }
    // The end of the longest value matching at `at`, and its index; 0 if none.
    // `eof`: `pending` ends at the end of the output, a truncation
    // boundary like a line-truncation marker; an intermediate chunk edge
    // never counts as one.
    bool atEof;
    size_t matchEnd(size_t at, out size_t which)
    {
        import nano.secretmask : extendedPrefix, minKnownLength, truncatedPrefixLength;
        size_t best;
        foreach (i; byFirst[pending[at]])
        {
            auto b = values[i].value.representation;
            if (pending.length - at >= b.length && pending[at .. at + b.length] == b)
            {
                if (at + b.length > best) { which = i; best = at + b.length; }
                break;
            }
            // A long value's truncated copy (a 256-byte or longer prefix)
            // is matched too, as the session masker does, so a shorter
            // value overlapping its start can't hide it from that masker.
            if (b.length > truncatedPrefixLength && pending.length - at >= truncatedPrefixLength
                && pending[at .. at + truncatedPrefixLength] == b[0 .. truncatedPrefixLength])
            {
                const n = extendedPrefix!ubyte(pending[at .. $], b);
                if (at + n > best) { which = i; best = at + n; }
            }
            // A prefix of minKnownLength or more cut off by the end of
            // the output or a truncation marker is masked too, as the
            // session masker does: a shorter value replaced first would
            // otherwise hide it from that masker.
            size_t n;
            while (n < b.length && at + n < pending.length && pending[at + n] == b[n]) ++n;
            size_t cut;
            if (atEof && at + n == pending.length) cut = n;
            if (n >= minKnownLength)
            {
                import std.algorithm : find;
                import std.algorithm.comparison : min;
                // The marker can't match `b` byte for byte past its own
                // first byte, so the first marker found ends the prefix.
                const win = pending[at + minKnownLength .. min(pending.length, at + n + truncMarker.length)];
                const rest = win.find(truncMarker.representation);
                if (rest.length) cut = cut > win.length - rest.length + minKnownLength ? cut : win.length - rest.length + minKnownLength;
            }
            if (cut >= minKnownLength && at + cut > best) { which = i; best = at + cut; }
        }
        return best;
    }
    // Leading bytes of `pending` already replaced by a marker, kept only so
    // a match starting inside them that runs on is still caught (after a
    // forced flush of a self-overlapping run); they are never written.
    size_t covered;
    // Mask `pending` and write what can no longer be part of a match (all
    // of it at EOF); a merged range still growing waits for more input,
    // unless the buffer is already large (a self-overlapping run).
    void flush(bool eof)
    {
        atEof = eof;
        Appender!(ubyte[]) o;
        size_t pos;
        immutable limit = eof ? pending.length : saturatingSub(pending.length, keep);
        while (pos < limit)
        {
            size_t which;
            auto end = matchEnd(pos, which);
            immutable continuation = pos < covered;
            if (continuation && end <= covered) { ++pos; continue; }
            if (!end) { o ~= pending[pos++]; continue; }
            // Merge every match starting inside the range.
            for (size_t q = pos + 1; q < end; ++q)
            {
                size_t w;
                auto e = matchEnd(q, w);
                if (e > end) end = e;
            }
            if (!eof && end + keep > pending.length && pending.length < 16 * chunkBytes) break;
            // A run continuing masked context already has its marker.
            if (!continuation)
            {
                o ~= ("[redacted:" ~ values[which].name ~ "]").representation;
                ++counts[which];
            }
            pos = end;
            if (end > covered) covered = end;
        }
        outF.rawWrite(o.data);
        // Right after a marker, keep up to `keep` of its masked bytes as
        // context; bytes already written can't be taken back, so never
        // keep those.
        immutable from = pos <= covered ? (pos < covered ? pos : saturatingSub(pos, keep)) : pos;
        covered = saturatingSub(covered, from);
        pending = pending[from .. $].dup;
    }
    scope (failure)
    {
        outF.close();
        if (tmp.exists) imported!"std.file".remove(tmp);
    }
    for (;;)
    {
        // Masking runs after the command ended, on output that may be
        // large: a cancel stops it rather than waiting it out. The output
        // is then not shown at all, so nothing unmasked escapes.
        if (cancelRequested()) throw new ToolError("the turn was cancelled while masking secrets in the output");
        auto got = inF.rawRead(chunk);
        if (!got.length) break;
        pending ~= got;
        flush(false);
    }
    flush(true);
    inF.close();
    outF.close();
    rename(tmp, path);
    foreach (i, n; counts)
        if (n) rs ~= Redaction("known_value", values[i].name, n);
    return rs;
}

/// The values bash masks in its output before the cut: the declared
/// values it resolved and every value the masker holds, each with its
/// base64 and URL-encoded forms under the same label, so the one merged
/// pass can't leave a suffix of a raw or encoded credential behind. With a
/// masker policy (`policed`), `retained` is what that policy masks
/// (`[secrets] mask` and `allow` already applied): a resolved value it
/// doesn't hold isn't masked either, as the session masker wouldn't.
private imported!"nano.secretmask".KnownSecret[] maskValues(const Resolved[] resolved,
    const(imported!"nano.secretmask".KnownSecret)[] retained, bool policed, bool fragments = false,
    const(string)[] allow = null)
{
    import std.algorithm : canFind;
    import std.base64 : Base64;
    import std.string : representation;
    import std.uri : encodeComponent;
    import nano.named_secrets : declaredPrefix;
    import nano.secretmask : KnownSecret, minFragmentSource, multilineForms;
    KnownSecret[] raw;
    foreach (ref x; resolved)
        if (x.value.length && (!policed || retained.canFind!(k => k.value == x.value)))
            raw ~= KnownSecret(declaredPrefix ~ x.name, x.value);
    foreach (ref k; retained)
        if (k.value.length && !raw.canFind!(x => x.value == k.value)) raw ~= k;
    KnownSecret[] r;
    void add(string name, string v)
    {
        if (v.length && !r.canFind!(x => x.value == v)) r ~= KnownSecret(name, v);
    }
    foreach (ref k; raw) add(k.name, k.value);
    foreach (ref k; raw)
    {
        add(k.name, Base64.encode(k.value.representation).idup);
        add(k.name, encodeComponent(k.value));
        if (fragments && k.value.length >= minFragmentSource)
        {
            const half = k.value.length / 2;
            add(k.name, k.value[0 .. half]);
            add(k.name, k.value[half .. $]);
        }
        // The same per-line forms the session masker uses: without them a
        // shorter value that overlaps one line of a multiline value would
        // mask only a prefix, and the later masker could no longer find
        // the whole line, leaving its rest shown.
        foreach (line; multilineForms(k.value, allow)) add(k.name, line);
    }
    return r;
}

/// Run one `bash` call. `agentId` names the calling session, as the
/// command's `NANO_AGENT_ID` (issue #660); asked per call, as it can change.
string execute(JSONValue args, long defaultTimeout = defaultTimeoutSecs, const SandboxConfig sandbox = SandboxConfig.init,
    const SecretUse secrets = SecretUse.init, scope string delegate() @safe agentId = null)
{
    if (args.type != JSONType.object) throw new ToolError("bash arguments must be a JSON object");
    auto command = requireString(args, "command", "bash");
    {
        import std.string : indexOf;
        auto nul = command.indexOf('\0');
        if (nul >= 0) throw new ToolError(format(`bash argument "command" contains a NUL byte at offset %s`, nul));
    }
    auto secs = optInt(args, "timeout_seconds", defaultTimeout);
    if (secs <= 0) throw new ToolError(`bash argument "timeout_seconds" must be positive`);
    auto limit = optInt(args, "max_output_length", defaultMaxOutput);
    if (limit <= 0 || limit > maxOutputLimit)
        throw new ToolError(format(`bash argument "max_output_length" must be between 1 and %s`, maxOutputLimit));
    auto resolved = resolveSecrets(args, command, secrets);
    string[string] extraEnv;
    {
        import nano.named_secrets : envName, envSourceVars;
        foreach (ref x; resolved) extraEnv[envName(x.name)] = x.value;
    }
    auto stem = tempStem();
    auto outPath = stem ~ ".out", errPath = stem ~ ".err";
    scope (exit)
    {
        if (outPath.exists) remove(outPath);
        if (errPath.exists) remove(errPath);
    }
    import nano.egress_proxy : denialMark, deniedSince, denialNote;
    // Hosts the egress proxy refuses while this command runs are reported
    // to the model with how to allow them (issue #334).
    immutable denialsBefore = sandbox.egressPort ? denialMark() : 0;
    auto r = runToFiles(command, secs.seconds, outPath, errPath, null, sandbox, extraEnv,
        imported!"nano.named_secrets".envSourceVars(secrets.specs), agentId is null ? null : agentId());
    lastUsage = r.usage;
    // The command ran: mask its output before cutting it, then record which
    // secrets it received (a failure to resolve or start records none).
    // Recorded on every way out, so a cancel during masking still counts
    // a command that did receive secrets.
    import nano.secretmask : KnownSecret, Redaction;
    Redaction[] masked;
    scope (exit)
        if (secrets.onUsed !is null && (resolved.length || masked.length))
            secrets.onUsed(resolved.map!(x => x.name).array, masked);
    auto toMask = maskValues(resolved, secrets.retained is null ? null : secrets.retained(), secrets.retained !is null, secrets.fragments, secrets.allow);
    // macOS refuses setuid exec under any Seatbelt profile (#492). Detect it
    // on the unmasked output: masking can rewrite the program path, and then
    // neither the pattern nor the setuid check would match it.
    string setuidNote;
    version (OSX) if (sandbox.active && !r.cancelled && !r.timedOut && r.exitCode != 0)
        setuidNote = setuidNoteFor(outPath, errPath);
    if (r.cancelled && toMask.length)
    {
        // The command was killed by the cancel, which is still set, so
        // masking would stop at once: drop its partial output instead, so
        // nothing unmasked is shown and the cancel message survives.
        import std.file : write;
        if (outPath.exists) write(outPath, "");
        if (errPath.exists) write(errPath, "");
    }
    else if (toMask.length)
    {
        if (secrets.learnFrom !is null)
        {
            // What learning detected is masked in this output whatever the
            // session kept (its budget may be full), so a known prefix of it
            // can't be rewritten alone and leave its suffix shown.
            KnownSecret[] detected;
            foreach (v; learnFromFile(outPath, secrets.learnFrom) ~ learnFromFile(errPath, secrets.learnFrom))
                detected ~= KnownSecret(imported!"nano.secretmask".learnedPrefix ~ "secret", v);
            // Learning may add a credential that extends a known value:
            // rebuild the list so the rewrite masks it whole.
            auto kept = secrets.retained is null ? null : secrets.retained();
            toMask = maskValues(resolved, kept ~ detected, secrets.retained !is null, secrets.fragments, secrets.allow);
        }
        masked = maskFile(outPath, toMask) ~ maskFile(errPath, toMask);
        // The hint quotes the path from the unmasked output: mask it the same way.
        if (setuidNote.length) setuidNote = maskText(stem, setuidNote, toMask);
    }
    // Stream-truncate stdout and stderr directly from their temp files so a
    // noisy command never loads its full output into GC memory (issue #307).
    bool checkDenied = sandbox.active && !r.cancelled && !r.timedOut && r.exitCode != 0;
    bool outDenied, errDenied;
    auto o = truncateFile(outPath, toSize(limit), "bash-stdout", outDenied, checkDenied);
    auto e = truncateFile(errPath, toSize(limit), "bash-stderr", errDenied, checkDenied && !outDenied);
    string text;
    if (o.length) text ~= o;
    if (e.length) text ~= (text.length && text[$ - 1] != '\n' ? "\n" : "") ~ "\nStderr:\n" ~ e;
    // Before the exit trailer (the setuid hint stays last) and masked like
    // the output, so hooks never see unmasked host text; none on a cancel.
    if (sandbox.egressPort && !r.cancelled)
        if (auto note = denialNote(deniedSince(denialsBefore)))
            text ~= (text.length ? "\n\n" : "") ~ (toMask.length ? maskText(stem, note, toMask) : note);
    if (r.cancelled) text ~= "\n\nError: the turn was cancelled; the command was killed";
    else if (r.timedOut) text ~= format("\n\n[killed after %s seconds; raise timeout_seconds if it needs longer]", secs);
    else if (r.exitCode != 0)
    {
        text ~= format("\n\nExit code: %s", r.exitCode);
        if (checkDenied && (outDenied || errDenied))
        {
            import std.file : getcwd;
            text ~= format("\nNote: %s.", sandbox.describe(getcwd()));
        }
        if (setuidNote.length) text ~= "\n\n" ~ setuidNote;
    }
    if (!text.length) text = "(no output)";
    lastCommandFailed = r.cancelled || r.timedOut || r.exitCode != 0;
    return text;
}

/// Whether this thread's last `execute` ran a command that exited nonzero,
/// timed out or was cancelled. The model sees the same text either way; the
/// agent reads this to route hooks to PostToolUseFailure (as Claude Code
/// does). Thread-local: set and read on the thread that ran the command.
bool lastCommandFailed;

// rust: bash.rs::formats_stdout_stderr_and_exit_code
// rust: bash.rs::kills_on_timeout_without_waiting_for_background_children
unittest
{
    auto r = run("echo out; echo err >&2; exit 3", 5.seconds);
    assert(r.stdout_ == "out\n" && r.stderr_ == "err\n" && r.exitCode == 3 && !r.timedOut);
    auto t = run("sleep 5 & sleep 5", 50.msecs);
    assert(t.timedOut);
    import std.string : indexOf;
    auto text = execute(parseJSON(`{"command":"printf hi; false"}`));
    assert(text.indexOf("hi") == 0 && text.indexOf("Exit code: 1") > 0);
    auto usage = takeBashUsage();
    assert(usage.child.measured && usage.child.exitCode == 1 && usage.wallUs > 0);
    assert(usage.child.maxRssBytes > 0 && usage.child.userUs >= 0 && usage.child.systemUs >= 0);
    assert(!takeBashUsage().child.measured);
    assert(run("kill -TERM $$", 5.seconds).exitCode == -15);
}

// Issue #601: a foreground command's tree RSS is sampled over time; a
// command that churns children, one killed by its timeout, and a disabled
// sampler. Exit status and timeout semantics are unchanged.
unittest
{
    import nano.option : some, none, unwrap;
    auto saved = memorySampleMs;
    scope (exit) memorySampleMs = saved;
    memorySampleMs = some(10L);
    RunStatus runTo(string cmd, Duration limit)
    {
        auto stem = tempStem();
        scope (exit) foreach (f; [stem ~ ".o", stem ~ ".e"]) if (f.exists) remove(f);
        return runToFiles(cmd, limit, stem ~ ".o", stem ~ ".e");
    }
    auto r = runTo("for i in 1 2 3 4; do sleep 0.02 & done; sleep 0.06; exit 4", 5.seconds);
    assert(r.exitCode == 4 && !r.timedOut);
    // Sampling is best effort (a slow process scan can leave fewer than two
    // samples), so check the aggregate only when one was produced.
    foreach (m; r.usage.memory)
    {
        assert(m.sampleCount >= 2 && m.coveredMs > 0 && m.rssMiBMs >= 0 && m.intervalMs == 10);
        assert(m.coveredMs <= r.usage.wallUs / 1000 + 1);
    }
    auto t = runTo("sleep 5", 50.msecs);
    assert(t.timedOut && t.exitCode != 0);
    // A slow scan can't change the outcome: a command exiting during it
    // keeps its exit status, and one overrunning its timeout during it is
    // still a timeout. Ordered by flag files, not wall-clock margins: the
    // scan announces itself, the command waits for that and then exits, and
    // the scan blocks until the command has finished and the deadline has
    // passed. A loop held up by the scan would then see the deadline first.
    import core.atomic : atomicLoad, atomicStore;
    static shared long scanUntilTicks; // hold (ms) after .done; 0 = plain slow scan
    static string gateStem()
    {
        import std.conv : to;
        return buildPath(tempDir, "nano636-gate-" ~ thisProcessID.to!string);
    }
    scope (exit) foreach (f; [gateStem ~ ".scan", gateStem ~ ".done"]) if (f.exists) remove(f);
    static long slowScan(int, ref bool[int], out bool complete)
    {
        import std.file : write;
        complete = true;
        immutable stem = gateStem;
        if (atomicLoad(scanUntilTicks) == 0)
        {
            sleepFor(120.msecs);
            return 4096;
        }
        if (!(stem ~ ".scan").exists) write(stem ~ ".scan", "");
        // Bounded so a broken run fails its asserts instead of hanging.
        foreach (_; 0 .. 500)
        {
            if ((stem ~ ".done").exists) break;
            sleepFor(10.msecs);
        }
        // The command exits right after writing .done. Hold for the whole
        // command timeout from here: runToFiles started its clock before the
        // command could write .done, so the deadline has passed on return,
        // whatever setup or spawning cost.
        immutable holdUntil = monoNow + atomicLoad(scanUntilTicks).msecs;
        while (monoNow < holdUntil) sleepFor(5.msecs);
        return 4096;
    }
    auto savedScan = rssScanner;
    rssScanner = &slowScan;
    // Generous: the .scan/.done handshake must finish within it, and only
    // scheduling delays (not the ordering) eat into it.
    immutable limit = 600.msecs;
    atomicStore(scanUntilTicks, limit.total!"msecs" + 20);
    import std.array : replace;
    // Escaped so a temp dir with an apostrophe keeps the quoting intact.
    immutable qStem = gateStem.replace("'", "'\\''");
    auto onTime = runTo("i=0; while [ ! -e '" ~ qStem ~ ".scan' ] && [ $i -lt 500 ]; do sleep 0.01; i=$((i+1)); done; "
        ~ ": > '" ~ qStem ~ ".done'; exit 3", limit);
    assert(onTime.exitCode == 3 && !onTime.timedOut && !onTime.cancelled);
    assert((gateStem ~ ".done").exists);
    foreach (f; [gateStem ~ ".scan", gateStem ~ ".done"]) if (f.exists) remove(f);
    // `sleep 5` can't finish within the run, whatever the machine's speed.
    atomicStore(scanUntilTicks, 0L);
    auto over = runTo("sleep 5", 50.msecs);
    assert(over.timedOut && !over.cancelled && over.exitCode != 0);
    rssScanner = savedScan;
    memorySampleMs = none;
    auto off = runTo("true", 5.seconds);
    assert(off.exitCode == 0 && off.usage.memory.isNone && off.usage.child.measured);
}

// Issue #436: a descendant in another process group of the command's session
// (here `timeout` moves its child to a group of its own) is killed when the
// command times out, and a background helper is killed when it exits.
unittest
{
    import std.conv : to;
    import std.string : strip;
    import nano.safeio : killPid;
    auto marker = "nano436-" ~ thisProcessID.to!string;
    // A killed orphan stays a zombie until init reaps it, and a container's
    // PID 1 may never do so; kill(p, 0) succeeds on a zombie, so count a
    // zombie (`ps` state Z) as dead. Poll briefly since SIGKILL is async.
    static bool gone(int p)
    {
        import std.process : execute;
        // Check the zombie state on every poll, not only at the end: in a
        // container whose PID 1 never reaps, waiting out the whole poll per
        // pid would blow the 1 s per-module test budget.
        foreach (_; 0 .. 50)
        {
            if (killPid(p, 0) != 0) return true;
            auto ps = execute(["ps", "-o", "stat=", "-p", p.to!string]);
            if (ps.status != 0) return true;
            auto st = ps.output.strip;
            if (st.length && st[0] == 'Z') return true;
            sleepFor(10.msecs);
        }
        return false;
    }
    // `set -m` (portable, unlike coreutils `timeout`) puts the background
    // job in a process group of its own.
    auto t = run(`set -m; sh -c "echo \$\$; sleep 300 & echo \$!; wait" & wait #` ~ marker, 300.msecs);
    assert(t.timedOut);
    import std.string : splitLines;
    assert(t.stdout_.splitLines.length == 2, t.stdout_);
    foreach (l; t.stdout_.splitLines)
        assert(gone(l.strip.to!int), "survivor " ~ l);
    auto b = run(`sleep 300 & echo $!`, 5.seconds);
    assert(b.exitCode == 0);
    assert(gone(b.stdout_.strip.to!int), "background helper survived");
}

unittest // a command does not inherit an ignored SIGPIPE, so `| head` ends quietly (issue #690)
{
    import nano.safeio : withSigpipeIgnored;
    auto r = withSigpipeIgnored(() => run("set -o pipefail; yes | head -1; echo ${PIPESTATUS[*]}", 5.seconds));
    assert(r.stdout_ == "y\n141 0\n" && r.stderr_ == "", r.stdout_ ~ r.stderr_);
}

// rust: bash.rs::validates_arguments, output.rs::validates_limits
unittest
{
    import std.exception : collectExceptionMsg;
    import std.algorithm.searching : startsWith;
    assert(collectExceptionMsg(execute(parseJSON(`{}`))) == `bash: missing required argument "command"`);
    assert(collectExceptionMsg(execute(parseJSON(`"{bad"`))).startsWith("bash arguments must be a JSON object"));
    foreach (bad; [`0`, `-1`, `1000001`])
        assert(collectExceptionMsg(execute(parseJSON(`{"command":"ls","max_output_length":` ~ bad ~ `}`))).length);
    assert(collectExceptionMsg(execute(parseJSON(`{"command":"true","max_output_length":10}`))) is null);
}

// A call whose command never started throws (a failed tool call, so it is no
// verification check, Rust #158); one that started returns text even when it fails.
// rust: bash.rs::run_checked_rejects_commands_that_never_started
unittest
{
    import std.exception : collectExceptionMsg;
    import std.algorithm.searching : canFind;
    assert(collectExceptionMsg(execute(parseJSON(`{}`))).canFind("missing required argument"));
    assert(collectExceptionMsg(execute(parseJSON(`{"command":1}`))).length);
    assert(collectExceptionMsg(execute(parseJSON(`{"command":"a\u0000b"}`))).length);
    assert(collectExceptionMsg(execute(parseJSON(`{"command":"ls","timeout_seconds":0}`))).length);
    assert(collectExceptionMsg(execute(parseJSON(`"ls"`))).length);
    assert(execute(parseJSON(`{"command":"exit 3"}`)).canFind("Exit code: 3"));
}

// rust: bash.rs::truncates_and_keeps_full_capture
unittest
{
    import std.algorithm.searching : startsWith, endsWith, findSplitAfter, findSplitBefore;
    import std.file : readText;
    import std.string : lineSplitter;
    import std.range : walkLength;
    auto result = execute(parseJSON(`{"command":"seq 1 100000","max_output_length":20}`));
    assert(result.startsWith("1\n2\n3\n4\n5\n") && result.endsWith("100000\n"), result);
    auto path = result.findSplitAfter("full output saved to ")[1].findSplitBefore(" ...]")[0];
    assert(readText(path).lineSplitter.walkLength == 100000);
}

// Truncation cuts by code points: a multibyte char crossing the 60th byte is
// kept whole, invalid input bytes are replaced, and newlines are collapsed.
unittest
{
    import std.utf : validate;
    import std.array : replicate;
    import std.algorithm : canFind;
    auto t = heartbeatText("x".replicate(59) ~ "éééé", 61.seconds);
    validate(t);
    assert(t.canFind("x".replicate(59) ~ "é…"), t);
    auto bad = heartbeatText("echo \xff\xfe", 1.seconds);
    validate(bad);
    auto ml = heartbeatText("a\nb\r\n  c", 1.seconds);
    assert(!ml.canFind('\n') && ml.canFind("a b c"), ml);
}

// The heartbeat's interval math: the default 60 s stays below the 300 s
// idle-kill window, and a 150 s silent command crosses it at least twice.
unittest
{
    import nano.config : workerIdleKillSecs;
    assert(defaultHeartbeatSecs < workerIdleKillSecs);
    // 150 s of silence with a 60 s interval fires at 60 s and 120 s: ≥ 2 beats.
    assert(150 / defaultHeartbeatSecs >= 2);
}

// A long silent command heartbeats on the wired sink, never in its result, and
// stops when it finishes. The interval is injected short so the test is fast;
// the emission logic is interval-driven, so this stands in for a 150 s run at
// the 60 s default.
unittest
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    auto savedSink = heartbeatSink;
    auto savedInterval = heartbeatInterval;
    scope (exit) { heartbeatSink = savedSink; heartbeatInterval = savedInterval; }
    import std.file : tempDir, write, exists, remove;
    import std.path : buildPath;
    import std.process : thisProcessID;
    // Gate the command on the sink having seen 2 beats (flag file), with a
    // 5 s shell-side deadline, so a loaded runner cannot starve the poller.
    auto flag = buildPath(tempDir, "nano-hb-" ~ thisProcessID.to!string ~ "-a");
    scope (exit) if (exists(flag)) remove(flag);
    string[] beats;
    heartbeatSink = (string line) { beats ~= line; if (beats.length == 2) write(flag, ""); };
    heartbeatInterval = 40.msecs;
    import std.array : replace;
    auto cmd = "i=0; while [ ! -e '" ~ flag.replace("'", "'\\''") ~ "' ] && [ $i -lt 500 ]; do sleep 0.01; i=$((i+1)); done";
    auto r = run(cmd, 10.seconds);
    assert(!r.timedOut && r.exitCode == 0);
    assert(beats.length >= 2, "expected ≥2 heartbeats, got " ~ beats.length.to!string);
    foreach (b; beats) assert(b.canFind("still running"), b);
    // The beat names the command head so the supervisor can tell calls apart.
    assert(beats[0].canFind("i=0"), beats[0]);
    // Beats come only from run's polling loop, on this thread, so none can
    // follow its return: nothing to wait for here.
}

// The tool result carries no heartbeat text: it is supervisor-only.
unittest
{
    import std.algorithm.searching : canFind;
    auto savedSink = heartbeatSink;
    auto savedInterval = heartbeatInterval;
    scope (exit) { heartbeatSink = savedSink; heartbeatInterval = savedInterval; }
    import std.conv : to;
    import std.file : tempDir, write, exists, remove;
    import std.path : buildPath;
    import std.process : thisProcessID;
    // Gate the command on a beat having arrived (flag file), 5 s deadline.
    auto flag = buildPath(tempDir, "nano-hb-" ~ thisProcessID.to!string ~ "-b");
    scope (exit) if (exists(flag)) remove(flag);
    string[] beats;
    heartbeatSink = (string line) { beats ~= line; write(flag, ""); };
    heartbeatInterval = 30.msecs;
    import std.array : replace;
    auto cmd = "i=0; while [ ! -e '" ~ flag.replace("'", "'\\''") ~ "' ] && [ $i -lt 500 ]; do sleep 0.01; i=$((i+1)); done; printf done";
    JSONValue args; args["command"] = cmd;
    auto text = execute(args);
    assert(beats.length >= 1, "expected ≥1 heartbeat");
    assert(text.canFind("done") && !text.canFind("still running"), text);
}

// No sink wired (the default): a long command runs silent, no heartbeat.
unittest
{
    auto savedSink = heartbeatSink;
    auto savedInterval = heartbeatInterval;
    scope (exit) { heartbeatSink = savedSink; heartbeatInterval = savedInterval; }
    heartbeatSink = null;
    heartbeatInterval = 10.msecs;
    auto r = run("sleep 0.03", 5.seconds);
    assert(r.exitCode == 0); // no crash, no output, no heartbeat
}

// issue #696: variables this process inherited reach a command run behind the
// NuGet setup unchanged, whether they are set, set to nothing or absent.
unittest
{
    import nano.sandbox : toolCacheEnv;
    import std.algorithm : canFind;
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.process : environment, execute, thisProcessID;
    auto base = buildPath(tempDir, "nano-nuget-env-" ~ thisProcessID.to!string);
    scope (exit) rmdirRecurse(base);
    mkdirRecurse(buildPath(base, "h/.nuget/NuGet"));
    write(buildPath(base, "h/.nuget/NuGet/NuGet.Config"), "feed");
    static immutable names = ["LC_ALL", "SHLVL", "_", "BASH_ARGV0", "BASH_COMPAT"];
    string[string] old, none;
    foreach (k; names) if (k in environment) old[k] = environment.get(k, "");
    scope (exit) foreach (k; names)
    {
        if (auto v = k in old) environment[k] = *v;
        else environment.remove(k);
    }
    // `$_` first: any command before it would overwrite it.
    enum show = `echo "[$_] ${LC_ALL+set}[$LC_ALL] $SHLVL ${BASH_COMPAT+set}"; /usr/bin/env | grep ^BASH_ARGV0=`;
    void same(const string[string] vars, string expect)
    {
        foreach (k; names)
        {
            if (auto v = k in vars) environment[k] = *v;
            else environment.remove(k);
        }
        auto env = toolCacheEnv(buildPath(base, "cache"), none);
        auto setup = nugetConfigSetup(env, buildPath(base, "h"));
        assert(setup.length);
        auto plain = execute(["/usr/bin/env", "bash", "-c", show], env);
        auto r = execute(setup ~ ["bash", "-c", show], env);
        assert(plain.output.canFind(expect), plain.output);
        assert(r == plain, r.output ~ "\n--- without the setup:\n" ~ plain.output);
    }
    same(["LC_ALL": "", "_": "", "BASH_ARGV0": ""], "[] set[] 1");
    same(["LC_ALL": "C", "_": "/usr/bin/nano-coder", "SHLVL": "-1", "BASH_ARGV0": "mine"], "[/usr/bin/nano-coder] set[C] 0");
    same(none, "[] 1");
}

// issue #491: a named secret reaches its command's environment only, the
// sink learns the value, and refusals and failures never show it
unittest
{
    import std.algorithm : canFind;
    import std.process : environment;
    import nano.toml : parseToml;
    import nano.named_secrets : parseSecretSpecs;
    import nano.result : unwrap;
    environment["NANO_BASH_SECRET_TEST"] = "s3cr3t-value-491";
    scope (exit) environment.remove("NANO_BASH_SECRET_TEST");
    auto specs = parseSecretSpecs(parseToml("[secrets.gw]\nenv = \"NANO_BASH_SECRET_TEST\"\nallow = [\"printf *\", \"echo *\"]\n"
        ~ "[secrets.bad]\ncommand = \"echo s3cr3t-value-491; exit 2\"\n").unwrap("valid TOML")["secrets"]).unwrap("valid");
    string[] seen, used;
    size_t maskedN;
    SecretUse use = { specs: specs, onResolved: (string n, string v) { seen ~= n ~ "=" ~ v; return string.init; },
        onUsed: (const string[] ns, const imported!"nano.secretmask".Redaction[] rs) { used ~= ns; maskedN += rs.length; } };
    // the command gets the value; its output is masked before it is cut
    auto out_ = execute(parseJSON(`{"command":"printf %s \"$SECRET_GW\"","secrets":["gw"]}`),
        5, SandboxConfig.init, use);
    assert(out_ == "[redacted:declared:gw]", out_);
    assert(seen == ["gw=s3cr3t-value-491"] && used == ["gw"] && maskedN == 1);
    // another command without `secrets` doesn't see it, nor the env source's variable
    auto other = execute(parseJSON(`{"command":"echo \"[${SECRET_GW-}${NANO_BASH_SECRET_TEST-}]\""}`), 5, SandboxConfig.init, use);
    assert(other == "[]\n", other);
    // a multiline value cut by max_output_length leaves none of its lines
    environment["NANO_BASH_SECRET_TEST"] = "line-one-aaaa\nline-two-bbbb\nline-three-cc\nline-four-ddd";
    auto cut = execute(parseJSON(`{"command":"printf '%s\\n' \"$SECRET_GW\" \"$SECRET_GW\"","secrets":["gw"],"max_output_length":30}`),
        5, SandboxConfig.init, use);
    assert(!cut.canFind("line-"), cut);
    // a secret that fails to resolve records none as used, even one resolved before it
    used = null;
    try { execute(parseJSON(`{"command":"echo x","secrets":["gw","bad"]}`), 5, SandboxConfig.init, use); assert(false); }
    catch (ToolError e) assert(!e.msg.canFind("s3cr3t"), e.msg);
    assert(!used.length);
    // a refusal from the masker (its budget is full) stops the command
    SecretUse full = { specs: specs, onResolved: (string n, string v) => "declared secrets budget is full" };
    try { execute(parseJSON(`{"command":"echo x","secrets":["gw"]}`), 5, SandboxConfig.init, full); assert(false); }
    catch (ToolError e) assert(e.msg.canFind("budget"), e.msg);
    // outside `allow`: refused before anything runs
    try { execute(parseJSON(`{"command":"cat /etc/hosts","secrets":["gw"]}`), 5, SandboxConfig.init, use); assert(false); }
    catch (ToolError e) assert(e.msg.canFind("allow globs") && !e.msg.canFind("s3cr3t"), e.msg);
    try { execute(parseJSON(`{"command":"echo x","secrets":["bad"]}`), 5, SandboxConfig.init, use); assert(false); }
    catch (ToolError e) assert(e.msg.canFind("secret bad") && !e.msg.canFind("s3cr3t"), e.msg);
    try { execute(parseJSON(`{"command":"echo x","secrets":["nope"]}`), 5, SandboxConfig.init, use); assert(false); }
    catch (ToolError e) assert(e.msg.canFind("unknown secret nope"), e.msg);
    assert(("secrets" in definition().parameters["properties"]) is null);
    assert(("secrets" in definition(30, " Declared secrets: gw.").parameters["properties"]) !is null);
}

unittest // issue #491: maskFile merges overlapping values in either order, across chunks, and counts per secret
{
    import std.file : readText, write, remove, tempDir;
    import std.path : buildPath;
    import std.algorithm : canFind;
    import std.array : replicate;
    auto p = buildPath(tempDir, "nano-maskfile-test.out");
    scope (exit) if (p.exists) remove(p);
    string run(string text, const Resolved[] vs, out imported!"nano.secretmask".Redaction[] rs)
    {
        write(p, text);
        rs = maskFile(p, vs);
        return readText(p);
    }
    imported!"nano.secretmask".Redaction[] rs;
    // A prefix requested first must not leave the longer value's suffix.
    foreach (vs; [[Resolved("a", "tok-12345678"), Resolved("b", "tok-12345678-SUFFIX")],
                  [Resolved("b", "tok-12345678-SUFFIX"), Resolved("a", "tok-12345678")]])
    {
        auto o = run("x tok-12345678-SUFFIX y", vs, rs);
        assert(!o.canFind("SUFFIX") && !o.canFind("12345678"), o);
    }
    // Overlapping values (suffix of one is prefix of the other), both orders.
    foreach (vs; [[Resolved("a", "AAAA-BBBB"), Resolved("b", "BBBB-CCCC")],
                  [Resolved("b", "BBBB-CCCC"), Resolved("a", "AAAA-BBBB")]])
    {
        auto o = run("<AAAA-BBBB-CCCC>", vs, rs);
        assert(o.canFind("<[redacted:") && !o.canFind("BBBB") && !o.canFind("CCCC"), o);
    }
    // A copy across the 64 KiB chunk boundary, and many copies give one record.
    auto pad = "z".replicate(64 * 1024 - 4);
    auto o = run(pad ~ "secret-value-1" ~ " secret-value-1".replicate(1000), [Resolved("s", "secret-value-1")], rs);
    assert(!o.canFind("secret-value"), "boundary copy left");
    assert(rs.length == 1 && rs[0].count == 1001, "aggregated");
    // A self-overlapping run past the forced-flush size leaves no fragment:
    // the 8-byte periodic value over 1 MiB + 4 bytes, and + 1..7 bytes.
    import std.algorithm : startsWith, endsWith;
    foreach (extra; 1 .. 8)
    {
        auto run_ = "abcdabcd".replicate(16 * 64 * 1024 / 8) ~ "abcdabcd"[0 .. extra] ~ "abcd";
        auto f = run(run_ ~ "!", [Resolved("p", "abcdabcd")], rs);
        // Only the tail no copy covers (e.g. `aabcd` for extra 1) is left.
        assert(f.startsWith("[redacted:declared:p]") && f.endsWith("!") && !f.canFind("abcdabcd")
            && f.length < "[redacted:declared:p]".length + 8 + 1, f.length > 40 ? f[$ - 40 .. $] : f);
        assert(rs.length == 1 && rs[0].count == 1);
    }
}

unittest // issue #491: a later call printing an earlier declared value is masked before the cut
{
    import std.algorithm : canFind;
    import nano.secretmask : KnownSecret;
    auto known = [KnownSecret("declared:gw", "line-one-aaaa\nline-two-bbbb\nline-three-cc\nline-four-ddd"),
        KnownSecret("env:OTHER", "not-declared-value")];
    size_t maskedN;
    string[] used;
    SecretUse use = { retained: () => known,
        onUsed: (const string[] ns, const imported!"nano.secretmask".Redaction[] rs) { used ~= ns; maskedN += rs.length; } };
    auto cut = execute(parseJSON(`{"command":"printf 'line-one-aaaa\\nline-two-bbbb\\nline-three-cc\\nline-four-ddd\\n'; printf not-declared-value","max_output_length":60}`),
        5, SandboxConfig.init, use);
    assert(!cut.canFind("line-") && cut.canFind("[redacted:declared:gw]"), cut);
    assert(!cut.canFind("not-declared"), cut);
    assert(used.length == 0 && maskedN == 2, "counted without naming it used");
}

unittest // review round 8 (#491): the unmodified output reaches learnFrom before known values are rewritten
{
    import std.algorithm : canFind;
    import nano.secretmask : KnownSecret;
    auto known = [KnownSecret("declared:gw", "Qz7vLm2p")];
    string seen;
    SecretUse use = { retained: () => known, learnFrom: (string t) { seen ~= t; return (string[]).init; } };
    auto out_ = execute(parseJSON(`{"command":"printf '{\"password\":\"Qz7vLm2pXw9tR4\"}'; printf Qz7vLm2pErr >&2"}`),
        5, SandboxConfig.init, use);
    assert(seen.canFind(`"Qz7vLm2pXw9tR4"`) && seen.canFind("Qz7vLm2pErr"), seen);
    assert(!out_.canFind("Qz7vLm2p"), out_);
}

unittest // review round 9 (#491): learnFromFile hands only valid UTF-8 to the learner
{
    import std.file : write, remove;
    import std.utf : validate;
    auto p = tempStem() ~ ".bin";
    scope (exit) remove(p);
    const ubyte[] raw = [0x61, 0xff, 0xfe, 0xe2, 0x82, 0xac, 0x62];
    write(p, raw);
    string[] chunks;
    learnFromFile(p, (string t) { chunks ~= t; return (string[]).init; }, 4, 2);
    assert(chunks.length);
    foreach (c; chunks) validate(c);
}

unittest // review round 8 (#491): learnFromFile overlaps chunks so a value across an edge is seen whole
{
    import std.algorithm : canFind;
    import std.file : write, remove;
    auto p = tempStem() ~ ".learn";
    scope (exit) remove(p);
    write(p, "aaaaaaaaaa" ~ "SECRETVALUE" ~ "bbbbbbbbbb");
    string[] chunks;
    learnFromFile(p, (string t) { chunks ~= t; return (string[]).init; }, 16, 12);
    assert(chunks.canFind!(c => c.canFind("SECRETVALUE")), imported!"std.conv".to!string(chunks));
    assert(chunks.length >= 2);
}

unittest // issue #491: with `fragments`, each half of a long value joins the merged pass
{
    import std.algorithm : canFind;
    import nano.secretmask : KnownSecret;
    enum v = "AAAAAAAAAAAAHALFONE-BBBBBBBBBBBBHALFTWO-";
    auto r = maskValues(null, [KnownSecret("declared:x", v)], true, true);
    assert(r.canFind!(k => k.value == v[0 .. $ / 2]) && r.canFind!(k => k.value == v[$ / 2 .. $]));
    assert(!maskValues(null, [KnownSecret("declared:x", v)], true, false).canFind!(k => k.value == v[0 .. $ / 2]));
}

unittest // issue #491: encoded forms join the merged pass under their raw value's label
{
    import std.algorithm : canFind;
    import std.base64 : Base64;
    import std.file : remove, write;
    import std.string : representation;
    import nano.secretmask : KnownSecret;
    auto enc = Base64.encode("provider-long-secret".representation).idup; // cHJvdmlkZXIt...
    auto vs = maskValues([Resolved("short", "cHJvdmlk")],
        [KnownSecret("declared:short", "cHJvdmlk"), KnownSecret("provider:p", "provider-long-secret")], true);
    assert(vs.canFind!(k => k.value == enc && k.name == "provider:p"));
    auto p = tempStem() ~ ".enc";
    scope (exit) if (p.exists) remove(p);
    write(p, "x " ~ enc ~ " y");
    auto rs = maskFile(p, vs);
    auto got = readText(p);
    assert(got == "x [redacted:provider:p] y", got);
    assert(rs.length == 1 && rs[0].kind == "provider:p");
}

unittest // issue #491: a long value's prefix cut by EOF or a truncation marker is merged with an overlapping short value
{
    import std.file : exists, readText, remove, write;
    import nano.secretmask : KnownSecret;
    auto vs = [KnownSecret("declared:short", "abcdefgh"), KnownSecret("provider:p", "cdefghijklmnop-long-credential")];
    auto p = tempStem() ~ ".edge";
    scope (exit) if (p.exists) remove(p);
    write(p, "x abcdefghijkl");
    maskFile(p, vs);
    assert(readText(p) == "x [redacted:declared:short]", readText(p));
    write(p, "x abcdefghijkl [line truncated]\nmore");
    maskFile(p, vs);
    assert(readText(p) == "x [redacted:declared:short] [line truncated]\nmore", readText(p));
    // A prefix not at a boundary stays a partial: only the short value goes.
    write(p, "x abcdefghijkl tail");
    maskFile(p, vs);
    assert(readText(p) == "x [redacted:declared:short]ijkl tail", readText(p));
}

unittest // issue #491: with a masker policy, only what it masks is rewritten
{
    import nano.secretmask : KnownSecret;
    // `[secrets] mask = false` or an allowed value: the policy holds nothing.
    assert(maskValues([Resolved("gw", "gw-value-123")], null, true).length == 0);
    // No policy (a bare caller): the resolved values are masked.
    assert(maskValues([Resolved("gw", "gw-value-123")], null, false).length >= 1);
}

unittest // issue #491: masking polls cancellation, and many values don't cost a scan each per byte
{
    import std.file : exists, readText, remove, write;
    import std.array : replicate;
    import std.conv : to;
    import nano.control : pushCancelScope, popCancelScope;
    import nano.secretmask : KnownSecret;
    auto p = tempStem() ~ ".cancel";
    scope (exit) if (p.exists) remove(p);
    KnownSecret[] vs;
    foreach (i; 0 .. 1024) vs ~= KnownSecret("declared:s" ~ i.to!string, "zz-secret-" ~ i.to!string ~ "-value");
    // 1 MiB of output none of the values starts in: one lookup per byte.
    write(p, "a".replicate(1024 * 1024) ~ " zz-secret-7-value");
    auto rs = maskFile(p, vs);
    assert(readText(p).length < 1024 * 1024 + 40 && rs.length == 1 && rs[0].kind == "declared:s7");
    // A cancel stops masking with an error, and leaves no scratch file.
    auto flag = new shared(bool);
    imported!"core.atomic".atomicStore(*flag, true);
    pushCancelScope(flag);
    scope (exit) popCancelScope();
    write(p, "x zz-secret-1-value");
    bool threw;
    try maskFile(p, vs);
    catch (ToolError) threw = true;
    assert(threw && !(p ~ ".masked").exists);
}

unittest // issue #491: a command killed by a cancel keeps its cancel message and still records its secrets
{
    import std.algorithm : canFind;
    import std.process : environment;
    import nano.toml : parseToml;
    import nano.named_secrets : parseSecretSpecs;
    import nano.result : unwrap;
    import nano.control : pushCancelScope, popCancelScope;
    environment["NANO_BASH_SECRET_CANCEL"] = "s3cr3t-cancel-491";
    scope (exit) environment.remove("NANO_BASH_SECRET_CANCEL");
    auto specs = parseSecretSpecs(parseToml("[secrets.gw]\nenv = \"NANO_BASH_SECRET_CANCEL\"\nallow = [\"printf *\"]\n")
        .unwrap("valid TOML")["secrets"]).unwrap("valid");
    auto flag = new shared(bool);
    pushCancelScope(flag);
    scope (exit) popCancelScope();
    string[] used;
    // Cancel once the secret is resolved: the command starts, then is killed.
    SecretUse use = { specs: specs,
        onResolved: (string n, string v) { imported!"core.atomic".atomicStore(*flag, true); return string.init; },
        onUsed: (const string[] ns, const imported!"nano.secretmask".Redaction[] rs) { used ~= ns; } };
    auto out_ = execute(parseJSON(`{"command":"printf %s \"$SECRET_GW\"; sleep 5","secrets":["gw"]}`),
        5, SandboxConfig.init, use);
    assert(out_.canFind("the turn was cancelled; the command was killed"), out_);
    assert(!out_.canFind("s3cr3t"), out_);
    assert(used == ["gw"]);
}

unittest // issue #491: a shorter value overlapping one line of a multiline value masks the whole line
{
    import std.file : remove, write;
    import nano.secretmask : KnownSecret;
    auto vs = maskValues(null, [KnownSecret("declared:prefix", "Qz7vLm2p"),
        KnownSecret("declared:multi", "-----BEGIN X-----\nQz7vLm2pXw9tR4\n-----END X-----")], true);
    auto p = tempStem() ~ ".ml";
    scope (exit) if (p.exists) remove(p);
    write(p, "Qz7vLm2pXw9tR4\n");
    maskFile(p, vs);
    auto got = readText(p);
    assert(got == "[redacted:declared:multi]\n", got);
}

unittest // issue #491: an allow-listed line of a multiline value stays shown, as in the session masker
{
    import std.algorithm : canFind;
    import nano.secretmask : KnownSecret;
    auto v = "-----BEGIN X-----\nQz7vLm2pXw9tR4abc\nPublicLine9876543\n-----END X-----";
    auto vs = maskValues(null, [KnownSecret("declared:multi", v)], true, false, ["PublicLine9876543"]);
    assert(vs.canFind!(k => k.value == "Qz7vLm2pXw9tR4abc"));
    assert(!vs.canFind!(k => k.value == "PublicLine9876543"));
}

unittest // review round 6 (#494): a detected value cut by a chunk edge is seen whole, key included, in the next window
{
    import std.algorithm : canFind;
    import std.file : write, remove;
    import std.string : indexOf;
    auto p = tempStem() ~ ".edge";
    scope (exit) remove(p);
    write(p, "aaaaaaaa KEY=SECRETVALUELONGER bbbbbbbbbbbbbbbbbb");
    // A detector that takes what follows `KEY=` up to a space or the end,
    // as a keyed detector does with an unterminated value.
    string[] detect(string t)
    {
        auto i = t.indexOf("KEY=");
        if (i < 0) return null;
        auto rest = t[i + 4 .. $];
        auto e = rest.indexOf(' ');
        return [e < 0 ? rest : rest[0 .. e]];
    }
    auto found = learnFromFile(p, &detect, 16, 2, 5);
    assert(found.canFind("SECRETVALUELONGER"), imported!"std.conv".to!string(found));
}

unittest // review round 6 (#494): a detected value the session didn't keep (budget full) is still masked whole
{
    import std.algorithm : canFind;
    import nano.secretmask : KnownSecret;
    auto known = [KnownSecret("declared:gw", "Qz7vLm2p")];
    SecretUse use = { retained: () => known, learnFrom: (string t) => ["Qz7vLm2pXw9tR4kept"] };
    auto out_ = execute(parseJSON(`{"command":"printf 'copy: Qz7vLm2pXw9tR4kept\\n'"}`), 5, SandboxConfig.init, use);
    assert(!out_.canFind("Xw9tR4"), out_);
}

unittest // review round 8 (#491): a truncated copy of a long value is merged with a shorter value overlapping its start
{
    import std.algorithm : canFind;
    import std.array : replicate;
    import std.file : remove, write;
    import nano.secretmask : KnownSecret;
    auto longV = "Zq9" ~ "x7Kp".replicate(100); // 403 bytes
    auto partial = longV[0 .. 300];
    auto vs = [KnownSecret("a", "Zq9x7Kpx7Kp"), KnownSecret("b", longV)];
    auto p = tempStem() ~ ".part";
    scope (exit) if (p.exists) remove(p);
    write(p, "x " ~ partial ~ "\n");
    maskFile(p, vs);
    auto got = readText(p);
    assert(!got.canFind("x7Kp"), got);
    // A shared lead byte of differing UTF-8 characters is not swallowed.
    auto uv = "Zq9" ~ "x7Kp".replicate(70) ~ "\u00E9tail";
    write(p, "x " ~ uv[0 .. $ - 6] ~ "\u00EA y");
    maskFile(p, [KnownSecret("u", uv)]);
    got = readText(p);
    import std.utf : validate;
    validate(got);
    assert(got.canFind("\u00EA y") && !got.canFind("x7Kp"), got);
}

// Issue #604: the overhead benchmark of the foreground command RSS sampler.
// Off unless NANO_BENCH_BASH_SAMPLE names a file, where it writes a Markdown
// table: each workload runs with sampling at the default interval (500 ms)
// and off, and the table compares wall time, the command tree's CPU and the
// sampler's scan elapsed time (not its CPU time). Run it with
// `NANO_BENCH_BASH_SAMPLE=/path/out.md dub test -b release` (about 40 s).
unittest
{
    import std.algorithm : sort, sum;
    import std.process : environment;
    import core.atomic : atomicOp, atomicLoad, atomicStore;
    import nano.option : some, none;
    immutable outFile = environment.get("NANO_BENCH_BASH_SAMPLE", "");
    if (!outFile.length) return;
    static shared long scanUs, scans;
    // Times every host scan the sampler makes: that is all the work sampling
    // adds. This is scan elapsed time, not sampler CPU time: it includes
    // descheduling and excludes thread startup, wakeups and integration.
    static long timedScan(int sid, ref bool[int] seen, out bool complete)
    {
        auto t0 = monoNow;
        auto r = imported!"nano.safeio".sessionResidentBytes(sid, seen, complete);
        atomicOp!"+="(scanUs, (monoNow - t0).total!"usecs");
        atomicOp!"+="(scans, 1);
        return r;
    }
    auto savedMs = memorySampleMs;
    auto savedScan = rssScanner;
    scope (exit) { memorySampleMs = savedMs; rssScanner = savedScan; }
    rssScanner = &timedScan;
    static struct Load { string name, cmd; int reps; }
    immutable Load[] loads = [
        Load("short, 1 process", "true", 30),
        Load("short, 50 processes", "for i in $(seq 50); do true & done; wait", 15),
        Load("2 s, 1 process", "sleep 2", 3),
        Load("2 s, 50 processes", "for i in $(seq 50); do sleep 2 & done; wait", 3),
        Load("2 s, 200 processes", "for i in $(seq 200); do sleep 2 & done; wait", 3),
    ];
    static double median(double[] xs) { xs.sort(); return xs[$ / 2]; }
    string table = "| workload | sampling | runs | median wall ms | median tree CPU ms | scans/run | scan elapsed ms/run | elapsed µs/scan |\n"
        ~ "|---|---|---|---|---|---|---|---|\n";
    foreach (load; loads)
        foreach (on; [true, false])
        {
            if (on) memorySampleMs = some(500L);
            else memorySampleMs = none;
            atomicStore(scanUs, 0L);
            atomicStore(scans, 0L);
            double[] wall, cpu;
            foreach (i; 0 .. load.reps)
            {
                auto stem = tempStem();
                scope (exit) foreach (f; [stem ~ ".o", stem ~ ".e"]) if (f.exists) remove(f);
                auto r = runToFiles(load.cmd, 30.seconds, stem ~ ".o", stem ~ ".e");
                assert(r.exitCode == 0);
                wall ~= r.usage.wallUs / 1000.0;
                cpu ~= (r.usage.child.userUs + r.usage.child.systemUs) / 1000.0;
            }
            immutable n = atomicLoad(scans), us = atomicLoad(scanUs);
            table ~= format("| %s | %s | %s | %.1f | %.1f | %.1f | %.2f | %s |\n", load.name,
                on ? "500 ms" : "off", load.reps, median(wall), median(cpu),
                double(n) / load.reps, us / 1000.0 / load.reps, n ? format("%.0f", double(us) / n) : "–");
        }
    import std.file : write;
    write(outFile, table);
}
