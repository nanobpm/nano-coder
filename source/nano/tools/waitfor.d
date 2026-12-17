/// The `wait_for` tool (issue #489): poll a command until its output (or
/// exit code) shows a condition holds, within the current turn. Cheaper than
/// a `timer_set` per check (no new turn) and, unlike a `sleep` loop in bash,
/// cancellable within a second and subject to the same permission check as
/// `bash` once, up front.
///
/// The loop (`waitFor`) takes the command runner and the progress sink as
/// arguments, and reads time through `nano.clock`, so tests drive it with a
/// fake clock and a fake runner. Memory per call is bounded: only the last
/// check's output tail (`tailCap` bytes) is kept.
module nano.tools.waitfor;

@safe:

import core.time : Duration, MonoTime, seconds, minutes, msecs;
import std.format : format;
import std.json;
import nano.clock : monoNow, sleepFor;
import nano.control : cancelRequested;
import nano.llm : ToolDefinition;
import nano.tools : ToolError, requireString, optString;

/// The tool's name.
enum toolName = "wait_for";

/// Shortest allowed poll interval: a tighter loop is a busy wait.
enum Duration minInterval = 5.seconds;
/// Longest allowed wait in one call; longer waits belong to `timer_set`.
enum Duration maxTimeout = 60.minutes;
/// Defaults when the call leaves them out.
enum Duration defaultInterval = 30.seconds, defaultTimeout = 20.minutes;
/// Bytes of the last check's output kept for the result.
enum size_t tailCap = 4096;
/// Bytes of each stream kept from one check: `until` and `fail` match
/// within the last this many bytes, so a noisy command stays bounded.
enum size_t captureCap = 256 * 1024;
/// How often the wait loop polls for cancellation while it sleeps.
enum Duration cancelSlice = 250.msecs;

/// The tool definition offered to the model.
ToolDefinition definition() pure
{
    return ToolDefinition(toolName,
        "Re-run a shell command every `interval` until its stdout matches `until` (a regex) and/or it exits "
        ~ "with `exit`, or `fail` matches, or `timeout` passes; returns how it ended and the last output's tail. "
        ~ "The command passes the same permission checks as bash. Prefer it over timer_set for waits of up to "
        ~ "an hour inside this turn (a PR merging, CI finishing, a deploy settling); use timer_set for longer "
        ~ "waits or when you should stop and come back later.",
        parseJSON(`{
            "type": "object",
            "properties": {
                "command": { "type": "string", "description": "Command to run with bash -c at each check" },
                "until": { "type": "string", "description": "Regex on stdout: the wait is met when it matches" },
                "exit": { "type": "integer", "description": "Exit code that meets the wait (with until, both must hold)" },
                "fail": { "type": "string", "description": "Regex on stdout+stderr that ends the wait as failed at once, e.g. CLOSED|FAILURE" },
                "interval": { "type": "string", "description": "Time between checks, e.g. \"30s\" (default 30s, min 5s)" },
                "timeout": { "type": "string", "description": "Give up after this long, e.g. \"20m\" (default 20m, max 60m)" }
            },
            "required": ["command"]
        }`));
}

/// A parsed, validated call.
struct WaitSpec
{
    string command;
    string until;      /// regex on stdout (null: not used)
    bool hasExit;
    int exitCode;
    string fail;       /// regex on stdout+stderr (null: not used)
    Duration interval = defaultInterval;
    Duration timeout = defaultTimeout;
}

/// What one check of the command produced.
struct Check
{
    string stdout_;
    string stderr_;
    int exitCode;
    bool cancelled; /// the turn was cancelled while it ran
    bool timedOut;  /// killed at the per-check deadline
}

/// Runs the command once, killing it after `timeout`.
alias Runner = Check delegate(string command, Duration timeout) @safe;

/// How a wait ended.
enum WaitEnd { met, timeout, failed, cancelled }

