/// Filesystem path helpers with Rust `std::path::Path` semantics, used by the
/// permission guard (port of the path helpers in src/permissions.rs).
///
/// Paths are plain strings. `components` mirrors `Path::components`: a leading
/// `/` is the root, empty and interior `.` segments are dropped, and `..` is
/// kept. `startsWith` is component-wise, like `Path::starts_with`.
module nano.paths;

@safe:

import std.algorithm : startsWith;
import std.array : join;
import std.string : split;

/// `Path::components`, as strings (`"/"` for the root).
string[] components(string path) pure nothrow
{
    string[] out_;
    if (path.startsWith("/")) out_ ~= "/";
    foreach (i, seg; path.split("/"))
    {
        if (!seg.length) continue;
        if (seg == "." && !(i == 0 && !path.startsWith("/"))) continue;
        out_ ~= seg;
    }
    return out_;
}

/// Rebuild a path from components.
string fromComponents(const string[] comps) pure nothrow
{
    if (!comps.length) return "";
    if (comps[0] == "/") return "/" ~ comps[1 .. $].join("/");
    return comps.join("/");
}

/// `Path::parent`: null for the root or an empty path.
string parent(string path) pure nothrow
{
    auto c = components(path);
    if (!c.length || (c.length == 1 && c[0] == "/")) return null;
    if (c.length == 1) return "";
    return fromComponents(c[0 .. $ - 1]);
}

/// `Path::file_name`: null when the last component is the root, `.` or `..`.
string fileName(string path) pure nothrow
{
    auto c = components(path);
    if (!c.length) return null;
    auto last = c[$ - 1];
    return (last == "/" || last == "." || last == "..") ? null : last;
}

bool isAbsolute(string path) pure nothrow { return path.startsWith("/"); }

/// `Path::join`: an absolute `rel` replaces `base`.
string joinPath(string base, string rel) pure nothrow
{
    if (rel.isAbsolute || !base.length) return rel;
    if (!rel.length) return base.length && base[$ - 1] == '/' ? base : base ~ "/";
    return base[$ - 1] == '/' ? base ~ rel : base ~ "/" ~ rel;
}

/// Component-wise prefix test (`Path::starts_with`).
bool startsWithPath(string path, string prefix) pure nothrow
{
    auto p = components(path), q = components(prefix);
    if (q.length > p.length) return false;
    return p[0 .. q.length] == q;
}

/// Path equality by components (`/a/b/` == `/a/b`).
bool samePath(string a, string b) pure { return components(a) == components(b); }

size_t componentCount(string path) pure { return components(path).length; }

/// Collapse `.` and `..` without touching the filesystem; always absolute.
string normalize(string path) pure
{
    string[] out_;
    foreach (c; components(path))
    {
        if (c == "..") { if (out_.length) out_ = out_[0 .. $ - 1]; }
        else if (c != "/" && c != ".") out_ ~= c;
    }
    return "/" ~ out_.join("/");
}

/// `realpath(3)`, or null when the path does not exist.
string canonicalize(string path)
{
    import nano.safeio : realPath;
    if (!path.length) return null;
    return realPath(path);
}

/// The target of a symlink, or null when `path` is not one.
string readLink(string path)
{
    import std.file : readLink_ = readLink;
    try return readLink_(path);
    catch (Exception) return null; // not a symlink, or unreadable: null
}

bool isSymlink(string path)
{
    import std.file : isSymlink_ = isSymlink;
    try return isSymlink_(path);
    catch (Exception) return false; // missing or unreadable: not a symlink
}

bool isDir(string path)
{
    import std.file : exists, isDir_ = isDir;
    try return exists(path) && isDir_(path);
    catch (Exception) return false; // missing or unreadable: not a directory
}

/// The user's home directory, or null.
string homeDir()
{
    import std.process : environment;
    auto h = environment.get("HOME");
    return h.length ? h : null;
}

/// `path` with a leading `~` or `~user` expanded, exactly as the file tools
/// (`std.path.expandTilde`) expand it, so policy checks see the same path.
string expandTilde(string path)
{
    if (path.startsWith("~") && path != "~" && !path.startsWith("~/"))
    {
        static import std.path;
        return std.path.expandTilde(path);
    }
    auto home = homeDir();
    if (home is null) return path;
    if (path == "~") return home;
    if (path.startsWith("~/")) return joinPath(home, path[2 .. $]);
    return path;
}

/// Resolve through symlinks by canonicalizing the deepest existing ancestor
/// and re-appending the not-yet-existing tail.
unittest // a named-user tilde expands like the file tools (issue #333 review)
{
    static import std.path;
    assert(expandTilde("~root/x") == std.path.expandTilde("~root/x"));
    assert(expandTilde("~nosuchuser_zz/x") == "~nosuchuser_zz/x");
}

string resolveSymlinks(string path)
{
    string existing = path;
    string[] rest;
    while (true)
    {
        auto real_ = canonicalize(existing);
        if (real_ !is null)
        {
            auto p = real_;
            foreach_reverse (part; rest) p = joinPath(p, part);
            return normalize(p);
        }
        auto par = parent(existing), name = fileName(existing);
        if (par is null || name is null) return normalize(path);
        rest ~= name;
        existing = par;
    }
}

/// Resolve an absolute `path` the way the kernel walks it on a write:
/// every component that is a symlink is followed, dangling ones and the
/// last one included, and `..` applies to where a link points. Components
/// that don't exist are kept as written. `onLink` sees each symlink's own
/// path and the fully resolved path it stands for, so a caller can refuse
/// a link that leaves an allowed tree even when `..` climbs back (issue
/// #420). Null when the walk follows more than 40 links in total (a loop
/// or a fan-out chain; the kernel gives ELOOP there too).
string resolveFully(string path, scope void delegate(string link, string target) @safe onLink = null)
{
    size_t budget = 40;
    return resolveFullyDepth(path, onLink, budget);
}

