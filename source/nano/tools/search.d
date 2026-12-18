/// Read-only search tools: `grep` and `glob`. Both walk the tree respecting
/// .gitignore files (nested), skip `.git`, symlinks and (for grep) binary files,
/// and return results sorted by path, capped by `limit`.
module nano.tools.search;

@safe:

import nano.safeio : eachDirEntry, jsonText, ownText, readCapped;

import std.json;
import std.format : format;
import std.file;
import std.path;
import std.regex;
import std.string : splitLines, strip, startsWith, endsWith, indexOf, lineSplitter;
import std.algorithm : sort, canFind, min;
import std.array : appender;
import nano.tools;
import nano.tools.files : resolvePath, looksBinary;
import nano.llm : ToolDefinition;

enum long defaultLimit = 250;
enum long maxLimit = 5000;
/// Larger files are skipped, and a file read stops one byte past this, so a
/// growing file or one huge line can't be buffered whole (Rust #160).
enum ulong maxFileBytes = 16 * 1024 * 1024;
/// Rules kept from one .gitignore.
enum size_t maxIgnoreRules = 1_024;
/// Rules compiled across a whole walk; once spent, further .gitignore files
/// add none (fail-open toward visibility, Rust #160).
enum size_t maxTotalIgnoreRules = 16_384;
/// A larger `.gitignore` is skipped whole, not read.
enum ulong maxIgnoreFileBytes = 1 << 20;
/// Longer rules are dropped: a rule compiles to a regex that grows with it.
enum size_t maxIgnoreRuleChars = 1_024;

/// Translate a glob to an anchored regex. `*` and `?` stay within one path
/// segment; `**/` matches zero or more directories; `**` alone matches anything.
string globToRegex(string glob) pure
{
    auto r = appender!string;
    r.put('^');
    for (size_t i = 0; i < glob.length; i++)
    {
        char c = glob[i];
        if (c == '*')
        {
            if (i + 1 < glob.length && glob[i + 1] == '*')
            {
                i++;
                if (i + 1 < glob.length && glob[i + 1] == '/')
                {
                    i++;
                    r.put("(?:.*/)?");
                }
                else r.put(".*");
            }
            else r.put("[^/]*");
        }
        else if (c == '?') r.put("[^/]");
        else if (c == '[')
        {
            auto end = glob.indexOf(']', i + 1);
            if (end < 0) { r.put(`\[`); continue; }
            auto cls = glob[i + 1 .. end];
            if (cls.length && cls[0] == '!') cls = "^" ~ cls[1 .. $];
            r.put('[');
            r.put(cls);
            r.put(']');
            i = end;
        }
        else if (c == '{')
        {
            auto end = glob.indexOf('}', i + 1);
            if (end < 0) { r.put(`\{`); continue; }
            r.put("(?:");
            foreach (k, alt; glob[i + 1 .. end].split_(','))
            {
                if (k) r.put('|');
                r.put(escapeRe(alt));
            }
            r.put(')');
            i = end;
        }
        else r.put(escapeRe([c]));
    }
    r.put('$');
    return r.data;
}

private string[] split_(string s, char sep) pure
{
    import std.array : split;
    return s.split(sep);
}

private string escapeRe(string s) pure
{
    auto r = appender!string;
    foreach (c; s)
    {
        if (`\.+*?()|[]{}^$`.canFind(c)) r.put('\\');
        r.put(c);
    }
    return r.data;
}

struct IgnoreRule
{
    Regex!char re;
    bool negate;
    bool dirOnly;
    bool anchored; // matches the path relative to `base`, else the basename
    string base;   // directory (relative to root) holding the .gitignore
}

/// Gitignore rules collected while walking.
struct Ignores
{
    IgnoreRule[] rules;
    Denied denied;
    /// Rules this walk may still compile.
    size_t budget = maxTotalIgnoreRules;

    void load(string root, string relDir)
    {
        auto file = buildPath(root, relDir, ".gitignore");
        // Same checks as discovered files: no symlinks or special files, deny
        // rules apply, and the read is bounded.
        if (!file.exists || file.isSymlink || !file.isFile || file.getSize > maxIgnoreFileBytes) return;
        if (denied !is null && denied(file)) return;
        size_t added;
        foreach (raw; readText(file).lineSplitter)
        {
            if (added >= min(maxIgnoreRules, budget)) break;
            IgnoreRule r;
            if (!parseIgnoreLine(raw, relDir, r)) continue;
            rules ~= r;
            ++added;
        }
        budget -= added;
    }

    /// Is `rel` (relative to root) ignored? Last matching rule wins.
    bool ignored(string rel, bool isDir) pure const
    {
        bool result;
        foreach (r; rules)
        {
            if (r.dirOnly && !isDir) continue;
            string subject;
            if (r.base.length)
            {
                if (!rel.startsWith(r.base ~ "/")) continue;
                subject = rel[r.base.length + 1 .. $];
            }
            else subject = rel;
            if (!r.anchored) subject = baseName(subject);
            if (!matchFirst(subject, r.re).empty) result = !r.negate;
        }
        return result;
    }
}

/// One .gitignore line as a rule; false for blanks, comments, and over-long
/// or invalid rules.
bool parseIgnoreLine(string raw, string relDir, out IgnoreRule r)
{
    import std.utf : count;
    auto line = raw.strip;
    if (line.count > maxIgnoreRuleChars) return false;
    if (!line.length || line[0] == '#') return false;
    r.base = relDir;
    if (line[0] == '!') { r.negate = true; line = line[1 .. $]; }
    if (line.endsWith("/")) { r.dirOnly = true; line = line[0 .. $ - 1]; }
    if (line.startsWith("/")) { r.anchored = true; line = line[1 .. $]; }
    else if (line.indexOf('/') >= 0) r.anchored = true;
    if (!line.length) return false;
    try r.re = regex(globToRegex(line));
    catch (Exception) return false; // an invalid pattern ignores nothing (git skips bad lines too)
    return true;
}

/// Whether Read-deny rules hide an absolute path (null: nothing is hidden).
alias Denied = bool delegate(string path) @safe;

/// Entries (files and directories) one walk may visit before it stops, so a
/// search over a huge tree ends quickly instead of stat-ing everything
/// (issue #485).
enum size_t maxWalkEntries = 200_000;
/// A walk polls `cancelRequested` at every directory, after every file it
/// hands the visitor, and every this many entries while listing or skipping.
enum size_t cancelPollEntries = 256;

/// Why a walk ended.
enum WalkEnd
{
    done,      /// the whole tree was visited
    stopped,   /// the visitor asked to stop (enough results)
    budget,    /// `maxEntries` entries were visited
    cancelled, /// the turn was cancelled
}

