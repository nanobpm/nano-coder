/// `nano-coder stats reminders` (issue #449): how often each kind of harness
/// reminder fired over the saved session logs, how many bytes it cost, and
/// how often the model then did what it asked within a few calls, against a
/// baseline (the same action in any window of the same sessions). The rate
/// says whether the model followed a reminder, not whether the task went
/// better; it is the cheap signal that picks which kinds to A/B.
///
/// A tool result logged since #449 carries its kinds (`reminders`); older
/// logs are classified by the reminders' fixed text.
module nano.reminder_stats;

@safe:

import std.algorithm : canFind, startsWith;
import std.format : format;
import std.json;
import std.traits : EnumMembers;
import nano.llm : Message, Role, ToolCall;
import nano.reminders : ReminderKind, kindName, parseKind;
import nano.arith : saturatingSub;

/// Calls after a reminder in which a follow-up counts.
enum size_t followUpWindow = 2;

/// Text that identifies each kind in a tool result (old, untagged logs and
/// the byte count). Kept in step with the reminders' wording.
string marker(ReminderKind k) pure nothrow @nogc
{
    final switch (k)
    {
        case ReminderKind.memoryRecall: return "note from an earlier session";
        case ReminderKind.planNudge: return "Your plan has not changed in";
        case ReminderKind.planSuggest: return "tool calls so far. If several steps remain";
        case ReminderKind.memorySave: return "tool calls without a memory save";
        case ReminderKind.historyHint: return "it may only be in the conversation, not on disk";
        case ReminderKind.loopWarning: return "You have now made this same";
        case ReminderKind.loopHardStop: return "it has repeated too many times";
        case ReminderKind.verifyBeforeComplete: return "You changed files after your last check";
    }
}

/// What a reminder of kind `k` asks for, as a test on the next call's tool
/// name (none: no single action to measure).
private bool asked(ReminderKind k, string tool, out bool measurable) pure nothrow
{
    measurable = true;
    final switch (k)
    {
        case ReminderKind.planNudge, ReminderKind.planSuggest: return tool.startsWith("plan_");
        case ReminderKind.memorySave: return tool == "memory_save";
        case ReminderKind.historyHint: return tool == "history_search" || tool == "history_read";
        case ReminderKind.verifyBeforeComplete: return tool == "bash";
        case ReminderKind.memoryRecall, ReminderKind.loopWarning, ReminderKind.loopHardStop:
            measurable = false;
            return false;
    }
}

/// One assistant step: the tools it called, and for the loop warning a
/// hash of each full call (the arguments can be megabytes; only equality
/// matters).
private struct Step
{
    string[] tools;
    size_t[] calls; /// hash of name + arguments, to tell a changed call from a repeat
    string[] commands; /// a bash call's command (null otherwise), for the detector's equivalence
    size_t[] rests; /// hash of a bash call's other arguments, which must match as in the detector
}

/// The longest bash command kept for the loop-warning comparison; a longer
/// one is compared by hash only, so a tally stays small.
private enum size_t maxCommandBytes = 4096;

/// A bash call's command, or null (other tools, or too long to keep).
private string bashCommand(const ref ToolCall c) pure
{
    if (c.name != "bash" || c.arguments.type != JSONType.object) return null;
    if (auto v = "command" in c.arguments.objectNoRef)
        if (v.type == JSONType.string && v.str.length <= maxCommandBytes) return v.str;
    return null;
}

/// Hash of a bash call's arguments other than `command` (timeout and the
/// like): the detector's fingerprint includes them, so a retry that changes
/// one is a changed call, not a repeat.
private size_t bashRest(const ref ToolCall c) pure
{
    if (c.arguments.type != JSONType.object) return 0;
    JSONValue[string] rest;
    foreach (k, v; c.arguments.objectNoRef) if (k != "command") rest[k] = v;
    import nano.safeio : jsonText;
    return hashOf(JSONValue(rest).jsonText);
}

/// One session reduced as its messages stream past: steps, reminder hits
/// and byte counts, never the messages themselves, so a session's footprint
/// does not grow with its tool output.
struct SessionTally
{
    private Step[] steps;
    private size_t[ReminderKind.max + 1] seen, bytes;
    // (kind, index of the next step, the call that got the reminder)
    private static struct Hit { ReminderKind kind; size_t next; size_t call; bool hasCall; string command; size_t rest; }
    private Hit[] hits;
    private size_t[string] callOf; // tool call id -> hash of name + args
    private string[string] commandOf; // tool call id -> bash command
    private size_t[string] restOf; // tool call id -> hash of the other bash arguments
    private size_t tagged;

