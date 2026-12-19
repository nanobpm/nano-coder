/// Instruction files as values: what was read from disk (`Read`, `DirRead`,
/// `RuleRead`, all gathered by `nano.instructions`) and what has been shown
/// to the model (`State`), with pure transitions between them.
///
/// The shell reads; this module decides. `begin` turns the files read at
/// session start into the system prompt's files, `attach` decides what a
/// file-tool call adds to its result (nested directories' files, rules
/// scoped with `paths:`), `forget` lets them attach again after compaction,
/// and `render` writes the system prompt's section. Nothing here touches the
/// disk, so whether instructions changed is a comparison of two reads.
module nano.instruction_state;
@safe:

import std.algorithm : canFind, endsWith;
import std.format : format;
import nano.paths : startsWithPath;

pure:

/// Cap on everything added to the system prompt (and to one tool result).
enum size_t maxTotalBytes = 64 * 1024;

enum omittedMarker = "\n\n[omitted: instruction size limit reached; read the remaining files with read_file]";

/// Where a loaded file came from.
enum Kind { user, project, local, rule, imported }

/// A file shown to the model.
struct InstructionFile
{
    string path, text;
    Kind kind;
    /// For `Kind.imported`: the file whose `@path` imported this one.
    string importedBy;
    /// From the user's own configuration rather than the repository.
    bool user;
    /// The directory whose search loaded this file (also via imports), or
    /// null for files loaded outside any directory search.
    string searchDir;
}

/// What to load besides the per-directory project files.
struct Options
{
    /// File names tried in each directory; the first that exists is used.
    string[] names;
    /// User instruction files (`~` already expanded); all that exist load.
    string[] userFiles;
    /// User rules directories.
    string[] userRulesDirs;
    /// Let imports in project files resolve outside the repository.
    bool importsOutsideProject;

    static Options project(const string[] names) pure { Options o; o.names = names.dup; return o; }
}

/// One file as read. Its imports are keys into the same `Graph`: a file
/// imported from many places is read, stored and compared once.
struct Read
{
    /// As found, and canonical (the key that shows a file only once).
    string path, real_;
    /// Null when the file is missing, unreadable or empty.
    string text;
    Kind kind;
    bool user;
    /// Set when the file, or the import leading to it, was refused (outside
    /// the repository, ...): the warning to record. Nothing loads.
    string refused;
    /// What this file imports, in order.
    string[] imports;
    /// For an unscoped rule (`text` is its stripped body), the whole file,
    /// so moving between a rule and an import is compared like with like.
    string source;
    /// Other paths the reader reached this same file by and deduplicated
    /// away (another spelling of its directory, a second import name), so a
    /// reload can still pair a retargeted symlink by any of its names.
    string[] aliases;
}
static assert(__traits(identifier, Read.tupleof[$ - 1]) == "aliases", "sameFiles skips the last field");

/// Files read together, by key. Two graphs are equal when the files say
/// the same; comparing them visits each file once.
alias Graph = Read[string];

/// A file read at session start, or a warning raised while reading.
struct Source
{
    /// The directory searched, or null (user files, rules).
    string searchDir;
    /// Key into `Startup.graph`.
    string key;
}

/// One directory's files as read: the first of the configured names that
/// exists, then the personal files (present or not, so adding one changes
/// the read).
struct DirRead
{
    string dir;
    /// Keys into `graph`.
    string[] files;
    Graph graph;
}

/// A rule scoped with `paths:`, attached when a matching file is touched.
struct RuleRead
{
    string path, real_;
    /// The whole file, and the body after the front matter.
    string source, body;
    bool user;
    /// What the body imports: keys into `Startup.graph`.
    string[] imports;
    /// Other paths the same rule file was reached by (a symlinked rules
    /// directory), deduplicated away; used only to pair reload changes.
    string[] aliases;
}
static assert(__traits(identifier, RuleRead.tupleof[$ - 1]) == "aliases", "sameFiles skips the last field");

/// Everything read at session start, fixed for the session.
struct Startup
{
    /// Git root (or the working directory outside a repository), and the
    /// home directory, for display.
    string root, home;
    /// User files, rules and the root-to-cwd directories' files, in order.
    Source[] sources;
    /// The directories searched at start.
    string[] initialDirs;
    RuleRead[] rules;
    /// Every file read at start, by key.
    Graph graph;
}

/// What has been shown to the model.
struct State
{
    /// The system prompt's files.
    InstructionFile[] loaded;
    /// Canonical paths shown (in the prompt or a tool result), and those
    /// shown at start.
    string[] seen, initialSeen;
    /// Nested directories whose files all attached, with what they read
    /// (deferred ones too, so an edit there is seen).
    string[] searched;
    DirRead[] searchedReads;
    /// Files deferred by the budget, attached first when their directory is
    /// searched again (they stay in `seen`; an edit to one changes the
    /// directory's read, which reloads everything).
    InstructionFile[] pending;
    /// Paths of nested files and scoped rules attached to tool results.
    string[] nestedAttached, attachedRules;
    /// Diagnostics, each once.
    string[] warnings;
}

/// Whether two session starts read the same files (instructions unchanged).
bool sameFiles(const Startup a, const Startup b)
{
    // Alias names alone are no change to what is read.
    if (a.root != b.root || a.sources != b.sources || a.rules.length != b.rules.length
        || a.graph.length != b.graph.length)
        return false;
    foreach (i, r; a.rules)
        if (!sameButAliases(r, b.rules[i])) return false;
    foreach (k, r; a.graph)
    {
        auto o = k in b.graph;
        if (o is null || !sameButAliases(r, *o)) return false;
    }
    return true;
}

/// Whether two reads of one nested directory say the same, alias names
/// aside: a new name for a file already read is no instruction change, so
/// it must not reload (and re-attach) the nested instructions.
bool sameDirRead(const DirRead a, const DirRead b)
{
    if (a.dir != b.dir || a.files != b.files || a.graph.length != b.graph.length) return false;
    foreach (k, r; a.graph)
    {
        auto o = k in b.graph;
        if (o is null || !sameButAliases(r, *o)) return false;
    }
    return true;
}

unittest // sameDirRead ignores alias names only
{
    DirRead a, b;
    a.dir = b.dir = "/r/pkg";
    a.files = b.files = ["/r/pkg/CLAUDE.md"];
    a.graph["/r/pkg/x.md"] = Read("/r/pkg/x.md", "/r/pkg/x.md", "x");
    b.graph["/r/pkg/x.md"] = Read("/r/pkg/x.md", "/r/pkg/x.md", "x");
    b.graph["/r/pkg/x.md"].aliases = ["/r/pkg/y.md"];
    assert(sameDirRead(a, b));
    b.graph["/r/pkg/x.md"].text = "changed";
    assert(!sameDirRead(a, b));
}

