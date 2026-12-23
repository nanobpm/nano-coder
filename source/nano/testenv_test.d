/// The unit-test process's environment. `dub test` started from a git hook
/// (pre-push, a rebase `exec`) inherits `GIT_DIR` and friends, which point
/// every `git` the tests run in their temp directories at the enclosing
/// repository instead: tests then commit to its current branch, add
/// worktrees and branches, and `git init --bare` turns it bare. Clearing
/// git's repository variables before any test runs keeps the tests hermetic.
module nano.testenv_test;
@safe:
import nano.arith : saturatingSub;
import nano.clock : monoNow, since;

version (unittest):

import core.runtime : UnitTestResult;

import nano.update : gitLocalEnvVars;

shared static this()
{
    import std.process : environment;
    foreach (name; gitLocalEnvVars) environment.remove(name);
    collectorArgs = installRunner();
    if (collectorArgs.length) return; // a log collector runs no tests: no temp dir
    privateTempDir();
}

/// The runner's arguments when it runs as a log collector (`runCollector`), else empty.
private immutable string[] collectorArgs;

/// Point TMPDIR (and so `std.file.tempDir`, and every child process) at a
/// directory of this process's own: tests name their scratch directories by
/// purpose (`nano-d-mem-index`), so two test runs at once (two worktrees, or
/// ci.sh while a pre-push hook runs) would otherwise delete and overwrite
/// each other's files (issue #253). It also becomes a git ceiling directory.
private void privateTempDir()
{
    import std.file : mkdirRecurse;
    import std.path : buildPath;
    import std.process : environment;
    auto base = environment.get("TMPDIR", "/tmp");
    const ownTemp = buildPath(base, ownTempName);
    mkdirRecurse(ownTemp);
    environment["TMPDIR"] = ownTemp;
    // Repository discovery (ours and git's) must not climb out of the temp
    // directory: on a host whose TMPDIR sits inside a git checkout (a Nano
    // Workforce worker's is under its workspace's `.git`), a test's "outside
    // any repository" directory would otherwise find that checkout (#374).
    const ceilings = environment.get("GIT_CEILING_DIRECTORIES", "");
    environment["GIT_CEILING_DIRECTORIES"] = ceilings.length ? ownTemp ~ ":" ~ ceilings : ownTemp;
}

/// The name of this process's temp directory.
private string ownTempName()
{
    import std.conv : to;
    import std.process : thisProcessID;
    return "nano-test-" ~ thisProcessID.to!string;
}

/// Remove the directory `privateTempDir` made (TMPDIR still names it).
private void removeTempDir()
{
    import std.file : exists, rmdirRecurse;
    import std.path : baseName;
    import std.process : environment;
    const ownTemp = environment.get("TMPDIR");
    if (ownTemp is null || ownTemp.baseName != ownTempName || !ownTemp.exists) return;
    try rmdirRecurse(ownTemp);
    catch (Exception) {} // best effort: a leftover temp dir fails nothing
}

/// Install the test runner, or the log collector when started as one;
/// returns the arguments in that case, else null.
// @trusted: Runtime's unittest hook is a plain (@system) global setter, set
// once at startup before any test runs; Runtime.args only reads druntime's
// copy of argv, which we copy.
private immutable(string)[] installRunner() @trusted
{
    import core.runtime : Runtime;
    immutable(string)[] args;
    foreach (a; Runtime.args) args ~= a.idup;
    // Started as a background process's log collector by a `process` test
    // (issue #533): collect, and run no tests.
    immutable collect = collectorMode(args);
    Runtime.extendedModuleUnitTester = collect ? &runCollector : &runModuleTests;
    return collect ? args : null;
}

/// Whether the runner was started as `<runner> __collect-log <log> <cap>`.
private bool collectorMode(const string[] args) pure nothrow
{
    import nano.bgproc : collectLogArg;
    return args.length == 4 && args[1] == collectLogArg;
}

/// The test runner's log collector mode: `nano.bgproc_test` points
/// `collectorExe` at this runner, as the real binary's tests can't run it.
UnitTestResult runCollector()
{
    import nano.bgproc : collectLogMain;
    immutable rc = collectLogMain(collectorArgs[2], collectorArgs[3]);
    return UnitTestResult(1, rc == 0 ? 1 : 0, false, false);
}

/// One module's unittests and how long they took.
struct ModuleRun
{
    string name;
    long msecs;
    bool passed;
    /// Why it failed (the thrown error, or the time limit); null when it passed.
    string reason;
    /// A calibration (msecs) taken right after a module that ran long, so a
    /// load spike during it counts, not only the load at the start and end
    /// of the run (issue #406); 0 when not measured.
    long loadMs;
    /// How long the module's thread sat runnable waiting for a CPU, in
    /// msecs (Linux schedstat; 0 elsewhere): time a busy host took, not the
    /// tests. A sleep or a wait on a process is not in it (issue #468).
    long waitMs;
    /// How long the module's thread ran on a CPU, in msecs (Linux
    /// schedstat; 0 elsewhere). Only this part is scaled by the host's load
    /// average: a sleep has no CPU time, so load never excuses it (issue #468).
    long cpuMs;
    /// Whether the scheduler counters were read at both ends; when false
    /// (macOS, old kernels) `waitMs` and `cpuMs` are meaningless and the
    /// whole wall time is judged. Explicit, because a short module can
    /// truncate both deltas to 0 ms while the counters exist.
    bool sampled;
    /// Run-queue wait of the process's other threads during the module, in
    /// msecs (Linux; 0 elsewhere or when unreadable): the most worker
    /// contention can excuse of this thread's blocked time, so a sleep on
    /// a quiet process is never excused (issue #471).
    long otherWaitMs;
}

/// A module's unittest function, as druntime lists it.
struct TestEntry
{
    string name;
    void function() run;
}

/// `all` limited to the comma-separated module names in `only` (all of them
/// when `only` is empty). `NANO_TEST_ONLY` sets it: scripts/ci.sh reruns the
/// modules that read the host's home and repositories in a worker-like
/// environment (issue #374).
immutable(TestEntry)[] onlyModules(immutable(TestEntry)[] all, string only) pure
{
    import std.algorithm : canFind, filter, map, splitter;
    import std.array : array;
    import std.string : strip;
    if (!only.strip.length) return all;
    auto names = only.splitter(',').map!(n => n.strip).array;
    return all.filter!(t => names.canFind(t.name)).array;
}

unittest
{
    static void f() {}
    immutable all = [immutable TestEntry("a.b", &f), immutable TestEntry("c", &f)];
    assert(onlyModules(all, "").length == 2);
    assert(onlyModules(all, " c , x").length == 1 && onlyModules(all, "c")[0].name == "c");
}

