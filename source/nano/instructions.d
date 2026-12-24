/// Instruction files: the user's own (`~/.claude/CLAUDE.md`, `~/.agents/AGENTS.md`,
/// `~/.claude/rules/`) and the repository's (AGENTS.md and friends,
/// `CLAUDE.local.md`, `.claude/rules/`), with Claude Code's `@path` imports
/// (port of `instructions.rs`).
///
/// At session start the user's files come first, then the files from the git
/// root down to the working directory, outermost first. Files in deeper
/// directories, and rules scoped with `paths:` front matter, are attached to
/// the first file-tool result that touches a matching path.
///
/// Imports in project files may not leave the repository unless
/// `instruction_imports_outside_project` is set: a committed `CLAUDE.md` must
/// not be able to send `~/.ssh/...` to the model provider.
module nano.instructions;

@safe:

import std.algorithm : canFind, startsWith, endsWith, countUntil, sort, filter;
import std.array : array, join, split;
import std.format : format;
import std.path : buildPath, baseName, dirName, extension;
import std.regex : Regex, regex, matchFirst;
import std.string : strip, stripLeft, stripRight, indexOf, lineSplitter, KeepTerminator;
import std.uni : isWhite;
import nano.option : Option, some, match, unwrap, ifSome;
import nano.paths : canonicalize, startsWithPath, isSymlink, homeDir;
public import nano.instruction_state : InstructionFile, Kind, Options, maxTotalBytes, Change, ChangeKind, describe;
import nano.instruction_state : Graph, Read, DirRead, RuleRead, Source, Startup, State, begin, attach, forget, needsRead;
static import st = nano.instruction_state;

/// Per-file cap; longer files are truncated with a note.
enum size_t maxFileBytes = 32 * 1024;
/// Imports nest at most this deep (Claude Code: four hops).
enum size_t maxImportDepth = 4;
/// Patterns one rule's `paths` may expand to (brace expansion).
enum size_t maxRulePatterns = 1_000;

immutable string[] defaultFiles = ["AGENTS.md", "CLAUDE.md", ".claude/CLAUDE.md", ".github/copilot-instructions.md"];
/// Personal per-directory files, loaded after the main file (not committed).
immutable string[] localFiles = ["CLAUDE.local.md"];
immutable string[] defaultUserFiles = ["~/.claude/CLAUDE.md", "~/.agents/AGENTS.md"];
immutable string[] defaultUserRulesDirs = ["~/.claude/rules"];
/// Project rules directory, relative to the git root.
enum projectRulesDir = ".claude/rules";

public import nano.gitroot : gitRoot;

/// Expand a leading `~` (alone or `~/…`) to the home directory.
string expandHome(string path)
{
    auto home = homeDir();
    if (home is null) return path;
    if (path == "~") return home;
    if (path.startsWith("~/")) return buildPath(home, path[2 .. $]);
    return path;
}

private bool isFile_(string p) nothrow
{
    import std.file : exists, isFile;
    try return exists(p) && isFile(p);
    catch (Exception) return false; // unreadable counts as absent (nothrow probe)
}

private bool isDir_(string p) nothrow
{
    import std.file : exists, isDir;
    try return exists(p) && isDir(p);
    catch (Exception) return false; // unreadable counts as absent (nothrow probe)
}

private string canonOr(string p) { auto c = canonicalize(p); return c !is null ? c : p; }

/// A file's text (HTML comments stripped, trimmed, capped), or null when it is
/// missing, unreadable or empty.
string readCapped(string path)
{
    import nano.safeio : readRawText;
    import std.encoding : sanitize;
    if (!isFile_(path)) return null;
    string raw;
    try raw = sanitize(readRawText(path));
    catch (Exception) return null; // unreadable instructions file: treated as absent
    auto text = stripHtmlComments(raw).strip;
    if (!text.length) return null;
    if (text.length <= maxFileBytes) return text;
    size_t end = maxFileBytes;
    while (end > 0 && (text[end] & 0xC0) == 0x80) --end;
    return format("%s\n\n[... truncated: %s of %s bytes shown; read the full file with read_file]", text[0 .. end],
        end, text.length);
}

/// Strip leading blockquote markers; returns the content and the depth.
private string stripBlockquote(string line, out size_t depth) pure
{
    auto rest = line;
    for (;;)
    {
        size_t spaces;
        while (spaces < rest.length && rest[spaces] == ' ') ++spaces;
        if (spaces > 3 || spaces >= rest.length || rest[spaces] != '>') break;
        rest = rest[spaces + 1 .. $];
        if (rest.startsWith(" ")) rest = rest[1 .. $];
        ++depth;
    }
    return rest;
}

/// 0–3 leading spaces before a fence marker, or -1 (a tab or 4+ spaces).
private ptrdiff_t fenceIndent(string line) pure
{
    size_t spaces;
    while (spaces < line.length && line[spaces] == ' ') ++spaces;
    if (spaces > 3 || line[spaces .. $].startsWith("\t")) return -1;
    return spaces;
}

private struct Fence
{
    char ch;
    size_t run, depth;
}

/// The opening fence on this line, if any.
private bool fence(string line, out Fence f) pure
{
    size_t depth;
    line = stripBlockquote(line, depth);
    auto indent = fenceIndent(line);
    if (indent < 0) return false;
    auto t = line[indent .. $];
    if (!t.length || (t[0] != '`' && t[0] != '~')) return false;
    auto ch = t[0];
    size_t run;
    while (run < t.length && t[run] == ch) ++run;
    if (run < 3) return false;
    if (ch == '`' && t[run .. $].canFind('`')) return false;
    f = Fence(ch, run, depth);
    return true;
}

/// Whether this line closes `open` (same container, a long-enough bare run).
private bool closesFence(string line, Fence open) pure
{
    size_t depth;
    line = stripBlockquote(line, depth);
    if (depth != open.depth) return false;
    auto indent = fenceIndent(line);
    if (indent < 0) return false;
    auto t = line[indent .. $];
    size_t run;
    while (run < t.length && t[run] == open.ch) ++run;
    return run >= open.run && !t[run .. $].strip.length;
}

/// An indented code line (4+ spaces or a leading tab).
private bool isIndentedCode(string line) pure
{
    size_t depth;
    line = stripBlockquote(line, depth);
    size_t spaces;
    foreach (c; line)
    {
        if (c == ' ') { if (++spaces >= 4) return true; }
        else return c == '\t';
    }
    return false;
}

/// Remove block-level `<!-- ... -->` comments outside code, as Claude Code does.
string stripHtmlComments(string text) pure
{
    string out_;
    bool inFence, inComment;
    Fence open;
    foreach (line; text.lineSplitter!(KeepTerminator.yes))
    {
        if (inComment)
        {
            auto end = line.indexOf("-->");
            if (end >= 0)
            {
                inComment = false;
                auto rest = line[end + 3 .. $];
                if (rest.strip.length) out_ ~= rest;
            }
            continue;
        }
        if (inFence)
        {
            if (closesFence(line, open)) inFence = false;
            out_ ~= line;
            continue;
        }
        Fence f;
        if (fence(line, f))
        {
            inFence = true;
            open = f;
            out_ ~= line;
            continue;
        }
        if (isIndentedCode(line)) { out_ ~= line; continue; }
        auto t = line.stripLeft;
        if (t.startsWith("<!--"))
        {
            auto body = t[4 .. $];
            auto end = body.indexOf("-->");
            if (end >= 0)
            {
                auto rest = body[end + 3 .. $];
                if (rest.strip.length) out_ ~= rest;
            }
            else inComment = true;
            continue;
        }
        out_ ~= line;
    }
    return out_;
}

/// `@path` references outside code spans and fenced blocks, in order. A
/// reference starts a line or follows whitespace or `(`; `\ ` continues a path.
string[] importRefs(string text) pure
{
    import std.conv : to;
    string[] refs;
    bool inFence;
    Fence open;
    size_t spanTicks; // 0 = no code span open
    foreach (line; text.lineSplitter)
    {
        if (inFence)
        {
            if (closesFence(line, open)) inFence = false;
            continue;
        }
        Fence f;
        if (!spanTicks && fence(line, f)) { inFence = true; open = f; continue; }
        if (!spanTicks && isIndentedCode(line)) continue;
        auto chars = line.to!(dchar[]);
        size_t i;
        auto t = line.stripLeft;
        if (!spanTicks && (t.startsWith("```") || t.startsWith("~~~")))
        {
            while (i < chars.length && chars[i] == ' ') ++i;
            auto fc = chars[i];
            while (i < chars.length && chars[i] == fc) ++i;
        }
        while (i < chars.length)
        {
            auto c = chars[i];
            if (c == '`')
            {
                auto start = i;
                while (i < chars.length && chars[i] == '`') ++i;
                auto run = i - start;
                if (!spanTicks) spanTicks = run;
                else if (spanTicks == run) spanTicks = 0;
                continue;
            }
            bool starts = i == 0 || isWhite(chars[i - 1]) || chars[i - 1] == '(';
            if (spanTicks || c != '@' || !starts) { ++i; continue; }
            dchar[] path;
            auto j = i + 1;
            while (j < chars.length)
            {
                auto ch = chars[j];
                if (ch == '\\' && j + 1 < chars.length && chars[j + 1] == ' ') { path ~= ' '; j += 2; }
                else if (isWhite(ch) || ch == '`') break;
                else { path ~= ch; ++j; }
            }
            if (path.length && path[0] != '"' && path[0] != '\'') refs ~= path.to!string;
            i = j;
        }
    }
    return refs;
}