/// The result: the text for the model and the figures for the session log.
struct WaitResult
{
    string text;
    WaitEnd end;
    size_t checks;
    long elapsedMs;

    /// The `wait` object logged on the tool result (`nano-coder stats tools`).
    string logJson() const
    {
        JSONValue j;
        j["checks"] = checks;
        j["outcome"] = endName(end);
        j["elapsed_ms"] = elapsedMs;
        return j.toString;
    }
}

/// The outcome's log name.
string endName(WaitEnd e) pure nothrow @nogc
{
    final switch (e)
    {
        case WaitEnd.met: return "met";
        case WaitEnd.timeout: return "timeout";
        case WaitEnd.failed: return "failed";
        case WaitEnd.cancelled: return "cancelled";
    }
}

private Duration durationArg(JSONValue args, string name, Duration def)
{
    auto v = name in args;
    if (v is null || v.type == JSONType.null_) return def;
    if (v.type == JSONType.integer) return v.integer.seconds;
    if (v.type != JSONType.string)
        throw new ToolError(format(`wait_for argument "%s" must be a duration like "30s"`, name));
    import nano.timers : parseDelay, TimerError;
    try return parseDelay(v.str).seconds;
    catch (TimerError e) throw new ToolError(format(`wait_for argument "%s": %s`, name, e.msg));
}

/// Parse and validate the call's arguments (regexes included).
WaitSpec parseSpec(JSONValue args)
{
    if (args.type != JSONType.object) throw new ToolError("wait_for arguments must be a JSON object");
    WaitSpec s;
    s.command = requireString(args, "command", toolName);
    import std.string : indexOf, strip;
    if (!s.command.strip.length) throw new ToolError(`wait_for argument "command" is empty`);
    if (s.command.indexOf('\0') >= 0) throw new ToolError(`wait_for argument "command" contains a NUL byte`);
    s.until = optString(args, "until");
    s.fail = optString(args, "fail");
    if (auto e = "exit" in args)
    {
        if (e.type != JSONType.integer) throw new ToolError(`wait_for argument "exit" must be an integer`);
        s.hasExit = true;
        import std.conv : to, ConvException;
        try s.exitCode = e.integer.to!int;
        catch (ConvException) throw new ToolError(`wait_for argument "exit" is out of range`);
    }
    if (!s.until.length && !s.hasExit)
        throw new ToolError(`wait_for needs "until" (a regex on stdout) or "exit" (an exit code)`);
    foreach (pair; [["until", s.until], ["fail", s.fail]])
        if (pair[1].length)
        {
            import std.regex : regex, RegexException;
            try { auto re = regex(pair[1]); }
            catch (RegexException e) throw new ToolError(format(`wait_for argument "%s" is not a valid regex: %s`, pair[0], e.msg));
        }
    s.interval = durationArg(args, "interval", defaultInterval);
    s.timeout = durationArg(args, "timeout", defaultTimeout);
    if (s.interval < minInterval) throw new ToolError(`wait_for argument "interval" must be at least 5s`);
    if (s.timeout <= Duration.zero || s.timeout > maxTimeout)
        throw new ToolError(`wait_for argument "timeout" must be more than 0 and at most 60m; use timer_set for longer waits`);
    return s;
}

/// `d` as `4m10s` (or `12s`).
string shortDuration(Duration d) pure
{
    auto t = d.total!"seconds";
    if (t < 0) t = 0;
    return t >= 60 ? format("%sm%02ss", t / 60, t % 60) : format("%ss", t);
}

/// At most the last `cap` bytes of `text`, cut on a UTF-8 boundary, as a
/// fresh copy so the full output can be collected.
string tailBytes(string text, size_t cap) pure
{
    if (text.length <= cap) return text.idup;
    size_t from = text.length - cap;
    while (from < text.length && (text[from] & 0xC0) == 0x80) from++;
    return ("…" ~ text[from .. $]).idup;
}

