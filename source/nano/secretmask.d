/// Secret masking for text that enters the conversation (issue #463).
///
/// Once a tool prints a secret, it is sent to the model provider and written
/// to the session log, which lives for months and can be read by other
/// sessions. `maskSecrets` replaces likely secrets with `[redacted:<kind>]`
/// before that happens, with three detectors:
///
/// $(UL
///   $(LI `known_value`: the exact values of secrets nano-coder knows (its
///     provider keys, secret-named environment variables), and their base64
///     and URL-encoded forms;)
///   $(LI `token_shape`: credentials with a recognisable shape (`ghp_…`,
///     `AKIA…`, JWTs, PEM private keys), shared with the memory guard;)
///   $(LI `key_name`: the value of a key that names a secret (`"token": …`,
///     `DB_PASSWORD=…`, `Authorization: Bearer …`, `https://user:pass@host`),
///     whatever the value looks like.))
///
/// Short, empty, boolean, numeric, placeholder and reference values
/// (`${VAR}`, `${{ secrets.X }}`) are left alone, so ordinary configs read
/// unchanged.
module nano.secretmask;

@safe:

import std.algorithm : all, any, canFind, endsWith, map, sort, startsWith, uniq;
import std.array : Appender, array, split;
import std.ascii : isAlpha, isAlphaNum, isDigit, isLower, isUpper;
import std.json : JSONValue, JSONType;
import std.regex : Captures, matchAll, matchFirst, Regex;
import std.string : strip, toLower;
import nano.arith : saturatingSub;
import nano.memsecret : re, secretShapes, isPlaceholder;

/// One masked value: the detector that found it and the kind of secret
/// (never the value itself).
struct Redaction
{
    string detector; /// `known_value`, `token_shape` or `key_name`
    string kind; /// what was masked, e.g. `github_token` or the key's name
    /// How many copies this record stands for: a tool that masks a noisy
    /// output itself aggregates per secret so the records stay bounded.
    size_t count = 1;

    /// `detector/kind`, the form logged in a session record.
    string tag() const pure nothrow { return detector ~ "/" ~ kind; }
}

/// Masked text and what was masked in it.
struct Masked
{
    string text; /// the input with every secret replaced
    Redaction[] redactions; /// one per replaced value, in detection order
    /// The values a `key_name` or `token_shape` detection replaced, so the
    /// caller can remember them (`MaskOptions.learn`) and catch a later
    /// bare copy (issue #467). Held in memory only; never log them.
    string[] learned;
}

/// What to mask, from `[secrets]` and the process.
struct MaskOptions
{
    bool enabled = true; /// `[secrets] mask`
    string[] extraKeys; /// `[secrets] mask_keys`: more key names whose values are secret
    string[] allow; /// `[secrets] allow`: values never masked
    KnownSecret[] known; /// exact values to mask wherever they appear
    /// `[secrets] fragments`: also mask each half of a known value of at
    /// least `minFragmentSource` characters, to catch one split by a cut.
    bool fragments;
    /// Bytes of values remembered by `learn` so far (bounded by `maxLearnedBytes`).
    size_t learnedBytes;

    /// Register `value` (a provider key resolved at run time, e.g. by
    /// `api_key_command`) as a known secret named `name`, once.
    void addKnown(string name, string value) pure
    {
        if (value.length < minKnownLength || known.canFind!(k => k.value == value)) return;
        known ~= KnownSecret(name, value);
    }

    /// Register `value` under `name` like `addKnown`, but relabel a copy
    /// already known (from the environment or a provider key) as `name`, so
    /// a declared secret's hits are attributed to it (issue #491).
    void addOrRelabel(string name, string value) pure
    {
        if (value.length < minKnownLength) return;
        foreach (ref k; known)
            if (k.value == value) { k.name = name; return; }
        known ~= KnownSecret(name, value);
    }

    /// Register `value` under `name` like `addKnown`, and promote a copy
    /// held only under a temporary label (a name starting with one of
    /// `temporary`, e.g. learned or seeded values a reset or re-read drops)
    /// to `name`, so it stays masked while the caller keeps using it. A copy
    /// under any other label (a declared secret) keeps its name.
    void addPersistent(string name, string value, const string[] temporary) pure
    {
        if (value.length < minKnownLength) return;
        foreach (ref k; known)
            if (k.value == value)
            {
                foreach (t; temporary)
                    if (k.name.startsWith(t))
                    {
                        if (k.name.startsWith(learnedPrefix)) learnedBytes -= learnedBytes < value.length ? learnedBytes : value.length;
                        k.name = name;
                        break;
                    }
                return;
            }
        known ~= KnownSecret(name, value);
    }

    /// Remember `values` that a detection masked (`Masked.learned`) as
    /// known secrets, so a later bare copy of one (after `cut`, `jq`, string
    /// concatenation) is masked too (issue #467). Bounded by
    /// `maxLearnedBytes`; once full, new values are dropped.
    void learn(const string[] values) pure
    {
        foreach (v; values)
        {
            if (v.length < minKnownLength || ordinaryValue(v, true) || allow.canFind(v)) continue;
            if (known.canFind!(k => k.value == v)) continue;
            if (learnedBytes + v.length > maxLearnedBytes) return;
            learnedBytes += v.length;
            known ~= KnownSecret(learnedPrefix ~ "secret", v.idup);
        }
    }

    /// Forget every value remembered by `learn` and reset its byte budget,
    /// keeping the provider, environment and file values: a new session
    /// starts with its own budget (issue #467).
    void forgetLearned() pure
    {
        import std.algorithm : filter;
        known = known.filter!(k => !k.name.startsWith(learnedPrefix)).array;
        learnedBytes = 0;
    }

    /// Replace the known values whose name starts with `prefix` by `values`
    /// (a re-read of the credential files, issue #467).
    void replaceKnown(string prefix, const KnownSecret[] values) pure
    {
        import std.algorithm : filter;
        auto kept = known.filter!(k => !k.name.startsWith(prefix)).array;
        // A retired value stays masked as a learned one (within its
        // budget): history logged under it is re-masked at compaction, and
        // must not come back in clear text after a rotation (issue #473).
        string[] retired;
        foreach (k; known)
            if (k.name.startsWith(prefix) && !values.canFind!(v => v.value == k.value)) retired ~= k.value;
        foreach (v; values)
            if (v.value.length >= minKnownLength && !kept.canFind!(k => k.value == v.value)) kept ~= v;
        known = kept;
        learn(retired);
    }

    /// An immutable copy, for a sub-agent's spec.
    immutable(MaskOptions) frozen() const pure
    {
        return immutable MaskOptions(enabled, extraKeys.idup, allow.idup, known.idup, fragments, learnedBytes);
    }

    /// A mutable copy of an immutable one.
    MaskOptions mutableCopy() immutable pure
    {
        return MaskOptions(enabled, extraKeys.dup, allow.dup, known.dup, fragments, learnedBytes);
    }
}

/// A secret value nano-coder holds, with the name it is reported under.
struct KnownSecret
{
    string name; /// e.g. `GITHUB_TOKEN` or `provider:openai`
    string value; /// the value; never logged
}

/// The shortest known value masked: shorter ones would match ordinary text.
enum size_t minKnownLength = 8;

/// The name prefix of a known value confirmed by a secret field name in the
/// record being masked (`password: "s3cr3t"`): masked down to
/// `minRecordLength` bytes for that record only, never learned (issue #473).
enum recordLocalPrefix = "record:";
/// The shortest record-local value masked.
enum size_t minRecordLength = 6;

/// The most bytes of values `MaskOptions.learn` remembers in a session.
enum size_t maxLearnedBytes = 64 * 1024;

/// The name prefix of a value remembered from an earlier redaction.
enum string learnedPrefix = "seen:";

/// How long a prefix of a known value (or of one of its lines) must be
/// to be masked as a truncated copy of it: long enough never to match by
/// chance, shorter than read_file's 2,000-byte line cap.
enum size_t truncatedPrefixLength = 256;

/// The shortest known value whose halves `[secrets] fragments` masks.
enum size_t minFragmentSource = 24;

/// The text of a double-quoted literal (JSON, `.env`, TOML basic strings,
/// YAML) with its backslash escapes decoded: what `jq -r` or the shell
/// prints, so a value learned from its source spelling is caught decoded
/// too. An unknown or malformed escape is kept as written.
string unescapeQuoted(string s) pure
{
    import std.string : indexOf;
    if (s.indexOf('\\') < 0) return s;
    Appender!string a;
    for (size_t i = 0; i < s.length; ++i)
    {
        if (s[i] != '\\' || i + 1 >= s.length) { a ~= s[i]; continue; }
        const c = s[++i];
        switch (c)
        {
            case 'n': a ~= '\n'; break;
            case 't': a ~= '\t'; break;
            case 'r': a ~= '\r'; break;
            case 'b': a ~= '\b'; break;
            case 'f': a ~= '\f'; break;
            case '"', '\\', '/', '\'', '$', '`': a ~= c; break;
            case 'u':
                import std.conv : to;
                import std.utf : encode, isValidDchar;
                if (i + 4 < s.length)
                {
                    uint cp;
                    bool ok = true;
                    foreach (ch; s[i + 1 .. i + 5])
                    {
                        const d = ch >= '0' && ch <= '9' ? ch - '0' : ch >= 'a' && ch <= 'f' ? ch - 'a' + 10
                            : ch >= 'A' && ch <= 'F' ? ch - 'A' + 10 : -1;
                        if (d < 0) { ok = false; break; }
                        cp = cp * 16 + d;
                    }
                    if (ok && isValidDchar(cp))
                    {
                        char[4] buf;
                        a ~= buf[0 .. encode(buf, cp.to!dchar)];
                        i += 4;
                        break;
                    }
                }
                a ~= '\\';
                a ~= c;
                break;
            default: a ~= '\\'; a ~= c; break;
        }
    }
    return a.data;
}

/// Record `v` (a value a detection replaced) in `m.learned`, with its
/// decoded spelling too when it was a double-quoted literal.
private void noteLearned(ref Masked m, string v, bool doubleQuoted) pure
{
    m.learned ~= v;
    if (!doubleQuoted) return;
    auto d = unescapeQuoted(v);
    if (d != v) m.learned ~= d;
}

/// Record the base64 body lines of a PEM block, each a known value after.
private void learnPem(ref Masked m, string block) pure
{
    import std.string : lineSplitter;
    foreach (l; block.lineSplitter)
    {
        auto t = l.strip;
        // A line-numbered read (`12\t...`): drop the number.
        import std.string : indexOf;
        const tab = t.indexOf('\t');
        if (tab >= 0) t = t[tab + 1 .. $].strip;
        if (t.length < minKnownLength || t.startsWith("-----")) continue;
        bool b64 = true;
        foreach (ch; t)
            if (!(ch >= 'A' && ch <= 'Z') && !(ch >= 'a' && ch <= 'z') && !(ch >= '0' && ch <= '9')
                    && ch != '+' && ch != '/' && ch != '=') { b64 = false; break; }
        if (b64) m.learned ~= t;
    }
}

/// Replace the secrets in `text`. Returns `text` itself (no copy) when there
/// is nothing to mask.
Masked maskSecrets(string text, const ref MaskOptions o)
{
    Masked m;
    m.text = text;
    if (!o.enabled || !text.length) return m;
    maskKnown(m, o);
    const knownHit = m.text !is text;
    maskShapes(m, o);
    maskKeyNames(m, o);
    auto decos = DecoIndex(m.text);
    maskOrphanJsonValues(m, o, decos);
    maskOrphanBlockTails(m, o, decos);
    // A known value inside a longer secret was already replaced, so what
    // the detectors captured holds a marker, not the credential. Learn
    // from the original text instead (issue #467); the masking stays.
    // Even when the detectors found nothing: a known prefix replaced first
    // can hide the shape of the longer credential it sits in.
    if (knownHit) m.learned = detectSecrets(text, o);
    return m;
}

/// Where a tool's output resumes after a cut: the text's start (a page or a
/// tail) and the byte after each `[... N characters omitted …]` marker.
private size_t[] cutResumes(string text) pure
{
    import std.string : indexOf;
    size_t[] r = [0];
    enum open = "[... ", close = " ...]\n\n";
    for (size_t at = 0;;)
    {
        auto i = text[at .. $].indexOf(open);
        if (i < 0) break;
        auto s = at + i;
        auto e = text[s .. $].indexOf(close);
        if (e < 0) break;
        // Past the whole marker: a nested `[... ` inside it would otherwise
        // record the same resume twice (issue #476).
        if (text[s .. s + e].canFind(" characters omitted ")) { r ~= s + e + close.length; at = s + e + close.length; }
        else at = s + open.length;
    }
    return r;
}

/// The end of a JSON string value whose opening quote and key a cut dropped
/// (`q8Zr…Xw", "user": "x"}` at the start of a tail or page): the key
/// detector never sees its key, so the fragment is masked on its shape, a
/// run of non-blank text closed by a quote that a JSON `,`, `}` or `]`
/// follows (issue #476).
private void maskOrphanJsonValues(ref Masked m, const ref MaskOptions o, ref DecoIndex decos)
{
    // The index is of the text as it stood: rebuilt if an earlier pass changed it.
    if (decos.text !is m.text) decos = DecoIndex(m.text);
    if (!m.text.canFind('"')) return;
    auto starts = cutResumes(m.text);
    Appender!string all;
    size_t done;
    foreach (s; starts)
    {
        // The opening quote may survive the cut (`"q8Zr…",`) or not; blank
        // (or diff-marked, possibly line-numbered, blank) lines and grep `path:20:` decorations may
        // come first. A bare `20:`/`20-` (grep on one file) is tried before
        // a path, so a value holding `-2-` is not read as one (issue #473).
        auto c = matchFirst(m.text[s .. $], re(`^(((?:` ~ decorationAlt ~ `?[ \t]*[+\-]?[ \t]*\r?\n)*)(` ~ decorationAlt ~ `)?[+\-]?[ \t]*"?)((?:[^"\\\r\n]|\\.){6,})"(?:[ \t\r\n]|\n` ~ decorationAlt ~ `?[+\-]?)*[,}\]]`));
        if (s < done || c.empty) continue;
        auto v = c[4];
        // A path prefix is kept only when another line carries the same
        // one: otherwise it may be part of the value (`20:ab:3:…`, or a
        // greedy `x-2-` inside it), so the value is masked from where the
        // decoration starts (issue #473).
        size_t keep = c[1].length;
        if (c[3].length && !decos.trusted(c[3], s + c[2].length))
        {
            keep = c[2].length;
            v = c[1][keep .. $] ~ v;
        }
        if (ordinaryValue(v, true) || o.allow.canFind(v)) continue;
        all ~= m.text[done .. s + keep];
        all ~= mark("truncated_value");
        done = s + c[1].length + c[4].length;
        m.redactions ~= Redaction("key_name", "truncated_value");
        noteLearned(m, v, true);
    }
    if (!done) return;
    all ~= m.text[done .. $];
    m.text = all.data;
}

/// The `path:N:` / `path-N-` prefixes found at line starts of a text,
/// indexed once so checking many decorations stays linear (issue #473).
private struct DecoIndex
{
    private string text;
    /// The answers for the path prefixes checked so far: only prefixes a
    /// decoration actually names are looked up, so memory stays bounded by
    /// the lookups, not by the text's separators (issue #473).
    private bool[string] seen;
    /// Uncached lookups left: each scans the text once, so beyond this many
    /// a prefix is not trusted and is masked with the value (fail closed).
    private size_t scansLeft = 16;

    this(string text) pure nothrow { this.text = text; }

    /// Whether the tool decoration `deco` (at `at` in the text) is surely
    /// one: a `read_file` number or a bare grep `N:`/`N-` is, and a
    /// `path:N:` or `path-N-` is only when another line starts with the
    /// same path and a line number, since a cut value can itself hold
    /// `:3:` or `-2-`.
    bool trusted(string deco, size_t at)
    {
        if (!matchFirst(deco, re(`^(?:[ \t]*[0-9]+\t|[0-9]+[:\-])$`)).empty) return true;
        auto pm = matchFirst(deco, re(`^(.*?)(?::[0-9]+[:\-]|-[0-9]+-)$`));
        if (pm.empty || !pm[1].length) return false;
        immutable pre = pm[1];
        if (auto hit = pre in seen) return *hit;
        if (!scansLeft) return false;
        --scansLeft;
        import std.string : indexOf;
        bool found;
        for (size_t p = 0; p < text.length && !found;)
        {
            if (p != at && text[p .. $].startsWith(pre))
            {
                auto q = p + pre.length;
                if (q < text.length && (text[q] == ':' || text[q] == '-'))
                {
                    immutable sep = text[q];
                    size_t j = q + 1;
                    while (j < text.length && text[j] >= '0' && text[j] <= '9') ++j;
                    found = j != q + 1 && j < text.length && (text[j] == ':' || text[j] == '-')
                        && (sep == ':' || text[j] == '-');
                }
            }
            auto n = text[p .. $].indexOf('\n');
            if (n < 0) break;
            p += n + 1;
        }
        seen[pre.idup] = found;
        return found;
    }
}


/// A line's tool decoration: a bare grep `20:`/`20-` (one file), a
/// `path:20:` (any file name, spaces included, as the grep tool prints it),
/// then a diff marker and indent.
private enum lineDecoration = `^` ~ decorationAlt ~ `?[+\-]?[ \t]*`;

/// The optional line-number prefix a tool puts before a line, tried in this
/// order: a `read_file` number and tab, grep's `path:N:` / `path:N-` (so a
/// file name holding numbers, `key-2026-prod.pem`, is not cut short), a
/// bare `N:` / `N-` (grep on one file), then a hyphen-delimited
/// `path-N-` context line, taken to its last `-N-` so a name's own
/// numbers are kept in the path.
private enum decorationAlt = `(?:[ \t]*[0-9]+\t|[^\s"][^\t\r\n"]*?:[0-9]+[:\-]|[0-9]+[:\-]|[^\s"][^\t\r\n"]*-[0-9]+-)`;

/// The first TOML multi-line string delimiter in `line` that is not escaped
/// (`\"""` in a basic string is a quote, then two more), or -1.
private ptrdiff_t tomlCloser(const(char)[] line, char only = 0) pure nothrow @nogc
{
    foreach (i; 0 .. line.length)
    {
        if (i + 3 > line.length) break;
        const d = line[i];
        if ((d != '"' && d != '\'') || line[i + 1] != d || line[i + 2] != d) continue;
        if (only && d != only) continue;
        if (d == '"')
        {
            size_t bs;
            for (size_t j = i; j > 0 && line[j - 1] == '\\'; --j) ++bs;
            if (bs % 2) continue;
        }
        return i;
    }
    return -1;
}

/// Whether a `d`-style triple quote follows `from` in `text` before the
/// next omission marker: a visible opener then starts a whole block.
private bool hasCloserAfter(string text, size_t from, char d)
{
    import std.string : lineSplitter;
    foreach (l; text[from .. $].lineSplitter)
    {
        if (l.canFind(" characters omitted ") && l.canFind("[... ")) return false;
        immutable q = tomlCloser(l, d);
        if (q < 0) continue;
        // A later assignment's opening delimiter (`b = """`) is no closer:
        // a block still open there is not whole (issue #577). The line may
        // carry a tool decoration (`+b = """`, `23:b = """`): it is
        // stripped whether its prefix is verified or not, as reading an
        // opener as no closer only keeps more of the tail masked.
        // A bare grep number (`23:"""`) is only a decoration, not a key.
        auto dm = matchFirst(l[0 .. q], re(lineDecoration));
        if (!dm.empty && dm.hit.length == q) return true;
        if (opensValue(l[0 .. q])) return false;
        return dm.empty || !opensValue(l[dm.hit.length .. q]);
    }
    return false;
}

/// Whether `l` is an encrypted PEM key's RFC 1421 header line
/// (`Proc-Type: 4,ENCRYPTED`, `DEK-Info: …`), tool decorations aside.
bool pemHeaderLine(const(char)[] l) pure nothrow @nogc
{
    foreach (h; ["Proc-Type:", "DEK-Info:"])
        foreach (p; 0 .. l.length)
            if (l[p .. $].length >= h.length && l[p .. p + h.length] == h) return true;
    return false;
}