/// Whether two reads differ at most in their alias names (the last field).
private bool sameButAliases(T)(const ref T a, const ref T b)
{
    static foreach (i; 0 .. T.tupleof.length - 1)
        if (a.tupleof[i] != b.tupleof[i]) return false;
    return true;
}

/// Whether `a` and `b` read the same files under different alias names.
bool sameAliases(const Startup a, const Startup b)
{
    foreach (i, r; a.rules)
        if (i >= b.rules.length || r.aliases != b.rules[i].aliases) return false;
    foreach (k, r; a.graph)
    {
        auto o = k in b.graph;
        if (o is null || r.aliases != o.aliases) return false;
    }
    return true;
}

/// `a` with the alias names of `b`, which reads the same files
/// (`sameFiles`): a reload learns new names without any other change.
Startup withAliasesOf(const Startup a, const Startup b)
{
    auto out_ = Startup(a.root, a.home, a.sources.dup, a.initialDirs.dup);
    foreach (i, r; a.rules)
        out_.rules ~= RuleRead(r.path, r.real_, r.source, r.body, r.user, r.imports.dup, b.rules[i].aliases.dup);
    foreach (k, f; a.graph)
        out_.graph[k] = Read(f.path, f.real_, f.text, f.kind, f.user, f.refused, f.imports.dup, f.source,
            b.graph[k].aliases.dup);
    return out_;
}

/// Repository-relative, `~/`-relative, or as given.
string display(string path, string root, string home)
{
    if (path == root) return "";
    if (startsWithPath(path, root)) return path[root.length + (root.endsWith("/") ? 0 : 1) .. $];
    if (home !is null && startsWithPath(path, home) && path != home)
        return "~/" ~ path[home.length + (home.endsWith("/") ? 0 : 1) .. $];
    return path;
}

/// The system prompt's files and the state at session start.
State begin(const Startup st)
{
    Acc acc;
    foreach (s; st.sources) acc.flatten(st.graph, s.key, null, s.searchDir);
    State s;
    s.loaded = acc.files;
    s.seen = acc.seen;
    s.initialSeen = acc.seen.dup;
    s.warnings = acc.warnings;
    return s;
}

/// Whether `dir` still has files to attach (not searched at start or since).
bool needsRead(const State s, const Startup st, string dir)
{
    return !st.initialDirs.canFind(dir) && !s.searched.canFind(dir);
}

/// What `attach` returns: the new state and the text for the tool result
/// (null when nothing applies).
struct Attached
{
    State state;
    string text;
}

/// Instructions for a file-tool call: the files of `dirs` (the directories
/// from the root down to the touched path that `needsRead`, as read now),
/// outermost first, then the scoped rules whose patterns matched (`ruleHits`,
/// one per `st.rules`; considered only when `inRoot`). Each shows once; what
/// doesn't fit in the budget is deferred and attaches on a later call.
Attached attach(const State s, const Startup st, const DirRead[] dirs, const bool[] ruleHits, string rel, bool inRoot)
{
    State n = copy(s);
    string out_;
    size_t budget = maxTotalBytes - omittedMarker.length;
    bool truncated;
    string show(string p) { return display(p, st.root, st.home); }
    foreach (d; dirs)
    {
        if (!needsRead(n, st, d.dir)) continue;
        Acc acc;
        InstructionFile[] stillPending;
        foreach (f; n.pending) (f.searchDir == d.dir ? acc.files : stillPending) ~= f;
        n.pending = stillPending;
        acc.seen = n.seen;
        acc.warnings = n.warnings;
        foreach (f; d.files) acc.flatten(d.graph, f, null, d.dir);
        n.warnings = acc.warnings;
        n.seen = acc.seen;
        size_t rendered;
        foreach (f; acc.files)
        {
            string note;
            if (f.kind == Kind.imported)
                note = format("[%s (imported by %s) applies with it:]", show(f.path), show(f.importedBy));
            else
            {
                import std.path : dirName;
                auto scope_ = show(f.searchDir !is null ? f.searchDir : f.path.dirName);
                note = format("[Instructions from %s apply to files under %s/. Follow them for changes there:]",
                    show(f.path), scope_.length ? scope_ : ".");
            }
            auto section = format("\n\n%s\n%s", note, f.text);
            if (section.length > budget)
            {
                warn(n.warnings, format("deferred %s: instruction size limit reached; it stays pending and attaches "
                    ~ "once budget frees (e.g. after compaction)", show(f.path)));
                truncated = true;
                break;
            }
            budget -= section.length;
            out_ ~= section;
            ++rendered;
        }
        foreach (f; acc.files[0 .. rendered]) n.nestedAttached ~= f.path;
        n.pending ~= acc.files[rendered .. $];
        // The first read stands until compaction: a retried deferral keeps
        // its pending text, so a later read must not hide an edit.
        if (!n.searchedReads.canFind!(r => r.dir == d.dir)) n.searchedReads ~= dupRead(d);
        if (truncated) break;
        n.searched ~= d.dir;
    }
    if (!truncated && inRoot)
        foreach (i, rule; st.rules)
        {
            if (n.attachedRules.canFind(rule.path) || i >= ruleHits.length || !ruleHits[i]) continue;
            if (n.seen.canFind(rule.real_)) { n.attachedRules ~= rule.path; continue; }
            auto seen = n.seen ~ rule.real_;
            auto warnings = n.warnings.dup;
            string text = rule.body;
            ruleImports(st.graph, rule.imports, rule.path, st, seen, warnings, text);
            auto section = format("\n\n[Rule %s applies to %s. Follow it for changes to matching files:]\n%s",
                show(rule.path), rel, text);
            n.warnings = warnings;
            if (section.length > budget)
            {
                warn(n.warnings, format("deferred rule %s: instruction size limit reached; it stays pending and "
                    ~ "attaches once budget frees (e.g. after compaction)", show(rule.path)));
                truncated = true;
                break;
            }
            budget -= section.length;
            out_ ~= section;
            n.seen = seen;
            n.attachedRules ~= rule.path;
        }
    if (truncated) out_ ~= omittedMarker;
    return Attached(n, out_.length ? out_ : null);
}

/// After compaction, nested instructions attached to old tool results may be
/// gone: let them attach again.
State forget(const State s)
{
    State n = copy(s);
    n.seen = s.initialSeen.dup;
    n.searched = null;
    n.searchedReads = null;
    n.pending = null;
    n.nestedAttached = null;
    n.attachedRules = null;
    return n;
}