/// `@path` imports expand in Claude-format files only: in `AGENTS.md` an
/// `@name` is a mention.
private bool expandsImports(string path, Kind kind) pure nothrow
{
    auto n = path.baseName;
    return kind == Kind.rule || kind == Kind.imported || n == "CLAUDE.md" || n == "CLAUDE.local.md";
}

/// Split a rule's front matter into its `paths` (hasPaths false: applies
/// everywhere) and the body. Accepts a YAML list, `[a, b]` or `a, b`.
string ruleFrontMatter(string text, out bool hasPaths, out string[] paths) pure nothrow
{
    auto lines = text.lineSplitter!(KeepTerminator.yes).array;
    if (!lines.length || lines[0].stripRight != "---") return text;
    size_t offset = lines[0].length;
    string[] yaml;
    bool closed;
    foreach (line; lines[1 .. $])
    {
        offset += line.length;
        if (line.stripRight == "---") { closed = true; break; }
        yaml ~= line.stripRight;
    }
    if (!closed) return text;
    static string unquote(string s)
    {
        s = s.strip;
        bool quoted = s.length >= 2 && ((s[0] == '"' && s[$ - 1] == '"') || (s[0] == '\'' && s[$ - 1] == '\''));
        return quoted ? s[1 .. $ - 1] : s;
    }
    bool inList;
    foreach (line; yaml)
    {
        if (inList)
        {
            auto t = line.stripLeft;
            if (t.startsWith("-") && line.length && (line[0] == ' ' || line[0] == '\t' || line[0] == '-'))
            {
                hasPaths = true;
                paths ~= unquote(t[1 .. $]);
                continue;
            }
            inList = false;
        }
        if (!line.startsWith("paths:")) continue;
        auto value = line[6 .. $].strip;
        if (!value.length)
        {
            inList = true;
            hasPaths = true;
            continue;
        }
        auto inner = value.startsWith("[") && value.endsWith("]") ? value[1 .. $ - 1] : value;
        paths = null;
        foreach (p; splitTopLevel(inner)) paths ~= unquote(p);
        hasPaths = true;
    }
    string[] kept;
    foreach (p; paths) if (p.length) kept ~= p;
    paths = kept;
    return text[offset < text.length ? offset : text.length .. $];
}

/// Split on top-level commas only (not inside `{a,b}` or quotes).
private string[] splitTopLevel(string value) pure nothrow
{
    string[] out_;
    size_t depth, start;
    char quote = 0;
    foreach (i, c; value)
    {
        if (quote) { if (c == quote) quote = 0; continue; }
        if (c == '"' || c == '\'') quote = c;
        else if (c == '{') ++depth;
        else if (c == '}') { if (depth) --depth; }
        else if (c == ',' && !depth) { out_ ~= value[start .. i]; start = i + 1; }
    }
    return out_ ~ value[start .. $];
}

/// Expand `{a,b}` groups; past `budget` patterns, keep the rest unexpanded.
private string[] expandBraces(string pattern, ref size_t budget) pure
{
    auto open = pattern.indexOf('{');
    if (open < 0) return [pattern];
    auto c = pattern[open .. $].indexOf('}');
    if (c < 0) return [pattern];
    auto close = open + c;
    auto alternatives = pattern[open + 1 .. close].split(",");
    if (alternatives.length < 2 || budget < alternatives.length) return [pattern];
    budget -= alternatives.length;
    string[] out_;
    foreach (alt; alternatives) out_ ~= expandBraces(pattern[0 .. open] ~ alt ~ pattern[close + 1 .. $], budget);
    return out_;
}

private Regex!char[] compilePatterns(const string[] patterns)
{
    import nano.permissions : pathGlob;
    size_t budget = maxRulePatterns;
    Regex!char[] out_;
    foreach (p; patterns)
    {
        string q = p;
        while (q.startsWith("./")) q = q[2 .. $];
        foreach (e; expandBraces(q, budget))
        {
            try out_ ~= regex(pathGlob(e));
            catch (Exception) {} // an invalid glob in a paths: list matches nothing; the others still apply
        }
    }
    return out_;
}

/// `.md` files under `dir`, sorted, following symlinks without looping; with
/// `allowOutside` false, directories whose real path leaves `root` are skipped.
/// Files under a directory reached a second time (through a symlink) go to
/// `aliases` instead: the same files, other names.
private string[] markdownFiles(string dir, string root, bool allowOutside)
{
    string[] aliases;
    return markdownFiles(dir, root, allowOutside, aliases);
}

/// Alias revisits (a directory walked again under another name) one rules
/// walk makes at most. First visits are not counted: they are bounded by
/// the tree itself, and a symlink lattice must never hide a real rule.
private enum maxDirWalks = 4096;

/// ditto
private string[] markdownFiles(string dir, string root, bool allowOutside, out string[] aliases)
{
    return markdownFiles(dir, root, allowOutside, aliases, maxDirWalks);
}

/// ditto; `walkCap` replaces `maxDirWalks` so tests can exhaust a small cap
/// without thousands of real directory walks.
private string[] markdownFiles(string dir, string root, bool allowOutside, out string[] aliases,
    size_t walkCap)
{
    import std.file : dirEntries, SpanMode;
    bool[string] visited, ancestors;
    string[] out_;
    bool asAlias;
    size_t walks;
    void walk(string d)
    {
        auto real_ = canonicalize(d);
        if (real_ is null) return;
        if (!allowOutside && !startsWithPath(real_, root)) return;
        // A directory inside itself would loop; every other name of an
        // already-walked directory is walked again for its aliases, within
        // a bound so a symlink lattice cannot blow up. Only revisits count,
        // so aliases never stop the first visit of a real directory.
        if (real_ in ancestors) return;
        if ((asAlias || real_ in visited) && ++walks > walkCap) return;
        ancestors[real_] = true;
        scope (exit) ancestors.remove(real_);
        const outer = asAlias;
        scope (exit) asAlias = outer;
        if (asAlias || real_ in visited) asAlias = true;
        else visited[real_] = true;
        string[] paths;
        try foreach (e; dirEntries(d, SpanMode.shallow, false)) paths ~= e.name;
        catch (Exception) return; // an unreadable directory contributes no instruction files
        paths.sort();
        foreach (p; paths)
        {
            if (isDir_(p))
            {
                if (!allowOutside && isSymlink(p))
                {
                    auto target = canonicalize(p);
                    if (target !is null && !startsWithPath(target, root)) continue;
                }
                walk(p);
            }
            else if (p.extension == ".md" && isFile_(p)) { if (asAlias) aliases ~= p; else out_ ~= p; }
        }
    }
    walk(dir);
    return out_;
}

/// Canonicalize the longest existing prefix, so files that do not exist yet
/// still resolve symlinked roots.
private string canonicalizeExisting(string path)
{
    for (auto base = path;;)
    {
        if (auto r = canonicalize(base))
        {
            auto rest = path[base.length .. $];
            while (rest.startsWith("/")) rest = rest[1 .. $];
            return rest.length ? buildPath(r, rest) : r;
        }
        auto up = base.dirName;
        if (up == base) return path;
        base = up;
    }
}

/// Reads instruction files from disk into a `Graph`: imports resolved (and
/// refused, with the warning, outside the repository unless allowed) and
/// read too, down to `maxImportDepth`. Reading has no memory of what was
/// shown; that is `State`'s job.
private struct Reader
{
    string root, home;
    Options options;
    /// What this reader has read, by key.
    Graph graph;
    /// `canonicalize` results for this read: a dense import graph resolves
    /// the same paths thousands of times, each a `realpath` walk (issue #468).
    private string[string] canonCache;

    /// `canonicalize(p)`, memoised for the life of this reader.
    private string canonical(string p)
    {
        if (auto c = p in canonCache) return *c;
        auto c = canonicalize(p);
        canonCache[p] = c;
        return c;
    }

    /// `canonical(p)`, or `p` when it doesn't resolve.
    private string canonOr(string p) { auto c = canonical(p); return c !is null ? c : p; }

    private string display(string path) { return st.display(path, root, home); }

    private bool inside(string path)
    {
        auto real_ = canonical(path);
        return real_ !is null && startsWithPath(real_, canonOr(root));
    }

    /// One file and what it imports, added to `graph`; returns its key. A
    /// file reached again at the same depth through a symlinked directory or
    /// `..` is read once: nodes are keyed by the real directory and the name,
    /// which together decide how it imports (relative base, Claude format). Every import edge stays (which one shows is `State`'s choice),
    /// and `maxImportDepth` ends cycles. `body` (when not null) replaces the
    /// on-disk text (a rule without its front matter).
    string file(string path, Kind kind, bool user, size_t depth, string body = null)
    {
        const real_ = canonOr(path);
        const key = format("%s\0%s\0%s\0%s\0%s", kind, user, depth, canonOr(path.dirName), path.baseName);
        if (auto seen = key in graph)
        {
            alias_(*seen, path);
            return key;
        }
        auto r = Read(path, real_, null, kind, user);
        auto disk = readCapped(path);
        if (disk !is null && !user && !options.importsOutsideProject && !inside(path))
            r.refused = format("skipped %s: links outside the repository (set instruction_imports_outside_project = "
                ~ "true to allow)", display(path));
        else if (disk !is null)
        {
            r.text = body !is null ? body : disk;
            if (body !is null) r.source = disk;
            if (depth < maxImportDepth && expandsImports(path, kind))
                r.imports = imports(path, r.text, user, depth);
        }
        graph[key] = r;
        return key;
    }