/// Longest command head shown in the progress row: short enough that the
/// row (with its timing) fits beside the status bar's other segments.
enum size_t commandHeadCap = 24;

/// The command's head, one line, for the progress row; control characters
/// (escapes included) are dropped so the command can't drive the terminal.
string shortCommand(string command)
{
    import std.algorithm : map;
    import std.array : array;
    import std.conv : to;
    import std.regex : regex, replaceAll;
    import std.string : strip;
    import std.utf : byDchar;
    // Every control (ESC, CR, BEL, C1 …) becomes a space: no escape survives.
    command = command.byDchar.map!(c => c < 0x20 || (c >= 0x7f && c < 0xa0) ? dchar(' ') : c).array.to!string;
    auto chars = command.replaceAll(regex(`\s+`), " ").strip.to!dstring;
    return chars.length > commandHeadCap ? (chars[0 .. commandHeadCap] ~ "…"d).to!string : chars.to!string;
}

/// The progress row: `waiting for <cmd> · 3m12s · next check 12s`.
string progressText(string command, Duration elapsed, Duration untilNext)
{
    return format("waiting for %s · %s · next check %s", shortCommand(command),
        shortDuration(elapsed), shortDuration(untilNext + 999.msecs));
}

/// Poll `s.command` through `run` until it meets, fails, times out or the
/// turn is cancelled. `progress` (may be null) gets the progress row about
/// every `cancelSlice` while it sleeps.
WaitResult waitFor(const ref WaitSpec s, scope Runner run, scope void delegate(string) @safe progress = null)
{
    import std.regex : regex, matchFirst;
    import std.algorithm : min, max;
    auto start = monoNow;
    auto deadline = start + s.timeout;
    WaitResult r;
    string lastBoth;
    int lastExit;
    bool any;
    WaitEnd end;
    outer: for (;;)
    {
        if (cancelRequested()) { end = WaitEnd.cancelled; break; }
        auto left = deadline - monoNow;
        // No check starts at or after the deadline: one that met then
        // would report `met` after the timeout.
        if (any && left <= Duration.zero) { end = WaitEnd.timeout; break; }
        auto c = run(s.command, left > Duration.zero ? left : 1.seconds);
        r.checks++;
        any = true;
        lastExit = c.exitCode;
        auto both = c.stderr_.length ? c.stdout_ ~ (c.stdout_.length ? "\n" : "") ~ c.stderr_ : c.stdout_;
        // Keep the last check's raw output (bounded by captureCap per
        // stream); it is masked once, after the loop, so redactions are
        // recorded for the reported check only, not for every discarded one.
        lastBoth = both;
        if (c.cancelled || cancelRequested()) { end = WaitEnd.cancelled; break; }
        if (s.fail.length && !matchFirst(both, regex(s.fail)).empty) { end = WaitEnd.failed; break; }
        bool met = !c.timedOut
            && (!s.hasExit || c.exitCode == s.exitCode)
            && (!s.until.length || !matchFirst(c.stdout_, regex(s.until)).empty);
        if (met) { end = WaitEnd.met; break; }
        auto now = monoNow;
        if (now + s.interval >= deadline)
        {
            // The next check would fall at or past the deadline: sleep out
            // the rest of the timeout, then give up without polling again.
            while (monoNow < deadline)
            {
                if (cancelRequested()) { end = WaitEnd.cancelled; break outer; }
                auto t = monoNow;
                if (progress !is null) progress(progressText(s.command, t - start, deadline - t));
                sleepFor(min(cancelSlice, deadline - t));
            }
            end = WaitEnd.timeout;
            break;
        }
        auto next = now + s.interval;
        while (monoNow < next)
        {
            if (cancelRequested()) { end = WaitEnd.cancelled; break outer; }
            auto t = monoNow;
            if (progress !is null) progress(progressText(s.command, t - start, next - t));
            sleepFor(min(cancelSlice, next - t));
        }
    }
    // Mask before the cut: a cut through a credential leaves a fragment
    // no detector recognises (the conditions saw the raw output).
    auto tail = any ? tailBytes(outputMask is null ? lastBoth : outputMask(lastBoth), tailCap) : "";
    lastBoth = null;
    auto elapsed = monoNow - start;
    r.end = end;
    r.elapsedMs = elapsed.total!"msecs";
    auto checks = r.checks == 1 ? "1 check" : format("%s checks", r.checks);
    final switch (end)
    {
        case WaitEnd.met: r.text = format("met after %s (%s)", checks, shortDuration(elapsed)); break;
        case WaitEnd.timeout: r.text = format("timed out after %s (%s)", checks, shortDuration(elapsed)); break;
        case WaitEnd.failed: r.text = format("failed after %s (%s): output matched fail regex", checks, shortDuration(elapsed)); break;
        case WaitEnd.cancelled: r.text = format("cancelled after %s (%s)", checks, shortDuration(elapsed)); break;
    }
    if (any)
        r.text ~= format("\n\nLast output (exit %s):\n%s", lastExit, tail.length ? tail : "(no output)");
    return r;
}