/// The last dotted component: `core.exception.AssertError` -> `AssertError`.
private string findLastDot(string s) pure nothrow @nogc
{
    foreach_reverse (i, c; s) if (c == '.') return s[i + 1 .. $];
    return s;
}

/// Runs every module's unittests, like druntime's default runner, timing each
/// one. `NANO_TEST_JOBS=N` runs N modules at a time (default 1: serial);
/// `NANO_TEST_TIMES=N` prints the N slowest modules.
// @trusted: druntime's ModuleInfo walk and module test functions are typed
// @system, but every module is `@safe:` (safer-d-check), so the tests are @safe code.
UnitTestResult runModuleTests() @trusted
{
    import std.algorithm : sort;
    import std.conv : to;
    import std.process : environment;
    import nano.safeio : Chan, Shared, spawn, stdErr;
    immutable(TestEntry)[] all;
    foreach (m; ModuleInfo)
        if (m !is null && m.unitTest !is null) all ~= immutable TestEntry(m.name, cast(void function() @safe) m.unitTest);
    all = onlyModules(all, environment.get("NANO_TEST_ONLY", ""));
    const jobs = environment.get("NANO_TEST_JOBS", "1").to!size_t;
    const serial = listedModules("scripts/serial-tests");
    // The host's load before the tests start (see loadFactor).
    const startLoad = calibrate();
    auto results = Chan!ModuleRun.make;
    auto queue = Chan!size_t.make;
    const scaleText = environment.get("NANO_TEST_BUDGET_SCALE");
    const scale = scaleText.length ? scaleText.to!double : 1.0;
    auto running = Shared!(immutable(Running)[]).make;
    auto limits = hardLimits(scale);
    // Joined before returning: a watchdog still running when druntime tears
    // the GC down at exit reads freed memory and crashes the run (issue #388).
    auto stopWatchdog = Shared!bool.make(false);
    auto watchdogThread = spawn(&watchdog, running, stopWatchdog);
    scope (exit)
    {
        stopWatchdog.update((ref bool b) { b = true; });
        watchdogThread.join();
    }
    if (jobs > 1)
    {
        // Modules that change process-wide state go first, alone.
        foreach (i, e; all) if (e.name in serial) queue.put(i);
        queue.close();
        runQueue(all, queue, results, running, limits);
        queue = Chan!size_t.make;
        foreach (i, e; all) if (e.name !in serial) queue.put(i);
    }
    else foreach (i; 0 .. all.length) queue.put(i);
    queue.close();
    if (jobs <= 1) runQueue(all, queue, results, running, limits);
    else
    {
        typeof(spawn(&runQueue, all, queue, results, running, limits, false))[] workers;
        foreach (_; 0 .. jobs) workers ~= spawn(&runQueue, all, queue, results, running, limits, false);
        foreach (ref w; workers) w.join();
    }
    results.close();
    ModuleRun[] runs;
    ModuleRun r;
    while (results.take(r)) runs ~= r;
    checkBudgets(runs, scale, true, startLoad);
    auto top = environment.get("NANO_TEST_TIMES");
    if (top.length)
    {
        runs.sort!((a, b) => a.msecs > b.msecs);
        long total;
        foreach (x; runs) total += x.msecs;
        stdErr.writefln("slowest modules (total %s ms, %s job%s):", total, jobs, jobs == 1 ? "" : "s");
        foreach (x; runs[0 .. $ < top.to!size_t ? $ : top.to!size_t])
            stdErr.writefln("%7s ms  %s", x.msecs, x.name);
    }
    // Our own summary, last: druntime's names no module, and the reasons are
    // otherwise far above in the output.
    stdErr.writeln(summary(runs));
    removeTempDir();
    size_t passed;
    foreach (x; runs) if (x.passed) passed++;
    return UnitTestResult(runs.length, passed, false, false);
}

/// The final line: how many modules passed, or which failed and why, e.g.
/// `1/107 modules FAILED unittests: nano.memory_test (time limit 2330/2250 ms)`.
string summary(const ModuleRun[] runs)
{
    import std.algorithm : filter, map, sort;
    import std.array : array, join;
    import std.format : format;
    ModuleRun[] failed = runs.filter!(r => !r.passed).map!(r => ModuleRun(r.name, r.msecs, r.passed, r.reason)).array;
    if (!failed.length) return format("%s modules passed unittests", runs.length);
    failed.sort!((a, b) => a.name < b.name);
    return format("%s/%s modules FAILED unittests: %s", failed.length, runs.length,
        failed.map!(r => r.reason.length ? format("%s (%s)", r.name, r.reason) : r.name).join(", "));
}

unittest
{
    assert(summary([ModuleRun("a", 1, true)]) == "1 modules passed unittests");
    assert(summary([ModuleRun("b", 2330, false, "time limit 2330/2250 ms"), ModuleRun("a", 1, true),
            ModuleRun("a2", 1, false, "AssertError at x.d(3)")])
        == "2/3 modules FAILED unittests: a2 (AssertError at x.d(3)), b (time limit 2330/2250 ms)");
}

/// Run modules from `queue` until it is empty, reporting each to `results`.
// @trusted: calls the @system-typed module test functions (@safe code, see
// above) and catches Throwable: a failed assert is an Error, and a runner must
// report it and go on, as druntime's does.
void runQueue(immutable(TestEntry)[] all, imported!"nano.safeio".Chan!size_t queue,
    imported!"nano.safeio".Chan!ModuleRun results, imported!"nano.safeio".Shared!(immutable(Running)[]) running,
    immutable(HardLimit)[] limits, bool creditOthers = true) @trusted
{
    import std.process : environment;
    import nano.safeio : stdErr;
    const trace = environment.get("NANO_TEST_TRACE").length > 0;
    size_t i;
    while (queue.take(i))
    {
        if (trace) stdErr.writefln("test start %s", all[i].name);
        scope (exit) if (trace) stdErr.writefln("test end %s", all[i].name);
        const start = monoNow;
        const statStart = schedStat();
        const procStart = processWaitNs(currentWatchdogTid);
        bool ok = true;
        string reason;
        {
        // Inner scope: the module leaves `running` before calibration below,
        // so the watchdog cannot report it hung while only calibrate() runs.
        immutable entry = immutable Running(all[i].name, hardLimitOf(limits, all[i].name), start);
        running.update((ref immutable(Running)[] r) { r ~= entry; });
        scope (exit) running.update((ref immutable(Running)[] r) {
            import std.algorithm : remove;
            import std.array : array;
            import std.algorithm : filter;
            r = r.filter!(x => x != entry).array;
        });
        try all[i].run();
        catch (Throwable t) // a failed assert is an Error: report it like druntime and run the rest
        {
            import std.format : format;
            ok = false;
            stdErr.writeln(t.toString);
            reason = format("%s at %s(%s)", typeid(t).name.findLastDot, t.file, t.line);
        }
        }
        // Sample the counters before the wall-time endpoint, so the wait
        // and CPU time deducted stay inside the measured interval.
        const statEnd = schedStat();
        const procEnd = processWaitNs(currentWatchdogTid);
        const took = since(start).total!"msecs";
        const d = schedDelta(statStart, statEnd, took);
        // Over its plain budget: measure the load now, while whatever slowed
        // it is likely still running.
        const loadMs = took > plainLimitOf(limits, all[i].name) ? calibrate() : 0;
        // Other threads' wait: the process total minus this thread's own.
        // Exited threads drop out of the total, so this undercounts (fail-safe).
        // Only while modules run one at a time: in parallel, the total also
        // holds the other runners' threads, whose wait says nothing of this one.
        const otherWaitMs = creditOthers && d.sampled && procStart.sampled && procEnd.sampled
            ? saturatingSub(saturatingSub(procEnd.waitNs, procStart.waitNs) / 1_000_000, cast(ulong) d.waitMs) : 0;
        results.put(ModuleRun(all[i].name, took, ok, reason, loadMs, d.waitMs, d.cpuMs, d.sampled,
            cast(long) otherWaitMs));
    }
}

