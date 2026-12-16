/// `nano-coder stats tools` (issue #488): how agents use each tool over the
/// saved session logs, and where they hit friction. Per tool: calls,
/// sessions, calls per 100 turns, the error and refusal rates and the bytes
/// each result added to the context, overall, for interactive and headless
/// sessions separately and per model. Then tool-specific outcomes (timers,
/// `wait_for`, `process`, secrets, memories, history, sub-agents, plans,
/// web) and friction signals: guard refusals by reason with what the agent
/// did next, and calls that never got a result (hung tools).
///
/// It reuses the `stats reminders` reader: each log streams a record at a
/// time and is reduced to a `SessionTally`, so memory does not grow with
/// the size of the logs. Result sizes go into power-of-two histograms, which
/// are small, mergeable across hosts (`scripts/stats-merge.py`) and give the
/// median and p95 to within a factor of two.
module nano.tool_stats;

@safe:

import std.algorithm : canFind, startsWith, endsWith;
import std.format : format;
import std.json;
import nano.llm : Message, Role, ToolCall;

/// The version of the `--json` schema (docs/sessions.md); bumped when a
/// field changes meaning or is removed, not when one is added.
enum int schemaVersion = 1;

/// Calls after an event in which a follow-up counts (as `stats reminders`).
enum size_t followUpWindow = 2;

/// Power-of-two histogram: bucket 0 holds 0, bucket i holds [2^(i-1), 2^i).
struct Hist
{
    size_t[65] buckets; /// counts per bucket
    size_t count; /// values added

    /// Add one value.
    void add(ulong v) pure nothrow @nogc
    {
        ++count;
        ++buckets[bucketOf(v)];
    }

    /// Add every value of `o`.
    void merge(const ref Hist o) pure nothrow @nogc
    {
        count += o.count;
        foreach (i, n; o.buckets) buckets[i] += n;
    }

    /// The upper bound of the bucket holding the quantile `permille`/1000
    /// (500: the median), or 0 when empty.
    ulong quantile(uint permille) const pure nothrow @nogc
    {
        if (!count) return 0;
        immutable size_t want = (count * permille + 999) / 1000;
        size_t seen;
        foreach (i, n; buckets)
        {
            seen += n;
            if (seen >= want && n) return upper(i);
        }
        return upper(buckets.length - 1);
    }

    /// The non-empty buckets as `{"<upper bound>": count}` (mergeable).
    JSONValue toJson() const pure
    {
        JSONValue o = JSONValue(string[string].init);
        foreach (i, n; buckets) if (n) o[format("%s", upper(i))] = n;
        return o;
    }
}

private size_t bucketOf(ulong v) pure nothrow @nogc
{
    import core.bitop : bsr;
    return v == 0 ? 0 : bsr(v) + 1;
}

private ulong upper(size_t i) pure nothrow @nogc
{
    return i == 0 ? 0 : i >= 64 ? ulong.max : (1UL << i) - 1;
}

unittest
{
    Hist h;
    foreach (v; [0UL, 1, 5, 100, 1000]) h.add(v);
    assert(h.count == 5 && h.quantile(500) == 7 && h.quantile(950) == 1023);
    Hist e;
    assert(e.quantile(500) == 0);
    h.merge(h);
    assert(h.count == 10 && h.toJson["7"].uinteger == 2);
}

/// Counts for one tool in one group of sessions.
struct ToolCounts
{
    size_t calls; /// calls made
    size_t sessions; /// sessions with at least one call
    size_t errors; /// results marked as errors
    size_t refusals; /// results refused by the guard or sandbox (`Blocked by …`)
    size_t hung; /// calls with no result before the session ended
    Hist bytes; /// bytes of each result

    void merge(const ref ToolCounts o) pure nothrow @nogc
    {
        calls += o.calls;
        sessions += o.sessions;
        errors += o.errors;
        refusals += o.refusals;
        hung += o.hung;
        bytes.merge(o.bytes);
    }
}

/// One group of sessions (all, an origin, a model).
struct Group
{
    size_t sessions; /// sessions in the group
    size_t turns; /// model replies (assistant messages) in them
    ToolCounts[string] tools; /// by tool name

    /// Add one session's per-tool counts.
    void add(size_t turns_, const ToolCounts[string] t) pure
    {
        ++sessions;
        turns += turns_;
        foreach (name, ref c; t)
        {
            auto p = name in tools;
            if (p is null) { tools[name] = ToolCounts.init; p = name in tools; }
            p.merge(c);
            if (c.calls) ++p.sessions;
        }
    }

    JSONValue toJson() const pure
    {
        JSONValue ts = JSONValue(string[string].init);
        foreach (name, ref c; tools)
        {
            JSONValue v = ["calls": c.calls, "sessions": c.sessions, "errors": c.errors,
                "refusals": c.refusals, "hung": c.hung];
            v["bytes_median"] = c.bytes.quantile(500);
            v["bytes_p95"] = c.bytes.quantile(950);
            v["bytes_hist"] = c.bytes.toJson;
            ts[name] = v;
        }
        JSONValue j = ["sessions": sessions, "turns": turns];
        j["tools"] = ts;
        return j;
    }
}