/// Visit every regular file under `root` (relative paths) in sorted
/// depth-first order, honouring .gitignore and leaving out paths `denied`
/// hides. `onFile` returns false to stop the walk. Stops after `maxEntries`
/// entries are listed or on cancel; `visited` counts the entries seen (the
/// entries listed, when the budget stopped it). Lazy, so the
/// work is bounded by what the caller needs, not by the tree's size.
WalkEnd walkFiles(string root, Denied denied, scope bool delegate(string rel) @safe onFile,
    out size_t visited, size_t maxEntries = maxWalkEntries)
{
    import nano.control : cancelRequested;
    Ignores ig;
    ig.denied = denied;
    size_t seen;
    // Every listed entry counts, including ones still buffered in ancestor
    // directories' pending listings, so the walk never holds or enumerates
    // more than `maxEntries` names in total.
    size_t listed;
    bool budgetHit;
    WalkEnd end = WalkEnd.done;
    bool visit(string relDir)
    {
        if (cancelRequested()) { end = WalkEnd.cancelled; return false; }
        ig.load(root, relDir);
        auto saved = ig.rules.length;
        scope (exit) ig.rules = ig.rules[0 .. saved];
        // A directory sorts as `name/`, so this depth-first order equals the
        // byte order of the full relative paths ("a.txt" before "a/b.txt").
        // The listing itself counts against the budget and polls cancel, so a
        // huge flat directory can't be enumerated (or buffered) unboundedly.
        string[] keys;
        eachDirEntry(relDir.length ? buildPath(root, relDir) : root, (ref DirEntry e) {
            if (listed >= maxEntries) { budgetHit = true; end = WalkEnd.budget; return false; }
            listed++;
            if ((keys.length + 1) % cancelPollEntries == 0 && cancelRequested())
            {
                end = WalkEnd.cancelled;
                return false;
            }
            // linkAttributes is lstat's result, cached by the listing: no throw.
            import std.file : attrIsDir;
            keys ~= e.name.baseName ~ (attrIsDir(e.linkAttributes) ? "/" : "");
            return true;
        });
        if (end == WalkEnd.cancelled) return false;
        // On budget, the entries listed so far are still visited (in order)
        // below; the walk then ends as budget-stopped.
        bool truncated = end == WalkEnd.budget;
        end = WalkEnd.done;
        keys.sort();
        foreach (key; keys)
        {
            auto name = key.endsWith("/") ? key[0 .. $ - 1] : key;
            if (name == ".git") continue;
            seen++;
            if (seen % cancelPollEntries == 0 && cancelRequested()) { end = WalkEnd.cancelled; return false; }
            auto rel = relDir.length ? relDir ~ "/" ~ name : name;
            auto full = buildPath(root, rel);
            if (full.isSymlink) continue;
            bool dir = full.isDir;
            if (ig.ignored(rel, dir)) continue;
            if (denied !is null && denied(full)) continue;
            if (dir) { if (!visit(rel)) return false; }
            else if (full.isFile)
            {
                if (!onFile(rel)) { end = WalkEnd.stopped; return false; }
                // A visitor may scan the file (grep reads up to `maxFileBytes`),
                // so poll cancel after every file, not only every
                // `cancelPollEntries` entries: a cancel stops the walk at the
                // next file instead of after hundreds of scans.
                if (cancelRequested()) { end = WalkEnd.cancelled; return false; }
            }
        }
        if (truncated) { end = WalkEnd.budget; return false; }
        return true;
    }
    visit("");
    // A cancel that landed after the last poll (during a deny check or a
    // skipped entry) still marks the walk unfinished: a completed walk is
    // only reported when no cancel is pending at its end (issue #499).
    // A pending cancel also outranks an exhausted entry budget and a visitor
    // stop at the result limit (issue #536): the caller still shows the hits
    // and its limit note, plus the cancellation note.
    // A visitor stop after the budget was hit still reports the budget, so
    // callers note that the results came from a truncated listing. This runs
    // before the cancel check, so a cancel also outranks that budget end.
    if (budgetHit && end == WalkEnd.stopped) end = WalkEnd.budget;
    if (end != WalkEnd.cancelled && cancelRequested()) end = WalkEnd.cancelled;
    // On budget, report the listed count: that is what the budget caps.
    visited = budgetHit ? listed : seen;
    return end;
}

/// Every regular file under `root` (relative paths, sorted), honouring
/// .gitignore and leaving out paths `denied` hides (bounded like `walkFiles`).
string[] walk(string root, Denied denied = null)
{
    string[] found;
    size_t visited;
    walkFiles(root, denied, (string rel) { found ~= rel; return true; }, visited);
    found.sort();
    return found;
}

/// The note a search appends when its walk ended early (null: it didn't).
private string walkNote(WalkEnd end, size_t visited) pure
{
    final switch (end)
    {
        case WalkEnd.done, WalkEnd.stopped: return null;
        case WalkEnd.budget: return format("[stopped after visiting %s entries; narrow path or pattern]\n", visited);
        case WalkEnd.cancelled: return format("[cancelled after visiting %s entries]\n", visited);
    }
}

private void readLimit(JSONValue args, out long limit) pure
{
    limit = optInt(args, "limit", defaultLimit);
    if (limit < 1 || limit > maxLimit) throw new ToolError(format("limit must be between 1 and %s", maxLimit));
}

/// A filename filter: patterns without `/` match the basename at any depth;
/// a leading `./` or `/` anchors the pattern at the search root.
private bool delegate(string) @safe globFilter(string pattern)
{
    if (!pattern.length) return (string) => true;
    // Decided from the original pattern: `./*.rs` is root-relative, not a name.
    bool byName = pattern.indexOf('/') < 0;
    for (;;)
    {
        if (pattern.startsWith("./")) pattern = pattern[2 .. $];
        else if (pattern.startsWith("/")) pattern = pattern[1 .. $];
        else break;
    }
    auto re = regex(globToRegex(pattern));
    return (string rel) => !matchFirst(byName ? baseName(rel) : rel, re).empty;
}

/// Makes the deny check for a walk under a root (null: nothing is denied).
alias DenyScan = Denied delegate(string root) @safe;

/// ditto: search with the deny check prepared for the search root.
string grep(JSONValue args, DenyScan scan)
{
    auto root = resolvePath(optString(args, "path", "."));
    return grep(args, scan is null ? null : scan(root));
}

/// ditto
string glob(JSONValue args, DenyScan scan)
{
    auto root = resolvePath(optString(args, "path", "."));
    return glob(args, scan is null ? null : scan(root));
}

/// Search file contents for a regex (the `grep` tool).
string grep(JSONValue args, Denied denied = null)
{
    size_t visited;
    return grep(args, denied, maxWalkEntries, visited);
}

