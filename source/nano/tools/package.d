/// Tool registry, shared argument helpers and output truncation.
module nano.tools;

@safe:

import std.math : trunc;

import std.conv : to;
import nano.clock : stdTimeNow;

import nano.safeio : ownText;

import std.json;
import std.format : format;
import std.algorithm : sort;
import nano.llm : ToolDefinition;
import nano.secretmask : MaskOptions;

/// A tool failure the model should see as an error result.
class ToolError : Exception
{
    this(string msg) pure { super(msg); }
}

/// Decodes bytes as UTF-8, replacing each invalid sequence with U+FFFD
/// (like Rust's `String::from_utf8_lossy`), so tool output is never lost
/// to an encoding error.
string lossyUtf8(const(ubyte)[] data) @safe pure
{
    import nano.safeio : lossyText;
    return lossyText(data);
}

unittest
{
    ubyte[] bad = [0x61, 0xff, 0x62, 0xe2, 0x82, 0xac];
    assert(lossyUtf8(bad) == "a\uFFFDb€");
}

alias ToolHandler = string delegate(JSONValue args);

/// What a worker thread hands back for one concurrent call. Sendable: plain
/// strings and immutable bytes only.
struct JobResult
{
    /// The result text, or the error message the model sees.
    string text;
    bool error;
    /// Failed with an unexpected exception: `text` is its message, which the
    /// agent prefixes with the tool name (as for a sequential call).
    bool crashed;
    /// Tool-specific facts for `Concurrency.settle` (e.g. a read's digest).
    immutable(ubyte)[] receipt;
}

/// A read-only call packaged for a worker thread (issue #222): a
/// context-free function and sendable inputs, so `nano.safeio.spawn` can
/// run it. It must not touch the agent's (or any thread-local) state; it
/// reads the filesystem and its own inputs only.
struct Job
{
    JobResult function(string argsJson, immutable(string)[] context) @safe run;
    /// The call's arguments, as JSON text (a `JSONValue` isn't sendable).
    string argsJson;
    /// Whatever else the tool needs, resolved on the agent's thread.
    immutable(string)[] context;
}

/// Run a job's function, turning its exceptions into the error text the
/// agent's sequential path produces for the same failure.
JobResult runJob(Job j)
{
    try return j.run(j.argsJson, j.context);
    catch (ToolError e) return JobResult(e.msg, true);
    catch (Exception e) return JobResult(e.msg, true, true);
}

/// How a tool may run alongside the other calls of one reply (issue #222).
/// The default (not read-only) makes each call a barrier that runs alone.
struct Concurrency
{
    /// Read-only by construction and never prompts: a run of consecutive
    /// read-only calls executes concurrently.
    bool readOnly;
    /// Packages a call for a worker thread; runs on the agent's thread.
    /// Without it a read-only call runs on the agent's thread while the
    /// workers run (cheap, in-memory tools).
    Job delegate(JSONValue args) @safe offload;
    /// Applies a worker's result to the tool's own state, on the agent's
    /// thread, in call order (e.g. read_file records what was read).
    void delegate(const ref JobResult) @safe settle;
}

class ToolRegistry
{
    private ToolDefinition[string] defs;
    private ToolHandler[string] handlers;
    private Object[string] richHandlers;

    private static final class RichHandler(T)
    {
        T handler;
        this(T h) pure { handler = h; }
    }
    private Concurrency[string] modes;

    void register(ToolDefinition def, ToolHandler handler, Concurrency mode = Concurrency.init) pure
    {
        defs[def.name] = def;
        handlers[def.name] = handler;
        if (mode.readOnly) modes[def.name] = mode;
        else modes.remove(def.name);
    }

    /// Register an additional, richer-shaped handler for `name` (e.g.
    /// apply_patch's PatchHandler), retrievable via `handlerAs`. It is kept
    /// in its own map, so the plain ToolHandler used by `execute` is never
    /// replaced or reinterpreted.
    void registerHandler(T)(string name, T handler) pure
    {
        richHandlers[name] = new RichHandler!T(handler);
    }

    /// The richer handler registered for `name` with exactly the shape `T`,
    /// or null when none was (a type-checked downcast, never a reinterpret).
    T handlerAs(T)(string name)
    {
        auto h = name in richHandlers;
        if (h is null) return null;
        auto boxed = cast(RichHandler!T) *h;
        return boxed is null ? null : boxed.handler;
    }

    bool has(string name) pure const { return (name in defs) !is null; }

    /// Whether calls to `name` may run concurrently with other read-only calls.
    bool readOnly(string name) pure const { return (name in modes) !is null; }

    /// The tool's concurrency (the default for a sequential tool).
    Concurrency concurrency(string name) pure
    {
        auto m = name in modes;
        return m is null ? Concurrency.init : *m;
    }

    /// Sorted by name so requests are stable across turns (prompt caching).
    ToolDefinition[] definitions() pure
    {
        auto all = defs.values;
        all.sort!((a, b) => a.name < b.name);
        return all;
    }

    string execute(string name, JSONValue args)
    {
        auto h = name in handlers;
        if (h is null) throw new ToolError(format("Tool '%s' not found", name));
        return (*h)(args);
    }
}

unittest
{
    alias Rich = string delegate(JSONValue, int) @safe;
    auto r = new ToolRegistry;
    r.register(ToolDefinition("t", "d", JSONValue.init), (JSONValue a) => "plain");
    assert(r.handlerAs!Rich("t") is null);
    r.registerHandler!Rich("t", delegate(JSONValue a, int n) @safe => "rich");
    assert(r.execute("t", JSONValue.init) == "plain"); // execute keeps the plain shape
    assert(r.handlerAs!Rich("t")(JSONValue.init, 1) == "rich");
    assert(r.handlerAs!(string delegate(JSONValue, string))("t") is null); // wrong shape
}

// ---------------------------------------------------------------------------
// Argument helpers
// ---------------------------------------------------------------------------

string requireString(JSONValue args, string name, string tool) pure
{
    auto v = name in args;
    if (v is null) throw new ToolError(format(`%s: missing required argument "%s"`, tool, name));
    if (v.type == JSONType.null_) throw new ToolError(format(`%s: argument "%s" is null; provide a string value`, tool, name));
    if (v.type != JSONType.string)
        throw new ToolError(format(`%s: argument "%s" must be a string, got %s`, tool, name, jsonTypeName(*v)));
    return v.str;
}

/// "a number", "an array", ...: what a wrongly typed argument was.
string jsonTypeName(const JSONValue v) pure nothrow
{
    final switch (v.type)
    {
        case JSONType.null_: return "null";
        case JSONType.true_, JSONType.false_: return "a boolean";
        case JSONType.integer, JSONType.uinteger, JSONType.float_: return "a number";
        case JSONType.string: return "a string";
        case JSONType.array: return "an array";
        case JSONType.object: return "an object";
    }
}

string optString(JSONValue args, string name, string def = null) pure
{
    auto v = name in args;
    if (v is null || v.type == JSONType.null_) return def;
    if (v.type != JSONType.string) throw new ToolError(format(`argument "%s" must be a string`, name));
    return v.str;
}

long optInt(JSONValue args, string name, long def) pure
{
    auto v = name in args;
    if (v is null || v.type == JSONType.null_) return def;
    if (v.type == JSONType.integer) return v.integer;
    if (v.type == JSONType.uinteger) return v.uinteger.to!long;
    // An integral float converts only below 2^63: `long.max` rounds to 2^63
    // as a double, so Phobos's `value > T.max` check misses
    // 9223372036854775808.0 and the cast would be out of range instead of
    // reporting invalid input. (Below -2^63 the cast itself throws, so only
    // the upper boundary needs the explicit gate.)
    if (v.type == JSONType.float_ && v.floating == trunc(v.floating) && v.floating < 0x1p63)
        return v.floating.to!long;
    if (v.type == JSONType.string)
    {
        import std.conv : to;
        try return v.str.to!long;
        catch (Exception) {} // not numeric: reported as a tool error just below
    }
    throw new ToolError(format(`argument "%s" must be an integer`, name));
}

bool optBool(JSONValue args, string name, bool def) pure
{
    auto v = name in args;
    if (v is null || v.type == JSONType.null_) return def;
    if (v.type == JSONType.true_) return true;
    if (v.type == JSONType.false_) return false;
    if (v.type == JSONType.string && (v.str == "true" || v.str == "false")) return v.str == "true";
    throw new ToolError(format(`argument "%s" must be a boolean`, name));
}

// ---------------------------------------------------------------------------
// Output truncation
// ---------------------------------------------------------------------------

enum size_t defaultMaxOutput = 40_000;
enum size_t maxOutputLimit = 1_000_000;