    /// Add the next message of the session (in log order).
    void add(const ref Message m) pure
    {
        if (m.role == Role.assistant)
        {
            // A final answer (no tools) is still an observed step: a
            // reminder it follows was not acted on, rather than unmeasured.
            Step s;
            foreach (ref c; m.toolCalls)
            {
                s.tools ~= c.name;
                immutable h = callHash(c.name, c.encodedArguments);
                s.calls ~= h;
                callOf[c.id] = h;
                auto cmd = bashCommand(c);
                s.commands ~= cmd;
                immutable rest = cmd !is null ? bashRest(c) : 0;
                s.rests ~= rest;
                if (cmd !is null)
                {
                    commandOf[c.id] = cmd;
                    restOf[c.id] = rest;
                }
            }
            steps ~= s;
            return;
        }
        if (m.role != Role.tool) return;
        if (m.remindersTagged || m.reminders.length) ++tagged;
        foreach (k; EnumMembers!ReminderKind)
        {
            auto n = occurrences(m, k);
            if (!n) continue;
            seen[k] += n;
            bytes[k] += reminderBytes(m.content, k, n);
            auto call = m.toolCallId in callOf;
            auto cmd = m.toolCallId in commandOf;
            auto rest = m.toolCallId in restOf;
            foreach (_; 0 .. n)
                hits ~= Hit(k, steps.length, call ? *call : 0, call !is null, cmd ? *cmd : null, rest ? *rest : 0);
        }
    }
}

/// Whether `s` repeats the warned call by the loop detector's rules: the
/// same call, or the same bash command with only read-only diagnostic
/// stages (`| wc -l`) added or removed and every other argument unchanged.
private bool repeats(const ref Step s, const ref SessionTally.Hit h) pure
{
    import nano.reminders : isDiagnosticExtension;
    foreach (i, c; s.calls)
    {
        if (c == h.call) return true;
        if (h.command !is null && s.commands[i] !is null && s.rests[i] == h.rest
                && isDiagnosticExtension(h.command, s.commands[i]))
            return true;
    }
    return false;
}

private size_t callHash(string name, string args) pure nothrow @nogc
{
    return hashOf(args, hashOf(name));
}

/// The counts for one kind.
struct KindStats
{
    size_t count; /// injections
    size_t sessions; /// sessions with at least one
    size_t bytes; /// reminder text, in bytes
    size_t followed; /// followed by the asked-for action within the window
    size_t followable; /// injections with a window after them
    size_t baseHits, baseWindows; /// the action in any window of the same sessions
    bool measurable; /// whether a follow-up is defined for the kind
}

/// Totals over the sessions added so far.
struct ReminderStats
{
    KindStats[ReminderKind.max + 1] kinds;
    size_t sessions; /// sessions read
    size_t tagged; /// tool results carrying a `reminders` tag
    size_t unreadable; /// logs left out because they could not be read
    string lastError; /// why the last of them could not be

    /// Add one session's messages (in log order).
    void addSession(const Message[] messages) pure
    {
        SessionTally t;
        foreach (ref m; messages) t.add(m);
        addSession(t);
    }

    /// Add one session already reduced by a `SessionTally`.
    void addSession(const ref SessionTally t) pure
    {
        ++sessions;
        tagged += t.tagged;
        const steps = t.steps;
        foreach (k; EnumMembers!ReminderKind)
        {
            kinds[k].count += t.seen[k];
            kinds[k].bytes += t.bytes[k];
            if (t.seen[k]) ++kinds[k].sessions;
            bool measurable;
            asked(k, "", measurable);
            kinds[k].measurable = measurable || k == ReminderKind.loopWarning;
            if (!t.seen[k] || !measurable) continue;
            // Baseline: every window of the same length in this session.
            foreach (a; 0 .. steps.length)
            {
                if (a + followUpWindow > steps.length) break;
                ++kinds[k].baseWindows;
                if (windowDoes(k, steps[a .. a + followUpWindow])) ++kinds[k].baseHits;
            }
        }
        foreach (h; t.hits)
        {
            if (h.next >= steps.length) continue;
            auto end = h.next + followUpWindow < steps.length ? h.next + followUpWindow : steps.length;
            if (h.kind == ReminderKind.loopWarning)
            {
                // Followed: the next step is not the same call again.
                ++kinds[h.kind].followable;
                if (!h.hasCall || !repeats(steps[h.next], h)) ++kinds[h.kind].followed;
                continue;
            }
            bool measurable;
            asked(h.kind, "", measurable);
            if (!measurable) continue;
            ++kinds[h.kind].followable;
            if (windowDoes(h.kind, steps[h.next .. end])) ++kinds[h.kind].followed;
        }
    }