/// The real runner: `nano.tools.bash.runTail` under the session's sandbox,
/// with the env-backed named secrets' source variables (`stripEnv`) removed
/// from every poll, as `bash` does, so a poll can't bypass a secret's `allow`.
Runner bashRunner(const imported!"nano.sandbox".SandboxConfig sandbox, const string[] stripEnv = null)
{
    return (string command, Duration timeout) {
        import nano.tools.bash : runTail;
        auto b = runTail(command, timeout, captureCap, sandbox, stripEnv);
        return Check(b.stdout_, b.stderr_, b.exitCode, b.cancelled, b.timedOut);
    };
}

/// Masks secrets in a check's output before it is cut to the tail (set by
/// the front-end to the session's mask, which also records the
/// redactions on the call; null: no masking here).
string delegate(string) @safe outputMask;

/// Where the progress row goes (set by the front-end; null: nowhere).
void delegate(string) @safe progressSink;

/// `sink`, called at most once per `every` (the first call passes): a
/// supervisor heartbeat built from the per-second progress rows, so a long
/// wait stays visible without flooding the stream.
void delegate(string) @safe throttled(void delegate(string) @safe sink, Duration every)
{
    bool sent;
    MonoTime last;
    return (string line) {
        auto t = monoNow;
        if (sent && t - last < every) return;
        sent = true;
        last = t;
        sink(line);
    };
}

/// The richer handler the agent calls to get the log figures too.
alias WaitHandler = WaitResult delegate(JSONValue args) @safe;

/// Parse `args` and wait with `run`.
WaitResult execute(JSONValue args, scope Runner run)
{
    auto s = parseSpec(args);
    return waitFor(s, run, progressSink);
}

version (unittest)
private imported!"nano.clock".FakeClock fakeClock()
{
    import nano.clock : FakeClock;
    import std.datetime.systime : SysTime;
    import std.datetime.date : DateTime;
    import std.datetime.timezone : UTC;
    return FakeClock.install(SysTime(DateTime(2026, 1, 1), UTC()));
}

unittest // met on the 3rd check
{
    import std.algorithm : canFind, startsWith;
    import std.exception : collectExceptionMsg;
    auto clock = fakeClock();
    size_t n;
    Runner run = (string c, Duration t) { n++; return Check(n >= 3 ? "MERGED\n" : "OPEN\n", "", 0); };
    string[] rows;
    auto r = execute(parseJSON(`{"command":"gh pr view 1","until":"^MERGED","interval":"30s","timeout":"20m"}`), run);
    assert(r.end == WaitEnd.met && r.checks == 3, r.text);
    assert(r.text.startsWith("met after 3 checks (1m00s)"), r.text);
    assert(r.text.canFind("MERGED"), r.text);
    assert(r.elapsedMs == 60_000);
    assert(parseJSON(r.logJson)["outcome"].str == "met");
    assert(parseJSON(r.logJson)["checks"].integer == 3);
}