/// A module whose tests are running: its hard limit and when it started.
struct Running
{
    string name;
    long hardLimitMs;
    imported!"core.time".MonoTime start;
}

/// The least hard limit: below it the watchdog never ends the run.
enum minHardLimitMs = 10_000;

/// Each module's hard limit, in msecs: twice its budget at the most load
/// `checkBudgets` allows, so a module the watchdog stops would have failed
/// its budget anyway. The `""` key holds the default.
immutable(HardLimit)[] hardLimits(double scale)
{
    import std.array : split;
    import std.conv : to;
    HardLimit[] r;
    long hard(long budget) { const h = cast(long)(budget * scale * maxLoadFactor * 2); return h > minHardLimitMs ? h : minHardLimitMs; }
    HardLimit limit(string name, long budget) { return HardLimit(name, hard(budget), cast(long)(budget * scale)); }
    foreach (name, rest; listedModules("scripts/slow-tests")) r ~= limit(name, rest.split[0].to!long);
    r ~= limit("", defaultBudgetMs);
    return r.idup;
}

/// A module's hard limit (`""`: the default) and its plain (scaled) budget,
/// which `checkBudgets` compares against.
struct HardLimit { string name; long ms; long plainMs; }

/// `module`'s hard limit in `limits`, else the default entry's.
long hardLimitOf(const HardLimit[] limits, string module_) pure
{
    long fallback = minHardLimitMs;
    foreach (l; limits)
    {
        if (l.name == module_) return l.ms;
        if (l.name == "") fallback = l.ms;
    }
    return fallback;
}

/// `module`'s plain scaled budget in `limits`, else the default entry's: past
/// it, `runQueue` samples the load (not derived from the hard limit, whose
/// `minHardLimitMs` floor would raise it for small budgets).
long plainLimitOf(const HardLimit[] limits, string module_) pure
{
    long fallback = defaultBudgetMs;
    foreach (l; limits)
    {
        if (l.name == module_) return l.plainMs;
        if (l.name == "") fallback = l.plainMs;
    }
    return fallback;
}

/// The first running module past its hard limit at `now`, if any.
imported!"nano.option".Option!Running overdue(const Running[] running, imported!"core.time".MonoTime now)
{
    import nano.option : some, Option;
    foreach (r; running)
        if ((now - r.start).total!"msecs" > r.hardLimitMs) return some(Running(r.name, r.hardLimitMs, r.start));
    return Option!Running.init;
}

unittest
{
    import core.time : MonoTime, msecs;
    auto t0 = monoNow;
    auto rs = [Running("a", 100, t0), Running("b", 50, t0 + 10.msecs)];
    assert(overdue(rs, t0 + 60.msecs).isNone);
    import nano.option : unwrap;
    assert(overdue(rs, t0 + 61.msecs).unwrap("b is overdue").name == "b");
    assert(overdue(rs, t0 + 101.msecs).unwrap("a is overdue").name == "a");
    assert(hardLimitOf(hardLimits(1.0), "nano.nonesuch") >= minHardLimitMs);
    assert(hardLimitOf([HardLimit("x", 20_000), HardLimit("", 12_000)], "x") == 20_000);
    assert(hardLimitOf([HardLimit("x", 20_000), HardLimit("", 12_000)], "y") == 12_000);
    // The plain budget is the scaled one, not the floored hard limit's share.
    assert(plainLimitOf(hardLimits(0.3), "nano.nonesuch") == 300);
    assert(plainLimitOf([HardLimit("x", 20_000, 700), HardLimit("", 12_000, 300)], "x") == 700);
    assert(plainLimitOf([HardLimit("x", 20_000, 700), HardLimit("", 12_000, 300)], "y") == 300);
}

/// Ends the run when a module's tests outlive their hard limit: a test that
/// hangs (a refused retry loop, a lost wakeup) can't be joined, so the run
/// names the module and exits failing instead of never finishing (#358).
void watchdog(imported!"nano.safeio".Shared!(immutable(Running)[]) running, imported!"nano.safeio".Shared!bool stop)
{
    import core.time : msecs;
    import core.atomic : atomicLoad, atomicStore;
    import nano.clock : sleepFor;
    // Published so the other-thread wait credit leaves this thread out
    // (issue #522): its own run-queue wait is not a worker the module waits on.
    const previous = atomicLoad(watchdogTid);
    atomicStore(watchdogTid, ownTid());
    // A test's extra watchdog hands the id back to the suite's.
    scope (exit) atomicStore(watchdogTid, previous);
    while (!stop.get)
    {
        sleepFor(250.msecs);
        watchdogTick(running, monoNow, (Running r) => failHung(r));
    }
}

/// The running watchdog's thread id (its `/proc/self/task` entry); 0 when
/// none runs or the id is unknown. An int, not a string: a 16-byte slice
/// needs a double-width atomic on an aligned address, and a misaligned
/// global crashed the macOS test runs (SIGBUS on arm64, SIGSEGV on x86_64).
private shared int watchdogTid;