/// ditto, with the walk's entry budget; `visited` counts entries walked.
string grep(JSONValue args, Denied denied, size_t maxEntries, out size_t visited)
{
    auto pattern = requireString(args, "pattern", "grep");
    auto root = resolvePath(optString(args, "path", "."));
    auto mode = optString(args, "output_mode", "content");
    if (!["content", "files", "count"].canFind(mode)) throw new ToolError(`output_mode must be "content", "files" or "count"`);
    long limit;
    readLimit(args, limit);
    Regex!char re;
    try re = regex(pattern);
    catch (Exception e) throw new ToolError("grep: invalid regular expression: " ~ e.msg);
    if (!root.exists) throw new ToolError(format("grep: %s does not exist", root));
    auto filter = globFilter(optString(args, "glob", ""));
    string base = root.isFile ? dirName(root) : root;
    auto out_ = appender!string;
    long results;
    bool capped;
    auto cwd = getcwd();
    // Searches one file; false once the limit is reached.
    bool searchFile(string rel)
    {
        if (!filter(rel)) return true;
        auto full = buildPath(base, rel);
        ubyte[] data;
        try data = readCapped(full, maxFileBytes);
        catch (Exception) return true; // unreadable files are skipped, as grep -s does
        if (data is null) return true; // over the cap
        if (looksBinary(data)) return true;
        auto shown = full.startsWith(cwd ~ "/") ? full[cwd.length + 1 .. $] : full;
        long n;
        size_t lineNo;
        // A hit inside a YAML block scalar is shown after its key line (as
        // a context line), so the secret masker knows whose value it is.
        import nano.secretmask : BlockTracker;
        BlockTracker blocks;
        size_t shownHeader; // the header line already shown, else 0
        foreach (line; ownText(data).lineSplitter)
        {
            lineNo++;
            // A shown block still open before this line: if this line ends it,
            // show the line even when it is no hit, or the masker would take
            // later hits for the block's value.
            const shownOpen = mode == "content" && shownHeader && blocks.inBlock && blocks.headerNo == shownHeader;
            bool inBlock, hit;
            try
            {
                inBlock = mode == "content" && blocks.feed(line);
                hit = !matchFirst(line, re).empty;
            }
            catch (Exception) break; // invalid UTF-8: skip the rest of this file
            if (shownOpen && !inBlock)
            {
                shownHeader = 0;
                if (!hit)
                {
                    out_.put(format("%s:%s-%s\n", shown, lineNo, line.length > 500 ? line[0 .. 500] ~ "…" : line));
                    continue;
                }
            }
            if (!hit) continue;
            n++;
            if (mode == "content")
            {
                if (results >= limit) { capped = true; break; }
                if (inBlock && shownHeader != blocks.headerNo)
                {
                    auto h = blocks.header;
                    out_.put(format("%s:%s-%s\n", shown, blocks.headerNo, h.length > 500 ? h[0 .. 500] ~ "…" : h));
                    shownHeader = blocks.headerNo;
                }
                auto l = line.length > 500 ? line[0 .. 500] ~ "…" : line;
                out_.put(format("%s:%s:%s\n", shown, lineNo, l));
                results++;
            }
        }
        if (n && mode != "content")
        {
            if (results >= limit) { capped = true; return false; }
            out_.put(mode == "files" ? shown ~ "\n" : format("%s:%s\n", shown, n));
            results++;
        }
        return !capped;
    }
    auto end = WalkEnd.done;
    // A named file is searched even if .gitignore would skip it; deny rules still apply.
    if (root.isFile)
    {
        import nano.control : cancelRequested;
        if (!cancelRequested() && (denied is null || !denied(root)))
            searchFile(baseName(root));
        // A cancel that landed before, during the deny check or during the
        // scan marks it unfinished.
        if (cancelRequested()) end = WalkEnd.cancelled;
    }
    else end = walkFiles(root, denied, &searchFile, visited, maxEntries);
    auto note = walkNote(end, visited);
    // A cancelled search is never reported as "(no matches)": it did not
    // finish, so the absence of hits proves nothing (issue #499).
    if (capped) out_.put(format("[limit of %s reached; narrow the search or raise limit]\n", limit));
    if (end == WalkEnd.cancelled) return note ~ out_.data;
    if (results == 0) return note.length ? "(no matches)\n" ~ note : "(no matches)";
    out_.put(note);
    return out_.data;
}

/// Find files by name or path pattern (the `glob` tool).
string glob(JSONValue args, Denied denied = null)
{
    size_t visited;
    return glob(args, denied, maxWalkEntries, visited);
}

/// ditto, with the walk's entry budget; `visited` counts entries walked.
/// The walk stops at the first match past `limit`.
string glob(JSONValue args, Denied denied, size_t maxEntries, out size_t visited)
{
    auto pattern = requireString(args, "pattern", "glob");
    auto root = resolvePath(optString(args, "path", "."));
    long limit;
    readLimit(args, limit);
    if (!root.exists || !root.isDir) throw new ToolError(format("glob: %s is not a directory", root));
    auto filter = globFilter(pattern);
    string[] hits;
    bool capped;
    auto end = walkFiles(root, denied, (string rel) {
        if (!filter(rel)) return true;
        if (hits.length >= limit) { capped = true; return false; }
        hits ~= rel;
        return true;
    }, visited, maxEntries);
    hits.sort();
    auto out_ = appender!string;
    auto cwd = getcwd();
    foreach (rel; hits)
    {
        auto full = buildPath(root, rel);
        out_.put((full.startsWith(cwd ~ "/") ? full[cwd.length + 1 .. $] : full) ~ "\n");
    }
    if (capped) out_.put(format("[limit of %s reached; narrow the pattern or raise limit]\n", limit));
    auto note = walkNote(end, visited);
    if (end == WalkEnd.cancelled) return note ~ out_.data;
    if (!hits.length) return note.length ? "(no matches)\n" ~ note : "(no matches)";
    out_.put(note);
    return out_.data;
}

/// The Read-deny rules as sendable text for a worker thread: the working
/// directory, then each rule's source (empty: nothing is denied).
alias DenyRules = immutable(string)[] delegate() @safe;

/// The deny check a worker rebuilds from `DenyRules` text for `root`.
private Denied denyFrom(immutable(string)[] context, string root)
{
    import nano.permissions : readDenyScanFrom, ReadDenyScan;
    if (!context.length) return null;
    ReadDenyScan scan;
    if (!readDenyScanFrom(context[0], context[1 .. $], scan)) return null;
    auto forRoot = scan.forRoot(root);
    return (string path) @safe => forRoot.denied(path);
}

/// grep or glob on a worker thread (issue #222): only its arguments and the
/// deny rules' text, both sendable; a walk keeps its state on its stack.
private JobResult searchJob(string tool)(string argsJson, immutable(string)[] context)
{
    auto args = parseJSON(argsJson);
    auto root = resolvePath(optString(args, "path", "."));
    auto denied = denyFrom(context, root);
    static if (tool == "grep") return JobResult(grep(args, denied));
    else return JobResult(glob(args, denied));
}

private Concurrency searchConcurrency(string tool)(DenyScan denied, DenyRules rules)
{
    Concurrency c;
    c.readOnly = true;
    // A deny check only the agent's thread can run keeps the call there.
    if (denied is null || rules !is null)
        c.offload = (JSONValue a) => Job(&searchJob!tool, a.jsonText, rules is null ? null : rules());
    return c;
}

/// `scan` prepares, per search root, the check for paths Read-deny rules
/// hide from search results; `rules` is the same as text, so a search can
/// run on a worker thread (without it, a search with a `scan` runs on the
/// agent's thread).
void register(ToolRegistry tools, DenyScan denied = null, DenyRules rules = null)
{
    tools.register(ToolDefinition("grep",
        "Search file contents under a path for a regular expression. Read-only. Respects .gitignore, skips .git, symlinks and binary files. "
        ~ "Output defaults to matching lines as `path:line:text`; use output_mode `files` for just the paths or `count` for per-file match counts. "
        ~ "Results are sorted by path and capped by `limit` (matching lines in content mode, files otherwise); hitting the cap is reported.",
        parseJSON(`{"type":"object","properties":{
            "pattern":{"type":"string","description":"Regular expression to search for"},
            "path":{"type":"string","description":"File or directory to search (default: working directory)"},
            "glob":{"type":"string","description":"Only search files matching this glob, e.g. \"*.rs\" (any depth) or \"src/**/*.rs\""},
            "output_mode":{"type":"string","enum":["content","files","count"],"description":"Default content"},
            "limit":{"type":"integer","description":"Max results to return (default 250, max 5000)"}},
            "required":["pattern"]}`)),
        (JSONValue a) => grep(a, denied), searchConcurrency!"grep"(denied, rules));
    tools.register(ToolDefinition("glob",
        "List files under a path whose name matches a glob pattern. Read-only. A pattern without `/` matches the file name at any depth (\"*.rs\"); "
        ~ "a pattern with `/` matches the path relative to the search root, where `*` stays within one directory and `**` crosses directories (\"src/**/*.rs\"). "
        ~ "Respects .gitignore, skips .git and symlinks. Results are sorted by path and capped by `limit`.",
        parseJSON(`{"type":"object","properties":{
            "pattern":{"type":"string","description":"Glob pattern, e.g. \"*.toml\" or \"src/**/*.rs\""},
            "path":{"type":"string","description":"Directory to list from (default: working directory)"},
            "limit":{"type":"integer","description":"Max paths to return (default 250, max 5000)"}},
            "required":["pattern"]}`)),
        (JSONValue a) => glob(a, denied), searchConcurrency!"glob"(denied, rules));
}