unittest // exit code condition and progress rows
{
    import std.algorithm : canFind, startsWith;
    import std.exception : collectExceptionMsg;
    auto clock = fakeClock();
    size_t n;
    Runner run = (string c, Duration t) { n++; return Check("", "", n >= 2 ? 0 : 1); };
    string[] rows;
    auto s = parseSpec(parseJSON(`{"command":"test -e x","exit":0,"interval":"10s"}`));
    auto r = waitFor(s, run, (string l) { rows ~= l; });
    assert(r.end == WaitEnd.met && r.checks == 2);
    assert(rows.length && rows[0] == "waiting for test -e x · 0s · next check 10s", rows[0]);
}

unittest // timeout
{
    import std.algorithm : canFind, startsWith;
    import std.exception : collectExceptionMsg;
    auto clock = fakeClock();
    Runner run = (string c, Duration t) => Check("OPEN", "", 0);
    auto r = execute(parseJSON(`{"command":"x","until":"MERGED","interval":"1m","timeout":"5m"}`), run);
    assert(r.end == WaitEnd.timeout, r.text);
    assert(r.checks == 5, r.text); // at 0,1,2,3,4 minutes: none at the deadline
    assert(r.text.startsWith("timed out after 5 checks (5m00s)"), r.text);
    assert(parseJSON(r.logJson)["outcome"].str == "timeout");
}

unittest // the progress row drops terminal controls and stays short
{
    import std.algorithm : canFind;
    auto c = shortCommand("echo \x1b]0;pwned\x07\x1b[2J\r\u009bdone");
    assert(!c.canFind('\x1b') && !c.canFind('\x07') && !c.canFind('\r') && !c.canFind('\u009b'), c);
    import std.range : walkLength;
    assert(shortCommand("gh pr view 496 --repo nanobpm/nano-coder --json state").walkLength == commandHeadCap + 1);
}

unittest // redactions are recorded for the reported check only, not every poll
{
    auto clock = fakeClock();
    size_t masked;
    outputMask = (string s) @safe { masked++; return s; };
    scope (exit) outputMask = null;
    Runner run = (string c, Duration t) => Check("OPEN", "", 0);
    auto r = execute(parseJSON(`{"command":"x","until":"MERGED","interval":"1m","timeout":"5m"}`), run);
    assert(r.checks == 5 && masked == 1, r.text);
}

unittest // a long interval never polls past the timeout
{
    auto clock = fakeClock();
    size_t n;
    Runner late = (string c, Duration t) { n++; return Check(n >= 2 ? "MERGED" : "OPEN", "", 0); };
    auto r = execute(parseJSON(`{"command":"x","until":"MERGED","interval":"30s","timeout":"5s"}`), late);
    assert(r.end == WaitEnd.timeout && r.checks == 1, r.text);
    assert(r.elapsedMs == 5_000, r.text);
}

unittest // the output is masked before it is cut to the tail
{
    import std.algorithm : canFind;
    import std.array : replicate;
    auto clock = fakeClock();
    outputMask = (string s) @safe { import std.array : replace; return s.replace("SECRETVALUE", "[redacted:token]"); };
    scope (exit) outputMask = null;
    // The secret straddles the tail cut: the raw tail would start at "VALUE"
    // (11 + pad + 7 == tailCap + 6), so only masking first keeps it out.
    auto out_ = "SECRETVALUE" ~ "x".replicate(tailCap - 7 - 5);
    Runner run = (string c, Duration t) => Check(out_ ~ "\nMERGED", "", 0);
    auto r = execute(parseJSON(`{"command":"x","until":"MERGED"}`), run);
    assert(r.end == WaitEnd.met);
    assert(!r.text.canFind("VALUE"), r.text);
    assert(r.text.canFind("xxx"), r.text);
}

