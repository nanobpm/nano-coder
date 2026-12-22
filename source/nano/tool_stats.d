/// `nano-coder stats tools` (issue #488): how agents use each tool over the
/// saved session logs, and where they hit friction. Per tool: calls,
/// sessions, calls per 100 turns, the error and refusal rates and the bytes
/// each result added to the context, overall, for interactive and headless
/// sessions separately and per model. Then tool-specific outcomes (timers,
/// `process`, secrets, memories, history, sub-agents, plans,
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
enum int schemaVersion = 2;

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
private string nextAction(const ToolCall[] calls, string refusedTool) pure
{
    if (!calls.length) return "stopped"; // ended its turn: asked the user in text, or gave up
    foreach (ref c; calls)
        if (c.name == "question") return "asked";
    foreach (ref c; calls)
        if (c.name == "report_outcome")
        {
            import nano.goal : parseStatus, OutcomeStatus;
            import nano.option : unwrap;
            string st;
            if (c.arguments.type == JSONType.object)
                if (auto v = "status" in c.arguments.objectNoRef)
                    if (v.type == JSONType.string) st = v.str;
            auto s = parseStatus(st);
            if (s.isNone) return "gave_up";
            final switch (s.unwrap("isSome"))
            {
                case OutcomeStatus.needsInput: return "asked";
                case OutcomeStatus.blocked: return "gave_up";
                case OutcomeStatus.completed: return "stopped";
            }
        }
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
    // Drop path-like words too (`/a/b is outside …`): unquoted file
    // names would otherwise make one reason per path.
    import std.array : split, join;
    auto words = o.split(' ');
    foreach (ref w; words)
        if (w.canFind('/') || w.canFind('\\')) w = "…";
    import std.string : strip;
    o = words.join(" ").strip;
    return o.length > 80 ? o[0 .. 80] : o.length ? o : "?";
}

/// Distinct refusal reasons kept per report; later new ones share
/// `otherReason`, so the maps stay bounded however long the log.
enum maxRefusalReasons = 64;
/// ditto
enum otherReason = "(other reasons)";

// The key `reason` is counted under in `map`, bounded by maxRefusalReasons.
private string reasonKey(V)(const V[string] map, string reason) pure
{
    return reason in map || map.length < maxRefusalReasons ? reason : otherReason;
}

unittest
{
    assert(refusalReason("Blocked by nano-coder permissions: a loop body (`for x in y`). Ask…") == "a loop body (…)");
    assert(refusalReason("Blocked by the sandbox: write outside the workspace\nmore") == "Blocked by the sandbox");
    assert(refusalReason("Blocked by nano-coder permissions: /a/b.d is outside the workspace sandbox's writable directories. x")
        == refusalReason("Blocked by nano-coder permissions: /c/d.d is outside the workspace sandbox's writable directories. x"));
    size_t[string] m;
    foreach (i; 0 .. maxRefusalReasons) m[format("r%s", i)] = 1;
    assert(reasonKey(m, "r1") == "r1" && reasonKey(m, "new") == otherReason);
}

/// Seconds in a `timer_set` `after` value, read by the timer tool's own
/// parser (`90`, `10m`, `1h30m`, `1.5h`), or -1 when it rejects it.
private long delaySeconds(string s) pure
{
    import nano.timers : parseDelay, TimerError;
    if (!s.length) return -1;
    try return parseDelay(s);
    catch (TimerError) return -1; // the call failed too: no delay to record
}

unittest
{
    assert(delaySeconds("10m") == 600 && delaySeconds("90") == 90 && delaySeconds("2 hours") == 7200);
    assert(delaySeconds("1h30m") == 5400 && delaySeconds("1.5h") == 5400);
    assert(delaySeconds("soon") == -1 && delaySeconds(null) == -1);
}

/// The delay in a `timer_set` result's `(in 1h05m)`, or -1.
private long resultDelay(string s) pure
{
    import std.string : indexOf;
    auto b = s.indexOf("(in ");
    if (b < 0) return -1;
    auto e = s[b .. $].indexOf(')');
    return e < 0 ? -1 : delaySeconds(s[b + 4 .. b + e]);
}

unittest
{
    assert(resultDelay("Timer 1 set for 14:30 (in 1h05m). When…") == 3900 && resultDelay("x") == -1);
}

/// The ids in `Timer <id>` mentions of a text that are followed by `tail`
/// (` set for`, `, set at`), at most a few.
private long[] timerIds(string s, string tail) pure
{
    import std.string : indexOf;
    long[] ids;
    size_t from;
    while (ids.length < 16)
    {
        auto rel = s[from .. $].indexOf("Timer ");
        if (rel < 0) break;
        size_t b = from + rel + 6, e = b;
        long n;
        while (e < s.length && s[e] >= '0' && s[e] <= '9' && e - b < 18) n = n * 10 + (s[e++] - '0');
        if (e > b && s[e .. $].startsWith(tail)) ids ~= n;
        from = e > b ? e : b;
    }
    return ids;
}

unittest
{
    assert(timerIds("Timer 3 set for 10:00", " set for") == [3]);
    assert(timerIds("Timer 1, set at 9, fired: a\nTimer 2, set at 9, fired: b", ", set at") == [1, 2]);
    assert(timerIds("Timer 1 marked done.", ", set at") == []);
}

private long intArg(const ref ToolCall c, string key) pure
{
    if (c.arguments.type != JSONType.object) return -1;
    if (auto v = key in c.arguments.objectNoRef)
    {
        if (v.type == JSONType.integer) return v.integer;
        // The timer tool also takes a numeric string id ("3", " 3 ").
        if (v.type == JSONType.string)
        {
            import std.string : strip;
            auto t = v.str.strip;
            if (t.length == 0 || t.length > 18) return -1;
            long n;
            foreach (ch; t)
            {
                if (ch < '0' || ch > '9') return -1;
                n = n * 10 + (ch - '0');
            }
            return n;
        }
    }
    return -1;
}

unittest
{
    import std.json : parseJSON;
    ToolCall c;
    c.arguments = parseJSON(`{"id": "2"}`);
    assert(intArg(c, "id") == 2);
    c.arguments = parseJSON(`{"id": " 7 "}`);
    assert(intArg(c, "id") == 7);
    c.arguments = parseJSON(`{"id": 4}`);
    assert(intArg(c, "id") == 4);
    c.arguments = parseJSON(`{"id": "x"}`);
    assert(intArg(c, "id") == -1);
}