unittest
{
    assert(!matchFirst("src/a/b.d", regex(globToRegex("src/**/*.d"))).empty);
    assert(!matchFirst("src/b.d", regex(globToRegex("src/**/*.d"))).empty);
    assert(matchFirst("src/a/b.d", regex(globToRegex("src/*.d"))).empty);
    assert(!matchFirst("x.toml", regex(globToRegex("*.{toml,json}"))).empty);
}

// rust: search.rs::binary_exclusion_is_independent_of_mode_and_limit
unittest
{
    auto root = buildPath(tempDir, "nano-coder-search-test");
    if (root.exists) rmdirRecurse(root);
    mkdirRecurse(buildPath(root, "src/deep"));
    mkdirRecurse(buildPath(root, "target"));
    mkdirRecurse(buildPath(root, ".git"));
    write(buildPath(root, ".gitignore"), "target/\n*.log\n!keep.log\n");
    write(buildPath(root, "src/a.d"), "module a;\nint needle = 1;\n");
    write(buildPath(root, "src/deep/b.d"), "needle needle\n");
    write(buildPath(root, "target/out.d"), "needle\n");
    write(buildPath(root, "x.log"), "needle\n");
    write(buildPath(root, "keep.log"), "needle\n");
    write(buildPath(root, ".git/config"), "needle\n");
    write(buildPath(root, "bin.dat"), "needle\0");
    assert(walk(root) == [".gitignore", "bin.dat", "keep.log", "src/a.d", "src/deep/b.d"]);
    JSONValue a = ["pattern": "*.d", "path": root];
    auto g = glob(a);
    assert(g.indexOf("src/a.d") >= 0 && g.indexOf("src/deep/b.d") >= 0 && g.indexOf("target") < 0);
    JSONValue q = ["pattern": "need+le", "path": root, "output_mode": "count"];
    auto c = grep(q);
    assert(c.indexOf("src/deep/b.d:1") >= 0 && c.indexOf("keep.log:1") >= 0 && c.indexOf("bin.dat") < 0);
    JSONValue l = ["pattern": "needle", "path": root];
    l["limit"] = 1;
    assert(grep(l).indexOf("limit of 1 reached") >= 0);
}

// rust: search.rs::read_deny_rules_filter_discovered_files
unittest
{
    import std.file : mkdirRecurse, write, rmdirRecurse, tempDir;
    auto root = buildPath(tempDir, "nano-d-search-deny");
    if (root.exists) rmdirRecurse(root);
    mkdirRecurse(buildPath(root, "secrets"));
    write(buildPath(root, "a.txt"), "token\n");
    write(buildPath(root, ".env"), "token\n");
    write(buildPath(root, "secrets", "k"), "token\n");
    scope (exit) rmdirRecurse(root);
    Denied d = (string p) => p.baseName == ".env" || p.baseName == "secrets";
    auto args = (string extra) => parseJSON(`{"pattern":"token","path":` ~ JSONValue(root).toString ~ extra ~ `}`);
    assert(walk(root, d) == ["a.txt"]);
    auto g = grep(args(`,"output_mode":"files"`), d);
    assert(g.canFind("a.txt") && !g.canFind(".env") && !g.canFind("secrets"), g);
    // A denied file named explicitly is not searched either.
    auto e = grep(parseJSON(`{"pattern":"token","path":` ~ JSONValue(buildPath(root, ".env")).toString ~ `}`), d);
    assert(e == "(no matches)", e);
    assert(!glob(parseJSON(`{"pattern":"*","path":` ~ JSONValue(root).toString ~ `}`), d).canFind(".env"));
}

// rust: search.rs::grep_content_is_sorted_with_line_numbers_and_no_ignored_files
// rust: search.rs::grep_files_and_count_modes, search.rs::grep_on_a_single_explicit_file
// rust: search.rs::grep_rejects_bad_arguments, search.rs::grep_reports_limit_truncation_and_no_matches
// rust: search.rs::nested_gitignore_and_negation, search.rs::symlinks_are_not_followed_so_walks_cannot_loop
// rust: search.rs::glob_matches_by_name_and_by_path_sorted, search.rs::grep_glob_filter_limits_by_file_name_and_path
unittest
{
    import std.file : symlink;
    auto root = buildPath(tempDir, "nano-d-search-more");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(buildPath(root, "b/sub"));
    mkdirRecurse(buildPath(root, "a"));
    write(buildPath(root, "b/.gitignore"), "*.tmp\n!keep.tmp\n");
    write(buildPath(root, "b/x.tmp"), "hit\n");
    write(buildPath(root, "b/keep.tmp"), "hit\n");
    write(buildPath(root, "b/sub/z.txt"), "one\nhit two\n");
    write(buildPath(root, "a/y.txt"), "hit\n");
    symlink(root, buildPath(root, "a/loop"));
    string rel(string s) { return stripRoot(s, root); }
    JSONValue j(string extra) { return parseJSON(`{"pattern":"hit","path":` ~ JSONValue(root).toString ~ extra ~ `}`); }
    // Content mode: path:line:text, sorted; nested .gitignore with negation.
    assert(rel(grep(j(``))) == "a/y.txt:1:hit\nb/keep.tmp:1:hit\nb/sub/z.txt:2:hit two", rel(grep(j(``))));
    assert(rel(grep(j(`,"output_mode":"files"`))) == "a/y.txt\nb/keep.tmp\nb/sub/z.txt");
    assert(grep(j(`,"output_mode":"count"`)).canFind("b/sub/z.txt:1"));
    assert(rel(grep(j(`,"glob":"*.txt"`))) == "a/y.txt:1:hit\nb/sub/z.txt:2:hit two");
    assert(rel(grep(j(`,"glob":"b/**/*.txt"`))) == "b/sub/z.txt:2:hit two");
    assert(grep(parseJSON(`{"pattern":"nope","path":` ~ JSONValue(root).toString ~ `}`)) == "(no matches)");
    // A single explicit file.
    auto one = grep(parseJSON(`{"pattern":"two","path":` ~ JSONValue(buildPath(root, "b/sub/z.txt")).toString ~ `}`));
    assert(one.canFind(":2:hit two"), one);
    // Bad arguments are errors.
    bool threw;
    try grep(parseJSON(`{"pattern":"(","path":` ~ JSONValue(root).toString ~ `}`)); catch (ToolError) threw = true;
    assert(threw);
    threw = false;
    try grep(parseJSON(`{"pattern":"x","output_mode":"weird"}`)); catch (ToolError) threw = true;
    assert(threw);
    // Globs match by name at any depth, by path with a slash; symlinks aren't walked.
    assert(rel(glob(parseJSON(`{"pattern":"*.txt","path":` ~ JSONValue(root).toString ~ `}`))) == "a/y.txt\nb/sub/z.txt");
    assert(rel(glob(parseJSON(`{"pattern":"b/*/*.txt","path":` ~ JSONValue(root).toString ~ `}`))) == "b/sub/z.txt");
}