    /// A plain-text table.
    string toText() pure const
    {
        string o = format("%s sessions, %s tool results tagged with their reminder kinds\n\n", sessions, tagged);
        o ~= format("%-24s %8s %9s %11s %10s %9s\n", "kind", "count", "sessions", "bytes", "followed", "baseline");
        foreach (k; EnumMembers!ReminderKind)
        {
            const s = kinds[k];
            o ~= format("%-24s %8s %9s %11s %10s %9s\n", kindName(k), s.count, s.sessions, s.bytes,
                s.measurable && s.followable ? percent(s.followed, s.followable) : "-",
                s.measurable && s.baseWindows ? percent(s.baseHits, s.baseWindows) : "-");
        }
        if (unreadable) o ~= format("\n%s log(s) could not be read and are left out (last: %s)\n", unreadable, lastError);
        o ~= format("\nfollowed: the asked-for action within %s calls (plan_* for the plan kinds, memory_save, "
            ~ "history_search/history_read, bash before reporting again; for loop_warning, a different next call).\n"
            ~ "baseline: the same action in any %s-call window of the sessions where the kind fired.", followUpWindow, followUpWindow);
        return o;
    }

    /// The same as JSON: `{sessions, tagged, kinds: {name: {...}}}`.
    JSONValue toJson() pure const
    {
        JSONValue k = JSONValue(string[string].init);
        foreach (kind; EnumMembers!ReminderKind)
        {
            const s = kinds[kind];
            JSONValue v = ["count": s.count, "sessions": s.sessions, "bytes": s.bytes];
            if (s.measurable)
            {
                v["followed"] = s.followed;
                v["followable"] = s.followable;
                v["baseline_hits"] = s.baseHits;
                v["baseline_windows"] = s.baseWindows;
            }
            k[kindName(kind)] = v;
        }
        JSONValue j = ["sessions": sessions, "tagged": tagged, "unreadable": unreadable];
        j["kinds"] = k;
        return j;
    }
}

/// How many reminders of kind `k` a tool result carries: by its tag when it
/// has tags, else by text.
private size_t occurrences(const ref Message m, ReminderKind k) pure
{
    import std.algorithm : count;
    auto name = kindName(k);
    // Tagged: one tag per injection, so tool output that merely quotes a
    // reminder's wording is not counted.
    if (m.remindersTagged || m.reminders.length) return m.reminders.count(name);
    // Untagged (older logs): the verify bounce is the whole error text, so
    // it only counts on a report_outcome result.
    if (k == ReminderKind.verifyBeforeComplete && m.toolName != "report_outcome") return 0;
    return m.content.count(marker(k));
}

/// Bytes of the last `n` reminders of kind `k` in `content`: each one's
/// `<system-reminder>` block, or the paragraph holding it when it isn't
/// wrapped. Reminders are appended after the tool output, so the last `n`
/// blocks are the injections and earlier matches are output quoting them.
private size_t reminderBytes(string content, ReminderKind k, size_t n) pure
{
    import std.string : indexOf, lastIndexOf;
    enum open = "<system-reminder>", close = "</system-reminder>";
    size_t[] blocks;
    size_t from;
    while (from < content.length)
    {
        auto rel = content[from .. $].indexOf(marker(k));
        if (rel < 0) break;
        immutable at = from + rel;
        size_t start, end;
        auto o = content[0 .. at].lastIndexOf(open);
        auto c = content[at .. $].indexOf(close);
        if (o >= 0 && c >= 0 && content[o .. at].indexOf(close) < 0)
        {
            start = o;
            end = at + c + close.length;
        }
        else
        {
            auto ps = content[0 .. at].lastIndexOf("\n\n");
            auto pe = content[at .. $].indexOf("\n\n");
            start = ps < 0 ? 0 : ps + 2;
            end = pe < 0 ? content.length : at + pe;
        }
        // A block already counted (two markers in one) is not counted again.
        if (start >= from) blocks ~= end - start;
        from = end > at ? end : at + 1;
    }
    size_t total;
    foreach (b; blocks[saturatingSub(blocks.length, n) .. $]) total += b;
    return total;
}