/// Whether the stripped line `sl` is a Python block header (`def f():`,
/// `class C:`), after which a triple quote opens a docstring.
bool pythonBlockHeader(const(char)[] sl) pure nothrow @nogc
{
    return sl.length && sl[$ - 1] == ':'
        && (sl.startsWith("def ") || sl.startsWith("class ") || sl.startsWith("async def "));
}

/// Whether the text before a delimiter opens a value (`key = `, `key: `,
/// `x("""`): then the delimiter opens a string, it does not close one.
private bool opensValue(const(char)[] before)
{
    import std.string : stripRight;
    // A key (bare or quoted) then `=` or `:`, or a call or list opening
    // (`x(`, `[`, `,`): `abc==` before the delimiter is base64 padding on a
    // closing line, not an opener.
    return !matchFirst(before, re(`(?:^[ \t]*(?:"[^"]+"|'[^']+'|[A-Za-z0-9_.\-]+)[ \t]*[=:]|[(\[,])[ \t]*$`)).empty;
}

/// The body of a multi-line value whose opening line a cut dropped, at the
/// start of a tail or page (issue #473): the key detectors never see its
/// key, and the body need not be indented. Two kinds are recognised by
/// what closes them, and a body stays a candidate for both until its
/// closer says which it is:
/// $(UL
///   $(LI a TOML multi-line string: lines up to the first unescaped triple
///     quote that closes (not one after `key =`, which opens a value), each
///     one token that is not ordinary text, so a cut docstring's prose is
///     kept;)
///   $(LI a PEM private key: base64 lines up to `-----END … PRIVATE KEY-----`
///     with no other `-----` line before it, the last one possibly short.))
/// Each scan stops at the next omission marker, so a closer past a cut never
/// claims lines before it. An allow-listed PEM tail is kept.
private void maskOrphanBlockTails(ref Masked m, const ref MaskOptions o, ref DecoIndex decos)
{
    enum maxBodyLines = 1024;
    if (decos.text !is m.text) decos = DecoIndex(m.text);
    import std.string : lineSplitter, KeepTerminator, strip, stripRight, stripLeft, chomp;
    import std.algorithm : all;
    if (!m.text.canFind(`"""`) && !m.text.canFind(`'''`) && !m.text.canFind("-----END ")) return;
    auto deco = re(lineDecoration);
    auto decoRe = re(`^` ~ decorationAlt);
    auto plainDeco = re(`^[+\-]?[ \t]*`);
    static bool base64Chars(const(char)[] t) pure
    {
        import std.ascii : isAlphaNum;
        return t.length && t.all!(c => isAlphaNum(c) || c == '+' || c == '/' || c == '=');
    }
    static bool spaced(const(char)[] t) pure { return t.canFind!(ch => ch == ' ' || ch == '\t'); }
    // A body line an earlier pass already partly redacted is judged on what
    // is left of it: the marker is not key material, and must not hide the
    // rest of the key (issue #473). A line that is all marker stays base64.
    static string withoutMarks(string t)
    {
        import std.regex : replaceAll;
        auto r = t.replaceAll(re(`\[redacted:[^\]\s]+\]`), "");
        return r.length || !t.length ? r : "A";
    }
    Appender!string out_;
    size_t done;
    foreach (s; cutResumes(m.text))
    {
        if (s < done) continue;
        // [start, end) spans of content to mask under each reading, kept
        // only when the closer that proves the tail is such a body is found.
        size_t[2][] pemSpans, tomlSpans;
        bool pemOk = true, tomlOk = true;
        // Each quote style is a reading of its own: a single-quote triple
        // inside a cut double-quote body is content, so it rules out only
        // its own style.
        bool[2] styleDead;
        bool prevColon;
        int inBlock = -1;
        string kind;
        size_t at = s, pemTo;
        bool sawBody, sawTable;
        lines: foreach (line; m.text[s .. $].lineSplitter!(KeepTerminator.yes))
        {
            auto body_ = line.chomp;
            auto c = matchFirst(body_, deco);
            // A path prefix is kept only when corroborated, as for orphan
            // JSON values: otherwise it may be part of the value.
            auto dm = matchFirst(body_, decoRe);
            bool untrusted;
            if (!dm.empty && !decos.trusted(dm.hit, at))
            {
                c = matchFirst(body_, plainDeco);
                untrusted = true;
            }
            immutable off = at + c.hit.length;
            auto rest = body_[c.hit.length .. $];
            // The PEM reading parses past an unverified prefix to recognise
            // the body and footer, but its span keeps the prefix, so what
            // could not be verified is redacted with the key (issue #473).
            auto pemRest = untrusted ? body_[dm.hit.length .. $] : rest;
            // A diff marker and indent after the unverified prefix are
            // decoration too: left in, they would hide a body line and leave
            // the key tail unmasked (issue #577). An armor line's first dash
            // may go here; the armor check needs only four.
            if (untrusted)
                pemRest = pemRest[matchFirst(pemRest, plainDeco).hit.length .. $];
            at += line.length;
            // Inside a complete string whose opener is visible: its lines
            // are its content, not an orphan's (issue #473).
            if (inBlock >= 0)
            {
                if (tomlCloser(rest, inBlock ? '\'' : '"') >= 0) inBlock = -1;
                continue;
            }
            if (!rest.strip.length) continue;
            // A TOML table header (`[service]`) is visible structure: what
            // follows it is assignments, not a padded closing line.
            if (!matchFirst(rest.strip, re(`^\[\[?[A-Za-z0-9_.\- "']+\]\]?$`)).empty)
            {
                sawTable = true;
                pemOk = false;
                prevColon = false;
                continue;
            }
            // A complete assignment (`project="example"`) is visible
            // structure too, as a table header is.
            if (!matchFirst(rest.strip, re(`^[A-Za-z0-9_.\-]+[ \t]*=[ \t]*(?:"[^"\\]*"|'[^']*'|[0-9.]+|true|false)$`)).empty)
            {
                sawTable = true;
                pemOk = false;
                prevColon = false;
                continue;
            }
            // The next omission marker ends this segment unclosed.
            if (rest.startsWith("[... ") && rest.canFind(" characters omitted ")) break;
            // An armor line (its first `-` may have been read as a diff
            // marker). Only a real BEGIN/END line ends the scan: a dashed
            // separator inside a TOML body is content.
            if (pemRest.startsWith("----") && !matchFirst(pemRest.stripRight, re(`^-{4,}(?:BEGIN|END) [^-]*-{5}$`)).empty)
            {
                if (pemOk && pemSpans.length && pemRest.stripLeft("-").startsWith("END ") && pemRest.canFind("PRIVATE KEY-----"))
                {
                    kind = "private_key";
                    pemTo = off + rest.length;
                }
                break;
            }
            if (tomlOk)
            {
                import std.string : indexOf;
                // Each quote style's first triple on the line is checked,
                // the earlier one first: a run of the other style before
                // the real closer must not hide it.
                ptrdiff_t[2] firsts = [tomlCloser(rest, '"'), tomlCloser(rest, '\'')];
                immutable int firstStyle = firsts[0] >= 0 && (firsts[1] < 0 || firsts[0] < firsts[1]) ? 0 : 1;
                foreach (pass; 0 .. 2)
                {
                    immutable si = pass ? 1 - firstStyle : firstStyle;
                    auto q = firsts[si];
                    if (q < 0) continue;
                    // TOML allows one or two quotes of content right before
                    // the closer: the delimiter is the last three of the run.
                    size_t run = 3;
                    while (run < 5 && q + run < rest.length && rest[q + run] == rest[q]) ++run;
                    // A lone token ending in a single `=` after body lines
                    // is base64 padding on the closing line, not `key =`.
                    auto before = rest[0 .. q].strip;
                    immutable bool padded = sawBody && !sawTable && before.length > 1 && before[$ - 1] == '='
                        && before[$ - 2] != '=' && !spaced(before) && base64Chars(before);
                    immutable bool opener = !padded && opensValue(rest[0 .. q]);
                    if (!opener) q += run - 3;
                    // Only a line that ends in the delimiter (a `#` comment
                    // aside) closes: a delimiter followed by text opens a
                    // docstring, and one after a `def f():` line is a
                    // Python docstring, not an orphaned TOML closer.
                    auto after = rest[q + 3 .. $];
                    immutable hash = after.indexOf('#');
                    immutable closes = !styleDead[si] && !prevColon
                        // TOML array punctuation may follow an element's closer.
                        && (hash >= 0 ? after[0 .. hash] : after).all!(ch => ch == ',' || ch == ']' || ch == ' ' || ch == '\t' || ch == '\r');
                    if (opener && !styleDead[si])
                    {
                        // A visible opener: the block is whole if its closer
                        // follows (on this line or a later one), and its
                        // content is skipped; unclosed, it may be content of
                        // an orphan of the other style, so only its own
                        // style is ruled out.
                        if (tomlCloser(rest[q + 3 .. $], rest[q]) >= 0) { prevColon = false; continue lines; }
                        if (hasCloserAfter(m.text, at, rest[q])) { inBlock = si; prevColon = false; continue lines; }
                    }
                    if (!opener && closes)
                    {
                        auto v = rest[0 .. q].stripRight;
                        if (v.length && !spaced(v) && !ordinaryValue(v, true) && !o.allow.canFind(v))
                            tomlSpans ~= [off, off + v.length];
                        kind = "truncated_value";
                        break lines;
                    }
                    styleDead[si] = true;
                }
                if (styleDead[0] && styleDead[1]) tomlOk = false;
            }
            // Only a Python block header opens a docstring; any other line
            // ending in `:` may be secret text.
            prevColon = pythonBlockHeader(rest.strip);
            // A PEM body: base64 lines (trailing blanks kept outside the
            // mark), after an encrypted key's RFC 1421 headers.
            if (pemOk)
            {
                // A valid body line counts before the header check, so a
                // file name holding `DEK-Info:` cannot hide key material.
                // A line that is decoration only is a blank line of the
                // body (issue #577).
                if (pemRest.strip.length)
                {
                    if (base64Chars(withoutMarks(pemRest.stripRight))) pemSpans ~= [off, off + rest.stripRight.length];
                    else if (!pemHeaderLine(body_)) pemOk = false;
                }
            }
            // Trailing blanks stay outside the mark and do not make a
            // one-token line look like prose.
            auto tv = rest.stripRight;
            if (tomlOk && !(spaced(tv) || ordinaryValue(tv, true) || o.allow.canFind(tv)))
            {
                tomlSpans ~= [off, off + tv.length];
                sawBody = true;
            }
            // Bounded: a body this long is no credential, and its spans
            // must not grow with a 64 MiB spill (issue #473).
            if (pemSpans.length > maxBodyLines) pemOk = false;
            if (tomlSpans.length > maxBodyLines) tomlOk = false;
            if (!pemOk && !tomlOk) break;
        }
        if (!kind.length) continue;
        auto spans = kind == "private_key" ? pemSpans : tomlSpans;
        if (!spans.length) continue;
        if (kind == "private_key")
        {
            auto block = m.text[spans[0][0] .. pemTo];
            if (o.allow.canFind(block) || o.allow.canFind(block.strip)) continue;
        }
        foreach (sp; spans)
        {
            out_ ~= m.text[done .. sp[0]];
            out_ ~= mark(kind);
            import std.regex : splitter;
            foreach (piece; m.text[sp[0] .. sp[1]].splitter(re(`\[redacted:[^\]\s]+\]`)))
                if (piece.length) noteLearned(m, piece, false);
            done = sp[1];
        }
        m.redactions ~= Redaction("key_name", kind);
    }
    if (!done) return;
    out_ ~= m.text[done .. $];
    m.text = out_.data;
}

unittest // issue #577: decorated PEM lines behind unverified prefixes, TOML lookahead past a later opener
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    MaskOptions o;
    o.enabled = true;
    enum cut = "head\n\n[... 99 characters omitted (sha256:0123456789abcdef); full output saved to /x ...]\n\n";
    string noise;
    foreach (i; 0 .. 40) noise ~= "p" ~ i.to!string ~ ".txt-3-x\n";
    enum b1 = "MIIEv" ~ "QIBADANBgkqhkiG9w0BAQEFAASC";
    enum b2 = "Zk4v" ~ "Qm8rTx2pLw9nAbCdEf==";
    // A diff marker and indent after the unverified prefix, and a
    // decoration-only blank line inside the body.
    auto t = noise ~ cut ~ "k.pem-41-+  " ~ b1 ~ "\nk.pem-42-+\nk.pem-43-+  " ~ b2
        ~ "\nk.pem-44-+-----END PRIVATE KEY-----\n";
    auto r = maskSecrets(t, o).text;
    assert(!r.canFind(b1[0 .. 12]) && !r.canFind(b2[0 .. 12]), r);
    // A cut ''' body holding a """ opener whose only later """ is another
    // assignment's opener: that opener does not confirm the block, so the
    // ''' closer still ends the orphan.
    enum v1 = "Kq8Zr2LmNpXwV7Tq8Zr";
    enum v2 = "Aq8Zr2LmNpXwV7Tq";
    auto u = maskSecrets(cut ~ v1 ~ "\nx = \"\"\"\n" ~ v2 ~ "'''\nb = \"\"\"\nplain\n", o).text;
    assert(!u.canFind(v1[0 .. 12]) && !u.canFind(v2[0 .. 12]), u);
    // The same with the later opener decorated: a diff marker, a grep
    // number, a `path:N:` or `path-N-` prefix, or a read_file number.
    foreach (deco; ["+", "-", "23:", "23-", "c.toml:23:", "c.toml-23-", "    23\t"])
    {
        auto w = maskSecrets(cut ~ v1 ~ "\nx = \"\"\"\n" ~ v2 ~ "'''\n" ~ deco ~ "b = \"\"\"\nplain\n", o).text;
        assert(!w.canFind(v1[0 .. 12]) && !w.canFind(v2[0 .. 12]), deco ~ ": " ~ w);
    }
    // An ordinary TOML file with two blocks is kept.
    enum f = "a = \"\"\"\nhello there\n\"\"\"\nb = \"\"\"\nmore text\n\"\"\"\n";
    assert(maskSecrets(cut ~ f, o).text.canFind(f));
}

unittest // review round 12 (issue #473): a PEM tail behind unverified grep prefixes is redacted, prefix and all
{
    import std.algorithm.searching : canFind;
    import std.conv : to;
    MaskOptions o;
    o.enabled = true;
    enum cut = "head\n\n[... 99 characters omitted (sha256:0123456789abcdef); full output saved to /x ...]\n\n";
    // Use up the prefix lookups first, so the key file's prefix is unverified.
    string noise;
    foreach (i; 0 .. 40) noise ~= "p" ~ i.to!string ~ ".txt-3-x\n";
    enum b1 = "MIIEv" ~ "QIBADANBgkqhkiG9w0BAQEFAASC";
    enum b2 = "Zk4v" ~ "Qm8rTx2pLw9nAbCdEf==";
    auto t = noise ~ cut ~ "k.pem-41-" ~ b1 ~ "\nk.pem-42-" ~ b2 ~ "\nk.pem-43------END PRIVATE KEY-----\n";
    auto r = maskSecrets(t, o).text;
    assert(!r.canFind(b1[0 .. 12]) && !r.canFind(b2[0 .. 12]), r);
    assert(r.canFind("[redacted:"), r);
}

unittest // review round 11 (issue #473): numbered blank lines, TOML array closers, compact assignments, bounded decoration lookups
{
    import std.algorithm.searching : canFind;
    MaskOptions o;
    o.enabled = true;
    enum cut = "head\n\n[... 99 characters omitted (sha256:0123456789abcdef); full output saved to /x ...]\n\n";
    // A grep-numbered, diff-marked blank line before an orphan JSON value.
    auto a = maskSecrets(cut ~ "12-+\n13:+Kq8Zr2LmNpXwV7Tq8Zr\",\n", o).text;
    assert(!a.canFind("Kq8Zr2LmNpXw"), a);
    // A TOML array element's closer followed by `,` or `]`.
    foreach (p; [",", "]", " ],"])
    {
        auto b = maskSecrets(cut ~ "Kq8Zr2LmNpXwV7Tq8Zr\nAq8Zr2LmNpXwV7\"\"\"" ~ p ~ "\n", o).text;
        assert(!b.canFind("Kq8Zr2LmNpXw") && !b.canFind("Aq8Zr2LmNpXw"), b);
    }
    // A compact assignment before an opener is structure, not padding.
    auto c = maskSecrets(cut ~ "project=\"example\"\ndescription=\"\"\"\nhello\n\"\"\"\n", o).text;
    assert(c.canFind("project=\"example\"") && c.canFind("description="), c);
    // Many distinct decorated prefixes: lookups stay bounded and fail closed.
    DecoIndex d = DecoIndex("x");
    foreach (i; 0 .. 40) { import std.conv : to; d.trusted("p" ~ i.to!string ~ ":3:", 0); }
    assert(d.seen.length <= 16);
}

unittest // review round 10 (issue #473): dashed TOML lines, decorated PEM bodies, table headers, long numeric lines
{
    import std.algorithm.searching : canFind;
    import std.array : replicate;
    MaskOptions o;
    o.enabled = true;
    enum cut = "head\n\n[... 99 characters omitted (sha256:0123456789abcdef); full output saved to /x ...]\n\n";
    // A dashed separator inside a TOML body does not stop the scan.
    auto a = maskSecrets(cut ~ "Kq8Zr2LmNpXwV7Tq8Zr\n----------\nAq8Zr2LmNpXwV7\"\"\"\n", o).text;
    assert(!a.canFind("Kq8Zr2LmNpXw") && !a.canFind("Aq8Zr2LmNpXw"), a);
    // A grep file name holding a PEM header label does not hide body lines.
    auto b = maskSecrets(cut ~ "DEK-Info:x-3-MIIEvQIBADANBgkqhkiG9w0BAQEFAASC\nDEK-Info:x-4-Aq8Zr2LmNpXwV7Tq8Zr2Lm\nDEK-Info:x-5------END PRIVATE KEY-----\n", o).text;
    assert(!b.canFind("MIIEvQIBADAN") && !b.canFind("Aq8Zr2LmNpXw"), b);
    // A compact assignment after a table header opens a whole string.
    auto c = maskSecrets(cut ~ "Kq8Zr2LmNpXwV7Tq8Zr\n[service]\ndescription=\"\"\"\nhello\n\"\"\"\n", o).text;
    assert(c.canFind("[service]\ndescription=\"\"\""), c);
    // Many numeric separators on one long line stay cheap and correct.
    auto line = "a:1:".replicate(20_000);
    auto d = maskSecrets(cut ~ line ~ "\n", o).text;
    assert(d.canFind(line), "no false match");
}

unittest // review round 7 (issue #473): uncorroborated block-tail prefixes and trailing blanks
{
    import std.algorithm.searching : canFind;
    MaskOptions o;
    o.enabled = true;
    enum cut = "head\n\n[... 99 characters omitted (sha256:0123456789abcdef); full output saved to /x ...]\n\n";
    // An unnumbered TOML tail that looks like `path:3:` is masked in full.
    auto a = maskSecrets(cut ~ "Kq8Zr2Lm:3:NpXwV7Tq8Zr\"\"\"\nname = 1\n", o).text;
    assert(!a.canFind("Kq8Zr2Lm") && !a.canFind("NpXwV7"), a);
    // A trailing-blank body line before the closer line is masked too.
    auto b = maskSecrets(cut ~ "Kq8Zr2LmNpXwV7Tq8Zr \t\nAq8Zr2LmNpXwV7\"\"\"\n", o).text;
    assert(!b.canFind("Kq8Zr2LmNpXw") && b.canFind("[redacted:truncated_value] \t\n"), b);
}