/// Text appended to the system prompt (empty when nothing was found).
string render(const Startup st, const State s)
{
    string out_;
    size_t budget = maxTotalBytes - omittedMarker.length;
    bool truncated;
    static immutable groups = [
        "\n\n# Your instructions\n\nThese instruction files are the user's own, for every project. Follow them.",
        "\n\n# Repository instructions\n\nThese instruction files come from the repository you are working in. "
            ~ "Read and follow them before and while making changes. Files in deeper directories refine the ones above them.",
    ];
    outer: foreach (g, header; groups)
    {
        bool user = g == 0;
        const(InstructionFile)[] files;
        foreach (ref f; s.loaded) if (f.user == user) files ~= f;
        if (!files.length) continue;
        if (header.length > budget) { truncated = true; break; }
        budget -= header.length;
        out_ ~= header;
        foreach (ref f; files)
        {
            auto section = format("\n\n## %s\n\n%s", heading(f, st), f.text);
            if (section.length > budget) { truncated = true; break outer; }
            budget -= section.length;
            out_ ~= section;
        }
    }
    if (truncated) out_ ~= omittedMarker;
    return out_;
}

/// Files in the prompt or attached, for the banner, `/context` and ACP.
string[] loadedPaths(const Startup st, const State s)
{
    string[] out_;
    foreach (ref f; s.loaded) out_ ~= f.path;
    out_ ~= s.nestedAttached;
    foreach (r; st.rules) if (s.attachedRules.canFind(r.path)) out_ ~= r.path;
    return out_;
}

/// Rules not attached yet.
string[] onDemandPaths(const Startup st, const State s)
{
    string[] out_;
    foreach (r; st.rules) if (!s.attachedRules.canFind(r.path)) out_ ~= r.path;
    return out_;
}

/// How one instruction file differs between two reads.
/// `imported`/`unimported`: the same text, now reached only through
/// another file's `@path` import (or no longer): the prompt shows it under
/// its importer, so it is reported without being called edited.
enum ChangeKind { edited, added, removed, workingDirectory, imported, unimported }

/// One difference between two reads of the instruction files, named for
/// the user so a reload says what it follows (`display` path, as in
/// `/context`).
struct Change
{
    ChangeKind kind;
    /// Display path (or the new working directory).
    string name;
}

private bool present(const Read r) { return r.text !is null && r.refused is null; }

/// A file's text across a read, the names it is reached by, and whether it
/// is reached only as an import (no rule or project/user entry of its own).
private struct Entry
{
    string text;
    bool importedOnly;
    string[] names;
    /// An unscoped rule's own read (its stripped body), kept apart from
    /// `text` (its other reads, such as the full source as an import).
    string rule;
    bool hasRule;
    /// An unscoped rule's whole files (normalised, sorted and joined).
    string ruleSource;
    /// Every distinct read, sorted and joined.
    string all;
}

/// Whether `x` and `y` say the same. For an unscoped rule in both, its own
/// read decides, and its other reads only when both have them: an import of
/// an unchanged rule appearing or going is no edit, a front-matter edit
/// seen through an import still is. When only one side has a rule read (a
/// rule symlink added or removed while its target stays imported), the
/// full-source reads both have decide, so the stripped body is no edit.
private bool sameText(const Entry x, const Entry y)
{
    if (x.hasRule != y.hasRule && x.text.length && y.text.length)
        return x.text == y.text;
    // A rule only on one side, an import only on the other: the rule's
    // whole file against the import's full source.
    if (x.hasRule != y.hasRule && x.ruleSource.length + y.ruleSource.length)
    {
        const r = x.hasRule ? x : y, i = x.hasRule ? y : x;
        if (!r.text.length && i.text.length) return r.ruleSource == i.text;
    }
    if (!x.hasRule || !y.hasRule)
        return x.all == y.all;
    if (x.rule != y.rule) return false;
    if (x.text.length && y.text.length) return x.text == y.text;
    // An import appeared or went: the side with it has the full source,
    // the other its rule's whole file, so a front-matter edit still shows.
    if (x.text.length && y.ruleSource.length) return x.text == y.ruleSource;
    if (y.text.length && x.ruleSource.length) return y.text == x.ruleSource;
    return true;
}

/// Each present file's text by canonical path (`real_`, else the path):
/// graph reads and rule sources together, so a file reached at several
/// depths, through an alias (a symlink, another spelling of the path), or
/// moving between the graph and the rules, is one entry. Texts are
/// `normalised`, so a line-ending-only save (CRLF vs LF) is never an edit.
private Entry[string] textsByFile(const Startup st, string root, string home)
{
    import std.algorithm : canFind, sort;
    import std.algorithm : uniq;
    import std.array : array, join;
    // A file read under several keys (an unscoped rule's stripped body and
    // its full source as an import) keeps each distinct read, sorted and
    // joined, so the comparison is deterministic, sees an edit to either,
    // and ignores the same text reached at more or fewer import depths.
    // An unscoped rule is in the graph as its stripped body (`Kind.rule`)
    // and, when imported, as its full source: the rule's own read is the one
    // compared, so an import added or dropped to an unchanged rule is no edit.
    string[][string] reads, ruleReads, ruleSources, names;
    bool[string] own;
    void name(string id, string path)
    {
        auto ns = &names.require(id, null);
        const n = display(path, root, home);
        if (!(*ns).canFind(n)) *ns ~= n;
    }
    foreach (k, r; st.graph)
    {
        if (!present(r)) continue;
        const path = r.path.length ? r.path : k;
        if (path is null) continue;
        const id = r.real_.length ? r.real_ : path;
        name(id, path);
        foreach (al; r.aliases) name(id, al);
        auto t = &(r.kind == Kind.rule ? ruleReads : reads).require(id, null);
        const n = normalised(r.text);
        if (!(*t).canFind(n)) *t ~= n;
        if (r.kind == Kind.rule && r.source.length)
        {
            auto src = &ruleSources.require(id, null);
            const ns = normalised(r.source);
            if (!(*src).canFind(ns)) *src ~= ns;
        }
        if (r.kind != Kind.imported) own[id] = true;
    }
    Entry[string] out_;
    foreach (id, ts; reads) { ts.sort(); out_[id] = Entry(ts.join("\0"), !(id in own)); }
    foreach (id, ref e; out_) e.all = e.text;
    foreach (id, ts; ruleReads)
    {
        ts.sort();
        auto every = reads.get(id, null) ~ ts;
        every.sort();
        auto e = &out_.require(id, Entry(null, false));
        e.rule = ts.join("\0");
        e.hasRule = true;
        auto srcs = ruleSources.get(id, null).dup;
        srcs.sort();
        e.ruleSource = srcs.join("\0");
        e.importedOnly = false;
        e.all = every.uniq.array.join("\0");
    }
    foreach (r; st.rules)
    {
        const id = r.real_.length ? r.real_ : r.path;
        name(id, r.path);
        foreach (al; r.aliases) name(id, al);
        out_[id] = Entry(normalised(r.source), false);
        out_[id].all = out_[id].text;
    }
    foreach (id, ref e; out_) { auto ns = names[id].dup; ns.sort(); e.names = ns; }
    return out_;
}