/// The calling thread's id as named in `/proc/self/task` (Linux); 0
/// elsewhere.
int ownTid()
{
    import std.conv : ConvException, to;
    import std.path : baseName;
    import nano.paths : readLink;
    const target = readLink("/proc/thread-self");
    if (!target.length) return 0;
    try return target.baseName.to!int;
    catch (ConvException) return 0; // not a numeric task entry: unknown
}

/// `tid` as its `/proc/self/task` entry name; empty for 0 (unknown).
string tidName(int tid) pure
{
    import std.conv : to;
    return tid ? tid.to!string : "";
}

/// One watchdog check at `now`: calls `hung` with the first overdue running
/// module and returns true, else returns false. Split out so tests can drive
/// it against a really blocked module without ending the process.
bool watchdogTick(imported!"nano.safeio".Shared!(immutable(Running)[]) running,
    imported!"core.time".MonoTime now, scope void delegate(Running) @safe hung)
{
    foreach (r; overdue(running.get(), now))
    {
        hung(r);
        return true;
    }
    return false;
}

/// Reports `r` as hung and exits the process failing.
private void failHung(Running r)
{
    import nano.safeio : exitProcess, stdErr;
    stdErr.writefln("%s: unit tests still running after %s ms, over the %s ms hard limit: "
        ~ "the module hangs; failing the run", r.name, since(r.start).total!"msecs", r.hardLimitMs);
    stdErr.writefln("1 module FAILED unittests: %s (hung past %s ms)", r.name, r.hardLimitMs);
    stdErr.flush();
    exitProcess(1);
}

private shared bool blockedRelease;

/// A module body that blocks until `blockedRelease` is set.
private void blockedModule()
{
    import core.atomic : atomicLoad;
    import core.time : msecs;
    import nano.clock : sleepFor;
    while (!atomicLoad(blockedRelease)) sleepFor(1.msecs);
}

unittest
{
    // A worker really blocked in a module is registered, seen as hung by
    // the watchdog with its name, and removed once it completes (#358).
    import core.atomic : atomicStore;
    import core.time : seconds, msecs;
    import nano.clock : sleepFor;
    import nano.safeio : Chan, Shared, spawn;
    atomicStore(blockedRelease, false);
    immutable all = [immutable TestEntry("nano.blocked", &blockedModule)];
    auto queue = Chan!size_t.make;
    auto results = Chan!ModuleRun.make;
    auto running = Shared!(immutable(Running)[]).make;
    queue.put(0);
    queue.close();
    immutable limits = [immutable HardLimit("", 5)];
    auto worker = spawn(&runQueue, all, queue, results, running, limits, true);
    while (running.get().length == 0) sleepFor(1.msecs);
    string hungName;
    assert(watchdogTick(running, monoNow + 1.seconds, (Running r) { hungName = r.name; }));
    assert(hungName == "nano.blocked");
    atomicStore(blockedRelease, true);
    worker.join();
    assert(running.get().length == 0);
    assert(!watchdogTick(running, monoNow + 1.seconds, (Running r) { assert(false, r.name); }));
    ModuleRun m;
    assert(results.tryTake(m) && m.passed && m.name == "nano.blocked");
}

unittest // the test-only switch: a module that hangs, for the watchdog to catch
{
    import std.process : environment;
    if (environment.get("NANO_TEST_STUCK") != "1") return;
    import core.time : hours;
    import nano.clock : sleepFor;
    while (true) sleepFor(1.hours);
}

/// Default per-module unit-test time limit (scripts/slow-tests lists more).
enum defaultBudgetMs = 1000;

/// Fail (mark not passed) each module whose tests took longer than its limit
/// in scripts/slow-tests: a fixed sleep or a long real timeout in a test shows
/// up here instead of slowly growing the suite.
///
/// The limits are wall-clock, and a busy host (other builds, agent workers)
/// slows real processes and sleeps without the code changing. So a module
/// over its limit is judged against the host's current speed: the limit is
/// multiplied by `loadFactor`, from a calibration run in this process at the
/// start (`startLoad`, msecs) and another one now. The time judged is the
/// wall time minus the module thread's run-queue wait (`ModuleRun.waitMs`),
/// with its on-CPU time (`ModuleRun.cpuMs`) divided by the host's 1-minute
/// load average per core (`hostLoad`, a factor): one 40 ms calibration
/// sample undercounts a sustained overload (issue #468). When those
/// scheduler counters exist, only the on-CPU time is scaled, by the larger
/// of the calibration and load-average factors (so by at most
/// `maxLoadFactor`), and blocking time such as a sleep is never excused;
/// on a platform without them (macOS, `countersExist` false) the whole
/// time is judged against the limit times the larger of the calibration and
/// load-average factors (issue #445); where they exist but a sample failed,
/// against the limit times the calibration factor alone.
void checkBudgets(ModuleRun[] runs, double scale, bool report = true, long startLoad = 0,
    long delegate() @safe nowLoad = null, double delegate() @safe hostLoad = null,
    bool countersExist = schedCountersExist)
{
    import std.array : split;
    import std.conv : to;
    import std.file : exists;
    import std.process : environment;
    import nano.safeio : stdErr;
    long[string] limits;
    enum file = "scripts/slow-tests";
    if (!file.exists) return; // not run from the repo root: no budgets
    foreach (name, rest; listedModules(file)) limits[name] = rest.split[0].to!long;
    double load = 0; // measured lazily: only a module over its plain limit pays for it
    double host = 1;
    foreach (ref r; runs)
    {
        const base = limits.get(r.name, defaultBudgetMs) * scale;
        // Fail-safe: a run without a good sample is judged on wall time;
        // a stray waitMs must not excuse anything (issue #471).
        const own = r.sampled ? saturatingSub(r.msecs, r.waitMs) : r.msecs;
        if (own <= cast(long) base) continue;
        if (load == 0)
        {
            const now = nowLoad is null ? calibrate() : nowLoad();
            host = hostLoad is null ? hostLoadFactor() : hostLoad();
            load = loadFactor(startLoad > now ? startLoad : now);
            if (report && (load > 1 || host > 1))
                stdErr.writefln("host under load: test limits scaled by %.2f (calibration %s ms, %s ms idle; "
                    ~ "load average per core %.2f)", load, startLoad > now ? startLoad : now, calibrationIdleMs, host);
        }
        const calib = r.loadMs > 0 && loadFactor(r.loadMs) > load ? loadFactor(r.loadMs) : load;
        // Without scheduler counters on this platform (macOS) the whole wall
        // time is judged, against the limit times the larger of the
        // calibration and the load-average factors: one 40 ms calibration
        // sample alone saw 1.7x where modules ran 2-3x slower (issue #445).
        // Where the counters exist but a sample failed, only the calibration
        // scales it (fail-safe, issue #471).
        const wallFactor = !countersExist && host > calib ? host : calib;
        long judged = own, limit = cast(long)(base * wallFactor);
        if (r.sampled)
        {
            // Scheduler counters split the time: only on-CPU time is scaled,
            // by the larger factor (never their product, so at most
            // maxLoadFactor); blocking time is judged unscaled.
            const cpu = r.cpuMs < own ? r.cpuMs : own;
            const f = calib > host ? calib : host;
            // Blocking time can be a wait on a worker thread whose own
            // run-queue wait this thread's counters don't see (issue #471).
            // A calibration taken right after the module (`loadMs`) saw that
            // contention, so it scales the blocking part too, but the
            // discount is capped by the run-queue wait the process's other
            // threads actually had: a sleep with no contended worker is
            // never excused, and the run-start or end-of-run calibration
            // never excuses one either.
            const blocked = own - cpu;
            const spike = r.loadMs > 0 ? loadFactor(r.loadMs) : 1.0;
            const scaledOff = blocked - cast(long)(blocked / spike);
            const off = scaledOff < r.otherWaitMs ? scaledOff : r.otherWaitMs;
            judged = blocked - off + cast(long)(cpu / f);
            limit = cast(long) base;
        }
        if (judged <= limit) continue;
        r.passed = false;
        import std.format : format;
        const why = r.sampled && (r.waitMs > 0 || judged != r.msecs) ? format("time limit %s/%s ms (%s ms wall, %s ms waiting "
            ~ "for a CPU, %s ms on a CPU)", judged, limit, r.msecs, r.waitMs, r.cpuMs) : format("time limit %s/%s ms", r.msecs, limit);
        r.reason = r.reason.length ? r.reason ~ "; " ~ why : why;
        if (report) stdErr.writefln("%s: unit tests took %s ms, over the %s ms limit (%s); shorten the waits "
            ~ "(timeout/grace parameters, nano.clock.FakeClock) or raise the limit with a reason",
            r.name, judged, limit, file);
    }
}