/// What the agent did in the step after a refusal.
private string nextAction(const ToolCall[] calls, string refusedTool) pure nothrow
{
    if (!calls.length) return "stopped"; // ended its turn: asked the user in text, or gave up
    foreach (ref c; calls)
        if (c.name == "question") return "asked";
    foreach (ref c; calls)
        if (c.name == "report_outcome") return "gave_up";
    foreach (ref c; calls)
        if (c.name == refusedTool) return "retried";
    return "other_tool";
}

/// The reason of a refusal text, made short and free of the command it
/// quotes so equal reasons group (`a loop body`, `a here-doc`, …).
string refusalReason(string content) pure
{
    import std.string : indexOf;
    enum perm = "Blocked by nano-coder permissions: ";
    string r;
    if (content.startsWith(perm))
    {
        r = content[perm.length .. $];
        auto dot = r.indexOf(". ");
        if (dot >= 0) r = r[0 .. dot];
    }
    else
    {
        r = content;
        auto nl = r.indexOf('\n');
        if (nl >= 0) r = r[0 .. nl];
        auto colon = r.indexOf(": ");
        if (colon >= 0) r = r[0 .. colon];
    }
    // Drop quoted parts: they name the command, not the reason.
    string o;
    bool inQuote;
    char q;
    foreach (ch; r)
    {
        if (inQuote) { if (ch == q) inQuote = false; continue; }
        if (ch == '`' || ch == '"') { inQuote = true; q = ch; o ~= "…"; continue; }
        o ~= ch;
    }
    import std.string : strip;
    o = o.strip;
    return o.length > 80 ? o[0 .. 80] : o.length ? o : "?";
}

unittest
{
    assert(refusalReason("Blocked by nano-coder permissions: a loop body (`for x in y`). Ask…") == "a loop body (…)");
    assert(refusalReason("Blocked by the sandbox: write outside the workspace\nmore") == "Blocked by the sandbox");
}

/// Seconds in a `timer_set` `after` value (`90`, `90s`, `10m`, `2h`, `1d`), or -1.
private long delaySeconds(string s) pure nothrow
{
    import std.string : strip;
    s = s.strip;
    if (!s.length) return -1;
    long n;
    size_t i;
    for (; i < s.length && s[i] >= '0' && s[i] <= '9'; ++i) n = n * 10 + (s[i] - '0');
    if (!i) return -1;
    auto unit = s[i .. $].strip;
    if (unit == "" || unit == "s" || unit.startsWith("sec")) return n;
    if (unit == "m" || unit.startsWith("min")) return n * 60;
    if (unit == "h" || unit.startsWith("hour")) return n * 3600;
    if (unit == "d" || unit.startsWith("day")) return n * 86_400;
    return -1;
}

unittest
{
    assert(delaySeconds("10m") == 600 && delaySeconds("90") == 90 && delaySeconds("2 hours") == 7200);
    assert(delaySeconds("soon") == -1);
}

/// Whether a bash command starts a process it leaves behind: `nohup`, or a
/// trailing `&` (not `&&`).
bool backgrounds(string command) pure
{
    import std.string : strip;
    auto c = command.strip;
    if (c.canFind("nohup ")) return true;
    return c.endsWith("&") && !c.endsWith("&&");
}

unittest
{
    assert(backgrounds("nohup ./server > log") && backgrounds("python -m http.server &"));
    assert(!backgrounds("make && make test") && !backgrounds("ls"));
}

/// The first unsigned number before `word` in `s` (`1234 tokens`), or -1.
private long numberBefore(string s, string word) pure
{
    import std.string : indexOf;
    auto at = s.indexOf(word);
    if (at <= 0) return -1;
    size_t e = at;
    while (e > 0 && s[e - 1] == ' ') --e;
    size_t b = e;
    while (b > 0 && ((s[b - 1] >= '0' && s[b - 1] <= '9') || s[b - 1] == ',')) --b;
    if (b == e) return -1;
    long n;
    foreach (ch; s[b .. e]) if (ch != ',') n = n * 10 + (ch - '0');
    return n;
}

/// The memory ids (`mem-<hex>`) a text names, at most a few.
private string[] memoryIds(string s) pure
{
    import std.string : indexOf;
    string[] ids;
    size_t from;
    while (ids.length < 8)
    {
        auto rel = s[from .. $].indexOf("mem-");
        if (rel < 0) break;
        size_t b = from + rel + 4, e = b;
        while (e < s.length && ((s[e] >= '0' && s[e] <= '9') || (s[e] >= 'a' && s[e] <= 'f'))) ++e;
        if (e - b >= 8) ids ~= s[from + rel .. e];
        from = e;
    }
    return ids;
}

private string strArg(const ref ToolCall c, string key) pure
{
    if (c.arguments.type != JSONType.object) return null;
    if (auto v = key in c.arguments.objectNoRef)
        if (v.type == JSONType.string) return v.str;
    return null;
}