/// Keep the head and tail of `text` within `limit` characters. When cut, the
/// full text is saved and its path noted, so nothing is lost.
string truncateOutput(string text, size_t limit, string label)
{
    if (text.length <= limit) return text;
    // Walk code points in place without allocating a 4x UTF-32 copy.
    auto headTarget = limit * 2 / 3;
    auto tailTarget = limit - headTarget;
    size_t count;
    size_t headByte;
    bool headFound;
    for (size_t i = 0; i < text.length;)
    {
        if (!headFound && count == headTarget)
        {
            headByte = i;
            headFound = true;
        }
        ubyte b = text[i];
        size_t step = (b & 0x80) == 0 ? 1
            : (b & 0xE0) == 0xC0 ? 2
            : (b & 0xF0) == 0xE0 ? 3
            : (b & 0xF8) == 0xF0 ? 4 : 1;
        i += step <= text.length - i ? step : text.length - i;
        count++;
    }
    if (count <= limit) return text;
    size_t tailByte = text.length;
    size_t tailCount;
    while (tailByte > 0 && tailCount < tailTarget)
    {
        tailByte--;
        if ((text[tailByte] & 0xC0) != 0x80) tailCount++;
    }
    auto spill = spillFile(text, label);
    auto head = lineHead(text[0 .. headByte], headByte < text.length && text[headByte] == '\n');
    auto tail = dropOrphanIndent(lineTail(text[tailByte .. $], tailByte > 0 && text[tailByte - 1] == '\n'));
    return format("%s\n\n[... %s characters omitted (sha256:%s); full output saved to %s ...]\n\n%s",
            head, count - codePoints(head) - codePoints(tail), contentDigest(text), spill, tail);
}

/// The number of UTF-8 code points in `s` (lead bytes), so an omitted count
/// matches what the head/tail cuts really dropped.
size_t codePoints(scope const(char)[] s) pure nothrow @nogc
{
    size_t n;
    foreach (ch; s) if ((ch & 0xC0) != 0x80) ++n;
    return n;
}

unittest
{
    assert(codePoints("aé") == 2);
    import std.array : replicate;
    auto t = truncateOutput("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\nbb\n" ~ "c".replicate(40) ~ "\nd\n" ~ "e".replicate(30), 64, "omit-test");
    import std.regex : matchFirst;
    auto m = t.matchFirst(`\[\.\.\. (\d+) characters omitted`);
    assert(!m.empty, t);
    import std.conv : to;
    import std.string : indexOf;
    auto kept = codePoints(t[0 .. t.indexOf("\n\n[...")]) + codePoints(t[t.indexOf("...]\n\n") + 6 .. $]);
    assert(kept + m[1].to!size_t == 30 + 1 + 3 + 40 + 1 + 2 + 30, t);
}

/// `head` cut back to its last line break when one lies in its second half,
/// so a cut never splits a line (and a secret on it) into a fragment the
/// secret masker can't recognise (issue #463). Without one (minified
/// output), it is cut back to the last separator (`,`, `;`, `{`, `[` or
/// whitespace) in that half; with neither, the incomplete fragment is
/// dropped, since it may be the start of a credential without its key.
///
/// `endsLine`: the byte after `head` in the full text is a line break, so
/// `head` already ends on a whole line and is kept as it is.
const(char)[] lineHead(return scope const(char)[] head, bool endsLine = false) pure nothrow @nogc
{
    if (endsLine) return head;
    foreach_reverse (i; head.length / 2 .. head.length)
        if (head[i] == '\n') return head[0 .. i + 1];
    // No line break in the second half: every candidate shares one line.
    // One forward pass tracks the quote state (linear, not a rescan per
    // separator), keeping the last separator outside a string.
    const half = head.length / 2;
    size_t best = size_t.max;
    bool odd, escaped;
    // A single quote leaves the quoting unknown (a shell or YAML literal, or
    // an apostrophe): no separator on this line is a safe cut, so drop it.
    foreach (ch; head[lineStart(head, half) .. $])
        if (ch == '\'') return head[0 .. 0];
    foreach (i; lineStart(head, half) .. head.length)
    {
        if (i >= half && !odd && isCutSeparator(head[i])) best = i;
        if (escaped) escaped = false;
        else if (head[i] == '\\') escaped = true;
        else if (head[i] == '"') odd = !odd;
    }
    return best == size_t.max ? head[0 .. 0] : head[0 .. best + 1];
}

/// `tail` starting after its first line break when one lies in its first
/// half, else after its first separator there, else empty; the
/// counterpart of `lineHead`.
///
/// `startsLine`: the byte before `tail` in the full text is a line break.
const(char)[] lineTail(return scope const(char)[] tail, bool startsLine = false) pure nothrow @nogc
{
    if (startsLine) return tail;
    foreach (i; 0 .. tail.length / 2)
        if (tail[i] == '\n') return tail[i + 1 .. $];
    // No line break in the first half: every candidate's line ends at the
    // same place. A separator is outside a string when the quotes after it
    // on that line are even: the line's total parity against the parity so
    // far, two linear passes rather than a rescan per separator.
    const half = tail.length / 2;
    const end = lineEnd(tail, half);
    // A single quote leaves the quoting unknown: drop the fragment.
    foreach (ch; tail[0 .. end])
        if (ch == '\'') return tail[$ .. $];
    bool total = inString(tail[0 .. end]), odd, escaped, quoteSeen;
    foreach (i; 0 .. half)
    {
        if (escaped) escaped = false;
        else if (tail[i] == '\\') escaped = true;
        else if (tail[i] == '"') { odd = !odd; quoteSeen = true; }
        // Not after whitespace: a tail cut mid-line may sit inside a
        // multi-word value (`PASSWORD=correct horse battery staple`)
        // whose key was cut off.
        // Only after a quote: with none before it, the parity says nothing
        // and the separator may sit inside an unquoted value
        // (`DB_PASSWORD=ab,cd`) whose key was cut off.
        if (quoteSeen && isCutSeparator(tail[i]) && !isWhite(tail[i]) && total == odd) return tail[i + 1 .. $];
    }
    return tail[$ .. $];
}

/// `tail` without its leading indented lines (optionally behind a diff
/// `+`/`-`): their parent line was cut off, so they may be the body of a
/// YAML block scalar (`password: |`) whose key the masker never sees, and
/// would reach the model unmasked (issue #463). The full output is in the
/// spill file.
const(char)[] dropOrphanIndent(return scope const(char)[] tail) pure nothrow @nogc
{
    size_t i;
    while (i < tail.length)
    {
        size_t j = i;
        if (j < tail.length && (tail[j] == '+' || tail[j] == '-')) ++j;
        // A blank line may sit between orphaned block lines: skip it too,
        // and so is a diff's blank `+`/`-` line (issue #476).
        size_t k = j;
        while (k < tail.length && (tail[k] == ' ' || tail[k] == '\t' || tail[k] == '\r')) ++k;
        const blank = k >= tail.length || tail[k] == '\n';
        if (!blank && (j >= tail.length || (tail[j] != ' ' && tail[j] != '\t'))) break;
        while (i < tail.length && tail[i] != '\n') ++i;
        if (i < tail.length) ++i;
    }
    tail = tail[i .. $];
    return dropOrphanBody(tail);
}

private bool startsWith(const(char)[] s, const(char)[] p) pure nothrow @nogc
{
    return s.length >= p.length && s[0 .. p.length] == p;
}

private bool endsWith(const(char)[] s, const(char)[] p) pure nothrow @nogc
{
    return s.length >= p.length && s[$ - p.length .. $] == p;
}

private bool isBlank(char c) pure nothrow @nogc { return c == ' ' || c == '\t' || c == '\r'; }

/// `line` without a `12\t` line number, a diff marker and surrounding blanks.
private const(char)[] stripLine(return scope const(char)[] line) pure nothrow @nogc
{
    auto t = line;
    while (t.length && isBlank(t[0])) t = t[1 .. $];
    while (t.length && isBlank(t[$ - 1])) t = t[0 .. $ - 1];
    size_t k;
    while (k < t.length && t[k] >= '0' && t[k] <= '9') ++k;
    if (k && k < t.length && t[k] == '\t') t = t[k + 1 .. $];
    t = stripGrepPrefix(t);
    // A diff marker, but not PEM armor's own first hyphen: a removed
    // armor line has six (`------END …`), raw armor five.
    if (t.length && (t[0] == '+' || t[0] == '-') && (!startsWith(t, "-----") || startsWith(t, "------")))
        t = t[1 .. $];
    while (t.length && isBlank(t[0])) t = t[1 .. $];
    return t;
}

/// `t` without a grep `path:line:` / `path:line-` (or `line:`) decoration:
/// `grep -Hn . key.pem` output would otherwise hide PEM armor and base64
/// body lines from the orphan-body check (issue #476). Base64 and armor
/// never hold a `:`, so a real body line is never cut.
private const(char)[] stripGrepPrefix(return scope const(char)[] t) pure nothrow @nogc
{
    static size_t lineNo(const(char)[] s, size_t at) pure nothrow @nogc
    {
        size_t k = at;
        while (k < s.length && s[k] >= '0' && s[k] <= '9') ++k;
        return k > at && k < s.length && (s[k] == ':' || s[k] == '-') ? k + 1 : 0;
    }
    // `path:20:…` / `path-20-…`, else `20:…` (grep -n). A path may
    // hold spaces and its own `-2026-` segments, so the last separator
    // pair wins: base64 and armor never hold a `:` or a digit run between
    // two `-`, so it is grep's own.
    size_t cut;
    foreach (c; 0 .. t.length)
        if (t[c] == ':' || t[c] == '-')
            if (auto e = lineNo(t, c + 1))
                if (t[e - 1] == t[c]) cut = e;
    if (!cut) cut = lineNo(t, 0);
    return t[cut .. $];
}