version (unittest)
{
    private string tmpRoot(string name)
    {
        import std.file : mkdirRecurse, rmdirRecurse, tempDir;
        auto root = buildPath(tempDir, name).absolutePath;
        if (root.exists) rmdirRecurse(root);
        mkdirRecurse(root);
        import nano.paths : resolveSymlinks;
        return resolveSymlinks(root);
    }

    private DenyScan scanOf(string[] denyRules, string cwd)
    {
        import nano.permissions : Policy, parseRule, ReadDenyScan;
        Policy p;
        foreach (r; denyRules) p.deny ~= parseRule(r);
        return (string root) @safe {
            ReadDenyScan scan;
            if (!p.readDenyScan(cwd, scan)) return Denied.init;
            auto f = scan.forRoot(root);
            return (string path) @safe => f.denied(path);
        };
    }

    private string files(string pattern, string path, DenyScan scan = null)
    {
        auto out_ = grep(parseJSON(`{"pattern":` ~ JSONValue(pattern).toString ~ `,"path":` ~ JSONValue(path).toString
            ~ `,"output_mode":"files"}`), scan);
        return stripRoot(out_, path);
    }

    /// Tool output with `root/` removed from its paths. Paths under the
    /// working directory are shown relative to it, and the temp directory can
    /// be under it (a worker's is in its workspace, issue #374).
    private string stripRoot(string out_, string root)
    {
        import std.array : replace;
        import std.file : getcwd;
        import std.string : stripRight;
        const cwd = getcwd() ~ "/";
        const prefix = root.startsWith(cwd) ? root[cwd.length .. $] : root;
        return out_.replace(prefix ~ "/", "").stripRight;
    }
}

// Rust #160: resource bounds on the walk and on reads.
// rust: search.rs::search_file_bounds_peak_memory_at_the_cap
// rust: search.rs::capped_reader_stops_at_cap_plus_one_for_over_cap_lines
// rust: search.rs::search_file_accepts_content_just_under_the_cap
// rust: search.rs::global_ignore_rule_budget_spans_directories
// rust: search.rs::oversized_single_ignore_rule_is_dropped
unittest
{
    import std.array : replicate, join;
    import std.file : write, mkdir, rmdirRecurse;
    import nano.safeio : readCapped;
    auto root = tmpRoot("nano-d-search-bounds");
    scope (exit) rmdirRecurse(root);
    // An over-cap single line yields nothing; content exactly at the cap is searched.
    write(buildPath(root, "oneline.log"), "needle " ~ "x".replicate(cast(size_t) maxFileBytes * 2));
    assert(files("needle", root) == "(no matches)");
    write(buildPath(root, "oneline.log"), "needle\n" ~ "x".replicate(cast(size_t) maxFileBytes + 1024));
    assert(files("needle", root) == "(no matches)", "a match before the cap crossing leaked");
    auto exact = "needle\n" ~ "x".replicate(cast(size_t) maxFileBytes - 8) ~ "\n";
    assert(exact.length == maxFileBytes);
    write(buildPath(root, "oneline.log"), exact);
    assert(files("needle", root) == "oneline.log");
    assert(readCapped(buildPath(root, "oneline.log"), 10) is null && readCapped(buildPath(root, "oneline.log"), maxFileBytes).length == maxFileBytes);
    rmdirRecurse(root);
    mkdir(root);
    // The walk-wide rule budget spans directories: once spent, later
    // .gitignore files add nothing.
    enum perDir = 512;
    auto dirs = maxTotalIgnoreRules / perDir + 2;
    string rules;
    foreach (r; 0 .. perDir) rules ~= format("f%s\n", r);
    foreach (i; 0 .. dirs)
    {
        auto sub = buildPath(root, format("d%03d", i));
        mkdir(sub);
        write(buildPath(sub, ".gitignore"), rules);
        write(buildPath(sub, "f0"), "needle\n");
    }
    assert(files("needle", root) == format("d%03d/f0\nd%03d/f0", dirs - 2, dirs - 1), files("needle", root));
    rmdirRecurse(root);
    mkdir(root);
    // An over-long rule is dropped; its neighbours still apply.
    auto longRule = "**/" ~ "a".replicate(maxIgnoreRuleChars * 4);
    IgnoreRule r;
    assert(!parseIgnoreLine(longRule, "", r) && parseIgnoreLine("a".replicate(maxIgnoreRuleChars), "", r));
    write(buildPath(root, ".gitignore"), longRule ~ "\n*.log\n");
    write(buildPath(root, "a.rs"), "needle\n");
    write(buildPath(root, "b.log"), "needle\n");
    assert(files("needle", root) == "a.rs");
}

// rust: search.rs::read_deny_scan_matches_read_denied_without_per_entry_stat
// rust: search.rs::symlinked_search_root_cannot_bypass_read_deny
unittest
{
    import std.file : write, mkdirRecurse, rmdirRecurse, symlink;
    import nano.permissions : Policy, parseRule, ReadDenyScan;
    auto root = tmpRoot("nano-d-search-denyscan");
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(buildPath(root, "config"));
    mkdirRecurse(buildPath(root, "src"));
    Policy p;
    p.deny ~= parseRule("Read(**/.env)");
    ReadDenyScan scan;
    assert(p.readDenyScan(root, scan));
    assert(scan.denied(buildPath(root, "config/.env")) && !scan.denied(buildPath(root, "src/main.rs")));
    auto alias_ = buildPath(root, "alias");
    symlink(root, alias_);
    assert(p.readDenyScan(alias_, scan));
    assert(scan.denied(buildPath(alias_, "config/.env")), "symlinked cwd leaks a denied path");
    assert(!scan.denied(buildPath(alias_, "src/main.rs")));
    assert(!Policy.init.readDenyScan(root, scan));

    // A symlinked search root can't bypass a rule keyed to the realDir path.
    auto cwd = tmpRoot("nano-d-search-symroot");
    scope (exit) rmdirRecurse(cwd);
    auto realDir = buildPath(cwd, "real");
    mkdirRecurse(realDir);
    write(buildPath(realDir, "secret.txt"), "needle\n");
    write(buildPath(realDir, "open.txt"), "needle\n");
    symlink(realDir, buildPath(cwd, "alias"));
    auto alias2 = buildPath(cwd, "alias");
    auto s = scanOf(["Read(" ~ buildPath(realDir, "secret.txt") ~ ")"], cwd);
    assert(files("needle", alias2, s) == "open.txt", files("needle", alias2, s));
    auto listed = glob(parseJSON(`{"pattern":"**/*","path":` ~ JSONValue(alias2).toString ~ `}`), s);
    assert(listed.canFind("open.txt") && !listed.canFind("secret.txt"), listed);
    assert(grep(parseJSON(`{"pattern":"needle","path":` ~ JSONValue(buildPath(alias2, "secret.txt")).toString ~ `}`), s)
        == "(no matches)");
    s = scanOf(["Read(**/alias/secret.txt)"], cwd);
    assert(files("needle", alias2, s) == "open.txt");
    assert(files("needle", realDir, s) == "open.txt\nsecret.txt", "real walk wrongly filtered");
    s = scanOf(["Read(real/secret.txt)"], cwd);
    assert(files("needle", alias2, s) == "open.txt", "cwd-relative resolved rule bypassed via alias");
    s = scanOf(["Read(alias/secret.txt)"], cwd);
    assert(files("needle", alias2, s) == "open.txt", "root-relative alias rule not honoured");
    s = scanOf(["Read(other/secret.txt)"], cwd);
    assert(files("needle", alias2, s) == "open.txt\nsecret.txt");
}