private bool boolArg(const ref ToolCall c, string key) pure
{
    if (c.arguments.type != JSONType.object) return false;
    if (auto v = key in c.arguments.objectNoRef) return v.type == JSONType.true_;
    return false;
}

/// One session reduced as its records stream past: counters only, never
/// the messages, so its footprint does not grow with the tool output.
struct SessionTally
{
    string origin; /// the header's `origin`, or inferred (`stats tools` docs)
    string model; /// the latest model (header, then `settings` records)
    string created; /// the header's `created_at`
    string cwd; /// the header's `cwd`
    size_t turns; /// model replies
    ToolCounts[string] tools; /// by tool name
    size_t[string][string] outcomes; /// section -> counter -> n
    Hist[string] hists; /// `section.value` -> histogram
    size_t[string][string] refusals; /// reason -> what the agent did next -> n

    private static struct Await
    {
        enum Kind { refusal, recall, historyRead }
        Kind kind;
        string tool; /// refusal: the refused tool
        string reason; /// refusal: its reason
        string[] ids; /// recall: the memory ids recalled
        size_t left; /// steps left in the window
    }
    private Await[] awaits;
    private string[string] pending; // call id -> tool, for the latest step only
    private bool compacted, planMade, planUpdated, usedProcess;
    private size_t backgrounded;

    private void bump(string section, string key, size_t n = 1) pure
    {
        auto s = section in outcomes;
        if (s is null) { outcomes[section] = null; s = section in outcomes; }
        (*s)[key] = (*s).get(key, 0) + n;
    }

    private void hist(string key, ulong v) pure
    {
        auto h = key in hists;
        if (h is null) { hists[key] = Hist.init; h = key in hists; }
        h.add(v);
    }

    private ref ToolCounts tool(string name) pure return
    {
        auto p = name in tools;
        if (p is null) { tools[name] = ToolCounts.init; p = name in tools; }
        return *p;
    }

    /// The session header (`session` record data).
    void header(const JSONValue d) pure
    {
        if (d.type != JSONType.object) return;
        string s(string k)
        {
            if (auto v = k in d.objectNoRef) if (v.type == JSONType.string) return v.str;
            return null;
        }
        if (auto m = s("model")) model = m;
        created = s("created_at");
        cwd = s("cwd");
        if (auto o = s("origin")) origin = o;
    }

    /// A `settings` record: a model switch.
    void settings(const JSONValue d) pure
    {
        if (d.type != JSONType.object) return;
        if (auto v = "model" in d.objectNoRef)
            if (v.type == JSONType.string && v.str.length) model = v.str;
    }

    /// A `replace` record: the history was compacted.
    void compaction() pure nothrow @nogc { compacted = true; }

    private void flushPending() pure
    {
        foreach (id, name; pending) ++tool(name).hung;
        pending = null;
    }

    /// Add the next message of the session (in log order).
    void add(const ref Message m) pure
    {
        final switch (m.role)
        {
            case Role.system: return;
            case Role.user:
                flushPending();
                if (m.timer && !m.continuation) bump("timer_set", "fired");
                return;
            case Role.assistant: return step(m);
            case Role.tool: return result(m);
        }
    }

    private void step(const ref Message m) pure
    {
        ++turns;
        flushPending();
        // Earlier events see this step.
        Await[] still;
        foreach (ref a; awaits)
        {
            final switch (a.kind)
            {
                case Await.Kind.refusal:
                    ++refusals.require(a.reason, null).require(nextAction(m.toolCalls, a.tool), 0);
                    continue;
                case Await.Kind.recall:
                    bool acted;
                    foreach (id; a.ids)
                    {
                        if (m.content.canFind(id)) acted = true;
                        foreach (ref c; m.toolCalls) if (c.encodedArguments.canFind(id)) acted = true;
                    }
                    if (acted) { bump("memory", "recalls_acted_on"); continue; }
                    break;
                case Await.Kind.historyRead:
                    bool acted;
                    foreach (ref c; m.toolCalls) if (!c.name.startsWith("history_")) acted = true;
                    if (acted) { bump("history", "reads_acted_on"); continue; }
                    break;
            }
            if (--a.left) still ~= a;
        }
        awaits = still;
        foreach (ref c; m.toolCalls)
        {
            ++tool(c.name).calls;
            pending[c.id] = c.name;
            called(c);
        }
    }