/// Whether every line of `s` is blank or base64, as a PEM key body is.
private bool pemBody(const(char)[] s) pure nothrow @nogc
{
    static bool hasHeader(const(char)[] l) pure nothrow @nogc
    {
        foreach (h; ["Proc-Type:", "DEK-Info:"])
            foreach (p; 0 .. l.length)
                if (startsWith(l[p .. $], h)) return true;
        return false;
    }
    size_t i;
    while (i < s.length)
    {
        size_t e = i;
        while (e < s.length && s[e] != '\n') ++e;
        auto l = stripLine(s[i .. e]);
        // An encrypted key's RFC 1421 headers precede its base64 data.
        // Checked on the raw line too: `AES-128-CBC` looks like a grep
        // `-128-` context prefix.
        if (hasHeader(l) || hasHeader(s[i .. e])) { i = e + 1; continue; }
        foreach (ch; l)
            if (!(ch >= 'A' && ch <= 'Z') && !(ch >= 'a' && ch <= 'z') && !(ch >= '0' && ch <= '9')
                    && ch != '+' && ch != '/' && ch != '=') return false;
        i = e + 1;
    }
    return true;
}

/// Whether `line` opens a multi-line string: a key, bare or quoted, then
/// `=` and the delimiter `d`.
private bool opensMultiline(const(char)[] line, const(char)[] d) pure nothrow @nogc
{
    auto t = stripLine(line);
    size_t k;
    if (t.length && (t[0] == '"' || t[0] == '\''))
    {
        const q = t[0];
        k = 1;
        while (k < t.length && t[k] != q) ++k;
        if (k >= t.length || k == 1) return false;
        ++k;
    }
    else
    {
        while (k < t.length && ((t[k] >= 'A' && t[k] <= 'Z') || (t[k] >= 'a' && t[k] <= 'z')
                || (t[k] >= '0' && t[k] <= '9') || t[k] == '_' || t[k] == '-' || t[k] == '.')) ++k;
        if (!k) return false;
    }
    while (k < t.length && isBlank(t[k])) ++k;
    if (k >= t.length || t[k] != '=') return false;
    ++k;
    while (k < t.length && isBlank(t[k])) ++k;
    return startsWith(t[k .. $], d);
}

/// `tail` without a leading TOML multi-line string body or PEM private key
/// body whose opening line (`api_key = """`, `-----BEGIN … PRIVATE KEY-----`)
/// was cut off: unindented, `dropOrphanIndent` keeps it, and the masker
/// can't tell its lines are a secret value (issue #476). Everything up to
/// and including the closing line (`"""`, `-----END … PRIVATE KEY-----`) is
/// dropped when no line before it opens one. The full output is in the
/// spill file.
const(char)[] dropOrphanBody(return scope const(char)[] tail) pure nothrow @nogc
{
    // Whether an unescaped `d` starts at `p`: `\"""` in a basic string is
    // content. The match is checked first so a backslash run is only
    // walked at a delimiter, keeping the scan linear.
    static bool delimAt(const(char)[] s, size_t p, const(char)[] d) pure nothrow @nogc
    {
        if (p + d.length > s.length || s[p .. p + d.length] != d) return false;
        if (d[0] != '"') return true;
        size_t bs;
        while (bs < p && s[p - bs - 1] == '\\') ++bs;
        return bs % 2 == 0;
    }
    static size_t count(const(char)[] s, const(char)[] d) pure nothrow @nogc
    {
        size_t n;
        for (size_t i = 0; i + d.length <= s.length;)
            if (delimAt(s, i, d)) { ++n; i += d.length; } else ++i;
        return n;
    }
    size_t i;
    bool prevEndsColon;
    // Each delimiter is tracked on its own: `'''text` inside an orphaned
    // `"""` body is content, so ruling out one kind must not stop the
    // search for the other's closer.
    bool[2] dead;
    while (i < tail.length)
    {
        size_t skipTo;
        size_t e = i;
        while (e < tail.length && tail[e] != '\n') ++e;
        auto line = tail[i .. e];
        const next = e < tail.length ? e + 1 : e;
        // A standalone PEM END armor line after only base64 body lines
        // closes an orphaned key body; a BEGIN line means the block is
        // whole and the masker sees it.
        auto armor = stripLine(line);
        if (startsWith(armor, "-----BEGIN ")) return tail;
        if (startsWith(armor, "-----END ") && endsWith(armor, "PRIVATE KEY-----"))
            return pemBody(tail[0 .. i]) ? tail[next .. $] : tail;
        // One triple quote on a line opens or closes a multi-line string;
        // an opener (`key = """`, `"api_key" = """`) means nothing before
        // it was orphaned.
        // A `#` comment after the first unescaped delimiter may hold more
        // of them.
        // Only a line ending in the delimiter closes (`more"""`, `"""`):
        // `"""Docstring` opens, and a delimiter after a `def f():` line is
        // a Python docstring, not an orphaned TOML closer.
        static immutable string[2] delims = [`"""`, "'''"];
        foreach (k, d; delims)
        {
            if (dead[k]) continue;
            auto code = line;
            foreach (p; 0 .. line.length)
                if (delimAt(line, p, d))
                {
                    foreach (h; p + d.length .. line.length)
                        if (line[h] == '#') { code = line[0 .. h]; break; }
                    break;
                }
            if (count(code, d) % 2 == 1)
            {
                // An opener on the first line means the block is whole:
                // keep it all, so the other quote kind inside it can't
                // drop its header. A later opener may itself be content
                // of an orphaned body of the other kind (`notes = '''`
                // inside a cut `api_key = """` value), so only this kind
                // stops searching.
                if (opensMultiline(code, d))
                {
                    if (!i) return tail;
                    // A later block that closes is whole: everything after
                    // its opener, on the opener line too, up to the first
                    // delimiter of its kind is content (a `#` in it is no
                    // comment), so skip past it (`api_key = """` holding
                    // `first'''`) and keep scanning both kinds after it.
                    size_t op;
                    foreach (p; 0 .. code.length) if (delimAt(code, p, d)) op = p;
                    size_t close = size_t.max;
                    for (size_t j = i + op + d.length; j + d.length <= tail.length; ++j)
                        if (delimAt(tail, j, d)) { close = j; break; }
                    if (close == size_t.max)
                    {
                        // Unclosed: it may be content of an orphaned body
                        // of the other kind, so only this kind stops.
                        dead[k] = true;
                        continue;
                    }
                    size_t f = close;
                    while (f < tail.length && tail[f] != '\n') ++f;
                    skipTo = f < tail.length ? f + 1 : f;
                    break;
                }
                if (!endsWith(stripLine(code), d) || prevEndsColon)
                {
                    dead[k] = true;
                    continue;
                }
                return tail[next .. $];
            }
        }
        if (dead[0] && dead[1]) return tail;
        if (skipTo) { prevEndsColon = false; i = skipTo; continue; }
        {
            const sl = stripLine(line);
            // Only a Python block header (`def f():`, `class C:`) opens a
            // docstring; any other line ending in `:` may be secret text.
            if (sl.length) prevEndsColon = sl[$ - 1] == ':'
                && (startsWith(sl, "def ") || startsWith(sl, "class ")
                    || startsWith(sl, "async def "));
        }
        i = next;
    }
    return tail;
}