unittest // issue #473: cut multi-line bodies, bare grep numbers, diff-marked blank lines
{
    import std.algorithm.searching : canFind;
    MaskOptions o;
    o.enabled = true;
    enum cut = "head\n\n[... 99 characters omitted (sha256:0123456789abcdef); full output saved to /x ...]\n\n";
    // A bare grep `20:` before an orphan JSON value holding `-2-`.
    auto a = maskSecrets("20:Xq8Zr-2-LmNpXwV7\", \"user\": \"bob\"}", o).text;
    assert(a == "20:[redacted:truncated_value]\", \"user\": \"bob\"}", a);
    // A bare `21-` continuation before the closer.
    foreach (t; ["20-Xq8Zr-2-LmNpXwV7\"\n21-}\n", "Xq8Zr2LmNpXwV7\"\n21-}\n"])
        assert(!maskSecrets(t, o).text.canFind("LmNpXw"), maskSecrets(t, o).text);
    // A diff-marked blank line before the value.
    auto d = maskSecrets("+\n+Xq8Zr2LmNpXwV7\",\n+\"u\":1}", o).text;
    assert(d == "+\n+[redacted:truncated_value]\",\n+\"u\":1}", d);
    // An unindented TOML multi-line body: masked up to the first closer only.
    auto t = maskSecrets(cut ~ "Kq8Zr2LmNpXwV7Tq8Zr\nAq8Zr2LmNpXwV7\"\"\"\nname = \"Kq8Zr2Lm\"\n", o).text;
    assert(!t.canFind("LmNpXw") && t.canFind("[redacted:truncated_value]\n[redacted:truncated_value]\"\"\"\nname"), t);
    auto first = maskSecrets(cut ~ "Kq8Zr2LmNpXwV7 \"\"\"\nmore = \"\"\"\nplain words\n\"\"\"\n", o).text;
    assert(!first.canFind("LmNpXw") && first.canFind("more = \"\"\"\nplain words"), first);
    // An unindented PEM body, grep-decorated or not.
    foreach (pre; ["", "key.pem-3-", "+"])
    {
        auto p = maskSecrets(cut ~ pre ~ "MIIEq8Zr2LmNpXwV7Tq8Zr2LmNpXwV7abc\n" ~ pre ~ "MIIEq8Zr2LmNpXwV7Tq8Zr2LmNpXwV7ab==\n"
            ~ pre ~ "-----END PRIVATE KEY-----\n", o).text;
        assert(!p.canFind("LmNpXw") && p.canFind(pre ~ "[redacted:private_key]\n") && p.canFind("-----END PRIVATE KEY"), p);
    }
    // Ordinary text is kept: a cut docstring, a public certificate tail, a TOML file.
    foreach (k; [cut ~ "    Returns the value.\n    \"\"\"\n", cut ~ "MIIEq8Zr2LmNpXwV7Tq8Zr2LmNpXwV7abc\n-----END CERTIFICATE-----\n",
        cut ~ "name = \"x\"\ndoc = \"\"\"\nhello there\n\"\"\"\n", "plain\n\"\"\"\n"])
        assert(maskSecrets(k, o).text == k, maskSecrets(k, o).text);
}

unittest // issue #473 review: escapes, openers, mixed readings, cut bounds, grep names, allow, learning
{
    import std.algorithm.searching : canFind;
    MaskOptions o;
    o.enabled = true;
    enum cut = "head\n\n[... 99 characters omitted (sha256:0123456789abcdef); full output saved to /x ...]\n\n";
    // An escaped triple quote does not close the TOML body.
    auto e = maskSecrets(cut ~ "Kq8Zr2LmNpXwV7\\\"\"\"x\nAq8Zr2LmNpXwV8\n\"\"\"\n", o).text;
    assert(!e.canFind("LmNpXwV8"), e);
    // An opener (`key = """`) is not a closer: earlier lines are kept.
    auto op = cut ~ "[section]\nKq8Zr2LmNpXwV7Tq\ndescription = \"\"\"\nhello\n\"\"\"\n";
    assert(maskSecrets(op, o).text == op, maskSecrets(op, o).text);
    // A long alphanumeric TOML line is still closed by its quote.
    auto tl = maskSecrets(cut ~ "Kq8Zr2LmNpXwV7Tq8Zr2LmNpXwV7\"\"\"\nname = \"x\"\n", o).text;
    assert(!tl.canFind("LmNpXw"), tl);
    // A PEM tail whose last base64 line is short.
    auto ps = maskSecrets(cut ~ "MIIEq8Zr2LmNpXwV7Tq8Zr2LmNpXwV7abc\nAb==\n-----END PRIVATE KEY-----\n", o).text;
    assert(!ps.canFind("LmNpXw") && !ps.canFind("Ab=="), ps);
    // A grep name without `.` or `/`, with a space too.
    foreach (pre; ["id_rsa:20:", "keys dir/id_rsa-20-"])
    {
        auto g = maskSecrets(cut ~ pre ~ "MIIEq8Zr2LmNpXwV7Tq8Zr2LmNpXwV7abc\n" ~ pre ~ "-----END PRIVATE KEY-----\n", o).text;
        assert(!g.canFind("LmNpXw") && g.canFind(pre ~ "[redacted:private_key]"), g);
    }
    // A closer past the next cut does not claim lines before it.
    auto two = "Kq8Zr2LmNpXwV7Tq\n" ~ cut ~ "plain words\n\"\"\"\n";
    assert(maskSecrets(two, o).text == two, maskSecrets(two, o).text);
    // An allow-listed PEM tail is kept.
    o.allow = ["MIIEq8Zr2LmNpXwV7Tq8Zr2LmNpXwV7abc\n-----END PRIVATE KEY-----"];
    auto al = cut ~ "MIIEq8Zr2LmNpXwV7Tq8Zr2LmNpXwV7abc\n-----END PRIVATE KEY-----\n";
    assert(maskSecrets(al, o).text == al, maskSecrets(al, o).text);
    o.allow = null;
    // With a known hit too, the orphan body is still learned.
    o.known = [KnownSecret("K", "Zk3pQ9vLm2Xw")];
    auto k = maskSecrets("Zk3pQ9vLm2Xw\n" ~ cut ~ "Kq8Zr2LmNpXwV7Tq\n\"\"\"\n", o);
    assert(k.learned.canFind("Kq8Zr2LmNpXwV7Tq"), k.text);
}

/// Whether unquoted `v` is a call in code (`os.getenv("X")`,
/// `getpass()`, `base64.b64decode(env)`): a callee that is an identifier
/// path, then balanced parentheses ending the value. A literal secret that
/// merely holds a `(` (`Xy7(q9!Z`, `q8(Zr2)Lm`) is not one (issue #476).
bool looksLikeCall(string v) pure
{
    import std.regex : ctRegex;
    auto c = matchFirst(v, ctRegex!(`^([A-Za-z_$][A-Za-z0-9_$]*(?:(?:\.|->|::)[A-Za-z_$][A-Za-z0-9_$]*|\[(?:"[^"]*"|'[^']*'|[A-Za-z0-9_$.]*)\])*)\((.*)\)$`));
    if (c.empty) return false;
    // Parentheses balance and close only at the end.
    int depth = 1;
    foreach (i, ch; c[2])
    {
        if (ch == '(') ++depth;
        else if (ch == ')' && --depth == 0) return false;
    }
    if (depth != 1) return false;
    // A random token rarely reads as a callee: one with digits must be a
    // dotted path (`base64.b64decode`), and the arguments are empty,
    // quoted or identifiers, not more random text.
    const callee = c[1];
    if (callee.any!isDigit && !callee.canFind('.') && !callee.canFind("::") && !callee.canFind("->")) return false;
    // Arguments are separated by commas, at both nesting levels:
    // `abc(correct horse battery staple)` is text, not a call.
    enum ident = `[A-Za-z_$](?:[A-Za-z0-9_$.]|\[(?:"[^"]*"|'[^']*'|[A-Za-z0-9_$.]*)\])*`;
    enum kw = `(?:[A-Za-z_][A-Za-z0-9_]*[ \t]*=[ \t]*)?`;
    enum leaf = `(?:"[^"]*"|'[^']*'|` ~ ident ~ `|[0-9]+)`;
    enum list(string a) = `[ \t]*(?:` ~ kw ~ a ~ `[ \t]*(?:,[ \t]*` ~ kw ~ a ~ `[ \t]*)*,?[ \t]*)?`;
    enum arg = `(?:"[^"]*"|'[^']*'|` ~ ident ~ `(?:\(` ~ list!leaf ~ `\))?|[0-9]+)`;
    return !matchFirst(c[2], ctRegex!(`^` ~ list!arg ~ `$`)).empty;
}

unittest
{
    // A nested call's arguments pass the same checks as the outer ones.
    assert(!looksLikeCall("abc(inner(q8Zr!2LmNpXw))"));
    assert(looksLikeCall("f(os.getenv(\"X\"))"));
    // Quotes only inside balanced strings or index brackets.
    assert(!looksLikeCall("abc(q8Zr'2LmNpXw)"));
    assert(!looksLikeCall("abc(q8Zr\"2LmNpXw)"));
    assert(looksLikeCall("f(env['X'])"));
    // Callee indexes follow the same token rules.
    assert(!looksLikeCall("abc[qZr!LmNpXw]()"));
    assert(!looksLikeCall("abc['q8Zr]()"));
    assert(looksLikeCall("cfg['db'].get()"));
    // Adjacent arguments need a separator, at either nesting level.
    assert(!looksLikeCall("abc(correct horse battery staple)"));
    assert(!looksLikeCall("f(g(correct horse battery))"));
    assert(looksLikeCall("f(a, b=1, \"x\")"));
    assert(looksLikeCall("f(g(a, key=None), )"));
    assert(looksLikeCall("getpass()"));
}

/// Whether every `(` in `v` is closed and no `)` comes unopened.
bool balancedParens(string v) pure nothrow @nogc
{
    int depth;
    foreach (ch; v)
    {
        if (ch == '(') ++depth;
        else if (ch == ')' && --depth < 0) return false;
    }
    return depth == 0;
}

/// The credentials the shape and key detectors find in `text`, run on the
/// text as given, with no known-value substitution first: a known value
/// that prefixes a longer credential would otherwise hide that credential
/// from detection (issue #491). For learning only; it masks nothing.
string[] detectSecrets(string text, const ref MaskOptions o)
{
    Masked raw;
    raw.text = text;
    if (!o.enabled || !text.length) return null;
    maskShapes(raw, o);
    maskKeyNames(raw, o);
    auto decos = DecoIndex(raw.text);
    maskOrphanJsonValues(raw, o, decos);
    maskOrphanBlockTails(raw, o, decos);
    return raw.learned;
}

/// The note appended to a tool result in which `rs` were masked, telling
/// the model why so it doesn't loop trying to read the values.
string redactionNote(const Redaction[] rs) pure
{
    import std.format : format;
    if (!rs.length) return null;
    string[] kinds;
    size_t n;
    foreach (r; rs) { kinds ~= r.kind; n += r.count; }
    kinds = kinds.sort.uniq.array;
    import std.array : join;
    return format("\n\n[nano-coder: %s value%s redacted from this output as likely secrets (%s). "
        ~ "This is deliberate: don't try to read them another way. If one is not a secret, "
        ~ "the user can list it in [secrets] allow.]", n, n == 1 ? "" : "s", kinds.join(", "));
}

/// The secrets nano-coder can see in `env`: variables whose name names a
/// secret and whose value is long enough to mask safely.
KnownSecret[] envSecrets(const string[string] env, const string[] extraKeys = null) pure
{
    KnownSecret[] r;
    foreach (k, v; env)
        if (v.length >= minKnownLength && namesSecret(k, extraKeys) && !ordinaryValue(v, true) && !isPwdPath(k, v))
            r ~= KnownSecret(k, v);
    r.sort!((a, b) => a.name < b.name);
    return r;
}

/// `v` with every string in it masked (the arguments of a call that writes
/// to a store outliving the turn: a plan, a memory, a peer message).
JSONValue maskJson(JSONValue v, const ref MaskOptions o, ref Redaction[] rs)
{
    if (!o.enabled) return v;
    final switch (v.type)
    {
        case JSONType.string:
            auto m = maskSecrets(v.str, o);
            rs ~= m.redactions;
            return m.redactions.length ? JSONValue(m.text) : v;
        case JSONType.object:
            JSONValue[string] r;
            foreach (k, x; v.objectNoRef) r[k] = maskJson(x, o, rs);
            return JSONValue(r);
        case JSONType.array:
            JSONValue[] r;
            foreach (x; v.arrayNoRef) r ~= maskJson(x, o, rs);
            return JSONValue(r);
        case JSONType.null_, JSONType.integer, JSONType.uinteger, JSONType.float_, JSONType.true_, JSONType.false_:
            return v;
    }
}

// ---- detectors ----

private string mark(string kind) pure nothrow { return "[redacted:" ~ kind ~ "]"; }

/// grep's `path:12:` / `path:12-` line decoration as a regex. The path may
/// hold spaces (`dir with spaces/a.yaml:3:`), not a tab or a colon, and
/// doesn't start with whitespace, so an indented `key:2024-x` is not one.
private enum grepPrefix = `[^\s:][^\t\r\n:]*:[0-9]+[:-]`;

/// Replace each match of `r` in `text` with `fn(match)`; a null return keeps
/// the match as it is. Positions come from `pre`, so no pointer arithmetic.
private string substitute(string text, Regex!char r, scope string delegate(Captures!string) @safe fn)
{
    Appender!string o;
    size_t pos;
    bool changed;
    foreach (c; matchAll(text, r))
    {
        auto start = c.pre.length;
        auto end = start + c.hit.length;
        if (start < pos) continue;
        auto rep = fn(c);
        if (rep is null) continue;
        o ~= text[pos .. start];
        o ~= rep;
        pos = end;
        changed = true;
    }
    if (!changed) return text;
    o ~= text[pos .. $];
    return o.data;
}

/// The lines of a multiline known value that are masked on their own, so
/// output that prefixes each line (read_file's numbers, grep's
/// `path:line:`) can't show them (issue #491). Public lines (blank,
/// indentation, PEM armor, ordinary words, allow-listed text) are skipped:
/// they would mask unrelated text everywhere. Shared by the session masker
/// and bash's streaming pass so both see the same forms.
string[] multilineForms(string value, const(string)[] allow) pure
{
    import std.algorithm : splitter;
    import std.string : indexOf;
    string[] forms;
    if (value.indexOf('\n') < 0) return forms;
    foreach (line; value.splitter('\n'))
    {
        import std.ascii : isDigit;
        line = line.strip;
        // A digit-only line of a declared secret (a recovery code) is
        // secret material, though ordinaryValue calls numbers public.
        immutable numeric = line.all!isDigit;
        if (line.length < minKnownLength || line.startsWith("-----")
            || (!numeric && ordinaryValue(line, true)) || allow.canFind(line)) continue;
        forms ~= line;
    }
    return forms;
}

unittest
{
    auto f = multilineForms("-----BEGIN X-----\nQz7vLm2pXw9tR4abc\n\n  \n-----END X-----", null);
    assert(f == ["Qz7vLm2pXw9tR4abc"]);
    assert(multilineForms("Qz7vLm2pXw9tR4abc", null).length == 0);
    assert(multilineForms("a\nQz7vLm2pXw9tR4abc", ["Qz7vLm2pXw9tR4abc"]).length == 0);
    // Recovery codes: digit-only lines are kept (issue #491).
    assert(multilineForms("4829175036\n1234\n9017264583", null) == ["4829175036", "9017264583"]);
}

/// Offsets where a tool cut a line: just before ` [line truncated]`, and the
/// end of the text (a byte-capped read). A known value's prefix ending at one
/// of these was cut there, so it is masked even when short.
private size_t[] truncationBoundaries(string text) pure nothrow
{
    import std.string : indexOf;
    enum marker = " [line truncated]";
    size_t[] r;
    for (size_t from = 0;;)
    {
        const at = text[from .. $].indexOf(marker);
        if (at < 0) break;
        r ~= from + at;
        from += at + 1;
    }
    r ~= text.length;
    return r;
}

/// The KMP failure table of `f`, built once per form so every truncation
/// boundary reuses it instead of allocating its own.
size_t[] failureTable(const(char)[] f) pure nothrow
{
    auto fail = new size_t[f.length];
    for (size_t i = 1, k = 0; i < f.length; ++i)
    {
        while (k && f[i] != f[k]) k = fail[k - 1];
        if (f[i] == f[k]) ++k;
        fail[i] = k;
    }
    return fail;
}

/// The length of the longest prefix of `f` that `window` ends with, found
/// in one linear KMP pass rather than by trying every length.
size_t longestPrefixEndingAt(const(char)[] window, const(char)[] f) pure nothrow
{
    return longestPrefixEndingAt(window, f, failureTable(f));
}

/// Same, with `fail` = `failureTable(f)` precomputed by the caller.
size_t longestPrefixEndingAt(const(char)[] window, const(char)[] f, const(size_t)[] fail) pure nothrow
in (fail.length == f.length)
{
    if (!f.length) return 0;
    size_t k;
    foreach (c; window)
    {
        while (k && (k == f.length || c != f[k])) k = fail[k - 1];
        if (c == f[k]) ++k;
    }
    return k;
}

/// How far `text` keeps matching `f` from its start, rounded back to a
/// UTF-8 character boundary so replacing that range never leaves an
/// orphan continuation byte (a full match is kept whole).
size_t extendedPrefix(T)(const(T)[] text, const(T)[] f) pure nothrow
{
    size_t n;
    while (n < text.length && n < f.length && text[n] == f[n]) ++n;
    if (n < f.length)
        while (n && n < text.length && (text[n] & 0xC0) == 0x80) --n;
    return n;
}

unittest
{
    assert(longestPrefixEndingAt("xxabcab", "abcabd") == 5);
    assert(longestPrefixEndingAt("zzz", "abc") == 0);
    assert(longestPrefixEndingAt("aaaa", "aaab") == 3);
    // A precomputed table gives the same answer across many windows.
    const t = failureTable("abcabd");
    assert(longestPrefixEndingAt("xxabcab", "abcabd", t) == 5);
    assert(longestPrefixEndingAt("abca", "abcabd", t) == 4);
    assert(longestPrefixEndingAt("zz", "abcabd", t) == 0);
    // A shared lead byte of differing multibyte characters is not kept.
    assert(extendedPrefix("ab\u00EAz", "ab\u00E9") == 2);
    assert(extendedPrefix("ab\u00E9z", "ab\u00E9") == 4);
    assert(extendedPrefix("abq", "abc") == 2);
}

private void maskKnown(ref Masked m, const ref MaskOptions o)
{
    import std.base64 : Base64;
    import std.algorithm : splitter;
    import std.string : indexOf, representation;
    import std.uri : encodeComponent;
    // Every occurrence of every form is found in the original text and
    // overlapping ranges are merged before any marker goes in: replacing
    // one value first would hide a longer one that contains or overlaps it,
    // leaving the rest of it exposed.
    static struct Hit { size_t start, end; string name; }
    Hit[] hits;
    const boundaries = truncationBoundaries(m.text);
    foreach (ref k; o.known)
    {
        immutable minLen = k.name.startsWith(recordLocalPrefix) ? minRecordLength : minKnownLength;
        if (k.value.length < minLen || o.allow.canFind(k.value)) continue;
        string[] forms = [k.value];
        forms ~= Base64.encode(k.value.representation).idup;
        auto url = encodeComponent(k.value);
        if (url != k.value) forms ~= url;
        if (o.fragments && k.value.length >= minFragmentSource)
        {
            const half = k.value.length / 2;
            forms ~= [k.value[0 .. half], k.value[half .. $]];
        }
        // A multiline value is also masked line by line: a tool that
        // prefixes each line (read_file's numbers, grep's `path:line:`)
        // breaks the whole value apart, which would leave every line
        // shown (issue #491).
        forms ~= multilineForms(k.value, o.allow);
        foreach (f; forms)
            for (size_t from = 0;;)
            {
                auto at = m.text[from .. $].indexOf(f);
                if (at < 0) break;
                hits ~= Hit(from + at, from + at + f.length, k.name);
                from += at + 1;
            }
        // A tool that truncates long lines (read_file at 2,000 bytes) shows
        // only a prefix of a long value or line, which no full form matches.
        // Find a long prefix and extend the hit as far as the text keeps
        // matching, so the whole visible part is masked (issue #491).
        // Every whole form counts (Base64 grows a value by 4/3, so its form
        // passes the line cap first); the half-value fragments do not.
        string[] longParts = [k.value];
        longParts ~= Base64.encode(k.value.representation).idup;
        if (url != k.value) longParts ~= url;
        longParts ~= multilineForms(k.value, o.allow);
        foreach (f; longParts)
        {
            // A value that starts late on a long line is cut after only a
            // few bytes: a prefix of minKnownLength or more that ends right
            // at a truncation boundary is masked too.
            // One failure table per form, shared by every boundary.
            const fail = boundaries.length ? failureTable(f) : null;
            foreach (b; boundaries)
            {
                const n = longestPrefixEndingAt(m.text[saturatingSub(b, f.length - 1) .. b], f, fail);
                if (n >= minKnownLength) hits ~= Hit(b - n, b, k.name);
            }
            if (f.length <= truncatedPrefixLength) continue;
            const head = f[0 .. truncatedPrefixLength];
            for (size_t from = 0;;)
            {
                auto at = m.text[from .. $].indexOf(head);
                if (at < 0) break;
                const start = from + at;
                hits ~= Hit(start, start + extendedPrefix(m.text[start .. $], f), k.name);
                from = start + 1;
            }
        }
    }
    if (!hits.length) return;
    hits.sort!((a, b) => a.start < b.start || (a.start == b.start && a.end > b.end));
    Appender!string o2;
    size_t pos;
    for (size_t i = 0; i < hits.length;)
    {
        auto start = hits[i].start, end = hits[i].end;
        auto name = hits[i].name;
        for (++i; i < hits.length && hits[i].start < end; ++i)
            if (hits[i].end > end) end = hits[i].end;
        o2 ~= m.text[pos .. start];
        o2 ~= mark(name);
        pos = end;
        m.redactions ~= Redaction("known_value", name);
    }
    o2 ~= m.text[pos .. $];
    m.text = o2.data;
}