    // Outcomes read from a call's arguments.
    private void called(const ref ToolCall c) pure
    {
        switch (c.name)
        {
            case "bash":
                auto cmd = strArg(c, "command");
                if (cmd !is null && backgrounds(cmd)) ++backgrounded;
                break;
            case "timer_set":
                bump("timer_set", "set");
                auto d = delaySeconds(strArg(c, "after"));
                if (d >= 0) hist("timer_set.delay_s", d);
                break;
            case "timer_cancel": bump("timer_set", "cancelled"); break;
            case "timer_done": bump("timer_set", "done"); break;
            case "process":
                usedProcess = true;
                auto act = strArg(c, "action");
                bump("process", act.length ? act : "?");
                break;
            case "memory_save": bump("memory", "saves"); break;
            case "memory_search": bump("memory", "searches"); break;
            case "history_search", "history_read":
                bump("history", (c.name == "history_read" ? "reads_" : "searches_")
                    ~ (compacted ? "after_compaction" : "before_compaction"));
                break;
            case "agent":
                bump("agent", boolArg(c, "background") ? "background" : "foreground");
                break;
            case "plan_add":
                if (!planMade || strArg(c, "goal").length) bump("plan", "plans_created");
                planMade = true;
                break;
            case "plan_update":
                planUpdated = true;
                auto st = strArg(c, "status");
                if (st == "done" || st == "dropped") bump("plan", "items_" ~ st);
                if (c.arguments.type == JSONType.object)
                    if (auto u = "updates" in c.arguments.objectNoRef)
                        if (u.type == JSONType.array)
                            foreach (e; u.arrayNoRef)
                                if (e.type == JSONType.object)
                                    if (auto s = "status" in e.objectNoRef)
                                        if (s.type == JSONType.string && (s.str == "done" || s.str == "dropped"))
                                            bump("plan", "items_" ~ s.str);
                break;
            default: break;
        }
        // Secrets passed by name (the `secrets` argument of the coming tool).
        if (c.arguments.type == JSONType.object)
            if (auto s = "secrets" in c.arguments.objectNoRef)
                if (s.type == JSONType.array) bump("secrets", "secrets_used", s.arrayNoRef.length);
    }

    private void result(const ref Message m) pure
    {
        auto p = m.toolCallId in pending;
        string name = p !is null ? *p : m.toolName.length ? m.toolName : "?";
        string id = m.toolCallId;
        if (p !is null) pending.remove(id);
        else ++tool(name).calls; // a result whose call is not in its turn (old logs, a resumed turn)
        auto t = &tool(name);
        t.bytes.add(m.content.length);
        if (m.isError) ++t.errors;
        if (m.content.startsWith("Blocked by "))
        {
            ++t.refusals;
            awaits ~= Await(Await.Kind.refusal, name, refusalReason(m.content), null, 1);
        }
        foreach (r; m.redactions)
        {
            bump("secrets", "masked");
            bump("secrets_by_kind", r);
            if (r.canFind("declared")) bump("secrets", "declared_secret_masked");
        }
        // A memory recall reminder on this result (tagged, or by its text).
        if (m.reminders.canFind("memory_recall") || (!m.remindersTagged && !m.reminders.length
                && m.content.canFind("note from an earlier session")))
        {
            bump("memory", "recalls");
            auto ids = memoryIds(m.content);
            if (ids.length) awaits ~= Await(Await.Kind.recall, null, null, ids, followUpWindow);
        }
        switch (name)
        {
            case "memory_search":
                if (!m.isError && !m.content.startsWith("No memories")) bump("memory", "search_hits");
                break;
            case "history_read":
                if (!m.isError) awaits ~= Await(Await.Kind.historyRead, null, null, null, followUpWindow);
                break;
            case "agent", "agent_wait":
                if (m.content.canFind("timed out") || m.content.canFind("truncated")) bump("agent", "timeouts");
                auto n = numberBefore(m.content, " tokens");
                if (n >= 0) hist("agent.tokens", n);
                break;
            case "wait_for":
                string o = "other";
                foreach (w; ["met", "timeout", "timed out", "failed", "cancelled"])
                    if (m.content.startsWith(w) || m.content.canFind("status: " ~ w)) { o = w == "timed out" ? "timeout" : w; break; }
                bump("wait_for", o);
                auto checks = numberBefore(m.content, " checks");
                if (checks >= 0) hist("wait_for.checks", checks);
                break;
            case "web_search", "web_fetch":
                if (m.isError && m.content.canFind("refused")) bump("web", name ~ "_refused");
                break;
            default: break;
        }
    }

    /// The session ended: calls still waiting are hung, refusals with no
    /// next step ended the session, and session-level outcomes are settled.
    void end() pure
    {
        flushPending();
        foreach (ref a; awaits)
            if (a.kind == Await.Kind.refusal) ++refusals.require(a.reason, null).require("session_ended", 0);
        awaits = null;
        auto t = "timer_set" in outcomes;
        if (t !is null)
        {
            import nano.arith : saturatingSub;
            // Fired (or marked done) or cancelled; the rest were never handled.
            import std.algorithm : max;
            auto handled = max((*t).get("fired", 0), (*t).get("done", 0)) + (*t).get("cancelled", 0);
            bump("timer_set", "never_handled", saturatingSub((*t).get("set", 0), handled));
        }
        if (planMade && !planUpdated) bump("plan", "sessions_never_updated");
        if (backgrounded)
        {
            bump("process", usedProcess ? "background_bash_with_process" : "orphans", backgrounded);
            if (!usedProcess) bump("process", "sessions_with_orphans");
        }
    }
}