unittest // a tail never starts inside an unindented TOML or PEM body
{
    assert(dropOrphanBody("q8Zr2LmNpXwV7tY1\nmore\"\"\"\nhost = 1\n") == "host = 1\n");
    assert(dropOrphanBody("q8Zr2LmNpXwV7tY1\n'''\nhost = 1\n") == "host = 1\n");
    // An escaped delimiter is content; the real closer ends the body.
    assert(dropOrphanBody("q8Zr\n\\\"\"\"\nsecretAfterXy7pQ9\n\"\"\"\nhost = 1\n") == "host = 1\n");
    // A secret tail ending in `:` is not a Python header.
    // An escaped delimiter before a `#` doesn't start the comment.
    assert(dropOrphanBody("q8Zr2LmNpXwV7tY1\\\"\"\"#tail\"\"\"\nhost = 1\n") == "host = 1\n");
    // `'''` inside an orphaned `"""` body doesn't hide its closer.
    assert(dropOrphanBody("q8Zr2LmNpXwV7tY1\n'''embedded text\nmore\"\"\"\nhost = 1\n") == "host = 1\n");
    // A long backslash run is scanned in linear time.
    {
        auto bs = new char[200_000];
        bs[] = '\\';
        assert(dropOrphanBody(bs.idup ~ "\n") == bs.idup ~ "\n");
    }
    assert(dropOrphanBody("q8Zr2LmNpXwV7tY1:\n\"\"\"\nhost = 1\n") == "host = 1\n");
    assert(dropOrphanBody("MIIEvQIBADAN\nBgkqhkiG9w0B\n-----END PRIVATE KEY-----\nok\n") == "ok\n");
    assert(dropOrphanBody("-----END RSA PRIVATE KEY-----\n") == "");
    // grep `path:line:` / `path-line-` / `line:` decorations are stripped.
    assert(dropOrphanBody("key.pem:20:MIIEvQIBADAN\nkey.pem:21:-----END PRIVATE KEY-----\nok\n") == "ok\n");
    assert(dropOrphanBody("key.pem-20-MIIEvQIBADAN\nkey.pem-21------END PRIVATE KEY-----\nok\n") == "ok\n");
    // Numeric segments and spaces in the path don't hide the line number.
    assert(dropOrphanBody("key-2026-prod.pem:20:MIIEvQIBADAN\nkey-2026-prod.pem:21:-----END PRIVATE KEY-----\nok\n") == "ok\n");
    assert(dropOrphanBody("2026-key.pem:20:MIIEvQIBADAN\n2026-key.pem:21:-----END PRIVATE KEY-----\nok\n") == "ok\n");
    assert(dropOrphanBody("keys/private key.pem:20:MIIEvQIBADAN\nkeys/private key.pem:21:-----END PRIVATE KEY-----\nok\n") == "ok\n");
    // An opener of the other kind inside an orphaned body is content.
    assert(dropOrphanBody("q8Zr2LmNpXwV7tY1\nnotes = '''\nmore\n\"\"\"\nhost = 1\n") == "host = 1\n");
    assert(dropOrphanBody("20:MIIEvQIBADAN\n21:-----END PRIVATE KEY-----\nok\n") == "ok\n");
    // A whole block's other quote kind doesn't drop its header.
    assert(dropOrphanBody("api_key = \"\"\"\nfirst'''\nq8Zr2LmNpXwV7tY1\n\"\"\"\n")
        == "api_key = \"\"\"\nfirst'''\nq8Zr2LmNpXwV7tY1\n\"\"\"\n");
    // A whole later block's other quote kind isn't an orphan closer.
    assert(dropOrphanBody("host = 0\napi_key = \"\"\"\nfirst'''\nq8Zr2LmNpXwV7tY1\n\"\"\"\n")
        == "host = 0\napi_key = \"\"\"\nfirst'''\nq8Zr2LmNpXwV7tY1\n\"\"\"\n");
    // A complete later block doesn't stop later openers of its kind; a
    // `#` after the closer and text on the opener line are handled.
    foreach (t; ["host = 0\nnotes = \"\"\"\nx\n\"\"\"\napi_key = \"\"\"\nfirst'''\nq8Zr2LmNpXwV7tY1\n\"\"\"\n",
            "host = 0\napi_key = \"\"\"\nfirst'''\nq8Zr2LmNpXwV7tY1\n\"\"\" # end of \"\"\" string\n",
            "host = 0\napi_key = \"\"\"first'''\nq8Zr2LmNpXwV7tY1\n\"\"\"\n"])
        assert(dropOrphanBody(t) == t, t);
    assert(dropOrphanBody("q8Zr2LmNpXwV7tY1\nnotes = '''\nx\n'''\nmore\"\"\"\nhost = 1\n") == "host = 1\n");
    // Whole blocks and ordinary text are kept.
    assert(dropOrphanBody("a\nkey = \"\"\"\nx\n\"\"\"\n") == "a\nkey = \"\"\"\nx\n\"\"\"\n");
    assert(dropOrphanBody("x = \"\"\"one\"\"\"\ny\n") == "x = \"\"\"one\"\"\"\ny\n");
    assert(dropOrphanBody("-----BEGIN PRIVATE KEY-----\nA\n-----END PRIVATE KEY-----\n")
        == "-----BEGIN PRIVATE KEY-----\nA\n-----END PRIVATE KEY-----\n");
    assert(dropOrphanBody("host: x\nport: 1\n") == "host: x\nport: 1\n");
    // A quoted key opens; an orphaned closer behind `=` text closes.
    assert(dropOrphanBody("\"api_key\" = \"\"\"\nx\n\"\"\"\n") == "\"api_key\" = \"\"\"\nx\n\"\"\"\n");
    assert(dropOrphanBody("q8Zr2LmNpXwV7tY1==\"\"\"\nhost = 1\n") == "host = 1\n");
    // An END marker in ordinary text, or after non-key text, stays.
    assert(dropOrphanBody("error: parse failed\nfooter: -----END OPENSSH PRIVATE KEY-----\nnext\n")
        == "error: parse failed\nfooter: -----END OPENSSH PRIVATE KEY-----\nnext\n");
    assert(dropOrphanBody("error: parse failed\n-----END PRIVATE KEY-----\nnext\n")
        == "error: parse failed\n-----END PRIVATE KEY-----\nnext\n");
}

unittest // a diff's blank marker lines don't end the orphan-indent drop
{
    assert(dropOrphanBody("-MIIEvQIBADAN\n-BgkqhkiG9w0B\n------END PRIVATE KEY-----\nok\n") == "ok\n");
    assert(dropOrphanBody("Proc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,AB12\n\nMIIEvQIBADAN\n-----END RSA PRIVATE KEY-----\nok\n")
        == "ok\n");
    assert(dropOrphanBody("q8Zr2LmNpXwV7tY1\n\"\"\" # end of \"\"\" string\nhost = 1\n") == "host = 1\n");
    assert(dropOrphanBody("def f():\n    \"\"\"Docstring\n    \"\"\"\n    return 1\n")
        == "def f():\n    \"\"\"Docstring\n    \"\"\"\n    return 1\n");
    assert(dropOrphanBody("def f():\n    \"\"\"\n    Doc\n    \"\"\"\n") == "def f():\n    \"\"\"\n    Doc\n    \"\"\"\n");
    assert(dropOrphanIndent("+  q8Zr2LmNpXwV7tY1\n+\n+  more2LmNpXwV7\n-\n+host: x\n") == "+host: x\n");
    assert(dropOrphanIndent("+ \n  q8Zr2LmNpXwV7tY1\nok\n") == "ok\n");
    assert(dropOrphanIndent("+x\n") == "+x\n");
}

unittest // a tail never starts inside an indented block
{
    assert(dropOrphanIndent("  q8Zr2LmNpXwV7tY1\n+  more\nhost: x\n") == "host: x\n");
    assert(dropOrphanIndent("host: x\n  y\n") == "host: x\n  y\n");
    assert(dropOrphanIndent("  a\n  b") == "");
    assert(dropOrphanIndent("-- x\n") == "-- x\n");
    assert(dropOrphanIndent("\n  q8Zr2LmNpXwV7tY1\n\n  more\nhost: x\n") == "host: x\n");
    assert(dropOrphanIndent("\r\nhost: x\n") == "host: x\n");
}

/// Whether a separator next to `s` (the rest of its line on one side) lies
/// inside a double-quoted string: `s` holds an odd number of unescaped
/// quotes. A separator inside a value (`"pw":"ab,cd"`) is no safe cut: it
/// would keep part of the value without its key (issue #463).
private bool inString(const(char)[] s) pure nothrow @nogc
{
    bool odd;
    for (size_t i = 0; i < s.length; ++i)
    {
        if (s[i] == '\\') { ++i; continue; }
        if (s[i] == '"') odd = !odd;
    }
    return odd;
}

/// The start of the line holding `s[i]`.
private size_t lineStart(const(char)[] s, size_t i) pure nothrow @nogc
{
    while (i > 0 && s[i - 1] != '\n') --i;
    return i;
}

/// The end of the line holding `s[i]` (its line break or `s.length`).
private size_t lineEnd(const(char)[] s, size_t i) pure nothrow @nogc
{
    while (i < s.length && s[i] != '\n') ++i;
    return i;
}

private bool isWhite(char c) pure nothrow @nogc { return c == ' ' || c == '\t' || c == '\r'; }

private bool isCutSeparator(char c) pure nothrow @nogc
{
    return c == ',' || c == ';' || c == '{' || c == '[' || c == ' ' || c == '\t' || c == '\r';
}

unittest // a cut lands on line boundaries, never inside a line
{
    assert(lineHead("aaaaaaaa\nTOK") == "aaaaaaaa\n");
    assert(lineHead("ab\ncdefghijkl") == ""); // no break or separator late enough: dropped
    assert(lineHead("ab\ncdefg,hijkl") == "ab\ncdefg,");
    // Single-quoted literals: no cut inside `'q8Z, rest'`.
    assert(lineHead("ab\nPW='q8Zr, 2LmNpXwV7'") == "");
    assert(lineTail("PW='q8Zr, 2LmNpXwV7tY1'\n") == "");
    assert(lineTail("KEN123\nzzzzzzzzzz") == "zzzzzzzzzz");
    assert(lineTail("abcdefghij\nz") == ""); // no break early enough: dropped
    assert(lineTail("orrect horse battery staple") == ""); // a value's words, keyless
    assert(lineTail("100000\n", true) == "100000\n" && lineHead("ééé", true) == "ééé"); // already whole lines
    // Minified JSON cut inside a value: the keyless fragment never survives.
    assert(lineTail(`:"q8Zr2LmNpXwV7tY1"}`) == "");
    assert(lineTail(`3","token":"q8Zr2LmNpXwV7tY1"}`) == `"token":"q8Zr2LmNpXwV7tY1"}`);
    assert(lineHead(`{"a":"bcdefghijklmno","token":"q8Zr2L`) == `{"a":"bcdefghijklmno",`);
    // A separator inside a quoted value is no cut point.
    assert(lineTail(`ore,q8Zr2LmNpXwV7tY1"}`) == "");
    // An unquoted .env value cut mid-way: a comma or semicolon in it is no boundary.
    assert(lineTail("ab,q8Zr2LmNpXwV7tY1xyz\n") == "");
    assert(lineTail("ab;q8Zr2LmNpXwV7tY1xyz") == "");
    assert(lineHead(`{"aaaaaaaaaaaaaaaaaaaaaaaa":"b","password":"randomBefore,q8Zr`) == `{"aaaaaaaaaaaaaaaaaaaaaaaa":"b",`);
}