/// `text` as it bears on the rules: line endings unified and trailing
/// blank lines at the end of the file dropped, so a re-save that changes
/// none of what the model reads is no edit. Whitespace within and at the end
/// of a line is kept: two trailing spaces are a Markdown hard break.
private string normalised(string text)
{
    import std.array : join;
    import std.string : lineSplitter, stripRight;
    string[] lines;
    foreach (l; text.lineSplitter) lines ~= l;
    while (lines.length && !lines[$ - 1].stripRight.length) lines = lines[0 .. $ - 1];
    return lines.join("\n");
}

/// What differs between the instructions read at `old`'s start and a fresh
/// read: each file edited, added or removed (rules by their source too),
/// once per file. A file counts as edited only when its own text changed:
/// an import target appearing is that target's addition, not its importer's
/// edit. A file whose text is unchanged but that moved into (or out of)
/// being reached only by import is `imported` (`unimported`), never
/// `edited`. Empty when the same files say the same (after `normalised`:
/// CRLF vs LF is no edit), whatever was attached since or however the
/// files are ordered.
Change[] changes(const Startup old, const Startup fresh)
{
    import std.algorithm : canFind, sort;
    const root = fresh.root.length ? fresh.root : old.root;
    const home = fresh.home.length ? fresh.home : old.home;
    auto a = textsByFile(old, root, home), b = textsByFile(fresh, root, home);
    // Pair each file of one read with the same file in the other: by
    // canonical path, else by a shared name (a symlink retargeted, an alias
    // now canonical), so one file is one change, never an add plus a remove.
    struct Pair { Entry x, y; bool hasX, hasY; }
    Pair[] pairs;
    bool[string] taken;
    string[] loose;
    foreach (id, e; a)
        if (auto y = id in b) { pairs ~= Pair(e, *y, true, true); taken[id] = true; }
        else loose ~= id;
    // The rest pair by shared name as a maximum matching (augmenting paths
    // over sorted ids), so the result never depends on hash order and pairs
    // as many as can be: a split or merge of aliases is no add plus remove.
    string[] free;
    foreach (id, y; b) if (!(id in a)) free ~= id;
    loose.sort();
    free.sort();
    string[string] owner; // fresh id -> old id
    bool shares(string x, string y) { return b[y].names.canFind!(n => a[x].names.canFind(n)); }
    bool augment(string x, ref bool[string] seen)
    {
        foreach (y; free)
            if (!(y in seen) && shares(x, y))
            {
                seen[y] = true;
                if (!(y in owner) || augment(owner[y], seen)) { owner[y] = x; return true; }
            }
        return false;
    }
    foreach (x; loose) { bool[string] seen; augment(x, seen); }
    string[string] partner;
    foreach (y, x; owner) partner[x] = y;
    foreach (x; loose)
        if (auto y = x in partner) { pairs ~= Pair(a[x], b[*y], true, true); taken[*y] = true; }
        else pairs ~= Pair(a[x], Entry.init, true, false);
    foreach (id, y; b) if (!(id in taken)) pairs ~= Pair(Entry.init, y, false, true);
    Change[] out_;
    foreach (p; pairs)
    {
        // Named as the fresh read shows it (first name in sort order).
        const n = (p.hasY ? p.y : p.x).names[0];
        if (p.hasX && p.hasY)
        {
            if (!sameText(p.x, p.y)) out_ ~= Change(ChangeKind.edited, n);
            else if (p.x.importedOnly != p.y.importedOnly)
                out_ ~= Change(p.y.importedOnly ? ChangeKind.imported : ChangeKind.unimported, n);
        }
        else if (p.hasY) out_ ~= Change(ChangeKind.added, n);
        else out_ ~= Change(ChangeKind.removed, n);
    }
    out_.sort!((l, r) => l.name < r.name || (l.name == r.name && l.kind < r.kind));
    return out_;
}

/// The one-line notice for a reload, at most `cap` names then "+N more".
string describe(const Change[] list, size_t cap = 3)
{
    import std.array : join;
    string[] parts;
    foreach (c0; list[0 .. list.length < cap ? list.length : cap])
    {
        // Names come from the file system: keep the notice one plain line.
        auto c = Change(c0.kind, singleLine(c0.name));
        final switch (c.kind)
        {
            case ChangeKind.edited: parts ~= c.name ~ " edited"; break;
            case ChangeKind.added: parts ~= c.name ~ " added"; break;
            case ChangeKind.removed: parts ~= c.name ~ " removed"; break;
            case ChangeKind.workingDirectory: parts ~= "working directory changed to " ~ c.name; break;
            case ChangeKind.imported: parts ~= c.name ~ " now imported"; break;
            case ChangeKind.unimported: parts ~= c.name ~ " no longer imported"; break;
        }
    }
    if (list.length > cap) parts ~= format("+%s more", list.length - cap);
    return "[instructions reloaded: " ~ parts.join(", ") ~ "]";
}

/// `s` without control characters or line/paragraph separators, and with
/// private-use characters (the frame renderer's markers, `nano.frame`)
/// shown as U+FFFD, so a file name renders literally.
private string singleLine(string s) pure
{
    import std.utf : encode;
    string out_;
    foreach (dchar c; s)
        if (c >= 0xE000 && c <= 0xF8FF) out_ ~= "\uFFFD";
        else if (!(c < 0x20 || (c >= 0x7f && c < 0xa0) || c == '\u2028' || c == '\u2029')) { char[4] b; out_ ~= b[0 .. encode(b, c)].idup; }
    return out_;
}

unittest
{
    assert(describe([Change(ChangeKind.edited, "a\nb\x1b[2Jc")]) == "[instructions reloaded: ab[2Jc edited]");
    assert(describe([Change(ChangeKind.workingDirectory, "~/x\ry")])
        == "[instructions reloaded: working directory changed to ~/xy]");
    // Frame markers in a name render literally, not as markup.
    assert(describe([Change(ChangeKind.added, "a\uE003b\uE002c\uE000d\uE00Ae.md")])
        == "[instructions reloaded: a\uFFFDb\uFFFDc\uFFFDd\uFFFDe.md added]");
}