    /// The files `text` (in `from`, at `depth`) imports, in order: keys into
    /// `graph`.
    string[] imports(string from, string text, bool user, size_t depth)
    {
        string[] out_;
        string[string] done; // the same file named twice in one text loads once (its key by real path)
        foreach (ref_; importRefs(text))
        {
            string warning;
            auto target = resolve(from, ref_, user, warning);
            if (warning !is null) out_ ~= refuse(warning);
            if (target is null) continue;
            auto real_ = canonOr(target);
            if (auto k = real_ in done)
            {
                if (auto r = *k in graph) alias_(*r, target);
                continue;
            }
            const key = file(target, Kind.imported, user, depth + 1);
            done[real_] = key;
            out_ ~= key;
        }
        return out_;
    }

    /// Resolve `@reference` in `from`. Missing files are mentions and are
    /// ignored; project imports outside the repository are refused (with
    /// `warning`) unless allowed.
    string resolve(string from, string reference, bool user, out string warning)
    {
        auto trimmed = reference;
        while (trimmed.length && ".,;:)!?".canFind(trimmed[$ - 1])) trimmed = trimmed[0 .. $ - 1];
        string target;
        foreach (r; [reference, trimmed])
        {
            if (!r.length) continue;
            auto p = r.startsWith("~") ? expandHome(r) : r.startsWith("/") ? r : buildPath(from.dirName, r);
            if (isFile_(p)) { target = p; break; }
        }
        if (target is null) return null;
        if (!user && !options.importsOutsideProject)
        {
            auto real_ = canonical(target);
            if (real_ is null) return null;
            if (!startsWithPath(real_, canonOr(root)))
            {
                warning = format("skipped import @%s in %s: outside the repository (set "
                    ~ "instruction_imports_outside_project = true to allow)", reference, display(from));
                return null;
            }
        }
        return target;
    }

    /// Record `path` as another name of `r`, once, so dropping the duplicate
    /// read keeps the name (a reload pairs a retargeted symlink by it).
    private static void alias_(ref Read r, string path)
    {
        if (path != r.path && !r.aliases.canFind(path)) r.aliases ~= path;
    }

    /// A warning in `graph`; returns its key.
    string refuse(string warning)
    {
        const key = "!" ~ warning;
        graph[key] = Read(null, null, null, Kind.imported, false, warning);
        return key;
    }

    /// One directory's files, in a graph of their own.
    DirRead dir(string d)
    {
        auto sub = Reader(root, home, options);
        auto r = DirRead(d);
        foreach (n; options.names)
        {
            auto path = buildPath(d, n);
            if (readCapped(path) is null) continue;
            r.files ~= sub.file(path, Kind.project, false, 0);
            break;
        }
        foreach (n; localFiles)
        {
            r.files ~= sub.file(buildPath(d, n), Kind.local, false, 0);
        }
        r.graph = sub.graph;
        return r;
    }

    /// Rules under `d`: unscoped ones go to `sources` (loaded at start),
    /// `paths:` ones to `rules` with their compiled patterns.
    void rules(string d, bool user, ref Source[] sources, ref RuleRead[] rules, ref Regex!char[][] patterns)
    {
        auto rootc = canonOr(root);
        auto allowOutside = user || options.importsOutsideProject;
        void skip(string warning) { sources ~= Source(null, refuse(warning)); }
        string[] aliases;
        scope (exit) foreach (a; aliases)
        {
            const real_ = canonOr(a);
            foreach (ref r; graph)
                if (r.kind == Kind.rule && r.real_ == real_) alias_(r, a);
            foreach (ref r; rules)
                if (r.real_ == real_ && a != r.path && !r.aliases.canFind(a)) r.aliases ~= a;
        }
        foreach (path; markdownFiles(d, rootc, allowOutside, aliases))
        {
            if (!allowOutside)
            {
                auto real_ = canonicalize(path);
                if (real_ is null || !startsWithPath(real_, rootc))
                {
                    skip(format("skipped rule %s: links outside the repository (set "
                        ~ "instruction_imports_outside_project = true to allow)", display(path)));
                    continue;
                }
            }
            auto text = readCapped(path);
            if (text is null) continue;
            bool hasPaths;
            string[] globs;
            auto body = ruleFrontMatter(text, hasPaths, globs).strip;
            if (!body.length) continue;
            if (hasPaths)
            {
                auto compiled = compilePatterns(globs);
                if (!compiled.length)
                {
                    skip(format("rule %s has no usable paths patterns", display(path)));
                    continue;
                }
                auto real_ = canonOr(path);
                rules ~= RuleRead(path, real_, text, body, user, imports(path, body, user, 0));
                patterns ~= compiled;
            }
            // Front matter without `paths` is dropped; imports expand from the body only.
            else sources ~= Source(null, file(path, Kind.rule, user, 0, body));
        }
    }
}

/// The instruction files for one working directory: what was read at start,
/// and what has been shown since. The reading is here; the decisions are the
/// pure functions of `nano.instruction_state`.
class ProjectInstructions
{
    Options options;
    private Startup startup;
    private State state;
    /// Compiled `paths:` patterns, one list per `startup.rules`.
    private Regex!char[][] patterns;

    /// Git root (or the working directory outside a repository).
    string root() const pure { return startup.root; }
    /// Files in the system prompt, in order.
    InstructionFile[] loaded() pure { return state.loaded; }
    /// Files skipped, with the reason (imports outside the repository, ...).
    string[] warnings() pure { return state.warnings; }

    private Reader reader() { return Reader(startup.root, startup.home, options); }

    /// Find the user's and the project's instruction files for `cwd`.
    static ProjectInstructions discover(string cwd, Options options)
    {
        auto p = new ProjectInstructions;
        cwd = canonOr(cwd);
        auto git = gitRoot(cwd);
        p.options = options;
        p.startup.root = git !is null ? git : cwd;
        p.startup.home = homeDir();
        auto r = p.reader();
        with (p.startup)
        {
            foreach (f; options.userFiles)
            {
                sources ~= Source(null, r.file(f, Kind.user, true, 0));
            }
            foreach (d; options.userRulesDirs) r.rules(d, true, sources, rules, p.patterns);
            foreach (i, d; dirsDown(cwd, p.startup.root))
            {
                auto read = r.dir(d);
                foreach (k, v; read.graph) r.graph[k] = v;
                foreach (f; read.files) sources ~= Source(d, f);
                initialDirs ~= d;
                if (i == 0) r.rules(buildPath(p.startup.root, projectRulesDir), false, sources, rules, p.patterns);
            }
        }
        p.startup.graph = r.graph;
        p.state = begin(p.startup);
        return p;
    }

    /// Whether `other` read the same files at its start (same texts, same
    /// imports, same rules): if so, nothing in the prompt or the on-demand
    /// rules changed.
    bool sameFiles(const ProjectInstructions other) const pure { return st.sameFiles(startup, other.startup); }

    /// Take `other`'s alias names; it read the same files (`sameFiles`).
    void adoptAliases(const ProjectInstructions other) pure
    {
        if (!st.sameAliases(startup, other.startup)) startup = st.withAliasesOf(startup, other.startup);
    }

    /// Repository-relative, `~/`-relative, or as given.
    string display(string path) const pure { return st.display(path, startup.root, startup.home); }

    /// Text appended to the system prompt (empty when nothing was found).
    string render() const pure { return st.render(startup, state); }

    /// Instructions that apply to `path` and were not shown yet: files in the
    /// directories between it and the root (outermost first), then rules whose
    /// `paths` match. Rendered for a tool result; null when there are none.
    string nestedFor(string path, string cwd)
    {
        auto absolute = canonicalizeExisting(path.startsWith("/") ? path : buildPath(cwd, path));
        auto dir = isDir_(absolute) ? absolute : absolute.dirName;
        auto dirs = dirsDown(dir, root);
        if (!dirs.length) return null;
        auto r = reader();
        DirRead[] reads;
        foreach (d; dirs) if (needsRead(state, startup, d)) reads ~= r.dir(d);
        const inRoot = startsWithPath(absolute, root);
        auto rel = !inRoot || absolute == root ? "" : display(absolute);
        bool[] hits;
        foreach (compiled; patterns)
        {
            bool hit;
            if (inRoot) foreach (re; compiled) if (!matchFirst(rel, re).empty) { hit = true; break; }
            hits ~= hit;
        }
        auto a = attach(state, startup, reads, hits, rel, inRoot);
        state = a.state;
        return a.text;
    }

    /// After compaction, nested instructions attached to old tool results may
    /// be gone: let them attach again.
    void forgetNested() pure { state = forget(state); }

    /// Whether a directory searched for a tool call (attached or deferred)
    /// reads differently now: a file edited, added or removed, imports
    /// included.
    bool nestedChanged()
    {
        auto r = reader();
        import nano.instruction_state : sameDirRead;
        foreach (read; state.searchedReads) if (!sameDirRead(r.dir(read.dir), read)) return true;
        return false;
    }

    /// What another read (`other`) says differently from this one's start:
    /// files edited, added, removed or moved into/out of an import, for
    /// the reload notice. Line endings never count as an edit.
    Change[] changesTo(const ProjectInstructions other) const pure
    {
        import nano.instruction_state : changes;
        return changes(startup, other.startup);
    }

    /// Every file of this read, as added (`added`) or removed: the change
    /// when instructions appear or disappear altogether.
    Change[] allFiles(bool added) const pure
    {
        import nano.instruction_state : changes;
        return added ? changes(Startup.init, startup) : changes(startup, Startup.init);
    }

    /// Files in the prompt, for the banner, `/context` and ACP.
    string[] loadedPaths() const pure { return st.loadedPaths(startup, state); }

    /// Rules attached only when a matching file is touched.
    string[] onDemandPaths() const pure { return st.onDemandPaths(startup, state); }
}

