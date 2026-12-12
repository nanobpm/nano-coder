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
import nano.llm : Message, Role;
import nano.reminders : ReminderKind, kindName, parseKind;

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

/// One assistant step: the tools it called, and for the loop warning the
/// full calls.
private struct Step
{
    string[] tools;
    string[] calls; /// name + arguments, to tell a changed call from a repeat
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
        ++sessions;
        Step[] steps;
        size_t[ReminderKind.max + 1] seen;
        // (kind, index of the next step, the call that got the reminder)
        static struct Hit { ReminderKind kind; size_t next; string call; }
        Hit[] hits;
        string[string] callOf; // tool call id -> name + args
        foreach (ref m; messages)
        {
            if (m.role == Role.assistant)
            {
                if (!m.toolCalls.length) continue;
                Step s;
                foreach (ref c; m.toolCalls)
                {
                    s.tools ~= c.name;
                    auto full = c.name ~ " " ~ c.encodedArguments;
                    s.calls ~= full;
                    callOf[c.id] = full;
                }
                steps ~= s;
                continue;
            }
            if (m.role != Role.tool) continue;
            if (m.reminders.length) ++tagged;
            foreach (k; EnumMembers!ReminderKind)
            {
                auto n = occurrences(m, k);
                if (!n) continue;
                seen[k] += n;
                kinds[k].bytes += n * reminderBytes(m.content, k);
                auto call = m.toolCallId in callOf;
                hits ~= Hit(k, steps.length, call ? *call : null);
            }
        }
        foreach (k; EnumMembers!ReminderKind)
        {
            kinds[k].count += seen[k];
            if (seen[k]) ++kinds[k].sessions;
            bool measurable;
            asked(k, "", measurable);
            kinds[k].measurable = measurable || k == ReminderKind.loopWarning;
            if (!seen[k] || !measurable) continue;
            // Baseline: every window of the same length in this session.
            foreach (a; 0 .. steps.length)
            {
                if (a + followUpWindow > steps.length) break;
                ++kinds[k].baseWindows;
                if (windowDoes(k, steps[a .. a + followUpWindow])) ++kinds[k].baseHits;
            }
        }
        foreach (h; hits)
        {
            if (h.next >= steps.length) continue;
            auto end = h.next + followUpWindow < steps.length ? h.next + followUpWindow : steps.length;
            if (h.kind == ReminderKind.loopWarning)
            {
                // Followed: the next step is not the same call again.
                ++kinds[h.kind].followable;
                if (h.call is null || !steps[h.next].calls.canFind(h.call)) ++kinds[h.kind].followed;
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
    if (m.reminders.length)
    {
        if (!m.reminders.canFind(name)) return 0;
        auto n = m.content.count(marker(k));
        return n ? n : 1;
    }
    // Untagged (older logs): the verify bounce is the whole error text, so
    // it only counts on a report_outcome result.
    if (k == ReminderKind.verifyBeforeComplete && m.toolName != "report_outcome") return 0;
    return m.content.count(marker(k));
}

/// Bytes of one reminder of kind `k` in `content`: its `<system-reminder>`
/// block, or the paragraph holding the marker when it isn't wrapped.
private size_t reminderBytes(string content, ReminderKind k) pure
{
    import std.string : indexOf, lastIndexOf;
    auto at = content.indexOf(marker(k));
    if (at < 0) return 0;
    enum open = "<system-reminder>", close = "</system-reminder>";
    auto o = content[0 .. at].lastIndexOf(open);
    auto c = content[at .. $].indexOf(close);
    if (o >= 0 && c >= 0 && content[o .. at].indexOf(close) < 0) return at + c + close.length - o;
    auto start = content[0 .. at].lastIndexOf("\n\n");
    auto end = content[at .. $].indexOf("\n\n");
    return (end < 0 ? content.length : at + end) - (start < 0 ? 0 : start + 2);
}

/// Whether any step in `window` does what kind `k` asks.
private bool windowDoes(ReminderKind k, const Step[] window) pure nothrow
{
    foreach (ref s; window)
        foreach (t; s.tools)
        {
            bool measurable;
            if (asked(k, t, measurable)) return true;
        }
    return false;
}

private string percent(size_t a, size_t b) pure
{
    return format("%.1f%%", 100.0 * a / b);
}

/// The messages of a session log's `message` records, with each tool
/// result's content kept only as far as the stats need it.
Message[] logMessages(string path)
{
    import nano.session : streamLogLines, messageFromRecord;
    Message[] out_;
    streamLogLines(path, (const(char)[] line) {
        if (!line.canFind(`"type":"message"`)) return;
        auto j = parseJSON(line);
        if (auto d = "data" in j)
        {
            auto m = messageFromRecord(*d);
            m.thinking = null; // not needed: keep one session's footprint down
            m.thinkingBlocks = null;
            m.attachments = null;
            out_ ~= m;
        }
    });
    return out_;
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
    if (!dir.exists || !dir.isDir) return st;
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
        Message[] msgs;
        try msgs = logMessages(e.name);
        catch (Exception ex)
        {
            ++st.unreadable;
            st.lastError = e.name ~ ": " ~ ex.msg;
            continue;
        }
        st.addSession(msgs);
    }
    return st;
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