/// The audience of a session: `interactive` (a person at the REPL),
/// `headless` (`-p`, ACP/nwf workers, sub-agents) or `unknown` (an old log
/// with no `origin`, outside a worker workspace).
string audience(string origin, string cwd) pure nothrow
{
    switch (origin)
    {
        case "interactive": return "interactive";
        case "prompt", "acp", "subagent": return "headless";
        default:
            // Before the header carried `origin`: nwf runs work in an
            // `agent-runs/` workspace.
            return cwd.canFind("/agent-runs/") ? "headless" : "unknown";
    }
}

/// The model family a spec belongs to (`github-copilot/claude-opus-4` ->
/// `claude-opus-4`): the part after the provider.
string modelName(string spec) pure
{
    import std.string : lastIndexOf;
    if (!spec.length) return "?";
    auto s = spec.lastIndexOf('/');
    return s < 0 ? spec : spec[s + 1 .. $];
}

/// Totals over the sessions added so far.
struct ToolStats
{
    Group all; /// every session
    Group[string] byAudience; /// `interactive`, `headless`, `unknown`
    Group[string] byModel; /// by model name
    size_t[string][string] outcomes; /// section -> counter -> n
    Hist[string] hists; /// `section.value` -> histogram
    size_t[string][string] refusals; /// reason -> next action -> n
    size_t unreadable; /// logs that could not be read
    string lastError; /// why the last of them could not be
    size_t skipped; /// paths that could not be listed or inspected
    string lastSkipped; /// why the last of them was skipped
    size_t filtered; /// sessions left out by `--since`

    /// Add one session's messages (in log order), with its header fields.
    void addSession(const Message[] messages, string origin = null, string model = null) pure
    {
        SessionTally t;
        t.origin = origin;
        t.model = model;
        foreach (ref m; messages) t.add(m);
        t.end();
        addSession(t);
    }

    /// Add one session already reduced (and ended).
    void addSession(const ref SessionTally t) pure
    {
        all.add(t.turns, t.tools);
        byAudience.require(audience(t.origin, t.cwd)).add(t.turns, t.tools);
        byModel.require(modelName(t.model)).add(t.turns, t.tools);
        foreach (s, m; t.outcomes)
            foreach (k, n; m) outcomes.require(s, null).require(k, 0) += n;
        foreach (k, ref h; t.hists) hists.require(k).merge(h);
        foreach (r, m; t.refusals)
            foreach (k, n; m) refusals.require(r, null).require(k, 0) += n;
    }

    /// A plain-text report.
    string toText() const pure
    {
        import std.algorithm : sort;
        import std.array : appender;
        auto o = appender!string;
        o ~= format("%s sessions, %s turns\n", all.sessions, all.turns);
        groupText(o, "all sessions", all);
        foreach (name; sortedKeys(byAudience)) groupText(o, name ~ " sessions", byAudience[name]);
        foreach (name; sortedKeys(byModel)) groupText(o, "model " ~ name, byModel[name], true);
        o ~= "\noutcomes\n";
        foreach (s; sortedKeys(outcomes))
        {
            o ~= format("  %s:", s);
            foreach (k; sortedKeys(outcomes[s])) o ~= format(" %s=%s", k, outcomes[s][k]);
            o ~= "\n";
        }
        foreach (k; sortedKeys(hists))
            o ~= format("  %s: n=%s median<=%s p95<=%s\n", k, hists[k].count, hists[k].quantile(500), hists[k].quantile(950));
        o ~= "\nguard refusals by reason (what the agent did next)\n";
        if (!refusals.length) o ~= "  none\n";
        foreach (r; sortedKeys(refusals))
        {
            size_t total;
            foreach (n; refusals[r]) total += n;
            o ~= format("  %6s  %s:", total, r);
            foreach (k; sortedKeys(refusals[r])) o ~= format(" %s=%s", k, refusals[r][k]);
            o ~= "\n";
        }
        if (filtered) o ~= format("\n%s session(s) before --since left out\n", filtered);
        if (unreadable) o ~= format("\n%s log(s) could not be read and are left out (last: %s)\n", unreadable, lastError);
        if (skipped) o ~= format("\n%s path(s) could not be listed or inspected and were skipped (last: %s)\n", skipped, lastSkipped);
        o ~= "\nturns: model replies. err/refused: % of calls. bytes: result size, to within a factor of two. "
            ~ "hung: calls with no result when the session ended.";
        return o[];
    }