private void maskShapes(ref Masked m, const ref MaskOptions o)
{
    // A PEM private key block, whole, or a truncated one to the end of the
    // text, in one pass so an allow-listed block is kept whole and never
    // swallowed by the truncated form.
    m.text = substitute(m.text, re(`-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----(?:[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----|[\s\S]*)`),
        (Captures!string c) {
            if (o.allow.canFind(c.hit) || o.allow.canFind(c.hit.strip)) return null;
            m.redactions ~= Redaction("token_shape", "private_key");
            learnPem(m, c.hit);
            return mark("private_key");
        });
    // A headless PEM tail: a paged read or a truncated tail that starts
    // inside a key block. Only a prefix made solely of base64 lines counts
    // as key material, so code or prose that names an END marker is kept.
    if (m.text.canFind("PRIVATE KEY-----"))
    m.text = substitute(m.text, re(`^(?:[ \t]*(?:[0-9]+\t)?[ \t]*[A-Za-z0-9+/=]*[ \t]*\r?\n)*(?:[ \t]*[0-9]+\t)?[ \t]*-----END [A-Z0-9 ]*PRIVATE KEY-----`),
        (Captures!string c) {
            if (o.allow.canFind(c.hit) || o.allow.canFind(c.hit.strip)) return null;
            m.redactions ~= Redaction("token_shape", "private_key");
            learnPem(m, c.hit);
            return mark("private_key");
        });
    foreach (ref s; secretShapes)
    {
        auto slug = s.slug;
        m.text = substitute(m.text, re(s.pattern), (Captures!string c) {
            if (o.allow.canFind(c.hit)) return null;
            m.redactions ~= Redaction("token_shape", slug);
            m.learned ~= c.hit;
            return mark(slug);
        });
    }
}

private void maskKeyNames(ref Masked m, const ref MaskOptions o)
{
    // Only lines that mention a secret-ish word go through the regexes: a
    // build log of megabytes would otherwise cost a second per result.
    import std.string : lineSplitter, KeepTerminator;
    Appender!string all;
    size_t pos, done; // bytes read so far; bytes already copied into `all`
    bool changed;
    // A YAML block scalar under a secret key (`password: |-`): its
    // indented lines are the value, though no key is on them.
    string blockKind; // the key's slug while inside one, else null
    size_t blockIndent; // the key line's indent
    bool blockCounted; // the open block's redaction is recorded
    string blockPath; // grep's path on the key line, else null
    bool blockPlain; // the key line has no value: a plain scalar may follow
    string tomlDelim; // inside a secret TOML multi-line string: its closing delimiter
    foreach (line; m.text.lineSplitter!(KeepTerminator.yes))
    {
        const start = pos;
        pos += line.length;
        string masked = line;
        // grep output moving on to another file ends the block.
        if (blockKind.length && blockPath.length && grepPath(line) != blockPath) blockKind = null;
        if (blockKind.length && tomlDelim.length)
        {
            // A TOML multi-line string: each line is masked up to the delimiter.
            import std.string : indexOf, stripRight;
            const p = toolPrefix(line);
            auto content = line[p .. $];
            const d = content.indexOf(tomlDelim);
            const size_t end = d >= 0 ? d : content.stripRight.length;
            if (end)
            {
                masked = line[0 .. p] ~ mark(blockKind) ~ content[end .. $];
                if (content[0 .. end].strip.length) m.learned ~= content[0 .. end].strip;
            }
            if (masked !is line && !blockCounted) { m.redactions ~= Redaction("key_name", blockKind); blockCounted = true; }
            if (d >= 0) { blockKind = null; tomlDelim = null; }
            if (masked is line) continue;
            all ~= m.text[done .. start];
            all ~= masked;
            done = pos;
            changed = true;
            continue;
        }
        // `password:` with its value on the next lines: a plain scalar is
        // masked, a nested mapping or sequence goes through the key pass.
        // A comment line between `password:` and its value keeps it pending.
        if (blockKind.length && blockPlain && line[toolPrefix(line) .. $].strip.startsWith("#"))
            continue;
        if (blockKind.length && blockPlain && line[toolPrefix(line) .. $].strip.length)
        {
            blockPlain = false;
            if (yamlStructural(line[toolPrefix(line) .. $])) blockKind = null;
        }
        if (blockKind.length)
        {
            masked = blockLine(line, blockIndent, blockKind, o);
            // The block's lines are the value: remember each.
            if (masked !is null && masked !is line && line[toolPrefix(line) .. $].strip.length)
                m.learned ~= line[toolPrefix(line) .. $].strip;
            if (masked is null) blockKind = null;
            else if (masked !is line && !blockCounted)
            {
                m.redactions ~= Redaction("key_name", blockKind);
                blockCounted = true;
            }
        }
        if (!blockKind.length)
        {
            if (!mightHoldKeyedSecret(line, o.extraKeys)) continue;
            masked = maskKeyNamesIn(line, m, o);
            blockKind = blockScalarKey(line, o.extraKeys, blockIndent, blockPlain);
            blockCounted = false;
            tomlDelim = null;
            if (!blockKind.length)
            {
                import std.string : stripRight;
                auto d = tomlMultilineOpen(stripTrailingWs(line[toolPrefix(line) .. $].stripRight("\n")));
                const k = leadingKey(line, true);
                if (d.length && namesSecret(k, o.extraKeys))
                {
                    blockKind = slug(k);
                    tomlDelim = d;
                    blockCounted = false;
                    // Text after the opening delimiter is already value.
                    import std.string : indexOf, stripRight;
                    const at = masked.indexOf(d);
                    if (at >= 0 && masked[at + 3 .. $].strip.length)
                    {
                        auto rest = masked[at + 3 .. $];
                        m.learned ~= rest.strip;
                        masked = masked[0 .. at + 3] ~ mark(blockKind) ~ rest[rest.stripRight.length .. $];
                        m.redactions ~= Redaction("key_name", blockKind);
                        blockCounted = true;
                    }
                }
            }
            blockPath = grepPath(line);
        }
        if (masked is line) continue;
        all ~= m.text[done .. start];
        all ~= masked;
        done = pos;
        changed = true;
    }
    if (changed)
    {
        all ~= m.text[done .. $];
        m.text = all.data;
    }
    // JSON whose value starts on a later line than its key: the per-line
    // pass sees the key and the value apart.
    if (mayHoldSplitJson(m.text, o.extraKeys))
        m.text = substitute(m.text, re(`("((?:[^"\\\n]|\\.){1,80})"(?:[ \t\r]*\n(?:[ \t]*[0-9]+\t|` ~ grepPrefix ~ `)?)*[ \t]*:?(?:[ \t\r]*\n(?:[ \t]*[0-9]+\t|` ~ grepPrefix ~ `)?)*\s*)("(?:[^"\\\n]|\\.)*")`),
            (Captures!string c) {
                if (!namesSecret(c[2], o.extraKeys)) return null;
                auto v = c[3][1 .. $ - 1];
                if (ordinaryValue(v, true) || o.allow.canFind(v)) return null;
                m.redactions ~= Redaction("key_name", slug(c[2]));
                noteLearned(m, v, true);
                return c[1] ~ `"` ~ mark(slug(c[2])) ~ `"`;
            });
}

/// Whether `line` mentions a word a secret's key or header contains (a cheap,
/// case-insensitive scan before the regexes).
private bool mightHoldKeyedSecret(string line, const string[] extra) pure
{
    static immutable stems = ["tok", "secret", "pass", "pwd", "key", "auth", "cred", "cookie", "://"];
    foreach (s; stems)
        if (hasCI(line, s)) return true;
    foreach (e; extra)
        if (hasCI(line, e)) return true;
    return false;
}

/// The slug of the secret key a YAML block scalar header (`password: |-`,
/// `token: >`) names, with the line's indent (after a tool decoration) in
/// `indent`; null for any other line.
private string blockScalarKey(string line, const string[] extra, out size_t indent, out bool plain)
{
    import std.string : stripRight;
    auto c = matchFirst(line.stripRight, re(`^(?:[ \t]*[0-9]+\t|` ~ grepPrefix ~ `)?(?:\+|-(?=[^\s-]))?([ \t]*(?:-[ \t]+)?)["']?([A-Za-z_][A-Za-z0-9_.-]*)["']?[ \t]*:(?:[ \t]*([|>][1-9]?[+-]?[1-9]?))?(?:[ \t]+#[^\r\n]*)?$`));
    if (c.empty || !namesSecret(c[2], extra)) return null;
    plain = !c[3].length;
    // `"token":` alone is JSON: the split-JSON pass masks its value.
    if (plain && line.canFind(`"`)) return null;
    // The key's column after any diff marker: a sequence entry's `- `
    // counts, so its sibling fields (`  host:`) end the block.
    indent = c[1].length;
    return slug(c[2]);
}

/// Follows the YAML block scalars (`key: |`, `key: >-`) of a raw file read
/// line by line, whatever the key. A tool that shows only part of a file (a
/// page, a grep hit) feeds every line before it so it can show the open
/// block's header as context: the masker sees one value's lines only after
/// its key line, so a page or a hit that starts inside a `password: |` block
/// would otherwise reach the model unmasked.
struct BlockTracker
{
    private string header_; // the context line (a copy): an open block's key line or a pending JSON key, else null
    private size_t headerNo_; // its 1-based line number
    private size_t indent_; // an open block's logical indent
    private size_t lineNo_;
    private bool jsonPending_; // header_ is a JSON key line whose value hasn't come yet
    private bool jsonValue_; // the last line fed was that value
    private bool plainPending_; // header_ is a `key:` line with no value whose first content line is unseen
    private string pem_; // an open PEM private key's BEGIN line (a copy), else null
    private bool jsonKeyOnly_; // header_ is a bare JSON key line (`"token"`) whose colon hasn't come yet
    private string tomlDelim_; // header_ opens a TOML multi-line string closed by this delimiter, else null
    private size_t pemNo_; // its 1-based line number

    /// Feed the next raw line (without its terminator). Returns whether it
    /// needs `header` as context: a content line of an open block (not the
    /// header itself), or the line holding a JSON key's value when the key
    /// (`"token":`) ended the line before it (blank lines between count too).
    bool feed(const(char)[] line)
    {
        ++lineNo_;
        import std.algorithm.searching : canFind;
        // A PEM private key: its lines need the BEGIN line as context, so a
        // page or grep hit inside one is masked; the END line closes it.
        if (pem_.length)
        {
            if (line.canFind("-----END ") && line.canFind("PRIVATE KEY-----")) { pem_ = null; return false; }
            // Only base64, a PEM header (`Proc-Type:`) or a blank line keeps
            // it open: code that merely mentions a BEGIN marker must not
            // make every later line look like key material.
            if (!matchFirst(line, re(`^\s*(?:[A-Za-z0-9+/=]*|[A-Za-z-]+: .*)\s*$`)).empty) return true;
            pem_ = null;
        }
        else if (!header_.length && !matchFirst(line, re(`^\s*-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----\s*$`)).empty)
        {
            pem_ = line.idup;
            pemNo_ = lineNo_;
            return false;
        }
        auto body_ = stripTrailingWs(line);
        // A TOML multi-line string (`api_key = """`): every line up to and
        // including the closing delimiter is the value.
        if (tomlDelim_.length)
        {
            import std.string : indexOf;
            // The closing line still needs the header as context (a grep hit
            // on it alone): drop it on the next feed, like a JSON value.
            if (body_.indexOf(tomlDelim_) >= 0) { tomlDelim_ = null; jsonValue_ = true; }
            return true;
        }
        if (jsonValue_) { jsonValue_ = false; header_ = null; }
        if (jsonPending_)
        {
            if (!body_.length) return true;
            import std.string : stripLeft;
            auto t = body_.stripLeft;
            if (jsonKeyOnly_ && (!t.length || t[0] != ':'))
            {
                // No colon next: the quoted word was an array item, not a key.
                jsonPending_ = jsonKeyOnly_ = false;
                header_ = null;
            }
            else
            {
                const colonOnly = jsonKeyOnly_ && !t[1 .. $].strip.length;
                jsonKeyOnly_ = false;
                // The colon alone: the value is still to come.
                if (colonOnly) return true;
                jsonPending_ = false;
                jsonValue_ = true;
                return true;
            }
        }
        if (header_.length)
        {
            if (!body_.length) return true;
            // A comment before a pending plain value keeps it pending.
            if (plainPending_ && body_.strip.startsWith("#")) return true;
            size_t i;
            while (i < body_.length && (body_[i] == ' ' || body_[i] == '	')) ++i;
            if (i > indent_ && !(plainPending_ && yamlStructural(body_)))
            {
                plainPending_ = false;
                return true;
            }
            header_ = null;
            plainPending_ = false;
        }
        size_t ind;
        bool plain;
        if (isBlockHeader(line, ind, plain))
        {
            header_ = line.idup;
            headerNo_ = lineNo_;
            indent_ = ind;
            plainPending_ = plain;
        }
        else if (isJsonKeyLine(body_) || isBareJsonKey(body_))
        {
            header_ = line.idup;
            headerNo_ = lineNo_;
            jsonPending_ = true;
            jsonKeyOnly_ = body_[$ - 1] != ':';
        }
        else
        {
            auto d = tomlMultilineOpen(body_);
            if (d.length)
            {
                header_ = line.idup;
                headerNo_ = lineNo_;
                tomlDelim_ = d;
            }
        }
        return false;
    }

    /// The context line (an open block's key line, or a JSON key line whose
    /// value is pending or was just fed), or null when there is none.
    string header() const pure nothrow @nogc { return pem_.length ? pem_ : header_; }
    /// The context line's number (1-based); meaningful only when `header` is set.
    size_t headerNo() const pure nothrow @nogc { return pem_.length ? pemNo_ : headerNo_; }
    /// Whether the context is an open YAML block (it can span many lines and
    /// ends at a line `feed` reports false for).
    bool inBlock() const pure nothrow @nogc { return pem_.length || (header_.length && !jsonPending_ && !jsonValue_); }
}

/// Whether a raw line is only a JSON key (`  "token"`), its colon and value
/// on later lines.
private bool isBareJsonKey(const(char)[] body_)
{
    if (!body_.length || body_[$ - 1] != '"') return false;
    return !matchFirst(body_, re(`^[ \t]*"(?:[^"\\]|\\.){1,80}"$`)).empty;
}

/// The closing delimiter (three double or single quotes) when `body_`
/// opens a TOML multi-line string under a key (`api_key = """` with no
/// closing delimiter later on the line), else null.
private string tomlMultilineOpen(const(char)[] body_)
{
    import std.string : indexOf;
    auto c = matchFirst(body_, re(`^[ \t]*[+-]?[ \t]*["']?[A-Za-z_][A-Za-z0-9_.-]*["']?[ \t]*=[ \t]*("""|''')(.*)$`));
    if (c.empty) return null;
    string d = c[1][0] == '"' ? `"""` : "'''";
    return c[2].indexOf(d) >= 0 ? null : d;
}

/// Whether a raw line ends with a JSON key and its colon (`  "token":`), the
/// value following on a later line.
private bool isJsonKeyLine(const(char)[] body_)
{
    if (!body_.length || body_[$ - 1] != ':') return false;
    return !matchFirst(body_, re(`"(?:[^"\\]|\\.){1,80}"[ \t]*:$`)).empty;
}

private const(char)[] stripTrailingWs(const(char)[] s) pure nothrow @nogc
{
    while (s.length && (s[$ - 1] == ' ' || s[$ - 1] == '\t' || s[$ - 1] == '\r')) s = s[0 .. $ - 1];
    return s;
}

/// Whether raw `line` opens a YAML block scalar under any key, with the
/// key's logical indent (a sequence entry's `- ` counts) in `indent`.
private bool isBlockHeader(const(char)[] line, out size_t indent, out bool plain)
{
    import std.string : indexOf;
    // A cheap check before the regex: every header has `|`, `>` or `:`.
    if (line.indexOf(':') < 0) return false;
    auto c = matchFirst(stripTrailingWs(line), re(`^([ \t]*(?:-[ \t]+)?)["']?[A-Za-z_][A-Za-z0-9_.-]*["']?[ \t]*:(?:[ \t]*([|>][1-9]?[+-]?[1-9]?))?(?:[ \t]+#.*)?$`));
    if (c.empty) return false;
    indent = c[1].length;
    plain = !c[2].length;
    // `"token":` alone is JSON, followed by `isJsonKeyLine`.
    return !(plain && line.canFind('"'));
}

/// Whether `s`, the first content line under a `key:` with no value, is
/// YAML structure (a mapping entry, a sequence entry, a flow collection, a
/// comment, an anchor, alias or tag) rather than a plain scalar value.
private bool yamlStructural(const(char)[] s)
{
    import std.string : strip;
    auto t = s.strip;
    if (t.length && t[0] == '+') t = t[1 .. $].strip; // a diff's added line
    if (!t.length) return false;
    if (t == "-" || (t.length > 1 && t[0] == '-' && (t[1] == ' ' || t[1] == '\t'))) return true;
    if ("{[#&*!|>".canFind(t[0])) return true;
    return !matchFirst(t, re(`^["']?[^\s"':]+["']?[ \t]*:(?:[ \t]|$)`)).empty;
}

/// `line` inside a secret block scalar whose key line is indented
/// `indent`: masked when indented deeper, itself when blank, or null when
/// it ends the block. Every content line is masked, short ones too: each
/// is a fragment of one value.
private string blockLine(string line, size_t indent, string kind, const ref MaskOptions o)
{
    import std.string : stripRight;
    auto p = toolPrefix(line);
    auto content = line[p .. $];
    auto body_ = content.stripRight;
    if (!body_.strip.length) return line;
    size_t i;
    while (i < body_.length && (body_[i] == ' ' || body_[i] == '\t')) ++i;
    // A unified diff's marker before the indent (`+  q8Zr…`): not part of
    // the logical indent, as in `blockScalarKey`.
    size_t marker;
    if (i == 0 && body_.length > 1 && (body_[0] == '+' || body_[0] == '-'))
    {
        marker = 1;
        for (i = 1; i < body_.length && (body_[i] == ' ' || body_[i] == '\t');) ++i;
    }
    if (i - marker <= indent) return null;
    if (o.allow.canFind(body_[i .. $])) return line;
    return line[0 .. p + i] ~ mark(kind) ~ content[body_.length .. $];
}

/// The key a `key: value` / `key = value` line starts with (after indent,
/// `export `, a YAML `- ` or a `curl -v` `< `/`> `), or null: a cheap check
/// before the line regex.
private string leadingKey(string line, bool skipToolPrefix = false) pure nothrow @nogc
{
    size_t i;
    void ws() { while (i < line.length && (line[i] == ' ' || line[i] == '\t')) ++i; }
    if (skipToolPrefix) i = toolPrefix(line);
    // A unified diff's `+`/`-` line marker (`+DB_PASSWORD=…`, `-password: …`).
    // `+` always is one; `- ` is a YAML sequence entry, handled below.
    if (i + 1 < line.length && (line[i] == '+' || (line[i] == '-' && line[i + 1] != ' ' && line[i + 1] != '-'))) ++i;
    ws();
    if (line.length >= i + 7 && line[i .. i + 7] == "export ") { i += 7; ws(); }
    else if (i + 1 < line.length && (line[i] == '-' || line[i] == '<' || line[i] == '>') && line[i + 1] == ' ') { i += 2; ws(); }
    if (i < line.length && (line[i] == '"' || line[i] == '\'')) ++i;
    const start = i;
    while (i < line.length && (isAlphaNum(line[i]) || line[i] == '_' || line[i] == '.' || line[i] == '-')) ++i;
    return line[start .. i];
}