unittest // a module over its limit fails; listed modules get theirs
{
    // checkBudgets reads scripts/slow-tests; the default applies to others.
    auto runs = [ModuleRun("nano.nonesuch", defaultBudgetMs + 1, true), ModuleRun("nano.nonesuch2", 1, true)];
    import std.file : exists;
    if (!"scripts/slow-tests".exists) return;
    checkBudgets(runs, 1.0, false, 0, () => 0L, () => 1.0);
    assert(!runs[0].passed && runs[1].passed);
    assert(runs[0].reason == "time limit 1001/1000 ms", runs[0].reason);
}

/// What `calibrate` takes on an idle development machine (M-series Mac), in
/// msecs; a slower or busier host scales the limits by its ratio to this.
enum calibrationIdleMs = 40;
/// The most a busy host can stretch a limit: a module far over it fails anyway.
/// A Nano Workforce worker shares its Mac with local LLM inference and runs
/// at background priority: its calibration measures 10-30x idle, and its
/// process-spawning modules ran 4-7x their budgets, so a 3x cap failed them
/// there and only there (issue #406). An idle host still gets factor 1.
enum maxLoadFactor = 8.0;

/// Whether this platform has per-thread scheduler counters (Linux
/// schedstat): where it doesn't, the load average also scales wall time.
version (linux) enum schedCountersExist = true;
else enum schedCountersExist = false;

/// The limit multiplier for a calibration that took `msecs`: 1 at or below
/// the idle time, growing with it, capped at `maxLoadFactor`.
double loadFactor(long msecs) pure nothrow @nogc
{
    const f = cast(double) msecs / calibrationIdleMs;
    return f < 1 ? 1 : f > maxLoadFactor ? maxLoadFactor : f;
}

/// The limit multiplier for a host's 1-minute load average `loadAvg` on
/// `cores` CPUs: how oversubscribed the CPUs are (1 when not), capped at
/// `maxLoadFactor`. A load of 27 on 8 cores is 3.4: the calibration sample
/// saw only 2.2-2.5 there (issue #468).
double loadAvgFactor(double loadAvg, uint cores) pure nothrow @nogc
{
    const f = cores ? loadAvg / cores : 1;
    return f < 1 ? 1 : f > maxLoadFactor ? maxLoadFactor : f;
}

unittest
{
    assert(loadAvgFactor(0, 8) == 1 && loadAvgFactor(6, 8) == 1 && loadAvgFactor(4, 0) == 1);
    assert(loadAvgFactor(27, 8) == 27.0 / 8 && loadAvgFactor(1000, 4) == maxLoadFactor);
}

/// The first field of `/proc/loadavg` (the 1-minute load average); NaN when
/// `text` doesn't start with a number.
double parseLoadAvg(string text) pure
{
    import std.algorithm : findSplitBefore;
    import std.conv : to, ConvException;
    try return text.findSplitBefore(" ")[0].to!double;
    catch (ConvException) return double.nan;
}

unittest
{
    import std.math : isNaN;
    assert(parseLoadAvg("26.91 25.40 20.11 9/1234 5678\n") == 26.91);
    assert(parseLoadAvg("").isNaN && parseLoadAvg("x y").isNaN);
}

/// `loadAvgFactor` for this host now: from `/proc/loadavg` on Linux, from
/// `sysctl vm.loadavg` elsewhere (macOS, where every failure in issue #445 was
/// judged on a single calibration sample alone); 1 when neither reads.
double hostLoadFactor()
{
    import std.file : FileException, readText;
    import std.math : isNaN;
    import std.parallelism : totalCPUs;
    string text;
    try text = readText("/proc/loadavg");
    catch (FileException) text = sysctlLoadAvg(); // no procfs (macOS)
    const l = parseLoadAvg(text);
    return l.isNaN ? 1 : loadAvgFactor(l, totalCPUs);
}

/// `sysctl -n vm.loadavg` (macOS: `{ 2.31 1.98 1.75 }`) reshaped like
/// `/proc/loadavg`, its 1-minute average first; null when it can't run.
/// Called only once a module is over its plain limit, so the process costs
/// nothing on a passing run.
private string sysctlLoadAvg()
{
    import std.process : execute, ProcessException;
    try
    {
        const r = execute(["sysctl", "-n", "vm.loadavg"]);
        return r.status == 0 ? sysctlLoadAvgText(r.output) : null;
    }
    catch (ProcessException) return null; // no sysctl: the calibration alone decides
}

/// `sysctl -n vm.loadavg` output without its braces: `{ 2.31 1.98 1.75 }`
/// becomes `2.31 1.98 1.75`.
string sysctlLoadAvgText(string output) pure
{
    import std.string : strip;
    auto t = output.strip;
    if (t.length && t[0] == '{') t = t[1 .. $];
    if (t.length && t[$ - 1] == '}') t = t[0 .. $ - 1];
    return t.strip;
}