    private static void groupText(O)(ref O o, string title, const ref Group g, bool brief = false) pure
    {
        import std.algorithm : sort;
        o ~= format("\n%s: %s sessions, %s turns\n", title, g.sessions, g.turns);
        if (brief && !g.tools.length) return;
        o ~= format("  %-20s %8s %9s %8s %7s %8s %10s %10s %6s\n", "tool", "calls", "sessions",
            "/100turn", "err", "refused", "bytes p50", "bytes p95", "hung");
        auto names = sortedKeys(g.tools);
        names.sort!((a, b) => g.tools[a].calls != g.tools[b].calls ? g.tools[a].calls > g.tools[b].calls : a < b);
        foreach (n; names)
        {
            const c = g.tools[n];
            o ~= format("  %-20s %8s %4s %3.0f%% %8.1f %6.1f%% %7.1f%% %10s %10s %6s\n", n, c.calls, c.sessions,
                g.sessions ? 100.0 * c.sessions / g.sessions : 0.0, g.turns ? 100.0 * c.calls / g.turns : 0.0,
                c.calls ? 100.0 * c.errors / c.calls : 0.0, c.calls ? 100.0 * c.refusals / c.calls : 0.0,
                c.bytes.quantile(500), c.bytes.quantile(950), c.hung);
        }
    }

    /// The report as JSON (schema in docs/sessions.md, `schema` = `schemaVersion`).
    JSONValue toJson() const pure
    {
        JSONValue j = ["schema": schemaVersion];
        j["unreadable"] = unreadable;
        j["skipped"] = skipped;
        j["filtered"] = filtered;
        j["all"] = all.toJson;
        JSONValue groups(const Group[string] m)
        {
            JSONValue v = JSONValue(string[string].init);
            foreach (k, ref g; m) v[k] = g.toJson;
            return v;
        }
        j["by_audience"] = groups(byAudience);
        j["by_model"] = groups(byModel);
        JSONValue nested(const size_t[string][string] m)
        {
            JSONValue v = JSONValue(string[string].init);
            foreach (s, inner; m)
            {
                JSONValue i = JSONValue(string[string].init);
                foreach (k, n; inner) i[k] = n;
                v[s] = i;
            }
            return v;
        }
        j["outcomes"] = nested(outcomes);
        JSONValue h = JSONValue(string[string].init);
        foreach (k, ref x; hists)
        {
            JSONValue v = ["count": x.count];
            v["median"] = x.quantile(500);
            v["p95"] = x.quantile(950);
            v["hist"] = x.toJson;
            h[k] = v;
        }
        j["values"] = h;
        j["refusals"] = nested(refusals);
        return j;
    }
}

private string[] sortedKeys(V)(const V[string] m) pure
{
    import std.algorithm : sort;
    string[] ks;
    foreach (k, _; m) ks ~= k;
    ks.sort();
    return ks;
}

/// One session log reduced to its tally, a record at a time. `origin` is
/// the default when the header has none (`subagent` for a child log).
SessionTally logTally(string path, string origin = null)
{
    import nano.session : streamLogLinesUntil, messageFromRecord, recordType;
    SessionTally t;
    t.origin = origin;
    streamLogLinesUntil(path, (const(char)[] line) {
        auto type = recordType(line);
        // A replace record can be megabytes: its type is all we need.
        if (type == "replace") { t.compaction(); return true; }
        if (type != "message" && type != "session" && type != "settings") return true;
        auto j = parseJSON(line);
        auto d = "data" in j;
        if (d is null) return true;
        if (type == "session") t.header(*d);
        else if (type == "settings") t.settings(*d);
        else
        {
            auto m = messageFromRecord(*d);
            t.add(m);
        }
        return true;
    }, null, (size_t b) { throw new Exception(format("a record of %s bytes is too large to read", b)); });
    t.end();
    return t;
}

/// Read every session log in `dirs` (and the sub-agent logs below them)
/// into stats, keeping the sessions created on or after `since` (a date or
/// RFC 3339 prefix; null: all). A log that can't be read is counted in
/// `unreadable`, a path that can't be listed in `skipped`.
ToolStats collect(const string[] dirs, string since = null)
{
    ToolStats st;
    foreach (d; dirs) collectInto(d, st, since);
    return st;
}

private void collectInto(string dir, ref ToolStats st, string since)
{
    import nano.reminder_stats : walkLogs, WalkErrors;
    WalkErrors w;
    walkLogs(dir, (string path, size_t depth) {
        auto t = logTally(path, depth ? "subagent" : null);
        // RFC 3339 stamps compare as strings; a log with no stamp is kept.
        if (since.length && t.created.length && t.created < since) { ++st.filtered; return; }
        st.addSession(t);
    }, w);
    st.unreadable += w.unreadable;
    st.skipped += w.skipped;
    if (w.lastError.length) st.lastError = w.lastError;
    if (w.lastSkipped.length) st.lastSkipped = w.lastSkipped;
}

version (unittest)
{
    private Message calls(ToolCall[] cs...)
    {
        return Message.assistant("", cs.dup);
    }

    private ToolCall tc(string id, string name, string args = "{}")
    {
        return ToolCall.fromRaw(id, name, args);
    }

    private Message res(string id, string name, string content, bool error = false)
    {
        auto m = Message.toolResult(id, name, content);
        m.isError = error;
        return m;
    }
}