private:

/// Files gathered from reads, showing each once.
struct Acc
{
    InstructionFile[] files;
    string[] seen, warnings;

    /// The file at `key` and its imports, depth first, as the model sees
    /// them. A file expands only when first shown, so this is linear.
    void flatten(const Graph g, string key, string importedBy, string searchDir) pure
    {
        const r = key in g;
        if (r is null) return;
        if (r.refused.length) { warn(warnings, r.refused); return; }
        if (r.text is null || seen.canFind(r.real_)) return;
        seen ~= r.real_;
        files ~= InstructionFile(r.path, r.text, r.kind, importedBy, r.user, searchDir);
        foreach (c; r.imports) flatten(g, c, r.path, searchDir);
    }
}

/// A scoped rule's imports, appended under headings; each file once.
void ruleImports(const Graph g, const string[] imports, string from, const Startup st, ref string[] seen,
    ref string[] warnings, ref string out_)
{
    foreach (key; imports)
    {
        const c = key in g;
        if (c is null) continue;
        if (c.refused.length) { warn(warnings, c.refused); continue; }
        if (seen.canFind(c.real_)) continue;
        seen ~= c.real_;
        if (c.text is null) continue;
        out_ ~= format("\n\n## %s (imported by %s)\n\n%s", display(c.path, st.root, st.home),
            display(from, st.root, st.home), c.text);
        ruleImports(g, c.imports, c.path, st, seen, warnings, out_);
    }
}

void warn(ref string[] warnings, string message)
{
    if (!warnings.canFind(message)) warnings ~= message;
}

string heading(const ref InstructionFile f, const Startup st)
{
    string show(string p) { return display(p, st.root, st.home); }
    final switch (f.kind)
    {
        case Kind.imported: return format("%s (imported by %s)", show(f.path), show(f.importedBy));
        case Kind.rule: return show(f.path) ~ " (rule)";
        case Kind.local: return show(f.path) ~ " (personal, not committed)";
        case Kind.user, Kind.project: return show(f.path);
    }
}

DirRead dupRead(const DirRead d)
{
    auto r = DirRead(d.dir, d.files.dup);
    foreach (k, f; d.graph) r.graph[k] = Read(f.path, f.real_, f.text, f.kind, f.user, f.refused, f.imports.dup, f.source, f.aliases.dup);
    return r;
}

State copy(const State s)
{
    State n;
    n.loaded = s.loaded.dup;
    n.seen = s.seen.dup;
    n.initialSeen = s.initialSeen.dup;
    n.searched = s.searched.dup;
    foreach (r; s.searchedReads) n.searchedReads ~= dupRead(r);
    n.pending = s.pending.dup;
    n.nestedAttached = s.nestedAttached.dup;
    n.attachedRules = s.attachedRules.dup;
    n.warnings = s.warnings.dup;
    return n;
}

// Tests of the transitions on hand-made reads, with no disk.

version (unittest) string file(ref Graph g, string path, string text, string[] imports = null, Kind kind = Kind.project)
{
    g[path] = Read(path, path, text, kind, false, null, imports);
    return path;
}

unittest // begin shows each file once, imports depth first, warnings once
{
    Startup st;
    st.root = "/r";
    file(st.graph, "/r/s.md", "shared", null, Kind.imported);
    st.graph["!refused"] = Read(null, null, null, Kind.imported, false, "skipped import");
    st.sources = [Source("/r", file(st.graph, "/r/CLAUDE.md", "top", ["/r/s.md", "!refused", "/r/s.md"]))];
    st.initialDirs = ["/r"];
    auto s = begin(st);
    assert(s.loaded.length == 2 && s.loaded[1].text == "shared" && s.warnings == ["skipped import"]);
    assert(render(st, s).canFind("## s.md (imported by CLAUDE.md)"));
}

unittest // a dense import graph flattens in linear time
{
    import std.conv : to;
    Startup st;
    string[] all;
    foreach (i; 0 .. 50) all ~= "/r/" ~ i.to!string;
    foreach (k; all) file(st.graph, k, "t" ~ k, all, Kind.imported);
    st.sources = [Source(null, file(st.graph, "/r/CLAUDE.md", "top", all))];
    assert(begin(st).loaded.length == 51);
    assert(sameFiles(st, st));
}

unittest // attach: a directory once, deferral re-reads, forget starts over
{
    Startup st;
    st.root = "/r";
    st.initialDirs = ["/r"];
    auto s = begin(st);
    DirRead pkg = DirRead("/r/pkg");
    pkg.files = [file(pkg.graph, "/r/pkg/AGENTS.md", "pkg rule")];
    assert(needsRead(s, st, "/r/pkg") && !needsRead(s, st, "/r"));
    auto a = attach(s, st, [pkg], null, "pkg/x", true);
    assert(a.text.canFind("pkg rule") && !needsRead(a.state, st, "/r/pkg"));
    assert(a.state.searchedReads == [pkg] && loadedPaths(st, a.state) == ["/r/pkg/AGENTS.md"]);
    assert(attach(a.state, st, [pkg], null, "pkg/y", true).text is null);
    auto f = forget(a.state);
    assert(needsRead(f, st, "/r/pkg") && attach(f, st, [pkg], null, "pkg/x", true).text.canFind("pkg rule"));
    // Too big: deferred and pending, retried on the next call; after
    // compaction the directory is read afresh.
    import std.array : replicate;
    DirRead big = DirRead("/r/big");
    big.files = [file(big.graph, "/r/big/AGENTS.md", "x".replicate(maxTotalBytes))];
    auto d = attach(s, st, [big], null, "big/x", true);
    assert(d.text == omittedMarker && needsRead(d.state, st, "/r/big") && d.state.warnings[0].canFind("deferred"));
    assert(d.state.pending.length == 1 && attach(d.state, st, [big], null, "big/x", true).text == omittedMarker);
    DirRead small = DirRead("/r/big");
    small.files = [file(small.graph, "/r/big/AGENTS.md", "fits now")];
    assert(attach(forget(d.state), st, [small], null, "big/x", true).text.canFind("fits now"));
}