/// The length of a tool's line decoration on `line`: read_file's
/// `   12\t` or grep's `path:12:` (`path:12-` for context), else 0.
private size_t toolPrefix(string line) pure nothrow @nogc
{
    size_t i;
    while (i < line.length && line[i] == ' ') ++i;
    auto d = i;
    while (i < line.length && isDigit(line[i])) ++i;
    if (i > d && i < line.length && line[i] == '\t') return i + 1;
    // grep's `path:12:`; the path may hold spaces but no tab or colon, and
    // doesn't start with whitespace (as `grepPrefix`).
    i = 0;
    if (!line.length || line[0] == ' ' || line[0] == '\t') return 0;
    while (i < line.length && line[i] != ':' && line[i] != '\t' && line[i] != '\r' && line[i] != '\n') ++i;
    if (i == 0 || i >= line.length || line[i] != ':') return 0;
    d = ++i;
    while (i < line.length && isDigit(line[i])) ++i;
    return i > d && i < line.length && (line[i] == ':' || line[i] == '-') ? i + 1 : 0;
}

/// The path of grep's `path:12:` decoration on `line`, or null when the line
/// has none (read_file's `   12\t` has no path).
private string grepPath(string line) pure nothrow @nogc
{
    auto p = toolPrefix(line);
    if (!p || line[p - 1] == '\t') return null;
    size_t i = p - 1; // the `:`/`-` after the number
    while (i > 0 && line[i - 1] != ':') --i;
    return i ? line[0 .. i - 1] : null;
}

/// Whether `v` is exactly one redaction marker (`[redacted:kind]`): a value
/// already masked, as opposed to one that merely contains a masked part.
bool isRedactionMark(string v) pure nothrow @nogc
{
    enum open = "[redacted:";
    if (v.length <= open.length + 1 || v[0 .. open.length] != open || v[$ - 1] != ']') return false;
    foreach (ch; v[open.length .. $ - 1])
        if (ch == ']' || ch == '[') return false;
    return true;
}

/// Whether `hay` contains `needle`, ASCII case-insensitively, without
/// allocating.
private bool hasCI(string hay, string needle) pure nothrow @nogc
{
    import std.ascii : toLower;
    if (!needle.length) return true;
    if (hay.length < needle.length) return false;
    const first = toLower(needle[0]);
    outer: foreach (i; 0 .. hay.length - needle.length + 1)
    {
        if (toLower(hay[i]) != first) continue;
        foreach (j; 1 .. needle.length)
            if (toLower(hay[i + j]) != toLower(needle[j])) continue outer;
        return true;
    }
    return false;
}

private string maskKeyNamesIn(string text, ref Masked m, const ref MaskOptions o)
{
    // Masks group `v` of a (prefix, value, suffix) match when the value is
    // not ordinary; `kind` names it.
    // `literal`: the value is a literal even unquoted (a URL password), so
    // the code and YAML-syntax exemptions don't apply.
    // `shellLike`: a shell, .env or CLI assignment (`DB_PASSWORD=x`,
    // `--password=x`), whose value is a literal too, except a call.
    string keep(Captures!string c, string kind, string value, string prefix, string suffix, bool literal = false,
        bool shellLike = false)
    {
        auto bare = unquote(value);
        auto sv = value.strip;
        const quoted = literal || shellLike || (sv.length >= 2 && (sv[0] == '"' || sv[0] == '\'') && sv[$ - 1] == sv[0]);
        if (ordinaryValue(bare, quoted) || o.allow.canFind(bare)) return null;
        // `Bearer <token>`: an allowed token stays allowed behind its scheme.
        {
            import std.string : lastIndexOf;
            import std.uni : toLower;
            const sp = bare.lastIndexOf(' ');
            if (sp >= 0 && ["bearer", "basic", "token", "digest", "bot"].canFind(bare[0 .. sp].strip.toLower)
                    && o.allow.canFind(bare[sp + 1 .. $])) return null;
        }
        // A call (`$(cmd)`), only unquoted: a quoted value is a literal.
        const explicitlyQuoted = sv.length >= 2 && (sv[0] == '"' || sv[0] == '\'') && sv[$ - 1] == sv[0];
        // The assignment regex stops before a `)`; restore it only when it
        // really follows, so an incomplete `abc(q8Zr` or `x$(q8Zr` is no call.
        if (shellLike && !explicitlyQuoted)
        {
            // The value regex keeps a `)` that more value text follows, so
            // only closers ending the value are left: try each count of them.
            const after = suffix.length ? suffix : c.post;
            size_t closers;
            while (closers < after.length && after[closers] == ')') ++closers;
            // Only the count that balances the value can make a call:
            // check it alone, not every prefix (quadratic on a long run).
            size_t opens, shut;
            foreach (ch; bare) { if (ch == '(') ++opens; else if (ch == ')') ++shut; }
            const need = opens.saturatingSub(shut);
            foreach (k; need ? [size_t(0), need] : [size_t(0)])
            {
                if (k > closers) continue;
                const full = k ? bare ~ after[0 .. k] : bare;
                if ((full.canFind("$(") && balancedParens(full)) || looksLikeCall(full)) return null;
            }
        }
        m.redactions ~= Redaction("key_name", kind);
        {
            // The credential itself, without its scheme (`Bearer x` → `x`).
            import std.string : lastIndexOf;
            const sp = bare.lastIndexOf(' ');
            noteLearned(m, sp >= 0 && ["bearer", "basic", "token", "digest", "bot"].canFind(bare[0 .. sp].strip.toLower)
                ? bare[sp + 1 .. $] : bare, sv.length && sv[0] == '"');
        }
        // Keep the quotes, so JSON and shell syntax stay valid.
        auto q = value.length >= 2 && (value[0] == '"' || value[0] == '\'') && value[$ - 1] == value[0];
        return prefix ~ (q ? value[0 .. 1] ~ mark(kind) ~ value[0 .. 1] : mark(kind)) ~ suffix;
    }
    // HTTP headers: the credential after the scheme; a cookie, whole.
    if (hasCI(text, "authorization"))
    text = substitute(text, re(`(?i)(\b(?:proxy-)?authorization\s*:\s*(?:(?:bearer|basic|token|digest|bot)\s+)?)([^\s"',]+)`),
        (Captures!string c) => keep(c, "authorization", c[2], c[1], "", true));
    if (hasCI(text, "cookie"))
    text = substitute(text, re(`(?i)(\b(?:set-)?cookie\s*:\s*)((?:"[^"\r\n]*"|'[^'\r\n]*'|[^\r\n"'])+)`),
        (Captures!string c) => keep(c, "cookie", c[2].strip, c[1], c[2][c[2].strip.length .. $]));
    // A URL's password: scheme://user:PASS@host.
    if (hasCI(text, "://"))
    text = substitute(text, re(`([A-Za-z][A-Za-z0-9+.-]*://[^\s/:@"']*:)([^\s/@"']+)(@)`),
        (Captures!string c) => keep(c, "url_password", c[2], c[1], c[3], true));
    // JSON: "key": "value", nested or minified. A string a tool cut off
    // (`…`, `[line truncated]`, or the line's end: JSON strings never span
    // lines) is masked up to the cut.
    // The regex judges the separator: any whitespace before the colon.
    if (hasCI(text, `"`) && hasCI(text, ":"))
    text = substitute(text, re(`("((?:[^"\\\n]|\\.){1,80})"\s*:\s*)("(?:[^"\\\n]|\\.)*"|"(?:[^"\\\r\n]|\\.)*?(?=…|\s\[line truncated\]|\r?\n|$))`),
        (Captures!string c) => namesSecret(c[2], o.extraKeys) ? keep(c, slug(c[2]), c[3], c[1], "") : null);
    // A YAML flow mapping entry (`{password: x}`, `{a: 1, token: "y"}`) or
    // a TOML inline table's (`db = { password = "x" }`).
    if (hasCI(text, "{"))
    text = substitute(text, re(`([{,][ \t]*["']?([A-Za-z_][A-Za-z0-9_.-]*)["']?[ \t]*(?::[ \t]+|=[ \t]*))("""(?:[^"\\]|\\[\s\S]|"(?!""))*"""|'''(?:[^']|'(?!''))*'''|"(?:[^"\\\n]|\\.)*"|'(?:[^'\n]|'')*'|[^,{}\r\n]*[^,{}\s])`),
        (Captures!string c) {
            if (!namesSecret(c[2], o.extraKeys)) return null;
            // A TOML multi-line string (`"""…"""`, `'''…'''`): judge and
            // mask its body, keeping all three quotes on each side.
            const v = c[3];
            if (v.length >= 6 && (v[0 .. 3] == `"""` || v[0 .. 3] == "'''"))
                return keep(c, slug(c[2]), v[2 .. $ - 2], c[1] ~ v[0 .. 2], v[$ - 2 .. $]);
            return keep(c, slug(c[2]), v, c[1], "");
        });
    // A line `key: value` / `key = value` / `export KEY=value` (YAML, INI,
    // TOML, .env, headers, `curl -v` lines).
    // Check both readings: `password:2024-x` looks like a grep decoration.
    if (namesSecret(leadingKey(text), o.extraKeys) || namesSecret(leadingKey(text, true), o.extraKeys))
    text = substitute(text, re(`(?m)^((?:[ \t]*[0-9]+\t|` ~ grepPrefix ~ `)?[ \t]*[+-]?[ \t]*(?:export[ \t]+|-[ \t]+|[<>][ \t]+)?["']?([A-Za-z_][A-Za-z0-9_.-]*)["']?[ \t]*[:=][ \t]*)("(?:[^"\\\r\n]|\\.)*"|'(?:[^'\r\n]|'')*'|[^\r\n]*?)([ \t]*(?:[ \t]#[^\r\n]*)?)$`),
        (Captures!string c) => namesSecret(c[2], o.extraKeys) && !isPwdPath(c[2], c[3])
            && !shellPrefixAssignment(c[1], c[2], c[3])
            ? keep(c, slug(c[2]), c[3], c[1], c[4], false, envAssignment(c[1], c[2])) : null);
    // An assignment inside a command line: `GITHUB_TOKEN=… cmd`, `--password=…`.
    if (hasCI(text, "="))
    text = substitute(text, re(`((?:^|[\s;&|(+])(?:--?)?([A-Za-z_][A-Za-z0-9_-]*)=)((?:"(?:[^"\\\n]|\\.)*"|'[^'\n]*'|[^\s;&|)'"]|\)+(?=[^\s;&|)]))+)`),
        (Captures!string c) => namesSecret(c[2], o.extraKeys) && !isPwdPath(c[2], c[3])
            ? keep(c, slug(c[2]), c[3], c[1], "", false, cliFlag(c[1], c[2]) || envAssignment(c[1], c[2])) : null);
    return text;
}

/// Whether a match's `prefix` ends a shell or .env assignment: an env-var
/// style key (`DB_PASSWORD`) and an `=` with no space before it, so its value
/// is a literal, not a source-code expression.
private bool envAssignment(string prefix, string key) pure
{
    import std.ascii : isUpper, isDigit;
    import std.string : stripRight;
    import std.regex : ctRegex, matchFirst;
    auto p = prefix.stripRight;
    if (!key.length || !p.endsWith(key ~ "=")) return false;
    // `export key=x` is a shell assignment whatever the key's case.
    if (!matchFirst(p, ctRegex!(`(?:^|[\s;&|(])export[ \t]+[A-Za-z_][A-Za-z0-9_.-]*=$`)).empty) return true;
    return !key[0].isDigit && key.all!(ch => ch.isUpper || ch.isDigit || ch == '_');
}

/// Whether a command-line match's `prefix` is a CLI flag (`--password=`,
/// `-token=`): its value is a literal.
private bool cliFlag(string prefix, string key) pure nothrow @nogc
{
    const at = prefix.length - key.length - 1; // the key's start
    return prefix.length > key.length + 1 && prefix[at - 1] == '-';
}

/// Whether a line match is a shell `KEY=value cmd args`: an env-var
/// style key (`[A-Z_][A-Z0-9_]*`), an `=` with no space around it, an
/// unquoted value and a next word that looks like a command (a path or a
/// lowercase program name). In shell only the first word is the value;
/// the rest is a command the assignment rule leaves intact. A properties
/// or .env line such as `password=correct horse battery` is not exempt.
private bool shellPrefixAssignment(string prefix, string key, string value) pure
{
    import std.string : stripRight;
    import std.ascii : isUpper, isDigit;
    import std.algorithm : all;
    auto p = prefix.stripRight(" \t");
    if (!p.endsWith("=") || p.length != prefix.length) return false;
    if (!key.length || key[0].isDigit || !key.all!(ch => ch.isUpper || ch.isDigit || ch == '_')) return false;
    if (value.length && (value[0] == '"' || value[0] == '\'' || value[0] == ' ' || value[0] == '\t')) return false;
    auto v = value.strip;
    size_t sp = 0;
    while (sp < v.length && v[sp] != ' ' && v[sp] != '\t') ++sp;
    if (sp == v.length) return false;
    auto rest = v[sp .. $].strip;
    size_t e = 0;
    while (e < rest.length && rest[e] != ' ' && rest[e] != '\t') ++e;
    auto cmd = rest[0 .. e];
    if (cmd.startsWith("/") || cmd.startsWith("./") || cmd.startsWith("../") || cmd.startsWith("~/")) return true;
    // Any lowercase word would do as a command, but then `printenv` output
    // like `DB_PASSWORD=correct horse battery` keeps most of a passphrase:
    // only a well-known program counts.
    return shellPrograms.canFind(cmd);
}

/// Programs commonly run with an env-var prefix (`TOKEN=… gh pr list`).
private static immutable shellPrograms = ["gh", "git", "curl", "wget", "npm", "npx", "node", "yarn", "pnpm", "bun",
    "deno", "python", "python3", "pip", "pip3", "uv", "ruby", "bundle", "go", "cargo", "make", "docker", "kubectl",
    "helm", "terraform", "aws", "gcloud", "az", "dub", "ldc2", "dmd", "env", "sh", "bash", "zsh", "exec", "sudo",
    "java", "mvn", "gradle", "dotnet", "psql", "mysql", "redis-cli", "ssh", "scp", "rsync", "c8ctl", "nano-coder"];

/// Whether `text` may hold a JSON key whose value starts on a later line:
/// some line that names a secret ends with a quote or a colon.
private bool mayHoldSplitJson(string text, const string[] extra) pure
{
    import std.string : lineSplitter, stripRight;
    foreach (line; text.lineSplitter)
    {
        auto t = line.stripRight;
        if (t.length && (t[$ - 1] == ':' || t[$ - 1] == '"') && mightHoldKeyedSecret(t, extra)) return true;
    }
    return false;
}

// ---- key names ----

/// Single words that name a secret.
private static immutable secretWords = ["token", "tokens", "secret", "secrets", "password", "passwords", "passwd",
    "pwd", "passphrase", "apikey", "auth", "authorization", "credential", "credentials", "privatekey",
    "clientsecret", "accesskey", "sessionkey", "cookie"];
/// Word pairs that name a secret.
private static immutable secretPairs = ["api key", "private key", "client secret", "access key", "session key",
    "secret key", "client key", "signing key", "encryption key", "master key"];
/// A last word after which the key names something about a secret, not the
/// secret itself (`token_url`, `password_file`, `SSH_AUTH_SOCK`).
private static immutable aboutWords = ["url", "uri", "urls", "endpoint", "path", "file", "dir", "type", "method",
    "mode", "name", "id", "ids", "expiry", "expires", "expiration", "ttl", "length", "count", "limit", "limits",
    "header", "env", "var", "sock", "socket", "provider", "kind", "scope", "scopes", "enabled", "required",
    "host", "port", "user", "username", "format", "version", "timeout", "policy", "source", "command", "cmd",
    "helper", "store", "prefix", "location", "issuer", "audience", "algorithm", "alg", "hint", "label", "at",
    "domain", "realm", "level", "strategy", "plugin", "schemes", "scheme", "flow", "server", "service", "used"];

/// Whether a key named `key` holds a secret: one of its words names a secret
/// (`apiKey`, `client_secret`, `x-auth-token`), or an UPPER_CASE name ends in
/// `_KEY`; or it is in `extra` (`[secrets] mask_keys`, case-insensitive).
/// The marker for a JSON string field's value `value` under key `key`,
/// or `null` to keep it: a secret-named key (`password`, `api_key`) whose
/// value is not ordinary, allow-listed or already a marker. Lets a tool
/// call's structured arguments be masked by name like `key = value` text,
/// without rewriting the JSON (issue #473).
string keyedFieldMark(string key, string value, const ref MaskOptions o) pure
{
    if (!o.enabled || !namesSecret(key, o.extraKeys)) return null;
    if (ordinaryValue(value, true) || o.allow.canFind(value) || isRedactionMark(value)) return null;
    // A fixed label: the member name itself may hold a credential.
    return mark("secret_field");
}

unittest // issue #473 review: a temporary copy is promoted, a declared one kept
{
    MaskOptions o;
    o.learn(["brave-key-0123456789abcdef"]);
    o.addPersistent("web:api_key", "brave-key-0123456789abcdef", [learnedPrefix, "file:"]);
    o.forgetLearned();
    assert(o.known.length == 1 && o.known[0].name == "web:api_key");
    o.addOrRelabel("declared:BRAVE", "other-key-0123456789abcdef");
    o.addPersistent("web:api_key", "other-key-0123456789abcdef", [learnedPrefix, "file:"]);
    assert(o.known[1].name == "declared:BRAVE");
    o.replaceKnown("file:", [KnownSecret("file:x", "seed-key-0123456789abcdef")]);
    o.addPersistent("web:api_key", "seed-key-0123456789abcdef", [learnedPrefix, "file:"]);
    o.replaceKnown("file:", null);
    assert(o.known.canFind!(k => k.value == "seed-key-0123456789abcdef"));
}

unittest // issue #473 review: keyed JSON fields
{
    MaskOptions o;
    assert(keyedFieldMark("password", "hunter2Xq9!zz", o).startsWith("[redacted:"));
    assert(keyedFieldMark("path", "hunter2Xq9!zz", o) is null);
    o.allow = ["hunter2Xq9!zz"];
    assert(keyedFieldMark("password", "hunter2Xq9!zz", o) is null);
}

bool namesSecret(string key, const string[] extra = null) pure
{
    if (!key.length || key.length > 80) return false;
    if (!key.all!(c => c < 0x80 && (isAlphaNum(c) || c == '_' || c == '-' || c == '.'))) return false;
    auto lower = key.toLower;
    foreach (e; extra)
        if (e.toLower == lower) return true;
    auto words = keyWords(key);
    if (!words.length) return false;
    if (aboutWords.canFind(words[$ - 1]) && words.length > 1) return false;
    // A dotted key (`spring.datasource.password`) is judged by its last part.
    foreach (i, w; words)
    {
        if (secretWords.canFind(w)) return true;
        if (i + 1 < words.length && secretPairs.canFind(w ~ " " ~ words[i + 1])) return true;
    }
    bool upper = key.all!(c => !isLower(c));
    return upper && words.length > 1 && words[$ - 1] == "key";
}

/// `key` split into lower-case words at `_`, `-`, `.` and camelCase humps.
private string[] keyWords(string key) pure
{
    string[] r;
    string cur;
    foreach (i, ch; key)
    {
        if (ch == '_' || ch == '-' || ch == '.')
        {
            if (cur.length) r ~= cur;
            cur = null;
            continue;
        }
        if (isUpper(ch) && i > 0 && isLower(key[i - 1]) && cur.length)
        {
            r ~= cur;
            cur = null;
        }
        cur ~= std.ascii.toLower(ch);
    }
    if (cur.length) r ~= cur;
    return r;
}

private static import std.ascii;

/// The kind a key's value is reported under: its name, lower-cased.
private string slug(string key) pure
{
    auto s = key.toLower;
    return s.length > 40 ? s[0 .. 40] : s;
}