unittest // the fail regex ends the wait at once
{
    import std.algorithm : canFind, startsWith;
    import std.exception : collectExceptionMsg;
    auto clock = fakeClock();
    size_t n;
    Runner run = (string c, Duration t) { n++; return Check(n == 2 ? "CLOSED" : "OPEN", "", 0); };
    auto r = execute(parseJSON(`{"command":"x","until":"MERGED","fail":"CLOSED|FAILURE"}`), run);
    assert(r.end == WaitEnd.failed && r.checks == 2, r.text);
    assert(parseJSON(r.logJson)["outcome"].str == "failed");
}

unittest // cancellation stops the wait between checks
{
    import std.algorithm : canFind, startsWith;
    import std.exception : collectExceptionMsg;
    import nano.control : pushCancelScope, popCancelScope;
    import core.atomic : atomicStore;
    auto clock = fakeClock();
    auto flag = new shared bool;
    pushCancelScope(flag);
    scope (exit) popCancelScope();
    size_t n;
    Runner run = (string c, Duration t) { n++; return Check("OPEN", "", 0); };
    size_t rows;
    auto s = parseSpec(parseJSON(`{"command":"x","until":"MERGED","interval":"30s"}`));
    auto r = waitFor(s, run, (string l) { if (++rows == 3) atomicStore(*flag, true); });
    assert(r.end == WaitEnd.cancelled && r.checks == 1, r.text);
    // Cancelled within a second of the request: 3 slices of 250 ms.
    assert(r.elapsedMs <= 1000, r.text);
    assert(parseJSON(r.logJson)["outcome"].str == "cancelled");
}

unittest // the output tail is capped in bytes on a UTF-8 boundary
{
    import std.algorithm : canFind, startsWith;
    import std.exception : collectExceptionMsg;
    import std.array : replicate;
    import std.utf : validate;
    auto clock = fakeClock();
    Runner run = (string c, Duration t) => Check("é".replicate(10_000) ~ "MERGED", "", 0);
    auto r = execute(parseJSON(`{"command":"x","until":"MERGED"}`), run);
    assert(r.end == WaitEnd.met);
    validate(r.text);
    assert(r.text.length < tailCap + 200, format("%s", r.text.length));
    assert(r.text.canFind("MERGED"));
    assert(tailBytes("abcdef", 3) == "…def");
}

unittest // argument validation
{
    import std.algorithm : canFind, startsWith;
    import std.exception : collectExceptionMsg;
    auto m = (string j) => collectExceptionMsg(parseSpec(parseJSON(j)));
    assert(m(`{"command":"x"}`).canFind(`"until"`));
    assert(m(`{"until":"a"}`).canFind("missing"));
    assert(m(`{"command":"x","until":"a","interval":"2s"}`).canFind("at least 5s"));
    assert(m(`{"command":"x","until":"a","timeout":"2h"}`).canFind("timer_set"));
    assert(m(`{"command":"x","until":"("}`).canFind("regex"));
    assert(m(`{"command":"x","exit":"0"}`).canFind("integer"));
    assert(m(`{"command":"x","until":"a","interval":"soon"}`).canFind("interval"));
    assert(m(`{"command":"x","until":"a","interval":"10s","timeout":"1h"}`) is null);
}

unittest // a throttled heartbeat fires through a long fake-clock wait
{
    auto clock = fakeClock();
    size_t n;
    Runner run = (string c, Duration t) { n++; return Check("", "", n >= 4 ? 0 : 1); };
    string[] beats;
    auto s = parseSpec(parseJSON(`{"command":"x","exit":0,"interval":"10m","timeout":"1h"}`));
    auto r = waitFor(s, run, throttled((string l) { beats ~= l; }, 60.seconds));
    assert(r.end == WaitEnd.met && r.checks == 4);
    assert(beats.length >= 29 && beats.length <= 31, format("%s", beats.length)); // ~one per minute over 30m
}