/// `from` and its ancestors up to `root`, outermost first (none when `from`
/// is outside `root`).
private string[] dirsDown(string from, string root)
{
    string[] dirs;
    for (auto d = from; startsWithPath(d, root);)
    {
        dirs = d ~ dirs;
        auto up = d.dirName;
        if (up == d) break;
        d = up;
    }
    return dirs;
}

/// What re-reading the instruction files before a turn means for the
/// session: whether the read replaces the held one (`swap`), whether the
/// system prompt is rebuilt (`rebuild`), and the changes to report and log
/// (empty when no file's line-ending-normalised text differs and no file
/// moved into or out of an import: a CRLF-only save is not an edit). Pure, so a resume or
/// `/relaunch` (a fresh discovery of unchanged files) is testable: it must
/// report nothing. `nestedChanged` is the held read's `nestedChanged()`,
/// `cwdName` how a new working directory is shown.
struct Reload
{
    /// The fresh read replaces the held one.
    bool swap;
    /// The system prompt text differs and is rebuilt.
    bool rebuild;
    /// What changed, for the notice and the session log.
    Change[] changes;
}

/// ditto
Reload reloadOf(Option!ProjectInstructions heldRead, string heldDir, Option!ProjectInstructions freshRead, string cwd,
    bool nestedChanged, string cwdName)
{
    static string text(Option!ProjectInstructions i) { return i.match!(pi => pi.render, () => string.init); }
    const sameDir = heldDir == cwd;
    const sameFiles = sameDir && heldRead.match!(
        old => freshRead.match!(f => old.sameFiles(f), () => false),
        () => freshRead.match!(f => false, () => true));
    if (sameFiles && !nestedChanged)
    {
        // Only alias names may differ: the held read learns them (so a later
        // retarget pairs by a new name) without a rebuild or a reset.
        heldRead.ifSome((ProjectInstructions old) {
            freshRead.ifSome((ProjectInstructions f) { old.adoptAliases(f); });
        });
        return Reload.init;
    }
    Reload r;
    r.swap = true;
    r.rebuild = !sameDir || text(freshRead) != text(heldRead);
    if (!sameDir) r.changes = [Change(ChangeKind.workingDirectory, cwdName)];
    else if (r.rebuild)
        r.changes = heldRead.match!(
            old => freshRead.match!(f => old.changesTo(f), () => old.allFiles(false)),
            () => freshRead.match!(f => f.allFiles(true), () => Change[].init));
    return r;
}

version (unittest)
{
    private string testDir(string name)
    {
        import std.file : tempDir, mkdirRecurse, rmdirRecurse, exists;
        auto d = buildPath(canonicalize(tempDir), "nano-d-instr-" ~ name);
        if (exists(d)) rmdirRecurse(d);
        mkdirRecurse(buildPath(d, "repo", ".git"));
        return d;
    }

    private void put(string path, string text)
    {
        import std.file : mkdirRecurse, write;
        mkdirRecurse(path.dirName);
        write(path, text);
    }

    private ProjectInstructions find(string cwd) { return ProjectInstructions.discover(cwd, Options.project(defaultFiles)); }

    private string[] texts(ProjectInstructions p) pure
    {
        string[] t;
        foreach (f; p.loaded) t ~= f.text;
        return t;
    }
}

// rust: instructions.rs::loads_root_to_leaf_with_fallbacks_and_nested_files_once
unittest // root to leaf, fallbacks, nested files once
{
    import std.file : rmdirRecurse, mkdirRecurse;
    auto base = testDir("leaf");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, ".github/copilot-instructions.md"), "root copilot");
    put(buildPath(root, "app/CLAUDE.md"), "app claude");
    put(buildPath(root, "app/AGENTS.md"), "app agents");
    put(buildPath(root, "lib/AGENTS.md"), "lib rules");
    put(buildPath(root, "lib/core/AGENTS.md"), "   ");
    mkdirRecurse(buildPath(root, "app/web/src"));
    auto p = find(buildPath(root, "app/web"));
    assert(texts(p) == ["root copilot", "app agents"], texts(p).join("|"));
    auto r = p.render;
    assert(r.indexOf("root copilot") < r.indexOf("app agents") && r.canFind("## app/AGENTS.md") && !r.canFind("# Your instructions"));
    assert(p.nestedFor(buildPath(root, "app/web/src/main.rs"), root) is null);
    auto nested = p.nestedFor(buildPath(root, "lib/core/x.rs"), root);
    assert(nested.canFind("lib/AGENTS.md apply to files under lib/") && nested.canFind("lib rules"), nested);
    assert(p.nestedFor(buildPath(root, "lib/y.rs"), root) is null);
    p.forgetNested();
    assert(p.nestedFor("lib/y.rs", root) !is null, "relative paths resolve against cwd");
    assert(p.nestedFor("/elsewhere/file", root) is null);
}

// rust: instructions.rs::outside_a_repository_only_the_working_directory_counts
// rust: instructions.rs::per_file_truncation_marker_mentions_read_file
unittest // outside a repository only the working directory counts; per-file cap
{
    import std.file : rmdirRecurse, mkdirRecurse;
    import std.array : replicate;
    auto base = testDir("norepo");
    scope (exit) rmdirRecurse(base);
    auto cwd = buildPath(base, "work");
    mkdirRecurse(cwd);
    put(buildPath(base, "AGENTS.md"), "parent");
    put(buildPath(cwd, "AGENTS.md"), "x".replicate(maxFileBytes + 10));
    auto p = find(cwd);
    assert(p.loaded.length == 1 && p.loaded[0].text.canFind("[... truncated") && p.loaded[0].text.canFind("read_file"));
}

// rust: instructions.rs::loaded_paths_keeps_a_scoped_rule_after_it_attaches
// rust: instructions.rs::user_files_come_first_and_local_files_follow_the_main_file
unittest // user files first; local files follow the main file
{
    import std.file : rmdirRecurse;
    auto base = testDir("user");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo"), home = buildPath(base, "home");
    put(buildPath(home, ".claude/CLAUDE.md"), "user claude");
    put(buildPath(home, ".claude/rules/style.md"), "user rule");
    put(buildPath(root, "AGENTS.md"), "root agents");
    put(buildPath(root, "CLAUDE.md"), "root claude (AGENTS.md wins)");
    put(buildPath(root, "CLAUDE.local.md"), "root local");
    put(buildPath(root, "sub/.claude/CLAUDE.md"), "sub dot-claude");
    Options o;
    o.names = defaultFiles.dup;
    o.userFiles = [buildPath(home, ".claude/CLAUDE.md"), buildPath(home, ".agents/AGENTS.md")];
    o.userRulesDirs = [buildPath(home, ".claude/rules")];
    auto p = ProjectInstructions.discover(buildPath(root, "sub"), o);
    assert(texts(p) == ["user claude", "user rule", "root agents", "root local", "sub dot-claude"], texts(p).join("|"));
    assert(p.loaded[0].user && p.loaded[1].user && !p.loaded[2].user);
    auto r = p.render;
    auto u = r.indexOf("# Your instructions"), rep = r.indexOf("# Repository instructions");
    assert(u < r.indexOf("user rule") && r.indexOf("user rule") < rep);
    assert(r.canFind("## CLAUDE.local.md (personal, not committed)") && r.canFind("style.md (rule)"));
}

// rust: instructions.rs::a_closing_fence_must_match_the_openers_blockquote_container
// rust: instructions.rs::code_span_state_is_preserved_across_line_breaks
// rust: instructions.rs::fence_close_requires_a_bare_marker_and_small_indent
// rust: instructions.rs::html_comments_are_stripped_outside_code_blocks
// rust: instructions.rs::imports_inside_blockquote_containers_are_skipped_like_top_level
// rust: instructions.rs::longer_fences_are_not_closed_by_shorter_inner_runs
// rust: instructions.rs::multi_backtick_code_spans_skip_their_contents
unittest // import scanning: code spans, fences, blockquotes
{
    assert(importRefs("See `` @a.md `` and @b.md") == ["b.md"]);
    assert(!importRefs("`` @secret.md ``").length);
    assert(importRefs("a `span\n@inside.md` @out.md") == ["out.md"]);
    assert(importRefs("````\n@secret.md\n```\nstill inside\n<!-- keep -->\n````\n@after.md") == ["after.md"]);
    assert(importRefs("~~~\n@a.md\n```\n@b.md\n~~~\n@c.md") == ["c.md"]);
    assert(importRefs("```\n@secret.md\n```not-a-close\n@still.md\n```\n@after.md") == ["after.md"]);
    assert(importRefs("```\n@secret.md\n    ```\n@still.md\n```\n@after.md") == ["after.md"]);
    assert(importRefs("   ```\n@in.md\n   ```\n@out.md") == ["out.md"]);
    assert(importRefs("``` `code`\n@live.md") == ["live.md"]);
    assert(!importRefs("> ```\n> @secret.md\n> ```").length);
    assert(importRefs("> ```\n> @hidden.md\n> ```\n@real.md") == ["real.md"]);
    assert(!importRefs(">     @secret.md").length && importRefs("> @real.md") == ["real.md"]);
    assert(importRefs("```\n> ```\n@secret.md\n```\n@after.md") == ["after.md"]);
    assert(importRefs("> ```\n```\n> @secret.md\n> ```\n@after.md") == ["after.md"]);
    assert(importRefs(`mail a@b.c, see (@x.md) and @my\ file.md "@q"`) == ["x.md)", "my file.md"]);
    assert(strip_("keep\n<!-- one line -->\n<!-- multi\nline -->\nafter\n```\n<!-- in code -->\n```\n")
        == "keep\nafter\n```\n<!-- in code -->\n```\n");
    assert(strip_("```\n> ```\n<!-- kept -->\n```").canFind("<!-- kept -->"));
    assert(strip_("    <!-- code -->\n").canFind("<!-- code -->"));
}