unittest // scoped rules: matched ones attach once with their imports
{
    Startup st;
    st.root = "/r";
    file(st.graph, "/r/d.md", "detail", null, Kind.imported);
    st.rules = [RuleRead("/r/rules/a.md", "/r/rules/a.md", "src", "rule a", false, ["/r/d.md"]),
        RuleRead("/r/rules/b.md", "/r/rules/b.md", "src", "rule b", false)];
    auto s = begin(st);
    auto a = attach(s, st, null, [true, false], "a/x", true);
    assert(a.text.canFind("rule a") && a.text.canFind("## d.md (imported by rules/a.md)") && !a.text.canFind("rule b"));
    assert(onDemandPaths(st, a.state) == ["/r/rules/b.md"]);
    assert(attach(a.state, st, null, [true, false], "a/y", true).text is null);
    assert(attach(s, st, null, [true, true], "x", false).text is null, "outside the root: no rules");
}

unittest // sameFiles compares what was read
{
    Startup a, b;
    a.root = b.root = "/r";
    a.sources = [Source("/r", file(a.graph, "/r/AGENTS.md", "one"))];
    b.sources = [Source("/r", file(b.graph, "/r/AGENTS.md", "one"))];
    assert(sameFiles(a, b));
    b.graph["/r/AGENTS.md"].text = "two";
    assert(!sameFiles(a, b));
    b.graph["/r/AGENTS.md"].text = "one";
    b.rules = [RuleRead("/r/x.md", "/r/x.md", "s", "b", false)];
    assert(!sameFiles(a, b));
}

unittest // changes names edited, added and removed files; nothing when the same
{
    Startup a, b;
    a.root = b.root = "/r";
    a.sources = [Source("/r", file(a.graph, "/r/AGENTS.md", "one")),
        Source("/r", file(a.graph, "/r/old.md", "gone"))];
    b.sources = [Source("/r", file(b.graph, "/r/AGENTS.md", "one"))];
    file(b.graph, "/r/old.md", null);
    assert(changes(a, a) is null);
    assert(changes(a, b) == [Change(ChangeKind.removed, "old.md")]);
    b.graph["/r/AGENTS.md"].text = "two";
    b.sources ~= Source("/r/docs", file(b.graph, "/r/docs/AGENTS.md", "new"));
    auto c = changes(a, b);
    assert(c == [Change(ChangeKind.edited, "AGENTS.md"), Change(ChangeKind.added, "docs/AGENTS.md"),
        Change(ChangeKind.removed, "old.md")]);
    assert(describe(c) == "[instructions reloaded: AGENTS.md edited, docs/AGENTS.md added, old.md removed]");
    // Rules by source.
    Startup r1 = a, r2 = a;
    r1.rules = [RuleRead("/r/x.md", "/r/x.md", "s", "b", false)];
    r2.rules = [RuleRead("/r/x.md", "/r/x.md", "s2", "b2", false)];
    assert(changes(r1, r2) == [Change(ChangeKind.edited, "x.md")]);
    assert(changes(a, r1) == [Change(ChangeKind.added, "x.md")]);
    assert(changes(r1, a) == [Change(ChangeKind.removed, "x.md")]);
}

unittest // changes: importer unchanged, one entry per file, graph/rule moves are edits
{
    Startup a, b;
    a.root = b.root = "/r";
    // An import target appearing is the target's addition only.
    a.sources = [Source("/r", file(a.graph, "/r/CLAUDE.md", "@extra.md", ["/r/extra.md"]))];
    file(a.graph, "/r/extra.md", null);
    b.sources = [Source("/r", file(b.graph, "/r/CLAUDE.md", "@extra.md", ["/r/extra.md"]))];
    file(b.graph, "/r/extra.md", "hi");
    assert(changes(a, b) == [Change(ChangeKind.added, "extra.md")]);
    assert(changes(b, a) == [Change(ChangeKind.removed, "extra.md")]);
    // A file reached under two keys (another depth) is one edit.
    Startup c = b, d = b;
    c.graph = b.graph.dup; d.graph = b.graph.dup;
    c.graph["/r/extra.md#2"] = Read("/r/extra.md", "/r/extra.md", "hi", Kind.project, false, null, null);
    d.graph["/r/extra.md"].text = "ho";
    d.graph["/r/extra.md#2"] = Read("/r/extra.md", "/r/extra.md", "ho", Kind.project, false, null, null);
    assert(changes(c, d) == [Change(ChangeKind.edited, "extra.md")]);
    // The same text reached at one more (or one fewer) depth is no edit of
    // that file (only the reshaped graph is reported).
    assert(changes(b, c) is null && changes(c, b) is null);
    // Rules: an unchanged file, a reorder or a line-ending / trailing-blank
    // re-save is no change; per-line whitespace (a hard break) is.
    Startup u1, u2;
    u1.root = u2.root = "/r";
    u1.rules = [RuleRead("/r/x.md", "/r/x.md", "s\nt", "t", false), RuleRead("/r/y.md", "/r/y.md", "y", "y", false)];
    u2.rules = [RuleRead("/r/y.md", "/r/y.md", "y\r\n", "y", false), RuleRead("/r/x.md", "/r/x.md", "s\r\nt\n\n", "t", false)];
    assert(changes(u1, u1) is null && changes(u1, u2) is null && changes(u2, u1) is null);
    u2.rules[1].source = "s  \nt";
    assert(changes(u1, u2) == [Change(ChangeKind.edited, "x.md")]);
    assert(changes(u2, u1) == [Change(ChangeKind.edited, "x.md")]);
    u2.rules[1].source = "s\nu";
    assert(changes(u1, u2) == [Change(ChangeKind.edited, "x.md")]);
    // An unscoped rule gaining paths: moves from the graph to the rules.
    Startup g1, g2;
    g1.root = g2.root = "/r";
    file(g1.graph, "/r/rule.md", "body");
    g2.rules = [RuleRead("/r/rule.md", "/r/rule.md", "---\npaths: x\n---\nbody", "body", false)];
    assert(changes(g1, g2) == [Change(ChangeKind.edited, "rule.md")]);
    assert(changes(g2, g1) == [Change(ChangeKind.edited, "rule.md")]);
    // An unscoped rule also imported: its stripped body and full source both
    // count, so a front-matter-only edit is the rule's edit.
    Startup h1, h2;
    h1.root = h2.root = "/r";
    file(h1.graph, "/r/rule.md", "body", null, Kind.rule);
    h1.graph["/r/rule.md#i"] = Read("/r/rule.md", "/r/rule.md", "---\na: 1\n---\nbody", Kind.project, false, null, null);
    h2.graph = h1.graph.dup;
    h2.graph["/r/rule.md#i"] = Read("/r/rule.md", "/r/rule.md", "---\na: 2\n---\nbody", Kind.project, false, null, null);
    assert(changes(h1, h2) == [Change(ChangeKind.edited, "rule.md")]);
}