/// Whether any step in `window` does what kind `k` asks.
/// For the verify bounce the window ends at the next report: a bash call
/// after the model reported again is not a follow-up.
private bool windowDoes(ReminderKind k, const Step[] window) pure nothrow
{
    import nano.goal : outcomeTool = toolName;
    foreach (ref s; window)
        foreach (t; s.tools)
        {
            if (k == ReminderKind.verifyBeforeComplete && t == outcomeTool) return false;
            bool measurable;
            if (asked(k, t, measurable)) return true;
        }
    return false;
}

private string percent(size_t a, size_t b) pure
{
    return format("%.1f%%", 100.0 * a / b);
}

/// One session log reduced to its tally, a record at a time: no message
/// outlives its line.
SessionTally logTally(string path)
{
    import nano.session : streamLogLinesUntil, messageFromRecord, recordType;
    SessionTally t;
    // A record too large to read would silently drop out of the counts and
    // windows; reject the whole log instead of reporting a partial tally.
    streamLogLinesUntil(path, (const(char)[] line) {
        // The record's own type, not a match inside a nested payload.
        if (recordType(line) != "message") return true;
        auto j = parseJSON(line);
        if (auto d = "data" in j)
        {
            auto m = messageFromRecord(*d);
            t.add(m);
        }
        return true;
    }, null, (size_t b) { throw new Exception(format("a record of %s bytes is too large to read", b)); });
    return t;
}

/// Read every session log in `dir` (`.jsonl` and compressed) into stats.
/// A log that can't be read or decoded is left out and counted in
/// `unreadable`, so one corrupt archive doesn't hide the rest.
ReminderStats collect(string dir)
{
    import std.file : dirEntries, SpanMode, exists, isDir;
    import std.path : buildPath;
    import nano.session : isCompressedLog, logIdOf;
    ReminderStats st;
    collectInto(dir, st);
    return st;
}

/// `collect` for one directory and, below it, the sub-agent logs a session
/// owns (a directory named after the log's id, `agent.d` SubSpec.logDir).
private void collectInto(string dir, ref ReminderStats st, size_t depth = 0)
{
    import std.file : dirEntries, SpanMode, exists, isDir;
    import std.path : buildPath;
    import nano.session : isCompressedLog, logIdOf;
    if (depth > 16 || !dir.exists || !dir.isDir) return;
    foreach (e; dirEntries(dir, SpanMode.shallow))
    {
        if (!e.isFile) continue;
        immutable compressed = isCompressedLog(e.name);
        if (!(e.name.endsWithAny(".jsonl") || compressed)) continue;
        // Hidden files are not session logs: this skips the session index
        // (`.index.jsonl`) and its temp files.
        immutable id = logIdOf(e.name);
        if (id.length == 0 || id[0] == '.') continue;
        // After an interrupted resume both forms can exist; count the plain one.
        if (compressed && buildPath(dir, id ~ ".jsonl").exists) continue;
        // Children of this session (once per id, whichever form is counted).
        collectInto(buildPath(dir, id), st, depth + 1);
        SessionTally t;
        try t = logTally(e.name);
        catch (Exception ex)
        {
            ++st.unreadable;
            st.lastError = e.name ~ ": " ~ ex.msg;
            continue;
        }
        st.addSession(t);
    }
}

private bool endsWithAny(string s, string suffix) pure nothrow @nogc
{
    import std.algorithm : endsWith;
    return s.endsWith(suffix);
}

version (unittest)
{
    private Message call(string id, string name)
    {
        import nano.llm : ToolCall;
        ToolCall c;
        c.id = id;
        c.name = name;
        return Message.assistant("", [c]);
    }

    private Message result(string id, string name, string content, string[] tags = null)
    {
        auto m = Message.toolResult(id, name, content);
        m.reminders = tags;
        return m;
    }
}