private string strip_(string s) pure { return stripHtmlComments(s); }

// rust: instructions.rs::front_matter_forms
// rust: instructions.rs::inline_paths_keep_brace_groups
// rust: instructions.rs::inline_paths_with_braces_match
// rust: instructions.rs::split_top_level_adversarial
unittest // front matter and brace groups
{
    bool has;
    string[] p;
    ruleFrontMatter("---\npaths: [a, \"b\"]\n---\nx", has, p);
    assert(has && p == ["a", "b"]);
    ruleFrontMatter("---\npaths:\n- a\n- 'b'\nother: 1\n---\nx", has, p);
    assert(p == ["a", "b"]);
    assert(ruleFrontMatter("---\nname: y\n---\nx", has, p) == "x" && !has);
    ruleFrontMatter("no front matter", has, p);
    assert(!has);
    ruleFrontMatter("---\npaths: []\n---\nx", has, p);
    assert(has && !p.length, "an explicit empty scope is not global");
    ruleFrontMatter("---\npaths: \"src/**/*.{ts,tsx}\"\n---\nx", has, p);
    assert(p == ["src/**/*.{ts,tsx}"]);
    ruleFrontMatter("---\npaths: \"a,b\", c\n---\nx", has, p);
    assert(p == ["a,b", "c"]);
    size_t budget = maxRulePatterns;
    assert(expandBraces("{a,b}/*.{c,d}", budget).length == 4);
    auto c = compilePatterns(["src/**/*.{ts,tsx}"]);
    bool any(string s) { foreach (re; c) if (!matchFirst(s, re).empty) return true; return false; }
    assert(any("src/a/b.ts") && any("src/a/b.tsx") && !any("src/a/b.js"));
    foreach (v; ["}", "{", "a}", "{a", "\"a,b", "a,\"b", "'x,y',z", "{a,{b,c}},d", "a,,b", "", ","]) splitTopLevel(v);
}

// rust: instructions.rs::agents_md_mentions_are_not_imports
// rust: instructions.rs::imports_expand_in_claude_files_once_and_stay_inside_the_repository
// rust: instructions.rs::imports_stop_after_four_levels
unittest // imports: Claude files only, once, inside the repository, four levels
{
    import std.file : rmdirRecurse;
    import std.conv : to;
    auto base = testDir("imports");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, "AGENTS.md"), "Ask @docs/a.md");
    put(buildPath(root, "docs/a.md"), "doc a");
    assert(find(root).loaded.length == 1, "AGENTS.md mentions are not imports");

    put(buildPath(base, "secret.md"), "SECRET");
    put(buildPath(root, "sub/CLAUDE.md"), "see @shared.md, @shared.md and @../../secret.md and @missing.md");
    put(buildPath(root, "sub/shared.md"), "shared");
    auto p = find(buildPath(root, "sub"));
    assert(texts(p) == ["Ask @docs/a.md", "see @shared.md, @shared.md and @../../secret.md and @missing.md", "shared"],
        texts(p).join("|"));
    assert(p.warnings.length == 1 && p.warnings[0].canFind("skipped import @../../secret.md in sub/CLAUDE.md"), p.warnings.to!string);
    assert(p.render.canFind("## sub/shared.md (imported by sub/CLAUDE.md)") && !p.render.canFind("SECRET"));

    auto deep = testDir("depth");
    scope (exit) rmdirRecurse(deep);
    auto r2 = buildPath(deep, "repo");
    put(buildPath(r2, "CLAUDE.md"), "@l1.md");
    foreach (i; 1 .. 7) put(buildPath(r2, format("l%s.md", i)), format("level %s @l%s.md", i, i + 1));
    assert(find(r2).loaded.length == 1 + maxImportDepth);
}

// rust: instructions.rs::a_committed_instruction_file_symlinked_outside_the_repo_is_skipped
unittest // a committed file symlinked outside the repository is skipped
{
    import std.file : rmdirRecurse, symlink;
    auto base = testDir("symlink");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(base, "outside.md"), "SECRET");
    symlink(buildPath(base, "outside.md"), buildPath(root, "AGENTS.md"));
    auto p = find(root);
    assert(!p.loaded.length && p.warnings.length && p.warnings[0].canFind("links outside the repository"));
}

// rust: instructions.rs::scoped_rule_imports_are_expanded_and_deduplicated
// rust: instructions.rs::scoped_rules_attach_to_matching_files_once_per_compaction
// rust: instructions.rs::on_demand_paths_excludes_already_attached_rules
// rust: instructions.rs::rule_with_explicit_empty_paths_is_skipped_not_loaded_globally
unittest // scoped rules attach once per compaction; imports resolve on attach
{
    import std.file : rmdirRecurse;
    auto base = testDir("rules");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, ".claude/rules/always.md"), "---\ndescription: x\n---\nalways rule");
    put(buildPath(root, ".claude/rules/api/ts.md"), "---\npaths:\n  - \"src/api/**/*.{ts,tsx}\"\n---\nts rule, see @../../shared.md");
    put(buildPath(root, ".claude/shared.md"), "shared detail");
    put(buildPath(root, ".claude/rules/docs.md"), "---\npaths: \"*.md\", docs/**\n---\ndocs rule");
    put(buildPath(root, ".claude/rules/empty.md"), "---\npaths: []\n---\nnever");
    auto p = find(root);
    assert(texts(p) == ["always rule"], texts(p).join("|"));
    assert(p.onDemandPaths.length == 2 && p.warnings.length == 1 && p.warnings[0].canFind("no usable paths"));
    assert(p.nestedFor(buildPath(root, "src/api/x.rs"), root) is null);
    auto ts = p.nestedFor(buildPath(root, "src/api/v1/x.tsx"), root);
    assert(ts.canFind("Rule .claude/rules/api/ts.md applies to src/api/v1/x.tsx") && ts.canFind("ts rule"), ts);
    assert(ts.canFind("shared detail") && ts.canFind("imported by"), ts);
    assert(p.onDemandPaths.length == 1 && p.loadedPaths.canFind(buildPath(root, ".claude/rules/api/ts.md")));
    assert(p.nestedFor(buildPath(root, "src/api/y.ts"), root) is null);
    assert(p.nestedFor(buildPath(root, "README.md"), root).canFind("docs rule"));
    assert(p.nestedFor(buildPath(root, "sub/README.md"), root) is null);
    p.forgetNested();
    assert(p.nestedFor(buildPath(root, "src/api/y.ts"), root) !is null);
}

unittest // comparing reads sees rule and import edits
{
    import std.file : rmdirRecurse;
    import std.array : replicate;
    auto base = testDir("reread");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, ".claude/rules/a.md"), "---\npaths: \"a/**\"\n---\nrule a, see @../detail.md");
    put(buildPath(root, ".claude/detail.md"), "detail");
    put(buildPath(root, "AGENTS.md"), "top");
    // What was read is kept: later reads of the same files compare equal.
    auto old = find(root);
    assert(find(root).sameFiles(old));
    // An imported file changes: the reads differ, the system text doesn't.
    put(buildPath(root, ".claude/detail.md"), "detail, revised");
    auto fresh = find(root);
    assert(!fresh.sameFiles(old) && fresh.render == old.render);
    // The rule itself changes.
    put(buildPath(root, ".claude/rules/a.md"), "---\npaths: \"a/**\"\n---\nrule a, revised");
    assert(!find(root).sameFiles(fresh));
    // A cycle of self-imports is read once, not 100^4 times.
    put(buildPath(root, ".claude/rules/loop.md"), "---\npaths: \"l/**\"\n---\n" ~ "@loop.md ".replicate(100));
    assert(find(root).sameFiles(find(root)));
    // A nested directory that attached: edits there are seen.
    put(buildPath(root, "pkg/AGENTS.md"), "pkg rule");
    auto withNested = find(root);
    assert(withNested.nestedFor(buildPath(root, "pkg/x"), root).canFind("pkg rule"));
    assert(!withNested.nestedChanged());
    put(buildPath(root, "pkg/AGENTS.md"), "pkg rule, revised");
    assert(withNested.nestedChanged());
    // A file a scoped rule imported first is not a change when its directory is searched.
    put(buildPath(root, ".claude/rules/s.md"), "---\npaths: \"s/**\"\n---\nsee @../../pkg/AGENTS.md");
    auto shared_ = find(root);
    assert(shared_.nestedFor(buildPath(root, "s/x"), root).canFind("pkg rule, revised"));
    shared_.nestedFor(buildPath(root, "pkg/x"), root);
    assert(!shared_.nestedChanged());
    // Compaction drops the snapshots with the attachments.
    put(buildPath(root, "pkg/AGENTS.md"), "pkg rule, third");
    assert(shared_.nestedChanged());
    shared_.forgetNested();
    assert(!shared_.nestedChanged());
    // A file added where a search found nothing is seen too.
    auto empty = find(root);
    assert(empty.nestedFor(buildPath(root, "none/x"), root) is null);
    assert(!empty.nestedChanged());
    put(buildPath(root, "none/AGENTS.md"), "new here");
    assert(empty.nestedChanged());
    // A fresh discovery attaches the current text.
    assert(find(root).nestedFor(buildPath(root, "a/x"), root).canFind("rule a, revised"));
}