/// Whether a bash command starts a process it leaves behind: `nohup` in
/// command position, or an unquoted, unescaped background `&` (not `&&`,
/// `>&`, `&>` or `|&`). Quoted text and escapes launch nothing.
bool backgrounds(string command) pure
{
    char quote = 0; // char.init is 0xFF, not "no quote"
    bool cmdStart = true; // the next word is in command position
    import nano.bgproc : classifyCommandWord, CommandWord, CommandState;
    CommandState st;
    for (size_t i = 0; i < command.length; ++i)
    {
        immutable ch = command[i];
        if (quote)
        {
            if (ch == '\\' && quote == '"') ++i;
            else if (ch == quote) quote = 0;
            continue;
        }
        if (cmdStart && st.operand && (ch == '\\' || ch == '\'' || ch == '"'))
        {
            size_t end; // a quoted option operand: skip the whole word (an `env -S` string may run nohup)
            if (classifyCommandWord(command, i, end, st) == CommandWord.nohup) return true;
            i = end - 1;
            continue;
        }
        switch (ch)
        {
            case '\\': ++i; cmdStart = false; break;
            case '\'', '"': quote = ch; cmdStart = false; break;
            case '&':
                immutable prev = i ? command[i - 1] : ' ', next = i + 1 < command.length ? command[i + 1] : ' ';
                if (next == '&') { ++i; cmdStart = true; st = CommandState.init; break; }
                if (prev == '>' || prev == '<' || prev == '|' || next == '>') break;
                return true;
            case ';', '|', '(', '\n': cmdStart = true; st = CommandState.init; break;
            case ' ', '\t': break;
            default:
                if (cmdStart)
                {
                    size_t end;
                    final switch (classifyCommandWord(command, i, end, st))
                    {
                        case CommandWord.nohup: return true;
                        case CommandWord.prefix: i = end - 1; continue;
                        case CommandWord.other: break;
                    }
                }
                cmdStart = false;
                break;
        }
    }
    return false;
}

