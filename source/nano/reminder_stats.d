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
        case ReminderKind.backgroundHint: return "was stopped when the call returned";
        case ReminderKind.setuidBlocked: return "macOS sandbox can't run setuid programs";
    }
}

/// The wording an older release used for kind `k` (null: unchanged), so
/// untagged logs written before a rewording still count.
private string legacyMarker(ReminderKind k) pure nothrow @nogc
{
    return k == ReminderKind.backgroundHint ? "that nothing owns: use the process tool" : null;
}

/// The first marker of kind `k` (current or legacy wording) in `s`: its
/// index (-1 if none).
private ptrdiff_t findMarker(string s, ReminderKind k) pure
{
    import std.string : indexOf;
    auto a = s.indexOf(marker(k));
    auto old = legacyMarker(k);
    if (!old.length) return a;
    auto b = s.indexOf(old);
    return a < 0 ? b : b < 0 ? a : (a < b ? a : b);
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
        case ReminderKind.backgroundHint: return tool == "process";
        case ReminderKind.memoryRecall, ReminderKind.loopWarning, ReminderKind.loopHardStop,
            ReminderKind.setuidBlocked:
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
    size_t turn; /// the user turn it belongs to: a follow-up window never crosses into the next
}

/// The end of the window of at most `followUpWindow` steps starting at
/// `from`, cut at the first step of a later user turn: an action after the
/// user spoke again answers the user, not the reminder.
private size_t windowEnd(const Step[] steps, size_t from) pure nothrow @nogc
{
    size_t end = from;
    while (end < steps.length && end < from + followUpWindow && steps[end].turn == steps[from].turn) ++end;
    return end;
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
    private static struct Hit { ReminderKind kind; size_t next; size_t call; bool hasCall; string command; size_t rest; size_t turn; }
    private Hit[] hits;
    // Tool call id -> its index in the latest assistant step. Only that
    // step's calls are kept: providers reuse ids across turns (`call_0`),
    // so an id from an earlier turn must never claim a later result.
    private size_t[string] callIndex;
    private size_t tagged;
    private size_t malformed;
    private size_t turn;
    // Masked secrets (issue #463): by detector, by kind and by tool (a bash
    // call by its program).
    private size_t[string] secretDetectors, secretKinds, secretTools;

    /// Note a message record that could not be decoded: it is skipped and
    /// counted. Its role is unknown, so the call ids of the current step no
    /// longer carry results: a later result is counted but not attributed,
    /// rather than pinned on a call the lost record may have replaced. It
    /// may also have started a user turn, so it ends every measurement
    /// window: no later step is credited across the gap.
    void addMalformed() pure nothrow
    {
        ++malformed;
        callIndex = null;
        ++turn;
    }

    /// Add the next message of the session (in log order).
    void add(const ref Message m) pure
    {
        if (m.role != Role.assistant && m.role != Role.tool)
        {
            // A new turn: the previous step's ids no longer carry results.
            callIndex = null;
            // Only a genuine request ends a window: timer, automatic and
            // hook-context messages are injected mid-turn by the harness.
            import nano.context : isUserRequest;
            if (isUserRequest(m)) ++turn;
            return;
        }
        if (m.role == Role.assistant)
        {
            // A final answer (no tools) is still an observed step: a
            // reminder it follows was not acted on, rather than unmeasured.
            Step s;
            s.turn = turn;
            callIndex = null;
            foreach (ref c; m.toolCalls)
            {
                callIndex[c.id] = s.tools.length;
                s.tools ~= c.name;
                s.calls ~= callHash(c.name, c.encodedArguments);
                auto cmd = bashCommand(c);
                s.commands ~= cmd;
                s.rests ~= cmd !is null ? bashRest(c) : 0;
            }
            steps ~= s;
            return;
        }
        if (m.remindersTagged || m.reminders.length) ++tagged;
        // The call that carried this result, in the step just taken.
        auto idx = m.toolCallId in callIndex;
        const Step* last = idx && steps.length ? &steps[$ - 1] : null;
        foreach (i, r; m.redactions)
        {
            import std.string : indexOf;
            auto slash = r.indexOf('/');
            // An aggregated tag counts every copy it stands for (issue #502).
            immutable n = m.redactionCount(i);
            secretDetectors[slash < 0 ? r : r[0 .. slash]] += n;
            secretKinds[slash < 0 ? "" : r[slash + 1 .. $]] += n;
            auto tool = m.toolName.length ? m.toolName : "?";
            if (last !is null && last.commands[*idx] !is null) tool = "bash: " ~ programOf(last.commands[*idx]);
            secretTools[tool] += n;
        }
        foreach (k; EnumMembers!ReminderKind)
        {
            auto n = occurrences(m, k);
            if (!n) continue;
            seen[k] += n;
            bytes[k] += reminderBytes(m.content, k, n);
            Hit h = Hit(k, steps.length);
            h.turn = turn;
            if (last !is null)
            {
                h.hasCall = true;
                h.call = last.calls[*idx];
                h.command = last.commands[*idx];
                h.rest = last.rests[*idx];
            }
            foreach (_; 0 .. n)
                hits ~= h;
        }
    }
}