// rust: instructions.rs::render_cap_bounds_total_with_header_and_single_marker
unittest // the render cap bounds the total with one marker
{
    import std.file : rmdirRecurse;
    import std.array : replicate;
    import std.algorithm : count;
    auto base = testDir("cap");
    scope (exit) rmdirRecurse(base);
    auto dir = buildPath(base, "repo");
    auto big = "x".replicate(maxFileBytes - 16);
    foreach (i; 0 .. 8)
    {
        dir = buildPath(dir, format("d%s", i));
        put(buildPath(dir, "AGENTS.md"), format("%s file%s", big, i));
    }
    auto r = find(dir).render;
    assert(r.length <= maxTotalBytes && r.count("[omitted: instruction size limit reached") == 1);
}

// rust: instructions.rs::a_symlink_cycle_in_rules_does_not_loop_forever
unittest // a symlink cycle in the rules directory terminates
{
    import std.file : rmdirRecurse, symlink;
    auto base = testDir("cycle");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, ".claude/rules/a/r.md"), "rule a");
    symlink(buildPath(root, ".claude/rules"), buildPath(root, ".claude/rules/a/loop"));
    assert(texts(find(root)) == ["rule a"]);
}

// rust: instructions.rs::a_fence_looking_line_inside_an_open_span_does_not_open_a_fence
// rust: instructions.rs::an_indented_continuation_line_can_close_an_open_span
// rust: instructions.rs::indented_code_blocks_preserve_comments_and_imports
// rust: instructions.rs::rejected_fence_candidate_does_not_break_an_open_span
unittest
{
    import std.algorithm : canFind;
    // A fence-looking line inside an open code span is span content.
    assert(importRefs("``open\n```\n@hidden.md\n``\n@live.md") == ["live.md"]);
    assert(importRefs("`open\n~~~\n@hidden.md\n`\n@live.md") == ["live.md"]);
    assert(importRefs("```\n@hidden.md\n```\n@live.md") == ["live.md"]);
    // An indented continuation line can close an open span.
    assert(importRefs("`open\n    `\n@live.md") == ["live.md"]);
    assert(importRefs("``open\n    ``\n@live.md") == ["live.md"]);
    assert(importRefs("``open\n    `\n@secret.md").length == 0);
    assert(importRefs("text\n\n    @secret.md").length == 0);
    // Indented code keeps its comments and imports.
    assert(stripHtmlComments("text\n\n    <!-- example -->\n").canFind("<!-- example -->"));
    assert(importRefs("text\n\n    @code.md\n@live.md") == ["live.md"]);
    assert(stripHtmlComments("text\n\n\t<!-- tabbed -->\n").canFind("<!-- tabbed -->"));
    assert(stripHtmlComments("   <!-- shallow -->\nkeep\n") == "keep\n");
    // A rejected fence candidate doesn't break an open span.
    assert(importRefs("``open\n``` `x`\n@secret.md").length == 0);
    assert(importRefs("`open\n``` `x`\n@secret.md").length == 0);
    assert(importRefs("``open\n~~~ `x`\n@secret.md").length == 0);
    assert(importRefs("``open\n`` `x`\n@after.md") == ["after.md"]);
}

// rust: instructions.rs::front_matter_imports_are_not_expanded_when_front_matter_is_dropped
// rust: instructions.rs::a_dormant_scoped_rules_import_does_not_suppress_a_rendered_file
// rust: instructions.rs::a_scoped_rule_already_imported_is_not_re_emitted
// rust: instructions.rs::scoped_rule_import_shared_with_loaded_file_is_not_duplicated
// rust: instructions.rs::rules_nested_deeper_than_eight_directories_are_still_loaded
unittest // imports through rules
{
    import std.algorithm : count;
    import std.file : rmdirRecurse;
    auto base = testDir("ruleimports");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    {
        put(buildPath(root, "secret.md"), "SECRET BODY");
        put(buildPath(root, ".claude/rules/x.md"), "---\ndescription: see @secret.md\n---\nrule body");
        auto r = find(root).render;
        assert(r.canFind("rule body") && !r.canFind("SECRET BODY"), "dropped front matter isn't scanned for imports");
    }
    {
        put(buildPath(root, ".claude/shared-detail.md"), "shared detail");
        put(buildPath(root, ".claude/rules/a-scoped.md"), "---\npaths:\n  - \"src/**\"\n---\nscoped, see @../shared-detail.md");
        put(buildPath(root, ".claude/rules/b-plain.md"), "plain rule, see @../shared-detail.md");
        auto r = find(root).render;
        assert(r.canFind("shared detail"), "a dormant rule's import doesn't suppress it: " ~ r);
    }
    {
        put(buildPath(root, ".claude/rules/dup.md"), "---\npaths: docs/**\n---\ndup body");
        put(buildPath(root, "CLAUDE.md"), "@.claude/rules/dup.md");
        auto p = find(root);
        assert(p.render.count("dup body") == 1);
        assert(p.nestedFor(buildPath(root, "docs/x.md"), root) is null, "an imported rule isn't attached again");
    }
    {
        put(buildPath(root, "CLAUDE.md"), "root, see @shared.md");
        put(buildPath(root, "shared.md"), "shared once");
        put(buildPath(root, ".claude/rules/api.md"), "---\npaths:\n  - \"src/**\"\n---\nrule, see @shared.md");
        auto out_ = find(root).nestedFor(buildPath(root, "src/x.rs"), root);
        assert(out_.canFind("rule, see") && !out_.canFind("shared once"), out_);
    }
    {
        put(buildPath(root, ".claude/rules/a/b/c/d/e/f/g/h/i/j/k/deep.md"), "---\npaths:\n  - \"src/**\"\n---\ndeep rule");
        auto out_ = find(root).nestedFor(buildPath(root, "src/y.rs"), root);
        assert(out_.canFind("deep rule"), out_);
    }
}

// rust: instructions.rs::repeated_blocked_outside_import_warns_only_once
// rust: instructions.rs::nested_attached_files_stay_listed_in_loaded_paths
unittest
{
    import std.algorithm : count, filter, any;
    import std.file : rmdirRecurse;
    import std.conv : to;
    auto base = testDir("warnonce");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    auto outside = buildPath(base, "secret.txt");
    put(outside, "SECRET");
    // Relative: an absolute `@path` stops at the first space, and the temp
    // dir of a checkout under "Application Support" has one (issue #406).
    put(buildPath(root, "CLAUDE.md"), "@../secret.txt\n@../secret.txt\n@../secret.txt");
    auto p = find(root);
    assert(p.warnings.filter!(w => w.canFind("skipped import")).count == 1, p.warnings.to!string);
    assert(!p.render.canFind("SECRET"));

    put(buildPath(root, "a/AGENTS.md"), "nested agents");
    p = find(root);
    bool listed() { return p.loadedPaths.any!(x => x.canFind("a/AGENTS.md")); }
    assert(!listed, "not attached yet");
    assert(p.nestedFor(buildPath(root, "a/x.rs"), root).canFind("nested agents"));
    assert(listed, "an attached nested file stays in loadedPaths: " ~ p.loadedPaths.to!string);
    p.forgetNested();
    assert(!listed, "reset by forgetNested");
    p.nestedFor(buildPath(root, "a/x.rs"), root);
    assert(p.loadedPaths.count!(x => x.canFind("a/AGENTS.md")) == 1);
}

// rust: instructions.rs::a_rules_root_that_is_itself_an_out_of_root_symlink_is_not_walked
// rust: instructions.rs::an_out_of_root_directory_symlink_in_rules_is_not_walked
unittest // out-of-root symlinks in rules dirs aren't walked
{
    import std.algorithm : any;
    import std.file : rmdirRecurse, mkdirRecurse, symlink;
    import std.conv : to;
    auto base = testDir("rulelinks");
    scope (exit) rmdirRecurse(base);
    auto ext = buildPath(base, "ext");
    foreach (i; 0 .. 3) put(buildPath(ext, format("sub/f%s.md", i)), format("external rule %s", i));

    auto root = buildPath(base, "repo");
    mkdirRecurse(buildPath(root, ".claude"));
    symlink(ext, buildPath(root, ".claude/rules"));
    assert(markdownFiles(buildPath(root, ".claude/rules"), root, false).length == 0);
    assert(markdownFiles(buildPath(root, ".claude/rules"), root, true).length == 3, "user rules dirs may leave the root");

    rmdirRecurse(root);
    mkdirRecurse(buildPath(root, ".git"));
    put(buildPath(root, ".claude/rules/real.md"), "real rule body");
    symlink(ext, buildPath(root, ".claude/rules/link"));
    auto p = find(root);
    assert(p.warnings.length == 0, p.warnings.to!string);
    assert(texts(p) == ["real rule body"], texts(p).to!string);

    put(buildPath(root, ".claude/rules/actual/inner.md"), "inner rule body");
    symlink(buildPath(root, ".claude/rules/actual"), buildPath(root, ".claude/rules/alias"));
    auto files = markdownFiles(buildPath(root, ".claude/rules"), root, false);
    assert(files.any!(f => f.endsWith("inner.md")), files.to!string);
}