unittest
{
    assert(backgrounds("nohup ./server > log") && backgrounds("python -m http.server &"));
    assert(!backgrounds("make && make test") && !backgrounds("ls"));
    assert(!backgrounds(`printf '%s\n' 'nohup server &'`) && !backgrounds(`printf '%s\n' done \&`));
    assert(!backgrounds("echo nohup x") && !backgrounds("cmd 2>&1 | tee log") && !backgrounds("cmd &> log"));
    assert(backgrounds("cd x && nohup ./s > log") && backgrounds("./s & echo started") && backgrounds("(sleep 9; x) &"));
    // `nohup` as an argument is not a nohup invocation (#504).
    assert(!backgrounds("grep nohup file") && !backgrounds("grep -r nohup src") && !backgrounds("cat nohup.out"));
    assert(!backgrounds("FOO=nohup make") && !backgrounds("git log --grep nohup"));
    assert(backgrounds("FOO=1 nohup ./s") && backgrounds("sudo nohup ./s") && backgrounds("then nohup ./s"));
    // wrapper options: lookups and option operands (both consumers)
    assert(!backgrounds("command -v nohup") && !backgrounds("command -V nohup") && !backgrounds("exec -a nohup sleep 1"));
    assert(backgrounds("exec -a worker nohup ./s") && backgrounds("sudo -u bob nohup ./s") && backgrounds("exec -a 'my w' nohup ./s"));
    assert(backgrounds("command nohup ./s") && backgrounds("env -u X nohup ./s") && !backgrounds("env -u nohup ls"));
    // env long options, quoted assignments, env -S, assignment contexts (both consumers)
    assert(!backgrounds("env --unset nohup /bin/true") && backgrounds("env --unset X nohup /bin/true"));
    assert(backgrounds("env --chdir /tmp nohup ./s") && !backgrounds("env --chdir nohup ls"));
    assert(backgrounds(`FOO="a b" nohup ./s`) && backgrounds("FOO='a b' BAR=1 nohup ./s") && !backgrounds(`FOO="a b" ls nohup`));
    assert(backgrounds("env -S 'nohup ./server'") && backgrounds(`env -S "nohup ./server"`) && backgrounds("env -S nohup ./s"));
    assert(!backgrounds("env -S 'ls -l' nohup") && backgrounds("env -S 'A=1' nohup ./s"));
    assert(!backgrounds("command FOO=1 nohup true") && !backgrounds("exec FOO=1 nohup true") && backgrounds("env FOO=1 nohup true"));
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

/// The memory id of each recall-note header (`note from an earlier
/// session (…): [mem-…]`) in a result, once each. With `tags` (one per
/// appended note) only the last `tags` headers count: earlier ones are
/// quoted output, not this result's recall.
private string[] recallIds(string s, size_t tags) pure
{
    import std.string : indexOf;
    enum head = "note from an earlier session";
    string[] ids;
    size_t from;
    while (true)
    {
        auto rel = s[from .. $].indexOf(head);
        if (rel < 0) break;
        size_t at = from + rel + head.length;
        from = at;
        auto line = s[at .. $];
        auto nl = line.indexOf('\n');
        if (nl >= 0) line = line[0 .. nl];
        auto br = line.indexOf("[mem-");
        if (br < 0) continue;
        auto got = memoryIds(line[br + 1 .. $]);
        if (got.length) ids ~= got[0];
    }
    if (tags && ids.length > tags) ids = ids[$ - tags .. $];
    string[] once;
    foreach (id; ids) if (!once.canFind(id)) once ~= id;
    return once;
}

unittest
{
    enum n = "📌 note from an earlier session (verify; x): [mem-0123456789abcdef] a mem-fedcba9876543210\n";
    assert(recallIds("out mem-1111111111111111\n" ~ n, 1) == ["mem-0123456789abcdef"]);
    enum o = "📌 note from an earlier session (verify; x): [mem-aaaaaaaaaaaaaaaa] q\n";
    assert(recallIds(o ~ n, 1) == ["mem-0123456789abcdef"] && recallIds(o ~ n, 0).length == 2);
    assert(recallIds(n ~ n, 2) == ["mem-0123456789abcdef"]);
}

/// A call's decoded argument values, lowercased (as `nano.memory.argumentText`),
/// so quotes in a command match a note's literal text; the raw encoding,
/// lowercased, when it does not parse.
private string callText(const ref ToolCall c) pure
{
    import std.uni : toLower;
    import nano.memory : argumentText;
    return c.invalidArguments.length ? c.invalidArguments.toLower : argumentText(c.arguments);
}

unittest // decoded arguments match a note's literal text (issue #613)
{
    ToolCall c;
    c.arguments = parseJSON(`{"command":"export MODE=\"dev\""}`);
    assert(callText(c).canFind(`mode="dev"`));
    c.invalidArguments = "NOT JSON";
    assert(callText(c) == "not json");
}

/// The text of the recall note for `id` in a tool result (its line), or null.
private string recallLine(string s, string id) pure
{
    import std.string : indexOf, lastIndexOf;
    // The trailing occurrence: the appended recall header, not quoted output.
    auto at = s.lastIndexOf("[" ~ id ~ "]");
    if (at < 0) return null;
    auto start = s[0 .. at].lastIndexOf('\n') + 1;
    auto rest = s[start .. $];
    auto nl = rest.indexOf('\n');
    return nl >= 0 ? rest[0 .. nl] : rest;
}

/// A recall note's distinctive strings, lowercased: backticked spans and
/// path- or URL-like tokens (as `nano.memory.recallSpecifics`), at least 6
/// characters. The memory id is matched separately.
string[] noteSpecifics(string note) pure
{
    import std.array : split;
    import std.string : strip;
    import std.uni : toLower, isWhite;
    string[] out_;
    void add(string raw)
    {
        auto t = raw.strip.strip(".,;:)(").toLower;
        if (t.length >= 6 && t.length <= 200 && !t.startsWith("mem-") && !out_.canFind(t)) out_ ~= t;
    }
    foreach (i, span; note.split('`')) if (i % 2 == 1) add(span);
    string token;
    void flush()
    {
        if (token.startsWith("/") || token.startsWith("~/") || token.startsWith("http://") || token.startsWith("https://"))
            add(token);
        token = null;
    }
    foreach (dchar c; note)
    {
        if (isWhite(c) || c == '`' || c == '"' || c == '\'' || c == '(' || c == ')'
            || c == '[' || c == ']' || c == '<' || c == '>') flush();
        else token ~= c;
    }
    flush();
    return out_;
}

/// Whether `text` uses a recalled note: names its id or one of its specifics.
private bool usesNote(string text, string id, const string[] specifics) pure
{
    import std.uni : toLower;
    if (text.canFind(id)) return true;
    if (!specifics.length) return false;
    auto l = text.toLower;
    foreach (x; specifics) if (l.canFind(x)) return true;
    return false;
}

unittest // issue #613: a note's specifics
{
    import std.array : join;
    auto n = "📌 note (verify; user): [mem-0123456789abcdef] Run `nano-speak here on`; see ~/.local/bin/nano-speak. (check: https://example.com/docs)";
    assert(noteSpecifics(n) == ["nano-speak here on", "~/.local/bin/nano-speak", "https://example.com/docs"], noteSpecifics(n).join("|"));
    assert(noteSpecifics("Read [config](/etc/demo/settings.toml) now") == ["/etc/demo/settings.toml"]);
    assert(noteSpecifics("see (~/.config/demo.toml) and <https://example.com/x>") == ["~/.config/demo.toml", "https://example.com/x"]);
    assert(recallLine("a\n" ~ n ~ "\nb", "mem-0123456789abcdef") == n);
    assert(recallLine("old [mem-0123456789abcdef] `stale-thing`\n" ~ n, "mem-0123456789abcdef") == n,
        "the trailing recall header, not earlier quoted output");
    assert(usesNote("NANO-SPEAK HERE ON", "mem-x", noteSpecifics(n)) && !usesNote("git status", "mem-x", noteSpecifics(n)));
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
    ToolCounts[string][string] modelTools; /// model -> tool -> counts, by the model that made each call
    size_t[string] modelTurns; /// model -> replies it made
    size_t[string][string] outcomes; /// section -> counter -> n
    Hist[string] hists; /// `section.value` -> histogram
    size_t[string][string] refusals; /// reason -> what the agent did next -> n

    private static struct Await
    {
        enum Kind { refusal, recall, historyRead }
        Kind kind;
        string tool; /// refusal: the refused tool
        string reason; /// refusal: its reason
        string id; /// recall: the memory id recalled
        size_t left; /// steps left in the window
        string[] specifics; /// recall: the note's distinctive strings (lowercased)
    }
    private Await[] awaits;
    // A call waiting for its result; its outcomes count only once the
    // result shows it ran (a refused or failed call changed nothing).
    private static struct Pending
    {
        string name; /// the tool
        string model; /// the model that made the call
        bool background; /// bash: starts a process it leaves behind
        size_t done, dropped; /// plan_update: items it marks done / dropped
        long timerId = -1; /// timer_cancel / timer_done: the timer
        bool delayFromResult; /// timer_set with `at`: its delay is read from the result's `(in …)`
        bool outcome; /// report_outcome: the harness echoes its answer as an assistant message
        size_t secretsRequested; /// names in the call's `secrets` argument (older logs only)
        string args; /// the call's decoded argument text, lowercased (recall follow-up)
    }
    private Pending[string] pending; // call id -> call, for the latest step only
    private bool compacted, planMade, planUpdated, usedProcess;
    private size_t backgrounded;
    // Timers set and not yet fired, done or cancelled; settled ones are
    // only counted, so the map stays as small as the live timer list.
    private bool[long] timersLive;
    private size_t timersFired;
    private bool timersEverSet;
    private bool synthetic; // the next text-only assistant message is the outcome echo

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

    // Apply `f` to the counts of `name`, overall and for `model`.
    private void tool(string name, string model, scope void delegate(ref ToolCounts) pure @safe f) pure
    {
        f(tools.require(name));
        f(modelTools.require(modelName(model), null).require(name));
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
        foreach (id, ref p; pending) tool(p.name, p.model, (ref c) { ++c.hung; });
        pending = null;
    }

    /// Add the next message of the session (in log order).
    void add(const ref Message m) pure
    {
        final switch (m.role)
        {
            case Role.system: return;
            case Role.user:
                // Anything between the report and the echo (a Stop hook's
                // rejection) means the turn went on: no echo follows.
                synthetic = false;
                flushPending();
                // Idle deliveries come as automatic input (`auto_initiated`).
                if ((m.timer || m.autoInitiated) && !m.continuation)
                {
                    // Fired timers, not nudges about pending ones; a firing can carry several.
                    foreach (id; timerIds(m.content, ", set at"))
                        if (id in timersLive) { timersLive.remove(id); ++timersFired; }
                    // A background sub-agent's report.
                    subagentReport(m.content);
                }
                return;
            case Role.assistant: return step(m);
            case Role.tool: return result(m);
        }
    }

    private void step(const ref Message m) pure
    {
        // The answer `Agent` appends after a report_outcome is not a model reply.
        immutable echo = synthetic && !m.toolCalls.length;
        synthetic = false;
        if (echo) return;
        ++turns;
        ++modelTurns.require(modelName(model), 0);
        flushPending();
        // Earlier events see this step.
        Await[] still;
        foreach (ref a; awaits)
        {
            final switch (a.kind)
            {
                case Await.Kind.refusal:
                    ++refusals.require(reasonKey(refusals, a.reason), null).require(nextAction(m.toolCalls, a.tool), 0);
                    continue;
                case Await.Kind.recall:
                    // Acted on: the reply or a call uses the id or one of the
                    // note's distinctive strings (issue #613).
                    bool acted = usesNote(m.content, a.id, a.specifics);
                    foreach (ref c; m.toolCalls) if (usesNote(callText(c), a.id, a.specifics)) acted = true;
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
            tool(c.name, model, (ref t) { ++t.calls; });
            pending[c.id] = called(c);
        }
    }

    // Outcomes read from a call's arguments.
    private Pending called(const ref ToolCall c) pure
    {
        auto p = Pending(c.name, model);
        import std.uni : toLower;
        p.args = callText(c);
        switch (c.name)
        {
            case "bash":
                auto cmd = strArg(c, "command");
                p.background = cmd.length && backgrounds(cmd);
                break;
            case "timer_set":
                bump("timer_set", "set");
                auto d = delaySeconds(strArg(c, "after"));
                if (d >= 0) hist("timer_set.delay_s", d);
                else p.delayFromResult = true;
                break;
            case "timer_cancel", "timer_done": p.timerId = intArg(c, "id"); break;
            case "report_outcome": p.outcome = true; break;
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
            case "plan_update":
                import nano.plan : countUpdateStatuses;
                auto n = countUpdateStatuses(c.arguments);
                p.done = n.done;
                p.dropped = n.dropped;
                break;
            default: break;
        }
        // Secrets passed by name (the `secrets` argument of the coming tool).
        if (c.arguments.type == JSONType.object)
            if (auto s = "secrets" in c.arguments.objectNoRef)
                if (s.type == JSONType.array) p.secretsRequested = s.arrayNoRef.length;
        return p;
    }

    // A sub-agent's report (a tool result, or a background one's reminder):
    // its run ended at the time limit.
    private void subagentReport(string content) pure
    {
        // Batched deliveries carry several reports: count each timeout.
        import std.algorithm : count;
        auto n = content.count("[truncated: time limit");
        if (n) bump("agent", "timeouts", n);
    }

    /// A `subagent_usage` record: the tokens one finished child used.
    void subagentUsage(const JSONValue d) pure
    {
        if (d.type != JSONType.object) return;
        ulong n;
        foreach (k; ["input_tokens", "output_tokens"])
            if (auto v = k in d.objectNoRef)
            {
                if (v.type == JSONType.integer && v.integer > 0) n += v.integer;
                else if (v.type == JSONType.uinteger) n += v.uinteger;
            }
        hist("agent.tokens", n);
    }

    private void result(const ref Message m) pure
    {
        Pending p;
        bool known;
        string callId = m.toolCallId;
        if (auto q = callId in pending) { p = *q; known = true; pending.remove(callId); }
        // A result whose call is not in its turn (old logs, a resumed turn).
        else p = Pending(m.toolName.length ? m.toolName : "?", model);
        string name = p.name;
        immutable blocked = m.content.startsWith("Blocked by ");
        // A resume's synthetic repair for an unfinished call: it hung.
        import nano.agent : interruptedToolResult;
        if (m.content == interruptedToolResult)
        {
            tool(name, p.model, (ref t) { if (!known) ++t.calls; ++t.hung; });
            return;
        }
        tool(name, p.model, (ref t) {
            if (!known) ++t.calls;
            t.bytes.add(m.content.length);
            if (m.isError) ++t.errors;
            if (blocked) ++t.refusals;
        });
        if (blocked) awaits ~= Await(Await.Kind.refusal, name, refusalReason(m.content), null, 1);
        if (!m.isError && !blocked) ran(p, m.content);
        // Secrets used: the result names those its command really started
        // with. A log written before that field existed only has the call's
        // request, so count it there unless the call was refused or failed.
        if (m.secretsUsed.length) bump("secrets", "secrets_used", m.secretsUsed.length);
        else if (p.secretsRequested && !m.isError && !blocked) bump("secrets", "secrets_used", p.secretsRequested);
        bool legacyDeclared = !m.declaredSecretMasked;
        if (m.declaredSecretMasked) bump("secrets", "declared_secret_masked", m.declaredSecretMasked);
        foreach (i, r; m.redactions)
        {
            // An aggregated tag counts every copy it stands for (issue #502).
            bump("secrets", "masked", m.redactionCount(i));
            bump("secrets_by_kind", r, m.redactionCount(i));
            // Older logs: one hit per tag naming a declared secret's value
            // (provider and env values are known values too, not declared).
            import nano.named_secrets : declaredPrefix;
            if (legacyDeclared && r.startsWith("known_value/" ~ declaredPrefix)) bump("secrets", "declared_secret_masked", m.redactionCount(i));
        }
        // A memory recall reminder on this result (tagged, or by its text).
        if (m.reminders.canFind("memory_recall") || (!m.remindersTagged && !m.reminders.length
                && m.content.canFind("note from an earlier session")))
        {
            // One tag per recalled note; each is followed through on its own.
            import std.algorithm : count;
            auto tags = m.reminders.count("memory_recall");
            auto ids = recallIds(m.content, tags);
            bump("memory", "recalls", tags ? tags : ids.length ? ids.length : 1);
            foreach (id; ids)
            {
                // Strings the firing call already had prove nothing.
                string[] fresh;
                foreach (x; noteSpecifics(recallLine(m.content, id))) if (!p.args.canFind(x)) fresh ~= x;
                awaits ~= Await(Await.Kind.recall, null, null, id, followUpWindow, fresh);
            }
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
                subagentReport(m.content);
                break;
            case "web_search", "web_fetch":
                if (m.isError && m.content.canFind("refused")) bump("web", name ~ "_refused");
                break;
            default: break;
        }
    }

    // A call that ran (its result is neither an error nor a refusal).
    private void ran(const ref Pending call, string content) pure
    {
        switch (call.name)
        {
            case "bash": if (call.background) ++backgrounded; break;
            case "timer_set":
                foreach (id; timerIds(content, " set for")) { timersLive[id] = true; timersEverSet = true; }
                if (call.delayFromResult)
                {
                    auto d = resultDelay(content);
                    if (d >= 0) hist("timer_set.delay_s", d);
                }
                break;
            case "timer_cancel":
                bump("timer_set", "cancelled");
                if (call.timerId >= 0) { long id = call.timerId; timersLive.remove(id); }
                break;
            case "timer_done":
                bump("timer_set", "done");
                if (call.timerId >= 0) { long id = call.timerId; timersLive.remove(id); }
                break;
            case "report_outcome": synthetic = true; break;
            case "plan_add":
                // The first plan, or a fresh one after a finished plan (not a goal edit).
                if (!planMade || (content.canFind("started a new plan") || content.canFind("Started a new plan"))) bump("plan", "plans_created");
                planMade = true;
                break;
            case "plan_update":
                planUpdated = true;
                if (call.done > 0) bump("plan", "items_done", call.done);
                if (call.dropped > 0) bump("plan", "items_dropped", call.dropped);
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
            if (a.kind == Await.Kind.refusal) ++refusals.require(reasonKey(refusals, a.reason), null).require("session_ended", 0);
        awaits = null;
        // Each timer once: fired, marked done or cancelled; the rest were never handled.
        if (timersFired) bump("timer_set", "fired", timersFired);
        if (timersEverSet)
            bump("timer_set", "never_handled", timersLive.length);
        timersLive = null;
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
        foreach (m, ref ts; t.modelTools) byModel.require(m).add(t.modelTurns.get(m, 0), ts);
        foreach (m, n; t.modelTurns)
            if (m !in t.modelTools) byModel.require(m).add(n, null);
        if (!t.modelTurns.length && !t.modelTools.length) byModel.require(modelName(t.model)).add(0, null);
        foreach (s, m; t.outcomes)
            foreach (k, n; m) outcomes.require(s, null).require(k, 0) += n;
        foreach (k, ref h; t.hists) hists.require(k).merge(h);
        foreach (r, m; t.refusals)
            foreach (k, n; m) refusals.require(reasonKey(refusals, r), null).require(k, 0) += n;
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
    // A fork's first `inherited` lines copy its source (forked_from.at):
    // they are the source's activity, counted there, not the fork's.
    ulong index, inherited;
    streamLogLinesUntil(path, (const(char)[] line) {
        immutable copied = index++ < inherited;
        auto type = recordType(line);
        // A replace record can be megabytes: its type is all we need.
        if (type == "replace") { t.compaction(); return true; }
        if (type != "message" && type != "session" && type != "settings" && type != "subagent_usage") return true;
        auto j = parseJSON(line);
        auto d = "data" in j;
        if (d is null) return true;
        if (type == "session")
        {
            t.header(*d);
            if (d.type == JSONType.object)
                if (auto ff = "forked_from" in d.objectNoRef)
                    if (ff.type == JSONType.object)
                        if (auto at = "at" in ff.objectNoRef)
                        {
                            if (at.type == JSONType.integer && at.integer > 0) inherited = at.integer;
                            else if (at.type == JSONType.uinteger) inherited = at.uinteger;
                        }
        }
        else if (type == "settings") t.settings(*d);
        else if (copied) return true; // inherited usage; the model switch above still applies
        else if (type == "subagent_usage") t.subagentUsage(*d);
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
    immutable cut = sinceInstant(since);
    foreach (d; dirs) collectInto(d, st, since.length > 0, cut);
    return st;
}

/// The instant `--since` names: a `YYYY-MM-DD` date is its local midnight,
/// anything else an RFC 3339 time. Throws on any other text.
long sinceInstant(string since)
{
    import std.datetime : Date, SysTime, LocalTime;
    if (!since.length) return long.min;
    if (since.length == 10) return SysTime(Date.fromISOExtString(since), LocalTime()).stdTime;
    return SysTime.fromISOExtString(since).stdTime;
}

// Whether a header stamp is before the cutoff, compared as instants (logs
// carry local offsets); a stamp that does not parse is kept.
private bool createdBefore(string created, long cut)
{
    import std.datetime : SysTime, DateTimeException;
    try return SysTime.fromISOExtString(created).stdTime < cut;
    catch (DateTimeException) return false; // unreadable stamp: keep the session, as one with none
}

unittest
{
    immutable cut = sinceInstant("2026-12-01T01:00:00+02:00");
    // 00:30Z is after 23:00Z the day before, though it sorts first as text.
    assert(!createdBefore("2026-12-01T00:30:00+00:00", cut));
    assert(createdBefore("2026-11-30T22:59:00+00:00", cut) && !createdBefore("garbage", cut));
    import std.exception : assertThrown;
    assertThrown(sinceInstant("2026-13-01"));
    assertThrown(sinceInstant("yesterday"));
}

private void collectInto(string dir, ref ToolStats st, bool filter, long cut)
{
    import nano.reminder_stats : walkLogs, WalkErrors;
    WalkErrors w;
    walkLogs(dir, (string path, size_t depth) {
        auto t = logTally(path, depth ? "subagent" : null);
        // A log with no stamp is kept.
        if (filter && t.created.length && createdBefore(t.created, cut)) { ++st.filtered; return; }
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

unittest // tool-specific outcomes: timers, plans, memories, history, agents, web, secrets, process
{
    auto fired = Message.user("Timer 1, set at 10:00, fired: x\nAct on it now");
    fired.timer = true;
    auto recall = res("6", "bash", "ok\n\n<system-reminder>📌 note from an earlier session: [mem-0123456789abcdef] x</system-reminder>");
    recall.reminders = ["memory_recall"];
    auto masked = res("9", "bash", "token=[masked]");
    masked.redactions = ["key_name/declared_secret", "known_value/declared:GH", "known_value/env:GH_TOKEN"];
    ToolStats st;
    st.addSession([
        calls(tc("1", "timer_set", `{"after":"10m"}`), tc("2", "timer_set", `{"after":"30s"}`),
            tc("3", "timer_set", `{"after":"1h"}`)),
        res("1", "timer_set", "Timer 1 set for 10:10 (in 10m)."), res("2", "timer_set", "Timer 2 set for 10:00 (in 30s)."),
        res("3", "timer_set", "Timer 3 set for 11:00 (in 1h)."),
        fired, calls(tc("4", "timer_cancel", `{"id":2}`)), res("4", "timer_cancel", "ok"),
        calls(tc("5", "plan_add", `{"goal":"g","items":["a"]}`)), res("5", "plan_add", "ok"),
        calls(tc("6", "bash", `{"command":"nohup srv &"}`)), recall,
        calls(tc("7", "memory_search", `{"pattern":"mem-0123456789abcdef"}`)), res("7", "memory_search", "[mem-0123456789abcdef] x"),
        calls(tc("8", "memory_search", `{"pattern":"y"}`)), res("8", "memory_search", "No memories match"),
        calls(tc("9", "bash", `{"command":"cat cfg"}`)), masked,
        calls(tc("10", "agent", `{"task":"t","background":true}`)), res("10", "agent", "started; limits 1000000 tokens"),
        calls(tc("11", "agent", `{"task":"t"}`)), res("11", "agent", "x\n\n[truncated: time limit (600s); the report above is partial]"),
        calls(tc("12", "web_fetch", `{"url":"http://10.0.0.1"}`)), res("12", "web_fetch", "refused 10.0.0.1: private address", true),
        calls(tc("13", "bash", `{"command":"gh pr list","secrets":["GH"]}`)), res("13", "bash", "ok"),
        calls(tc("14", "history_read", `{"id":3}`)), res("14", "history_read", "#3 x"),
        calls(tc("15", "read_file")), res("15", "read_file", "x"),
        // An old log's calls to the removed wait_for tool (issue #586) still load, with no outcomes.
        calls(tc("16", "wait_for")), res("16", "wait_for", "met after 1 check"),
    ]);
    SessionTally usage;
    usage.subagentUsage(parseJSON(`{"input_tokens":1000,"output_tokens":234}`));
    usage.end();
    st.addSession(usage);
    auto o = st.outcomes;
    assert(o["timer_set"]["set"] == 3 && o["timer_set"]["fired"] == 1 && o["timer_set"]["cancelled"] == 1);
    assert(o["timer_set"]["never_handled"] == 1 && st.hists["timer_set.delay_s"].count == 3);
    assert(o["plan"]["plans_created"] == 1 && o["plan"]["sessions_never_updated"] == 1);
    assert(o["memory"]["recalls"] == 1 && o["memory"]["recalls_acted_on"] == 1);
    assert(o["memory"]["searches"] == 2 && o["memory"]["search_hits"] == 1);
    assert(o["secrets"]["masked"] == 3 && o["secrets"]["declared_secret_masked"] == 1 && o["secrets"]["secrets_used"] == 1);
    assert(o["agent"]["background"] == 1 && o["agent"]["foreground"] == 1 && o["agent"]["timeouts"] == 1);
    assert(st.hists["agent.tokens"].quantile(1000) == 2047);
    assert(o["web"]["web_fetch_refused"] == 1 && "wait_for" !in o);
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

unittest // a Stop hook that blocks the finish: the next text reply is a real turn
{
    auto rej = Message.auto_("<system-reminder>not done</system-reminder>");
    rej.stopBlocked = true;
    ToolStats st;
    st.addSession([calls(tc("1", "report_outcome", `{"status":"completed","summary":"done"}`)),
        res("1", "report_outcome", "ok"), rej, Message.assistant("still working", null)]);
    assert(st.all.turns == 2);
}

unittest // review round 3: outcome status, the outcome echo, batched reports, several recalls
{
    enum blocked = "Blocked by nano-coder permissions: a here-doc. Ask…";
    ToolStats st;
    st.addSession([calls(tc("1", "bash")), res("1", "bash", blocked),
        calls(tc("2", "report_outcome", `{"status":"needs_input","summary":"which?"}`)), res("2", "report_outcome", "ok"),
        Message.assistant("which?", null)]);
    st.addSession([calls(tc("1", "bash")), res("1", "bash", blocked),
        calls(tc("2", "report_outcome", `{"status":"completed","summary":"done"}`)), res("2", "report_outcome", "ok"),
        Message.assistant("done", null)]);
    st.addSession([calls(tc("1", "bash")), res("1", "bash", blocked),
        calls(tc("2", "report_outcome", `{"status":"blocked","summary":"no"}`)), res("2", "report_outcome", "ok")]);
    auto r = st.refusals["a here-doc"];
    assert(r["asked"] == 1 && r["stopped"] == 1 && r["gave_up"] == 1);
    assert(st.all.turns == 6); // the echoed answers are not model replies
    ToolStats b;
    auto rec = res("1", "agent_wait", "sub-1: [truncated: time limit 10s]\n\nsub-2: [truncated: time limit 10s]"
        ~ "\n\n📌 note from an earlier session (verify): [mem-0123456789abcdef] a"
        ~ "\n📌 note from an earlier session (verify): [mem-fedcba9876543210] b");
    rec.reminders = ["memory_recall", "memory_recall"];
    b.addSession([calls(tc("1", "agent_wait")), rec, Message.assistant("per mem-fedcba9876543210", null)]);
    assert(b.outcomes["agent"]["timeouts"] == 2 && b.outcomes["memory"]["recalls"] == 2);
    assert(b.outcomes["memory"]["recalls_acted_on"] == 1);
}

unittest // settled timers leave the live map: many set/fire cycles keep it small
{
    SessionTally t;
    foreach (i; 1 .. 200)
    {
        import std.conv : to;
        auto id = i.to!string;
        auto c = calls(tc(id, "timer_set", `{"after":"1m"}`));
        t.add(c);
        auto r = res(id, "timer_set", "Timer " ~ id ~ " set for 9:01 (in 1m).");
        t.add(r);
        auto f = Message.user("Timer " ~ id ~ ", set at 9:00, fired: x");
        f.timer = true;
        t.add(f);
        assert(t.timersLive.length == 0);
    }
    t.end();
    assert(t.outcomes["timer_set"]["fired"] == 199 && t.outcomes["timer_set"]["never_handled"] == 0);
}

unittest // a fork's inherited records are not counted again
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, write;
    import std.path : buildPath;
    auto dir = buildPath(tempDir, "nano-d-tool-stats-fork");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    enum call = `{"type":"message","data":{"role":"assistant","content":"","tool_calls":[{"id":"1","name":"read_file","arguments":{}}]}}` ~ "\n";
    enum result = `{"type":"message","data":{"role":"tool","tool_call_id":"1","name":"read_file","content":"x"}}` ~ "\n";
    write(buildPath(dir, "f.jsonl"), `{"type":"session","data":{"id":"f","model":"p/m","forked_from":{"id":"s","at":3}}}` ~ "\n"
        ~ call ~ result ~ call ~ result);
    auto t = logTally(buildPath(dir, "f.jsonl"));
    assert(t.turns == 1 && t.tools["read_file"].calls == 1);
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

unittest // timers counted once from their transitions; nudges and reports are not firings
{
    auto nudge = Message.user("You have 1 pending timer: Timer 2 due in 5m");
    nudge.timer = true;
    auto both = Message.user("Timer 1, set at 9:00, fired: a\nTimer 2, set at 9:00, fired: b\nAct on it now");
    both.timer = true;
    auto report = Message.user("background agent sub-1 finished: x\n\n[truncated: token limit (10 tokens); partial]");
    report.timer = true;
    ToolStats st;
    st.addSession([
        calls(tc("1", "timer_set", `{"after":"1h30m"}`), tc("2", "timer_set", `{"after":"1.5h"}`),
            tc("3", "timer_set", `{"after":"5m"}`), tc("4", "timer_set", `{"after":"soon"}`)),
        res("1", "timer_set", "Timer 1 set for 10:30 (in 1h30m)."), res("2", "timer_set", "Timer 2 set for 10:30 (in 1h30m)."),
        res("3", "timer_set", "Timer 3 set for 9:05 (in 5m)."), res("4", "timer_set", "can't read the delay soon", true),
        nudge, both, report,
        calls(tc("5", "timer_cancel", `{"id":1}`)), res("5", "timer_cancel", "Timer 1 cancelled."),
    ]);
    auto t = st.outcomes["timer_set"];
    assert(t["fired"] == 2 && t["cancelled"] == 1 && t["never_handled"] == 1, imported!"std.conv".to!string(t));
    assert(st.hists["timer_set.delay_s"].count == 3);
    assert("agent" !in st.outcomes); // a token-limit truncation is not a timeout
}

unittest // outcomes count only calls that ran: refused launches, failed plan updates
{
    enum blocked = "Blocked by nano-coder permissions: a background job. Ask…";
    ToolStats st;
    st.addSession([calls(tc("1", "bash", `{"command":"nohup srv &"}`)), res("1", "bash", blocked, true),
        calls(tc("2", "plan_add", `{"goal":"g","items":["a"]}`)), res("2", "plan_add", "ok"),
        calls(tc("3", "plan_add", `{"goal":"g2"}`)), res("3", "plan_add", "set the goal"),
        calls(tc("4", "plan_update", `{"id":9,"status":"done"}`)), res("4", "plan_update", "no item 9", true),
        calls(tc("5", "plan_add", `{"items":["b"]}`)), res("5", "plan_add", "Started a new plan (the previous one, 1 items, is finished).\n- [ ] 1 b"),
    ]);
    assert("process" !in st.outcomes);
    auto p = st.outcomes["plan"];
    assert(p["plans_created"] == 2 && "items_done" !in p && p["sessions_never_updated"] == 1);
}

unittest // calls are counted under the model that made them
{
    SessionTally t;
    t.header(parseJSON(`{"model":"xai/grok-4","origin":"interactive"}`));
    auto a = calls(tc("1", "bash"));
    t.add(a);
    auto r = res("1", "bash", "x");
    t.add(r);
    t.settings(parseJSON(`{"model":"github-copilot/claude-opus-4"}`));
    t.end();
    ToolStats st;
    st.addSession(t);
    assert(st.byModel["grok-4"].tools["bash"].calls == 1 && st.byModel["grok-4"].turns == 1);
    assert("claude-opus-4" !in st.byModel);
}

unittest // review round 4: idle timer firings, absolute-time timers, resumed repairs
{
    import nano.agent : interruptedToolResult;
    ToolStats st;
    st.addSession([calls(tc("1", "timer_set", `{"at":"14:30","note":"n"}`)),
        res("1", "timer_set", "Timer 1 set for 14:30 (in 1h05m). When it fires…"),
        Message.auto_("Timer 1, set at 13:25, fired: n"),
        calls(tc("2", "glob")), res("2", "glob", interruptedToolResult, true)]);
    assert(st.outcomes["timer_set"]["fired"] == 1 && st.outcomes["timer_set"].get("never_handled", 0) == 0);
    assert(st.hists["timer_set.delay_s"].count == 1);
    assert(st.all.tools["glob"].hung == 1 && st.all.tools["glob"].errors == 0);
}

unittest // secrets: counted from the result's metadata; older logs fall back to the call and tags
{
    // New log: the result names what its command started with, and how many
    // declared copies were masked (aggregated in one tag).
    auto agg = res("1", "bash", "x");
    agg.secretsUsed = ["gw"];
    agg.declaredSecretMasked = 1000;
    agg.redactions = ["known_value/declared:gw", "known_value/provider:openai"];
    // A refused call that asked for a secret: not a use.
    auto refused = res("2", "bash", "Blocked by policy: no");
    // An old log: no metadata, a provider tag is not a declared hit.
    auto old = res("3", "bash", "y");
    old.redactions = ["known_value/provider:openai", "known_value/declared:gw"];
    ToolStats st;
    st.addSession([
        calls(tc("1", "bash", `{"command":"a","secrets":["gw"]}`)), agg,
        calls(tc("2", "bash", `{"command":"b","secrets":["gw","x"]}`)), refused,
        calls(tc("3", "bash", `{"command":"c","secrets":["gw"]}`)), old,
    ]);
    auto o = st.outcomes;
    assert(o["secrets"]["secrets_used"] == 2, format("%s", o["secrets"]));
    assert(o["secrets"]["declared_secret_masked"] == 1001, format("%s", o["secrets"]));
}

unittest // failure classification: errors, refusals and interrupted calls are kept apart
{
    import nano.agent : interruptedToolResult;
    ToolStats st;
    st.addSession([
        // A plain error: an error, not a refusal.
        calls(tc("1", "bash", `{"command":"false"}`)), res("1", "bash", "exit 1", true),
        // A refusal not flagged as an error: a refusal only.
        calls(tc("2", "bash", `{"command":"x"}`)), res("2", "bash", "Blocked by the sandbox: no"),
        // "Blocked by" past the start of the text is ordinary output.
        calls(tc("3", "bash", `{"command":"y"}`)), res("3", "bash", "log: Blocked by upstream"),
        // A resume's repair of an unfinished call: hung, neither error nor refusal.
        calls(tc("4", "bash", `{"command":"z"}`)), res("4", "bash", interruptedToolResult, true),
    ]);
    auto b = st.all.tools["bash"];
    assert(b.calls == 4 && b.errors == 1 && b.refusals == 1 && b.hung == 1, format("%s", b));
    assert(st.refusals.length == 1 && "Blocked by the sandbox" in st.refusals, format("%s", st.refusals));
}

unittest // live-session accounting: a session whose process exited mid-call
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, write;
    import std.path : buildPath;
    import nano.agent : interruptedToolResult;
    auto dir = buildPath(tempDir, "nano-d-tool-stats-exited");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    enum header = `{"type":"session","data":{"id":"s","model":"p/m","origin":"interactive","created_at":"2026-12-01T00:00:00Z"}}` ~ "\n";
    enum call = `{"type":"message","data":{"role":"assistant","content":"","tool_calls":[{"id":"1","name":"bash","arguments":{"command":"sleep 9"}}]}}` ~ "\n";
    // The process died while the call ran: no result, and a torn last record.
    write(buildPath(dir, "s.jsonl"), header ~ call ~ `{"type":"message","data":{"role":"tool","tool_c`);
    auto st = collect([dir]);
    auto b = st.all.tools["bash"];
    assert(st.unreadable == 0 && st.all.sessions == 1 && st.byAudience["interactive"].sessions == 1);
    assert(b.calls == 1 && b.hung == 1 && b.errors == 0, format("%s", b));
    // Resumed later: the repair closes the same call, which is still one hung call.
    write(buildPath(dir, "s.jsonl"), header ~ call
        ~ `{"type":"message","data":{"role":"tool","tool_call_id":"1","name":"bash","is_error":true,"content":`
        ~ JSONValue(interruptedToolResult).toString ~ `}}` ~ "\n"
        ~ `{"type":"message","data":{"role":"user","content":"again"}}` ~ "\n");
    st = collect([dir]);
    b = st.all.tools["bash"];
    assert(st.all.sessions == 1 && b.calls == 1 && b.hung == 1 && b.errors == 0, format("%s", b));
}

unittest // fork origins: a fork of a fork counts only its own records and keeps the origin
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, append;
    import std.path : buildPath;
    import nano.session : forkSession;
    auto dir = buildPath(tempDir, "nano-d-tool-stats-fork2");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    string step(string id)
    {
        return `{"type":"message","data":{"role":"assistant","content":"","tool_calls":[{"id":"` ~ id
            ~ `","name":"read_file","arguments":{}}]}}` ~ "\n"
            ~ `{"type":"message","data":{"role":"tool","tool_call_id":"` ~ id ~ `","name":"read_file","content":"x"}}` ~ "\n";
    }
    auto src = buildPath(dir, "src.jsonl");
    append(src, `{"type":"session","data":{"id":"src","model":"p/m","origin":"interactive","created_at":"2026-12-01T00:00:00Z"}}` ~ "\n" ~ step("a"));
    auto f1 = buildPath(dir, forkSession(src, dir, 0, "f1") ~ ".jsonl");
    append(f1, step("b"));
    auto f2 = buildPath(dir, forkSession(f1, dir, 0, "f2") ~ ".jsonl");
    append(f2, step("c") ~ step("d"));
    foreach (p, want; [src: 1, f1: 1, f2: 2])
    {
        auto t = logTally(p);
        assert(t.tools["read_file"].calls == want && t.turns == want, format("%s: %s", p, t.tools));
        assert(t.origin == "interactive", p);
    }
    auto st = collect([dir]);
    assert(st.all.sessions == 3 && st.all.tools["read_file"].calls == 4 && st.all.turns == 4);
}

unittest // timer outcomes: one still pending when the session ends, one fired only in a fork
{
    auto fire = Message.user("Timer 1, set at 9:00, fired: x");
    fire.timer = true;
    ToolStats st;
    // Set and never handled before the session ended.
    st.addSession([calls(tc("1", "timer_set", `{"after":"1h"}`)), res("1", "timer_set", "Timer 1 set for 10:00 (in 1h).")]);
    assert(st.outcomes["timer_set"]["never_handled"] == 1 && "fired" !in st.outcomes["timer_set"]);
    // A firing whose timer this session never set (it was set before a fork,
    // or the firing landed after its session ended): not counted.
    st.addSession([fire]);
    assert("fired" !in st.outcomes["timer_set"] && st.outcomes["timer_set"]["never_handled"] == 1);
    // A tally fed after it ended starts afresh: the ended timer is not live.
    SessionTally t;
    auto c = calls(tc("1", "timer_set", `{"after":"1h"}`));
    t.add(c);
    auto r = res("1", "timer_set", "Timer 1 set for 10:00 (in 1h).");
    t.add(r);
    t.end();
    t.add(fire);
    assert(t.timersLive.length == 0 && t.timersFired == 0);
}

unittest // a log with a record over the byte cap is unreadable; the other logs still count
{
    import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists, write;
    import std.path : buildPath;
    import std.array : replicate;
    import nano.session : maxRecordBytes;
    auto dir = buildPath(tempDir, "nano-d-tool-stats-oversized");
    if (dir.exists) rmdirRecurse(dir);
    mkdirRecurse(dir);
    scope (exit) rmdirRecurse(dir);
    enum header = `{"type":"session","data":{"id":"s","model":"p/m"}}` ~ "\n";
    enum call = `{"type":"message","data":{"role":"assistant","content":"","tool_calls":[{"id":"1","name":"read_file","arguments":{}}]}}` ~ "\n";
    write(buildPath(dir, "big.jsonl"), header ~ call ~ `{"type":"message","data":{"role":"tool","tool_call_id":"1","name":"read_file","content":"`
        ~ "y".replicate(maxRecordBytes) ~ `"}}` ~ "\n");
    write(buildPath(dir, "ok.jsonl"), header ~ call ~ `{"type":"message","data":{"role":"tool","tool_call_id":"1","name":"read_file","content":"x"}}` ~ "\n");
    auto st = collect([dir]);
    assert(st.unreadable == 1 && st.lastError.canFind("too large"), st.lastError);
    assert(st.all.sessions == 1 && st.all.tools["read_file"].calls == 1 && st.all.tools["read_file"].hung == 0);
}

unittest // issue #502: an aggregated provider or env tag counts every copy it stands for
{
    auto r = res("1", "bash", "x");
    r.redactions = ["known_value/env:GH_TOKEN", "key_name/token"];
    r.redactionCounts = [1000, 1];
    auto legacy = res("2", "bash", "y"); // no counts: one copy per tag
    legacy.redactions = ["known_value/env:GH_TOKEN"];
    ToolStats st;
    st.addSession([calls(tc("1", "bash", `{"command":"a"}`)), r, calls(tc("2", "bash", `{"command":"b"}`)), legacy]);
    auto o = st.outcomes;
    assert(o["secrets"]["masked"] == 1002, format("%s", o["secrets"]));
    assert(o["secrets_by_kind"]["known_value/env:GH_TOKEN"] == 1001, format("%s", o["secrets_by_kind"]));
    assert(o["secrets_by_kind"]["key_name/token"] == 1);
}