/// `PWD=/home/me` in `env` output is the working directory, not a password.
private bool isPwdPath(string key, string value) pure
{
    auto k = key.toLower;
    if (k != "pwd" && k != "oldpwd") return false;
    auto v = unquote(value);
    return v.startsWith("/") || v.startsWith("~") || (v.length > 2 && v[1] == ':');
}

private string unquote(string v) pure
{
    v = v.strip;
    if (v.length && (v[$ - 1] == ',' || v[$ - 1] == ';')) v = v[0 .. $ - 1].strip;
    if (v.length >= 2 && (v[0] == '"' || v[0] == '\'') && v[$ - 1] == v[0]) v = v[1 .. $ - 1];
    return v;
}

/// Words that are never a secret value.
private static immutable ordinaryWords = ["null", "none", "nil", "true", "false", "yes", "no", "on", "off",
    "undefined", "required", "optional", "enabled", "disabled", "inherit", "default", "public", "private",
    "write", "read", "bearer", "basic", "oauth", "oauth2", "token", "secret", "password", "string", "boolean",
    "integer", "number", "object", "hidden", "masked", "redacted", "unknown", "empty", "auto", "manual",
    "always", "never", "sha256", "sha512", "hs256", "rs256", "es256"];

/// Whether `v` (unquoted) is not worth masking: short, a boolean, a number,
/// a version, a placeholder, a reference to another value, a structure or an
/// expression in code (`os.getenv("X")`, `self.token`).
///
/// A `quoted` value is a string literal, not code or YAML syntax, so the
/// expression and structure exemptions don't apply to it; template
/// references (`"${VAR}"`) still do.
bool ordinaryValue(string v, bool quoted = false) pure
{
    import std.utf : count;
    v = unquote(v);
    if (v.count < 6) return true;
    if (isRedactionMark(v)) return true;
    // A masked credential after its scheme (`Bearer [redacted:x]`): only
    // ordinary words besides the marks. Anything else is still checked.
    if (v.canFind("[redacted:"))
    {
        import std.string : indexOf;
        string rest;
        for (auto t = v; t.length;)
        {
            auto at = t.indexOf("[redacted:");
            if (at < 0) { rest ~= t; break; }
            rest ~= t[0 .. at] ~ " ";
            auto close = t[at .. $].indexOf(']');
            if (close < 0) { rest ~= t[at .. $]; break; }
            t = t[at + close + 1 .. $];
        }
        if (rest.split.all!(w => ordinaryWords.canFind(w.toLower))) return true;
    }
    auto lower = v.toLower;
    if (ordinaryWords.canFind(lower)) return true;
    if (isPlaceholder(v)) return true;
    foreach (p; ["${", "$(", "{{", "%(", "<%", "#{", "@{"])
        if (v.startsWith(p)) return true;
    // A `<placeholder>`, quoted or not.
    if (v.startsWith("<") && v.endsWith(">") && !v[1 .. $ - 1].canFind('<')) return true;
    // A YAML anchor or tag (`&creds hunter2pass`, `!!str hunter2pass`)
    // prefixes a scalar that is still checked; alone it is structure.
    if (!quoted && (v.startsWith("&") || v.startsWith("!")))
    {
        import std.string : indexOfAny, stripLeft;
        const sp = v.indexOfAny(" \t");
        if (sp < 0) return true;
        // CloudFormation intrinsics name a resource or build a string.
        static immutable cfn = ["!Ref", "!GetAtt", "!Sub", "!ImportValue", "!FindInMap", "!Join",
            "!Select", "!If", "!Equals", "!Base64", "!Cidr", "!Split", "!GetAZs", "!Condition",
            "!Not", "!And", "!Or"];
        if (cfn.canFind(v[0 .. sp])) return true;
        return ordinaryValue(v[sp .. $].stripLeft);
    }
    if (!quoted)
        foreach (p; ["{", "[", "|", ">", "*", "<"])
            if (v.startsWith(p)) return true;
    // Numbers and versions (`^4.0.0`, `1.2.3-beta`).
    {
        auto s = v;
        while (s.length && "^~>=<v ".canFind(s[0])) s = s[1 .. $];
        if (s.length && isDigit(s[0]) && s.all!(c => isDigit(c) || c == '.' || c == '-' || c == '+' || c == 'x' || c == '*')
                && (s.canFind('.') || s.all!isDigit))
            return true;
        if (s.length && isDigit(s[0]) && s.canFind('.') && s.split('.').length >= 3
                && s.split('.')[0].all!isDigit && s.split('.')[1].all!isDigit)
            return true;
    }
    // Code: a call or a dotted identifier (`config.get("x")`, `self._token`,
    // `process.env.TOKEN`, `req.headers['authorization']`).
    if (!quoted && looksLikeCall(v)) return true;
    if (!quoted && isDottedIdentifier(v)) return true;
    // No prose exemption: a passphrase or a cookie header has spaces too.
    return false;
}

unittest // a YAML anchor or tag does not exempt the scalar after it
{
    assert(!ordinaryValue("&creds q8Zr2LmNpXwV7tY1"));
    assert(!ordinaryValue("!!str q8Zr2LmNpXwV7tY1"));
    assert(!ordinaryValue("&a !!str q8Zr2LmNpXwV7tY1"));
    assert(ordinaryValue("&anchor"));
    assert(ordinaryValue("!!binary |"));
    assert(ordinaryValue("!Ref DbPassword"));
    assert(ordinaryValue("!Sub ${DbPassword}"));
    assert(ordinaryValue("*alias"));
    MaskOptions o;
    foreach (line; ["password: &p q8Zr2LmNpXwV7tY1\n", "password: !!str q8Zr2LmNpXwV7tY1\n"])
    {
        auto m = maskSecrets(line, o);
        assert(!m.text.canFind("q8Zr2LmNpXwV7tY1"), m.text);
    }
}

private bool isDottedIdentifier(string v) pure
{
    import std.algorithm : until;
    auto parts = v.split('.');
    if (parts.length < 2) return false;
    foreach (p; parts)
    {
        auto head = p;
        foreach (i, ch; p)
            if (ch == '[') { head = p[0 .. i]; break; }
        if (!head.length || !(isAlpha(head[0]) || head[0] == '_')) return false;
        if (!head.all!(c => c < 0x80 && (isAlphaNum(c) || c == '_'))) return false;
    }
    return true;
}

// ---- tests ----

version (unittest)
{
    private Masked mk(string s, string[] allow = null, KnownSecret[] known = null, string[] extra = null)
    {
        MaskOptions o;
        o.allow = allow;
        o.known = known;
        o.extraKeys = extra;
        return maskSecrets(s, o);
    }
    private void unchanged(string s)
    {
        auto m = mk(s);
        assert(m.text == s && !m.redactions.length, "over-masked:\n" ~ m.text);
    }
}

unittest // the issue's example: a JSON config read over ssh, values masked by key name
{
    auto m = mk(`{"name":"Workforce","github":{"token":"q8Zr2LmNpXwV7tY1"},"db":{"password":"hunter2!x","port":5432},"apiKey":"abcd1234efgh"}`);
    assert(m.text == `{"name":"Workforce","github":{"token":"[redacted:token]"},"db":{"password":"[redacted:password]","port":5432},"apiKey":"[redacted:apikey]"}`, m.text);
    assert(m.redactions.length == 3);
    assert(m.redactions[0] == Redaction("key_name", "token"));
}

unittest // pretty JSON, YAML, .env, INI, shell
{
    auto j = mk("{\n  \"client_secret\": \"s3cr3t-Value-99\",\n  \"auth\": true\n}");
    assert(j.text == "{\n  \"client_secret\": \"[redacted:client_secret]\",\n  \"auth\": true\n}", j.text);
    auto y = mk("server:\n  token: abcDEF123456\n  url: https://x\n");
    assert(y.text == "server:\n  token: [redacted:token]\n  url: https://x\n", y.text);
    auto e = mk("GITHUB_TOKEN=q8Zr2LmNpXwV\nexport AWS_SECRET_ACCESS_KEY='wJalrXUtnFEMI/K7MDENG'\nHOME=/home/me\n");
    assert(e.text == "GITHUB_TOKEN=[redacted:github_token]\nexport AWS_SECRET_ACCESS_KEY='[redacted:aws_secret_access_key]'\nHOME=/home/me\n", e.text);
    auto i = mk("[db]\npassword = \"pa55word-long\" # prod\n");
    assert(i.text == "[db]\npassword = \"[redacted:password]\" # prod\n", i.text);
    auto c = mk("$ DEPLOY_TOKEN=abc123xyz789 ./deploy --password=Sup3rS3cret now");
    assert(c.text == "$ DEPLOY_TOKEN=[redacted:deploy_token] ./deploy --password=[redacted:password] now", c.text);
    auto k = mk("SIGNING_KEY=0f9e8d7c6b5a", null, null);
    assert(k.text == "SIGNING_KEY=[redacted:signing_key]", k.text);
}

unittest // HTTP headers and URL credentials
{
    auto h = mk("> Authorization: Bearer abc.def-123456\n< Set-Cookie: sid=9f8e7d6c5b4a; Path=/\n");
    assert(h.text == "> Authorization: Bearer [redacted:authorization]\n< Set-Cookie: [redacted:cookie]\n", h.text);
    auto qc = mk("Set-Cookie: session=\"q8Zr2LmNpXwV7tY1\"; Path=/\n");
    assert(qc.text == "Set-Cookie: [redacted:cookie]\n", qc.text);
    auto u = mk("remote: https://bot:pa55w0rdXY@github.com/o/r.git");
    assert(u.text == "remote: https://bot:[redacted:url_password]@github.com/o/r.git", u.text);
    unchanged("see https://user:<password>@host and Authorization: Bearer $TOKEN");
}

unittest // token shapes, PEM blocks
{
    auto m = mk("token ghp_" ~ "abcdefghijklmnopqrstuvwxyz0123 and AKIA" ~ "ABCDEFGHIJKLMNOP done");
    assert(m.text == "token [redacted:github_token] and [redacted:aws_key] done", m.text);
    auto p = mk("before\n-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----\nafter");
    assert(p.text == "before\n[redacted:private_key]\nafter", p.text);
    auto t = mk("-----BEGIN RSA PRIVATE KEY-----\nMIIE (truncated");
    assert(t.text == "[redacted:private_key]");
    auto h = mk("MIIEpAIBAAKCAQEA\nq8Zr2LmNpXwV7tY1\n-----END RSA PRIVATE KEY-----\nafter");
    assert(h.text == "[redacted:private_key]\nafter", h.text);
    // code or prose before a bare END marker is not key material
    enum code = "func f(s string) bool {\n\treturn strings.HasSuffix(s, \"-----END RSA PRIVATE KEY-----\")\n}";
    assert(mk(code).text == code, mk(code).text);
    enum prose = "The file ends with\n-----END RSA PRIVATE KEY-----\nas usual.";
    assert(mk(prose).text == prose, mk(prose).text);
}

unittest // known values, and their base64 and URL-encoded forms
{
    import std.base64 : Base64;
    import std.string : representation;
    auto secret = "Zy9/k+Q2pL0x";
    auto b64 = Base64.encode(secret.representation).idup;
    auto m = mk("a " ~ secret ~ " b " ~ b64 ~ " c Zy9%2Fk%2BQ2pL0x", null, [KnownSecret("MY_SECRET", secret)]);
    assert(m.text == "a [redacted:MY_SECRET] b [redacted:MY_SECRET] c [redacted:MY_SECRET]", m.text);
    assert(m.redactions.length == 3 && m.redactions[0].detector == "known_value");
    // Too short to mask safely.
    assert(mk("abc", null, [KnownSecret("X", "abc")]).text == "abc");
}

unittest // allow list, extra keys, disabled
{
    assert(mk(`{"token":"public-demo-token-1"}`, ["public-demo-token-1"]).text == `{"token":"public-demo-token-1"}`);
    assert(mk("webhook_sig: a1b2c3d4e5f6", null, null, ["webhook_sig"]).text == "webhook_sig: [redacted:webhook_sig]");
    MaskOptions off;
    off.enabled = false;
    assert(maskSecrets(`{"token":"q8Zr2LmNpXwV7tY1"}`, off).text == `{"token":"q8Zr2LmNpXwV7tY1"}`);
}

unittest // ordinary values are left alone
{
    unchanged(`{"token": null, "password": "", "auth": true, "tokens": 4096, "secret": "${VAR}", "x": "[redacted:x]"}`);
    unchanged("max_tokens: 4096\ntoken_url: https://example.com/oauth/token\npassword_file: /run/secrets/db\n");
    unchanged("PWD=/home/me/src\nOLDPWD=/home/me\nSSH_AUTH_SOCK=/tmp/ssh-XXXX/agent.1\n");
    unchanged("api_key = os.getenv(\"API_KEY\")\ntoken = self._token\npassword = request.form['password']\n");
    unchanged("const token = await getToken();\nlet password = user.password;");
    unchanged("the token is stored in the keychain under a long name");
}

unittest // common configs are not over-masked
{
    // package.json
    unchanged(`{
  "name": "app",
  "version": "1.2.3",
  "dependencies": {
    "@octokit/auth-token": "^4.0.0",
    "jsonwebtoken": "9.0.2",
    "passport": "~0.7.0"
  },
  "scripts": { "build": "tsc" }
}`);
    // Cargo.toml
    unchanged("[package]\nname = \"tokenizer\"\nversion = \"0.1.0\"\n\n[dependencies]\nsecrecy = \"0.8\"\njsonwebtoken = \"9\"\n");
    // docker-compose
    unchanged("services:\n  db:\n    image: postgres:16\n    environment:\n      POSTGRES_PASSWORD: example\n      - POSTGRES_PASSWORD=${PG_PASSWORD}\n      POSTGRES_USER: app\n");
    // GitHub Actions
    unchanged("permissions:\n  id-token: write\n  contents: read\njobs:\n  build:\n    steps:\n      - uses: actions/checkout@v4\n        with:\n          token: ${{ secrets.GITHUB_TOKEN }}\n      - env:\n          GH_TOKEN: ${{ github.token }}\n          NPM_TOKEN: ${{ secrets.NPM_TOKEN }}\n");
    // kubeconfig (no credentials in it)
    unchanged("apiVersion: v1\nkind: Config\nclusters:\n- cluster:\n    certificate-authority-data: LS0tLS1CRUdJTiBDRVJU\n    server: https://k8s.example:6443\n  name: prod\nusers:\n- name: me\n  user:\n    exec:\n      command: aws\n      args: [eks, get-token]\n");
}

unittest // a kubeconfig's user credentials are masked
{
    auto m = mk("users:\n- name: me\n  user:\n    token: eyJhbGciOiJSUzI1NiJ9abc\n    client-key-data: LS0tLS1CRUdJTiBSU0EgUFJJ\n");
    assert(m.text == "users:\n- name: me\n  user:\n    token: [redacted:token]\n    client-key-data: [redacted:client-key-data]\n", m.text);
}

unittest // maskJson masks every string, keeps the rest
{
    import std.json : parseJSON;
    MaskOptions o;
    Redaction[] rs;
    auto v = maskJson(parseJSON(`{"items":["deploy with GITHUB_TOKEN=q8Zr2LmNpXwV", 3],"goal":"ship"}`), o, rs);
    assert(v["items"][0].str == "deploy with GITHUB_TOKEN=[redacted:github_token]" && v["items"][1].integer == 3
        && v["goal"].str == "ship" && rs.length == 1);
}

unittest // the note and the env scan
{
    assert(redactionNote(null) is null);
    auto n = redactionNote([Redaction("key_name", "token"), Redaction("token_shape", "jwt")]);
    assert(n.canFind("2 values redacted") && n.canFind("jwt, token"), n);
    auto s = envSecrets(["GITHUB_TOKEN": "q8Zr2LmNpXwV", "HOME": "/home/me", "API_KEY": "short", "SSH_AUTH_SOCK": "/tmp/x/agent.12345"]);
    assert(s == [KnownSecret("GITHUB_TOKEN", "q8Zr2LmNpXwV")]);
    assert(namesSecret("apiKey") && namesSecret("X-Auth-Token") && namesSecret("SIGNING_KEY") && !namesSecret("sort_key")
        && !namesSecret("primaryKey") && namesSecret("spring.datasource.password") && !namesSecret("@octokit/auth-token"));
}

unittest // review fixes for #463: separators, tool prefixes, compound values, prose, PWD
{
    MaskOptions o;
    import std.algorithm.searching : canFind;
    enum s = "q8Zr2LmNpXwV7tY1";
    // Any whitespace before a JSON colon.
    assert(!maskSecrets(`{"token"  : "` ~ s ~ `"}`, o).text.canFind(s));
    assert(!maskSecrets("{\"token\"\t: \"" ~ s ~ "\"}", o).text.canFind(s));
    // read_file and grep decorations.
    auto r = maskSecrets("    12\ttoken: " ~ s ~ "\n", o).text;
    assert(r == "    12\ttoken: [redacted:token]\n", r);
    auto g = maskSecrets("conf/.env:3:TOKEN=" ~ s ~ "\nconf/.env:4-password: " ~ s ~ "\n", o).text;
    assert(!g.canFind(s) && g.canFind("conf/.env:3:"), g);
    // A compound value with a masked part is still checked.
    assert(!maskSecrets("Cookie: access=[redacted:jwt]; sid=" ~ s, o).text.canFind(s));
    assert(isRedactionMark("[redacted:jwt]") && !isRedactionMark("a=[redacted:jwt]; b=c"));
    // Multiword passphrases and real cookie headers.
    assert(!maskSecrets("password: correct horse battery staple", o).text.canFind("horse"));
    assert(!maskSecrets("Set-Cookie: sid=" ~ s ~ "; Path=/; HttpOnly", o).text.canFind(s));
    // PWD in the environment is a path, not a secret.
    assert(!envSecrets(["PWD": "/home/me/project", "GITHUB_TOKEN": s]).canFind!(k => k.name == "PWD"));
    // A command-resolved key registers once.
    o.addKnown("provider:x", s);
    o.addKnown("provider:x", s);
    o.addKnown("provider:y", "short");
    assert(o.known.length == 1 && maskSecrets("key is " ~ s, o).text == "key is [redacted:provider:x]");
}

unittest // a value starting with digits is not mistaken for a grep `path:12:` decoration
{
    import std.algorithm : canFind;
    auto a = mk("password:2024-Summer!xyz");
    assert(!a.text.canFind("Summer!xyz"), a.text);
    auto b = mk("bot_token:123456789:AAHdk3qZx9LmNpWv");
    assert(!b.text.canFind("AAHdk3qZx9LmNpWv"), b.text);
}

unittest // round-3 review fixes for #463: overlaps, split JSON, quoted literals, PEM allow, shell commands
{
    import std.algorithm : canFind;
    // Overlapping known values: the longer one is never left half-exposed,
    // whatever the registration order.
    auto ov = mk("x q8Zr2LmNpXwV7tY1SensitiveSuffix y", null,
        [KnownSecret("A_TOKEN", "q8Zr2LmNpXwV"), KnownSecret("B_TOKEN", "q8Zr2LmNpXwV7tY1SensitiveSuffix")]);
    assert(ov.text == "x [redacted:B_TOKEN] y" && ov.redactions.length == 1, ov.text);
    auto po = mk("abcdefgh12345678wxyz", null, [KnownSecret("A", "abcdefgh1234"), KnownSecret("B", "12345678wxyz")]);
    assert(po.text == "[redacted:A]", po.text);
    // JSON whose value starts on the next line.
    auto sj = mk("{\"token\":\n  \"q8Zr2LmNpXwV7tY1\"}");
    assert(!sj.text.canFind("q8Zr2LmNpXwV7tY1") && sj.text == "{\"token\":\n  \"[redacted:token]\"}", sj.text);
    auto sk = mk("{\"password\"\n  : \"q8Zr2LmNpXwV7tY1\"}");
    assert(!sk.text.canFind("q8Zr2LmNpXwV7tY1"), sk.text);
    unchanged("{\"token\":\n  null}");
    // Quoted literals are not code or YAML syntax.
    assert(!mk(`{"password":"q8Zr2LmN.pXwV7tY1"}`).text.canFind("pXwV7tY1"));
    assert(!mk(`{"password":"!MySecret99"}`).text.canFind("MySecret99"));
    assert(!mk(`{"password":"[q8Zr2LmNpXwV7tY1"}`).text.canFind("q8Zr2"));
    assert(!mk(`password = "os.getenv(x)Zz9"`).text.canFind("Zz9"));
    unchanged(`{"secret": "${VAR}", "token": "{{ vault_token }}"}`);
    unchanged("token = self._token\npassword: !vault |\n");
    // PEM: an allow-listed block is kept whole; text after it still checked.
    enum pem = "-----BEGIN RSA PRIVATE KEY-----\nTESTKEY\n-----END RSA PRIVATE KEY-----";
    auto pa = mk(pem ~ "\nafter", [pem]);
    assert(pa.text == pem ~ "\nafter", pa.text);
    assert(mk(pem ~ "\n").text == "[redacted:private_key]\n");
    // A shell assignment keeps the command after it.
    auto sh = mk("TOKEN=abcDEF123456 ./deploy --dry-run");
    assert(sh.text == "TOKEN=[redacted:token] ./deploy --dry-run", sh.text);
    auto sh2 = mk("  12\tGITHUB_TOKEN=q8Zr2LmNpXwV gh pr list");
    assert(sh2.text == "  12\tGITHUB_TOKEN=[redacted:github_token] gh pr list", sh2.text);
    // ... but a spaced `key = multi word` value is still masked whole.
    assert(!mk("password = correct horse battery").text.canFind("horse"));
    // An unspaced properties/.env line is not a shell prefix either.
    assert(!mk("password=correct horse battery").text.canFind("horse"));
    assert(!mk("db.password=my secret phrase").text.canFind("phrase"));
    assert(!mk("DB_PASSWORD=Correct Horse Battery").text.canFind("Horse"));
}