unittest // changes table: mixed line endings, with and without real edits; import transitions
{
    struct Case { string name, before, after; Change[] want; }
    const cases = [
        Case("LF to CRLF", "a\nb\n", "a\r\nb\r\n", null),
        Case("CRLF to LF", "a\r\nb\r\n", "a\nb\n", null),
        Case("mixed to LF", "a\r\nb\nc\r\n", "a\nb\nc\n", null),
        Case("mixed, same mix reordered", "a\nb\r\n", "a\r\nb\n", null),
        Case("CRLF plus a real edit", "a\nb\n", "a\r\nX\r\n", [Change(ChangeKind.edited, "AGENTS.md")]),
        Case("mixed plus a real edit", "a\r\nb\n", "a\nb\r\nc\n", [Change(ChangeKind.edited, "AGENTS.md")]),
        Case("old-Mac CR line endings", "a\rb\r", "a\nb\n", null),
    ];
    foreach (c; cases)
    {
        Startup a, b;
        a.root = b.root = "/r";
        a.sources = [Source("/r", file(a.graph, "/r/AGENTS.md", c.before))];
        b.sources = [Source("/r", file(b.graph, "/r/AGENTS.md", c.after))];
        assert(changes(a, b) == c.want, c.name);
        // Rules (compared by source) follow the same rule.
        Startup r1, r2;
        r1.root = r2.root = "/r";
        r1.rules = [RuleRead("/r/AGENTS.md", "/r/AGENTS.md", c.before, c.before, false)];
        r2.rules = [RuleRead("/r/AGENTS.md", "/r/AGENTS.md", c.after, c.after, false)];
        assert(changes(r1, r2) == c.want, "rule: " ~ c.name);
    }
    // Import transitions: an unscoped rule that becomes reached only as an
    // import (and back), same text and CRLF-only re-saved, is reported as
    // such, never as edited; with a real edit it is edited.
    Startup own, imp, impCrlf, impEdit;
    own.root = imp.root = impCrlf.root = impEdit.root = "/r";
    own.sources = [Source(null, file(own.graph, "/r/x.md", "body\n", null, Kind.rule))];
    imp.sources = [Source("/r", file(imp.graph, "/r/AGENTS.md", "@x.md", ["/r/x.md"]))];
    file(imp.graph, "/r/x.md", "body\n", null, Kind.imported);
    impCrlf.sources = imp.sources;
    file(impCrlf.graph, "/r/AGENTS.md", "@x.md", ["/r/x.md"]);
    file(impCrlf.graph, "/r/x.md", "body\r\n", null, Kind.imported);
    impEdit.sources = imp.sources;
    file(impEdit.graph, "/r/AGENTS.md", "@x.md", ["/r/x.md"]);
    file(impEdit.graph, "/r/x.md", "other\n", null, Kind.imported);
    const imported = Change(ChangeKind.imported, "x.md"), unimported = Change(ChangeKind.unimported, "x.md");
    const added = Change(ChangeKind.added, "AGENTS.md"), removed = Change(ChangeKind.removed, "AGENTS.md");
    assert(changes(own, imp) == [added, imported]);
    assert(changes(imp, own) == [removed, unimported]);
    assert(changes(own, impCrlf) == [added, imported]);
    assert(changes(impCrlf, own) == [removed, unimported]);
    assert(changes(own, impEdit) == [added, Change(ChangeKind.edited, "x.md")]);
    assert(changes(imp, impCrlf) is null);
    // An import added or removed altogether is that file's addition/removal.
    Startup bare;
    bare.root = "/r";
    bare.sources = [Source("/r", file(bare.graph, "/r/AGENTS.md", "@x.md", ["/r/x.md"]))];
    assert(changes(bare, imp) == [Change(ChangeKind.added, "x.md")]);
    assert(changes(imp, bare) == [Change(ChangeKind.removed, "x.md")]);
    assert(describe([imported, unimported])
        == "[instructions reloaded: x.md now imported, x.md no longer imported]");
}

unittest // describe: working directory and the cap
{
    assert(describe([Change(ChangeKind.workingDirectory, "~/workspace/foo")])
        == "[instructions reloaded: working directory changed to ~/workspace/foo]");
    auto many = [Change(ChangeKind.added, "a"), Change(ChangeKind.added, "b"), Change(ChangeKind.added, "c"),
        Change(ChangeKind.added, "d"), Change(ChangeKind.edited, "e")];
    assert(describe(many) == "[instructions reloaded: a added, b added, c added, +2 more]");
}

unittest // changes: an aliased import of an unchanged unscoped rule is no edit
{
    Startup a, b;
    a.root = b.root = "/r";
    a.sources = [Source("/r", file(a.graph, "/r/CLAUDE.md", "top"))];
    a.graph["/r/rules/u.md"] = Read("/r/rules/u.md", "/r/rules/u.md", "body", Kind.rule, false, null, null);
    b = a;
    b.graph = null;
    foreach (k, v; a.graph) b.graph[k] = v;
    // Added: the full source, front matter included, through an alias.
    b.graph["/r/CLAUDE.md"].imports = ["/r/alias.md"];
    b.graph["/r/alias.md"] = Read("/r/alias.md", "/r/rules/u.md", "---\nx: 1\n---\nbody", Kind.imported, false, null, null);
    assert(changes(a, b) is null && changes(b, a) is null);
    // A real edit to the rule still shows.
    b.graph["/r/rules/u.md"].text = "body2";
    const c = changes(a, b);
    assert(c.length == 1 && c[0].kind == ChangeKind.edited, "one edit, under either name");
}

unittest // changes: shared-name pairing is a maximum matching, not greedy
{
    Startup a, b;
    a.root = b.root = "/r";
    void at(ref Startup st, string path, string real_)
    { st.graph[path] = Read(path, real_, "same", Kind.project, false, null, null); }
    // Old A:{x,y}, B:{z}; fresh C:{x,z}, D:{y}: A-D and B-C pair everything.
    at(a, "/r/x.md", "/A"); at(a, "/r/y.md", "/A"); at(a, "/r/z.md", "/B");
    at(b, "/r/x.md", "/C"); at(b, "/r/z.md", "/C"); at(b, "/r/y.md", "/D");
    assert(changes(a, b) is null && changes(b, a) is null);
}