// `budget` is the total number of links the whole walk may follow, shared
// across recursive calls, so a chain like `a1 -> a0/a0` cannot fan out
// into exponential work while staying under a per-call depth limit.
private string resolveFullyDepth(string path, scope void delegate(string, string) @safe onLink, ref size_t budget)
{
    if (!path.isAbsolute) return null;
    string cur = "/";
    foreach (c; components(path))
    {
        if (c == "/" || c == "." || !c.length) continue;
        if (c == "..") { auto p = parent(cur); cur = p is null || !p.length ? "/" : p; continue; }
        auto next = joinPath(cur, c);
        auto target = readLink(next);
        if (target is null) { cur = next; continue; }
        if (budget == 0) return null;
        --budget;
        auto resolved = resolveFullyDepth(target.isAbsolute ? target : joinPath(cur, target), onLink, budget);
        if (resolved is null) return null;
        if (onLink !is null) onLink(next, resolved);
        cur = resolved;
    }
    return normalize(cur);
}

unittest // resolveFully follows dangling and intermediate links (issue #420)
{
    import std.file : mkdirRecurse, rmdirRecurse, symlink, tempDir;
    import std.format : format;
    import std.process : thisProcessID;
    auto root = resolveSymlinks(joinPath(tempDir, format("nano-rf-%s", thisProcessID)));
    mkdirRecurse(joinPath(root, "d"));
    scope (exit) rmdirRecurse(root);
    symlink("/nano-rf-none/x", joinPath(root, "dang"));
    symlink("d", joinPath(root, "rel"));
    symlink(joinPath(root, "loop"), joinPath(root, "loop"));
    assert(resolveFully(joinPath(root, "dang/f")) == "/nano-rf-none/x/f");
    assert(resolveFully(joinPath(root, "rel/new/f")) == joinPath(root, "d/new/f"));
    assert(resolveFully(joinPath(root, "rel/../d")) == joinPath(root, "d"));
    assert(resolveFully(joinPath(root, "loop/x")) is null);
    string[] seen;
    resolveFully(joinPath(root, "dang"), (l, t) { seen ~= t; });
    assert(seen == ["/nano-rf-none/x"]);
    // a0 -> ., a_i -> a_{i-1}/a_{i-1}: shallow, but exponentially many follows.
    symlink(".", joinPath(root, "d/a0"));
    foreach (i; 1 .. 12) symlink(format("a%s/a%s", i - 1, i - 1), joinPath(root, format("d/a%s", i)));
    assert(resolveFully(joinPath(root, "d/a11/out")) is null);
    assert(resolveFully(joinPath(root, "d/a2/out")) == joinPath(root, "d/out"));
}

/// Resolve `..` and intermediate symlinks, leaving the final component as is.
string resolveParent(string path)
{
    auto par = parent(path), name = fileName(path);
    if (par !is null && name !is null) return normalize(joinPath(resolveSymlinks(par), name));
    return resolveSymlinks(path);
}

/// Resolve a redirection/`dd` target against `cwd`, following symlinks
/// (including dangling ones).
string resolveTarget(string target, string cwd)
{
    auto expanded = expandTilde(target);
    auto joined = expanded.isAbsolute ? expanded : joinPath(cwd, expanded);
    return followDanglingSymlink(resolveSymlinks(joined));
}

string followDanglingSymlink(string path)
{
    auto current = path;
    foreach (_; 0 .. 40)
    {
        auto target = readLink(current);
        if (target is null) return current;
        string next;
        if (target.isAbsolute) next = target;
        else
        {
            auto par = parent(current);
            next = par is null ? target : joinPath(par, target);
        }
        current = resolveSymlinks(next);
    }
    return current;
}

unittest
{
    assert(components("/a//./b/") == ["/", "a", "b"]);
    assert(components("./a") == [".", "a"]);
    assert(parent("/a/b") == "/a");
    assert(parent("/") is null);
    assert(parent("a") == "");
    assert(fileName("/a/..") is null);
    assert(startsWithPath("/etc/passwd", "/etc"));
    assert(!startsWithPath("/etcetera", "/etc"));
    assert(normalize("/a/b/../c/./d") == "/a/c/d");
    assert(normalize("/..") == "/");
    assert(componentCount("/etc") == 2);
    assert(joinPath("/w", "x/") == "/w/x/");
    assert(joinPath("/w", "/abs") == "/abs");
}

/// A string quoted like Rust's `{:?}`: only `"`, `\\` and control characters are escaped.
string debugQuote(string s) pure @safe
{
    import std.format : format;
    string out_ = "\"";
    foreach (dchar c; s)
    {
        switch (c)
        {
        case '"': out_ ~= `\"`; break;
        case '\\': out_ ~= `\\`; break;
        case '\n': out_ ~= `\n`; break;
        case '\t': out_ ~= `\t`; break;
        case '\r': out_ ~= `\r`; break;
        default:
            if (c < 0x20) out_ ~= format(`\u{%x}`, uint(c));
            else out_ ~= c;
        }
    }
    return out_ ~ "\"";
}

unittest
{
    assert(debugQuote(`a/"b"`) == `"a/\"b\""`);
}

/// `path` with the home directory shown as `~`, matching `home` and its
/// symlink-resolved form (`nano.status.tildePath` does the matching).
string tildePath(string path, string home)
{
    import std.file : exists;
    import nano.safeio : realPath;
    static import nano.status;
    return nano.status.tildePath(path, home, home.length && home.exists ? realPath(home) : null);
}