unittest // round-4 review fixes for #463: literals, diffs, YAML flow, numbered split JSON
{
    import std.algorithm : canFind;
    // Environment and URL-password values are literals: no code/YAML exemptions.
    assert(envSecrets(["DB_PASSWORD": "q8Zr2LmN.pXwV7tY1", "PWD": "/home/me/project"]).length == 1);
    assert(!mk("https://bot:!Sup3rS3cret@host/repo").text.canFind("Sup3rS3cret"));
    assert(!mk("https://bot:abcDEFgh.XyZ123@host/repo").text.canFind("XyZ123"));
    // Unified-diff markers.
    assert(!mk("+DB_PASSWORD=q8Zr2LmNpXwV7tY1").text.canFind("q8Zr2"));
    auto dm = mk("-password: q8Zr2LmNpXwV7tY1\n");
    assert(dm.text == "-password: [redacted:password]\n", dm.text);
    assert(!mk("@@ -1 +1 @@\n+export API_TOKEN=q8Zr2LmNpXwV7tY1").text.canFind("q8Zr2"));
    // YAML flow mappings.
    auto fm = mk("database: {password: q8Zr2LmNpXwV7tY1}");
    assert(fm.text == "database: {password: [redacted:password]}", fm.text);
    assert(!mk("db: {host: x, token: 'q8Zr2LmNpXwV7tY1'}").text.canFind("q8Zr2"));
    unchanged("db: {password: ${DB_PASS}, host: localhost}");
    // JSON split across read_file's numbered lines.
    auto nj = mk("     1\t{\"token\":\n     2\t\"q8Zr2LmNpXwV7tY1\"}");
    assert(nj.text == "     1\t{\"token\":\n     2\t\"[redacted:token]\"}", nj.text);
    assert(!mk("a.json:1:{\"token\":\na.json:2-\"q8Zr2LmNpXwV7tY1\"}").text.canFind("q8Zr2"));
}

unittest // round-5 review fixes for #463: block scalars, quoted comments, printenv values
{
    import std.algorithm : canFind;
    // YAML block scalars under a secret key, plain and tool-decorated.
    auto b = mk("db:\n  password: |-\n    q8Zr2LmNpXwV7tY1\n    abc\n\n  host: x\n");
    assert(b.text == "db:\n  password: |-\n    [redacted:password]\n    [redacted:password]\n\n  host: x\n", b.text);
    assert(b.redactions.length == 1);
    auto bd = mk("     1\tpassword: >\n     2\t  q8Zr2LmNpXwV7tY1\n     3\tname: y");
    assert(!bd.text.canFind("q8Zr2") && bd.text.canFind("name: y"), bd.text);
    assert(!mk("cfg.yml:3:token: |\ncfg.yml:4:  q8Zr2LmNpXwV7tY1").text.canFind("q8Zr2"));
    unchanged("description: |\n  some text\n");
    unchanged("password: !vault |\n");
    // Round 6: indented diff lines, sequence-entry headers, diff-marked blocks.
    assert(!mk("+  password: q8Zr2LmNpXwV7tY1").text.canFind("q8Zr2"));
    assert(!mk("+- token: q8Zr2LmNpXwV7tY1").text.canFind("q8Zr2"));
    auto sq = mk("- password: |\n    q8Zr2LmNpXwV7tY1\n  host: database.internal\n");
    assert(!sq.text.canFind("q8Zr2") && sq.text.canFind("host: database.internal"), sq.text);
    auto dp = mk("+  password: |\n+    q8Zr2LmNpXwV7tY1\n+  host: database.internal\n");
    assert(!dp.text.canFind("q8Zr2") && dp.text.canFind("host: database.internal"), dp.text);
    auto dm = mk("-  password: |\n-    q8Zr2LmNpXwV7tY1\n-  host: database.internal\n");
    assert(!dm.text.canFind("q8Zr2") && dm.text.canFind("host: database.internal"), dm.text);
    // A `#` inside a quoted value is no comment.
    assert(!mk(`password: "abc # q8Zr2LmNpXwV7tY1"`).text.canFind("q8Zr2"));
    assert(!mk(`password: 'abc # q8Zr2LmNpXwV7tY1' # note`).text.canFind("q8Zr2"));
    auto qc = mk(`password: "q8Zr2LmNpXwV7tY1" # note`);
    assert(qc.text == `password: "[redacted:password]" # note`, qc.text);
    // printenv output: a multiword value is no shell prefix.
    assert(!mk("DB_PASSWORD=correct horse battery staple").text.canFind("horse"));
    assert(mk("GITHUB_TOKEN=q8Zr2LmNpXwV git push").text == "GITHUB_TOKEN=[redacted:github_token] git push");
}

unittest // round-8 review fixes for #463: grep paths with spaces, TOML inline tables, shell literals, grep file boundaries
{
    // grep's path may hold spaces.
    assert(!mk("dir with spaces/config.yaml:3:  password: q8Zr2LmNpXwV7tY1").text.canFind("q8Zr2"));
    auto gb = mk("dir with spaces/c.yaml:1:password: |\ndir with spaces/c.yaml:2:  q8Zr2LmNpXwV7tY1\n");
    assert(!gb.text.canFind("q8Zr2"), gb.text);
    auto gj = mk("dir with spaces/c.json:2-  \"token\":\ndir with spaces/c.json:3:    \"q8Zr2LmNpXwV7tY1\"\n");
    assert(!gj.text.canFind("q8Zr2"), gj.text);
    unchanged("  key:2024-x");
    // TOML inline tables.
    assert(!mk(`db = { password = "q8Zr2LmNpXwV7tY1" }`).text.canFind("q8Zr2"));
    assert(!mk(`db = { host = "x", token = "q8Zr2LmNpXwV7tY1" }`).text.canFind("q8Zr2"));
    // Shell, .env and CLI assignments are literals.
    assert(!mk("DB_PASSWORD=q8Zr2LmN.pXwV7tY1").text.canFind("q8Zr2"));
    assert(!mk("export DB_PASSWORD=q8Zr2LmN.pXwV7tY1").text.canFind("q8Zr2"));
    assert(!mk("mysql --password=!Sup3rS3cret99 db").text.canFind("Sup3r"));
    {
        // A long run of closers after a value is checked in linear time.
        import std.array : replicate;
        auto many = "mysql --password=Zq9" ~ "xW7pL2" ~ replicate(")", 200_000);
        assert(!mk(many).text.canFind("Zq9xW7pL2"));
    }
    assert(!mk("--password=!Sup3rS3cret99").text.canFind("Sup3r"));
}

unittest
{
    // Round-10 review: allow-list suffix only behind an auth scheme; quoted
    // shell values with `(`; escaped quotes; `$`-prefixed literals.
    MaskOptions o;
    o.allow = ["public"];
    assert(!maskSecrets("password: correct horse public", o).text.canFind("horse"));
    MaskOptions d;
    assert(!maskSecrets("DB_PASSWORD='R8mQ(9kPx!'", d).text.canFind("R8mQ"));
    assert(!maskSecrets(`db = { password = "prefix123\"suffix456" }`, d).text.canFind("suffix456"));
    assert(!maskSecrets(`{password: "prefix123\"suffix456"}`, d).text.canFind("suffix456"));
    assert(!maskSecrets(`mysql --password="prefix123\"suffix456"`, d).text.canFind("suffix456"));
    assert(!maskSecrets(`{"password":"$StrongPass99!"}`, d).text.canFind("StrongPass"));
    unchanged("DB_PASSWORD=${DB_PASSWORD}");
    unchanged("API_TOKEN=$API_TOKEN");
    unchanged("    password = self.settings.password");
    unchanged("PASSWORD=os.getenv(\"X\")");
    // A grep block ends at the next file.
    auto gf = mk("a.yaml:1:password: |\na.yaml:2:  q8Zr2LmNpXwV7tY1\nb.yaml:7:    host: db.local\n");
    assert(!gf.text.canFind("q8Zr2") && gf.text.canFind("host: db.local"), gf.text);
}

unittest // round-9 review fixes for #463: nested inline mappings, allowed header tokens
{
    assert(!mk("db: {connection: {password: q8Zr2LmNpXwV7tY1}}").text.canFind("q8Zr2"));
    assert(!mk(`db = { connection = { password = "q8Zr2LmNpXwV7tY1" } }`).text.canFind("q8Zr2"));
    assert(mk("Authorization: Bearer safe-for-tests-123", ["safe-for-tests-123"]).text.canFind("safe-for-tests-123"));
}

unittest // round-11 review fixes for #463: next-line plain scalars, decorated split JSON, doubled quotes
{
    // A plain scalar on the lines after its key; a nested mapping stays exempt.
    auto p = mk("db:\n  password:\n    q8Zr2LmNpXwV7tY1\n  host: x\n");
    assert(!p.text.canFind("q8Zr2") && p.text.canFind("host: x"), p.text);
    assert(!mk("     1\tpassword:\n     2\t  q8Zr2LmNpXwV7tY1").text.canFind("q8Zr2"));
    unchanged("passwords:\n  - name: x\n    hint: y\n");
    unchanged("tokens:\n  github:\n    scope: repo\n");
    assert(!mk("secrets:\n  token: q8Zr2LmNpXwV7tY1\n").text.canFind("q8Zr2"));
    // read_file's numbered lines between a JSON key and its colon.
    auto j = mk("     1\t{\n     2\t  \"password\"\n     3\t  : \"q8Zr2LmNpXwV7tY1\"\n     4\t}");
    assert(!j.text.canFind("q8Zr2"), j.text);
    // Doubled single quotes and concatenated shell words.
    assert(!mk("db: {password: 'O''ReallySecret99'}").text.canFind("ReallySecret"));
    assert(!mk("password: 'O''ReallySecret99'").text.canFind("ReallySecret"));
    assert(!mk("mysql --password='O''ReallySecret99' db").text.canFind("ReallySecret"));
    assert(!mk("mysql --password=ab'cd'ReallySecret99 db").text.canFind("ReallySecret"));
    // The tracker gives a page inside a plain scalar its key as context.
    BlockTracker t;
    assert(!t.feed("password:"));
    assert(t.feed("  q8Zr2LmNpXwV7tY1"));
    // Authorization values are literals: a dotted opaque token is masked.
    assert(!mk("Authorization: q8Zr2LmN.pXwV7tY1").text.canFind("pXwV7"));
    assert(!mk("Authorization: Bearer q8Zr2LmN.pXwV7tY1").text.canFind("pXwV7"));
    // A JSON string a tool cut off is masked up to the cut.
    assert(!mk(`{"a":1,"password":"q8Zr2LmNpXwV7tY1…`).text.canFind("q8Zr2"));
    assert(!mk("     1\t{\"token\":\"q8Zr2LmNpXwV7tY1 [line truncated]\n").text.canFind("q8Zr2"));
    assert(mk("     1\t{\"token\":\"q8Zr2LmNpXwV7tY1 [line truncated]\n").text.canFind("[line truncated]"));
    assert(!mk("f.json:1:{\"secret\":\"q8Zr2LmNpXwV7tY1\nnext").text.canFind("q8Zr2"));
    // A numbered page that starts inside a PEM key, ending at its END line.
    assert(!mk("     5\tMIIEq8Zr2LmNpXwV7tY1\n     6\t-----END RSA PRIVATE KEY-----\n     7\tafter").text.canFind("q8Zr2"));
    // The tracker gives a page inside a PEM key its BEGIN line as context.
    BlockTracker k;
    assert(!k.feed("-----BEGIN RSA PRIVATE KEY-----"));
    assert(k.feed("MIIEq8Zr2LmNpXwV7tY1") && k.header.canFind("BEGIN") && k.headerNo == 1);
    assert(!k.feed("-----END RSA PRIVATE KEY-----") && !k.header.length);
    // A line that only mentions a BEGIN marker opens no block.
    BlockTracker q;
    assert(!q.feed(`    auto t = mk("-----BEGIN RSA PRIVATE KEY-----\\nMIIE (truncated");`));
    assert(!q.feed("    foo(bar);") && !q.header.length);
    // A non-base64 line closes an open block.
    BlockTracker r;
    r.feed("-----BEGIN RSA PRIVATE KEY-----");
    assert(r.feed("Proc-Type: 4,ENCRYPTED") && r.feed("") && r.feed("MIIEq8Zr"));
    assert(!r.feed("int main() { return 0; }") && !r.feed("x = 1;"));
    BlockTracker n;
    n.feed("tokens:");
    // A JSON key, its colon and its value on three lines.
    BlockTracker js;
    assert(!js.feed(`  "password"`) && js.feed("  :") && js.feed(`  "q8Zr2LmNpXwV7tY1"`) && js.header.canFind("password"));
    BlockTracker js2;
    assert(!js2.feed(`  "password"`) && js2.feed(`  : "q8Zr2LmNpXwV7tY1"`));
    BlockTracker js3; // an array item is no key
    assert(!js3.feed(`  "password"`) && !js3.feed(`  "other",`) && !js3.header.length);
    // TOML multi-line strings under a secret key.
    auto tm = mk("api_key = \"\"\"\nq8Zr2LmNpXwV7tY1\nabc9Zr2LmNpXwV\"\"\"\nhost = \"x\"\n");
    assert(!tm.text.canFind("q8Zr2") && !tm.text.canFind("abc9Z") && tm.text.canFind(`host = "x"`), tm.text);
    assert(!mk("     1\tpassword = '''q8Zr2LmNpXwV7tY1\n     2\tmore'''").text.canFind("q8Zr2"));
    // A page holding the key-only line and the value, the colon line skipped.
    assert(!mk("     1\t  \"password\"\n     3\t  \"q8Zr2LmNpXwV7tY1\"").text.canFind("q8Zr2"));
    unchanged("description = \"\"\"\nplain words here\n\"\"\"\n");
    BlockTracker tt;
    assert(!tt.feed(`api_key = """`) && tt.feed("q8Zr2LmNpXwV7tY1") && tt.feed(`x"""`) && !tt.feed("host = 1"));
    BlockTracker tc; // a grep hit on the closing line alone keeps its header
    assert(!tc.feed(`api_key = """`) && tc.feed("abc") && tc.feed(`q8Zr2LmNpXwV7tY1"""`) && tc.header == `api_key = """`);
    assert(!tc.feed("host = 1") && !tc.header.length);
    assert(!n.feed("  github: x") && !n.header.length);
}

unittest // a comment between a secret key and its plain value keeps it pending
{
    import std.string : indexOf;
    MaskOptions o;
    auto r = maskSecrets("password:\n  # login\n  q8Zr2LmNpXwV7tY1\n", o);
    assert(r.text.indexOf("q8Zr2LmNpXwV7tY1") < 0, r.text);
    BlockTracker t;
    t.feed("password:");
    t.feed("  # login");
    assert(t.header.length);
}

unittest // round-19 review fixes for #463: TOML multi-line strings in inline tables, lowercase `export`
{
    MaskOptions o;
    auto a = maskSecrets(`db = { password = """hunter2-secret""" }`, o).text;
    assert(!a.canFind("hunter2"), a);
    assert(a.canFind(`"""`), a);
    auto b = maskSecrets("db = { token = '''abc-Secret-99''' }", o).text;
    assert(!b.canFind("abc-Secret"), b);
    auto e = maskSecrets("export db_password=getpass.value", o).text;
    assert(!e.canFind("getpass.value"), e);
}

unittest // issue #467: learn remembers masked values, bounded by bytes; fragments mask halves
{
    MaskOptions o;
    auto m = maskSecrets(`{"password": "Qz7vLm2pXw9tR4"} Authorization: Bearer Tk9pLm2qXw8zR3`, o);
    assert(m.learned.length == 2 && m.learned.canFind("Qz7vLm2pXw9tR4") && m.learned.canFind("Tk9pLm2qXw8zR3"), imported!"std.conv".to!string(m.learned));
    o.learn(m.learned);
    assert(maskSecrets("Qz7vLm2pXw9tR4", o).text == "[redacted:seen:secret]");
    // Ordinary or short values are not learned.
    o.learn(["required", "${TOKEN}", "short"]);
    assert(o.known.length == 2);
    // The byte cap.
    MaskOptions b;
    import std.format : format;
    foreach (i; 0 .. maxLearnedBytes / 16 + 10) b.learn([format("Zq%014dX", i)]);
    assert(b.learnedBytes <= maxLearnedBytes && b.known.length < maxLearnedBytes / 16 + 10);
    // Fragments: off by default, on with [secrets] fragments.
    MaskOptions f;
    f.known = [KnownSecret("K", "Abcdefghijkl0123456789XYZ")];
    assert(maskSecrets("x Abcdefghijkl y", f).text == "x Abcdefghijkl y");
    f.fragments = true;
    assert(maskSecrets("x Abcdefghijkl y", f).text == "x [redacted:K] y");
    assert(f.frozen.fragments);
}

unittest // issue #467: replaceKnown swaps one source's values, keeping the others
{
    MaskOptions o;
    o.known = [KnownSecret("ENV_TOKEN", "envvalue123"), KnownSecret("file:a", "Ol" ~ "d7Qz9Kp2Xv4Rm8")];
    o.replaceKnown("file:", [KnownSecret("file:a", "newvalue123")]);
    assert(o.known[0 .. 2] == [KnownSecret("ENV_TOKEN", "envvalue123"), KnownSecret("file:a", "newvalue123")]);
    // The rotated-out value stays masked, as a learned one (issue #473).
    assert(o.known.length == 3 && o.known[2].name.startsWith(learnedPrefix) && o.known[2].value == "Ol" ~ "d7Qz9Kp2Xv4Rm8");
    assert(!maskSecrets("was Ol" ~ "d7Qz9Kp2Xv4Rm8", o).text.canFind("d7Qz9Kp2"));
}

unittest // review round 2 (#467): escaped literals are learned decoded; split JSON, blocks and PEM are learned
{
    MaskOptions o;
    auto m = maskSecrets(`{"password": "Qz7v\"Lm2\\pXw9t"}`, o);
    assert(m.learned.canFind(`Qz7v"Lm2\pXw9t`), imported!"std.conv".to!string(m.learned));
    o.learn(m.learned);
    assert(!maskSecrets(`Qz7v"Lm2\pXw9t`, o).text.canFind("Lm2"));
    MaskOptions e;
    // JSON with the value on the line after its key.
    auto s = maskSecrets("{\"password\":\n  \"Tk9pLm2qXw8zR3\"}", e);
    assert(s.learned.canFind("Tk9pLm2qXw8zR3"), imported!"std.conv".to!string(s.learned));
    // A YAML block scalar.
    auto y = maskSecrets("password: |-\n  Hm4kLp9qZx2wR7\nother: 1\n", e);
    assert(y.learned.canFind("Hm4kLp9qZx2wR7"), imported!"std.conv".to!string(y.learned));
    // A PEM block's body lines.
    auto p = maskSecrets("-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC\n-----END PRIVATE KEY-----\n", e);
    assert(p.learned.canFind("MIIEvQIBADANBgkqhkiG9w0BAQEFAASC"));
    assert(unescapeQuoted(`a\u0041\n\q`) == "aA\n\\q");
}