/// Stream-truncate a file on disk (raw bytes, lossy UTF-8 decoded on the fly)
/// to `limit` characters without loading the whole file into memory. When the
/// file exceeds `limit` characters, its UTF-8-sanitized full text is streamed
/// to a spill file and the head/tail marker is returned. Also sets `denied` if
/// `checkDenied` is true and any denial phrase appears in the output.
string truncateFile(string path, size_t limit, string label, out bool denied, bool checkDenied = false)
{
    import std.file : getSize;
    import std.stdio : File;
    import std.digest.sha : SHA256, toHexString;
    import std.ascii : LetterCase;
    import std.array : Appender;
    import std.string : representation;
    import nano.safeio : asChars;
    import nano.sandbox : looksDenied;
    import nano.arith : saturatingSub;

    denied = false;
    auto rawSize = getSize(path);
    if (rawSize == 0) return null;
    // Fast path for small files: at most `limit` bytes can never exceed `limit`
    // UTF-8 code points (even if every byte is invalid -> 1 U+FFFD each).
    if (rawSize <= limit)
    {
        // Cap at the sampled size: a background child may still be appending.
        auto buf = new ubyte[rawSize];
        auto text = lossyUtf8(File(path, "rb").rawRead(buf));
        if (checkDenied) denied = looksDenied(text);
        return text;
    }

    auto headTarget = limit * 2 / 3;
    auto tailTarget = limit - headTarget;
    // The rolling tail keeps one character more than it shows, so the byte
    // before the shown tail tells whether it starts on a whole line.
    const tailKeep = tailTarget + 1;

    // Stream the file in 64 KiB chunks, lossy-decoding UTF-8 across chunk
    // boundaries, hashing the decoded UTF-8, capturing head + rolling tail,
    // and writing the sanitized full output to a spill file once we know it
    // exceeds `limit` characters.
    // Allocated only when spilling actually starts: a file over `limit` bytes
    // may still fit `limit` characters and then needs no spill directory.
    string spillPath;
    File spillF;
    bool spilling;
    scope (failure)
    {
        if (spilling)
        {
            import std.file : exists, remove;
            spillF.close();
            if (spillPath.length && spillPath.exists) remove(spillPath);
        }
    }

    Appender!(char[]) headBuf;
    // Whether the byte after the head is a line break (the head then ends
    // on a whole line), and whether that byte is still to come.
    bool headEndsLine, headNextPending;
    // Rolling double-buffer of decoded UTF-8 bytes for the tail. Reused via
    // `.clear()` so streaming a multi-MB file does zero per-chunk heap copies.
    Appender!(char[]) smallBuf; // holds decoded text while totalChars <= limit
    Appender!(char[]) tailPrev;
    Appender!(char[]) tailCur;
    size_t tailCurChars;
    size_t headChars;
    size_t totalChars;
    SHA256 sha;
    sha.start();

    // Small overlap for sandbox denial phrase matching across chunk boundaries
    // (longest phrase in looksDenied is 23 bytes).
    enum size_t deniedOverlap = 32;
    char[deniedOverlap * 2] deniedJoin; // carry + piece prefix, fixed: no per-chunk GC copy
    size_t deniedCarryLen;

    static const(char)[] lastNChars(const(char)[] s, size_t n) pure nothrow @nogc
    {
        size_t pos = s.length;
        size_t seen;
        while (pos > 0 && seen < n)
        {
            pos--;
            if ((s[pos] & 0xC0) != 0x80) seen++;
        }
        return s[pos .. $];
    }

    auto startSpilling = () {
        if (spilling) return;
        spillPath = nextSpillPath(label);
        spillF = File(spillPath, "wb");
        spilling = true;
        if (smallBuf.data.length) spillF.rawWrite(smallBuf.data);
        // Seed rolling tail from what we already decoded.
        if (tailTarget > 0)
        {
            auto seed = totalChars > tailKeep ? lastNChars(smallBuf.data, tailKeep) : smallBuf.data;
            tailCur.put(seed);
            tailCurChars = totalChars > tailKeep ? tailKeep : totalChars;
        }
        smallBuf.clear();
    };

    auto pushDecoded = (const(char)[] piece, size_t nChars) {
        if (!piece.length) return;
        sha.put(piece.representation);
        if (checkDenied && !denied)
        {
            // Scan the piece in place, plus a fixed-size join of the carried
            // tail and the piece's head for phrases straddling the boundary.
            auto pre = piece.length > deniedOverlap ? piece[0 .. deniedOverlap] : piece;
            deniedJoin[deniedCarryLen .. deniedCarryLen + pre.length] = pre[];
            auto joined = deniedJoin[0 .. deniedCarryLen + pre.length];
            if (looksDenied(piece) || looksDenied(joined)) denied = true;
            else
            {
                const(char)[] keep = piece.length >= deniedOverlap
                    ? piece[$ - deniedOverlap .. $]
                    : joined[saturatingSub(joined.length, deniedOverlap) .. $];
                char[deniedOverlap] tmp;
                tmp[0 .. keep.length] = keep[];
                deniedJoin[0 .. keep.length] = tmp[0 .. keep.length];
                deniedCarryLen = keep.length;
            }
        }
        if (headNextPending && piece.length)
        {
            headEndsLine = piece[0] == '\n';
            headNextPending = false;
        }
        if (headChars < headTarget)
        {
            auto need = headTarget - headChars;
            if (nChars <= need)
            {
                headBuf.put(piece);
                headChars += nChars;
                headNextPending = headChars == headTarget;
            }
            else
            {
                size_t cut;
                size_t taken;
                while (cut < piece.length && taken < need)
                {
                    ubyte b = piece[cut];
                    size_t step = (b & 0x80) == 0 ? 1
                        : (b & 0xE0) == 0xC0 ? 2
                        : (b & 0xF0) == 0xE0 ? 3
                        : (b & 0xF8) == 0xF0 ? 4 : 1;
                    cut += step <= piece.length - cut ? step : piece.length - cut;
                    taken++;
                }
                headBuf.put(piece[0 .. cut]);
                headChars += taken;
                headEndsLine = cut < piece.length && piece[cut] == '\n';
            }
        }
        totalChars += nChars;
        if (!spilling)
        {
            smallBuf.put(piece);
            if (totalChars > limit) startSpilling();
        }
        else
        {
            spillF.rawWrite(piece);
            if (tailTarget > 0)
            {
                if (nChars >= tailKeep)
                {
                    // This chunk alone has enough trailing characters: keep
                    // only its last `tailKeep` chars and drop older tail.
                    tailPrev.clear();
                    tailCur.clear();
                    tailCur.put(lastNChars(piece, tailKeep));
                    tailCurChars = tailKeep;
                }
                else
                {
                    tailCur.put(piece);
                    tailCurChars += nChars;
                    if (tailCurChars >= tailKeep)
                    {
                        import std.algorithm.mutation : swap;
                        swap(tailPrev, tailCur);
                        tailCur.clear();
                        tailCurChars = 0;
                    }
                }
            }
        }
    };

    auto src = File(path, "rb");
    ubyte[64 * 1024] chunkBuf;
    ubyte[4] carry;
    size_t carryLen;
    Appender!(char[]) decoded;

    // Read only the `rawSize` bytes sampled above: background children left by
    // the command may keep appending, and a live EOF could then never come.
    ulong remaining = rawSize;
    for (;;)
    {
        if (remaining == 0) break;
        auto want = remaining < chunkBuf.length ? remaining : chunkBuf.length;
        auto got = src.rawRead(chunkBuf[0 .. want]);
        if (!got.length) break;
        remaining -= got.length;

        // Decode `carry[0 .. carryLen]` + `got`, leaving an incomplete
        // trailing multi-byte UTF-8 sequence (at most 3 bytes) in `carry` for
        // the next chunk.
        decoded.clear();
        size_t chars;

        // Combine small carry with the start of `got` so boundary sequences
        // decode seamlessly.
        ubyte[64 * 1024 + 4] combined;
        const(ubyte)[] data;
        if (carryLen)
        {
            combined[0 .. carryLen] = carry[0 .. carryLen];
            combined[carryLen .. carryLen + got.length] = got[];
            data = combined[0 .. carryLen + got.length];
            carryLen = 0;
        }
        else data = got;

        size_t i;
        while (i < data.length)
        {
            auto b = data[i];
            if (b < 0x80)
            {
                // Fast ASCII run.
                size_t j = i + 1;
                while (j < data.length && data[j] < 0x80) j++;
                decoded.put(asChars(data[i .. j]));
                chars += j - i;
                i = j;
                continue;
            }
            size_t need = (b & 0xE0) == 0xC0 ? 2
                : (b & 0xF0) == 0xE0 ? 3
                : (b & 0xF8) == 0xF0 ? 4 : 0;
            if (need == 0)
            {
                decoded.put("\uFFFD");
                chars++;
                i++;
                continue;
            }
            if (data.length - i < need)
            {
                // Could be a valid sequence split across chunks; hold it.
                carryLen = data.length - i;
                carry[0 .. carryLen] = data[i .. $];
                break;
            }
            if (validUtf8Seq(data[i .. i + need]))
            {
                decoded.put(asChars(data[i .. i + need]));
                chars++;
                i += need;
            }
            else
            {
                decoded.put("\uFFFD");
                chars++;
                i++;
            }
        }
        pushDecoded(decoded.data, chars);
    }
    if (carryLen)
    {
        // Any bytes left in `carry` at EOF are an incomplete UTF-8 sequence:
        // lossyUtf8 replaces each invalid byte with U+FFFD.
        auto tail = lossyUtf8(carry[0 .. carryLen].dup);
        size_t chars;
        for (size_t i = 0; i < tail.length;)
        {
            ubyte b = tail[i];
            size_t step = (b & 0x80) == 0 ? 1
                : (b & 0xE0) == 0xC0 ? 2
                : (b & 0xF0) == 0xE0 ? 3
                : (b & 0xF8) == 0xF0 ? 4 : 1;
            i += step <= tail.length - i ? step : tail.length - i;
            chars++;
        }
        pushDecoded(tail, chars);
    }

    if (!spilling) return smallBuf.data.idup;

    spillF.close();
    recordSpill(spillPath);

    // Extract exact `tailTarget` trailing code points from `tailPrev ~ tailCur`.
    string tailStr;
    if (tailTarget > 0)
    {
        auto joined = tailPrev.data.length ? (tailPrev.data ~ tailCur.data) : tailCur.data;
        auto cut = lastNChars(joined, tailTarget);
        const before = joined.length - cut.length;
        // The rolling tail keeps one character more than `tailTarget`, so
        // the byte before the cut is in `joined` whenever anything was cut.
        const startsLine = before > 0 && joined[before - 1] == '\n';
        tailStr = dropOrphanIndent(lineTail(cut, startsLine)).idup;
    }
    auto headStr = lineHead(headBuf.data, headEndsLine);

    auto digest = toHexString!(LetterCase.lower)(sha.finish()[0 .. 8]).idup;
    return format("%s\n\n[... %s characters omitted (sha256:%s); full output saved to %s ...]\n\n%s",
            headStr, totalChars - codePoints(headStr) - codePoints(tailStr), digest, spillPath, tailStr);
}