// rust: instructions.rs::nested_for_does_not_reorder_already_searched_startup_directories
// rust: instructions.rs::nested_scope_heading_uses_search_dir_not_a_dot_claude_trim
// rust: instructions.rs::on_demand_scoped_rules_are_bounded_with_a_single_marker
unittest
{
    import std.algorithm : count;
    import std.array : replicate;
    import std.file : rmdirRecurse;
    auto base = testDir("order");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, "CLAUDE.md"), "root main body");
    put(buildPath(root, ".claude/rules/zzz.md"), "unscoped rule body");
    auto p = find(root);
    auto before = p.render;
    assert(before.indexOf("root main body") < before.indexOf("unscoped rule body"));
    p.nestedFor(buildPath(root, "x.rs"), root);
    p.nestedFor(buildPath(root, "sub/y.rs"), root);
    assert(p.render == before, "nestedFor doesn't reorder searched startup directories");

    rmdirRecurse(base);
    base = testDir("order");
    put(buildPath(root, "AGENTS.md"), "root");
    put(buildPath(root, "pkg.claude/AGENTS.md"), "scoped body");
    auto nested = find(root).nestedFor(buildPath(root, "pkg.claude/src/main.rs"), root);
    assert(nested.canFind("apply to files under pkg.claude/") && !nested.canFind("under pkg/"), nested);

    rmdirRecurse(base);
    base = testDir("order");
    auto big = "x".replicate(maxFileBytes - 64);
    foreach (i; 0 .. 8)
        put(buildPath(root, format(".claude/rules/r%s.md", i)), format("---\npaths:\n  - \"src/**\"\n---\n%s rule%s", big, i));
    auto out_ = find(root).nestedFor(buildPath(root, "src/x.rs"), root);
    assert(out_.length <= maxTotalBytes && out_.count("[omitted: instruction size limit reached") == 1);
}

// rust: instructions.rs::overflow_directory_stays_pending_for_a_later_call
// rust: instructions.rs::overflow_imported_file_in_subdir_stays_pending_for_a_later_call
// rust: instructions.rs::overflow_scoped_rule_stays_pending_for_a_later_call
// rust: instructions.rs::oversized_group_commits_what_fits_and_defers_the_first_unrendered_file
unittest // files past the budget stay pending for a later call
{
    import std.algorithm : any;
    import std.array : replicate;
    import std.file : rmdirRecurse;
    import std.conv : to;
    enum marker = "[omitted: instruction size limit reached";
    auto base = testDir("overflow");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    bool warned(ProjectInstructions p, string name)
    {
        return p.warnings.any!(w => w.canFind("deferred") && w.canFind(name));
    }
    void reset() { rmdirRecurse(base); testDir("overflow"); }

    auto big16 = "x".replicate(maxFileBytes - 16), big64 = "x".replicate(maxFileBytes - 64);
    put(buildPath(root, "AGENTS.md"), "root file");
    put(buildPath(root, "a/AGENTS.md"), big16 ~ " file_a");
    put(buildPath(root, "a/b/AGENTS.md"), big16 ~ " file_b");
    auto p = find(root);
    auto first = p.nestedFor(buildPath(root, "a/b/x.rs"), root);
    assert(first.canFind("file_a") && !first.canFind("file_b") && first.canFind(marker));
    assert(warned(p, "a/b/AGENTS.md"), p.warnings.to!string);
    assert(p.nestedFor(buildPath(root, "a/b/y.rs"), root).canFind("file_b"));

    reset();
    put(buildPath(root, "a/CLAUDE.md"), "@shared/foo.md\n" ~ big64 ~ " main_file");
    put(buildPath(root, "a/shared/foo.md"), big64 ~ " import_file");
    p = find(root);
    first = p.nestedFor(buildPath(root, "a/x.rs"), root);
    assert(first.canFind("main_file") && !first.canFind("import_file") && first.canFind(marker));
    assert(warned(p, "foo.md"), p.warnings.to!string);
    assert(!p.render.canFind("import_file"), "a pending import stays out of the system prompt");
    assert(p.nestedFor(buildPath(root, "a/y.rs"), root).canFind("import_file"));

    reset();
    put(buildPath(root, ".claude/rules/a.md"), "---\npaths:\n  - \"src/**\"\n---\n" ~ big64 ~ " rule_a");
    put(buildPath(root, ".claude/rules/b.md"), "---\npaths:\n  - \"src/**\"\n---\n" ~ big64 ~ " rule_b");
    p = find(root);
    first = p.nestedFor(buildPath(root, "src/x.rs"), root);
    assert(first.canFind(marker));
    bool aFirst = first.canFind("rule_a");
    assert(aFirst != first.canFind("rule_b"), "exactly one rule fits");
    assert(p.nestedFor(buildPath(root, "src/y.rs"), root).canFind(aFirst ? "rule_b" : "rule_a"));

    reset();
    put(buildPath(root, "a/AGENTS.md"), big16 ~ " main_file");
    put(buildPath(root, "a/CLAUDE.local.md"), big16 ~ " local_file");
    p = find(root);
    first = p.nestedFor(buildPath(root, "a/x.rs"), root);
    assert(first.canFind("main_file") != first.canFind("local_file") && first.canFind(marker), first);
    assert(p.warnings.any!(w => w.canFind("deferred")));
    auto second = p.nestedFor(buildPath(root, "a/y.rs"), root);
    assert(second.canFind(first.canFind("main_file") ? "local_file" : "main_file") && !second.canFind(marker));
}

// rust: instructions.rs::compaction_while_a_file_is_deferred_reloads_without_duplicates
unittest
{
    import std.algorithm : any, count;
    import std.array : replicate;
    import std.file : rmdirRecurse;
    import std.conv : to;
    auto base = testDir("compactdefer");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    auto pad = "x".replicate(maxFileBytes - 168);
    put(buildPath(root, "a/CLAUDE.md"), "@shared/foo.md\n@shared/bar.md\n" ~ pad ~ " main_file");
    put(buildPath(root, "a/shared/foo.md"), pad ~ " foo_file");
    put(buildPath(root, "a/shared/bar.md"), "bar_file");
    auto p = find(root);
    auto first = p.nestedFor(buildPath(root, "a/x.rs"), root);
    assert(first.canFind("main_file") && first.canFind("foo_file") && !first.canFind("bar_file"), first[$ - 300 .. $]);
    assert(p.warnings.any!(w => w.canFind("deferred") && w.canFind("bar.md")), p.warnings.to!string);
    p.forgetNested();
    auto second = p.nestedFor(buildPath(root, "a/y.rs"), root);
    assert(second.count("main_file") == 1 && second.count("foo_file") == 1 && second.count("bar_file") == 0);
    auto third = p.nestedFor(buildPath(root, "a/z.rs"), root);
    assert(third.count("bar_file") == 1 && !third.canFind("main_file") && !third.canFind("foo_file"), third);
    assert(p.nestedFor(buildPath(root, "a/w.rs"), root) is null);
}

unittest // an import reached again through another file still loads
{
    import std.file : rmdirRecurse;
    auto base = testDir("alt-edge");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, "AGENTS.md"), "agents, see @detail.md");
    put(buildPath(root, "CLAUDE.local.md"), "@AGENTS.md @wrapper.md");
    put(buildPath(root, "wrapper.md"), "wrapper, see @detail.md");
    put(buildPath(root, "detail.md"), "the detail");
    assert(find(root).render.canFind("the detail"));
}

unittest // a deferred directory edited before its retry is still a change
{
    import std.file : rmdirRecurse;
    import std.array : replicate;
    auto base = testDir("defer-edit");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, "a/CLAUDE.md"), "@big.md\n" ~ "x".replicate(maxFileBytes - 64) ~ " main_file");
    put(buildPath(root, "a/big.md"), "x".replicate(maxFileBytes - 64) ~ " import_file");
    auto p = find(root);
    assert(!p.nestedFor(buildPath(root, "a/x"), root).canFind("import_file"));
    put(buildPath(root, "a/big.md"), "import_file, revised");
    assert(p.nestedFor(buildPath(root, "a/y"), root).canFind("import_file"));
    assert(p.nestedChanged(), "the retry attached the pending text, not the edit");
}

unittest // a dense import graph is read, compared and attached once per file
{
    import std.file : rmdirRecurse;
    import std.conv : to;
    auto base = testDir("dense");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    string refs;
    foreach (i; 0 .. 20) refs ~= " @f" ~ i.to!string ~ ".md";
    foreach (i; 0 .. 20) put(buildPath(root, "d/f" ~ i.to!string ~ ".md"), "file " ~ i.to!string ~ refs);
    put(buildPath(root, "CLAUDE.md"), "top");
    put(buildPath(root, "d/CLAUDE.md"), "nested" ~ refs);
    auto p = find(root);
    assert(p.sameFiles(find(root)));
    assert(p.nestedFor(buildPath(root, "d/x"), root).canFind("file 19"));
    assert(!p.nestedChanged());
    p.nestedFor(buildPath(root, "d/y"), root); // copies the state again
}

unittest // the same file through symlinked spellings is one node per depth
{
    import std.file : rmdirRecurse, symlink;
    import std.conv : to;
    import std.array : replace;
    auto base = testDir("alias");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    string refs;
    foreach (i; 0 .. 10) refs ~= " @peers/d" ~ i.to!string ~ "/f.md";
    foreach (i; 0 .. 10)
    {
        auto d = buildPath(root, "d" ~ i.to!string);
        put(buildPath(d, "f.md"), "file " ~ i.to!string ~ refs);
        symlink("..", buildPath(d, "peers"));
    }
    put(buildPath(root, "CLAUDE.md"), "top" ~ refs.replace("@peers/", "@"));
    auto p = find(root);
    assert(p.render.canFind("file 9"));
    // CLAUDE.md, the missing CLAUDE.local.md, and each f.md once per depth.
    assert(p.startup.graph.length <= 2 + 10 * maxImportDepth, p.startup.graph.length.to!string);
}

unittest // a file symlinked under another name keeps its own import rules
{
    import std.file : rmdirRecurse, symlink;
    auto base = testDir("alias-name");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, "CLAUDE.md"), "root, see @detail.md");
    put(buildPath(root, "detail.md"), "the detail");
    put(buildPath(root, "child/keep.txt"), "");
    symlink("../CLAUDE.md", buildPath(root, "child/AGENTS.md"));
    assert(find(buildPath(root, "child")).render.canFind("the detail"));
}