unittest // per-tool calls, sessions, errors, refusals, bytes, hung; groups by audience and model
{
    ToolStats st;
    st.addSession([calls(tc("1", "bash", `{"command":"ls"}`)), res("1", "bash", "abc"),
        calls(tc("2", "bash", `{"command":"for f in *; do x; done"}`)),
        res("2", "bash", "Blocked by nano-coder permissions: a loop body (`for f`). Try…", true),
        calls(tc("3", "bash", `{"command":"ls *"}`)), res("3", "bash", "x"),
        calls(tc("4", "glob", `{"pattern":"**"}`))], "interactive", "xai/grok-4");
    st.addSession([calls(tc("1", "read_file")), res("1", "read_file", "0123456789"),
        Message.assistant("done", null)], "acp", "github-copilot/claude-opus-4");
    auto b = st.all.tools["bash"];
    assert(b.calls == 3 && b.sessions == 1 && b.errors == 1 && b.refusals == 1 && b.hung == 0);
    assert(st.all.tools["glob"].hung == 1 && st.all.turns == 6 && st.all.sessions == 2);
    assert(st.byAudience["interactive"].tools["bash"].calls == 3 && st.byAudience["headless"].sessions == 1);
    assert(st.byModel["claude-opus-4"].tools["read_file"].bytes.quantile(500) == 15);
    assert(st.refusals["a loop body (…)"]["retried"] == 1);
    auto j = st.toJson;
    assert(j["schema"].integer == schemaVersion && j["all"]["tools"]["bash"]["refusals"].uinteger == 1);
    auto text = st.toText;
    assert(text.canFind("headless sessions") && text.canFind("a loop body") && text.canFind("model grok-4"), text);
}

unittest // tool-specific outcomes: timers, plans, memories, history, agents, web, secrets, wait_for, process
{
    auto fired = Message.user("timer fired");
    fired.timer = true;
    auto recall = res("6", "bash", "ok\n\n<system-reminder>📌 note from an earlier session: [mem-0123456789abcdef] x</system-reminder>");
    recall.reminders = ["memory_recall"];
    auto masked = res("9", "bash", "token=[masked]");
    masked.redactions = ["key_name/token", "declared/declared_secret"];
    ToolStats st;
    st.addSession([
        calls(tc("1", "timer_set", `{"after":"10m"}`), tc("2", "timer_set", `{"after":"30s"}`),
            tc("3", "timer_set", `{"after":"1h"}`)),
        res("1", "timer_set", "ok"), res("2", "timer_set", "ok"), res("3", "timer_set", "ok"),
        fired, calls(tc("4", "timer_cancel", `{"id":2}`)), res("4", "timer_cancel", "ok"),
        calls(tc("5", "plan_add", `{"goal":"g","items":["a"]}`)), res("5", "plan_add", "ok"),
        calls(tc("6", "bash", `{"command":"nohup srv &"}`)), recall,
        calls(tc("7", "memory_search", `{"pattern":"mem-0123456789abcdef"}`)), res("7", "memory_search", "[mem-0123456789abcdef] x"),
        calls(tc("8", "memory_search", `{"pattern":"y"}`)), res("8", "memory_search", "No memories match"),
        calls(tc("9", "bash", `{"command":"cat cfg"}`)), masked,
        calls(tc("10", "agent", `{"task":"t","background":true}`)), res("10", "agent", "done, 1,234 tokens"),
        calls(tc("11", "agent", `{"task":"t"}`)), res("11", "agent", "timed out after 600s"),
        calls(tc("12", "web_fetch", `{"url":"http://10.0.0.1"}`)), res("12", "web_fetch", "refused 10.0.0.1: private address", true),
        calls(tc("13", "wait_for", `{"secrets":["GH"]}`)), res("13", "wait_for", "met after 3 checks"),
        calls(tc("14", "history_read", `{"id":3}`)), res("14", "history_read", "#3 x"),
        calls(tc("15", "read_file")), res("15", "read_file", "x"),
    ]);
    auto o = st.outcomes;
    assert(o["timer_set"]["set"] == 3 && o["timer_set"]["fired"] == 1 && o["timer_set"]["cancelled"] == 1);
    assert(o["timer_set"]["never_handled"] == 1 && st.hists["timer_set.delay_s"].count == 3);
    assert(o["plan"]["plans_created"] == 1 && o["plan"]["sessions_never_updated"] == 1);
    assert(o["memory"]["recalls"] == 1 && o["memory"]["recalls_acted_on"] == 1);
    assert(o["memory"]["searches"] == 2 && o["memory"]["search_hits"] == 1);
    assert(o["secrets"]["masked"] == 2 && o["secrets"]["declared_secret_masked"] == 1 && o["secrets"]["secrets_used"] == 1);
    assert(o["agent"]["background"] == 1 && o["agent"]["foreground"] == 1 && o["agent"]["timeouts"] == 1);
    assert(st.hists["agent.tokens"].quantile(1000) == 2047);
    assert(o["web"]["web_fetch_refused"] == 1 && o["wait_for"]["met"] == 1 && st.hists["wait_for.checks"].count == 1);
    assert(o["process"]["orphans"] == 1 && o["process"]["sessions_with_orphans"] == 1);
    assert(o["history"]["reads_before_compaction"] == 1 && o["history"]["reads_acted_on"] == 1);
    // Plan items done and dropped; a plan that is updated is not counted as never updated.
    ToolStats p;
    p.addSession([calls(tc("1", "plan_add", `{"items":["a","b"]}`)), res("1", "plan_add", "ok"),
        calls(tc("2", "plan_update", `{"updates":[{"id":1,"status":"done"},{"id":2,"status":"dropped"}]}`)),
        res("2", "plan_update", "ok"), calls(tc("3", "process", `{"action":"start"}`)), res("3", "process", "ok")]);
    assert(p.outcomes["plan"]["items_done"] == 1 && p.outcomes["plan"]["items_dropped"] == 1);
    assert("sessions_never_updated" !in p.outcomes["plan"] && p.outcomes["process"]["start"] == 1);
}