unittest // counts tagged and untagged reminders, bytes and follow-ups against a baseline
{
    import nano.reminders : wrap;
    auto nudge = wrap("Your plan has not changed in 12 tool calls and #1 \"x\" is still in progress.");
    Message[] s = [
        call("1", "bash"), result("1", "bash", "ok\n\n" ~ nudge, ["plan_nudge"]),
        call("2", "read_file"), result("2", "read_file", "x"),
        call("3", "plan_update"), result("3", "plan_update", "ok"),
        call("4", "bash"), result("4", "bash", "ok\n\n" ~ nudge), // untagged: found by text
        call("5", "bash"), result("5", "bash", "ok"),
        call("6", "bash"), result("6", "bash", "ok"),
    ];
    ReminderStats st;
    st.addSession(s);
    auto k = st.kinds[ReminderKind.planNudge];
    assert(k.count == 2 && k.sessions == 1 && st.tagged == 1);
    assert(k.bytes == 2 * nudge.length);
    assert(k.followable == 2 && k.followed == 1);
    assert(k.baseWindows == 5 && k.baseHits == 2);
    assert(st.kinds[ReminderKind.historyHint].count == 0);
    assert(st.toText.canFind("plan_nudge") && st.toText.canFind("50.0%"));
    assert(st.toJson["kinds"]["plan_nudge"]["count"].uinteger == 2);
}

unittest // a tag without its marker still counts once; a loop warning is followed by a different call
{
    Message[] s = [
        call("1", "bash"), result("1", "bash", "ok", ["memory_recall"]),
        call("2", "bash"), result("2", "bash", "ok\n\nYou have now made this same `bash` call 3 times"),
        call("3", "read_file"), result("3", "read_file", "x"),
    ];
    ReminderStats st;
    st.addSession(s);
    assert(st.kinds[ReminderKind.memoryRecall].count == 1 && !st.kinds[ReminderKind.memoryRecall].measurable);
    auto w = st.kinds[ReminderKind.loopWarning];
    assert(w.count == 1 && w.followable == 1 && w.followed == 1);
    // The verify text only counts on a report_outcome result.
    ReminderStats v;
    v.addSession([call("1", "bash"), result("1", "bash", "You changed files after your last check")]);
    assert(v.kinds[ReminderKind.verifyBeforeComplete].count == 0);
}

unittest // collect skips the session index and a compressed twin of a plain log
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, write;
    import std.path : buildPath;
    import nano.session_index : indexFile;
    auto dir = buildPath(tempDir, "nano-d-reminder-stats-collect");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    write(buildPath(dir, "s1.jsonl"), "");
    write(buildPath(dir, indexFile), "{\"id\":\"s1\"}\n");
    write(buildPath(dir, "s1.jsonl.gz"), "not gzip");
    auto st = collect(dir);
    assert(st.sessions == 1 && st.unreadable == 0);
}

unittest // tagged counts come from the tags, bytes sum every block, verify stops at the next report
{
    import nano.reminders : wrap;
    auto a = wrap("A note from an earlier session: short."),
        b = wrap("A note from an earlier session: a much longer one, with more words in it.");
    ReminderStats st;
    st.addSession([call("1", "read_file"),
        result("1", "read_file", "doc quoting: Your plan has not changed in 3 tool calls\n\n" ~ a ~ "\n\n" ~ b,
            ["memory_recall", "memory_recall"])]);
    auto r = st.kinds[ReminderKind.memoryRecall];
    assert(r.count == 2 && r.bytes == a.length + b.length, format("%s", r));
    assert(st.kinds[ReminderKind.planNudge].count == 0);
    // Untagged: both blocks still add up.
    ReminderStats u;
    u.addSession([call("1", "bash"), result("1", "bash", "ok\n\n" ~ a ~ "\n\n" ~ b)]);
    assert(u.kinds[ReminderKind.memoryRecall].bytes == a.length + b.length);
    // A bash call after the model reported again is not a follow-up.
    ReminderStats v;
    v.addSession([call("1", "report_outcome"),
        result("1", "report_outcome", "You changed files after your last check", ["verify_before_complete"]),
        call("2", "report_outcome"), result("2", "report_outcome", "ok"),
        call("3", "bash"), result("3", "bash", "ok")]);
    auto k = v.kinds[ReminderKind.verifyBeforeComplete];
    assert(k.followable == 1 && k.followed == 0, format("%s", k));
}

unittest // review of #452: bytes skip quoted reminder text, an empty tag is not a legacy record
{
    import nano.reminders : wrap;
    auto quoted = wrap("Your plan has not changed in 9 tool calls (quoted in a file)."),
        real_ = wrap("Your plan has not changed in 12 tool calls and #1 is still in progress.");
    ReminderStats st;
    st.addSession([call("1", "read_file"),
        result("1", "read_file", "file:\n\n" ~ quoted ~ "\n\n" ~ real_, ["plan_nudge"])]);
    auto p = st.kinds[ReminderKind.planNudge];
    assert(p.count == 1 && p.bytes == real_.length, format("%s", p));
    // Tagged with no reminder: quoted text is not counted.
    auto m = result("2", "read_file", "file:\n\n" ~ quoted);
    m.remindersTagged = true;
    ReminderStats e;
    e.addSession([call("2", "read_file"), m]);
    assert(e.kinds[ReminderKind.planNudge].count == 0 && e.kinds[ReminderKind.planNudge].bytes == 0);
    assert(e.tagged == 1);
}