unittest // review round 3 (#467): learning reads the original text; forgetLearned resets the budget
{
    MaskOptions o;
    o.known = [KnownSecret("ENV_TOKEN", "Qz7vLm2p")];
    auto m = maskSecrets(`{"password": "Qz7vLm2pXw9tR4"}`, o);
    assert(!m.text.canFind("Xw9tR4"), m.text);
    assert(m.learned.canFind("Qz7vLm2pXw9tR4"), imported!"std.conv".to!string(m.learned));
    assert(!m.learned.any!(v => v.canFind("[redacted")));
    // No known hit: the text is not scanned twice and learning is unchanged.
    MaskOptions n;
    assert(maskSecrets(`{"password": "Tk9pLm2qXw8zR3"}`, n).learned == ["Tk9pLm2qXw8zR3"]);
    // forgetLearned drops learned values only and frees the budget.
    o.learn(["Tk9pLm2qXw8zR3"]);
    assert(o.learnedBytes > 0 && o.known.length == 2);
    o.forgetLearned();
    assert(o.learnedBytes == 0 && o.known == [KnownSecret("ENV_TOKEN", "Qz7vLm2p")]);
}

unittest // a declared value already known keeps one entry, relabelled
{
    MaskOptions o;
    o.addKnown("env:API_TOKEN", "tok-0123456789abcdef");
    o.addOrRelabel("declared:gw", "tok-0123456789abcdef");
    assert(o.known.length == 1 && o.known[0].name == "declared:gw");
}

unittest // issue #491: a multiline known value is masked line by line, so a numbered read can't show it
{
    import std.string : indexOf;
    MaskOptions o;
    o.enabled = true;
    o.known = [KnownSecret("declared:key", "Line1-q8Zr2LmNpXwV7tY1\r\nLine2-Hk3Jd9Wm4Pz6Rx0B\nok")];
    auto t = maskSecrets("     1\tLine1-q8Zr2LmNpXwV7tY1\n     2\tLine2-Hk3Jd9Wm4Pz6Rx0B\n     3\tok\n", o).text;
    assert(t.indexOf("q8Zr2LmNpXwV7tY1") < 0 && t.indexOf("Hk3Jd9Wm4Pz6Rx0B") < 0, t);
    assert(t.indexOf("3\tok") >= 0, t); // a short line is not masked everywhere
    // grep-style prefixes too.
    auto g = maskSecrets("a.pem:2:Line2-Hk3Jd9Wm4Pz6Rx0B\n", o).text;
    assert(g.indexOf("Hk3Jd9Wm4Pz6Rx0B") < 0, g);
}

unittest // issue #491: public lines of a multiline known value are not masked everywhere
{
    import std.string : indexOf;
    MaskOptions o;
    o.enabled = true;
    o.known = [KnownSecret("declared:key", "-----BEGIN OPENSSH PRIVATE KEY-----\n"
        ~ "        \nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAA\n-----END OPENSSH PRIVATE KEY-----")];
    const other = "footer: -----END OPENSSH PRIVATE KEY-----\n        indented code\n";
    auto t = maskSecrets(other, o).text;
    assert(t == other, "[" ~ t ~ "]");
    auto b = maskSecrets("  1\tb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAA\n", o).text;
    assert(b.indexOf("b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAA") < 0, b);
}

unittest // review round 7 (#491): a long known value truncated by read_file is masked
{
    import std.array : replicate;
    import std.string : indexOf;
    MaskOptions o;
    o.enabled = true;
    const v = "Zq9".replicate(1000); // 3,000 bytes, one line
    o.known = [KnownSecret("BIG", v)];
    const shown = "     1\t" ~ v[0 .. 2000] ~ " [line truncated]\n";
    auto m = maskSecrets(shown, o);
    assert(m.text.indexOf("Zq9Zq9") < 0, m.text);
    assert(m.text.indexOf("[redacted:BIG] [line truncated]") >= 0, m.text);
    // A long line of a multiline value, truncated the same way.
    o.known = [KnownSecret("ML", "short\n" ~ v)];
    m = maskSecrets("     2\t" ~ v[0 .. 2000] ~ " [line truncated]\n", o);
    assert(m.text.indexOf("Zq9Zq9") < 0, m.text);
}

unittest // review round 7 (#491): truncated Base64 forms and late-starting values are masked
{
    import std.array : replicate;
    import std.base64 : Base64;
    import std.string : indexOf, representation;
    MaskOptions o;
    o.enabled = true;
    const v = "Kp7w".replicate(400); // 1,600 bytes: Base64 form passes 2,000
    o.known = [KnownSecret("B64", v)];
    const enc = Base64.encode(v.representation).idup;
    auto m = maskSecrets("     1\t" ~ enc[0 .. 2000] ~ " [line truncated]\n", o);
    assert(m.text.indexOf(enc[0 .. 64]) < 0, m.text);
    // A value that starts late on the line: only 40 bytes are shown.
    const pad = "x".replicate(1960);
    m = maskSecrets("     1\t" ~ pad ~ v[0 .. 40] ~ " [line truncated]\n", o);
    assert(m.text.indexOf(v[0 .. 40]) < 0, m.text);
    assert(m.text.indexOf("[line truncated]") >= 0, m.text);
    // A short ordinary prefix not at a cut is kept.
    m = maskSecrets("see " ~ v[0 .. 12] ~ " here\n", o);
    assert(m.text.indexOf(v[0 .. 12]) >= 0, m.text);
}

unittest // issue #476: an unquoted value holding `(` is code only when it reads as a call
{
    assert(looksLikeCall(`os.getenv("X")`));
    assert(looksLikeCall("getpass()"));
    assert(looksLikeCall("base64.b64decode(env)"));
    assert(looksLikeCall("config.get('x', None)"));
    assert(!looksLikeCall("Xy7(q9!Z"));
    assert(!looksLikeCall("q8Zr2Lm(NpXwV7tY1)"));
    assert(!looksLikeCall("f(q8Zr2!LmNp@XwV)"));
    assert(!looksLikeCall("a(b)c(d)"));
    MaskOptions o;
    o.enabled = true;
    import std.algorithm.searching : canFind;
    foreach (t; ["PASSWORD=q8Zr2(LmNpXwV7", "password: q8Zr2(LmNpXwV7", "DB_PASSWORD=q8Zr2Lm(NpXwV7tY1)",
            "password = abc(q8Zr!2LmNpXw)"])
        assert(!maskSecrets(t, o).text.canFind("LmNpXw"), maskSecrets(t, o).text);
    foreach (t; [`PASSWORD=os.getenv("X")`, "api_key = get_secret()", "token = self.load(name)"])
        assert(maskSecrets(t, o).text == t, maskSecrets(t, o).text);
}

unittest // issue #476: a JSON value whose key a cut dropped is masked at the cut
{
    MaskOptions o;
    o.enabled = true;
    import std.algorithm.searching : canFind;
    auto t = "head\n\n[... 99 characters omitted (sha256:0123456789abcdef); full output saved to /x ...]\n\n"
        ~ `q8Zr2LmNpXwV7tY1", "user": "bob"}`;
    auto m = maskSecrets(t, o);
    assert(!m.text.canFind("q8Zr2"), m.text);
    assert(m.text.canFind(`[redacted:truncated_value]", "user": "bob"}`), m.text);
    assert(m.learned.canFind("q8Zr2LmNpXwV7tY1"));
    // A page that starts mid-value too.
    assert(!maskSecrets(`q8Zr2LmNpXwV7tY1"}`, o).text.canFind("q8Zr2"));
    // JSON whitespace, newlines included, may precede the delimiter.
    foreach (c; ["q8Zr2LmNpXwV7tY1\"\n}\n", "\"q8Zr2LmNpXwV7tY1\"\r\n}", "q8Zr2LmNpXwV7tY1\"\n  ,\"u\":1}"])
        assert(!maskSecrets(c, o).text.canFind("q8Zr2"), maskSecrets(c, o).text);
    assert(!maskSecrets("password: abc(inner(q8Zr!2LmNpXw))\n", o).text.canFind("LmNpXw"));
    // Ordinary text is kept.
    foreach (s; [`He said "hi", then left`, `enabled", "x": 1}`, "plain text\n", `12345678", 1]`])
        assert(maskSecrets(s, o).text == s, maskSecrets(s, o).text);
}

unittest // issue #476 review: incomplete calls, `(` values, nested markers, learning
{
    MaskOptions o;
    o.enabled = true;
    assert(maskSecrets("PASSWORD=abc(q8ZrLmNpXwV7\n", o).text != "PASSWORD=abc(q8ZrLmNpXwV7\n");
    assert(maskSecrets("PASSWORD=q8Zr2$(LmNpXwV7\n", o).text != "PASSWORD=q8Zr2$(LmNpXwV7\n");
    assert(maskSecrets("PASSWORD=$(cat pw)\n", o).text == "PASSWORD=$(cat pw)\n");
    assert(maskSecrets("password: (q8Zr2LmNpXwV7tY1\n", o).text != "password: (q8Zr2LmNpXwV7tY1\n");
    // A nested marker records one resume, not two (no bounds failure).
    auto n = "[... outer [... 99 characters omitted (sha256:0123456789abcdef); full output saved to /x ...]\n\nq8Zr2LmNpXwV7tY1\"}";
    assert(!maskSecrets(n, o).text.canFind("q8Zr2LmNpXwV7tY1"));
    // The orphan fragment is learned even when a known value also hit.
    o.known = [KnownSecret("K", "zzKnownValue123456")];
    auto r = maskSecrets("q8Zr2LmNpXwV7tY1\"} zzKnownValue123456", o);
    assert(r.learned.canFind("q8Zr2LmNpXwV7tY1"));
}

unittest // issue #476 review: retained opening quotes, full call values
{
    import std.algorithm.searching : canFind;
    MaskOptions o;
    o.enabled = true;
    auto j = maskSecrets("\"q8Zr2LmNpXwV7tY1\",\n\"user\":\"bob\"}", o).text;
    assert(!j.canFind("q8Zr2"), j);
    assert(j.canFind(`"[redacted:truncated_value]",`), j);
    // A diff marker before the orphan value (`+"q8Zr…",`) is kept.
    auto dm = maskSecrets("+\"q8Zr2LmNpXwV7tY1\",\n+\"user\":\"bob\"}", o).text;
    assert(!dm.canFind("q8Zr2") && dm.canFind(`+"[redacted:truncated_value]",`), dm);
    // Any indentation, with or without a diff marker, before the value.
    auto ind = maskSecrets("  \"q8Zr2LmNpXwV7tY1\",\n  \"user\":\"bob\"}", o).text;
    assert(!ind.canFind("q8Zr2") && ind.canFind(`  "[redacted:truncated_value]",`), ind);
    // A closing delimiter on the next diff line, its marker kept.
    auto nl = maskSecrets("+\"q8Zr2LmNpXwV7tY1\"\n+}\n", o).text;
    assert(!nl.canFind("q8Zr2") && nl.canFind("\"\n+}"), nl);
    // grep decorations and leading blank lines before the value, and
    // decorations on the closer's line, are kept.
    auto gd = maskSecrets("config.json:20:\"q8Zr2LmNpXwV7tY1\",\nconfig.json:21:\"user\":\"bob\"}", o).text;
    assert(!gd.canFind("q8Zr2") && gd.canFind(`config.json:20:"[redacted:truncated_value]",`), gd);
    auto gs = maskSecrets("keys/private config.json:20:\"q8Zr2LmNpXwV7tY1\",\nkeys/private config.json:21:\"user\":\"bob\"}", o).text;
    assert(!gs.canFind("q8Zr2"), gs);
    auto bl = maskSecrets("\n\n\"q8Zr2LmNpXwV7tY1\",\n\"user\":\"bob\"}", o).text;
    assert(!bl.canFind("q8Zr2") && bl.canFind("\n\n\"[redacted"), bl);
    auto gc = maskSecrets("c.json-20-\"q8Zr2LmNpXwV7tY1\"\nc.json-21-}\n", o).text;
    assert(!gc.canFind("q8Zr2") && gc.canFind("c.json-21-}"), gc);
    auto dind = maskSecrets("+\t\t\"q8Zr2LmNpXwV7tY1\",\n+\"user\":\"bob\"}", o).text;
    assert(!dind.canFind("q8Zr2"), dind);
    auto ci = maskSecrets("password: abc[qZr!LmNpXw]()\n", o).text;
    assert(!ci.canFind("qZr!"), ci);
    auto uq = maskSecrets("password: abc(q8Zr'2LmNpXw)\n", o).text;
    assert(!uq.canFind("q8Zr"), uq);
    auto p = maskSecrets("mysql --password=abc(q8Zr2LmNpXwV7)tY1 db\n", o).text;
    assert(!p.canFind("q8Zr2") && !p.canFind("tY1"), p);
    auto pp = maskSecrets("mysql --password=abc(config.get(\"X\"))tY1 db\n", o).text;
    assert(!pp.canFind("tY1"), pp);
    auto sp = maskSecrets("correct horse battery staple\", \"user\": \"bob\"}", o).text;
    assert(!sp.canFind("horse"), sp);
    const call = "PASSWORD=base64.b64decode(os.getenv(\"X\"))\n";
    assert(maskSecrets(call, o).text == call, maskSecrets(call, o).text);
    assert(maskSecrets("x=$(env PASSWORD=$(cat pw))\n", o).text == "x=$(env PASSWORD=$(cat pw))\n");
}

unittest // issue #473 review round 3: numbered reads, grep names, quote styles, padding, pre-redacted PEM
{
    import std.algorithm.searching : canFind;
    MaskOptions o;
    // A read_file page: line numbers and tabs before an orphaned TOML body.
    auto r = maskSecrets("     5\tq8Zr2LmNpXwV7tY1\n     6\t\"\"\"\n     7\thost = 1\n", o).text;
    assert(!r.canFind("q8Zr2LmNpXwV7tY1") && r.canFind("host = 1"), r);
    // Grep names holding numbers: `path-N-` context and `path:N:` match lines.
    auto g = maskSecrets("key-2026-prod.pem-1-MIIEvQIBADANBgkqhkiG9w0BAQEFAASC\n"
        ~ "key-2026-prod.pem-2-BgkqhkiG9w0B\nkey-2026-prod.pem:3:-----END PRIVATE KEY-----\n", o).text;
    assert(!g.canFind("MIIEvQIBADAN") && !g.canFind("BgkqhkiG9w0B\n"), g);
    // A Python docstring after `def f():` is not a closer: nothing masked.
    enum py = "plainword\ndef f():\n    \"\"\"\n    Docs here.\n";
    assert(maskSecrets(py, o).text == py);
    // A triple quote inside a value does not close the body.
    enum emb = "q8Zr2LmNpXwV7tY1\nnote = 'a\"\"\"b'\n";
    assert(maskSecrets(emb, o).text == emb, maskSecrets(emb, o).text);
    // Base64 padding before the closer is not an opener.
    auto p = maskSecrets("q8Zr2LmNpXwV7tY1==\"\"\"\nhost = 1\n", o).text;
    assert(!p.canFind("q8Zr2LmNpXwV7tY1"), p);
    // A PEM body line partly redacted by an earlier pass keeps the reading.
    MaskOptions k;
    k.addKnown("env:K", "BgkqhkiG9w0BAQEF");
    auto pem = maskSecrets("MIIEvQIBADANBgkqhkiG9w0BAQEFAASC\nZz9Yy8Xx7Ww6Vv5Uu4Tt3Ss2Rr1Qq0Pp\nAbCd\n-----END PRIVATE KEY-----\n", k);
    assert(!pem.text.canFind("Zz9Yy8Xx7Ww6"), pem.text);
    assert(!pem.learned.canFind!(l => l.canFind("[redacted")), "marker learned");
}

unittest // issue #473 review round 5: ambiguous grep prefixes, TOML closer edge cases, PEM headers
{
    import std.algorithm.searching : canFind;
    MaskOptions o;
    o.enabled = true;
    enum cut = "head\n\n[... 99 characters omitted (sha256:0123456789abcdef); full output saved to /x ...]\n\n";
    // A "path" prefix no other line carries may be part of the value.
    foreach (t; ["Xq8Zr:3:LmNpXwV7Tq8\", \"user\": \"bob\"}", "Xq8Zr-2-LmNpXwV7Tq8\", \"user\": \"bob\"}"])
    {
        auto r = maskSecrets(t, o).text;
        assert(!r.canFind("Xq8Zr") && !r.canFind("LmNpXw"), r);
    }
    // A corroborated path prefix is kept.
    auto g = maskSecrets("cfg.json:20:Xq8Zr2LmNpXwV7Tq8\",\ncfg.json:21:\"u\":1}", o).text;
    assert(g.startsWith("cfg.json:20:[redacted:truncated_value]"), g);
    // One or two quotes of content before the closer, both styles.
    foreach (d; ["\"", "'"])
        foreach (extra; [d, d ~ d])
        {
            auto r = maskSecrets(cut ~ "Kq8Zr2LmNpXwV7Tq8Zr" ~ extra ~ d ~ d ~ d ~ "\nname = 1\n", o).text;
            assert(!r.canFind("LmNpXw") && r.canFind("name = 1"), r);
        }
    // A body line ending in `:` that is no Python header doesn't hide the closer.
    auto colon = maskSecrets(cut ~ "Kq8Zr2LmNpXwV7Tq8Zr:\n\"\"\"\nname = 1\n", o).text;
    assert(!colon.canFind("LmNpXw"), colon);
    // A legacy encrypted key with headers, trailing blanks and short wrapped lines.
    auto pem = maskSecrets(cut ~ "Proc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,AB12\n\nMIIEq8Zr2LmNpXwV7 \nTq8Zr\nLmNpXwV7abcQ==\n-----END RSA PRIVATE KEY-----\n", o).text;
    assert(!pem.canFind("LmNpXw") && !pem.canFind("Tq8Zr") && pem.canFind("-----END RSA"), pem);
    // A complete string's opposite-style triple quote is content, not a closer.
    auto whole = cut ~ "notes = \"\"\"\nKq8Zr2LmNpXwV7Tq8Zr\n'''\n\"\"\"\nname = 1\n";
    assert(maskSecrets(whole, o).text == whole, maskSecrets(whole, o).text);
    // The same block grep-numbered: `23:"""` closes, it is no `key:` opener.
    foreach (sep; [":", "-"])
    {
        auto numbered = cut ~ "20" ~ sep ~ "notes = \"\"\"\n21" ~ sep ~ "Kq8Zr2LmNpXwV7Tq8Zr\n22" ~ sep
            ~ "'''\n23" ~ sep ~ "\"\"\"\n24" ~ sep ~ "name = 1\n";
        assert(maskSecrets(numbered, o).text == numbered, maskSecrets(numbered, o).text);
    }
}

unittest // issue #473 review round 9: other-style runs before a closer, single padding, field labels
{
    import std.algorithm.searching : canFind;
    MaskOptions o;
    o.enabled = true;
    enum cut = "head\n\n[... 99 characters omitted (sha256:0123456789abcdef); full output saved to /x ...]\n\n";
    // Literal triple single quotes before the real closer don't hide it.
    auto mixed = maskSecrets(cut ~ "Kq8Zr2LmNpXwV7Tq8Zr\nWv9'\'\'Tq8LmNp\"\"\"\nname = 1\n", o).text;
    assert(!mixed.canFind("Kq8Zr2") && !mixed.canFind("Tq8LmNp") && mixed.canFind("name = 1"), mixed);
    // A single-padded base64 last line right before the closer.
    auto pad = maskSecrets(cut ~ "Kq8Zr2LmNpXwV7Tq8Zr\nLmNpXwV7abcQ=\"\"\"\nname = 1\n", o).text;
    assert(!pad.canFind("Kq8Zr2") && !pad.canFind("LmNpXwV7abcQ") && pad.canFind("name = 1"), pad);
    // A structured field's mark never echoes its member name.
    assert(keyedFieldMark("password_q8Zr2LmNpXwV7", "hunter2Xq9!zz", o) == "[redacted:secret_field]");
}