version (unittest)
{
    private string run(string tool, string json, string root)
    {
        auto args = parseJSON(json);
        args["path"] = args.type == JSONType.object && "path" in args ? buildPath(root, args["path"].str) : root;
        auto out_ = tool == "glob" ? glob(args) : grep(args);
        return stripRoot(out_, root);
    }
}

// rust: search.rs::early_return_is_correct_with_long_nonmatching_tail
// rust: search.rs::search_file_discards_matches_past_byte_cap
// rust: search.rs::slash_keeps_literal_backslashes_on_unix
unittest
{
    import std.array : replicate;
    import std.file : write, rmdirRecurse, remove;
    auto root = tmpRoot("nano-d-search-modes");
    scope (exit) rmdirRecurse(root);
    write(buildPath(root, "big.txt"), "needle\nneedle\n" ~ "filler\n".replicate(5000));
    assert(run("grep", `{"pattern":"needle","output_mode":"files"}`, root) == "big.txt");
    assert(run("grep", `{"pattern":"needle","output_mode":"count"}`, root) == "big.txt:2");
    assert(run("grep", `{"pattern":"needle","limit":1}`, root).startsWith("big.txt:1:needle"));
    remove(buildPath(root, "big.txt"));

    write(buildPath(root, "growing.log"), "needle\n" ~ "x".replicate(cast(size_t) maxFileBytes + 1024));
    foreach (mode; ["content", "files", "count"])
        assert(run("grep", `{"pattern":"needle","output_mode":"` ~ mode ~ `"}`, root) == "(no matches)", mode);
    remove(buildPath(root, "growing.log"));

    write(buildPath(root, `a\b.rs`), "needle\n");
    assert(run("grep", `{"pattern":"needle","output_mode":"files"}`, root) == `a\b.rs`, "a backslash is a filename character");
}

// rust: search.rs::gitignore_rule_budget_stops_compilation
// rust: search.rs::oversized_gitignore_is_skipped
// rust: search.rs::symlinked_gitignore_is_not_followed
unittest
{
    import std.array : replicate;
    import std.file : write, rmdirRecurse, remove, symlink;
    auto root = tmpRoot("nano-d-search-ignore");
    scope (exit) rmdirRecurse(root);
    string rules;
    foreach (i; 0 .. maxIgnoreRules + 1) rules ~= format("f%s\n", i);
    write(buildPath(root, ".gitignore"), rules);
    write(buildPath(root, format("f%s", maxIgnoreRules)), "needle\n");
    write(buildPath(root, "f0"), "needle\n");
    assert(run("grep", `{"pattern":"needle","output_mode":"files"}`, root) == format("f%s", maxIgnoreRules),
        "rules past the budget don't apply");
    remove(buildPath(root, "f0"));
    remove(buildPath(root, format("f%s", maxIgnoreRules)));

    write(buildPath(root, ".gitignore"), "*.rs\n" ~ "#".replicate(cast(size_t) maxIgnoreFileBytes + 1024));
    write(buildPath(root, "a.rs"), "needle\n");
    assert(run("grep", `{"pattern":"needle","output_mode":"files"}`, root) == "a.rs", "an oversized .gitignore is skipped");

    remove(buildPath(root, ".gitignore"));
    write(buildPath(root, "rules.txt"), "*.rs\n");
    symlink(buildPath(root, "rules.txt"), buildPath(root, ".gitignore"));
    assert(run("grep", `{"pattern":"needle","output_mode":"files"}`, root) == "a.rs", "a symlinked .gitignore isn't read");
}

// rust: search.rs::root_qualified_glob_does_not_match_via_display_path
// rust: search.rs::root_relative_pattern_is_not_name_matched
unittest
{
    import std.file : write, rmdirRecurse, mkdirRecurse;
    auto root = tmpRoot("nano-d-search-globs");
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(buildPath(root, "src/src"));
    write(buildPath(root, "src/lib.rs"), "x\n");
    write(buildPath(root, "src/src/inner.rs"), "x\n");
    assert(run("glob", `{"pattern":"src/**/*.rs","path":"src"}`, root) == "src/src/inner.rs");
    assert(run("grep", `{"pattern":"x","glob":"src/**/*.rs","path":"src","output_mode":"files"}`, root) == "src/src/inner.rs");
    rmdirRecurse(buildPath(root, "src"));

    mkdirRecurse(buildPath(root, "sub"));
    write(buildPath(root, "main.rs"), "x\n");
    write(buildPath(root, "sub/main.rs"), "x\n");
    foreach (pattern; ["./*.rs", "/main.rs"])
        assert(run("glob", `{"pattern":"` ~ pattern ~ `"}`, root) == "main.rs", pattern ~ ": " ~ run("glob", `{"pattern":"` ~ pattern ~ `"}`, root));
    assert(run("glob", `{"pattern":"main.rs"}`, root) == "main.rs\nsub/main.rs");
}

// #333: denied paths are matched literally: a trailing space or a glob
// metacharacter in a deny_read entry names exactly that file, on the agent's
// thread and on a worker thread, and read_file agrees.
unittest
{
    import nano.permissions : Policy, ReadDenyScan;
    import nano.sandbox : SandboxMode;
    import std.file : write;
    import std.algorithm : canFind;
    import std.json : JSONValue;
    auto root = tmpRoot("nano-d-search-literal-deny");
    foreach (f; ["secret ", "secret", "a*b", "aXb", "x[1]", "x1"]) write(buildPath(root, f), "needle\n");
    Policy p;
    p.sandbox.mode = SandboxMode.workspace;
    p.sandbox.denyRead = ["secret ", "a*b", "x[1]"];
    DenyScan inThread = (string r) @safe {
        ReadDenyScan scan;
        if (!p.readDenyScan(root, scan)) return Denied.init;
        auto f = scan.forRoot(r);
        return (string path) @safe => f.denied(path);
    };
    auto worker = denyFrom(root ~ p.readDenySources(root), root);
    foreach (denied; [inThread(root), worker])
    {
        assert(denied !is null);
        auto g = grep(parseJSON(`{"pattern":"needle","path":` ~ JSONValue(root).toString ~ `,"output_mode":"files"}`), (string) @safe => denied);
        auto l = glob(parseJSON(`{"pattern":"*","path":` ~ JSONValue(root).toString ~ `}`), (string) @safe => denied);
        foreach (out_; [g, l])
        {
            foreach (shown; ["/secret\n", "/aXb\n", "/x1\n"]) assert(out_.canFind(shown), out_);
            foreach (hidden; ["/secret \n", "/a*b\n", "/x[1]\n"]) assert(!out_.canFind(hidden), out_);
        }
    }
    foreach (f; ["secret ", "a*b", "x[1]"]) assert(p.sandbox.readRefusal(buildPath(root, f), root) !is null, f);
    foreach (f; ["secret", "aXb", "x1"]) assert(p.sandbox.readRefusal(buildPath(root, f), root) is null, f);
}