unittest // review of #452: a log with an oversized record is unreadable, not a partial tally
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, write;
    import std.path : buildPath;
    import std.array : replicate;
    import nano.session : maxRecordBytes;
    auto dir = buildPath(tempDir, "nano-d-reminder-stats-oversized");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    write(buildPath(dir, "s1.jsonl"), `{"type":"message","data":{"role":"tool","content":"`
        ~ "x".replicate(maxRecordBytes + 1) ~ "\"}}\n");
    auto st = collect(dir);
    assert(st.sessions == 0 && st.unreadable == 1, format("%s", st.lastError));
}

unittest // review of #452: final answers, diagnostic-extension repeats, nested types, child logs
{
    import nano.llm : ToolCall;
    // A reminder followed by a final answer is a non-follow-up.
    auto nudge = "Your plan has not changed in 12 tool calls";
    ReminderStats st;
    st.addSession([call("1", "bash"), result("1", "bash", nudge, ["plan_nudge"]), call("2", "plan_update"),
        result("2", "plan_update", "ok"), call("3", "bash"), result("3", "bash", nudge, ["plan_nudge"]),
        Message.assistant("done", null)]);
    auto p = st.kinds[ReminderKind.planNudge];
    assert(p.followable == 2 && p.followed == 1, format("%s", p));
    // A bash call with `| wc -l` appended is still the same loop.
    Message bash(string id, string cmd)
    {
        ToolCall c;
        c.id = id;
        c.name = "bash";
        c.arguments = JSONValue(["command": cmd]);
        return Message.assistant("", [c]);
    }
    enum warn = "You have now made this same `bash` call 3 times";
    ReminderStats l;
    l.addSession([bash("1", "make"), result("1", "bash", warn, ["loop_warning"]), bash("2", "make | wc -l"),
        result("2", "bash", "1")]);
    assert(l.kinds[ReminderKind.loopWarning].followed == 0);
    ReminderStats d;
    d.addSession([bash("1", "make"), result("1", "bash", warn, ["loop_warning"]), bash("2", "make test"),
        result("2", "bash", "1")]);
    assert(d.kinds[ReminderKind.loopWarning].followed == 1);
    // The same command with a changed timeout is a changed call, as in the detector.
    Message bashT(string id, string cmd, long timeout)
    {
        ToolCall c;
        c.id = id;
        c.name = "bash";
        c.arguments = JSONValue(["command": JSONValue(cmd), "timeout_seconds": JSONValue(timeout)]);
        return Message.assistant("", [c]);
    }
    ReminderStats t;
    t.addSession([bashT("1", "make test", 10), result("1", "bash", warn, ["loop_warning"]),
        bashT("2", "make test | wc -l", 60), result("2", "bash", "1")]);
    assert(t.kinds[ReminderKind.loopWarning].followed == 1);
    ReminderStats u;
    u.addSession([bashT("1", "make test", 10), result("1", "bash", warn, ["loop_warning"]),
        bashT("2", "make test | wc -l", 10), result("2", "bash", "1")]);
    assert(u.kinds[ReminderKind.loopWarning].followed == 0);

    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, write;
    import std.path : buildPath;
    auto dir = buildPath(tempDir, "nano-d-reminder-stats-children");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(buildPath(dir, "s1"));
    scope (exit) rmdirRecurse(dir);
    // A replace record whose payload quotes a message type is not a message.
    write(buildPath(dir, "s1.jsonl"), `{"type":"replace","data":{"x":{"type":"message"}}}` ~ "\n"
        ~ `{"type":"message","data":{"role":"tool","content":"x","reminders":["memory_recall"]}}` ~ "\n");
    write(buildPath(dir, "s1", "sub-1.jsonl"),
        `{"type":"message","data":{"role":"tool","content":"x","reminders":["memory_recall"]}}` ~ "\n");
    auto c = collect(dir);
    assert(c.unreadable == 0 && c.sessions == 2, format("%s %s", c.sessions, c.lastError));
    assert(c.kinds[ReminderKind.memoryRecall].count == 2);
}