unittest
{
    // macOS's sysctl form parses like /proc/loadavg, and the factor stays in range.
    assert(parseLoadAvg(sysctlLoadAvgText("{ 2.31 1.98 1.75 }\n")) == 2.31);
    assert(sysctlLoadAvgText("") == "");
    const f = hostLoadFactor();
    assert(f >= 1 && f <= maxLoadFactor);
}

/// A thread's scheduler counters, in nanoseconds: time on a CPU and time
/// runnable, waiting for one.
struct SchedStat
{
    ulong cpuNs;
    ulong waitNs;
    /// Whether the counters were read; false where schedstat is unavailable.
    bool sampled;
}

/// The first two fields of a `/proc/.../schedstat` line; zeros when
/// unparsable.
SchedStat parseSchedStat(string schedstat) pure
{
    import std.array : split;
    import std.conv : to, ConvException;
    auto f = schedstat.split;
    if (f.length < 2) return SchedStat.init;
    try return SchedStat(f[0].to!ulong, f[1].to!ulong, true);
    catch (ConvException) return SchedStat.init;
}

/// Run-queue wait and on-CPU msecs between two samples over `wallMs` of wall
/// time. Not `sampled` (so the caller judges plain wall time, the fail-safe)
/// when either sample failed, a counter went backwards, or the deltas exceed
/// the wall time: a bad sample must never excuse work (issue #471).
ModuleRunDelta schedDelta(SchedStat start, SchedStat end, long wallMs) pure nothrow @nogc
{
    if (!start.sampled || !end.sampled || end.waitNs < start.waitNs || end.cpuNs < start.cpuNs)
        return ModuleRunDelta.init;
    const waitMs = cast(long)((end.waitNs - start.waitNs) / 1_000_000);
    const cpuMs = cast(long)((end.cpuNs - start.cpuNs) / 1_000_000);
    // One thread can't wait and run for longer than the wall time (1 ms of
    // slack for rounding between the clocks).
    if (waitMs < 0 || cpuMs < 0 || waitMs + cpuMs > wallMs + 1) return ModuleRunDelta.init;
    return ModuleRunDelta(waitMs, cpuMs, true);
}

/// What `schedDelta` found: the `ModuleRun` fields it fills.
struct ModuleRunDelta
{
    long waitMs;
    long cpuMs;
    bool sampled;
}

unittest // a failed or implausible sample falls back to wall time (issue #471)
{
    const a = SchedStat(1_000_000_000, 2_000_000_000, true);
    assert(schedDelta(a, SchedStat(1_500_000_000, 2_200_000_000, true), 1000) == ModuleRunDelta(200, 500, true));
    assert(schedDelta(SchedStat.init, a, 1000) == ModuleRunDelta.init);
    assert(schedDelta(a, SchedStat.init, 1000) == ModuleRunDelta.init);
    assert(schedDelta(a, SchedStat(900_000_000, 2_100_000_000, true), 1000) == ModuleRunDelta.init);
    assert(schedDelta(a, SchedStat(1_000_000_000, 5_000_000_000, true), 1000) == ModuleRunDelta.init);
}

unittest
{
    assert(parseSchedStat("2880000000 670000000 1234\n") == SchedStat(2_880_000_000, 670_000_000, true));
    assert(parseSchedStat("") == SchedStat.init && parseSchedStat("1 x 2") == SchedStat.init);
}

/// The watchdog's thread id, read once per sample.
private string currentWatchdogTid()
{
    import core.atomic : atomicLoad;
    return tidName(atomicLoad(watchdogTid));
}

/// Run-queue wait summed over the process's live threads (Linux
/// `/proc/self/task/*/schedstat`), leaving out the thread named `exclude`
/// (the watchdog: its wait is no worker the module blocks on, so it must
/// not excuse the module's blocked time, issue #522); not `sampled` where
/// unavailable.
SchedStat processWaitNs(string exclude = "")
{
    import std.file : dirEntries, FileException, readText, SpanMode;
    import std.path : baseName;
    SchedStat total;
    try
    {
        ThreadSample[] samples;
        foreach (e; dirEntries("/proc/self/task", SpanMode.shallow))
        {
            SchedStat st;
            try st = parseSchedStat(readText(e.name ~ "/schedstat"));
            catch (FileException) st = SchedStat.init; // exited or unreadable: sumThreadWaits fails closed
            samples ~= ThreadSample(e.name.baseName, st);
        }
        return sumThreadWaitsExcept(samples, exclude);
    }
    catch (FileException) return SchedStat.init; // no procfs (macOS): nothing is excused
}

/// One thread's scheduler counters, keyed by its `/proc/self/task` name.
struct ThreadSample
{
    string tid; /// the thread's `/proc/self/task` entry name
    SchedStat stat; /// its counters
}

/// The summed wait of `samples` leaving out the thread named `exclude` (the
/// watchdog, issue #522); fails closed like `sumThreadWaits`.
SchedStat sumThreadWaitsExcept(const ThreadSample[] samples, string exclude) pure nothrow
{
    SchedStat[] kept;
    foreach (s; samples)
        if (!exclude.length || s.tid != exclude) kept ~= s.stat;
    return sumThreadWaits(kept);
}

unittest // the watchdog's wait is left out of the other-thread credit (issue #522)
{
    const worker = SchedStat(0, 1_000, true);
    const dog = SchedStat(0, 50_000_000, true);
    const samples = [ThreadSample("10", worker), ThreadSample("11", dog), ThreadSample("12", worker)];
    assert(sumThreadWaitsExcept(samples, "11") == SchedStat(0, 2_000, true));
    assert(sumThreadWaitsExcept(samples, "") == SchedStat(0, 50_002_000, true));
    assert(sumThreadWaitsExcept(samples, "99") == SchedStat(0, 50_002_000, true));
    // An unreadable watchdog entry is excluded, not failed closed on.
    assert(sumThreadWaitsExcept([ThreadSample("10", worker), ThreadSample("11", SchedStat.init)], "11").sampled);
    assert(!sumThreadWaitsExcept([ThreadSample("10", SchedStat.init), ThreadSample("11", dog)], "11").sampled);
}

/// The summed wait of `samples`, or not `sampled` if any failed: a thread
/// missing from one snapshot but not the other would add its whole history
/// to the delta and could excuse an over-budget sleep (issue #471).
SchedStat sumThreadWaits(const SchedStat[] samples) pure nothrow
{
    SchedStat total;
    foreach (s; samples)
    {
        if (!s.sampled) return SchedStat.init;
        total.waitNs += s.waitNs;
    }
    total.sampled = true;
    return total;
}