unittest // changes: aliased paths and rule imports are one file, one change
{
    Startup a, b;
    a.root = b.root = "/r";
    // The same file reached through a symlink alias is not an addition.
    a.sources = [Source("/r", file(a.graph, "/r/AGENTS.md", "one"))];
    b.sources = a.sources;
    file(b.graph, "/r/AGENTS.md", "one");
    b.graph["/r/link.md"] = Read("/r/link.md", "/r/AGENTS.md", "one", Kind.imported, false, null, null);
    assert(changes(a, b) is null && changes(b, a) is null);
    // An edit seen through both names is one edit.
    Startup c = b;
    c.graph = b.graph.dup;
    c.graph["/r/AGENTS.md"].text = "two";
    c.graph["/r/link.md"].text = "two";
    assert(changes(b, c) == [Change(ChangeKind.edited, "AGENTS.md")]);
    // A symlink retargeted (same name, new canonical file) is an edit, not
    // an add plus a remove.
    Startup s1, s2;
    s1.root = s2.root = "/r";
    s1.graph["/r/x.md"] = Read("/r/x.md", "/r/v1.md", "v1", Kind.project, false, null, null);
    s2.graph["/r/x.md"] = Read("/r/x.md", "/r/v2.md", "v2", Kind.project, false, null, null);
    assert(changes(s1, s2) == [Change(ChangeKind.edited, "x.md")]);
    s2.graph["/r/x.md"].text = "v1";
    assert(changes(s1, s2) is null);
    // A rule whose path is an alias of a graph file, and a rule's import
    // that is also a project file: one entry each, unchanged when unchanged.
    Startup r1, r2;
    r1.root = r2.root = "/r";
    file(r1.graph, "/r/d.md", "detail", null, Kind.imported);
    r1.rules = [RuleRead("/r/rules/a.md", "/r/real/a.md", "src", "rule", false, ["/r/d.md"])];
    r2.graph = r1.graph.dup;
    r2.graph["/r/d.md"] = Read("/r/d.md", "/r/d.md", "detail", Kind.imported, false, null, null);
    r2.graph["/r/alias-d.md"] = Read("/r/alias-d.md", "/r/d.md", "detail", Kind.imported, false, null, null);
    r2.rules = [RuleRead("/r/rules/a.md", "/r/real/a.md", "src", "rule", false, ["/r/alias-d.md"])];
    r2.graph["/r/real/a.md"] = Read("/r/real/a.md", "/r/real/a.md", "src", Kind.imported, false, null, null);
    assert(changes(r1, r2) is null && changes(r2, r1) is null);
    r2.graph["/r/d.md"].text = r2.graph["/r/alias-d.md"].text = "changed";
    assert(changes(r1, r2) == [Change(ChangeKind.edited, "alias-d.md")]);
    // Aliases don't inflate the cap: four names of two files are two changes.
    Startup m1, m2;
    m1.root = m2.root = "/r";
    foreach (n; ["/r/p.md", "/r/p2.md"]) m2.graph[n] = Read(n, "/r/p.md", "p", Kind.project, false, null, null);
    foreach (n; ["/r/q.md", "/r/q2.md"]) m2.graph[n] = Read(n, "/r/q.md", "q", Kind.project, false, null, null);
    assert(describe(changes(m1, m2)) == "[instructions reloaded: p.md added, q.md added]");
}

unittest // changes: a rule symlink added or removed over an imported file
{
    Startup a, b;
    a.root = b.root = "/r";
    a.sources = [Source("/r", file(a.graph, "/r/CLAUDE.md", "top", ["/r/doc.md"]))];
    a.graph["/r/doc.md"] = Read("/r/doc.md", "/r/doc.md", "---\nx: 1\n---\nbody", Kind.imported, false, null, null);
    b = a;
    b.graph = a.graph.dup;
    // A rule symlink to the imported file: the stripped body joins the reads.
    b.graph["/r/rules/u.md"] = Read("/r/rules/u.md", "/r/doc.md", "body", Kind.rule, false, null, null);
    assert(changes(a, b) == [Change(ChangeKind.unimported, "doc.md")]);
    assert(changes(b, a) == [Change(ChangeKind.imported, "doc.md")]);
    // A real edit to the source still shows.
    b.graph["/r/doc.md"].text = "---\nx: 2\n---\nbody";
    assert(changes(a, b).length == 1 && changes(a, b)[0].kind == ChangeKind.edited);
}

unittest // changes: an unscoped rule only, then the same file imported only
{
    Startup a, b;
    a.root = b.root = "/r";
    const src = "---\nx: 1\n---\nbody";
    a.sources = [Source("/r", file(a.graph, "/r/CLAUDE.md", "top"))];
    a.graph["/r/rules/u.md"] = Read("/r/rules/u.md", "/r/rules/u.md", "body", Kind.rule, false, null, null, src);
    b.sources = [Source("/r", file(b.graph, "/r/CLAUDE.md", "top", ["/r/rules/u.md"]))];
    b.graph["/r/rules/u.md"] = Read("/r/rules/u.md", "/r/rules/u.md", src, Kind.imported, false, null, null);
    foreach (c; [changes(a, b), changes(b, a)])
        foreach (ch; c) assert(ch.kind != ChangeKind.edited, "unchanged bytes are no edit");
    // A real front-matter edit in the same transition is one edit.
    b.graph["/r/rules/u.md"].text = "---\nx: 2\n---\nbody";
    foreach (c; [changes(a, b), changes(b, a)])
        assert(c.length == 1 && c[0].kind == ChangeKind.edited);
}

unittest // changes: a front-matter edit while an aliased import of a rule appears or goes
{
    Startup a, b;
    a.root = b.root = "/r";
    a.sources = [Source("/r", file(a.graph, "/r/CLAUDE.md", "top"))];
    a.graph["/r/rules/u.md"] = Read("/r/rules/u.md", "/r/rules/u.md", "body", Kind.rule, false, null, null,
        "---\nx: 1\n---\nbody");
    b.sources = [Source("/r", file(b.graph, "/r/CLAUDE.md", "top", ["/r/alias.md"]))];
    b.graph["/r/rules/u.md"] = Read("/r/rules/u.md", "/r/rules/u.md", "body", Kind.rule, false, null, null,
        "---\nx: 2\n---\nbody");
    b.graph["/r/alias.md"] = Read("/r/alias.md", "/r/rules/u.md", "---\nx: 2\n---\nbody", Kind.imported, false, null, null);
    // First import added (a -> b) and last import removed (b -> a).
    foreach (c; [changes(a, b), changes(b, a)])
        assert(c.length == 1 && c[0].kind == ChangeKind.edited, "the front-matter edit shows");
    // Without the edit, the import appearing or going is no edit.
    b.graph["/r/rules/u.md"].source = "---\nx: 1\n---\nbody";
    b.graph["/r/alias.md"].text = "---\nx: 1\n---\nbody";
    foreach (c; [changes(a, b), changes(b, a)])
        foreach (ch; c) assert(ch.kind != ChangeKind.edited);
}