unittest // a grep hit on a YAML block scalar's continuation line is shown after its key line, so it is masked
{
    import nano.secretmask : maskSecrets, MaskOptions;
    import std.algorithm : count;
    MaskOptions o;
    auto root = buildPath(tempDir, "nano-coder-search-block-test");
    if (root.exists) rmdirRecurse(root);
    mkdirRecurse(root);
    auto f = buildPath(root, "c.yaml");
    write(f, "db:\n  password: |\n    q8Zr2LmNpXwV7tY1\n    zz-secret-tail\n  host: zz-host\n");
    JSONValue a = ["pattern": "zz-", "path": f];
    auto g = grep(a);
    assert(g.canFind(":2-  password: |\n") && g.canFind(":4:    zz-secret-tail\n"), g);
    assert(g.count("password") == 1, g); // shown once per block
    auto m = maskSecrets(g, o).text;
    assert(!m.canFind("zz-secret-tail") && m.canFind("host: zz-host"), m);
}

unittest // a block's closing line is shown when it is no hit, so later hits aren't masked as the block's value
{
    import nano.secretmask : maskSecrets, MaskOptions;
    MaskOptions o;
    auto root = buildPath(tempDir, "nano-coder-search-block-close-test");
    if (root.exists) rmdirRecurse(root);
    mkdirRecurse(root);
    auto f = buildPath(root, "c.yaml");
    write(f, "password: |\n  abcSECRET\nother:\n  host: db.local\n");
    JSONValue a = ["pattern": "abcSECRET|host", "path": f];
    auto g = grep(a);
    assert(g.canFind(":3-other:\n"), g);
    auto m = maskSecrets(g, o).text;
    assert(!m.canFind("abcSECRET") && m.canFind("host: db.local"), m);
}

unittest // a grep hit on a JSON value whose key ended the line before is shown after the key
{
    import nano.secretmask : maskSecrets, MaskOptions;
    MaskOptions o;
    auto root = buildPath(tempDir, "nano-coder-search-json-test");
    if (root.exists) rmdirRecurse(root);
    mkdirRecurse(root);
    auto f = buildPath(root, "c.json");
    write(f, "{\n  \"token\":\n    \"q8Zr2LmNpXwV7tY1\"\n}\n");
    JSONValue a = ["pattern": "q8Zr", "path": f];
    auto g = grep(a);
    assert(g.canFind(":2-  \"token\":\n"), g);
    auto m = maskSecrets(g, o).text;
    assert(!m.canFind("q8Zr2LmNpXwV7tY1"), m);
}

// Issue #485: walks are lazy, bounded by an entry budget and cancellable.
unittest
{
    import std.file : mkdirRecurse, write, rmdirRecurse, tempDir;
    import std.algorithm : canFind;
    import core.atomic : atomicStore;
    import nano.control : pushCancelScope, popCancelScope;
    auto root = buildPath(tempDir, "nano-d-search-budget");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    foreach (d; 0 .. 10)
    {
        auto dir = buildPath(root, format("d%s", d));
        mkdirRecurse(dir);
        foreach (f; 0 .. 30) write(buildPath(dir, format("f%02s.txt", f)), "hit\n");
    }
    enum total = 10 + 10 * 30;
    auto args = parseJSON(`{"pattern":"*","path":` ~ JSONValue(root).toString ~ `}`);
    size_t visited;
    // The budget stops the walk and says so.
    auto b = glob(args, null, 50, visited);
    assert(visited == 50 && b.canFind("[stopped after visiting 50 entries; narrow path or pattern]"), b);
    auto gb = grep(parseJSON(`{"pattern":"hit","output_mode":"files","path":` ~ JSONValue(root).toString ~ `}`), null, 50, visited);
    assert(visited == 50 && gb.canFind("[stopped after visiting 50 entries"), gb);
    // A small limit visits far fewer entries than the tree holds.
    auto l = parseJSON(`{"pattern":"*.txt","limit":3,"path":` ~ JSONValue(root).toString ~ `}`);
    auto g = glob(l, null, maxWalkEntries, visited);
    assert(visited < 10 && g.canFind("limit of 3 reached") && !g.canFind("stopped after"), g);
    auto gl = grep(parseJSON(`{"pattern":"hit","limit":2,"output_mode":"files","path":` ~ JSONValue(root).toString ~ `}`),
        null, maxWalkEntries, visited);
    assert(visited < 10 && gl.canFind("limit of 2 reached"), gl);
    // The whole tree, when nothing stops it.
    auto all = glob(parseJSON(`{"pattern":"*","limit":5000,"path":` ~ JSONValue(root).toString ~ `}`), null, maxWalkEntries, visited);
    assert(visited == total && !all.canFind("["), all);
    // A cancel mid-walk ends it promptly with a note.
    auto flag = new shared bool;
    pushCancelScope(flag);
    scope (exit) popCancelScope();
    size_t files;
    auto end = walkFiles(root, null, (string rel) {
        if (++files == 40) atomicStore(*flag, true);
        return true;
    }, visited);
    assert(end == WalkEnd.cancelled && visited < 40 + 2 * cancelPollEntries && files < total);
    auto c = glob(args, null, maxWalkEntries, visited);
    assert(visited == 0 && c.canFind("[cancelled after visiting 0 entries]"), c);
}

// A cancel during a grep over many files stops the scan at the next file and
// the result says cancelled, never a plain completion (issue #485 review).
unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, write, tempDir;
    import std.format : format;
    import core.atomic : atomicStore;
    import nano.control : pushCancelScope, popCancelScope;
    auto root = buildPath(tempDir, "nano-d-search-cancel-scan");
    if (root.exists) rmdirRecurse(root);
    mkdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    foreach (i; 0 .. 500) write(buildPath(root, format("f%04d.txt", i)), "hit\n");
    auto flag = new shared bool;
    pushCancelScope(flag);
    scope (exit) popCancelScope();
    size_t scanned, visited;
    auto end = walkFiles(root, null, (string rel) {
        if (++scanned == 7) atomicStore(*flag, true);
        return true;
    }, visited);
    assert(end == WalkEnd.cancelled && scanned == 7, format("%s %s", end, scanned));
    // grep with cancel already set reports cancelled and scans nothing.
    auto g = grep(parseJSON(`{"pattern":"hit","output_mode":"files","path":` ~ JSONValue(root).toString ~ `}`));
    assert(g.canFind("[cancelled after visiting") && !g.canFind("f0000"), g);
    // Issue #499: a cancelled search with no hits says cancelled, never
    // "(no matches)", for grep on a tree, grep on one file and glob.
    assert(!g.canFind("(no matches)"), g);
    auto miss = grep(parseJSON(`{"pattern":"absent","path":` ~ JSONValue(root).toString ~ `}`));
    assert(miss.canFind("[cancelled") && !miss.canFind("(no matches)"), miss);
    auto one = grep(parseJSON(`{"pattern":"absent","path":` ~ JSONValue(buildPath(root, "f0001.txt")).toString ~ `}`));
    assert(one.canFind("[cancelled") && !one.canFind("(no matches)"), one);
    auto gm = glob(parseJSON(`{"pattern":"*.none","path":` ~ JSONValue(root).toString ~ `}`));
    assert(gm.canFind("[cancelled") && !gm.canFind("(no matches)"), gm);
}