unittest // parallel runners credit no other-thread wait (issue #471)
{
    import nano.safeio : Chan, Shared;
    static void busy() @safe { foreach (_; 0 .. 1000) { } }
    immutable all = [immutable TestEntry("nano.busy", &busy)];
    auto queue = Chan!size_t.make;
    auto results = Chan!ModuleRun.make;
    auto running = Shared!(immutable(Running)[]).make;
    queue.put(0);
    queue.close();
    runQueue(all, queue, results, running, [immutable HardLimit("", 10_000)], false);
    results.close();
    ModuleRun r;
    assert(results.take(r) && r.passed && r.otherWaitMs == 0);
}

unittest // one failed read or parse invalidates the whole snapshot (issue #471)
{
    const ok = SchedStat(5, 1_000, true);
    assert(sumThreadWaits([ok, ok]) == SchedStat(0, 2_000, true));
    assert(!sumThreadWaits([ok, SchedStat.init]).sampled);
    assert(!sumThreadWaits([ok, parseSchedStat("garbage")]).sampled);
    assert(sumThreadWaits([]).sampled);
}

/// The calling thread's scheduler counters so far (Linux
/// `/proc/thread-self/schedstat`); zeros where they aren't available, which
/// makes the budgets plain wall-clock as before.
SchedStat schedStat()
{
    import std.file : FileException, readText;
    try return parseSchedStat(readText("/proc/thread-self/schedstat"));
    catch (FileException) return SchedStat.init; // no schedstat (macOS, old kernels): judge on wall time
}

unittest
{
    assert(loadFactor(0) == 1 && loadFactor(calibrationIdleMs) == 1);
    assert(loadFactor(calibrationIdleMs * 2) == 2 && loadFactor(calibrationIdleMs * 100) == maxLoadFactor);
}

/// Times a fixed piece of the work the slow tests do: CPU, short sleeps and
/// spawning processes, so it slows down with the host the way they do.
/// Returns msecs.
long calibrate()
{
    import core.time : msecs;
    import std.process : spawnProcess, wait, Config;
    import std.stdio : File;
    import nano.clock : sleepFor;
    const start = monoNow;
    foreach (_; 0 .. 4)
        wait(spawnProcess(["/bin/sh", "-c", ":"], File("/dev/null", "r"), File("/dev/null", "w"),
            File("/dev/null", "w"), null, Config.none));
    foreach (_; 0 .. 4) sleepFor(1.msecs);
    ulong x = 1;
    foreach (ulong i; 0 .. 20_000_000) x = x * 6364136223846793005UL + i;
    // Keep the loop: a result the optimizer can't drop.
    if (x == 42) sleepFor(1.msecs);
    return since(start).total!"msecs";
}

private shared bool hogStop;

/// Burns CPU until `hogStop`: synthetic host load.
private void hog()
{
    import core.atomic : atomicLoad;
    ulong y = 1;
    while (!atomicLoad(hogStop)) foreach (ulong i; 0 .. 1000) y = y * 3 + i;
}