/// The program a bash command runs: its first word after any `VAR=value`
/// assignments, without its directory (`/usr/bin/env` -> `env`).
private string programOf(string command) pure
{
    import std.array : split;
    import std.string : indexOf, lastIndexOf;
    foreach (w; command.split)
    {
        // A quoted or escaped word may span several whitespace-split
        // words (`T='a b' cmd`): fail closed rather than print a fragment.
        if (w.indexOf('\'') >= 0 || w.indexOf('"') >= 0 || w.indexOf('\\') >= 0
                || w.indexOf('$') >= 0 || w.indexOf('`') >= 0)
            return "?";
        if (w.indexOf('=') > 0 && w[0] != '-') continue;
        auto s = w.lastIndexOf('/');
        auto p = s < 0 ? w : w[s + 1 .. $];
        return p.length > 40 ? p[0 .. 40] : p;
    }
    return "?";
}

unittest
{
    assert(programOf("TOKEN='correct horse battery' /usr/bin/ssh host") == "?");
    assert(programOf(`A="x y" ls`) == "?");
    assert(programOf("A=1 /usr/bin/env ls") == "env");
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
    size_t malformed; /// message records skipped because they could not be decoded
    size_t unreadable; /// logs left out because they could not be read
    string lastError; /// why the last of them could not be
    size_t skipped; /// directory entries skipped because they could not be listed or inspected
    string lastSkipped; /// why the last of them was skipped
    /// Secrets masked in tool results (issue #463): by detector
    /// (`key_name`, `known_value`, `token_shape`), by kind and by tool.
    size_t[string] secretDetectors, secretKinds, secretTools;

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
        malformed += t.malformed;
        foreach (k, n; t.secretDetectors) secretDetectors[k] = secretDetectors.get(k, 0) + n;
        foreach (k, n; t.secretKinds) secretKinds[k] = secretKinds.get(k, 0) + n;
        foreach (k, n; t.secretTools) secretTools[k] = secretTools.get(k, 0) + n;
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
            // Baseline: every full window of the same length in this
            // session, within one user turn like the follow-up windows.
            foreach (a; 0 .. steps.length)
            {
                if (windowEnd(steps, a) - a < followUpWindow) continue;
                ++kinds[k].baseWindows;
                if (windowDoes(k, steps[a .. a + followUpWindow])) ++kinds[k].baseHits;
            }
        }
        foreach (h; t.hits)
        {
            // No step after it in its own turn (the user spoke next, or the
            // log ends): unmeasured.
            if (h.next >= steps.length || steps[h.next].turn != h.turn) continue;
            auto end = windowEnd(steps, h.next);
            if (h.kind == ReminderKind.loopWarning)
            {
                // Followed: the next step is not the same call again. A
                // warning with no call in its turn to compare is unmeasured.
                if (!h.hasCall) continue;
                ++kinds[h.kind].followable;
                if (!repeats(steps[h.next], h)) ++kinds[h.kind].followed;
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
        o ~= secretsText;
        if (unreadable) o ~= format("\n%s log(s) could not be read and are left out (last: %s)\n", unreadable, lastError);
        if (malformed) o ~= format("\n%s malformed message record(s) were skipped\n", malformed);
        if (skipped) o ~= format("\n%s path(s) could not be listed or inspected and were skipped (last: %s)\n", skipped, lastSkipped);
        o ~= format("\nfollowed: the asked-for action within %s calls (plan_* for the plan kinds, memory_save, "
            ~ "history_search/history_read, bash before reporting again; for loop_warning, a different next call).\n"
            ~ "baseline: the same action in any %s-call window of the sessions where the kind fired.", followUpWindow, followUpWindow);
        return o;
    }

    /// The `secrets` section of the plain table: masked values by detector
    /// and by tool, most first.
    private string secretsText() pure const
    {
        import std.algorithm : sort;
        size_t total;
        foreach (n; secretDetectors) total += n;
        string o = format("\nsecrets: %s value%s masked in tool output\n", total, total == 1 ? "" : "s");
        if (!total) return o;
        static string rows(string title, const size_t[string] m)
        {
            static struct Row { string name; size_t n; }
            Row[] rs;
            foreach (k, n; m) rs ~= Row(k, n);
            rs.sort!((a, b) => a.n != b.n ? a.n > b.n : a.name < b.name);
            string s = format("  %s:\n", title);
            foreach (r; rs) s ~= format("    %-30s %8s\n", r.name, r.n);
            return s;
        }
        return o ~ rows("by detector", secretDetectors) ~ rows("by tool", secretTools);
    }

    /// The same as JSON: `{sessions, tagged, kinds: {name: {...}}, secrets: {...}}`.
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
        JSONValue j = ["sessions": sessions, "tagged": tagged, "unreadable": unreadable, "skipped": skipped,
            "malformed": malformed];
        j["kinds"] = k;
        JSONValue counts(const size_t[string] m)
        {
            JSONValue o = JSONValue(string[string].init);
            foreach (name, n; m) o[name] = n;
            return o;
        }
        JSONValue sec = JSONValue(string[string].init);
        sec["by_detector"] = counts(secretDetectors);
        sec["by_kind"] = counts(secretKinds);
        sec["by_tool"] = counts(secretTools);
        j["secrets"] = sec;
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
    auto old = legacyMarker(k);
    return m.content.count(marker(k)) + (old.length ? m.content.count(old) : 0);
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
        auto rel = findMarker(content[from .. $], k);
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
    import std.exception : collectException;
    SessionTally t;
    // A record too large to read would silently drop out of the counts and
    // windows; reject the whole log instead of reporting a partial tally.
    streamLogLinesUntil(path, (const(char)[] line) {
        // The record's own type, not a match inside a nested payload.
        if (recordType(line) != "message") return true;
        // A record that doesn't decode is skipped and counted, not fatal:
        // one bad line must not hide the rest of the session.
        Message m;
        bool has;
        auto bad = collectException({
            auto j = parseJSON(line);
            if (auto d = "data" in j)
            {
                m = messageFromRecord(*d);
                has = true;
            }
        }());
        if (bad !is null || !has) t.addMalformed();
        else t.add(m);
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

/// Counts of what a log walk left out.
struct WalkErrors
{
    size_t unreadable; /// logs that could not be read
    string lastError; /// why the last of them could not be
    size_t skipped; /// paths that could not be listed or inspected
    string lastSkipped; /// why the last of them was skipped
}

/// `collect` for one directory and, below it, the sub-agent logs a session
/// owns (a directory named after the log's id, `agent.d` SubSpec.logDir).
private void collectInto(string dir, ref ReminderStats st)
{
    WalkErrors w;
    walkLogs(dir, (string path, size_t depth) {
        auto t = logTally(path);
        st.addSession(t);
    }, w);
    st.unreadable += w.unreadable;
    st.skipped += w.skipped;
    if (w.lastError.length) st.lastError = w.lastError;
    if (w.lastSkipped.length) st.lastSkipped = w.lastSkipped;
}

/// Call `onLog` for every session log in `dir` (`.jsonl` and compressed)
/// and, depth first, the sub-agent logs below it (`depth` > 0). A log whose
/// `onLog` throws is counted in `errors.unreadable`, a path that can't be
/// inspected or listed in `errors.skipped`; neither stops the walk. Shared
/// by `stats reminders` and `stats tools`.
void walkLogs(string dir, scope void delegate(string path, size_t depth) @safe onLog, ref WalkErrors errors,
    size_t depth = 0)
{
    import std.file : dirEntries, SpanMode, exists, isDir, DirEntry;
    import std.path : buildPath;
    import nano.session : isCompressedLog, logIdOf;
    void skip(string path, string why)
    {
        ++errors.skipped;
        errors.lastSkipped = path ~ ": " ~ why;
    }
    if (depth > 16) return;
    // A path that can't be inspected or listed (permission denied, a broken
    // symlink, removed mid-scan) is skipped and counted, never fatal.
    DirEntry[] entries;
    try
    {
        if (!dir.exists || !dir.isDir) return;
        foreach (e; dirEntries(dir, SpanMode.shallow)) entries ~= e;
    }
    catch (Exception ex)
    {
        skip(dir, ex.msg);
        return;
    }
    foreach (e; entries)
    {
        immutable compressed = isCompressedLog(e.name);
        if (!(e.name.endsWithAny(".jsonl") || compressed)) continue;
        // Hidden files are not session logs: this skips the session index
        // (`.index.jsonl`) and its temp files.
        immutable id = logIdOf(e.name);
        if (id.length == 0 || id[0] == '.') continue;
        try
        {
            if (!e.isFile)
            {
                // A link to neither a file nor a directory (dangling, as
                // `exists` checks the link itself) is a log that can't be read.
                if (e.isSymlink && !e.isDir) skip(e.name, "broken symlink");
                continue;
            }
            // After an interrupted resume both forms can exist; count the plain one.
            if (compressed && buildPath(dir, id ~ ".jsonl").exists) continue;
        }
        catch (Exception ex)
        {
            skip(e.name, ex.msg);
            continue;
        }
        // Children of this session (once per id, whichever form is counted).
        walkLogs(buildPath(dir, id), onLog, errors, depth + 1);
        try onLog(e.name, depth);
        catch (Exception ex)
        {
            ++errors.unreadable;
            errors.lastError = e.name ~ ": " ~ ex.msg;
        }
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

unittest // masked secrets are counted by detector, kind and tool; a bash call by its program (issue #463)
{
    import nano.llm : ToolCall;
    import std.json : parseJSON;
    auto bash = Message.assistant("", [ToolCall.fromRaw("1", "bash", `{"command":"FOO=1 /usr/bin/ssh host cat cfg.json"}`)]);
    auto r1 = Message.toolResult("1", "bash", "x");
    r1.redactions = ["key_name/token", "token_shape/github_token"];
    auto r2 = Message.toolResult("2", "read_file", "y");
    r2.redactions = ["key_name/password"];
    ReminderStats st;
    st.addSession([bash, r1, call("2", "read_file"), r2]);
    assert(st.secretDetectors == ["key_name": size_t(2), "token_shape": 1]);
    assert(st.secretTools == ["bash: ssh": size_t(2), "read_file": 1]);
    assert(st.secretKinds["token"] == 1);
    auto text = st.toText;
    assert(text.canFind("secrets: 3 values masked") && text.canFind("bash: ssh"), text);
    assert(st.toJson["secrets"]["by_detector"]["key_name"].uinteger == 2);
}

unittest // issue #502: an aggregated tag counts every copy it stands for
{
    auto r = Message.toolResult("1", "bash", "x");
    r.redactions = ["known_value/provider:openai", "key_name/token"];
    r.redactionCounts = [1000, 1];
    ReminderStats st;
    st.addSession([call("1", "bash"), r]);
    assert(st.secretDetectors == ["known_value": size_t(1000), "key_name": 1]);
    assert(st.secretKinds["provider:openai"] == 1000);
    assert(st.secretTools["bash"] == 1001);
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

unittest // review of #452: an unreadable directory or a broken symlink is skipped and counted, not fatal
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, write, symlink, setAttributes;
    import std.conv : octal;
    import std.path : buildPath;
    auto dir = buildPath(tempDir, "nano-d-reminder-stats-unreadable");
    if (dir.exists) { setAttributes(buildPath(dir, "s1"), octal!755); rmdirRecurse(dir); }
    mkdirRecurse(buildPath(dir, "s1"));
    scope (exit) { setAttributes(buildPath(dir, "s1"), octal!755); rmdirRecurse(dir); }
    enum rec = `{"type":"message","data":{"role":"tool","content":"x","reminders":["memory_recall"]}}` ~ "\n";
    write(buildPath(dir, "s1.jsonl"), rec);
    write(buildPath(dir, "s1", "sub-1.jsonl"), rec);
    write(buildPath(dir, "s2.jsonl"), rec);
    symlink(buildPath(dir, "gone.jsonl"), buildPath(dir, "s3.jsonl"));
    setAttributes(buildPath(dir, "s1"), octal!0); // the child directory can't be listed
    auto st = collect(dir);
    // s1 and s2 are read; the child directory and the broken link are skipped.
    assert(st.sessions == 2 && st.skipped == 2 && st.unreadable == 0,
        format("%s %s %s %s", st.sessions, st.skipped, st.unreadable, st.lastSkipped));
    assert(st.kinds[ReminderKind.memoryRecall].count == 2);
    assert(st.toText.canFind("2 path(s) could not be listed") && st.toJson["skipped"].uinteger == 2);
    // The top directory itself unreadable: nothing read, one skip, no throw.
    auto top = collect(buildPath(dir, "s1"));
    assert(top.sessions == 0 && top.skipped == 1);
}

unittest // review of #452: a reminder belongs to the call in its own turn, even when ids repeat
{
    import nano.llm : ToolCall;
    Message bash(string id, string cmd)
    {
        ToolCall c;
        c.id = id;
        c.name = "bash";
        c.arguments = JSONValue(["command": cmd]);
        return Message.assistant("", [c]);
    }
    enum warn = "You have now made this same `bash` call 3 times";
    // Turn 1 runs `make` as call_0; turn 2 reuses call_0 for read_file,
    // which gets the warning, then repeats it. The stale `make` must not be
    // the warned call (else the repeat would look like a change).
    ReminderStats st;
    st.addSession([bash("call_0", "make"), result("call_0", "bash", "ok"), Message.assistant("done", null),
        Message.user("again"),
        call("call_0", "read_file"), result("call_0", "read_file", warn, ["loop_warning"]),
        call("call_0", "read_file"), result("call_0", "read_file", "x")]);
    auto w = st.kinds[ReminderKind.loopWarning];
    assert(w.count == 1 && w.followable == 1 && w.followed == 0, format("%s", w));
    // A result whose id has no call in its turn is counted but not attributed.
    ReminderStats u;
    u.addSession([bash("call_0", "make"), result("call_0", "bash", "ok"), Message.user("next"),
        result("call_0", "bash", warn, ["loop_warning"]), bash("call_1", "ls"), result("call_1", "bash", "x")]);
    auto x = u.kinds[ReminderKind.loopWarning];
    assert(x.count == 1 && x.followable == 0 && x.followed == 0, format("%s", x));
    // Two turns, same ids: each warning is judged against its own turn's call.
    ReminderStats t;
    t.addSession([bash("call_0", "make"), result("call_0", "bash", warn, ["loop_warning"]),
        bash("call_0", "make test"), result("call_0", "bash", warn, ["loop_warning"]),
        bash("call_0", "make test"), result("call_0", "bash", "x")]);
    auto y = t.kinds[ReminderKind.loopWarning];
    assert(y.count == 2 && y.followable == 2 && y.followed == 1, format("%s", y));
}

version (unittest)
{
    // Write `records` as a session log in a fresh directory and collect it.
    private ReminderStats fixture(string name, string[] records)
    {
        import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, write;
        import std.path : buildPath;
        import std.array : join;
        auto dir = buildPath(tempDir, "nano-d-reminder-stats-fx-" ~ name);
        if (dir.exists) rmdirRecurse(dir);
        mkdirRecurse(dir);
        scope (exit) rmdirRecurse(dir);
        write(buildPath(dir, "s1.jsonl"), records.join("\n") ~ "\n");
        return collect(dir);
    }

    private string rec(JSONValue data)
    {
        JSONValue j = ["type": JSONValue("message"), "data": data];
        return j.toString;
    }

    private string msgRec(Message m)
    {
        import nano.session : messageRecord;
        return rec(messageRecord(m));
    }

    private string callRec(string id, string name)
    {
        return msgRec(call(id, name));
    }

    private string resultRec(string id, string name, string content, string[] tags)
    {
        auto m = result(id, name, content, tags);
        m.remindersTagged = true;
        return msgRec(m);
    }
}

unittest // issue #454 fixture: bytes of a result carrying several reminders of several kinds
{
    import nano.reminders : wrap;
    auto quoted = wrap("A note from an earlier session: quoted in the file, not injected."),
        m1 = wrap("A note from an earlier session: one."),
        m2 = wrap("A note from an earlier session: two, which is a good deal longer than one."),
        nudge = wrap("Your plan has not changed in 12 tool calls and #1 is still in progress.");
    auto st = fixture("bytes", [callRec("1", "read_file"),
        resultRec("1", "read_file", "file:\n\n" ~ quoted ~ "\n\n" ~ m1 ~ "\n\n" ~ nudge ~ "\n\n" ~ m2,
            ["memory_recall", "plan_nudge", "memory_recall"])]);
    assert(st.sessions == 1 && st.malformed == 0 && st.unreadable == 0, format("%s %s %s", st.sessions, st.malformed, st.lastError));
    auto r = st.kinds[ReminderKind.memoryRecall], p = st.kinds[ReminderKind.planNudge];
    assert(r.count == 2 && r.bytes == m1.length + m2.length, format("%s", r));
    assert(p.count == 1 && p.bytes == nudge.length, format("%s", p));
    assert(st.tagged == 1);
}

unittest // issue #454 fixture: a follow-up window ends at the user's next turn
{
    enum nudge = "Your plan has not changed in 12 tool calls";
    // Nudge 1 (turn 1) is followed in its turn; nudge 2 is the turn's last
    // call: the plan_update after the user speaks again doesn't count for it.
    // Nudge 3 is followed only by a final answer (counted, not followed).
    auto st = fixture("turns", [
        callRec("1", "bash"), resultRec("1", "bash", nudge, ["plan_nudge"]),
        callRec("2", "plan_update"), resultRec("2", "plan_update", "ok", []),
        callRec("3", "bash"), resultRec("3", "bash", nudge, ["plan_nudge"]),
        msgRec(Message.user("go on")),
        callRec("1", "plan_update"), resultRec("1", "plan_update", "ok", []),
        callRec("2", "bash"), resultRec("2", "bash", nudge, ["plan_nudge"]),
        msgRec(Message.assistant("done", null))]);
    auto p = st.kinds[ReminderKind.planNudge];
    assert(p.count == 3 && p.followable == 2 && p.followed == 1, format("%s", p));
    // Windows of 2 steps within one turn: turn 1 has 3 steps (2 windows,
    // both with plan_update), turn 2 has 3 steps (2 windows, 1 with it).
    assert(p.baseWindows == 4 && p.baseHits == 3, format("%s", p));
}

unittest // issue #454 fixture: malformed records are skipped and counted, not fatal or misattributed
{
    enum warn = "You have now made this same `bash` call 3 times";
    auto st = fixture("malformed", [
        callRec("1", "read_file"), resultRec("1", "read_file", "x", ["memory_recall"]),
        `{"type":"message","data":{"role":`, // truncated JSON
        `{"type":"message","data":{"role":"nonsense","content":1}}`, // undecodable message
        `{"type":"message"}`, // no data
        // The lost records may have held the call for id 1: this warning is
        // counted but not pinned on the earlier read_file call.
        resultRec("1", "bash", warn, ["loop_warning"]),
        callRec("2", "read_file"), resultRec("2", "read_file", "x", [])]);
    assert(st.sessions == 1 && st.unreadable == 0 && st.malformed == 3, format("%s %s", st.malformed, st.lastError));
    assert(st.kinds[ReminderKind.memoryRecall].count == 1);
    auto w = st.kinds[ReminderKind.loopWarning];
    assert(w.count == 1 && w.followable == 0 && w.followed == 0, format("%s", w));
    assert(st.toJson["malformed"].uinteger == 3 && st.toText.canFind("3 malformed message record(s)"));
}

unittest // review of #512: a lost record ends windows; harness injections do not
{
    enum nudge = "Your plan has not changed in 12 tool calls";
    auto st = fixture("gap", [
        callRec("1", "bash"), resultRec("1", "bash", nudge, ["plan_nudge"]),
        `{"type":"message","data":{"role":`, // may have been the user's turn
        callRec("2", "plan_update"), resultRec("2", "plan_update", "ok", []),
        callRec("3", "bash"), resultRec("3", "bash", nudge, ["plan_nudge"]),
        msgRec(Message.auto_("[timer fired]")),
        callRec("4", "plan_update"), resultRec("4", "plan_update", "ok", [])]);
    auto p = st.kinds[ReminderKind.planNudge];
    assert(p.count == 2 && p.followable == 1 && p.followed == 1, format("%s", p));
}

unittest // the background marker matches the live hint and the older wording
{
    import nano.bgproc : backgroundHint;
    assert(findMarker("out\n\n" ~ backgroundHint, ReminderKind.backgroundHint) >= 5);
    enum old = "This command backgrounds a process (`&` or `nohup`) that nothing owns: "
        ~ "use the process tool so it is stopped when the session ends.";
    assert(findMarker(old, ReminderKind.backgroundHint) >= 0);
    assert(reminderBytes("out\n\n" ~ backgroundHint, ReminderKind.backgroundHint, 1) == backgroundHint.length);
    assert(reminderBytes(old, ReminderKind.backgroundHint, 1) == old.length);
}