private bool validUtf8Seq(const(ubyte)[] seq) pure nothrow @nogc
{
    if (seq.length == 2)
        return seq[0] >= 0xC2 && seq[0] <= 0xDF && (seq[1] & 0xC0) == 0x80;
    if (seq.length == 3)
    {
        auto b0 = seq[0], b1 = seq[1], b2 = seq[2];
        if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80) return false;
        if (b0 == 0xE0 && b1 < 0xA0) return false; // overlong
        if (b0 == 0xED && b1 >= 0xA0) return false; // UTF-16 surrogate
        return true;
    }
    if (seq.length == 4)
    {
        auto b0 = seq[0], b1 = seq[1], b2 = seq[2], b3 = seq[3];
        if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80) return false;
        if (b0 == 0xF0 && b1 < 0x90) return false; // overlong
        if (b0 == 0xF4 && b1 >= 0x90) return false; // > U+10FFFF
        if (b0 > 0xF4) return false;
        return true;
    }
    return false;
}

/// Keep the head and tail of `text` within `limit` UTF-8 bytes, marker
/// included, cutting only on code-point boundaries. Use it where the cap is
/// advertised in bytes (a listing of multi-byte titles must not exceed it).
/// When cut, the full text is spilled and its path noted. A `limit` smaller
/// than the marker itself yields the marker alone, which is then over `limit`:
/// the spill path must never be dropped.
string truncateOutputBytes(string text, size_t limit, string label)
{
    if (text.length <= limit) return text;
    auto spill = spillFile(text, label);
    auto digest = contentDigest(text);
    enum fmt = "\n\n[... %s bytes omitted (sha256:%s); full output saved to %s ...]\n\n";
    // Size the budget with text.length as the count: the real omitted count
    // is no larger, so its marker is no longer and the result still fits.
    import nano.arith : saturatingSub;
    auto budget = saturatingSub(limit, format(fmt, text.length, digest, spill).length);
    size_t head = budget * 2 / 3;
    while (head > 0 && (text[head] & 0xC0) == 0x80) head--;
    size_t tailStart = text.length - (budget - head);
    while (tailStart < text.length && (text[tailStart] & 0xC0) == 0x80) tailStart++;
    auto marker = format(fmt, tailStart - head, digest, spill);
    return text[0 .. head] ~ marker ~ text[tailStart .. $];
}

unittest
{
    import std.algorithm : canFind;
    import std.array : replicate;
    import std.file : remove;
    import std.regex : matchFirst;
    import std.utf : validate;
    auto text = "\U0001F600".replicate(30_000); // 120 KB of 4-byte characters
    auto t = truncateOutputBytes(text, 40_000, "test-bytes");
    assert(t.length <= 40_000, "the cap counts bytes");
    validate(t);
    auto m = t.matchFirst(`full output saved to (.*\.txt) \.\.\.\]`);
    assert(!m.empty);
    remove(m[1]);
    // The marker counts the bytes actually cut, not the whole text.
    import std.conv : to;
    auto mk = t.matchFirst(`\n\n\[\.\.\. (\d+) bytes omitted.*\.\.\.\]\n\n`);
    assert(!mk.empty && mk[1].to!size_t == text.length - (t.length - mk.hit.length), mk.hit);
    assert(truncateOutputBytes("short", 100, "x") == "short");
    // A limit below the marker's size keeps the marker (and spill path) alone.
    auto tiny = truncateOutputBytes("x".replicate(500), 10, "test-tiny");
    auto tm = tiny.matchFirst(`full output saved to (.*\.txt) \.\.\.\]`);
    assert(!tm.empty && tiny.canFind("[... 500 bytes omitted"), tiny);
    remove(tm[1]);
}

/// The first 16 hex digits of the text's SHA-256: the spill marker's
/// identity, which the repeat detector keys on instead of the per-call path.
string contentDigest(scope const(char)[] text) pure
{
    import std.digest.sha : sha256Of, toHexString;
    import std.ascii : LetterCase;
    auto d = sha256Of(text);
    return toHexString!(LetterCase.lower)(d[0 .. 8]).idup;
}

/// The spill files this thread wrote (the agent's: tools run on it). The
/// repeat detector rewrites only these markers' paths, so a look-alike
/// marker in ordinary output stays as it is (Rust's out-of-band spills).
private bool[string] spilled_;

/// Whether `path` is a spill file this thread wrote.
bool isSpill(string path) { return (path in spilled_) !is null; }

// rust: output.rs::is_utf8_safe_and_mentions_path
unittest
{
    import std.algorithm : canFind, startsWith, endsWith;
    import std.array : replicate;
    import std.file : remove;
    import std.regex : matchFirst;
    auto text = "é".replicate(10);
    auto t = truncateOutput(text, 3, "test");
    auto m = t.matchFirst(`full output saved to (.*\.txt) \.\.\.\]`);
    scope (exit) remove(m[1]);
    // One line with no separator: the keyless fragments are dropped.
    assert(t.startsWith("\n\n[...") && t.endsWith("...]\n\n"), "cut on character boundaries: " ~ t);
    assert(t.canFind("[... 10 characters omitted (sha256:" ~ contentDigest(text) ~ "); full output saved to "), t);
    assert(isSpill(m[1]) && !isSpill("/tmp/elsewhere.txt"));
}

/// Where cut outputs are saved: the session's `<id>.spill` directory when
/// the session is persisted, so the paths in the log stay valid on resume;
/// null for a per-process temporary directory. Per thread: the agent's.
private string spillDir_;

/// Set (or clear, with null) the directory cut outputs are saved in.
void setSpillDir(string dir) { spillDir_ = dir; }

/// The spill directory of the session logged at `logPath` (`<id>.spill`
/// beside `<id>.jsonl`, as Rust's `session::spill_dir_for`).
string spillDirFor(string logPath) pure
{
    import std.path : stripExtension;
    return logPath.stripExtension ~ ".spill";
}