// The guard under synthetic load: busy threads on every core slow the
// calibration, so a module stretched by the same load passes; the same time
// on an idle host fails.
unittest
{
    import core.atomic : atomicStore;
    import std.file : exists;
    import std.parallelism : totalCPUs;
    import nano.safeio : spawnDaemon;
    if (!"scripts/slow-tests".exists) return;
    const idle = calibrate();
    atomicStore(hogStop, false);
    typeof(spawnDaemon(&hog))[] hogs;
    long loaded;
    {
        // Installed before the first start: a partial startup still stops
        // and joins every hog already running.
        scope (exit) { atomicStore(hogStop, true); foreach (ref h; hogs) h.join(); }
        foreach (_; 0 .. totalCPUs * 3) hogs ~= spawnDaemon(&hog);
        loaded = calibrate();
    }
    // External load can shift between samples, so the measured ordering is
    // only a diagnostic; the injected calibrations below are the checks.
    if (loaded <= idle)
    {
        import nano.safeio : stdErr;
        stdErr.writefln("note: synthetic load did not slow calibration (idle %s ms, loaded %s ms)",
            idle, loaded);
    }
    // A module 50% over its limit passes when the host is 2x slower...
    auto runs = [ModuleRun("nano.nonesuch", defaultBudgetMs * 3 / 2, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs * 2, () => 1.0);
    assert(runs[0].passed);
    // ...and fails on an idle host, or when far over even a capped factor.
    runs = [ModuleRun("nano.nonesuch", defaultBudgetMs * 3 / 2, true),
        ModuleRun("nano.nonesuch2", cast(long)(defaultBudgetMs * maxLoadFactor) + 1, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs / 2, () => 1.0);
    assert(!runs[0].passed && !runs[1].passed);
    // The measured load feeds the same path.
    runs = [ModuleRun("nano.nonesuch", cast(long)(defaultBudgetMs * loadFactor(loaded)), true)];
    checkBudgets(runs, 1.0, false, 0, () => loaded, () => 1.0);
    assert(runs[0].passed);
    // A spike measured right after a module counts though the run's start
    // and end were idle (issue #406); it doesn't lift other modules.
    runs = [ModuleRun("nano.nonesuch", defaultBudgetMs * 3, true, null, calibrationIdleMs * 4),
        ModuleRun("nano.nonesuch2", defaultBudgetMs * 3, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs / 2, () => 1.0);
    assert(runs[0].passed && !runs[1].passed);
    // Without scheduler counters (macOS) the load average counts too: a
    // calibration that saw 1.7x does not fail a module 2x over its limit on
    // a host whose load average per core is 3 (issue #445).
    const mild = calibrationIdleMs * 17 / 10;
    runs = [ModuleRun("nano.nonesuch", defaultBudgetMs * 2, true)];
    checkBudgets(runs, 1.0, false, 0, () => mild, () => 1.0, false);
    assert(!runs[0].passed, "the calibration alone fails it");
    runs = [ModuleRun("nano.nonesuch", defaultBudgetMs * 2, true)];
    checkBudgets(runs, 1.0, false, 0, () => mild, () => 3.0, false);
    assert(runs[0].passed, runs[0].reason);
    // Where the counters exist, an unsampled run is not excused by it (#471).
    runs = [ModuleRun("nano.nonesuch", defaultBudgetMs * 2, true)];
    checkBudgets(runs, 1.0, false, 0, () => mild, () => 3.0, true);
    assert(!runs[0].passed);
    // The factor is still capped: far over the cap fails at any load.
    runs = [ModuleRun("nano.nonesuch", cast(long)(defaultBudgetMs * maxLoadFactor) + 1, true)];
    checkBudgets(runs, 1.0, false, 0, () => mild, () => maxLoadFactor, false);
    assert(!runs[0].passed);
}

unittest // run-queue wait and the load average excuse contention, never a sleep (issue #468)
{
    import std.file : exists;
    if (!"scripts/slow-tests".exists) return;
    // 3 s of wall time, 2.2 s of it waiting for a CPU: the tests took 800 ms.
    auto runs = [ModuleRun("nano.nonesuch", 3000, true, null, 0, 2200, 0, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs / 2L, () => 1.0, true);
    assert(runs[0].passed, runs[0].reason);
    // The same wall time without run-queue wait is a sleep: it fails idle...
    runs = [ModuleRun("nano.nonesuch", 3000, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs / 2L, () => 1.0, true);
    assert(!runs[0].passed && runs[0].reason == "time limit 3000/1000 ms", runs[0].reason);
    // ...and a module over by its own time reports both parts.
    runs = [ModuleRun("nano.nonesuch", 3000, true, null, 0, 500, 0, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs / 2L, () => 1.0, true);
    assert(runs[0].reason == "time limit 2500/1000 ms (3000 ms wall, 500 ms waiting for a CPU, 0 ms on a CPU)", runs[0].reason);
    // A load average 3.4x the cores excuses CPU time though the sample was idle...
    runs = [ModuleRun("nano.nonesuch", 3300, true, null, 0, 0, 3300, true),
        ModuleRun("nano.nonesuch2", 3500, true, null, 0, 0, 3500, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs / 2L, () => loadAvgFactor(27, 8), true);
    assert(runs[0].passed && !runs[1].passed);
    // ...but never a sleep: no CPU time, so the loaded host doesn't lift it.
    runs = [ModuleRun("nano.nonesuch", 3000, true), ModuleRun("nano.nonesuch2", 1100, true, null, 0, 0, 100, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs / 2L, () => loadAvgFactor(27, 8), true);
    assert(!runs[0].passed && !runs[1].passed, runs[0].reason);
    // Calibration and load average don't multiply: the larger one, capped, scales CPU time.
    runs = [ModuleRun("nano.nonesuch", 9000, true, null, 0, 0, 9000, true),
        ModuleRun("nano.nonesuch2", 8000, true, null, 0, 0, 8000, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs * 2L, () => maxLoadFactor, true);
    assert(!runs[0].passed && runs[1].passed, runs[0].reason);
    // A slow calibration doesn't excuse a sleep either when the counters exist.
    runs = [ModuleRun("nano.nonesuch", 3000, true, null, 0, 0, 1, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs * 3L, () => 1.0, true);
    assert(!runs[0].passed, runs[0].reason);
    // Even when both deltas truncate to 0 ms: sampled counters, not nonzero deltas, decide.
    runs = [ModuleRun("nano.nonesuch", 1100, true, null, 0, 0, 0, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs * 3L, () => 1.0, true);
    assert(!runs[0].passed, runs[0].reason);
    // A failed sample (issue #471): its stray wait is ignored, wall time is judged.
    runs = [ModuleRun("nano.nonesuch", 3000, true, null, 0, 2500, 0, false)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs / 2L, () => 1.0, true);
    assert(!runs[0].passed && runs[0].reason == "time limit 3000/1000 ms", runs[0].reason);
    // A contended worker (issue #471): the module thread blocks on it, so
    // its own counters show no wait; the calibration taken right after the
    // module saw the contention and scales the blocked time.
    runs = [ModuleRun("nano.nonesuch", 2500, true, null, calibrationIdleMs * 3L, 0, 100, true, 2000)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs / 2L, () => 1.0, true);
    assert(runs[0].passed, runs[0].reason);
    // A fixed sleep under a load spike (#469): no other thread waited, so
    // the post-module calibration excuses none of it.
    runs = [ModuleRun("nano.nonesuch", 3000, true, null, calibrationIdleMs * 3L, 0, 0, true, 0)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs / 2L, () => 1.0, true);
    assert(!runs[0].passed, runs[0].reason);
    // ...and other threads' wait excuses only that much of it.
    runs = [ModuleRun("nano.nonesuch", 3000, true, null, calibrationIdleMs * 3L, 0, 0, true, 500)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs / 2L, () => 1.0, true);
    assert(!runs[0].passed, runs[0].reason);
    // ...but the same blocked time on an idle host still fails.
    runs = [ModuleRun("nano.nonesuch", 2500, true, null, 0, 0, 100, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs / 2L, () => 1.0, true);
    assert(!runs[0].passed, runs[0].reason);
    // Without counters (macOS) the calibration still scales the whole time.
    runs = [ModuleRun("nano.nonesuch", 1100, true)];
    checkBudgets(runs, 1.0, false, 0, () => calibrationIdleMs * 3L, () => 1.0, false);
    assert(runs[0].passed, runs[0].reason);
}

/// `module rest-of-line` entries of a scripts/ list (`#` comments, blank
/// lines skipped); empty when the file is missing.
string[string] listedModules(string file)
{
    import std.algorithm : findSplit, startsWith;
    import std.file : exists, readText;
    import std.string : lineSplitter, strip;
    string[string] r;
    if (!file.exists) return r;
    foreach (line; file.readText.lineSplitter)
    {
        auto l = line.strip;
        if (!l.length || l.startsWith("#")) continue;
        auto parts = l.findSplit(" ");
        r[parts[0]] = parts[2].strip;
    }
    return r;
}

unittest // the watchdog publishes its thread id for the credit to leave out (issue #522)
{
    import core.atomic : atomicLoad;
    import core.time : msecs;
    import nano.clock : sleepFor;
    import nano.safeio : Shared, spawn;
    // The suite's watchdog (or this one) publishes its id; outside Linux
    // there is none and nothing is credited anyway.
    auto stop = Shared!bool.make(false);
    auto running = Shared!(immutable(Running)[]).make;
    const before = atomicLoad(watchdogTid);
    auto t = spawn(&watchdog, running, stop);
    {
        scope (exit) { stop.update((ref bool b) { b = true; }); t.join(); }
        foreach (_; 0 .. 200)
        {
            if (atomicLoad(watchdogTid) != before) break;
            sleepFor(1.msecs);
        }
        const tid = atomicLoad(watchdogTid);
        if (tid)
        {
            assert(tid != ownTid());
            // Its entry is left out of the process total.
            const all = processWaitNs();
            const without = processWaitNs(tidName(tid));
            assert(!all.sampled || without.sampled);
        }
    }
}