unittest // a refusal followed by a final answer or by nothing; old untagged logs read by text
{
    enum blocked = "Blocked by nano-coder permissions: a here-doc. Ask…";
    ToolStats st;
    st.addSession([calls(tc("1", "bash")), res("1", "bash", blocked), Message.assistant("I can't", null)]);
    st.addSession([calls(tc("1", "bash")), res("1", "bash", blocked)]);
    assert(st.refusals["a here-doc"]["stopped"] == 1 && st.refusals["a here-doc"]["session_ended"] == 1);
    // Untagged recall reminder text still counts; an unknown origin outside a workspace stays unknown.
    assert(st.byAudience["unknown"].sessions == 2);
    ToolStats u;
    u.addSession([calls(tc("1", "bash")), res("1", "bash", "x\n\nnote from an earlier session [mem-0123456789abcdef]")]);
    assert(u.outcomes["memory"]["recalls"] == 1);
    assert(audience(null, "/Users/x/agent-runs/w/workspace") == "headless" && audience("prompt", "") == "headless");
}

unittest // collect streams logs from several dirs, honours --since, reads origin and compactions, child logs
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, write;
    import std.path : buildPath;
    auto dir = buildPath(tempDir, "nano-d-tool-stats-collect");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(buildPath(dir, "a", "s1"));
    mkdirRecurse(buildPath(dir, "b"));
    scope (exit) rmdirRecurse(dir);
    enum call = `{"type":"message","data":{"role":"assistant","content":"","tool_calls":[{"id":"1","name":"history_read","arguments":{}}]}}` ~ "\n";
    enum result = `{"type":"message","data":{"role":"tool","tool_call_id":"1","name":"history_read","content":"x"}}` ~ "\n";
    write(buildPath(dir, "a", "s1.jsonl"), `{"type":"session","data":{"id":"s1","created_at":"2026-12-10T00:00:00+00:00","model":"p/m1","origin":"acp"}}` ~ "\n"
        ~ `{"type":"replace","data":{"messages":[]}}` ~ "\n" ~ call ~ result);
    write(buildPath(dir, "a", "s1", "sub-1.jsonl"), call ~ result);
    write(buildPath(dir, "b", "s2.jsonl"), `{"type":"session","data":{"id":"s2","created_at":"2026-11-01T00:00:00+00:00","model":"p/m2"}}` ~ "\n"
        ~ `{"type":"settings","data":{"model":"p/m3"}}` ~ "\n" ~ call ~ result);
    auto st = collect([buildPath(dir, "a"), buildPath(dir, "b")]);
    assert(st.all.sessions == 3 && st.unreadable == 0, st.lastError);
    assert(st.byAudience["headless"].sessions == 2 && "m3" in st.byModel && "m1" in st.byModel);
    assert(st.outcomes["history"]["reads_after_compaction"] == 1 && st.outcomes["history"]["reads_before_compaction"] == 2);
    auto since = collect([buildPath(dir, "a"), buildPath(dir, "b")], "2026-12-01");
    assert(since.all.sessions == 2 && since.filtered == 1);
}

unittest // a large log streams: many records, a bounded tally
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists;
    import std.path : buildPath;
    import std.stdio : File;
    auto dir = buildPath(tempDir, "nano-d-tool-stats-large");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    {
        auto f = File(buildPath(dir, "s1.jsonl"), "w");
        import std.array : replicate;
        auto big = "y".replicate(64 * 1024);
        foreach (i; 0 .. 300)
        {
            f.writef(`{"type":"message","data":{"role":"assistant","content":"","tool_calls":[{"id":"c%s","name":"read_file","arguments":{}}]}}`, i);
            f.write("\n");
            f.writef(`{"type":"message","data":{"role":"tool","tool_call_id":"c%s","name":"read_file","content":"%s"}}`, i, big);
            f.write("\n");
        }
    }
    auto st = collect([dir]);
    auto r = st.all.tools["read_file"];
    assert(r.calls == 300 && r.hung == 0 && r.bytes.quantile(500) == 131_071, format("%s", r.bytes.quantile(500)));
}