private string nextSpillPath(string label)
{
    import std.file : mkdirRecurse, tempDir, exists;
    import std.path : buildPath;
    import std.process : thisProcessID;
    static size_t counter;
    auto dir = spillDir_.length ? spillDir_ : buildPath(tempDir, format("nano-coder-%s", thisProcessID));
    mkdirRecurse(dir);
    // Never overwrite: a recorded path must keep pointing at its output.
    auto stem = buildPath(dir, format("%s-%s-%s", label, stdTimeNow, ++counter));
    auto path = stem ~ ".txt";
    for (size_t n = 2; path.exists; n++) path = format("%s-%s.txt", stem, n);
    return path;
}

private void recordSpill(string path)
{
    if (spilled_.length > 10_000) spilled_ = null; // bounded: the oldest calls are long out of the repeat window
    spilled_[path] = true;
}

/// The largest spill file `maskSpillFiles` masks in memory; a bigger one is
/// deleted so no unmasked copy stays on disk.
enum size_t maxMaskedSpillBytes = 64 * 1024 * 1024;

/// Mask secrets in every spill file named by a `full output saved to`
/// marker in `result`. A tool that streams its output to a spill file
/// (bash) writes it before the agent's mask runs, so without this the full
/// unmasked output would stay on disk (issue #463). Only files this process
/// spilled are touched. Returns the values the masking learned
/// (`Masked.learned`), so a secret only in the omitted middle is masked
/// later when printed bare (issue #467).
string[] maskSpillFiles(string result, const ref MaskOptions o)
{
    string[] learned;
    import std.file : getSize, write;
    import std.stdio : File;
    import std.regex : matchAll, ctRegex;
    import nano.secretmask : maskSecrets;
    if (!o.enabled) return null;
    // `.+?` up to the marker's terminator: spill dirs may contain spaces
    // (macOS: ~/Library/Application Support/...).
    foreach (m; result.matchAll(ctRegex!`full output saved to (.+?) \.\.\.\]`))
    {
        auto path = m[1];
        if (!isSpill(path)) continue;
        // Fail soft: an I/O error must not escape into the agent turn.
        // On failure delete the file so no unmasked copy is left behind.
        import std.exception : collectException;
        import std.file : remove;
        if (collectException({
                // Bounded memory: a spill too big to mask in memory is
                // deleted rather than left unmasked (fail closed).
                const size = getSize(path);
                if (size > maxMaskedSpillBytes) { remove(path); return; }
                auto buf = new ubyte[size];
                auto masked = maskSecrets(lossyUtf8(File(path, "rb").rawRead(buf)), o);
                learned ~= masked.learned;
                if (masked.redactions.length) write(path, masked.text);
            }()) !is null)
            collectException(remove(path));
    }
    return learned;
}

unittest // a spill file written before masking is masked afterwards
{
    import std.file : readText, remove;
    import std.array : replicate;
    import std.regex : matchFirst;
    import std.string : indexOf;
    MaskOptions o;
    auto text = "x\n".replicate(100) ~ "password: q8Zr2LmNpXwV7tY1\n" ~ "y\n".replicate(100);
    auto t = truncateOutput(text, 50, "mask-spill-test");
    auto path = t.matchFirst(`full output saved to (\S+) \.\.\.\]`)[1];
    scope (exit) remove(path);
    assert(readText(path).indexOf("q8Zr2LmNpXwV7tY1") >= 0);
    import std.algorithm : canFind;
    assert(maskSpillFiles(t, o).canFind("q8Zr2LmNpXwV7tY1"), "the spill's values are returned to learn");
    assert(readText(path).indexOf("q8Zr2LmNpXwV7tY1") < 0);
    assert(readText(path).indexOf("[redacted") >= 0);
}

unittest // spill dirs with spaces (macOS Application Support) are masked too
{
    import std.file : readText, tempDir, exists, rmdirRecurse, mkdirRecurse;
    import std.array : replicate;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.string : indexOf;
    auto dir = buildPath(tempDir, format("nano spill dir %s", thisProcessID));
    mkdirRecurse(dir);
    scope (exit) { setSpillDir(null); if (dir.exists) rmdirRecurse(dir); }
    setSpillDir(dir);
    MaskOptions o;
    auto text = "x\n".replicate(100) ~ "password: q8Zr2LmNpXwV7tY1\n" ~ "y\n".replicate(100);
    auto t = truncateOutput(text, 50, "mask-spill-space");
    maskSpillFiles(t, o);
    import std.file : dirEntries, SpanMode;
    size_t n;
    foreach (e; dirEntries(dir, SpanMode.shallow)) { n++; assert(readText(e.name).indexOf("q8Zr2LmNpXwV7tY1") < 0); }
    assert(n == 1);
}

unittest // masking off leaves spill files alone; an oversized spill is deleted
{
    import std.file : readText, remove, exists, write;
    import std.array : replicate;
    import std.regex : matchFirst;
    import std.string : indexOf;
    auto text = "x\n".replicate(100) ~ "password: q8Zr2LmNpXwV7tY1\n" ~ "y\n".replicate(100);
    auto t = truncateOutput(text, 50, "mask-spill-off");
    auto path = t.matchFirst(`full output saved to (\S+) \.\.\.\]`)[1];
    scope (exit) if (path.exists) remove(path);
    MaskOptions off;
    off.enabled = false;
    maskSpillFiles(t, off);
    assert(readText(path).indexOf("q8Zr2LmNpXwV7tY1") >= 0);
    import std.stdio : File;
    { auto f = File(path, "r+b"); f.seek(maxMaskedSpillBytes); f.rawWrite("z"); }
    MaskOptions o;
    maskSpillFiles(t, o);
    assert(!path.exists);
}

unittest // a missing spill file does not throw
{
    MaskOptions o;
    recordSpill("/nonexistent-nano-spill/x.txt");
    maskSpillFiles("[full output saved to /nonexistent-nano-spill/x.txt ...]", o);
}

private string spillFile(string text, string label)
{
    import std.file : write;
    auto path = nextSpillPath(label);
    write(path, text);
    recordSpill(path);
    return path;
}

// Spills go to the session directory when one is set.
unittest
{
    import std.file : tempDir, rmdirRecurse, exists, readText;
    import std.path : buildPath, dirName;
    import std.process : thisProcessID;
    auto dir = buildPath(tempDir, format("nano-d-spill-test-%s", thisProcessID));
    scope (exit) { setSpillDir(null); if (dir.exists) rmdirRecurse(dir); }
    assert(spillDirFor("/s/sess-1.jsonl") == "/s/sess-1.spill");
    setSpillDir(dir);
    auto big = new char[300];
    big[] = 'y';
    auto t = truncateOutput(ownText(big), 100, "tool-c1-grep");
    import std.regex : matchFirst;
    auto m = t.matchFirst(`saved to (.*\.txt) \.\.\.\]`);
    assert(m && m[1].dirName == dir && readText(m[1]).length == 300);
}

// rust: output.rs::spills_long_output_to_a_file
// rust: output.rs::leaves_short_output_alone
// rust: output.rs::keeps_head_and_tail
unittest
{
    import std.array : replicate;
    import std.algorithm.searching : endsWith;
    auto t = truncateOutput("xxxxxxxxx\n".replicate(100), 100, "test");
    import std.string : indexOf;
    assert(t.indexOf("characters omitted") > 0 && t.indexOf("xxxxxxxxx\n") == 0 && t.endsWith("xxxxxxxxx\n"), t);
    // One line without separators: the cut fragments are dropped.
    auto big = new char[1000];
    big[] = 'x';
    assert(truncateOutput(ownText(big), 100, "test").indexOf("1000 characters omitted") > 0);
    assert(truncateOutput("short", 100, "test") == "short");
}

unittest
{
    auto args = parseJSON(`{"a":"x","n":"5","b":true}`);
    assert(optInt(args, "n", 0) == 5 && optBool(args, "b", false) && optString(args, "a") == "x");
    bool threw;
    try requireString(args, "missing", "t"); catch (ToolError) threw = true;
    assert(threw);
}