// A cancel that lands during the final deny check (after the walk's last
// poll) still reports cancelled, for grep on a tree, grep on a named file and
// glob, never "(no matches)" (issue #499 review).
unittest
{
    import std.file : mkdirRecurse, rmdirRecurse, write, tempDir;
    import core.atomic : atomicStore;
    import nano.control : pushCancelScope, popCancelScope;
    auto root = buildPath(tempDir, "nano-d-search-cancel-deny");
    if (root.exists) rmdirRecurse(root);
    mkdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    write(buildPath(root, "only.txt"), "hit\n");
    auto flag = new shared bool;
    pushCancelScope(flag);
    scope (exit) popCancelScope();
    Denied cancelling = (string p) { atomicStore(*flag, true); return true; };
    auto rootJ = JSONValue(root).toString;
    auto g = grep(parseJSON(`{"pattern":"hit","path":` ~ rootJ ~ `}`), cancelling);
    assert(g.canFind("[cancelled") && !g.canFind("(no matches)"), g);
    atomicStore(*flag, false);
    auto one = grep(parseJSON(`{"pattern":"hit","path":` ~ JSONValue(buildPath(root, "only.txt")).toString ~ `}`), cancelling);
    assert(one.canFind("[cancelled") && !one.canFind("(no matches)"), one);
    atomicStore(*flag, false);
    auto gm = glob(parseJSON(`{"pattern":"*.txt","path":` ~ rootJ ~ `}`), cancelling);
    assert(gm.canFind("[cancelled") && !gm.canFind("(no matches)"), gm);
    // Same when the walk also exhausts its entry budget: cancel wins.
    write(buildPath(root, "two.txt"), "hit\n");
    size_t v;
    atomicStore(*flag, false);
    auto gb = grep(parseJSON(`{"pattern":"hit","path":` ~ rootJ ~ `}`), cancelling, 1, v);
    assert(gb.canFind("[cancelled") && !gb.canFind("(no matches)"), gb);
    atomicStore(*flag, false);
    auto bb = glob(parseJSON(`{"pattern":"*.txt","path":` ~ rootJ ~ `}`), cancelling, 1, v);
    assert(bb.canFind("[cancelled") && !bb.canFind("(no matches)"), bb);
    // Issue #536: a cancel that lands as the result limit stops the walk
    // (here during the deny check of the file past the limit) reports both
    // the limit and the cancellation, for grep and glob.
    Denied lateCancel = (string p) { if (p.canFind("two")) atomicStore(*flag, true); return false; };
    atomicStore(*flag, false);
    auto gl = grep(parseJSON(`{"pattern":"hit","limit":1,"path":` ~ rootJ ~ `}`), lateCancel);
    assert(gl.canFind("only.txt") && gl.canFind("[limit of 1 reached") && gl.canFind("[cancelled"), gl);
    atomicStore(*flag, false);
    auto ml = glob(parseJSON(`{"pattern":"*.txt","limit":1,"path":` ~ rootJ ~ `}`), lateCancel);
    assert(ml.canFind("only.txt") && ml.canFind("[limit of 1 reached") && ml.canFind("[cancelled"), ml);
    // Issue #525: a visitor stop after the budget was hit is a budget end,
    // and a pending cancel outranks it as well.
    atomicStore(*flag, false);
    auto vs = walkFiles(root, null, (string rel) { atomicStore(*flag, true); return false; }, v, 1);
    assert(vs == WalkEnd.cancelled, format("%s", vs));
    atomicStore(*flag, false);
}

// The lazy walk visits files in full-path byte order, as the tools promise:
// "a.txt" sorts before "a/b.txt" ('.' < '/'), and a limit keeps the first by path.
unittest
{
    import std.file : mkdirRecurse, write, rmdirRecurse, tempDir;
    auto root = buildPath(tempDir, "nano-d-search-order");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(buildPath(root, "a"));
    write(buildPath(root, "a", "b.txt"), "hit\n");
    write(buildPath(root, "a.txt"), "hit\n");
    write(buildPath(root, "a-c.txt"), "hit\n");
    string[] order;
    size_t visited;
    walkFiles(root, null, (string rel) { order ~= rel; return true; }, visited);
    assert(order == ["a-c.txt", "a.txt", "a/b.txt"], format("%s", order));
    auto p = JSONValue(root).toString;
    auto g = grep(parseJSON(`{"pattern":"hit","output_mode":"files","path":` ~ p ~ `}`));
    assert(g.indexOf("a.txt") < g.indexOf("a/b.txt"), g);
    auto l = glob(parseJSON(`{"pattern":"*.txt","limit":2,"path":` ~ p ~ `}`));
    assert(l.indexOf("a/b.txt") < 0 && l.indexOf("a.txt") >= 0, l);
}

// A huge flat directory is listed only up to the entry budget (issue #485):
// the listing stops at `maxEntries`, so a tiny budget ends the walk with a
// budget note instead of enumerating and sorting every name first.
unittest
{
    import std.file : mkdirRecurse, write, rmdirRecurse, tempDir;
    auto root = buildPath(tempDir, "nano-d-search-flat");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    mkdirRecurse(root);
    foreach (i; 0 .. 600) write(buildPath(root, format("f%04d.txt", i)), "");
    size_t visited, files;
    auto end = walkFiles(root, null, (string rel) { files++; return true; }, visited, 5);
    assert(end == WalkEnd.budget && visited == 5 && files == 5, format("%s %s %s", end, visited, files));
    // A budget equal to the entry count finishes; one less reports budget.
    end = walkFiles(root, null, (string rel) => true, visited, 600);
    assert(end == WalkEnd.done && visited == 600);
    end = walkFiles(root, null, (string rel) => true, visited, 599);
    assert(end == WalkEnd.budget && visited == 599);
}

// The budget is walk-wide: names buffered in ancestor listings count, so a
// wide nested tree can't enumerate past it (issue #485). A visitor stop after
// the budget was hit still reports the budget.
unittest
{
    import std.file : mkdirRecurse, write, rmdirRecurse, tempDir;
    auto root = buildPath(tempDir, "nano-d-search-wide");
    if (root.exists) rmdirRecurse(root);
    scope (exit) rmdirRecurse(root);
    foreach (d; 0 .. 10)
    {
        mkdirRecurse(buildPath(root, format("d%d", d)));
        foreach (i; 0 .. 10) write(buildPath(root, format("d%d", d), format("f%d", i)), "");
    }
    size_t visited, files;
    // 10 directories listed at the root leave room for 2 names in d0.
    auto end = walkFiles(root, null, (string rel) { files++; return true; }, visited, 12);
    assert(end == WalkEnd.budget && files == 2, format("%s %s %s", end, visited, files));
    files = 0;
    end = walkFiles(root, null, (string rel) => ++files < 2, visited, 12);
    assert(end == WalkEnd.budget && files == 2, format("%s %s", end, files));
    // Without a budget hit, a visitor stop is just a stop.
    end = walkFiles(root, null, (string rel) => false, visited);
    assert(end == WalkEnd.stopped);
}