unittest // a resume or /relaunch of unchanged files reports no change (issue #505)
{
    import std.file : rmdirRecurse;
    auto base = testDir("relaunch");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, ".claude/rules/a.md"), "---\npaths: \"a/**\"\n---\nrule a, see @../detail.md");
    put(buildPath(root, ".claude/detail.md"), "detail");
    put(buildPath(root, "AGENTS.md"), "top  \r\nline\r\n\r\n");
    put(buildPath(root, "pkg/AGENTS.md"), "pkg rule");
    // The process before the relaunch attached nested files and rules.
    auto before = find(root);
    before.nestedFor(buildPath(root, "pkg/x"), root);
    before.nestedFor(buildPath(root, "a/x"), root);
    // The relaunched process discovers afresh, then reloads before its first turn.
    auto started = some(find(root));
    auto first = reloadOf(started, root, some(find(root)), root, started.unwrap("just set").nestedChanged, root);
    assert(!first.swap && !first.rebuild && !first.changes.length);
    // Against the pre-relaunch read too: nothing to report.
    auto cross = reloadOf(some(before), root, some(find(root)), root, before.nestedChanged, root);
    assert(!cross.rebuild && !cross.changes.length);
    // No instruction files at all on both sides: no change either.
    Option!ProjectInstructions none;
    assert(reloadOf(none, root, none, root, false, root) == Reload.init);
    // A real edit is still reported, and a new directory is named.
    put(buildPath(root, "AGENTS.md"), "top, revised");
    auto edit = reloadOf(started, root, some(find(root)), root, false, root);
    assert(edit.rebuild && edit.changes == [Change(ChangeKind.edited, "AGENTS.md")]);
    auto moved = reloadOf(started, buildPath(base, "elsewhere"), some(find(root)), root, false, "~/repo");
    assert(moved.rebuild && moved.changes == [Change(ChangeKind.workingDirectory, "~/repo")]);
}

unittest // a save that only changes line endings reports no edit
{
    import std.file : rmdirRecurse;
    auto base = testDir("eol-only");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, "AGENTS.md"), "one\ntwo\n");
    put(buildPath(root, ".claude/rules/r.md"), "---\npaths: \"r/**\"\n---\nrule\nbody\n");
    auto held = some(find(root));
    put(buildPath(root, "AGENTS.md"), "one\r\ntwo\r\n");
    auto r = reloadOf(held, root, some(find(root)), root, false, root);
    assert(!r.changes.length);
    // An on-demand rule's line-ending-only save: nothing to report either.
    auto held2 = some(find(root));
    put(buildPath(root, ".claude/rules/r.md"), "---\r\npaths: \"r/**\"\r\n---\r\nrule\r\nbody\r\n");
    auto q = reloadOf(held2, root, some(find(root)), root, false, root);
    assert(!q.rebuild && !q.changes.length);
}

unittest // a retargeted symlink pairs by a name the reader deduplicated (issue #578)
{
    import std.file : rmdirRecurse, symlink, remove;
    import std.conv : to;
    import nano.instruction_state : Change, ChangeKind;
    auto base = testDir("dedup-alias");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, "CLAUDE.md"), "see @x.md and @y.md");
    put(buildPath(root, "v1.md"), "one");
    put(buildPath(root, "v2.md"), "two");
    symlink("v1.md", buildPath(root, "x.md"));
    symlink("v1.md", buildPath(root, "y.md"));
    auto before = find(root);
    // y.md was read once, as x.md: its name is kept all the same.
    assert(before.startup.graph.byValue.canFind!(r => r.aliases.canFind(buildPath(root, "y.md"))));
    // x.md goes, y.md now points at another file: one edit, not add + remove.
    remove(buildPath(root, "x.md"));
    remove(buildPath(root, "y.md"));
    symlink("v2.md", buildPath(root, "y.md"));
    auto c = before.changesTo(find(root));
    assert(c == [Change(ChangeKind.edited, "y.md")], c.to!string);
    // A new alias alone is no change in what is read.
    symlink("v2.md", buildPath(root, "x.md"));
    auto a = find(root), b = find(root);
    assert(a.sameFiles(b));
}

unittest // rules reached through a symlinked directory keep their alias names
{
    import std.file : rmdirRecurse, symlink, mkdirRecurse;
    auto base = testDir("rule-dir-alias");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    mkdirRecurse(buildPath(root, ".git"));
    put(buildPath(root, ".claude/rules/actual/r.md"), "rule body");
    symlink(buildPath(root, ".claude/rules/actual"), buildPath(root, ".claude/rules/zalias"));
    auto p = find(root);
    assert(p.startup.graph.byValue.canFind!(r => r.kind == Kind.rule
        && r.aliases.canFind(buildPath(root, ".claude/rules/zalias/r.md"))));
}

unittest // every non-cyclic name of a rules directory is kept, scoped rules too (issue #578)
{
    import std.file : rmdirRecurse, symlink, remove, mkdirRecurse;
    import std.conv : to;
    import nano.instruction_state : Change, ChangeKind;
    auto base = testDir("rule-dir-aliases");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    auto rules = buildPath(root, ".claude/rules");
    put(buildPath(rules, "a/r.md"), "plain rule");
    put(buildPath(rules, "a/s.md"), "---\npaths: \"src/**\"\n---\nscoped rule");
    put(buildPath(root, "other/r.md"), "plain rule two");
    put(buildPath(root, "other/s.md"), "---\npaths: \"src/**\"\n---\nscoped rule two");
    foreach (n; ["x", "y", "z"]) symlink(buildPath(rules, "a"), buildPath(rules, n));
    symlink(buildPath(rules, "a"), buildPath(rules, "a/loop")); // a cycle ends, not loops
    auto before = find(root);
    foreach (n; ["x", "y", "z"])
    {
        assert(before.startup.graph.byValue.canFind!(r => r.aliases.canFind(buildPath(rules, n, "r.md"))), n);
        assert(before.startup.rules[0].aliases.canFind(buildPath(rules, n, "s.md")), n);
    }
    // a, x and y go; z now points elsewhere: two edits, no add + remove.
    remove(buildPath(rules, "a/loop"));
    rmdirRecurse(buildPath(rules, "a"));
    foreach (n; ["x", "y", "z"]) remove(buildPath(rules, n));
    symlink(buildPath(root, "other"), buildPath(rules, "z"));
    auto c = before.changesTo(find(root));
    assert(c.length == 2 && c.canFind(Change(ChangeKind.edited, ".claude/rules/z/r.md"))
        && c.canFind(Change(ChangeKind.edited, ".claude/rules/z/s.md")), c.to!string);
}

unittest // a symlink lattice exhausting alias revisits still finds later rules (issue #578)
{
    import std.file : rmdirRecurse, symlink, mkdirRecurse;
    import std.conv : to;
    auto base = testDir("alias-lattice");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    auto rules = buildPath(root, ".claude/rules");
    // 2^6 alias walks exceed the cap of 16, as 2^13 would exceed maxDirWalks,
    // without thousands of real directory walks (issue #639).
    enum levels = 7;
    enum walkCap = 16;
    foreach (i; 0 .. levels) mkdirRecurse(buildPath(root, "l" ~ i.to!string));
    foreach (i; 0 .. levels - 1)
        foreach (n; ["x", "y"])
            symlink(buildPath(root, "l" ~ (i + 1).to!string), buildPath(root, "l" ~ i.to!string, n));
    mkdirRecurse(rules);
    symlink(buildPath(root, "l0"), buildPath(rules, "a"));
    put(buildPath(rules, "z/important.md"), "important rule");
    string[] aliases;
    assert(markdownFiles(rules, root, false, aliases, walkCap).canFind(buildPath(rules, "z/important.md")));
    assert(aliases.length == 0); // the lattice holds no rule files
}

unittest // an alias-only change in a searched nested directory is no change (issue #578)
{
    import std.file : rmdirRecurse, symlink;
    auto base = testDir("nested-alias");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    put(buildPath(root, "AGENTS.md"), "top");
    put(buildPath(root, "pkg/CLAUDE.md"), "pkg @x.md @y.md");
    put(buildPath(root, "pkg/x.md"), "x text");
    auto p = find(root);
    assert(p.nestedFor(buildPath(root, "pkg/f"), root).canFind("x text"));
    assert(!p.nestedChanged());
    symlink(buildPath(root, "pkg/x.md"), buildPath(root, "pkg/y.md"));
    assert(!p.nestedChanged(), "a second name for x.md reattached pkg");
}

unittest // an unchanged reload still learns new alias names (issue #578)
{
    import std.file : rmdirRecurse, symlink, remove;
    import std.conv : to;
    import nano.instruction_state : Change, ChangeKind;
    auto base = testDir("alias-refresh");
    scope (exit) rmdirRecurse(base);
    auto root = buildPath(base, "repo");
    auto rules = buildPath(root, ".claude/rules");
    put(buildPath(rules, "a/r.md"), "plain rule");
    put(buildPath(root, "other/r.md"), "other rule");
    auto held = find(root);
    symlink(buildPath(rules, "a"), buildPath(rules, "z"));
    auto r = reloadOf(some(held), root, some(find(root)), root, false, root);
    assert(!r.swap && !r.rebuild && !r.changes.length);
    rmdirRecurse(buildPath(rules, "a"));
    remove(buildPath(rules, "z"));
    symlink(buildPath(root, "other"), buildPath(rules, "z"));
    auto c = held.changesTo(find(root));
    assert(c.canFind(Change(ChangeKind.edited, ".claude/rules/z/r.md")), c.to!string);
}