// Stream truncation of a large file matches `truncateOutput` byte-for-byte
// (head, tail, omitted count, sha256 digest, spill contents, and denial check)
// while keeping GC heap bounded well below the file size (issue #307).
unittest
{
    import core.memory : GC;
    import std.algorithm : canFind, startsWith, endsWith;
    import std.file : tempDir, write, remove, exists, readText;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.regex : matchFirst;
    import std.stdio : File;

    // 1. Equivalence on multi-byte + invalid UTF-8 crossing chunk boundaries,
    //    plus sandbox denial phrase straddling a 64 KiB boundary.
    {
        auto p = buildPath(tempDir, format("nano-d-trunc-eq-%s.bin", thisProcessID));
        scope (exit) if (p.exists) remove(p);
        ubyte[] raw;
        raw.length = 64 * 1024 - 1;
        raw[] = 'a';
        raw ~= [0xE2, 0x82, 0xAC]; // '€' split across 64 KiB chunk boundary
        raw ~= [0xFF, 0xFE];       // invalid bytes -> U+FFFD each
        raw ~= cast(const(ubyte)[]) "Operation not permitted";
        foreach (_; 0 .. 100) raw ~= cast(const(ubyte)[]) "\"héllo😀\","; // quoted, then separators: the tail is kept
        write(p, raw);

        auto expectedText = lossyUtf8(raw);
        auto expected = truncateOutput(expectedText, 50, "eq-ref");
        auto refPath = expected.matchFirst(`full output saved to (.*\.txt) \.\.\.\]`);
        scope (exit) if (refPath && refPath[1].exists) remove(refPath[1]);

        bool denied;
        auto got = truncateFile(p, 50, "eq-stream", denied, true);
        auto gotPath = got.matchFirst(`full output saved to (.*\.txt) \.\.\.\]`);
        scope (exit) if (gotPath && gotPath[1].exists) remove(gotPath[1]);

        assert(denied, "expected denial phrase to be detected while streaming");
        assert(gotPath && isSpill(gotPath[1]));
        assert(readText(gotPath[1]) == expectedText, "spill content mismatch");
        // Compare markers ignoring only the spill file path.
        assert(got.startsWith(expected[0 .. 33]), "head mismatch: " ~ got ~ " VS " ~ expected);
        assert(got.canFind("(sha256:" ~ contentDigest(expectedText) ~ ")"), "digest mismatch: " ~ got);
        assert(got.endsWith(expected[$ - 20 .. $]), "tail mismatch");
    }

    // 1b. Complete-result equivalence (spill paths normalised only): a denial
    //     phrase straddling a chunk boundary, and tails longer than one 64 KiB
    //     chunk so the rolling-tail buffers rotate, ending both exactly on a
    //     chunk boundary and with a partially filled current buffer.
    {
        import std.regex : replaceAll, regex;
        auto spillRe = regex(`full output saved to (.*\.txt) \.\.\.\]`);
        string norm(string s) { return s.replaceAll(spillRe, "full output saved to SPILL ...]"); }
        void check(const(ubyte)[] raw, size_t limit, bool wantDenied, string label)
        {
            auto p = buildPath(tempDir, format("nano-d-trunc-full-%s.bin", thisProcessID));
            scope (exit) if (p.exists) remove(p);
            write(p, raw);
            auto expected = truncateOutput(lossyUtf8(raw), limit, "full-ref");
            auto em = expected.matchFirst(spillRe);
            scope (exit) if (em && em[1].exists) remove(em[1]);
            bool denied;
            auto got = truncateFile(p, limit, "full-stream", denied, true);
            auto gm = got.matchFirst(spillRe);
            scope (exit) if (gm && gm[1].exists) remove(gm[1]);
            assert(norm(got) == norm(expected), label ~ ": output mismatch");
            assert(denied == wantDenied, label ~ ": denial mismatch");
        }
        enum chunk = 64 * 1024;
        enum phrase = "Operation not permitted";
        // Phrase split across the first chunk boundary.
        {
            ubyte[] raw;
            raw.length = chunk - 10;
            raw[] = 'a';
            raw ~= cast(const(ubyte)[]) phrase;
            raw ~= new ubyte[](chunk)[] = 'b';
            check(raw, 50, true, "denial across boundary");
        }
        // Without the phrase, no denial (guards against a fail-open matcher).
        {
            auto raw = new ubyte[](3 * chunk);
            raw[] = 'c';
            check(raw, 50, false, "no denial");
        }
        // Tail larger than a chunk; file ends on a chunk boundary and mid-chunk.
        foreach (extra; [0, 12_345])
        {
            auto raw = new ubyte[](8 * chunk + extra);
            foreach (i, ref b; raw) b = cast(ubyte)('a' + (i * 7 + i / 977) % 26);
            raw[5 * chunk + 3 .. 5 * chunk + 5] = [0xC3, 0xA9]; // multi-byte in tail
            check(raw, 3 * chunk, false, format("rotation extra=%s", extra));
            check(raw, 2 * chunk + 1, false, format("rotation odd extra=%s", extra));
        }
    }

    // 2. Memory bound: streaming a 16 MiB file must not grow GC heap by ~16 MiB.
    {
        auto p = buildPath(tempDir, format("nano-d-trunc-mem-%s.bin", thisProcessID));
        scope (exit) if (p.exists) remove(p);
        {
            auto f = File(p, "wb");
            ubyte[64 * 1024] block;
            block[] = 'z';
            block[0] = 'H';
            // Lines, so the cuts keep whole lines (issue #463).
            for (size_t i = 99; i < block.length; i += 100) block[i] = '\n';
            block[$ - 1] = '\n';
            foreach (_; 0 .. 256) f.rawWrite(block[]); // 16 MiB
        }
        // Both with and without sandbox-denial scanning (the sandboxed-failure path).
        foreach (checkDenied; [false, true])
        {
            GC.collect();
            auto before = GC.stats.allocatedInCurrentThread;
            bool denied;
            auto got = truncateFile(p, 1000, "mem-stream", denied, checkDenied);
            auto allocated = GC.stats.allocatedInCurrentThread - before;
            auto m = got.matchFirst(`full output saved to (.*\.txt) \.\.\.\]`);
            scope (exit) if (m && m[1].exists) remove(m[1]);
            assert(m && got.startsWith("H") && got.endsWith("z\n"));
            assert(got.canFind(" characters omitted"), got);
            assert(!denied);
            // Streaming 16 MiB should allocate well under 4 MiB total on the GC heap
            // (old path allocated > 96 MiB: readBytes + lossyUtf8 + 4x toUTF32).
            assert(allocated < 4 * 1024 * 1024, format("expected < 4 MiB allocated (checkDenied=%s), got %s bytes",
                checkDenied, allocated));
        }
    }

    // 3. Over `limit` bytes but within `limit` characters: no spill is needed,
    //    so an unusable spill directory must not matter.
    {
        auto p = buildPath(tempDir, format("nano-d-trunc-nospill-%s.bin", thisProcessID));
        auto blocker = buildPath(tempDir, format("nano-d-trunc-blocker-%s", thisProcessID));
        scope (exit) { if (p.exists) remove(p); if (blocker.exists) remove(blocker); }
        string text;
        foreach (_; 0 .. 30_000) text ~= "é";
        write(p, text);
        write(blocker, "not a dir");
        auto saved = spillDir_;
        setSpillDir(buildPath(blocker, "sub"));
        scope (exit) setSpillDir(saved);
        bool denied;
        assert(truncateFile(p, 40_000, "nospill", denied) == text);
    }
}

// rust: output.rs::spill_never_overwrites_an_existing_file
unittest
{
    import std.file : tempDir, rmdirRecurse, exists, dirEntries, SpanMode, readText;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.array : array;
    import std.algorithm : map, sort;
    auto dir = buildPath(tempDir, format("nano-d-spill-twice-%s", thisProcessID));
    scope (exit) { setSpillDir(null); if (dir.exists) rmdirRecurse(dir); }
    setSpillDir(dir);
    truncateOutput("abcdefghij", 4, "tool-x");
    truncateOutput("klmnopqrst", 4, "tool-x");
    auto texts = dirEntries(dir, SpanMode.shallow).array.map!(e => readText(e.name)).array.sort.array;
    assert(texts == ["abcdefghij", "klmnopqrst"]);
}

unittest
{
    // A number past `long.max` is reported where it is read, not wrapped
    // to a negative value.
    import std.conv : ConvException;
    import std.exception : assertThrown;
    import std.json : parseJSON;
    assert(optInt(parseJSON(`{"n":7.0}`), "n", 0) == 7);
    assertThrown!ConvException(optInt(parseJSON(`{"n":18446744073709551615}`), "n", 0));
    // 1e300 is past 2^63: invalid input, a tool error rather than a bad cast.
    assertThrown!ToolError(optInt(parseJSON(`{"n":1e300}`), "n", 0));
}

unittest // optInt rejects integral floats at and above 2^63
{
    import std.exception : assertThrown;
    // `long.max` rounds to 2^63 as a double, so 9223372036854775808.0 slips
    // past Phobos's `value > T.max` check; the explicit 2^63 gate rejects it
    // as invalid input instead of an out-of-range cast.
    assertThrown!ToolError(optInt(parseJSON(`{"n": 9223372036854775808.0}`), "n", 0));
    assertThrown!ToolError(optInt(parseJSON(`{"n": 1.5}`), "n", 0)); // non-integral
    // The largest double below 2^63 and -2^63 itself still convert.
    assert(optInt(parseJSON(`{"n": 9223372036854774784.0}`), "n", 0) == 9223372036854774784L);
    assert(optInt(parseJSON(`{"n": -9223372036854775808.0}`), "n", 0) == long.min);
    assert(optInt(parseJSON(`{"n": 4096.0}`), "n", 0) == 4096);
}

unittest // a cut on one huge line inside a string is linear, not a rescan per separator
{
    import std.array : replicate;
    auto big = `{"pw":"` ~ "a,".replicate(200_000) ~ `"}`;
    assert(lineHead(big[0 .. big.length - 2]).length == 0); // every separator is in the value
    assert(lineTail(big[2 .. $]).length == 0);
    assert(lineHead(`{"a":"x,y","b":1,"c":2`) == `{"a":"x,y","b":1,`);
    assert(lineTail(`x","b":1,"c":"p,q"}`) == `"b":1,"c":"p,q"}`);
}
